#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-install}"
OVERLAY_FW="/var/lib/waydroid/overlay/system/framework"
OUT_JAR="${OVERLAY_FW}/services.jar"
OUT_OAT_DIR="${OVERLAY_FW}/oat/arm64"
OUT_ODEX="${OUT_OAT_DIR}/services.odex"
OUT_VDEX="${OUT_OAT_DIR}/services.vdex"
OUT_ART="${OUT_OAT_DIR}/services.art"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

if [[ "${MODE}" == "--uninstall" ]]; then
  echo "=== Removing W737 free-orientation framework overlay ==="
  rm -f "${OUT_JAR}" "${OUT_ODEX}" "${OUT_VDEX}" "${OUT_ART}"
  rmdir -p --ignore-fail-on-non-empty "${OUT_OAT_DIR}" 2>/dev/null || true
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    for pkg in com.facebook.katana com.facebook.orca com.ss.android.ugc.trill; do
      waydroid shell -- am compat reset --no-kill 265464455 "${pkg}" >/dev/null 2>&1 || true
      waydroid shell -- am compat reset --no-kill 265451093 "${pkg}" >/dev/null 2>&1 || true
    done
  fi
  echo "Overlay removed. Reboot to restore stock Android 13 services.jar: sudo reboot"
  exit 0
fi

if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  echo "ERROR: Waydroid container is not RUNNING. Start Waydroid first." >&2
  exit 1
fi

HOST_TMP="/tmp/w737_freeorient"
CONT_TMP="/data/local/tmp/w737_freeorient"
cleanup() {
  rm -rf "${HOST_TMP}"
  waydroid shell -- rm -rf "${CONT_TMP}" 2>/dev/null || true
}
trap cleanup EXIT
rm -rf "${HOST_TMP}"
mkdir -p "${HOST_TMP}"

echo "=== [1/4] Extracting & patching /system/framework/services.jar ==="
waydroid shell -- cat /system/framework/services.jar > "${HOST_TMP}/services.orig.jar"
if [[ ! -s "${HOST_TMP}/services.orig.jar" ]]; then
  echo "ERROR: Failed to extract /system/framework/services.jar" >&2
  exit 1
fi

python3 - "${HOST_TMP}/services.orig.jar" "${HOST_TMP}/services.patched.jar" << 'PATCHSERVICES'
import hashlib
import io
from pathlib import Path
import struct
import sys
import zipfile
import zlib

src = Path(sys.argv[1])
dst = Path(sys.argv[2])

guard_seq = bytes.fromhex("5550 cc4f 3800 3200")
old_seq = bytes.fromhex("0c06 1250 7110 1e07 0000 0c01 6e20 51cf 1600 0c06 6e10 58cf 0600 0c06 7120 fb18 6400 0f00 0f06")
new_seq = bytes.fromhex("0c06 12f0 7110 1e07 0000 0c01 6e20 51cf 1600 0c06 6e10 58cf 0600 0c06 7120 fb18 6400 0f00 0f06")
assert len(old_seq) == len(new_seq) == 38

raw = bytearray(src.read_bytes())
matches: list[tuple[zipfile.ZipInfo, bytes, int, bool]] = []

with zipfile.ZipFile(io.BytesIO(raw), "r") as zf:
    for info in zf.infolist():
        if not (info.filename.startswith("classes") and info.filename.endswith(".dex")):
            continue
        if info.compress_type != zipfile.ZIP_STORED:
            raise AssertionError(f"{info.filename} is compressed ({info.compress_type}); expected ZIP_STORED")
        dex = zf.read(info.filename)
        start = 0
        while True:
            pos = dex.find(old_seq, start)
            if pos < 0:
                break
            window = dex[max(0, pos - 96):pos]
            if guard_seq in window:
                matches.append((info, dex, pos, False))
            start = pos + 1
        start = 0
        while True:
            pos = dex.find(new_seq, start)
            if pos < 0:
                break
            window = dex[max(0, pos - 96):pos]
            if guard_seq in window:
                matches.append((info, dex, pos, True))
            start = pos + 1

if len(matches) != 1:
    raise AssertionError(f"Expected exactly 1 overrideOrientationIfNeeded match across classes*.dex, found {len(matches)}")

info, dex, pos, already_patched = matches[0]
if already_patched:
    dst.write_bytes(raw)
    print(f"Preserved already-patched {info.filename} in {dst} cleanly")
else:
    dex_ba = bytearray(dex)
    assert dex_ba[pos:pos + len(old_seq)] == old_seq
    dex_ba[pos:pos + len(new_seq)] = new_seq
    dex_ba[12:32] = hashlib.sha1(dex_ba[32:]).digest()
    dex_ba[8:12] = struct.pack("<I", zlib.adler32(dex_ba[12:]) & 0xFFFFFFFF)
    assert len(dex_ba) == len(dex) == info.file_size

    lh_off = info.header_offset
    assert raw[lh_off:lh_off + 4] == b"PK\x03\x04", f"Bad local header magic at {lh_off:#x}"
    fname_len, extra_len = struct.unpack_from("<HH", raw, lh_off + 26)
    data_off = lh_off + 30 + fname_len + extra_len
    assert raw[data_off:data_off + len(dex)] == dex, f"Local data mismatch for {info.filename}"
    raw[data_off:data_off + len(dex_ba)] = dex_ba

    new_crc = zlib.crc32(dex_ba) & 0xFFFFFFFF
    struct.pack_into("<I", raw, lh_off + 14, new_crc)

    eocd_off = raw.rfind(b"PK\x05\x06", max(0, len(raw) - 65558))
    assert eocd_off >= 0, "End of Central Directory not found"
    cd_size, cd_off = struct.unpack_from("<II", raw, eocd_off + 12)
    cur = cd_off
    cd_end = cd_off + cd_size
    updated_cd = 0
    target_name = info.filename.encode("utf-8")
    while cur < cd_end:
        assert raw[cur:cur + 4] == b"PK\x01\x02", f"Bad CD magic at {cur:#x}"
        nlen, elen, clen = struct.unpack_from("<HHH", raw, cur + 28)
        rel_lh = struct.unpack_from("<I", raw, cur + 42)[0]
        rec_name = bytes(raw[cur + 46:cur + 46 + nlen])
        if rec_name == target_name and rel_lh == lh_off:
            struct.pack_into("<I", raw, cur + 16, new_crc)
            updated_cd += 1
        cur += 46 + nlen + elen + clen
    assert updated_cd == 1, f"Expected 1 CD entry for {info.filename}, updated {updated_cd}"

    dst.write_bytes(raw)
    print(f"Patched {info.filename} @ {pos:#x} (NOSENSOR -> UNSPECIFIED), CRC={new_crc:#010x}")

assert len(dst.read_bytes()) == len(src.read_bytes()), "Patched JAR length changed"
with zipfile.ZipFile(dst, "r") as zchk:
    bad = zchk.testzip()
    assert bad is None, f"ZIP CRC verification failed at {bad}"
print(f"Verified patched JAR integrity cleanly ({dst.stat().st_size} bytes)")
PATCHSERVICES

echo "=== [2/4] Recompiling services.odex/vdex/art via dex2oat64 & verifying ==="
STOCK_HDR="$(waydroid shell -- /apex/com.android.art/bin/oatdump --oat-file=/system/framework/oat/arm64/services.odex --header-only)"
BCP="$(printf '%s\n' "${STOCK_HDR}" | awk -F' = ' '$1=="bootclasspath"{print $2; exit}')"
BCP_CKSUM="$(printf '%s\n' "${STOCK_HDR}" | awk -F' = ' '$1=="bootclasspath-checksums"{print $2; exit}')"
ISA_FEATURES="$(printf '%s\n' "${STOCK_HDR}" | awk -F' = ' '$1=="instruction-set-features"{print $2; exit}')"
ISA_FEATURES="${ISA_FEATURES:-a53,crc,-lse,-fp16,-dotprod,-sve}"

if [[ -z "${BCP}" || -z "${BCP_CKSUM}" ]]; then
  echo "ERROR: Could not parse bootclasspath or checksums from stock services.odex" >&2
  exit 1
fi

waydroid shell -- mkdir -p "${CONT_TMP}"
waydroid shell -- sh -c "cat > '${CONT_TMP}/services.jar'" < "${HOST_TMP}/services.patched.jar"

BOOT_IMG="$(waydroid shell -- sh -c '
  base=""
  if [ -f /system/framework/arm64/boot.art ]; then
    base="/system/framework/boot.art"
  elif [ -f /apex/com.android.art/javalib/arm64/boot.art ]; then
    base="/apex/com.android.art/javalib/boot.art"
  fi
  if [ -n "$base" ] && [ -f /system/framework/arm64/boot-framework.art ]; then
    echo "$base:/system/framework/boot-framework.art"
  else
    echo "$base"
  fi
')"
if [[ -z "${BOOT_IMG}" ]]; then
  echo "ERROR: Could not locate primary arm64 boot image inside Waydroid" >&2
  exit 1
fi
echo "Using boot image: ${BOOT_IMG}"

waydroid shell -- /apex/com.android.art/bin/dex2oat64 \
  --dex-file="${CONT_TMP}/services.jar" \
  --dex-location=/system/framework/services.jar \
  --oat-file="${CONT_TMP}/services.odex" \
  --app-image-file="${CONT_TMP}/services.art" \
  --instruction-set=arm64 \
  --instruction-set-features="${ISA_FEATURES}" \
  --compiler-filter=speed \
  --class-loader-context='PCL[/system/framework/com.android.location.provider.jar]' \
  --boot-image="${BOOT_IMG}" \
  --runtime-arg "-Xbootclasspath:${BCP}" \
  --runtime-arg "-Xbootclasspath-locations:${BCP}" \
  --runtime-arg -Xms64m \
  --runtime-arg -Xmx512m \
  --android-root=/system

for ext in odex vdex art; do
  if ! waydroid shell -- test -s "${CONT_TMP}/services.${ext}"; then
    echo "ERROR: dex2oat64 failed to produce non-empty services.${ext}" >&2
    exit 1
  fi
  waydroid shell -- cat "${CONT_TMP}/services.${ext}" > "${HOST_TMP}/services.${ext}"
done

if ! python3 - "${HOST_TMP}/services.odex" "${BCP_CKSUM}" << 'VERIFYODEXKV'
from pathlib import Path
import sys

odex_bytes = Path(sys.argv[1]).read_bytes()
expected_cksum = sys.argv[2].encode("utf-8")

assert b"bootclasspath-checksums\x00" + expected_cksum + b"\x00" in odex_bytes, "bootclasspath-checksums mismatch in services.odex"
assert b"compiler-filter\x00speed\x00" in odex_bytes, "compiler-filter=speed missing in services.odex"
assert b"requires-image\x00true\x00" in odex_bytes, "requires-image=true missing in services.odex"
assert b"classpath\x00PCL[/system/framework/com.android.location.provider.jar*" in odex_bytes, "classpath PCL missing in services.odex"
assert b"/system/framework/services.jar" in odex_bytes, "dex_location /system/framework/services.jar missing in services.odex"
print("Verified production services.odex OAT key-value store & checksums cleanly")
VERIFYODEXKV
then
  echo "ERROR: production services.odex OAT header verification failed; aborting without modifying overlay!" >&2
  exit 1
fi

waydroid shell -- /apex/com.android.art/bin/dex2oat64 \
  --dex-file="${CONT_TMP}/services.jar" \
  --dex-location="${CONT_TMP}/services.jar" \
  --oat-file="${CONT_TMP}/verify.odex" \
  --instruction-set=arm64 \
  --instruction-set-features="${ISA_FEATURES}" \
  --compiler-filter=verify \
  --class-loader-context='PCL[/system/framework/com.android.location.provider.jar]' \
  --boot-image="${BOOT_IMG}" \
  --runtime-arg "-Xbootclasspath:${BCP}" \
  --runtime-arg "-Xbootclasspath-locations:${BCP}" \
  --android-root=/system

waydroid shell -- /apex/com.android.art/bin/oatdump \
  --oat-file="${CONT_TMP}/verify.odex" \
  --class-filter=LetterboxUiController \
  --method-filter=overrideOrientationIfNeeded \
  --no-disassemble > "${HOST_TMP}/oat_verify.txt" 2>&1
if ! python3 - "${HOST_TMP}/oat_verify.txt" << 'VERIFYOAT'
from pathlib import Path
import sys
txt = Path(sys.argv[1]).read_text(encoding="utf-8", errors="ignore")
idx_guard = txt.find("mIsOverrideToNosensorOrientationEnabled")
assert idx_guard >= 0, "mIsOverrideToNosensorOrientationEnabled not found in oatdump output"
tail = txt[idx_guard:idx_guard + 2500]
assert "const/4 v0, #-1" in tail, "const/4 v0, #-1 not found after mIsOverrideToNosensorOrientationEnabled"
assert "const/4 v0, #+5" not in tail, "Unexpected const/4 v0, #+5 still present in tail"
print("Verified oatdump bytecode: mIsOverrideToNosensorOrientationEnabled -> const/4 v0, #-1 (UNSPECIFIED)")
VERIFYOAT
then
  echo "ERROR: oatdump verification failed; aborting without modifying overlay!" >&2
  exit 1
fi

echo "=== [3/4] Installing verified overlay files into /var/lib/waydroid/overlay ==="

install -D -m 0644 "${HOST_TMP}/services.patched.jar" "${OUT_JAR}"
install -D -m 0644 "${HOST_TMP}/services.odex" "${OUT_ODEX}"
install -D -m 0644 "${HOST_TMP}/services.vdex" "${OUT_VDEX}"
install -D -m 0644 "${HOST_TMP}/services.art" "${OUT_ART}"

if [[ -f /var/lib/waydroid/waydroid.cfg ]] && ! grep -qE '^\s*mount_overlays\s*=\s*True' /var/lib/waydroid/waydroid.cfg; then
  echo "WARNING: mount_overlays = True was not found in /var/lib/waydroid/waydroid.cfg; Waydroid will ignore overlays unless enabled." >&2
fi

ls -la "${OUT_JAR}" "${OUT_ODEX}" "${OUT_VDEX}" "${OUT_ART}"

echo "=== [4/4] Configuring orientation compat flags for Facebook, Messenger & TikTok ==="
waydroid shell -- sh -c '
  wm fixed-to-user-rotation default
  wm set-ignore-orientation-request true
  for pkg in com.facebook.katana com.facebook.orca com.ss.android.ugc.trill; do
    am compat enable --no-kill 174042936 "$pkg"
    am compat enable --no-kill 254631730 "$pkg"
    am compat enable --no-kill 273509367 "$pkg"
    am compat enable --no-kill 265464455 "$pkg"
    am compat enable --no-kill 265451093 "$pkg"
    am compat reset --no-kill 255940284 "$pkg"
  done
'
echo "Done! Reboot to activate patched services.jar overlay: sudo reboot"
echo "Rollback anytime: sudo rm -rf '${OVERLAY_FW}' && sudo reboot"

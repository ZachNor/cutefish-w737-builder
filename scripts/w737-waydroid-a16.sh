#!/usr/bin/env bash
set -euo pipefail

MODE="install"
PURGE="false"
RESTART_WAYDROID="false"
A16_URL="https://github.com/dragon-waydroid/dragon-waydroid-builds/releases/download/20260412/lineage-23.2-20260412-UNOFFICIAL-waydroid_arm64.zip"

for arg in "$@"; do
  case "${arg}" in
    install|--install)
      MODE="install"
      ;;
    --optimize|optimize)
      MODE="optimize"
      ;;
    --fix-video|fix-video)
      MODE="fix-video"
      ;;
    --purge-a13-backup|purge-a13-backup)
      MODE="purge-a13-backup"
      ;;
    --rollback|rollback)
      MODE="rollback"
      ;;
    --status|status)
      MODE="status"
      ;;
    --purge)
      PURGE="true"
      ;;
    --restart)
      RESTART_WAYDROID="true"
      ;;
    -h|--help)
      echo "Usage: sudo bash $0 [install | --optimize [--restart] | --fix-video | --status | --purge-a13-backup | --rollback [--purge]]"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 2
      ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

BACKUP_DIR="/var/lib/waydroid-backup-a13"
IMAGES_A16_DIR="/etc/waydroid-extra/images"
IMAGES_A16_BAK="/etc/waydroid-extra/images.bak-a16"
DATA_DIR="/home/tablet/.local/share/waydroid/data"
DATA_A13_BAK="/home/tablet/.local/share/waydroid/data.bak-a13"
DATA_A16_BAK="/home/tablet/.local/share/waydroid/data.bak-a16"
CFG_FILE="/var/lib/waydroid/waydroid.cfg"
PROP_FILE="/var/lib/waydroid/waydroid_base.prop"

if [[ "${MODE}" == "status" ]]; then
  echo "=== W737 Waydroid Image & Backup Status ==="
  grep -E '^\s*(images_path|mount_overlays|system_ota|vendor_ota)\s*=' "${CFG_FILE}" 2>/dev/null || echo "(no waydroid.cfg)"
  if [[ -f "${BACKUP_DIR}/.complete" ]]; then
    echo "Android 13 backup: READY (${BACKUP_DIR})"
  else
    echo "Android 13 backup: none"
  fi
  ls -lh "${IMAGES_A16_DIR}" 2>/dev/null || echo "(no /etc/waydroid-extra/images)"
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    echo "=== Running Container Info ==="
    waydroid shell -- sh -c '
      echo "Android release: $(getprop ro.build.version.release) (SDK $(getprop ro.build.version.sdk))"
      echo "Fingerprint: $(getprop ro.build.fingerprint)"
      ls -la /dev/video12 /dev/video13 /dev/video20 /dev/video21 2>/dev/null || true
      echo "--- v4l2_codec2 XML ---"
      ls -la /vendor/etc/media_codecs*v4l2* /vendor/etc/media_codecs_c2* 2>/dev/null || true
      echo "--- Active Media Codec2 / DRM Services ---"
      service list 2>/dev/null | grep -iE "media\.c2|drm" || true
      dumpsys media.player 2>/dev/null | grep -iE "c2\.v4l2|venus" | head -n 30 || true
    '
    echo "--- minigbm HW-video stride alignment ---"
    TMP_CHK="$(mktemp /tmp/w737-minigbm-chk.XXXXXX.so)"
    waydroid shell -- cat /vendor/lib64/libminigbm_gralloc_gbm_mesa.so > "${TMP_CHK}" 2>/dev/null || true
    python3 - "${TMP_CHK}" << 'CHKMINIGBM' || true
import struct, sys
with open(sys.argv[1], "rb") as f:
    d = f.read()
if len(d) < 64 or d[:4] != b"\x7fELF" or d[4] != 2:
    print("minigbm HW-video stride alignment: unknown")
    sys.exit(0)
e_shoff = struct.unpack_from("<Q", d, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", d, 58)
secs = [struct.unpack_from("<IIQQQQI", d, e_shoff + i * e_shentsize) for i in range(e_shnum)]
shstr_off = secs[e_shstrndx][4]
def getstr(b, idx):
    return d[b + idx:d.index(b"\0", b + idx)].decode("latin1")
by_name = {getstr(shstr_off, s[0]): s for s in secs}
if ".dynsym" not in by_name or ".text" not in by_name:
    print("minigbm HW-video stride alignment: unknown")
    sys.exit(0)
dynsym, text = by_name[".dynsym"], by_name[".text"]
dynstr_off = secs[dynsym[6]][4]
sa = ss = 0
for o in range(dynsym[4], dynsym[4] + dynsym[5], 24):
    st_name, _, _, _, st_value, st_size = struct.unpack_from("<IBBHQQ", d, o)
    if getstr(dynstr_off, st_name) == "_Z19gbm_mesa_bo_create2P2bojjjmb":
        sa, ss = st_value, st_size
        break
if not sa or not ss:
    print("minigbm HW-video stride alignment: unknown")
    sys.exit(0)
fo = text[4] + (sa - text[3])
m_imm = {0x1f: 32, 0x3f: 64, 0x7f: 128}
m_and = {(27, 26): 32, (26, 25): 64, (25, 24): 128}
found = []
for off in range(fo, fo + ss - 12, 4):
    i0 = struct.unpack_from("<I", d, off)[0]
    i2 = struct.unpack_from("<I", d, off + 8)[0]
    i3 = struct.unpack_from("<I", d, off + 12)[0]
    if (i0 & 0xffc00000) == 0x11000000 and ((i0 >> 10) & 0xfff) in m_imm and i2 == 0x52802028 and (i3 & 0xffc00000) == 0x12000000:
        a = m_imm[(i0 >> 10) & 0xfff]
        if m_and.get(((i3 >> 16) & 0x3f, (i3 >> 10) & 0x3f)) == a:
            found.append(a)
if len(found) == 1 and found[0] >= 64:
    print(f"minigbm HW-video stride alignment: {found[0]} bytes (OK)")
elif len(found) == 1:
    print(f"minigbm HW-video stride alignment: {found[0]} bytes (UNPATCHED - run --fix-video)")
else:
    print(f"minigbm HW-video stride alignment: unknown (matches={len(found)})")
CHKMINIGBM
    rm -f "${TMP_CHK}"
  else
    echo "Waydroid is not RUNNING; start Waydroid to inspect runtime properties."
  fi
  exit 0
fi

stop_waydroid() {
  waydroid session stop >/dev/null 2>&1 || true
  systemctl stop waydroid-container.service >/dev/null 2>&1 || true
  lxc-stop -P /var/lib/waydroid/lxc -n waydroid -k >/dev/null 2>&1 || true
  sleep 1
}

patch_minigbm_video_stride() {
  local overlay_dir="/var/lib/waydroid/overlay/vendor/lib64"
  local overlay_so="${overlay_dir}/libminigbm_gralloc_gbm_mesa.so"
  local rw_shadow="/var/lib/waydroid/overlay_rw/vendor/lib64/libminigbm_gralloc_gbm_mesa.so"
  local vendor_img="${IMAGES_A16_DIR}/vendor.img"
  local tmp_orig mnt_dir src_so

  tmp_orig="$(mktemp /tmp/w737-minigbm.XXXXXX.so)"
  mnt_dir=""
  cleanup_minigbm_tmp() {
    if [[ -n "${mnt_dir:-}" ]]; then
      umount "${mnt_dir}" >/dev/null 2>&1 || true
      rmdir "${mnt_dir}" >/dev/null 2>&1 || true
      mnt_dir=""
    fi
    rm -f "${tmp_orig:-}" "${overlay_so}.tmp"
  }
  trap cleanup_minigbm_tmp RETURN

  if [[ -f "${vendor_img}" ]]; then
    mnt_dir="$(mktemp -d /tmp/w737-vndmnt.XXXXXX)"
    mount -o ro,loop "${vendor_img}" "${mnt_dir}"
    src_so="${mnt_dir}/lib64/libminigbm_gralloc_gbm_mesa.so"
    if [[ ! -s "${src_so}" ]]; then
      echo "ERROR: ${src_so} missing inside ${vendor_img}" >&2
      return 1
    fi
    cp -f "${src_so}" "${tmp_orig}"
    umount "${mnt_dir}"
    rmdir "${mnt_dir}"
    mnt_dir=""
  elif waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    waydroid shell -- cat /vendor/lib64/libminigbm_gralloc_gbm_mesa.so > "${tmp_orig}"
  else
    echo "ERROR: Neither ${vendor_img} nor running Waydroid container found to read libminigbm_gralloc_gbm_mesa.so" >&2
    return 1
  fi

  if [[ ! -s "${tmp_orig}" ]]; then
    echo "ERROR: Extracted libminigbm_gralloc_gbm_mesa.so is empty" >&2
    return 1
  fi

  mkdir -p "${overlay_dir}"
  rm -f "${rw_shadow}"

  python3 - "${tmp_orig}" "${overlay_so}" << 'PATCHMINIGBM'
import os
import struct
import sys

src_path, dst_path = sys.argv[1], sys.argv[2]
with open(src_path, "rb") as f:
    d = bytearray(f.read())

if len(d) < 64 or d[:4] != b"\x7fELF" or d[4] != 2:
    raise SystemExit("ERROR: Expected ELF64 binary for libminigbm_gralloc_gbm_mesa.so")

e_shoff = struct.unpack_from("<Q", d, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", d, 58)
secs = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link = struct.unpack_from("<IIQQQQI", d, off)
    secs.append((sh_name, sh_type, sh_addr, sh_offset, sh_size, sh_link))

shstr_off = secs[e_shstrndx][3]
def getstr(base, idx):
    end = d.index(b"\x00", base + idx)
    return d[base + idx:end].decode("latin1")

by_name = {getstr(shstr_off, s[0]): s for s in secs}
if ".dynsym" not in by_name or ".text" not in by_name:
    raise SystemExit("ERROR: Missing .dynsym or .text in libminigbm_gralloc_gbm_mesa.so")

dynsym = by_name[".dynsym"]
dynstr_off = secs[dynsym[5]][3]
text = by_name[".text"]

sym_addr = sym_size = 0
for o in range(dynsym[3], dynsym[3] + dynsym[4], 24):
    st_name, st_info, st_other, st_shndx, st_value, st_size = struct.unpack_from("<IBBHQQ", d, o)
    if getstr(dynstr_off, st_name) == "_Z19gbm_mesa_bo_create2P2bojjjmb":
        sym_addr, sym_size = st_value, st_size
        break

if not sym_addr or not sym_size:
    raise SystemExit("ERROR: Symbol _Z19gbm_mesa_bo_create2P2bojjjmb not found")

file_off = text[3] + (sym_addr - text[2])
imm12_to_align = {0x1f: 32, 0x3f: 64, 0x7f: 128}
and_pair_to_align = {(27, 26): 32, (26, 25): 64, (25, 24): 128}

matches = []
for off in range(file_off, file_off + sym_size - 12, 4):
    insn0 = struct.unpack_from("<I", d, off)[0]
    if (insn0 & 0xffc00000) != 0x11000000:
        continue
    imm12 = (insn0 >> 10) & 0xfff
    if imm12 not in imm12_to_align:
        continue
    rd0 = insn0 & 31
    rn0 = (insn0 >> 5) & 31

    insn2 = struct.unpack_from("<I", d, off + 8)[0]
    if insn2 != 0x52802028:  # mov w8, #0x101 (force_linear=true; use_scanout=true in video branch)
        continue

    insn3 = struct.unpack_from("<I", d, off + 12)[0]
    if (insn3 & 0xffc00000) != 0x12000000:
        continue
    rd3 = insn3 & 31
    rn3 = (insn3 >> 5) & 31
    immr = (insn3 >> 16) & 0x3f
    imms = (insn3 >> 10) & 0x3f
    if rd3 != rn0 or rn3 != rd0:
        continue
    a0 = imm12_to_align[imm12]
    a3 = and_pair_to_align.get((immr, imms))
    if a3 != a0:
        continue
    matches.append((off, rd0, rn0, a0, insn0, insn3))

if len(matches) != 1:
    raise SystemExit(f"ERROR: Expected 1 HW-video align site in gbm_mesa_bo_create2, found {len(matches)}")

off, rd0, rn0, cur_align, old_i0, old_i3 = matches[0]
new_i0 = 0x11000000 | (0x7f << 10) | (rn0 << 5) | rd0
new_i3 = 0x12000000 | (25 << 16) | (24 << 10) | (rd0 << 5) | rn0

if cur_align == 128 and old_i0 == new_i0 and old_i3 == new_i3:
    if not os.path.isfile(dst_path):
        tmp_out = dst_path + ".tmp"
        with open(tmp_out, "wb") as f:
            f.write(d)
        os.chmod(tmp_out, 0o644)
        os.chown(tmp_out, 0, 0)
        os.replace(tmp_out, dst_path)
    print(f"libminigbm_gralloc_gbm_mesa.so already patched (align=128) at 0x{off:x}: 0x{new_i0:08x} / 0x{new_i3:08x}")
else:
    struct.pack_into("<I", d, off, new_i0)
    struct.pack_into("<I", d, off + 12, new_i3)
    tmp_out = dst_path + ".tmp"
    with open(tmp_out, "wb") as f:
        f.write(d)
    os.chmod(tmp_out, 0o644)
    os.chown(tmp_out, 0, 0)
    os.replace(tmp_out, dst_path)
    print(f"Patched HW-video width align {cur_align}->128 at 0x{off:x}: 0x{old_i0:08x}->0x{new_i0:08x}, 0x{old_i3:08x}->0x{new_i3:08x}")
PATCHMINIGBM
}

ensure_mount_overlays_cfg() {
  if [[ -f "${CFG_FILE}" ]]; then
    python3 - "${CFG_FILE}" << 'FIXCFG'
from pathlib import Path
import re
import sys

cfg_p = Path(sys.argv[1])
cfg_txt = cfg_p.read_text(encoding="utf-8")
if re.search(r"(?m)^\s*mount_overlays\s*=", cfg_txt):
    cfg_txt = re.sub(r"(?m)^\s*mount_overlays\s*=.*$", "mount_overlays = True", cfg_txt, count=1)
elif "[waydroid]" in cfg_txt:
    cfg_txt = cfg_txt.replace("[waydroid]", "[waydroid]\nmount_overlays = True", 1)
cfg_p.write_text(cfg_txt, encoding="utf-8", newline="\n")
FIXCFG
  fi
}

install_a16_media_and_idc_overlays() {
  ensure_mount_overlays_cfg

  local overlay_etc="/var/lib/waydroid/overlay/vendor/etc"
  local out_xml="${overlay_etc}/media_codecs_v4l2_c2_video.xml"
  local rw_xml="/var/lib/waydroid/overlay_rw/vendor/etc/media_codecs_v4l2_c2_video.xml"
  local vendor_img="${IMAGES_A16_DIR}/vendor.img"
  local tmp_xml mnt_dir src_xml

  tmp_xml="$(mktemp /tmp/w737-c2xml.XXXXXX.xml)"
  mnt_dir=""
  cleanup_c2xml_tmp() {
    if [[ -n "${mnt_dir:-}" ]]; then
      umount "${mnt_dir}" >/dev/null 2>&1 || true
      rmdir "${mnt_dir}" >/dev/null 2>&1 || true
      mnt_dir=""
    fi
    rm -f "${tmp_xml:-}" "${out_xml}.tmp"
  }
  trap cleanup_c2xml_tmp RETURN

  if [[ -f "${vendor_img}" ]]; then
    mnt_dir="$(mktemp -d /tmp/w737-vndxml.XXXXXX)"
    mount -o ro,loop "${vendor_img}" "${mnt_dir}"
    src_xml="${mnt_dir}/etc/media_codecs_v4l2_c2_video.xml"
    if [[ -s "${src_xml}" ]]; then
      cp -f "${src_xml}" "${tmp_xml}"
    fi
    umount "${mnt_dir}"
    rmdir "${mnt_dir}"
    mnt_dir=""
  elif waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    waydroid shell -- cat /vendor/etc/media_codecs_v4l2_c2_video.xml > "${tmp_xml}" 2>/dev/null || true
  fi

  if [[ -s "${tmp_xml}" ]]; then
    mkdir -p "${overlay_etc}"
    rm -f "${rw_xml}"
    grep -v "adaptive-playback" "${tmp_xml}" > "${out_xml}.tmp"
    chmod 0644 "${out_xml}.tmp"
    chown root:root "${out_xml}.tmp"
    mv -f "${out_xml}.tmp" "${out_xml}"
    echo "Updated ${out_xml} (adaptive-playback removed to prevent 480p YouTube fallback)"
  else
    echo "WARNING: Could not read media_codecs_v4l2_c2_video.xml; skipping Codec2 XML overlay" >&2
  fi

  local overlay_idc="/var/lib/waydroid/overlay/vendor/usr/idc"
  local rw_idc="/var/lib/waydroid/overlay_rw/vendor/usr/idc"
  mkdir -p "${overlay_idc}"
  for idc_name in W737_Touch_Proxy.idc W737_S_Pen_Stylus.idc; do
    rm -f "${rw_idc}/${idc_name}"
    cat << 'W737IDC' > "${overlay_idc}/${idc_name}"
touch.deviceType = touchScreen
touch.orientationAware = 1
W737IDC
    chmod 0644 "${overlay_idc}/${idc_name}"
    chown root:root "${overlay_idc}/${idc_name}"
  done
  echo "Installed internal touchScreen .idc configs in ${overlay_idc}"

  local part img_path asound_mnt src_asound tmp_asound out_asound rw_asound
  for part in system vendor; do
    tmp_asound="$(mktemp /tmp/w737-asound.XXXXXX.conf)"
    asound_mnt=""
    img_path="${IMAGES_A16_DIR}/${part}.img"
    if [[ -f "${img_path}" ]]; then
      asound_mnt="$(mktemp -d /tmp/w737-asoundmnt.XXXXXX)"
      if mount -o ro,loop "${img_path}" "${asound_mnt}" 2>/dev/null; then
        for cand in "${asound_mnt}/${part}/etc/asound.conf" "${asound_mnt}/etc/asound.conf"; do
          if [[ -s "${cand}" ]]; then
            cp -f "${cand}" "${tmp_asound}"
            break
          fi
        done
        umount "${asound_mnt}" >/dev/null 2>&1 || true
      fi
      rmdir "${asound_mnt}" >/dev/null 2>&1 || true
      asound_mnt=""
    elif waydroid status 2>/dev/null | grep -qi "RUNNING"; then
      waydroid shell -- cat "/${part}/etc/asound.conf" > "${tmp_asound}" 2>/dev/null || true
    fi

    if [[ -s "${tmp_asound}" ]] && grep -qE '^[[:space:]]*type[[:space:]]+pulse\b' "${tmp_asound}" && ! grep -q "handle_underrun" "${tmp_asound}"; then
      out_asound="/var/lib/waydroid/overlay/${part}/etc/asound.conf"
      rw_asound="/var/lib/waydroid/overlay_rw/${part}/etc/asound.conf"
      mkdir -p "$(dirname "${out_asound}")"
      rm -f "${rw_asound}"
      python3 - "${tmp_asound}" "${out_asound}.tmp" << 'PATCHASOUND'
from pathlib import Path
import re
import sys

src = Path(sys.argv[1]).read_text(encoding="utf-8")
dst = re.sub(r"(?m)^([ \t]*)type[ \t]+pulse\b([^\n]*)$", r"\1type pulse\2\n\1handle_underrun 0", src)
Path(sys.argv[2]).write_text(dst, encoding="utf-8", newline="\n")
PATCHASOUND
      chmod 0644 "${out_asound}.tmp"
      chown root:root "${out_asound}.tmp"
      mv -f "${out_asound}.tmp" "${out_asound}"
      echo "Updated ${out_asound} (added handle_underrun 0 to prevent ALSA PulseAudio XRUN pops)"
    fi
    rm -f "${tmp_asound}"
  done
}

patch_venus_default_60fps() {
  local vdec="/usr/src/gb2-venus-1.0/venus/vdec.c"
  local pm_c="/usr/src/gb2-venus-1.0/venus/pm_helpers.c"
  if [[ ! -f "${vdec}" ]]; then
    echo "Skipping gb2-venus 60fps patch (${vdec} not found)"
    return 0
  fi
  if [[ ! -f "${vdec}.orig-30fps" ]]; then
    cp -a "${vdec}" "${vdec}.orig-30fps"
  fi
  if [[ -f "${pm_c}" && ! -f "${pm_c}.orig-pm" ]]; then
    cp -a "${pm_c}" "${pm_c}.orig-pm"
  fi

  local res
  res="$(python3 - "${vdec}" "${pm_c}" << 'PATCHVENUS60'
from pathlib import Path
import re
import sys

p = Path(sys.argv[1])
pm_p = Path(sys.argv[2])
t = p.read_text(encoding="utf-8")
changed = False

if not re.search(r"inst->fps\s*=\s*60;\r?\n[ \t]+inst->timeperframe\.numerator\s*=\s*1;\r?\n[ \t]+inst->timeperframe\.denominator\s*=\s*60;", t):
    t2, n = re.subn(
        r"([ \t]+)inst->fps\s*=\s*30;(\r?\n)\1inst->timeperframe\.numerator\s*=\s*1;\2\1inst->timeperframe\.denominator\s*=\s*30;",
        r"\1inst->fps = 60;\n\1inst->timeperframe.numerator = 1;\n\1inst->timeperframe.denominator = 60;",
        t,
        count=1,
    )
    if n != 1:
        raise SystemExit(f"ERROR: Expected default 30fps block not found in {p}")
    p.write_text(t2, encoding="utf-8", newline="\n")
    changed = True

if pm_p.is_file():
    pm_txt = pm_p.read_text(encoding="utf-8")
    pm_changed = False
    if "533000000UL" not in pm_txt:
        freq_pat = re.compile(
            r"([ \t]*)\}\s*else\s*\{\r?\n([ \t]*)vpp_freq\s*=\s*mbs_per_sec\s*\*\s*inst->clk_data\.vpp_freq;\r?\n\1\}"
        )
        pm_txt, n_freq = freq_pat.subn(
            r"\1} else {\n\2vpp_freq = mbs_per_sec * inst->clk_data.vpp_freq;\n"
            r"\2if (mbs_per_sec > 489600 && vpp_freq < 533000000UL)\n\2\tvpp_freq = 533000000UL;\n"
            r"\2else if (mbs_per_sec > 244800 && vpp_freq < 380000000UL)\n\2\tvpp_freq = 380000000UL;\n\1}",
            pm_txt,
            count=1,
        )
        if n_freq != 1:
            raise SystemExit(f"ERROR: Expected decode vpp_freq block not found in {pm_p}")
        pm_changed = True
    if "mbs_per_sec *= 2" not in pm_txt:
        bw_pat = re.compile(
            r"([ \t]*mbs_per_sec\s*=\s*load_per_instance\(inst\);)\r?\n([ \t]*mbs_to_bw\(inst,\s*mbs_per_sec,\s*&avg,\s*&peak\);)"
        )
        pm_txt, n_bw = bw_pat.subn(
            r"\1\n\t\tif (inst->session_type == VIDC_SESSION_TYPE_DEC && mbs_per_sec > 244800)\n\t\t\tmbs_per_sec *= 2;\n\2",
            pm_txt,
            count=1,
        )
        if n_bw != 1:
            raise SystemExit(f"ERROR: Expected load_scale_bw loop not found in {pm_p}")
        pm_changed = True
    if pm_changed:
        pm_p.write_text(pm_txt, encoding="utf-8", newline="\n")
        changed = True

print("PATCHED_60" if changed else "ALREADY_60")
PATCHVENUS60
)"
  if [[ "${res}" == "ALREADY_60" ]]; then
    echo "gb2-venus vdec.c/pm_helpers.c already set to 60fps + 533MHz 1440p60 OPP"
    return 0
  fi

  local kver
  kver="$(uname -r)"
  echo "Rebuilding gb2-venus/1.0 DKMS for ${kver} (default decoder FPS 30 -> 60)..."
  dkms remove -m gb2-venus -v 1.0 -k "${kver}" >/dev/null 2>&1 || true
  dkms build -m gb2-venus -v 1.0 -k "${kver}"
  dkms install -m gb2-venus -v 1.0 -k "${kver}" --force
  if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    modprobe -r venus_dec venus_enc venus_core 2>/dev/null || true
    modprobe venus_core || true
    modprobe venus_dec || true
    modprobe venus_enc || true
    chmod 0666 /dev/video12 /dev/video13 2>/dev/null || true
  fi
}

apply_host_audio_no_pop_tuning() {
  mkdir -p /etc/wireplumber/wireplumber.conf.d /etc/pipewire/pipewire.conf.d /etc/pipewire/pipewire-pulse.conf.d /etc/tmpfiles.d
  local audio_cfg_changed=0

  cat << 'WPNOPOP' > /etc/wireplumber/wireplumber.conf.d/51-w737-no-pop.conf.tmp
monitor.alsa.rules = [
  {
    matches = [
      {
        node.name = "~alsa_output.*"
      }
    ]
    actions = {
      update-props = {
        session.suspend-timeout-seconds = 0
        node.pause-on-idle = false
        node.always-process = true
        audio.rate = 48000
        api.alsa.disable-tsched = true
        api.alsa.period-size = 960
        api.alsa.headroom = 1920
        dither.method = "wannamaker3"
        dither.noise = 2
      }
    }
  }
  {
    matches = [
      {
        node.name = "~alsa_input.*"
      }
    ]
    actions = {
      update-props = {
        session.suspend-timeout-seconds = 0
        node.pause-on-idle = false
        audio.rate = 48000
        api.alsa.disable-tsched = true
        api.alsa.period-size = 960
        api.alsa.headroom = 1920
      }
    }
  }
]
WPNOPOP
  if ! cmp -s /etc/wireplumber/wireplumber.conf.d/51-w737-no-pop.conf.tmp /etc/wireplumber/wireplumber.conf.d/51-w737-no-pop.conf; then
    mv -f /etc/wireplumber/wireplumber.conf.d/51-w737-no-pop.conf.tmp /etc/wireplumber/wireplumber.conf.d/51-w737-no-pop.conf
    audio_cfg_changed=1
  else
    rm -f /etc/wireplumber/wireplumber.conf.d/51-w737-no-pop.conf.tmp
  fi

  cat << 'PWAUDIO' > /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp
context.properties = {
  default.clock.rate = 48000
  default.clock.allowed-rates = [ 44100 48000 ]
  default.clock.quantum = 960
  default.clock.min-quantum = 480
  default.clock.max-quantum = 8192
}
PWAUDIO
  if ! cmp -s /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp /etc/pipewire/pipewire.conf.d/51-w737-audio.conf; then
    mv -f /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp /etc/pipewire/pipewire.conf.d/51-w737-audio.conf
    audio_cfg_changed=1
  else
    rm -f /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp
  fi

  cat << 'PWPULSE' > /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf.tmp
pulse.properties = {
  pulse.min.req = 256/48000
  pulse.default.req = 480/48000
  pulse.min.quantum = 480/48000
  pulse.idle.timeout = 0
}
PWPULSE
  if ! cmp -s /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf.tmp /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf; then
    mv -f /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf.tmp /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf
    audio_cfg_changed=1
  else
    rm -f /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf.tmp
  fi

  local pm
  for pm in /sys/devices/platform/sound/*/pmdown_time; do
    [[ -w "${pm}" ]] && echo -1 > "${pm}" 2>/dev/null || true
  done
  cat << 'PMDOWNTF' > /etc/tmpfiles.d/w737-audio-pmdown.conf
w /sys/devices/platform/sound/*/pmdown_time - - - - -1
PMDOWNTF

  if id -u tablet >/dev/null 2>&1; then
    local tablet_uid
    tablet_uid="$(id -u tablet)"
    if [[ -d "/run/user/${tablet_uid}" ]]; then
      if [[ "${audio_cfg_changed}" -eq 1 ]] || ! su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${tablet_uid} systemctl --user is-active --quiet wireplumber" 2>/dev/null; then
        su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${tablet_uid} systemctl --user restart pipewire pipewire-pulse wireplumber" >/dev/null 2>&1 || true
      fi
    fi
  fi
  echo "Applied PipeWire/WirePlumber/ASoC anti-pop audio tuning (disable-tsched + always-process + wannamaker3 dither)"
}

upgrade_camera_vcm_soft_landing() {
  local cam_bin="/usr/local/sbin/w737-camera-ctl"
  if [[ ! -f "${cam_bin}" ]]; then
    echo "Skipping w737-camera-ctl VCM soft-landing upgrade (${cam_bin} not found)"
    return 0
  fi

  if [[ "$(cat /var/lib/w737-camera-focus 2>/dev/null || true)" == "80" ]]; then
    echo 280 > /var/lib/w737-camera-focus
  fi

  local res
  res="$(python3 - "${cam_bin}" << 'UPGCAMVCM'
from pathlib import Path
import py_compile
import sys

p = Path(sys.argv[1])
src = p.read_text(encoding="utf-8")

if "_init_back_vcm_on_ready" in src:
    print("ALREADY_OK")
    sys.exit(0)

old_prefs = (
    'def load_saved_focus() -> int:\n'
    '    try:\n'
    '        return max(0, min(1023, int(FOCUS_FILE.read_text(encoding="utf-8").strip())))\n'
    '    except (OSError, ValueError):\n'
    '        return 400\n\n\n'
    'def load_auto_af() -> bool:\n'
    '    try:\n'
    '        return AUTO_AF_FILE.read_text(encoding="utf-8").strip() != "0"\n'
    '    except OSError:\n'
    '        return True'
)
new_prefs = (
    'def load_saved_focus() -> int:\n'
    '    try:\n'
    '        return max(0, min(1023, int(FOCUS_FILE.read_text(encoding="utf-8").strip())))\n'
    '    except (OSError, ValueError):\n'
    '        return 280\n\n\n'
    'def load_auto_af() -> bool:\n'
    '    try:\n'
    '        return AUTO_AF_FILE.read_text(encoding="utf-8").strip() == "1"\n'
    '    except OSError:\n'
    '        return False'
)

old_vcm_legacy = (
    'def _drive_vcm(subdev: str, focus_val: int) -> bool:\n'
    '    r = subprocess.run(\n'
    '        ["v4l2-ctl", "-d", subdev, "--set-ctrl", f"focus_absolute={focus_val}"],\n'
    '        capture_output=True,\n'
    '        text=True,\n'
    '        timeout=4,\n'
    '        check=False,\n'
    '    )\n'
    '    return r.returncode == 0\n\n\n'
    'def set_focus(val: int) -> dict[str, object]:\n'
    '    subdev = find_vcm_subdev()\n'
    '    if not subdev:\n'
    '        return {"ok": False, "error": "dw9807 VCM not found"}\n'
    '    focus_val = max(0, min(1023, int(val)))\n'
    '    try:\n'
    '        FOCUS_FILE.parent.mkdir(parents=True, exist_ok=True)\n'
    '        FOCUS_FILE.write_text(f"{focus_val}\\n", encoding="utf-8")\n'
    '    except OSError:\n'
    '        pass\n'
    '    r = subprocess.run(\n'
    '        ["v4l2-ctl", "-d", subdev, "--set-ctrl", f"focus_absolute={focus_val}"],\n'
    '        capture_output=True,\n'
    '        text=True,\n'
    '        timeout=4,\n'
    '        check=False,\n'
    '    )\n'
    '    return {"ok": r.returncode == 0, "focus": focus_val, "subdev": subdev, "error": r.stderr.strip()}'
)

old_vcm_v1 = (
    '_VCM_CUR_FOCUS: list[int] = [0]\n\n\n'
    'def _ramp_vcm(\n'
    '    subdev: str,\n'
    '    target_val: int,\n'
    '    max_step: int = 160,\n'
    '    step_delay_s: float = 0.012,\n'
    '    *,\n'
    '    run_fn: object | None = None,\n'
    '    sleep_fn: object | None = None,\n'
    ') -> tuple[bool, str]:\n'
    '    """Step dw9807 focus_absolute smoothly to avoid audible VCM spring clicks."""\n'
    '    target = max(0, min(1023, int(target_val)))\n'
    '    cur = max(0, min(1023, _VCM_CUR_FOCUS[0]))\n'
    '    step = max(1, int(max_step))\n'
    '    runner = run_fn or subprocess.run\n'
    '    sleeper = sleep_fn or time.sleep\n\n'
    '    steps: list[int] = []\n'
    '    pos = cur\n'
    '    while pos != target:\n'
    '        pos = min(target, pos + step) if target > pos else max(target, pos - step)\n'
    '        steps.append(pos)\n'
    '    if not steps:\n'
    '        steps = [target]\n\n'
    '    last_err = ""\n'
    '    for idx, step_val in enumerate(steps):\n'
    '        r = runner(\n'
    '            ["v4l2-ctl", "-d", subdev, "--set-ctrl", f"focus_absolute={step_val}"],\n'
    '            capture_output=True,\n'
    '            text=True,\n'
    '            timeout=4,\n'
    '            check=False,\n'
    '        )\n'
    '        if r.returncode != 0:\n'
    '            return False, (r.stderr or "").strip()\n'
    '        _VCM_CUR_FOCUS[0] = step_val\n'
    '        last_err = (r.stderr or "").strip()\n'
    '        if idx + 1 < len(steps) and step_delay_s > 0:\n'
    '            sleeper(step_delay_s)\n'
    '    return True, last_err\n\n\n'
    'def _drive_vcm(subdev: str, focus_val: int) -> bool:\n'
    '    ok, _ = _ramp_vcm(subdev, focus_val)\n'
    '    return ok\n\n\n'
    'def set_focus(val: int) -> dict[str, object]:\n'
    '    subdev = find_vcm_subdev()\n'
    '    if not subdev:\n'
    '        return {"ok": False, "error": "dw9807 VCM not found"}\n'
    '    focus_val = max(0, min(1023, int(val)))\n'
    '    try:\n'
    '        FOCUS_FILE.parent.mkdir(parents=True, exist_ok=True)\n'
    '        FOCUS_FILE.write_text(f"{focus_val}\\n", encoding="utf-8")\n'
    '    except OSError:\n'
    '        pass\n'
    '    ok, err = _ramp_vcm(subdev, focus_val)\n'
    '    return {"ok": ok, "focus": focus_val, "subdev": subdev, "error": err}'
)

new_vcm = old_vcm_v1.replace(
    '    max_step: int = 160,\n    step_delay_s: float = 0.012,',
    '    max_step: int = 96,\n    step_delay_s: float = 0.032,',
    1,
)

old_stop_legacy = (
    '        if proc is not None and proc.poll() is None:\n'
    '            try:\n'
    '                proc.terminate()\n'
    '                proc.wait(timeout=1.5)\n'
    '            except subprocess.TimeoutExpired:\n'
    '                proc.kill()\n'
    '            except Exception:\n'
    '                pass\n'
    '        subprocess.run(["pkill", "-x", "gst-launch-1.0"], capture_output=True, check=False)\n'
    '        if vcm_fd is not None:\n'
    '            try:\n'
    '                os.close(vcm_fd)\n'
    '            except OSError:\n'
    '                pass'
)

old_stop_v1 = (
    '        if proc is not None and proc.poll() is None:\n'
    '            try:\n'
    '                proc.terminate()\n'
    '                proc.wait(timeout=1.5)\n'
    '            except subprocess.TimeoutExpired:\n'
    '                proc.kill()\n'
    '            except Exception:\n'
    '                pass\n'
    '        subprocess.run(["pkill", "-x", "gst-launch-1.0"], capture_output=True, check=False)\n'
    '        if vcm_fd is not None:\n'
    '            vcm_dev = find_vcm_subdev()\n'
    '            if vcm_dev and _VCM_CUR_FOCUS[0] > 0:\n'
    '                _ramp_vcm(vcm_dev, 0, max_step=160, step_delay_s=0.012)\n'
    '            try:\n'
    '                os.close(vcm_fd)\n'
    '            except OSError:\n'
    '                pass'
)

new_stop = (
    '        # Park VCM to 0 BEFORE stopping gst-launch-1.0, because s5k4h5yc owns the shared VCM power rail.\n'
    '        if vcm_fd is not None:\n'
    '            vcm_dev = find_vcm_subdev()\n'
    '            if vcm_dev and _VCM_CUR_FOCUS[0] > 0:\n'
    '                _ramp_vcm(vcm_dev, 0, max_step=96, step_delay_s=0.032)\n'
    '                time.sleep(0.025)\n'
    '            try:\n'
    '                os.close(vcm_fd)\n'
    '            except OSError:\n'
    '                pass\n'
    '        if proc is not None and proc.poll() is None:\n'
    '            try:\n'
    '                proc.terminate()\n'
    '                proc.wait(timeout=1.5)\n'
    '            except subprocess.TimeoutExpired:\n'
    '                proc.kill()\n'
    '            except Exception:\n'
    '                pass\n'
    '        subprocess.run(["pkill", "-x", "gst-launch-1.0"], capture_output=True, check=False)'
)

old_start = (
    '        vcm_fd: int | None = None\n'
    '        if mode == "back":\n'
    '            vcm_dev = find_vcm_subdev()\n'
    '            if vcm_dev:\n'
    '                try:\n'
    '                    vcm_fd = os.open(vcm_dev, os.O_RDWR)\n'
    '                except OSError:\n'
    '                    vcm_fd = None\n'
    '                set_focus(load_saved_focus())'
)
new_start = (
    '        # Open dw9807 only after s5k4h5yc streams first frame (s5k4h5yc powers the shared VCM rail).\n'
    '        vcm_fd: int | None = None'
)

old_ready_call = (
    '                self.write_v4l_frame(mode, frame)\n'
    '                if just_became_ready and load_auto_af():\n'
    '                    threading.Thread(target=self._auto_af_on_open, args=(gen,), daemon=True).start()'
)
new_ready_call = (
    '                self.write_v4l_frame(mode, frame)\n'
    '                if just_became_ready:\n'
    '                    threading.Thread(target=self._init_back_vcm_on_ready, args=(gen,), daemon=True).start()'
)

old_af_open = '    def _auto_af_on_open(self, gen: int) -> None:'
new_af_open = (
    '    def _init_back_vcm_on_ready(self, gen: int) -> None:\n'
    '        vcm_dev = find_vcm_subdev()\n'
    '        vcm_fd: int | None = None\n'
    '        if vcm_dev:\n'
    '            try:\n'
    '                vcm_fd = os.open(vcm_dev, os.O_RDWR)\n'
    '            except OSError:\n'
    '                vcm_fd = None\n'
    '        with self.lock:\n'
    '            if self.generation != gen or self.active_mode != "back":\n'
    '                if vcm_fd is not None:\n'
    '                    try:\n'
    '                        os.close(vcm_fd)\n'
    '                    except OSError:\n'
    '                        pass\n'
    '                return\n'
    '            if vcm_fd is not None:\n'
    '                self.vcm_fd = vcm_fd\n'
    '        if vcm_dev and vcm_fd is not None:\n'
    '            _VCM_CUR_FOCUS[0] = 0\n'
    '            _ramp_vcm(vcm_dev, load_saved_focus(), max_step=96, step_delay_s=0.032)\n'
    '        if load_auto_af():\n'
    '            self._auto_af_on_open(gen)\n\n'
    '    def _auto_af_on_open(self, gen: int) -> None:'
)

updated = src
if old_prefs in updated:
    updated = updated.replace(old_prefs, new_prefs, 1)
if old_vcm_legacy in updated:
    updated = updated.replace(old_vcm_legacy, new_vcm, 1)
elif old_vcm_v1 in updated:
    updated = updated.replace(old_vcm_v1, new_vcm, 1)
else:
    raise SystemExit(f"ERROR: Expected VCM functions block not found in {p}")

if old_stop_legacy in updated:
    updated = updated.replace(old_stop_legacy, new_stop, 1)
elif old_stop_v1 in updated:
    updated = updated.replace(old_stop_v1, new_stop, 1)
else:
    raise SystemExit(f"ERROR: Expected _stop_pipeline block not found in {p}")

if old_start not in updated or old_ready_call not in updated or old_af_open not in updated:
    raise SystemExit(f"ERROR: Expected _start_pipeline/_reader_loop/_auto_af_on_open block not found in {p}")

updated = (
    updated.replace(old_start, new_start, 1)
    .replace(old_ready_call, new_ready_call, 1)
    .replace(old_af_open, new_af_open, 1)
)
p.write_text(updated, encoding="utf-8", newline="\n")
py_compile.compile(str(p), doraise=True)
print("PATCHED")
UPGCAMVCM
)"
  if [[ "${res}" == "PATCHED" ]]; then
    systemctl restart w737-camera-autod.service >/dev/null 2>&1 || true
    sleep 1
    echo "Upgraded ${cam_bin} with dw9807 VCM soft-landing ramp (eliminates lens snap clicks)"
  else
    echo "${cam_bin} already has dw9807 VCM soft-landing ramp"
  fi
}

upgrade_spen_bridge_usb_hid_support() {
  mkdir -p /etc/udev/rules.d
  cat << 'SPENUDEV' > /etc/udev/rules.d/99-w737-spen.rules
ATTRS{name}=="W737 S Pen Stylus", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="W737 Touch Proxy", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="gb2-volup", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="pm8941_resin", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="Book2 Headset Jack", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="pm8941_pwrkey", ENV{LIBINPUT_IGNORE_DEVICE}="1"
ATTRS{name}=="w737-tablet-switch", ENV{LIBINPUT_IGNORE_DEVICE}="1"
ATTRS{name}=="w9013*", ENV{LIBINPUT_IGNORE_DEVICE}="1"
ATTRS{name}=="hid-over-i2c 06CB:5810*", ENV{LIBINPUT_IGNORE_DEVICE}="1"
SPENUDEV
  chmod 0644 /etc/udev/rules.d/99-w737-spen.rules
  udevadm control --reload-rules >/dev/null 2>&1 || true
  udevadm trigger --subsystem-match=input --action=change >/dev/null 2>&1 || true

  local spen_bin="/usr/local/sbin/w737-spen-bridge"
  if [[ ! -f "${spen_bin}" ]]; then
    echo "Skipping w737-spen-bridge USB HID upgrade (${spen_bin} not found)"
    return 0
  fi

  local res
  res="$(python3 - "${spen_bin}" << 'UPGSPENHID'
from pathlib import Path
import py_compile
import sys

p = Path(sys.argv[1])
src = p.read_text(encoding="utf-8")

marker_dir = '(dir_st.st_uid, dir_st.st_gid) != (1000, 1000)'
marker_cmd = 'chown 1000:1000 /dev/input && chmod 0775 /dev/input'
if marker_dir in src and marker_cmd in src:
    print("ALREADY_OK")
    sys.exit(0)

old_verify = (
    '        if attached == current_map:\n'
    '            all_ok = True\n'
    '            for _, ev_p, mj, mn in nodes:\n'
    '                try:\n'
    '                    c_st = os.stat(f"/proc/{container_pid}/root{ev_p}")\n'
    '                    if not stat.S_ISCHR(c_st.st_mode) or (os.major(c_st.st_rdev), os.minor(c_st.st_rdev)) != (mj, mn):\n'
    '                        all_ok = False\n'
    '                        break\n'
    '                except OSError:\n'
    '                    all_ok = False\n'
    '                    break\n'
    '            if all_ok:\n'
    '                stop_evt.wait(30.0)\n'
    '                continue\n'
    '            attached.clear()\n'
    '            container_pid = None\n\n'
    '        setup_cmds = []\n'
    '        for _, ev_p, mj, mn in nodes:\n'
    '            setup_cmds.append(\n'
    '                f"CUR=$(stat -c \'%t:%T\' {ev_p} 2>/dev/null || true); "\n'
    '                f"EXP=$(printf \'%x:%x\' {mj} {mn}); "\n'
    '                f"if [ ! -c {ev_p} ] || [ \\"$CUR\\" != \\"$EXP\\" ]; then "\n'
    '                f"rm -f {ev_p}; mkdir -p /dev/input; mknod -m 0666 {ev_p} c {mj} {mn}; "\n'
    '                f"else chmod 0666 {ev_p}; fi"\n'
    '            )'
)

new_verify = (
    '        if attached == current_map:\n'
    '            all_ok = True\n'
    '            try:\n'
    '                dir_st = os.stat(f"/proc/{container_pid}/root/dev/input")\n'
    '                if (dir_st.st_uid, dir_st.st_gid) != (1000, 1000) or (dir_st.st_mode & 0o777) != 0o775:\n'
    '                    all_ok = False\n'
    '            except OSError:\n'
    '                all_ok = False\n'
    '            for _, ev_p, mj, mn in nodes:\n'
    '                if not all_ok:\n'
    '                    break\n'
    '                try:\n'
    '                    c_st = os.stat(f"/proc/{container_pid}/root{ev_p}")\n'
    '                    if not stat.S_ISCHR(c_st.st_mode) or (os.major(c_st.st_rdev), os.minor(c_st.st_rdev)) != (mj, mn):\n'
    '                        all_ok = False\n'
    '                        break\n'
    '                except OSError:\n'
    '                    all_ok = False\n'
    '                    break\n'
    '            if all_ok:\n'
    '                stop_evt.wait(30.0)\n'
    '                continue\n'
    '            attached.clear()\n'
    '            container_pid = None\n\n'
    '        setup_cmds = ["mkdir -p /dev/input && chown 1000:1000 /dev/input && chmod 0775 /dev/input"]\n'
    '        for _, ev_p, mj, mn in nodes:\n'
    '            setup_cmds.append(\n'
    '                f"CUR=$(stat -c \'%t:%T\' {ev_p} 2>/dev/null || true); "\n'
    '                f"EXP=$(printf \'%x:%x\' {mj} {mn}); "\n'
    '                f"if [ ! -c {ev_p} ] || [ \\"$CUR\\" != \\"$EXP\\" ]; then "\n'
    '                f"rm -f {ev_p}; mknod -m 0666 {ev_p} c {mj} {mn}; "\n'
    '                f"else chmod 0666 {ev_p}; fi"\n'
    '            )'
)

if old_verify not in src:
    raise SystemExit(f"ERROR: Expected _waydroid_input_watcher block not found in {p}")

updated = src.replace(old_verify, new_verify, 1)
p.write_text(updated, encoding="utf-8", newline="\n")
py_compile.compile(str(p), doraise=True)
print("PATCHED")
UPGSPENHID
)"
  if [[ "${res}" == "PATCHED" ]]; then
    systemctl restart w737-spen-bridge.service >/dev/null 2>&1 || true
    echo "Upgraded ${spen_bin} to keep /dev/input 1000:1000 0775 (enables Wayland USB HID keyboard/mouse)"
  else
    echo "${spen_bin} already preserves /dev/input 1000:1000 0775 for Wayland USB HID"
  fi
}

KIOSK_UPDATED=0

upgrade_waydroid_kiosk_launcher() {
  KIOSK_UPDATED=0
  cat << 'KIOSK' > /usr/local/bin/w737-android-kiosk.tmp
#!/usr/bin/env bash
set -u

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export XDG_CURRENT_DESKTOP="cage"
export WLR_LIBINPUT_NO_DEVICES=1

for _ in $(seq 1 60); do
  if [[ -f /run/w737-fw-just-synced ]]; then
    sleep 2
    continue
  fi
  if [[ -f /var/lib/w737-fw.done && -f /var/lib/waydroid/waydroid.cfg ]]; then
    break
  fi
  sleep 1
done

sudo /usr/local/sbin/w737-waydroid-init || true
systemctl --user start pipewire.socket pipewire-pulse.socket wireplumber.service >/dev/null 2>&1 || true

while true; do
  if [[ -f /run/w737-fw-just-synced ]]; then
    sleep 5
    continue
  fi
  sudo systemctl start waydroid-container.service >/dev/null 2>&1 || true
  cage -s -- /usr/local/bin/w737-waydroid-launch >"${XDG_RUNTIME_DIR:-/tmp}/w737-cage.log" 2>&1 || true
  sleep 3
done
KIOSK
  chmod 0755 /usr/local/bin/w737-android-kiosk.tmp
  if [[ ! -f /usr/local/bin/w737-android-kiosk ]] || ! cmp -s /usr/local/bin/w737-android-kiosk.tmp /usr/local/bin/w737-android-kiosk; then
    mv -f /usr/local/bin/w737-android-kiosk.tmp /usr/local/bin/w737-android-kiosk
    KIOSK_UPDATED=1
  else
    rm -f /usr/local/bin/w737-android-kiosk.tmp
  fi

  cat << 'WDLAUNCH' > /usr/local/bin/w737-waydroid-launch.tmp
#!/usr/bin/env bash
set -u

RT_DIR="${XDG_RUNTIME_DIR:-/tmp}"
SESS_LOG="${RT_DIR}/waydroid-session.log"
TOOLS_LOG="${RT_DIR}/waydroid-tools.log"

waydroid -l "${TOOLS_LOG}" session stop >/dev/null 2>&1 || true

SPLASH_PID=""
if [[ -x /usr/local/bin/w737-boot-splash-ui ]]; then
  /usr/local/bin/w737-boot-splash-ui >/dev/null 2>&1 &
  SPLASH_PID=$!
fi
cleanup_splash() {
  if [[ -n "${SPLASH_PID}" ]]; then
    kill "${SPLASH_PID}" >/dev/null 2>&1 || true
    SPLASH_PID=""
  fi
}
trap cleanup_splash EXIT

PYTHONUNBUFFERED=1 waydroid -l "${TOOLS_LOG}" session start >"${SESS_LOG}" 2>&1 &
SESS_PID=$!

for _ in $(seq 1 90); do
  if ! kill -0 "${SESS_PID}" 2>/dev/null; then
    break
  fi
  if [[ "$(waydroid -l "${TOOLS_LOG}" prop get sys.boot_completed 2>/dev/null | tr -d '\r\n')" == "1" ]]; then
    break
  fi
  sleep 1
done

if kill -0 "${SESS_PID}" 2>/dev/null; then
  waydroid -l "${TOOLS_LOG}" show-full-ui >/dev/null 2>&1 || true
  for _ in $(seq 1 16); do
    if [[ "$(waydroid -l "${TOOLS_LOG}" prop get waydroid.open_windows 2>/dev/null | tr -d '\r\n')" =~ ^[1-9] ]]; then
      break
    fi
    sleep 0.5
  done
  sleep 0.5
  cleanup_splash
  wait "${SESS_PID}" || true
fi
WDLAUNCH
  chmod 0755 /usr/local/bin/w737-waydroid-launch.tmp
  if [[ ! -f /usr/local/bin/w737-waydroid-launch ]] || ! cmp -s /usr/local/bin/w737-waydroid-launch.tmp /usr/local/bin/w737-waydroid-launch; then
    mv -f /usr/local/bin/w737-waydroid-launch.tmp /usr/local/bin/w737-waydroid-launch
    KIOSK_UPDATED=1
  else
    rm -f /usr/local/bin/w737-waydroid-launch.tmp
  fi

  if [[ -f /home/tablet/.bash_profile ]]; then
    if grep -q 'w737-android-kiosk >/dev/null 2>&1' /home/tablet/.bash_profile; then
      sed -i 's|w737-android-kiosk >/dev/null 2>&1|w737-android-kiosk >"${XDG_RUNTIME_DIR:-/tmp}/w737-kiosk.log" 2>\&1|g' /home/tablet/.bash_profile
      KIOSK_UPDATED=1
    elif grep -qE 'exec /usr/local/bin/w737-android-kiosk[[:space:]]*$' /home/tablet/.bash_profile; then
      sed -i 's|exec /usr/local/bin/w737-android-kiosk[[:space:]]*$|exec /usr/local/bin/w737-android-kiosk >"${XDG_RUNTIME_DIR:-/tmp}/w737-kiosk.log" 2>\&1|g' /home/tablet/.bash_profile
      KIOSK_UPDATED=1
    fi
    chown tablet:tablet /home/tablet/.bash_profile 2>/dev/null || true
  fi

  rm -f /tmp/waydroid-session.log /tmp/tools.log
  echo "Upgraded /usr/local/bin/w737-android-kiosk (WLR_LIBINPUT_NO_DEVICES=1) & w737-waydroid-launch (waits on SESS_PID)"
}

apply_host_touch_and_rt_tuning() {
  cat << 'TOUCHUDEV' > /etc/udev/rules.d/99-w737-touch-latency.rules
ACTION=="add|bind", SUBSYSTEM=="i2c", KERNEL=="11-0020|15-0009", ATTR{power/control}="on"
ACTION=="add|bind", SUBSYSTEM=="platform", DRIVER=="geni_se_qup", ATTR{power/control}="on"
ACTION=="add|bind", SUBSYSTEM=="platform", DRIVER=="gi2c", ATTR{power/control}="on"
TOUCHUDEV
  chmod 0644 /etc/udev/rules.d/99-w737-touch-latency.rules
  udevadm control --reload-rules 2>/dev/null || true

  local dev cur _
  for dev in /sys/bus/i2c/devices/11-0020 /sys/bus/i2c/devices/15-0009; do
    [[ -e "${dev}" ]] || continue
    cur="$(readlink -f "${dev}")"
    for _ in 1 2 3 4; do
      if [[ -w "${cur}/power/control" ]]; then
        echo on > "${cur}/power/control" 2>/dev/null || true
      fi
      cur="$(dirname "${cur}")"
    done
  done

  if [[ -f /etc/systemd/system/w737-spen-bridge.service ]]; then
    mkdir -p /etc/systemd/system/w737-spen-bridge.service.d
    cat << 'SPENDROPIN' > /etc/systemd/system/w737-spen-bridge.service.d/rt-priority.conf
[Service]
Nice=-15
OOMScoreAdjust=-900
MemorySwapMax=0
SPENDROPIN
    chmod 0644 /etc/systemd/system/w737-spen-bridge.service.d/rt-priority.conf
    systemctl daemon-reload 2>/dev/null || true
  fi

  local spen_pid cage_pid
  spen_pid="$(pgrep -f "/usr/local/sbin/w737-spen-bridge" | head -n 1 || true)"
  if [[ -n "${spen_pid}" ]]; then
    chrt -f -p 10 "${spen_pid}" >/dev/null 2>&1 || true
    renice -n -15 -p "${spen_pid}" >/dev/null 2>&1 || true
  fi
  cage_pid="$(pgrep -x cage | head -n 1 || true)"
  if [[ -n "${cage_pid}" ]]; then
    renice -n -15 -p "${cage_pid}" >/dev/null 2>&1 || true
  fi
  echo "Applied host zero-latency I2C touch & RT scheduling tuning"
}

upgrade_battery_sync_a16_compat() {
  local bs_bin="/usr/local/sbin/w737-battery-sync"
  if [[ ! -f "${bs_bin}" ]]; then
    echo "Skipping w737-battery-sync A16 compat upgrade (${bs_bin} not found)"
    return 0
  fi

  python3 - "${bs_bin}" << 'UPGBATSYNC'
from pathlib import Path
import py_compile
import re
import sys

p = Path(sys.argv[1])
src = p.read_text(encoding="utf-8")

new_state = 'COMPAT_STATE = Path("/var/lib/waydroid/.w737-compat-applied-v4")'
src, n_state = re.subn(r'COMPAT_STATE\s*=\s*Path\("[^"]+"\)', new_state, src, count=1)
assert n_state == 1, f"COMPAT_STATE not found in {p}"

new_flags = '''COMPAT_FLAGS = (
    "174042936",
    "254631730",
    "273509367",
    "310816437",
)'''
src, n_flags = re.subn(r"COMPAT_FLAGS\s*=\s*\([^)]*\)", new_flags, src, count=1, flags=re.S)
assert n_flags == 1, f"COMPAT_FLAGS not found in {p}"

new_loop = '''    for i in range(0, len(new_pkgs), 6):
        chunk = new_pkgs[i:i + 6]
        cmds = [
            f"cmd activity compat enable --no-kill {flag} {pkg}"
            for pkg in chunk
            for flag in COMPAT_FLAGS
        ] + [
            f"cmd activity compat reset --no-kill {rflag} {pkg}"
            for pkg in chunk
            for rflag in ("OVERRIDE_MIN_ASPECT_RATIO", "265464455", "265451093", "265452344", "255940284", "181136395")
        ]
        try:
            res = subprocess.run(
                ["waydroid", "shell", "--", "sh", "-c", "; ".join(cmds)],
                capture_output=True,
                timeout=25,
                check=False,
            )'''

loop_pat = re.compile(
    r'    for i in range\(0, len\(new_pkgs\), \d+\):\n'
    r'.*?check=False,\n'
    r'            \)',
    flags=re.S,
)
src, n_loop = loop_pat.subn(new_loop, src, count=1)
assert n_loop == 1, f"compat chunk loop not found in {p}"

if "show_ime_with_hard_keyboard 1" not in src:
    old_ime_anchor = '"settings put global enable_non_resizable_multi_window 1"'
    new_ime_anchor = (
        '"settings put global enable_non_resizable_multi_window 1; "\n'
        '                    "settings put secure show_ime_with_hard_keyboard 1"'
    )
    if old_ime_anchor in src:
        src = src.replace(old_ime_anchor, new_ime_anchor, 1)
    else:
        old_ime_anchor2 = '"settings put global enable_non_resizable_multi_window 1; "'
        new_ime_anchor2 = (
            '"settings put global enable_non_resizable_multi_window 1; "\n'
            '                    "settings put secure show_ime_with_hard_keyboard 1; "'
        )
        if old_ime_anchor2 in src:
            src = src.replace(old_ime_anchor2, new_ime_anchor2, 1)

p.write_text(src, encoding="utf-8", newline="\n")
py_compile.compile(str(p), doraise=True)
print(f"Upgraded {p} with Android 16 tablet orientation compat flags")
UPGBATSYNC
  rm -f /var/lib/waydroid/.w737-compat-applied /var/lib/waydroid/.w737-compat-applied-v2 /var/lib/waydroid/.w737-compat-applied-v3 /var/lib/waydroid/.w737-compat-applied-v4
  systemctl restart w737-battery-sync.service >/dev/null 2>&1 || true
}

apply_live_a16_container_tuning() {
  if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    return 0
  fi

  local _
  for _ in $(seq 1 15); do
    if waydroid shell -- sh -c '[ "$(getprop sys.boot_completed | tr -d "\r\n")" = "1" ] && [ "$(cmd user is-user-unlocked 0 2>/dev/null | tr -d "\r\n")" = "true" ]' >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done

  waydroid shell -- sh -c '
    mkdir -p /dev/input && chown 1000:1000 /dev/input && chmod 0775 /dev/input >/dev/null 2>&1 || true
    if pm path com.w737.control >/dev/null 2>&1; then
      dumpsys deviceidle whitelist +com.w737.control >/dev/null 2>&1 || true
      cmd appops set com.w737.control START_FOREGROUND allow >/dev/null 2>&1 || true
      cmd appops set com.w737.control RUN_IN_BACKGROUND allow >/dev/null 2>&1 || true
      cmd appops set com.w737.control RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1 || true
      am start-foreground-service -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || am startservice -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || true
    fi
    for k in window_animation_scale transition_animation_scale animator_duration_scale; do
      settings put global "$k" 0.5 >/dev/null 2>&1 || true
    done
    settings put global force_resizable_activities 1 >/dev/null 2>&1 || true
    settings put global enable_non_resizable_multi_window 1 >/dev/null 2>&1 || true
    settings put secure show_ime_with_hard_keyboard 1 >/dev/null 2>&1 || true
    wm set-ignore-orientation-request true >/dev/null 2>&1 || true
    device_config put activity_manager max_cached_processes 8 >/dev/null 2>&1 || true
    settings put global activity_manager_constants max_cached_processes=8 >/dev/null 2>&1 || true
  ' 2>/dev/null || true

  local -a ext_ev_paths=()
  local ev_sys dev_real bt_bus
  for ev_sys in /sys/class/input/event*; do
    [[ -e "${ev_sys}" ]] || continue
    dev_real="$(readlink -f "${ev_sys}/device" 2>/dev/null || true)"
    bt_bus="$(cat "${ev_sys}/device/id/bustype" 2>/dev/null || true)"
    if [[ "${bt_bus}" == "0005" || "${dev_real}" == */usb* || "${dev_real}" == */bluetooth* ]]; then
      if ! udevadm info -q property -p "${ev_sys}" 2>/dev/null | grep -q 'ID_INPUT_JOYSTICK=1'; then
        ext_ev_paths+=("${ev_sys}")
      fi
    fi
  done
  if (( ${#ext_ev_paths[@]} > 0 )) && waydroid shell -- sh -c '[ ! -p /dev/input/wl_keyboard_events ] && [ ! -p /dev/input/wl_pointer_events ]' 2>/dev/null; then
    for ev_sys in "${ext_ev_paths[@]}"; do
      udevadm trigger --action=remove "${ev_sys}" >/dev/null 2>&1 || true
    done
    sleep 0.3
    for ev_sys in "${ext_ev_paths[@]}"; do
      udevadm trigger --action=add "${ev_sys}" >/dev/null 2>&1 || true
    done
    sleep 0.5
  fi

  if [[ -x /usr/local/sbin/w737-battery-sync ]]; then
    /usr/local/sbin/w737-battery-sync --once-compat >/dev/null 2>&1 || true
  fi
  echo "Applied live Android 16 container tuning (0.5x anim, 8 cached apps, W737 Control whitelist, compat)"
}

if [[ "${MODE}" == "fix-video" ]]; then
  echo "=== [1/3] Ensuring mount_overlays = True in ${CFG_FILE} ==="
  ensure_mount_overlays_cfg

  echo "=== [2/3] Patching minigbm_gbm_mesa HW-video stride alignment (32 -> 128) ==="
  patch_minigbm_video_stride

  echo "=== [3/3] Removing adaptive-playback from c2.v4l2 XML & setting gb2-venus 60fps default ==="
  install_a16_media_and_idc_overlays
  patch_venus_default_60fps
  echo ""
  echo "Video overlays & Venus 60fps tuning ready. Restart Waydroid (or reboot) to apply cleanly."
  exit 0
fi

if [[ "${MODE}" == "optimize" ]]; then
  echo "=== [1/5] Patching minigbm_gbm_mesa HW-video stride + Codec2 XML + .idc overlays ==="
  patch_minigbm_video_stride
  install_a16_media_and_idc_overlays

  echo "=== [2/5] Ensuring gb2-venus default decoder FPS=60 ==="
  patch_venus_default_60fps

  echo "=== [3/5] Applying host audio anti-pop, camera VCM soft-landing, kiosk launcher, USB HID & RT tuning ==="
  apply_host_audio_no_pop_tuning
  upgrade_camera_vcm_soft_landing
  upgrade_waydroid_kiosk_launcher
  upgrade_spen_bridge_usb_hid_support
  apply_host_touch_and_rt_tuning

  echo "=== [4/5] Upgrading w737-battery-sync Android 16 orientation compat ==="
  upgrade_battery_sync_a16_compat

  echo "=== [5/5] Applying live Android 16 container tuning ==="
  systemctl start waydroid-container.service >/dev/null 2>&1 || true
  if [[ "${RESTART_WAYDROID}" == "true" ]] || ! waydroid status 2>/dev/null | grep -qE "Session:[[:space:]]+RUNNING" || ! pgrep -x cage >/dev/null 2>&1; then
    if [[ "${RESTART_WAYDROID}" == "true" ]]; then
      echo "Restarting Waydroid container to activate all overlays cleanly..."
      stop_waydroid
      pkill -x cage 2>/dev/null || true
    else
      echo "Recovering Waydroid Cage session & display..."
    fi
    if [[ "${KIOSK_UPDATED:-0}" == "1" ]] || ! pgrep -f "/usr/local/bin/w737-android-kiosk" >/dev/null 2>&1 || ! pgrep -x cage >/dev/null 2>&1; then
      chvt 1 >/dev/null 2>&1 || true
      systemctl restart getty@tty1.service >/dev/null 2>&1 || true
    else
      pkill -x cage 2>/dev/null || true
    fi
    for _i in $(seq 1 45); do
      sleep 2
      if waydroid status 2>/dev/null | grep -qE "Container:[[:space:]]+RUNNING"; then
        if [[ "$(waydroid shell -- getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')" == "1" ]]; then
          break
        fi
      elif (( _i == 6 )) && ! pgrep -x cage >/dev/null 2>&1; then
        echo "WARNING: cage did not stay running after 12s; recent w737-cage.log:" >&2
        tail -n 25 /run/user/1000/w737-cage.log /tmp/w737-cage.log 2>/dev/null >&2 || true
        break
      fi
    done
    apply_host_touch_and_rt_tuning
  fi
  apply_live_a16_container_tuning
  echo "Android 16 W737 optimization complete!"
  exit 0
fi

if [[ "${MODE}" == "purge-a13-backup" ]]; then
  echo "=== [1/2] Verifying active Android 16 images before deleting Android 13 backup ==="
  if [[ ! -s "${IMAGES_A16_DIR}/system.img" || ! -s "${IMAGES_A16_DIR}/vendor.img" ]]; then
    echo "ERROR: Active Android 16 images missing under ${IMAGES_A16_DIR}. Refusing to delete Android 13 backup!" >&2
    exit 1
  fi
  echo "Root disk usage BEFORE cleanup:"
  df -h /
  for p in "${BACKUP_DIR}" "${DATA_A13_BAK}" "${IMAGES_A16_BAK}"; do
    if [[ -e "${p}" ]]; then
      echo "Found backup: $(du -sh "${p}" 2>/dev/null | awk '{print $1 "\t" $2}')"
    fi
  done

  echo "=== [2/2] Removing old Android 13 backups ==="
  rm -rf "${BACKUP_DIR}" "${DATA_A13_BAK}" "${IMAGES_A16_BAK}"
  sync
  echo "Root disk usage AFTER cleanup:"
  df -h /
  exit 0
fi

if [[ "${MODE}" == "rollback" ]]; then
  echo "=== [1/4] Checking Android 13 backup ==="
  if [[ ! -f "${BACKUP_DIR}/.complete" ]]; then
    echo "ERROR: No complete Android 13 backup found at ${BACKUP_DIR}." >&2
    exit 1
  fi

  echo "=== [2/4] Stopping Waydroid ==="
  stop_waydroid

  echo "=== [3/4] Setting aside Android 16 images & data ==="
  if [[ "${PURGE}" == "true" ]]; then
    rm -rf "${IMAGES_A16_DIR}" "${IMAGES_A16_BAK}" "${DATA_DIR}" "${DATA_A16_BAK}"
  else
    if [[ -d "${IMAGES_A16_DIR}" ]]; then
      rm -rf "${IMAGES_A16_BAK}"
      mv "${IMAGES_A16_DIR}" "${IMAGES_A16_BAK}"
    fi
    if [[ -d "${DATA_DIR}" ]]; then
      rm -rf "${DATA_A16_BAK}"
      mv "${DATA_DIR}" "${DATA_A16_BAK}"
    fi
  fi

  echo "=== [4/4] Restoring original Android 13 config, overlays & data ==="
  rm -rf /var/lib/waydroid/overlay /var/lib/waydroid/lxc /var/lib/waydroid/rootfs "${CFG_FILE}" "${PROP_FILE}"
  for item in waydroid.cfg waydroid_base.prop overlay lxc; do
    if [[ -e "${BACKUP_DIR}/${item}" ]]; then
      cp -a "${BACKUP_DIR}/${item}" /var/lib/waydroid/
    fi
  done
  if [[ -d "${DATA_A13_BAK}" ]]; then
    rm -rf "${DATA_DIR}"
    mv "${DATA_A13_BAK}" "${DATA_DIR}"
  fi

  echo "Rollback to Android 13 complete! Reboot now: sudo reboot"
  exit 0
fi

echo "=== [1/6] Checking PSI & free disk space for Android 16 A/B test ==="
if [[ ! -r /proc/pressure/memory ]]; then
  echo "ERROR: Kernel PSI (/proc/pressure/memory) is missing or disabled. Add 'psi=1' to GRUB cmdline and reboot first." >&2
  exit 1
fi

AVAIL_MB="$(df -Pm / | awk 'NR==2 {print $4}')"
if [[ "${AVAIL_MB}" -lt 5500 ]]; then
  echo "ERROR: Need at least 5500 MiB free on / for A16 archive + images + A13 backup (available: ${AVAIL_MB} MiB)." >&2
  exit 1
fi
echo "Checks OK: PSI active, free space=${AVAIL_MB} MiB"

echo "=== [2/6] Stopping Waydroid & backing up Android 13 losslessly ==="
stop_waydroid

if [[ ! -f "${BACKUP_DIR}/.complete" ]]; then
  mkdir -p "${BACKUP_DIR}"
  for item in waydroid.cfg waydroid_base.prop overlay lxc; do
    if [[ -e "/var/lib/waydroid/${item}" ]]; then
      cp -a "/var/lib/waydroid/${item}" "${BACKUP_DIR}/"
    fi
  done
  if [[ -d "${DATA_DIR}" && ! -e "${DATA_A13_BAK}" ]]; then
    mv "${DATA_DIR}" "${DATA_A13_BAK}"
  fi
  date -Iseconds > "${BACKUP_DIR}/.complete"
  echo "Saved lossless Android 13 backup to ${BACKUP_DIR} & ${DATA_A13_BAK}"
else
  echo "Existing Android 13 backup preserved at ${BACKUP_DIR}"
fi

STAGING="/var/tmp/w737_a16"
cleanup() {
  rm -rf "${STAGING}" /tmp/w737_a16
}
trap cleanup EXIT
rm -rf "${STAGING}" /tmp/w737_a16
mkdir -p "${STAGING}/unpack"

echo "=== [3/6] Downloading dragon-waydroid LineageOS 23.2 (Android 16 ARM64 + Venus v4l2_codec2) ==="
curl -fL --retry 3 "${A16_URL}" -o "${STAGING}/a16.zip"

echo "=== [4/6] Extracting system.img & vendor.img into ${IMAGES_A16_DIR} ==="
if command -v unzip >/dev/null 2>&1; then
  unzip -q -o "${STAGING}/a16.zip" -d "${STAGING}/unpack" </dev/null
else
  python3 -m zipfile -e "${STAGING}/a16.zip" "${STAGING}/unpack"
fi
rm -f "${STAGING}/a16.zip"

SYS_IMG="$(find "${STAGING}/unpack" -maxdepth 4 -type f -name "system.img" | head -n 1)"
VND_IMG="$(find "${STAGING}/unpack" -maxdepth 4 -type f -name "vendor.img" | head -n 1)"
if [[ -z "${SYS_IMG}" || -z "${VND_IMG}" || ! -s "${SYS_IMG}" || ! -s "${VND_IMG}" ]]; then
  echo "ERROR: system.img or vendor.img missing/empty inside downloaded archive." >&2
  exit 1
fi

mkdir -p "${IMAGES_A16_DIR}"
mv -f "${SYS_IMG}" "${IMAGES_A16_DIR}/system.img"
chmod 0644 "${IMAGES_A16_DIR}/system.img"
mv -f "${VND_IMG}" "${IMAGES_A16_DIR}/vendor.img"
chmod 0644 "${IMAGES_A16_DIR}/vendor.img"
rm -rf "${STAGING}/unpack"

echo "=== [5/6] Initializing Waydroid with Android 16 images ==="
rm -rf /var/lib/waydroid/overlay /var/lib/waydroid/rootfs "${CFG_FILE}"
mkdir -p /var/lib/waydroid/overlay
rm -rf "${DATA_DIR}"
mkdir -p "${DATA_DIR}"
if id -u tablet >/dev/null 2>&1; then
  chown tablet:tablet "${DATA_DIR}"
fi

waydroid init -f

python3 - "${CFG_FILE}" "${PROP_FILE}" << 'A16CFG'
from pathlib import Path
import re
import sys

cfg_p = Path(sys.argv[1])
cfg_txt = cfg_p.read_text(encoding="utf-8")
if re.search(r"(?m)^\s*mount_overlays\s*=", cfg_txt):
    cfg_txt = re.sub(r"(?m)^\s*mount_overlays\s*=.*$", "mount_overlays = True", cfg_txt, count=1)
elif "[waydroid]" in cfg_txt:
    cfg_txt = cfg_txt.replace("[waydroid]", "[waydroid]\nmount_overlays = True", 1)
cfg_p.write_text(cfg_txt, encoding="utf-8", newline="\n")

prop_p = Path(sys.argv[2])
lines = prop_p.read_text(encoding="utf-8").splitlines() if prop_p.is_file() else []
desired = {
    "ro.sf.lcd_density": "240",
    "persist.waydroid.multi_windows": "false",
    "persist.waydroid.uevent": "false",
    "persist.waydroid.cursor_on_subsurface": "true",
    "persist.waydroid.width_padding": "0",
    "persist.waydroid.height_padding": "0",
}
out = []
seen = set()
for line in lines:
    if "=" in line and not line.lstrip().startswith("#"):
        k = line.split("=", 1)[0].strip()
        if k in desired:
            out.append(f"{k}={desired[k]}")
            seen.add(k)
            continue
    out.append(line)
for k, v in desired.items():
    if k not in seen:
        out.append(f"{k}={v}")
prop_p.write_text("\n".join(out) + "\n", encoding="utf-8", newline="\n")
A16CFG

echo "=== [6/6] Binding Qualcomm Venus & applying A16 video/touch/compat optimizations ==="
patch_minigbm_video_stride
install_a16_media_and_idc_overlays
patch_venus_default_60fps
apply_host_audio_no_pop_tuning
upgrade_camera_vcm_soft_landing
upgrade_waydroid_kiosk_launcher
upgrade_spen_bridge_usb_hid_support
apply_host_touch_and_rt_tuning
upgrade_battery_sync_a16_compat
cat << 'VENUSUDEV' > /etc/udev/rules.d/99-w737-venus.rules
KERNEL=="video12|video13", MODE="0666"
VENUSUDEV
chmod 0644 /etc/udev/rules.d/99-w737-venus.rules
udevadm control --reload-rules 2>/dev/null || true
chmod 0666 /dev/video12 /dev/video13 2>/dev/null || true

NODES_FILE="/var/lib/waydroid/lxc/waydroid/config_nodes"
if [[ -f "${NODES_FILE}" ]]; then
  for vnode in /dev/video12 /dev/video13 /dev/video20 /dev/video21; do
    rel_node="${vnode#/}"
    if ! grep -qE "^lxc\.mount\.entry\s*=\s*${vnode}\s" "${NODES_FILE}"; then
      echo "lxc.mount.entry = ${vnode} ${rel_node} none bind,create=file,optional 0 0" >> "${NODES_FILE}"
    fi
  done
fi

echo ""
echo "================================================================"
echo "Android 16 (dragon-waydroid + Qualcomm Venus) staged cleanly!"
echo "1. Reboot now: sudo reboot"
echo "2. Check hardware decode status after reboot: ... --status"
echo "3. Instant rollback to Android 13 anytime:    ... --rollback && sudo reboot"
echo "================================================================"

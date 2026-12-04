#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-install}"
WV_COMMIT="7b85318c11a75b3b8ced02ad3085849fe1681395"
WV_BASE_URL="https://raw.githubusercontent.com/khadas/android_vendor_widevine/${WV_COMMIT}"

OVERLAY_VENDOR="/var/lib/waydroid/overlay/vendor"
OUT_BIN="${OVERLAY_VENDOR}/bin/hw/android.hardware.drm-service.widevine"
OUT_MOVE="${OVERLAY_VENDOR}/bin/move_widevine_data.sh"
OUT_VINTF="${OVERLAY_VENDOR}/etc/vintf/manifest/manifest_android.hardware.drm-service.widevine.xml"
OUT_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.drm-service.widevine.rc"
OUT_LIB32="${OVERLAY_VENDOR}/lib/libwvaidl.so"
OUT_LIB64="${OVERLAY_VENDOR}/lib64/libwvaidl.so"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

if [[ "${MODE}" == "--status" ]]; then
  echo "=== W737 Widevine L3 Overlay Files ==="
  ls -la "${OUT_BIN}" "${OUT_MOVE}" "${OUT_VINTF}" "${OUT_RC}" "${OUT_LIB32}" "${OUT_LIB64}" 2>/dev/null || echo "(some or all Widevine L3 overlay files not installed)"
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    echo "=== Waydroid DRM Runtime Status ==="
    waydroid shell -- sh -c '
      echo "PID: $(pidof android.hardware.drm-service.widevine || echo not-running)"
      service check android.hardware.drm.IDrmFactory/widevine || true
      dumpsys media.drm 2>/dev/null | head -n 40 || true
      logcat -d 2>/dev/null | grep -iE "WidevineAidlService|WVCdm|drm-service" | tail -n 25 || true
    '
  else
    echo "Waydroid is not RUNNING; start Waydroid to query live DRM HAL status."
  fi
  exit 0
fi

if [[ "${MODE}" == "--uninstall" ]]; then
  echo "=== Removing W737 Widevine L3 AIDL overlay ==="
  rm -f "${OUT_BIN}" "${OUT_MOVE}" "${OUT_VINTF}" "${OUT_RC}" "${OUT_LIB32}" "${OUT_LIB64}"
  for d in \
    "${OVERLAY_VENDOR}/bin/hw" \
    "${OVERLAY_VENDOR}/etc/vintf/manifest" \
    "${OVERLAY_VENDOR}/etc/init" \
    "${OVERLAY_VENDOR}/lib" \
    "${OVERLAY_VENDOR}/lib64"; do
    rmdir -p --ignore-fail-on-non-empty "${d}" 2>/dev/null || true
  done
  echo "Widevine L3 overlay removed. Reboot to apply cleanly: sudo reboot"
  exit 0
fi

if [[ "${MODE}" != "install" ]]; then
  echo "Usage: sudo bash $0 [install | --status | --uninstall]" >&2
  exit 2
fi

STAGING="/tmp/w737_widevine_l3"
cleanup() {
  rm -rf "${STAGING}"
}
trap cleanup EXIT
rm -rf "${STAGING}"
mkdir -p "${STAGING}/bin/hw" "${STAGING}/etc/vintf" "${STAGING}/lib" "${STAGING}/lib64"

echo "=== [1/4] Downloading pinned ARM64 Android 13 Widevine L3 AIDL prebuilts ==="
fetch_file() {
  local rel="$1"
  local sha="$2"
  local dst="${STAGING}/${rel}"
  curl -fsSL --retry 3 "${WV_BASE_URL}/${rel}" -o "${dst}"
  echo "${sha}  ${dst}" | sha256sum -c -
}

fetch_file "bin/hw/android.hardware.drm-service.widevine" "3398e854555e6f010f4dadf32d6be551e7b3ddb323b05c449034f9c10327114d"
fetch_file "bin/move_widevine_data.sh" "ee029471413ab7d3b2ef71128bf29dba7c80000a342d2d0dc28515e52414a788"
fetch_file "etc/vintf/manifest_android.hardware.drm-service.widevine.xml" "adb34d3287da9c24e2d7cd60ffc2ea47ac7d5076beb5c5059f17ff8d95fccf86"
fetch_file "lib/libwvaidl.so" "8a9e06bf2d9c2ed8d07dc9b9e643d6171ab991fdf6afc91954e26d7a1165d2cc"
fetch_file "lib64/libwvaidl.so" "e29b5bdf3c77d89a926ea917d52711b2a31022cc5a52dc47865a14eef57f2eb2"

echo "=== [2/4] Installing verified Widevine L3 files into ${OVERLAY_VENDOR} ==="
install -D -m 0755 "${STAGING}/bin/hw/android.hardware.drm-service.widevine" "${OUT_BIN}"
install -D -m 0755 "${STAGING}/bin/move_widevine_data.sh" "${OUT_MOVE}"
install -D -m 0644 "${STAGING}/etc/vintf/manifest_android.hardware.drm-service.widevine.xml" "${OUT_VINTF}"
install -D -m 0644 "${STAGING}/lib/libwvaidl.so" "${OUT_LIB32}"
install -D -m 0644 "${STAGING}/lib64/libwvaidl.so" "${OUT_LIB64}"

mkdir -p "$(dirname "${OUT_RC}")"
cat << 'WVRC' > "${OUT_RC}"
on post-fs-data
    mkdir /data/vendor/mediadrm 0770 media mediadrm

on property:init.svc.mediadrm=running
    mkdir /data/vendor/mediadrm 0770 media mediadrm

service vendor.drm-widevine-hal /vendor/bin/hw/android.hardware.drm-service.widevine
    interface aidl android.hardware.drm.IDrmFactory/widevine
    class hal
    user media
    group media mediadrm drmrpc system
WVRC
chmod 0644 "${OUT_RC}"

echo "=== [3/4] Ensuring mount_overlays = True & preparing /data/vendor/mediadrm ==="
WAYDROID_CFG="/var/lib/waydroid/waydroid.cfg"
if [[ -f "${WAYDROID_CFG}" ]]; then
  if ! grep -qE '^\s*mount_overlays\s*=\s*True' "${WAYDROID_CFG}"; then
    python3 - "${WAYDROID_CFG}" << 'CFGOVERLAY'
from pathlib import Path
import re
import sys

p = Path(sys.argv[1])
txt = p.read_text(encoding="utf-8")
if re.search(r"(?m)^\s*mount_overlays\s*=", txt):
    txt = re.sub(r"(?m)^\s*mount_overlays\s*=.*$", "mount_overlays = True", txt, count=1)
elif "[waydroid]" in txt:
    txt = txt.replace("[waydroid]", "[waydroid]\nmount_overlays = True", 1)
else:
    txt += "\n[waydroid]\nmount_overlays = True\n"
p.write_text(txt, encoding="utf-8", newline="\n")
print("Enabled mount_overlays = True in waydroid.cfg")
CFGOVERLAY
  fi
else
  echo "WARNING: ${WAYDROID_CFG} not found; Waydroid overlays require mount_overlays = True once initialized." >&2
fi

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  waydroid shell -- sh -c '
    mkdir -p /data/vendor/mediadrm
    chown media:mediadrm /data/vendor/mediadrm 2>/dev/null || chown 1013:1031 /data/vendor/mediadrm || true
    chmod 0770 /data/vendor/mediadrm
  '
fi

echo "=== [4/4] Installed Widevine L3 AIDL overlay summary ==="
ls -la "${OUT_BIN}" "${OUT_MOVE}" "${OUT_VINTF}" "${OUT_RC}" "${OUT_LIB32}" "${OUT_LIB64}"
echo "Done! Reboot to load /vendor/etc/vintf/manifest & /vendor/etc/init overlay: sudo reboot"
echo "Verify after reboot: sudo bash $0 --status"

#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-install}"
WV_COMMIT="7b85318c11a75b3b8ced02ad3085849fe1681395"
WV_BASE_URL="https://raw.githubusercontent.com/khadas/android_vendor_widevine/${WV_COMMIT}"
WV_A16_COMMIT="2433ecbade28441c0e6f5ae2efbf642821d376bf"
WV_A16_URL="https://raw.githubusercontent.com/TheMuppets/proprietary_vendor_google_tangorpro/${WV_A16_COMMIT}/proprietary/vendor/apex/com.google.android.widevine-13130248.apex"
WV_A16_SHA256="ba0e3533d48a4fccc6a63ba8ee7520cfacae83e0f9332c8b8e5659cab134c092"

OVERLAY_VENDOR="/var/lib/waydroid/overlay/vendor"
RW_VENDOR="/var/lib/waydroid/overlay_rw/vendor"
OUT_BIN="${OVERLAY_VENDOR}/bin/hw/android.hardware.drm-service.widevine"
OUT_MOVE="${OVERLAY_VENDOR}/bin/move_widevine_data.sh"
OUT_VINTF="${OVERLAY_VENDOR}/etc/vintf/manifest/manifest_android.hardware.drm-service.widevine.xml"
OUT_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.drm-service.widevine.rc"
OUT_LIB32="${OVERLAY_VENDOR}/lib/libwvaidl.so"
OUT_LIB64="${OVERLAY_VENDOR}/lib64/libwvaidl.so"
OUT_WV_LIB64_DIR="${OVERLAY_VENDOR}/lib64/widevine"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

if [[ "${MODE}" == "--status" ]]; then
  echo "=== W737 Widevine L3 Overlay Files ==="
  ls -la "${OUT_BIN}" "${OUT_MOVE}" "${OUT_VINTF}" "${OUT_RC}" "${OUT_LIB32}" "${OUT_LIB64}" "${OUT_WV_LIB64_DIR}" 2>/dev/null || echo "(some or all Widevine L3 overlay files not installed)"
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    echo "=== Waydroid DRM Runtime Status ==="
    waydroid shell -- sh -c '
      echo "SDK: $(getprop ro.build.version.sdk)"
      echo "PID: $(pidof android.hardware.drm-service.widevine || echo not-running)"
      service check android.hardware.drm.IDrmFactory/widevine || true
      dumpsys media.drm 2>/dev/null | head -n 40 || true
      logcat -d 2>/dev/null | grep -iE "WidevineAidlService|WVCdm|drm-service|widevine" | tail -n 25 || true
    '
  else
    echo "Waydroid is not RUNNING; start Waydroid to query live DRM HAL status."
  fi
  exit 0
fi

if [[ "${MODE}" == "--uninstall" ]]; then
  echo "=== Removing W737 Widevine L3 AIDL overlay ==="
  rm -rf "${OUT_BIN}" "${OUT_MOVE}" "${OUT_VINTF}" "${OUT_RC}" "${OUT_LIB32}" "${OUT_LIB64}" \
    "${OUT_WV_LIB64_DIR}" \
    "${OVERLAY_VENDOR}/lib64/libaconfig_storage_read_api_cc.so" \
    "${OVERLAY_VENDOR}/lib64/wv_media_drm_flags_c_lib.so" \
    "${RW_VENDOR}/bin/hw/android.hardware.drm-service.widevine" \
    "${RW_VENDOR}/etc/vintf/manifest/manifest_android.hardware.drm-service.widevine.xml" \
    "${RW_VENDOR}/etc/init/android.hardware.drm-service.widevine.rc" \
    "${RW_VENDOR}/lib64/libaconfig_storage_read_api_cc.so" \
    "${RW_VENDOR}/lib64/wv_media_drm_flags_c_lib.so" \
    "${RW_VENDOR}/lib64/widevine"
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
MNT_APEX=""
cleanup() {
  if [[ -n "${MNT_APEX}" ]]; then
    umount "${MNT_APEX}" >/dev/null 2>&1 || true
    rmdir "${MNT_APEX}" >/dev/null 2>&1 || true
  fi
  rm -rf "${STAGING}"
}
trap cleanup EXIT
rm -rf "${STAGING}"
mkdir -p "${STAGING}/bin/hw" "${STAGING}/etc/vintf" "${STAGING}/lib" "${STAGING}/lib64"

detect_android_sdk() {
  local sdk=""
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    sdk="$(waydroid shell -- getprop ro.build.version.sdk 2>/dev/null | tr -dc '0-9' || true)"
  fi
  if [[ -z "${sdk}" && -d /etc/waydroid-extra/images ]]; then
    if [[ -f /etc/waydroid-extra/images/vendor.img ]]; then
      sdk="36"
    fi
  fi
  echo "${sdk:-33}"
}

curl_with_netns() {
  local url="$1"
  local dst="$2"
  local lxc_pid=""
  if [[ ! -d /sys/class/net/wlan0 ]]; then
    if ! grep -qE '^\s*nameserver\s+1\.1\.1\.1\s*$' /etc/resolv.conf 2>/dev/null; then
      printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf 2>/dev/null || true
    fi
    lxc_pid="$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -pH 2>/dev/null | tr -d '[:space:]' || true)"
  fi
  if [[ -n "${lxc_pid}" && "${lxc_pid}" != "0" ]]; then
    if nsenter -t "${lxc_pid}" -n curl -fsSL --retry 3 "${url}" -o "${dst}" 2>/dev/null; then
      return 0
    fi
  fi
  curl -fsSL --retry 3 "${url}" -o "${dst}"
}

SDK_VER="$(detect_android_sdk)"
if [[ "${SDK_VER}" -ge 35 ]]; then
  echo "=== [1/4] Downloading pinned Android 16 ARM64 Widevine L3 APEX (SDK ${SDK_VER}) ==="
  APEX_ZIP="${STAGING}/widevine.apex"
  curl_with_netns "${WV_A16_URL}" "${APEX_ZIP}"
  echo "${WV_A16_SHA256}  ${APEX_ZIP}" | sha256sum -c -

  echo "=== [2/4] Extracting 64-bit Widevine L3 AIDL HAL & libs into ${OVERLAY_VENDOR} ==="
  python3 - "${APEX_ZIP}" "${STAGING}/apex_payload.img" << 'EXAPEX'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    with open(sys.argv[2], "wb") as out:
        out.write(zf.read("apex_payload.img"))
EXAPEX
  MNT_APEX="$(mktemp -d /tmp/w737-wv-mnt.XXXXXX)"
  mount -o ro,loop "${STAGING}/apex_payload.img" "${MNT_APEX}"

  rm -rf \
    "${OUT_LIB32}" "${OUT_LIB64}" "${OUT_MOVE}" "${OUT_WV_LIB64_DIR}" \
    "${RW_VENDOR}/bin/hw/android.hardware.drm-service.widevine" \
    "${RW_VENDOR}/etc/vintf/manifest/manifest_android.hardware.drm-service.widevine.xml" \
    "${RW_VENDOR}/etc/init/android.hardware.drm-service.widevine.rc" \
    "${RW_VENDOR}/lib64/widevine" \
    "${RW_VENDOR}/lib64/libaconfig_storage_read_api_cc.so" \
    "${RW_VENDOR}/lib64/wv_media_drm_flags_c_lib.so"

  install -D -m 0755 "${MNT_APEX}/bin/hw/android.hardware.drm-service.widevine" "${OUT_BIN}"
  mkdir -p "${OUT_WV_LIB64_DIR}" "${OVERLAY_VENDOR}/lib64"
  for so in "${MNT_APEX}"/lib64/*.so; do
    [[ -f "${so}" ]] || continue
    base_so="$(basename "${so}")"
    if [[ "${base_so}" == "liboemcrypto.so" ]]; then
      continue
    fi
    install -m 0644 "${so}" "${OUT_WV_LIB64_DIR}/${base_so}"
  done
  for extra_so in libaconfig_storage_read_api_cc.so wv_media_drm_flags_c_lib.so; do
    if [[ -f "${MNT_APEX}/lib64/${extra_so}" ]]; then
      install -m 0644 "${MNT_APEX}/lib64/${extra_so}" "${OVERLAY_VENDOR}/lib64/${extra_so}"
    fi
  done
  umount "${MNT_APEX}"
  rmdir "${MNT_APEX}"
  MNT_APEX=""

  mkdir -p "$(dirname "${OUT_VINTF}")" "$(dirname "${OUT_RC}")"
  cat << 'WVVINTF' > "${OUT_VINTF}"
<manifest version="1.0" type="device">
    <hal format="aidl">
        <name>android.hardware.drm</name>
        <version>1</version>
        <fqname>IDrmFactory/widevine</fqname>
    </hal>
</manifest>
WVVINTF
  chmod 0644 "${OUT_VINTF}"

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
    setenv LD_LIBRARY_PATH /vendor/lib64/widevine:/vendor/lib64
WVRC
  chmod 0644 "${OUT_RC}"
else
  echo "=== [1/4] Downloading pinned ARM64 Android 13 Widevine L3 AIDL prebuilts ==="
  fetch_file() {
    local rel="$1"
    local sha="$2"
    local dst="${STAGING}/${rel}"
    curl_with_netns "${WV_BASE_URL}/${rel}" "${dst}"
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
fi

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

echo "=== [4/4] Installed Widevine L3 AIDL overlay summary (SDK ${SDK_VER}) ==="
ls -la "${OUT_BIN}" "${OUT_VINTF}" "${OUT_RC}" "${OUT_WV_LIB64_DIR}" "${OUT_LIB64}" 2>/dev/null || true
echo "Restart Waydroid or reboot to load /vendor/etc/vintf/manifest & /vendor/etc/init overlay"
echo "Verify after restart: sudo bash $0 --status"

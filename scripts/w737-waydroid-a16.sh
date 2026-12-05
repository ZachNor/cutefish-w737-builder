#!/usr/bin/env bash
set -euo pipefail

MODE="install"
PURGE="false"
A16_URL="https://github.com/dragon-waydroid/dragon-waydroid-builds/releases/download/20260412/lineage-23.2-20260412-UNOFFICIAL-waydroid_arm64.zip"

for arg in "$@"; do
  case "${arg}" in
    install|--install)
      MODE="install"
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
    -h|--help)
      echo "Usage: sudo bash $0 [install | --status | --rollback [--purge]]"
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

echo "=== [6/6] Binding Qualcomm Venus (/dev/video12, /dev/video13) & camera nodes into LXC ==="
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

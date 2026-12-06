#!/usr/bin/env bash
set -euo pipefail

MODE="full"
INCLUDE_SPEN="false"
INCLUDE_BOOT_POLISH="false"
W737_REF_EXPLICIT="${W737_REF:+1}"
W737_REF="${W737_REF:-main}"
W737_RAW_BASE="${W737_RAW_BASE:-https://raw.githubusercontent.com/ZachNor/cutefish-w737-builder/${W737_REF}/scripts}"

for arg in "$@"; do
  case "${arg}" in
    --upgrade|--upgrade-only)
      MODE="upgrade"
      ;;
    --full|install)
      MODE="full"
      ;;
    --with-spen)
      INCLUDE_SPEN="true"
      ;;
    --with-boot-polish)
      INCLUDE_BOOT_POLISH="true"
      ;;
    -h|--help)
      echo "Usage: sudo bash w737-setup-all.sh [--full | --upgrade] [--with-spen] [--with-boot-polish]"
      echo "Env: W737_REF=<git-ref-or-sha> W737_RAW_BASE=<raw-scripts-url>"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 2
      ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: sudo bash $0 $*" >&2
  exit 1
fi

SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
BUNDLED_DIR="/usr/local/share/w737-scripts"

run_step() {
  local script_name="$1"
  local label="$2"
  shift 2
  echo ""
  echo "================================================================"
  echo ">>> Running: ${label} (${script_name})"
  echo "================================================================"

  local local_path=""
  if [[ -z "${W737_REF_EXPLICIT}" ]]; then
    if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/${script_name}" ]]; then
      local_path="${SCRIPT_DIR}/${script_name}"
    elif [[ -f "${BUNDLED_DIR}/${script_name}" ]]; then
      local_path="${BUNDLED_DIR}/${script_name}"
    fi
  fi

  if [[ -n "${local_path}" ]]; then
    bash "${local_path}" "$@"
  else
    curl -fsSL "${W737_RAW_BASE}/${script_name}" | bash -s -- "$@"
  fi
}

echo "=== Galaxy Book2 W737 AIO Setup (mode=${MODE}, ref=${W737_REF}) ==="

if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  echo "WARNING: Waydroid container is not RUNNING yet. Starting/waiting briefly..."
  systemctl start waydroid-container.service 2>/dev/null || true
  sleep 2
fi

if [[ "${MODE}" == "full" ]]; then
  run_step "w737-vp9-boost.sh" "YouTube 1080p60 VP9 & MediaCodec Tuning"
  run_step "w737-autorotate.sh" "SLPI Sensor Auto-Rotate & Tablet Mode"
  run_step "w737-native-camera-fix.sh" "Native Dual Camera HAL + GPU RGBA_8888"
  run_step "w737-camera-bridge.sh" "Camera Daemon + Contrast Auto-Focus + Pixel Camera PWA"
  run_step "w737-free-orientation.sh" "Android 13 Free-Orientation Backport (FB / Messenger / TikTok)"
  run_step "w737-widevine-l3.sh" "Widevine L3 DRM (Android 13 ARM64 AIDL)"
  run_step "w737-power-tune.sh" "ZRAM lz4 + Power Optimization + Adaptive Auto-Brightness"
  run_step "w737-bluetooth-fix.sh" "Qualcomm WCN3990 Bluetooth A2DP, BLE Mouse & Gamepad Bridge"
  run_step "w737-security-harden.sh" "5-Layer Host Security Hardening (Firewall + SSH + Control Token)"
  run_step "w737-control-upgrade.sh" "W737 Control Dashboard Upgrade (AF / Auto-Brightness / Orientation Manager / Telemetry)"
  run_step "w737-native-hal.sh" "Native C Backlight HAL + Unified CMF Smart Dial AVRCP + Material 3 LocalSocket" --no-restart
  if [[ "${INCLUDE_SPEN}" == "true" ]]; then
    run_step "w737-spen-hover.sh" "S-Pen Hover Cursor Bridge"
  fi
  if [[ "${INCLUDE_BOOT_POLISH}" == "true" ]]; then
    run_step "w737-boot-polish.sh" "2160x1440 HiDPI GRUB & Galaxy Tab Boot Logo"
  fi
else
  run_step "w737-power-tune.sh" "ZRAM lz4 + Power Optimization + Adaptive Auto-Brightness"
  run_step "w737-bluetooth-fix.sh" "Qualcomm WCN3990 Bluetooth A2DP, BLE Mouse & Gamepad Bridge"
  run_step "w737-camera-bridge.sh" "Camera Daemon + Contrast Auto-Focus + Pixel Camera PWA"
  run_step "w737-free-orientation.sh" "Android 13 Free-Orientation Backport (FB / Messenger / TikTok)"
  run_step "w737-widevine-l3.sh" "Widevine L3 DRM (Android 13 ARM64 AIDL)"
  run_step "w737-control-upgrade.sh" "W737 Control Dashboard Upgrade (AF / Auto-Brightness / Orientation Manager / Telemetry)"
  run_step "w737-native-hal.sh" "Native C Backlight HAL + Unified CMF Smart Dial AVRCP + Material 3 LocalSocket" --no-restart
fi

echo ""
echo "================================================================"
echo "ALL STEPS COMPLETED CLEANLY!"
echo "Reboot once to activate all Waydroid overlays & kernel/ZRAM settings:"
echo "  sudo reboot"
echo "================================================================"

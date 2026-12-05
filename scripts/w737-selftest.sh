#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

REPORT_FILE="/tmp/w737-selftest-report.txt"
: > "${REPORT_FILE}"

PASS_CNT=0
WARN_CNT=0
FAIL_CNT=0

log() {
  printf '%s\n' "$*" | tee -a "${REPORT_FILE}"
}

section() {
  log ""
  log "================================================================"
  log "=== $* ==="
  log "================================================================"
}

pass() {
  PASS_CNT=$((PASS_CNT + 1))
  log "[PASS] $*"
}

warn() {
  WARN_CNT=$((WARN_CNT + 1))
  log "[WARN] $*"
}

fail() {
  FAIL_CNT=$((FAIL_CNT + 1))
  log "[FAIL] $*"
}

cleanup() {
  if [[ -x /usr/local/sbin/w737-camera-ctl ]]; then
    /usr/local/sbin/w737-camera-ctl stop >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

WAYDROID_UP=0
if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  WAYDROID_UP=1
fi

section "1. KERNEL, PSI, RTC DUAL-BOOT, ZRAM & POWER"
KVER="$(uname -r)"
log "Kernel: ${KVER}"
if [[ -r /proc/pressure/memory ]]; then
  pass "Kernel PSI active (/proc/pressure/memory present)"
else
  fail "Kernel PSI missing (/proc/pressure/memory absent; add psi=1 to GRUB)"
fi

RTC_LOCAL="$(timedatectl show -p LocalRTC --value 2>/dev/null || tail -n 1 /etc/adjtime 2>/dev/null || echo unknown)"
if [[ "${RTC_LOCAL}" == "yes" || "${RTC_LOCAL}" == "LOCAL" ]]; then
  pass "Hardware RTC set to LOCAL for Windows dual-boot (${RTC_LOCAL})"
else
  warn "Hardware RTC is not LOCAL (${RTC_LOCAL})"
fi

ZRAM_INFO="$(zramctl --noheadings -o NAME,ALGORITHM,DISKSIZE,DATA,COMPR /dev/zram0 2>/dev/null || true)"
SWAPPINESS="$(sysctl -n vm.swappiness 2>/dev/null || echo unknown)"
log "ZRAM: ${ZRAM_INFO:-none} | vm.swappiness=${SWAPPINESS}"
if [[ "${ZRAM_INFO}" == *lz4* && "${SWAPPINESS}" == "60" ]]; then
  pass "ZRAM lz4 & balanced swappiness=60 active"
elif [[ -n "${ZRAM_INFO}" ]]; then
  warn "ZRAM active but suboptimal config: ${ZRAM_INFO} swappiness=${SWAPPINESS}"
else
  fail "No active /dev/zram0 swap device"
fi

log "Memory: $(free -h | awk 'NR==2{print "total="$2" used="$3" avail="$7}') | Load: $(cut -d' ' -f1-3 /proc/loadavg)"
for p in /sys/devices/system/cpu/cpufreq/policy*; do
  [[ -d "${p}" ]] || continue
  log "  $(basename "${p}"): gov=$(cat "${p}/scaling_governor" 2>/dev/null) cur=$(cat "${p}/scaling_cur_freq" 2>/dev/null) max=$(cat "${p}/scaling_max_freq" 2>/dev/null)"
done
MAX_TEMP_C=0
for z in /sys/class/thermal/thermal_zone*; do
  t="$(cat "${z}/temp" 2>/dev/null || echo 0)"
  if [[ "${t}" =~ ^[0-9]+$ && "${t}" -gt 0 && "${t}" -lt 130000 ]]; then
    tc=$((t / 1000))
    [[ "${tc}" -gt "${MAX_TEMP_C}" ]] && MAX_TEMP_C="${tc}"
  fi
done
BAT_CAP="$(cat /sys/class/power_supply/sbs-7-000b/capacity 2>/dev/null || echo '?')"
BAT_ST="$(cat /sys/class/power_supply/sbs-7-000b/status 2>/dev/null || echo '?')"
BAT_MA="$(awk '{printf "%.0f", $1/1000}' /sys/class/power_supply/sbs-7-000b/current_now 2>/dev/null || echo '?')"
log "Thermal peak: ${MAX_TEMP_C}C | Battery: ${BAT_CAP}% (${BAT_ST}, ${BAT_MA} mA)"

section "2. WAYDROID CORE, GRAPHICS & DMA-BUF"
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  A_REL="$(waydroid shell -- getprop ro.build.version.release 2>/dev/null | tr -d '\r' || echo '?')"
  A_SDK="$(waydroid shell -- getprop ro.build.version.sdk 2>/dev/null | tr -d '\r' || echo '?')"
  A_FP="$(waydroid shell -- getprop ro.build.fingerprint 2>/dev/null | tr -d '\r' || echo '?')"
  pass "Waydroid RUNNING (Android ${A_REL}, SDK ${A_SDK})"
  log "Fingerprint: ${A_FP}"
  GLES_LINE="$(waydroid shell -- dumpsys SurfaceFlinger 2>/dev/null | grep -iE 'GLES:|Vulkan:' | head -n 3 || true)"
  log "SurfaceFlinger Graphics: ${GLES_LINE:-unknown}"
  if echo "${GLES_LINE}" | grep -qiE "Adreno|Freedreno|turnip|Mesa"; then
    pass "Hardware GPU acceleration active in SurfaceFlinger"
  else
    warn "Could not confirm hardware GPU string in SurfaceFlinger (${GLES_LINE})"
  fi
else
  fail "Waydroid container is NOT running"
fi

HOST_DMA="$(ls -1 /dev/dma_heap 2>/dev/null | tr '\n' ' ' || true)"
HOST_DRI="$(ls -1 /dev/dri 2>/dev/null | tr '\n' ' ' || true)"
log "Host /dev/dma_heap: ${HOST_DMA:-NONE} | Host /dev/dri: ${HOST_DRI:-NONE}"
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  CONT_DMA="$(waydroid shell -- ls -la /dev/dma_heap 2>/dev/null || echo 'MISSING')"
  CONT_DRI="$(waydroid shell -- ls -la /dev/dri 2>/dev/null || echo 'MISSING')"
  log "Container /dev/dma_heap: $(echo "${CONT_DMA}" | tr '\n' '; ')"
  log "Container /dev/dri: $(echo "${CONT_DRI}" | tr '\n' '; ')"
  if echo "${CONT_DMA}" | grep -q "MISSING" || [[ -z "$(echo "${CONT_DMA}" | grep -E 'system|qcom' || true)" ]]; then
    warn "Container missing /dev/dma_heap heap devices (likely cause of 'missing DMA-BUF support')"
  else
    pass "Container /dev/dma_heap devices present"
  fi
fi

section "3. HARDWARE VIDEO DECODE (qcom-venus + v4l2_codec2)"
if [[ -e /dev/video12 && -e /dev/video13 ]]; then
  pass "Host Venus devices present (/dev/video12 decoder, /dev/video13 encoder)"
else
  fail "Host /dev/video12 or /dev/video13 missing"
fi
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  V12_CONT="$(waydroid shell -- ls -la /dev/video12 /dev/video13 2>/dev/null || echo 'MISSING')"
  log "Container video12/13: $(echo "${V12_CONT}" | tr '\n' ' ')"
  C2_V4L2="$(waydroid shell -- service list 2>/dev/null | grep -i 'IComponentStore/v4l2' || true)"
  DEC_LIST="$(waydroid shell -- dumpsys media.player 2>/dev/null | grep -oE 'c2\.v4l2\.[a-z0-9]+\.(decoder|encoder)' | sort -u | tr '\n' ' ' || true)"
  log "Codec2 V4L2 service: ${C2_V4L2:-NOT FOUND}"
  log "Registered c2.v4l2 codecs: ${DEC_LIST:-NONE}"
  if [[ -n "${C2_V4L2}" && "${DEC_LIST}" == *c2.v4l2.vp9.decoder* ]]; then
    pass "Qualcomm Venus c2.v4l2 hardware decoders registered"
  else
    warn "c2.v4l2 hardware decoders not fully registered"
  fi
fi

section "4. DISPLAY BACKLIGHT & AUTO-BRIGHTNESS"
if [[ -d /sys/class/backlight/w737_bl ]]; then
  CUR_BL="$(cat /sys/class/backlight/w737_bl/brightness)"
  MAX_BL="$(cat /sys/class/backlight/w737_bl/max_brightness)"
  pass "Host backlight w737_bl: ${CUR_BL}/${MAX_BL}"
else
  fail "/sys/class/backlight/w737_bl missing"
fi
if systemctl is-active --quiet w737-autobrightness.service; then
  AB_JSON="$(/usr/local/sbin/w737-autobrightness-ctl status 2>/dev/null || true)"
  pass "w737-autobrightness.service active: ${AB_JSON}"
else
  warn "w737-autobrightness.service is not active"
fi
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  AND_BR="$(waydroid shell -- settings get system screen_brightness 2>/dev/null | tr -d '\r' || echo '?')"
  log "Android screen_brightness setting: ${AND_BR} (no host backlight bridge daemon installed; use W737 Control or bridge)"
fi

section "5. AUDIO & HARDWARE BUTTONS"
TABLET_UID="$(id -u tablet 2>/dev/null || echo 1000)"
SINK_OUT="$(su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${TABLET_UID} wpctl get-volume @DEFAULT_AUDIO_SINK@" 2>/dev/null || true)"
if [[ -n "${SINK_OUT}" ]]; then
  pass "Host PipeWire audio active (${SINK_OUT})"
else
  warn "Host wpctl audio sink unavailable"
fi
if systemctl is-active --quiet w737-button-daemon.service; then
  pass "w737-button-daemon.service active (Power/Volume keys)"
else
  fail "w737-button-daemon.service inactive"
fi
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  AS_PID="$(waydroid shell -- pidof audioserver 2>/dev/null || true)"
  if [[ -n "${AS_PID}" ]]; then
    pass "Android audioserver running (PID ${AS_PID})"
  else
    fail "Android audioserver not running"
  fi
fi

section "6. TOUCH, S-PEN & SLPI AUTO-ROTATE"
for svc in w737-spen-bridge.service w737-autorotate.service; do
  if systemctl is-active --quiet "${svc}"; then
    pass "${svc} active"
  else
    warn "${svc} not active"
  fi
done
if qrtr-lookup 2>/dev/null | awk '$1=="400"{found=1} END{exit !found}'; then
  pass "Qualcomm SLPI sensor service (QRTR 400) reachable"
else
  warn "Qualcomm SLPI QRTR 400 not found"
fi
INPUT_SUMMARY="$(grep -E '^N: Name=' /proc/bus/input/devices 2>/dev/null | tr '\n' '; ' || true)"
log "Input devices: ${INPUT_SUMMARY}"

section "7. DUAL CAMERA & CONTRAST AUTO-FOCUS (HANDS-FREE)"
if systemctl is-active --quiet w737-camera-autod.service; then
  pass "w737-camera-autod.service active"
  FRONT_JSON="$(/usr/local/sbin/w737-camera-ctl start front 2>/dev/null || true)"
  if [[ "${FRONT_JSON}" == *'"ok": true'* ]] && [[ -s /run/w737-camera-frame.jpg ]]; then
    F_SZ="$(stat -c '%s' /run/w737-camera-frame.jpg)"
    pass "Front camera stream captured (${F_SZ} bytes)"
  else
    fail "Front camera capture failed: ${FRONT_JSON}"
  fi

  BACK_JSON="$(/usr/local/sbin/w737-camera-ctl start back 2>/dev/null || true)"
  if [[ "${BACK_JSON}" == *'"ok": true'* ]] && [[ -s /run/w737-camera-frame.jpg ]]; then
    B_SZ="$(stat -c '%s' /run/w737-camera-frame.jpg)"
    pass "Back camera stream captured (${B_SZ} bytes)"
    AF_JSON="$(/usr/local/sbin/w737-camera-ctl autofocus 2>/dev/null || true)"
    if [[ "${AF_JSON}" == *'"ok": true'* ]]; then
      pass "Back camera dw9807 Contrast AF succeeded: ${AF_JSON}"
    else
      warn "Back camera AF returned error: ${AF_JSON}"
    fi
  else
    fail "Back camera capture failed: ${BACK_JSON}"
  fi
  /usr/local/sbin/w737-camera-ctl stop >/dev/null 2>&1 || true
else
  fail "w737-camera-autod.service inactive"
fi
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  CAM_IDS="$(waydroid shell -- dumpsys media.camera 2>/dev/null | grep -E 'Number of camera devices:|Camera [0-9]+:' | tr '\n' '; ' || true)"
  log "Android media.camera: ${CAM_IDS:-none}"
fi

section "8. WI-FI, BLUETOOTH & INTERNET"
WLAN_STATE="$(nmcli -t -f DEVICE,STATE,CONNECTION dev 2>/dev/null | grep '^wlan0:' || echo 'unknown')"
log "Host Wi-Fi: ${WLAN_STATE}"
if curl -fsSI --max-time 5 https://deb.debian.org >/dev/null 2>&1; then
  pass "Host internet HTTPS reachable"
else
  warn "Host HTTPS check failed"
fi
if systemctl is-active --quiet bluetooth.service; then
  pass "Host BlueZ bluetooth.service active (Waydroid shows virtual bridge MAC; manage real BT in W737 Control)"
else
  warn "Host bluetooth.service inactive"
fi
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  if waydroid shell -- ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
    pass "Container internet connectivity working (via waydroid0 bridge; Android Wi-Fi UI blank by design)"
  else
    warn "Container ping 1.1.1.1 failed"
  fi
fi

section "9. W737 CONTROL, FIREWALL & AUTH SECURITY"
if systemctl is-active --quiet w737-device-control.service; then
  pass "w737-device-control.service active"
else
  fail "w737-device-control.service inactive"
fi
if systemctl is-active --quiet w737-firewall.service; then
  pass "w737-firewall.service active"
else
  warn "w737-firewall.service inactive"
fi
if python3 - << 'SELFTEST_HTTP'
import json
from pathlib import Path
import urllib.error
import urllib.request

url = "http://192.168.240.1:8737/api/status"
req_noauth = urllib.request.Request(url, headers={"Host": "192.168.240.1:8737"})
try:
    urllib.request.urlopen(req_noauth, timeout=4)
    raise SystemExit("FAIL: /api/status succeeded without token!")
except urllib.error.HTTPError as e:
    assert e.code == 401, f"Expected 401 without token, got {e.code}"

tok_file = Path("/etc/w737-control.token")
if not tok_file.is_file():
    raise SystemExit("WARN: /etc/w737-control.token missing")
tok = tok_file.read_text(encoding="utf-8").strip()
req_auth = urllib.request.Request(
    url,
    headers={"Host": "192.168.240.1:8737", "X-W737-Token": tok},
)
with urllib.request.urlopen(req_auth, timeout=5) as resp:
    assert resp.status == 200
    data = json.loads(resp.read().decode("utf-8"))
for key in ("wifi", "battery", "camera", "autobrightness", "system", "ssh"):
    assert key in data, f"Missing key {key} in /api/status"
print("HTTP_AUTH_OK:", json.dumps({
    "wifi": data.get("wifi", {}).get("ip"),
    "cam_standby": data.get("camera", {}).get("standby"),
    "zram": data.get("system", {}).get("zram_algo"),
}))
SELFTEST_HTTP
then
  pass "W737 Control auth (401 unauth -> 200 with token) & API schema verified"
else
  warn "W737 Control HTTP check failed (check /etc/w737-control.token or bind)"
fi

section "10. DRM (CLEARKEY / WIDEVINE) ON ANDROID 16"
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  DRM_SVCS="$(waydroid shell -- service list 2>/dev/null | grep -i drm || echo 'none')"
  log "DRM HAL services: $(echo "${DRM_SVCS}" | tr '\n' '; ')"
fi

section "11. DIAGNOSTICS (DMA-BUF / SPEECH / CODEC2 / DMESG)"
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  log "--- logcat DMA-BUF / v4l2_codec2 / Speech / FATAL ---"
  waydroid shell -- logcat -d 2>/dev/null | grep -iE 'dma-buf|dma_heap|dmabuf|v4l2_codec2|SpeechRecognition|googlequicksearchbox|FATAL EXCEPTION' | tail -n 35 | tee -a "${REPORT_FILE}" || true
fi
log "--- host dmesg errors/venus/gpu ---"
dmesg 2>/dev/null | grep -iE 'venus|dma_heap|msm|adreno|gmu|failed|error' | tail -n 15 | tee -a "${REPORT_FILE}" || true

section "12. FINAL SUMMARY"
log "PASS=${PASS_CNT}  WARN=${WARN_CNT}  FAIL=${FAIL_CNT}"
log "Full report saved to ${REPORT_FILE}"
if [[ "${FAIL_CNT}" -gt 0 ]]; then
  exit 1
fi

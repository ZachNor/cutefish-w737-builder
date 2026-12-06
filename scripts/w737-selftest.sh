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

detect_minigbm_align() {
  local tmp_so
  tmp_so="$(mktemp /tmp/w737-minigbm-chk.XXXXXX.so)"
  waydroid shell -- cat /vendor/lib64/libminigbm_gralloc_gbm_mesa.so > "${tmp_so}" 2>/dev/null || true
  python3 - "${tmp_so}" << 'SELFTEST_ALIGN' || true
import struct, sys
with open(sys.argv[1], "rb") as f:
    d = f.read()
if len(d) < 64 or d[:4] != b"\x7fELF" or d[4] != 2:
    print("unknown")
    sys.exit(0)
e_shoff = struct.unpack_from("<Q", d, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", d, 58)
secs = [struct.unpack_from("<IIQQQQI", d, e_shoff + i * e_shentsize) for i in range(e_shnum)]
shstr_off = secs[e_shstrndx][4]
def getstr(b, idx):
    return d[b + idx:d.index(b"\0", b + idx)].decode("latin1")
by_name = {getstr(shstr_off, s[0]): s for s in secs}
if ".dynsym" not in by_name or ".text" not in by_name:
    print("unknown")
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
    print("unknown")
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
print(found[0] if len(found) == 1 else "unknown")
SELFTEST_ALIGN
  rm -f "${tmp_so}"
}

WAYDROID_UP=0
LXC_PID=""
if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  WAYDROID_UP=1
  LXC_PID="$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -pH 2>/dev/null | tr -d '[:space:]' || true)"
fi

section "1. KERNEL, PSI, RTC DUAL-BOOT, ZRAM & POWER"
KVER="$(uname -r)"
log "Kernel: ${KVER}"
VMLINUZ_MAGIC="$(dd if=/boot/efi/w737-boot/vmlinuz bs=2 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n' || true)"
if [[ "${VMLINUZ_MAGIC}" == "4d5a" && -s /boot/efi/w737-boot/vmlinuz.stock ]]; then
  pass "UEFI kernel valid PE/MZ (4d5a) with .stock fallback preserved"
elif [[ "${VMLINUZ_MAGIC}" == "4d5a" ]]; then
  pass "UEFI kernel valid PE/MZ (4d5a)"
elif [[ -f /boot/efi/w737-boot/vmlinuz ]]; then
  warn "UEFI kernel header unexpected (${VMLINUZ_MAGIC:-unknown})"
fi
if [[ -r /sys/devices/platform/soc@0/1d84000.ufshc/clkgate_enable ]]; then
  UFS_CLK="$(cat /sys/devices/platform/soc@0/1d84000.ufshc/clkgate_enable 2>/dev/null || echo '?')"
  if [[ "${UFS_CLK}" == "0" ]]; then
    pass "UFS clkgate_enable=0 safety lock active"
  else
    warn "UFS clkgate_enable=${UFS_CLK} (expected 0 for stability)"
  fi
fi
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

if [[ -f /usr/local/bin/w737-waydroid-launch ]]; then
  if grep -q 'wait "\${SESS_PID}"' /usr/local/bin/w737-waydroid-launch && ! grep -q 'wait "\${UI_PID}"' /usr/local/bin/w737-waydroid-launch; then
    pass "Waydroid Cage launcher waits on SESS_PID (no splash black-screen loop)"
  else
    fail "Waydroid Cage launcher waits on UI_PID (causes boot-loop black screen; run w737-waydroid-a16.sh --optimize)"
  fi
fi
if [[ -f /usr/local/bin/w737-android-kiosk ]]; then
  if grep -q 'WLR_LIBINPUT_NO_DEVICES=1' /usr/local/bin/w737-android-kiosk; then
    pass "Waydroid Cage kiosk sets WLR_LIBINPUT_NO_DEVICES=1 (boots without external USB HID)"
  else
    fail "Waydroid Cage kiosk missing WLR_LIBINPUT_NO_DEVICES=1 (black screen when USB hub unplugged; run w737-waydroid-a16.sh --optimize)"
  fi
fi

HOST_DMA="$(ls -1 /dev/dma_heap 2>/dev/null | tr '\n' ' ' || true)"
HOST_DRI="$(ls -1 /dev/dri 2>/dev/null | tr '\n' ' ' || true)"
log "Host /dev/dma_heap: ${HOST_DMA:-NONE} | Host /dev/dri: ${HOST_DRI:-NONE}"
if [[ -e /dev/dma_heap/system ]]; then
  if [[ ! -e /dev/dma_heap/reserved ]]; then
    pass "Host /dev/dma_heap/system active and CMA reserved node hidden (libcamera-safe)"
  else
    warn "Host /dev/dma_heap/reserved present — may break libcamera; run w737-kernel-dmabuf.sh --udev-only"
  fi
fi
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  CONT_DMA="$(waydroid shell -- ls -la /dev/dma_heap 2>/dev/null || echo 'MISSING')"
  CONT_DRI="$(waydroid shell -- ls -la /dev/dri 2>/dev/null || echo 'MISSING')"
  log "Container /dev/dma_heap: $(echo "${CONT_DMA}" | tr '\n' '; ')"
  log "Container /dev/dri: $(echo "${CONT_DRI}" | tr '\n' '; ')"
  if [[ "${CONT_DRI}" == *renderD128* ]]; then
    if [[ "${CONT_DMA}" != *"MISSING"* ]] && [[ -n "$(echo "${CONT_DMA}" | grep -E 'system|qcom' || true)" ]]; then
      pass "Container /dev/dma_heap & /dev/dri/renderD128 present"
    else
      pass "Container /dev/dri/renderD128 present (DRM GEM fallback active; stock kernel omits /dev/dma_heap)"
    fi
  else
    fail "Container /dev/dri/renderD128 missing"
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
  GRALLOC_IMPL="$(waydroid shell -- getprop ro.hardware.gralloc 2>/dev/null | tr -d '\r' || true)"
  if [[ "${GRALLOC_IMPL}" == "minigbm_gbm_mesa" ]]; then
    ALIGN_DETECTED="$(detect_minigbm_align 2>/dev/null || echo 'unknown')"
    if [[ "${ALIGN_DETECTED}" =~ ^[0-9]+$ && "${ALIGN_DETECTED}" -ge 64 ]]; then
      pass "minigbm_gbm_mesa HW-video stride alignment=${ALIGN_DETECTED}B (Adreno 630 & Venus safe)"
    elif [[ "${ALIGN_DETECTED}" == "32" ]]; then
      warn "minigbm_gbm_mesa HW-video stride alignment=32B (YouTube 480p/2:1 crashes SurfaceFlinger; run w737-waydroid-a16.sh --fix-video)"
    else
      log "minigbm_gbm_mesa HW-video stride alignment: ${ALIGN_DETECTED:-unknown}"
    fi
  fi
  ADAPT_CNT="$(waydroid shell -- grep -c 'adaptive-playback' /vendor/etc/media_codecs_v4l2_c2_video.xml 2>/dev/null | tr -d '\r[:space:]' || true)"
  if [[ "${ADAPT_CNT}" == "0" ]]; then
    pass "c2.v4l2 adaptive-playback disabled (prevents YouTube 480p action.sfr fallback)"
  else
    warn "c2.v4l2 adaptive-playback still present in XML (count=${ADAPT_CNT:-?}; run w737-waydroid-a16.sh --optimize --restart)"
  fi
fi
if [[ -f /usr/src/gb2-venus-1.0/venus/vdec.c ]]; then
  if grep -qE 'inst->fps\s*=\s*60;' /usr/src/gb2-venus-1.0/venus/vdec.c && { [[ ! -f /usr/src/gb2-venus-1.0/venus/pm_helpers.c ]] || grep -q '533000000UL' /usr/src/gb2-venus-1.0/venus/pm_helpers.c; }; then
    pass "gb2-venus default decoder FPS=60 + 533MHz 1440p60 OPP active"
  else
    warn "gb2-venus 60fps or 533MHz 1440p60 OPP missing in vdec.c/pm_helpers.c (run w737-native-hal.sh)"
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
  log "Android screen_brightness setting: ${AND_BR}"
  SVC_OUT="$(waydroid shell -- dumpsys activity services com.w737.control/.BrightnessSyncService 2>/dev/null || true)"
  if [[ "${SVC_OUT}" == *"BrightnessSyncService"* && "${SVC_OUT}" == *"app=ProcessRecord"* ]]; then
    pass "Container com.w737.control/.BrightnessSyncService running (Quick Settings slider synced)"
  else
    warn "Container BrightnessSyncService not running (install W737Control.apk via w737-security-harden.sh)"
  fi
fi
REG_5B="$(awk -F: '$1=="5b" {gsub(/[[:space:]]/, "", $2); print $2; exit}' /sys/kernel/debug/regmap/3-002c/registers 2>/dev/null || true)"
if [[ "${REG_5B}" == "00" ]]; then
  pass "SN65DSI86 eDP output format: 24-bpp (8-bpc True Color, reg 0x5b=00)"
elif [[ "${REG_5B}" == "01" ]]; then
  warn "SN65DSI86 eDP output format: 18-bpp (6-bpc banding, reg 0x5b=01; run w737-display-24bpp.sh)"
else
  log "SN65DSI86 reg 0x5b: ${REG_5B:-unreadable}"
fi

section "5. AUDIO & HARDWARE BUTTONS"
TABLET_UID="$(id -u tablet 2>/dev/null || echo 1000)"
SINK_OUT="$(su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${TABLET_UID} wpctl get-volume @DEFAULT_AUDIO_SINK@" 2>/dev/null || true)"
if [[ -n "${SINK_OUT}" ]]; then
  pass "Host PipeWire audio active (${SINK_OUT})"
  SINK_INSP="$(su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${TABLET_UID} wpctl inspect @DEFAULT_AUDIO_SINK@" 2>/dev/null || true)"
  if grep -q 'pulse\.min\.req = 256/48000' /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf 2>/dev/null \
    && [[ "${SINK_INSP}" == *'session.suspend-timeout-seconds = "0"'* ]] \
    && [[ "${SINK_INSP}" == *'api.alsa.disable-tsched = "true"'* ]] \
    && [[ "${SINK_INSP}" == *'node.always-process = "true"'* ]] \
    && [[ "${SINK_INSP}" == *'dither.noise = "2"'* ]]; then
    pass "PipeWire anti-pop tuning active (disable-tsched, always-process, dither=2, suspend=0)"
  else
    warn "PipeWire anti-pop tuning incomplete (run w737-waydroid-a16.sh --optimize)"
  fi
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
TOUCH_PC="$(cat /sys/bus/i2c/devices/11-0020/power/control 2>/dev/null || echo '?')"
SPEN_PC="$(cat /sys/bus/i2c/devices/15-0009/power/control 2>/dev/null || echo '?')"
if [[ "${TOUCH_PC}" == "on" && "${SPEN_PC}" == "on" ]]; then
  pass "Touch (11-0020) & S-Pen (15-0009) I2C runtime autosuspend disabled (zero wakeup lag)"
else
  warn "Touch/S-Pen I2C power/control=${TOUCH_PC}/${SPEN_PC} (expected on/on; run w737-waydroid-a16.sh --optimize)"
fi
SPEN_PID="$(pgrep -f '/usr/local/sbin/w737-spen-bridge' | head -n 1 || true)"
if [[ -n "${SPEN_PID}" ]]; then
  SPEN_SCHED="$(ps -o cls=,ni= -p "${SPEN_PID}" 2>/dev/null | xargs || true)"
  SPEN_CLS="${SPEN_SCHED%% *}"
  SPEN_NI="${SPEN_SCHED##* }"
  if [[ "${SPEN_CLS}" == "FF" ]] || [[ "${SPEN_NI}" =~ ^-[0-9]+$ && "${SPEN_NI}" -le -10 ]]; then
    pass "w737-spen-bridge high-priority scheduling active (${SPEN_SCHED})"
  else
    warn "w737-spen-bridge priority suboptimal (${SPEN_SCHED}; run w737-waydroid-a16.sh --optimize)"
  fi
fi
if [[ -s /var/lib/waydroid/overlay/vendor/usr/idc/W737_Touch_Proxy.idc ]]; then
  pass "Internal touchScreen .idc overlay staged (W737_Touch_Proxy.idc)"
else
  warn "W737_Touch_Proxy.idc overlay missing (run w737-waydroid-a16.sh --optimize --restart)"
fi
INPUT_SUMMARY="$(grep -E '^N: Name=' /proc/bus/input/devices 2>/dev/null | tr '\n' '; ' || true)"
log "Input devices: ${INPUT_SUMMARY}"
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  ACCEL_ROT="$(waydroid shell -- settings get system accelerometer_rotation 2>/dev/null | tr -d '\r' || echo '?')"
  USER_ROT="$(waydroid shell -- settings get system user_rotation 2>/dev/null | tr -d '\r' || echo '?')"
  WM_SIZE="$(waydroid shell -- wm size 2>/dev/null | tr -d '\r' | tr '\n' '; ' || echo '?')"
  WM_DENS="$(waydroid shell -- wm density 2>/dev/null | tr -d '\r' | tr '\n' '; ' || echo '?')"
  WM_IGN="$(waydroid shell -- wm get-ignore-orientation-request 2>/dev/null | tr -d '\r' || echo '?')"
  ANIM_WIN="$(waydroid shell -- settings get global window_animation_scale 2>/dev/null | tr -d '\r' || echo '?')"
  MAX_CACHED="$(waydroid shell -- settings get global activity_manager_constants 2>/dev/null | tr -d '\r' || echo '?')"
  log "Container display: accel_rot=${ACCEL_ROT} user_rot=${USER_ROT} | ${WM_SIZE}${WM_DENS}ignore_orient=${WM_IGN}"
  if [[ "${WM_IGN}" == *true* ]]; then
    pass "Android ignoreOrientationRequest enabled (tablet landscape friendly)"
  else
    warn "Android ignoreOrientationRequest not true (${WM_IGN})"
  fi
  if [[ "${ANIM_WIN}" == "0.5" || "${ANIM_WIN}" == "0.85" ]]; then
    pass "Container animation scale tuned (${ANIM_WIN}x)"
  else
    warn "Container window_animation_scale=${ANIM_WIN} (run w737-waydroid-a16.sh --optimize)"
  fi
  if [[ "${MAX_CACHED}" == *max_cached_processes=8* ]]; then
    pass "ActivityManager max_cached_processes=8 tuned for 3.5 GiB RAM"
  else
    warn "ActivityManager max_cached_processes not tuned (${MAX_CACHED})"
  fi
  if systemctl is-active --quiet w737-battery-sync.service && grep -q "265464455" /usr/local/sbin/w737-battery-sync 2>/dev/null; then
    pass "w737-battery-sync active with A16 tablet orientation compat flags"
  else
    warn "w737-battery-sync missing A16 compat flags (run w737-waydroid-a16.sh --optimize)"
  fi
  DEV_INPUT_STAT="$(waydroid shell -- stat -c '%u:%g:%a' /dev/input 2>/dev/null | tr -d '\r' || echo '?')"
  if [[ "${DEV_INPUT_STAT}" == "1000:1000:775" || "${DEV_INPUT_STAT}" == "1000:1000:777" ]]; then
    pass "Container /dev/input owner/perms (${DEV_INPUT_STAT}) ready for Wayland USB HID pipes"
  elif [[ "${DEV_INPUT_STAT}" == "0:0:755" ]]; then
    fail "Container /dev/input owned by root (${DEV_INPUT_STAT}); blocks composer wl_keyboard/wl_pointer FIFOs"
  else
    warn "Container /dev/input owner/perms unexpected (${DEV_INPUT_STAT})"
  fi
  IME_HARD_KB="$(waydroid shell -- settings get secure show_ime_with_hard_keyboard 2>/dev/null | tr -d '\r' || echo '?')"
  if [[ "${IME_HARD_KB}" == "1" ]]; then
    pass "Android show_ime_with_hard_keyboard=1 enabled (OSK works with 2.4G dongle/hub)"
  else
    warn "Android show_ime_with_hard_keyboard=${IME_HARD_KB} (run w737-waydroid-a16.sh --optimize)"
  fi
  EXT_HID_FOUND=0
  JOYSTICK_FOUND=0
  JOYSTICK_EV=""
  for ev_sys in /sys/class/input/event*; do
    [[ -e "${ev_sys}" ]] || continue
    ev_real="$(readlink -f "${ev_sys}/device" 2>/dev/null || true)"
    ev_bus="$(cat "${ev_sys}/device/id/bustype" 2>/dev/null || true)"
    if [[ "${ev_bus}" == "0005" || "${ev_real}" == */usb* || "${ev_real}" == */bluetooth* ]]; then
      if udevadm info -q property -p "${ev_sys}" 2>/dev/null | grep -q 'ID_INPUT_JOYSTICK=1'; then
        JOYSTICK_FOUND=1
        JOYSTICK_EV="/dev/input/${ev_sys##*/}"
      else
        EXT_HID_FOUND=1
      fi
    fi
  done
  if [[ "${EXT_HID_FOUND}" -eq 1 ]]; then
    WL_PIPES="$(waydroid shell -- sh -c 'for p in /dev/input/wl_keyboard_events /dev/input/wl_pointer_events; do [ -p "$p" ] && printf "%s " "${p##*/}"; done' 2>/dev/null || true)"
    INPUT_DUMP="$(waydroid shell -- dumpsys input 2>/dev/null || true)"
    if [[ -n "${WL_PIPES}" ]] && printf '%s\n' "${INPUT_DUMP}" | grep -qE 'wayland_keyboard|wayland_pointer|wl_keyboard_events|wl_pointer_events'; then
      pass "External USB/BT HID bridged via Wayland pipes (${WL_PIPES%% })"
    else
      warn "External USB/BT HID connected on host, but Wayland pipes/EventHub missing (pipes='${WL_PIPES:-none}'; run w737-waydroid-a16.sh --optimize --restart)"
    fi
  fi
  if [[ "${JOYSTICK_FOUND}" -eq 1 ]]; then
    if waydroid shell -- test -c "${JOYSTICK_EV}" 2>/dev/null && waydroid shell -- dumpsys input 2>/dev/null | grep -qE "Path:.*${JOYSTICK_EV}|gamepad|Joystick|Gamepad|Controller|Xbox|Wireless"; then
      pass "External USB/BT Gamepad bridged into Waydroid EventHub (${JOYSTICK_EV})"
    else
      warn "Host Gamepad ${JOYSTICK_EV} present, but not bridged into Waydroid yet (run w737-bluetooth-fix.sh)"
    fi
  fi
fi

section "7. DUAL CAMERA & CONTRAST AUTO-FOCUS (HANDS-FREE)"
if systemctl is-active --quiet w737-camera-autod.service; then
  pass "w737-camera-autod.service active"
  if [[ -f /usr/local/sbin/w737-camera-autod ]] && ! grep -q "lxc-device" /usr/local/sbin/w737-camera-autod; then
    pass "w737-camera-autod LXC 6 cgroup2 boot-safe (no lxc-device race)"
  else
    warn "w737-camera-autod still references lxc-device (update w737-camera-bridge.sh)"
  fi
  if [[ -f /usr/local/sbin/w737-camera-ctl ]] && grep -q "_ramp_vcm" /usr/local/sbin/w737-camera-ctl; then
    pass "Back camera dw9807 VCM soft-landing ramp active (anti-click)"
  else
    warn "Back camera dw9807 VCM lacks soft-landing ramp (run w737-waydroid-a16.sh --optimize)"
  fi
  FRONT_JSON="$(/usr/local/sbin/w737-camera-ctl start front 2>/dev/null || true)"
  if [[ "${FRONT_JSON}" == *'"ok": true'* ]] && [[ -s /run/w737-camera-frame.jpg ]]; then
    F_SZ="$(stat -c '%s' /run/w737-camera-frame.jpg)"
    pass "Front camera stream captured (${F_SZ} bytes)"
    if [[ "${WAYDROID_UP}" -eq 1 ]]; then
      VDEV_CONT="$(waydroid shell -- ls -laZ /dev/video20 /dev/video21 2>/dev/null | tr '\n' '; ' || true)"
      log "Container video20/21 SELinux/perm: ${VDEV_CONT:-missing}"
    fi
    if command -v v4l2-ctl >/dev/null 2>&1; then
      V21_FMT="$((v4l2-ctl -d /dev/video21 --get-fmt-video-out 2>/dev/null || v4l2-ctl -d /dev/video21 --all 2>/dev/null) | grep -E 'Pixel Format|Width/Height|Frames per second|Format Video' | head -n 6 | tr '\n' '; ' || true)"
      log "Host /dev/video21 format: ${V21_FMT:-unknown}"
    fi
  else
    fail "Front camera capture failed: ${FRONT_JSON}"
  fi

  BACK_JSON="$(/usr/local/sbin/w737-camera-ctl start back 2>/dev/null || true)"
  if [[ "${BACK_JSON}" == *'"ok": true'* ]] && [[ -s /run/w737-camera-frame.jpg ]]; then
    B_SZ="$(stat -c '%s' /run/w737-camera-frame.jpg)"
    pass "Back camera stream captured (${B_SZ} bytes)"
    PREV_FOCUS=""
    [[ -f /var/lib/w737-camera-focus ]] && PREV_FOCUS="$(cat /var/lib/w737-camera-focus 2>/dev/null || true)"
    AF_JSON="$(/usr/local/sbin/w737-camera-ctl autofocus 2>/dev/null || true)"
    if [[ "${AF_JSON}" == *'"ok": true'* ]]; then
      pass "Back camera dw9807 Contrast AF succeeded: ${AF_JSON}"
    else
      warn "Back camera AF returned error: ${AF_JSON}"
    fi
    if [[ -n "${PREV_FOCUS}" && "${PREV_FOCUS}" != "80" ]]; then
      echo "${PREV_FOCUS}" > /var/lib/w737-camera-focus
    else
      echo 280 > /var/lib/w737-camera-focus
    fi
  else
    fail "Back camera capture failed: ${BACK_JSON}"
  fi
  /usr/local/sbin/w737-camera-ctl stop >/dev/null 2>&1 || true
else
  fail "w737-camera-autod.service inactive"
fi
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  CAM_DUMP="$(waydroid shell -- dumpsys media.camera 2>/dev/null || true)"
  CAM_SUMMARY="$(printf '%s\n' "${CAM_DUMP}" | grep -E 'Number of camera devices:|Camera [0-9]+:|Provider|external|video2|Facing|Active Camera' | head -n 40 || true)"
  log "--- Container dumpsys media.camera summary ---"
  if [[ -n "${CAM_SUMMARY}" ]]; then
    printf '%s\n' "${CAM_SUMMARY}" | tee -a "${REPORT_FILE}"
  else
    log "(empty dumpsys media.camera output)"
  fi
  CAM_CNT="$(printf '%s\n' "${CAM_DUMP}" | sed -n 's/.*Number of camera devices:\s*\([0-9][0-9]*\).*/\1/p' | head -n 1)"
  if [[ "${CAM_CNT:-0}" -ge 2 ]]; then
    pass "Android media.camera reports ${CAM_CNT} camera device(s)"
  else
    fail "Android media.camera reports ${CAM_CNT:-0} camera device(s) (expected >=2)"
  fi
  if printf '%s\n' "${CAM_DUMP}" | grep -qE '(Camera|Device)\s+120\b|/dev/video20' && printf '%s\n' "${CAM_DUMP}" | grep -qE '(Camera|Device)\s+121\b|/dev/video21'; then
    pass "Android camera IDs 120/121 match w737-camera-autod"
  else
    warn "Android camera IDs differ from 120/121 (check dumpsys media.camera output above; w737-camera-autod trigger may not match!)"
  fi
  if waydroid shell -- sh -c '[ -s /vendor/lib/libw737_camfix.so ] && [ -s /vendor/lib64/libminigbm_gralloc_w737_fix.so ] && grep -q "libw737_camfix.so" /vendor/etc/init/android.hardware.camera.provider@2.7-external-service.rc' 2>/dev/null; then
    pass "Native camera RGBA_8888 HAL & minigbm shims active (libw737_camfix.so + libminigbm_gralloc_w737_fix.so)"
  else
    warn "Native camera RGBA_8888 HAL overlays missing (Aperture viewfinder may crash; run w737-native-camera-fix.sh --restart)"
  fi
  if waydroid shell -- pm path org.lineageos.aperture >/dev/null 2>&1; then
    if waydroid shell -- pm path org.lineageos.aperture.auto_generated_rro_vendor__ >/dev/null 2>&1; then
      pass "Aperture aux-camera config overlay active (config_enableAuxCameras=true for ID 120/121)"
    else
      warn "Aperture aux-camera RRO missing (Aperture shows 'No camera found'; run w737-native-camera-fix.sh --aperture-only)"
    fi
  fi

  log "--- Container camera/graphics HAL processes ---"
  (waydroid shell -- ps -A 2>/dev/null | grep -iE 'camera|allocator|composer' || true) | tee -a "${REPORT_FILE}"

  log "--- Container camera & gralloc vendor files ---"
  (waydroid shell -- sh -c 'ls -la /vendor/bin/hw/*camera* /vendor/bin/hw/*allocator* /vendor/lib/*camera*external* /vendor/lib64/*camera*external* /vendor/lib/hw/*mapper* /vendor/lib64/hw/*mapper* /vendor/etc/init/*camera* /vendor/etc/external_camera_config.xml /vendor/lib/libw737_camfix.so /vendor/lib64/libminigbm_gralloc_w737_fix.so 2>/dev/null || true') | tee -a "${REPORT_FILE}"

  EXT_CFG="$(waydroid shell -- cat /vendor/etc/external_camera_config.xml 2>/dev/null | head -n 45 || true)"
  if [[ -n "${EXT_CFG}" ]]; then
    log "--- /vendor/etc/external_camera_config.xml ---"
    printf '%s\n' "${EXT_CFG}" | tee -a "${REPORT_FILE}"
  fi

  log "--- Host journalctl w737-camera-autod (last 20 lines) ---"
  (journalctl -u w737-camera-autod.service -n 20 --no-pager 2>/dev/null || true) | tee -a "${REPORT_FILE}"

  log "--- Container camera/gralloc logcat (filtered) ---"
  (waydroid shell -- logcat -d 2>/dev/null | grep -iE 'CameraService|Camera2Client|ExtCam|CamDev|camera\.provider|camera\.device|cr_VideoCapture|minigbm|gralloc|W737CamFix|W737MinigbmFix' | grep -v 'DMABUFHEAPS' | tail -n 45 || true) | tee -a "${REPORT_FILE}"
fi

section "8. WI-FI, BLUETOOTH, USB-C HOTPLUG & INTERNET"
if [[ -d /sys/class/typec/port0 && -d /sys/class/typec/port1 ]]; then
  pass "Dual USB-C Type-C ports registered (port0 & port1)"
else
  warn "Dual USB-C Type-C sysfs ports missing (/sys/class/typec/port0|1)"
fi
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
if [[ -f /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf ]] && [[ -d /sys/module/uhid ]]; then
  pass "Bluetooth A2DP-only profile lock + uhid kernel module active"
else
  warn "Bluetooth A2DP-only rule or uhid module missing (run w737-bluetooth-fix.sh)"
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
if systemctl is-active --quiet w737-hw-daemon.service && [[ -S /run/w737-hw/control.sock ]]; then
  pass "w737-hw-daemon.service & /run/w737-hw/control.sock active (Native LocalSocket + AVRCP)"
else
  log "w737-hw-daemon inactive (optional: run w737-native-hal.sh for zero-Web native control)"
fi
if [[ -f /var/lib/waydroid/overlay/vendor/lib64/libw737_light_fix.so ]]; then
  pass "Native C backlight HAL overlay (libw737_light_fix.so) staged"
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

if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  PKG_PATH="$(waydroid shell -- pm path com.w737.control 2>/dev/null | tr -d '\r' || true)"
  if [[ -n "${PKG_PATH}" ]]; then
    pass "Container app com.w737.control installed (${PKG_PATH})"
  else
    fail "Container app com.w737.control NOT installed (run w737-security-harden.sh)"
  fi

  HOST_TOK="$(tr -d '[:space:]' < /etc/w737-control.token 2>/dev/null || true)"
  CONT_TOK="$(waydroid shell -- cat /data/data/com.w737.control/files/host_token 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -n "${HOST_TOK}" && "${HOST_TOK}" == "${CONT_TOK}" ]]; then
    pass "Container com.w737.control host_token synced with host"
  else
    fail "Container host_token missing or mismatched with /etc/w737-control.token"
  fi

  APPOPS_FGS="$(waydroid shell -- cmd appops get com.w737.control START_FOREGROUND 2>/dev/null | tr -d '\r' || true)"
  WL_CTRL="$(waydroid shell -- dumpsys deviceidle whitelist 2>/dev/null | grep -E 'com\.w737\.control' || true)"
  if [[ "${APPOPS_FGS}" == *allow* || -n "${WL_CTRL}" ]]; then
    pass "Container com.w737.control exempted for background foreground-service start"
  else
    warn "Container com.w737.control lacks START_FOREGROUND/doze whitelist (run w737-waydroid-a16.sh --optimize)"
  fi

  if [[ "${LXC_PID}" =~ ^[0-9]+$ ]] && command -v nsenter >/dev/null 2>&1; then
    if nsenter -t "${LXC_PID}" -n python3 - << 'SELFTEST_CONT_HTTP'
import json
from pathlib import Path
import urllib.error
import urllib.request

url = "http://192.168.240.1:8737/api/status"
req_noauth = urllib.request.Request(url, headers={"Host": "192.168.240.1:8737"})
try:
    urllib.request.urlopen(req_noauth, timeout=4)
    raise SystemExit("FAIL: Container netns /api/status succeeded without token!")
except urllib.error.HTTPError as e:
    assert e.code == 401, f"Expected 401 without token in container netns, got {e.code}"

tok_file = Path("/etc/w737-control.token")
if not tok_file.is_file():
    raise SystemExit("FAIL: /etc/w737-control.token missing")
tok = tok_file.read_text(encoding="utf-8").strip()
req_auth = urllib.request.Request(
    url,
    headers={"Host": "192.168.240.1:8737", "X-W737-Token": tok},
)
with urllib.request.urlopen(req_auth, timeout=5) as resp:
    assert resp.status == 200
    data = json.loads(resp.read().decode("utf-8"))
for key in ("wifi", "battery", "camera", "autobrightness"):
    assert key in data, f"Missing key {key} in container netns /api/status"
print("CONT_NETNS_HTTP_AUTH_OK:", json.dumps({
    "wifi": data.get("wifi", {}).get("ip"),
    "batt": data.get("battery", {}).get("percent"),
}))
SELFTEST_CONT_HTTP
    then
      pass "In-container netns HTTP auth (401 -> 200) to 192.168.240.1:8737 verified"
    else
      fail "In-container netns HTTP check to 192.168.240.1:8737 failed"
    fi
  else
    warn "Skipping container netns HTTP test (LXC_PID=${LXC_PID:-none} or nsenter missing)"
  fi
fi

section "10. DRM, STORAGE & ANDROID 13 BACKUP STATUS"
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  DRM_SVCS="$(waydroid shell -- service list 2>/dev/null | grep -i drm || echo 'none')"
  log "DRM HAL services: $(echo "${DRM_SVCS}" | tr '\n' '; ')"
fi
ROOT_DF="$(df -h / | awk 'NR==2{print "size="$2" used="$3" avail="$4" use%="$5}')"
log "Root disk (/): ${ROOT_DF}"
A13_BAK_LIST=""
for p in /var/lib/waydroid-backup-a13 /home/tablet/.local/share/waydroid/data.bak-a13 /etc/waydroid-extra/images.bak-a16; do
  if [[ -e "${p}" ]]; then
    SZ="$(du -sh "${p}" 2>/dev/null | awk '{print $1}' || echo '?')"
    A13_BAK_LIST+="${p}(${SZ}) "
  fi
done
if [[ -n "${A13_BAK_LIST}" ]]; then
  log "Android 13 backups present: ${A13_BAK_LIST}(run w737-waydroid-a16.sh --purge-a13-backup to reclaim)"
else
  log "Android 13 backups: already purged"
fi

section "11. DIAGNOSTICS (DMA-BUF / SPEECH / CODEC2 / DMESG)"
if [[ "${WAYDROID_UP}" -eq 1 ]]; then
  log "--- logcat v4l2_codec2 / Speech / Camera / FATAL (excluding DMABUFHEAPS spam) ---"
  (waydroid shell -- logcat -d 2>/dev/null | grep -iE 'v4l2_codec2|c2\.v4l2|SpeechRecognition|googlequicksearchbox|FATAL EXCEPTION' | grep -v 'DMABUFHEAPS' | tail -n 35 || true) | tee -a "${REPORT_FILE}"
fi
log "--- host dmesg errors/venus/gpu ---"
dmesg 2>/dev/null | grep -iE 'venus|dma_heap|msm|adreno|gmu|failed|error' | tail -n 15 | tee -a "${REPORT_FILE}" || true

section "12. FINAL SUMMARY"
log "PASS=${PASS_CNT}  WARN=${WARN_CNT}  FAIL=${FAIL_CNT}"
log "Full report saved to ${REPORT_FILE}"
if [[ "${FAIL_CNT}" -gt 0 ]]; then
  exit 1
fi

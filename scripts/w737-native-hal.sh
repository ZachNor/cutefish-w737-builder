#!/usr/bin/env bash
set -euo pipefail
trap '' HUP PIPE

MODE="apply"
RESTART_WAYDROID="true"
VENUS_RELOAD_NEEDED=0

for arg in "$@"; do
  case "${arg}" in
    --status)
      MODE="status"
      ;;
    --apk-only)
      MODE="apk-only"
      ;;
    --rollback)
      MODE="rollback"
      ;;
    --no-restart)
      RESTART_WAYDROID="false"
      ;;
    -h|--help)
      echo "Usage: sudo bash $0 [--apk-only | --no-restart | --status | --rollback]"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 2
      ;;
  esac
done

OVERLAY_VENDOR="/var/lib/waydroid/overlay/vendor"
OVERLAY_SYSTEM="/var/lib/waydroid/overlay/system"
RW_VENDOR="/var/lib/waydroid/overlay_rw/vendor"
RW_SYSTEM="/var/lib/waydroid/overlay_rw/system"
OUT_LIGHT_SO="${OVERLAY_VENDOR}/lib64/libw737_light_fix.so"
OUT_LIGHT_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.light@2.0-service.waydroid.rc"
OUT_VOL_XML="${OVERLAY_VENDOR}/etc/audio_policy_volumes.xml"
OUT_SUPP_VINTF="${OVERLAY_VENDOR}/etc/vintf/manifest/android.hardware.wifi.supplicant.xml"
OUT_SUPP_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.wifi.supplicant-service.rc"
OUT_WPA_CONF="${OVERLAY_VENDOR}/etc/wifi/wpa_supplicant.conf"
OUT_SYS_APK="${OVERLAY_SYSTEM}/app/W737Control/W737Control.apk"
CFG_FILE="/var/lib/waydroid/waydroid.cfg"
PROP_FILE="/var/lib/waydroid/waydroid_base.prop"
NODES_FILE="/var/lib/waydroid/lxc/waydroid/config_nodes"
APK_URL="https://github.com/ZachNor/cutefish-w737-builder/releases/download/w737-control-latest/W737Control.apk"
WV_A16_COMMIT="2433ecbade28441c0e6f5ae2efbf642821d376bf"
WV_A16_URL="https://raw.githubusercontent.com/TheMuppets/proprietary_vendor_google_tangorpro/${WV_A16_COMMIT}/proprietary/vendor/apex/com.google.android.widevine-13130248.apex"
WV_A16_SHA256="ba0e3533d48a4fccc6a63ba8ee7520cfacae83e0f9332c8b8e5659cab134c092"
OUT_WV_BIN="${OVERLAY_VENDOR}/bin/hw/android.hardware.drm-service.widevine"
OUT_WV_VINTF="${OVERLAY_VENDOR}/etc/vintf/manifest/manifest_android.hardware.drm-service.widevine.xml"
OUT_WV_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.drm-service.widevine.rc"
OUT_WV_LIB64_DIR="${OVERLAY_VENDOR}/lib64/widevine"
OUT_MEDIA_CODECS_XML="${OVERLAY_VENDOR}/etc/media_codecs.xml"

print_native_status() {
  echo ""
  echo "=== [NATIVE HAL STATUS] W737 Display, Wi-Fi, Bluetooth, Audio & App ==="
  systemctl is-active w737-hw-daemon.service 2>/dev/null | sed 's/^/w737-hw-daemon.service: /' || echo "w737-hw-daemon.service: inactive"
  ls -la /run/w737-hw/control.sock 2>/dev/null || echo "/run/w737-hw/control.sock: missing"
  ls -la /sys/class/backlight/w737_bl/brightness /sys/class/backlight/w737_bl/max_brightness 2>/dev/null || echo "w737_bl sysfs: missing"
  ls -la "${OUT_LIGHT_SO}" "${OUT_LIGHT_RC}" "${OUT_VOL_XML}" "${OUT_SUPP_VINTF}" "${OUT_SUPP_RC}" "${OUT_SYS_APK}" 2>/dev/null || true
  grep -E 'w737_backlight|w737_hw|rfkill' "${NODES_FILE}" 2>/dev/null || echo "(no LXC w737_backlight/w737_hw/rfkill mounts in config_nodes)"
  grep -E 'persist\.waydroid\.fake_wifi|ro\.config\.media_vol_steps' "${PROP_FILE}" 2>/dev/null || echo "(no media_vol_steps in waydroid_base.prop)"
  if [[ -f /usr/src/gb2-venus-1.0/venus/pm_helpers.c ]]; then
    if grep -q "533000000UL" /usr/src/gb2-venus-1.0/venus/pm_helpers.c && grep -qE 'inst->fps\s*=\s*60;' /usr/src/gb2-venus-1.0/venus/vdec.c 2>/dev/null; then
      echo "gb2-venus: 60fps + 533MHz 1440p60 OPP active"
    else
      echo "gb2-venus: standard OPP (run w737-native-hal.sh to upgrade)"
    fi
  fi
  if [[ -r /sys/kernel/debug/clk/video_cc_venus_clk_src/clk_rate ]]; then
    echo "video_cc_venus_clk_src: $(cat /sys/kernel/debug/clk/video_cc_venus_clk_src/clk_rate 2>/dev/null || true) Hz"
  fi
  if [[ -r /sys/module/venus_core/srcversion ]]; then
    LIVE_VS="$(cat /sys/module/venus_core/srcversion 2>/dev/null || true)"
    DISK_VS="$(modinfo -F srcversion venus_core 2>/dev/null || true)"
    echo "venus_core srcversion: live=${LIVE_VS:-?} disk=${DISK_VS:-?}"
  fi
  echo "5000000.gpu polling_interval: $(cat /sys/class/devfreq/5000000.gpu/polling_interval 2>/dev/null || echo unknown) ms"
  echo "Host net: $(ip -4 -br addr show 2>/dev/null | tr '\n' ';' || true)"
  echo "Host clock: $(date '+%Y-%m-%d %H:%M:%S %Z (%z)') | TZ=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo '?') | LocalRTC=$(timedatectl show -p LocalRTC --value 2>/dev/null || tail -n 1 /etc/adjtime 2>/dev/null || echo '?')"

  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    waydroid shell -- sh -c '
      echo "Container /dev/w737_backlight:"; ls -la /dev/w737_backlight/brightness /dev/w737_backlight/max_brightness 2>/dev/null || echo "  missing"
      echo "Container /dev/w737_hw:"; ls -la /dev/w737_hw/control.sock 2>/dev/null || echo "  missing"
      echo "Container /dev/rfkill:"; ls -la /dev/rfkill 2>/dev/null || echo "  missing"
      echo "Container net: $(ip -4 -br addr show 2>/dev/null | tr "\n" ";" || true)"
      echo "Android clock: $(date "+%Y-%m-%d %H:%M:%S %Z (%z)") | tz=$(getprop persist.sys.timezone)"
      echo "fake_wifi=$(getprop persist.waydroid.fake_wifi) media_vol_steps=$(getprop ro.config.media_vol_steps) device_provisioned=$(settings get global device_provisioned 2>/dev/null || true)"
      echo "SSH relay :22 listener: $(ss -tlnp 2>/dev/null | grep ":22 " || netstat -tln 2>/dev/null | grep ":22 " || true)"
      echo "ISupplicant check: $(service check android.hardware.wifi.supplicant.ISupplicant/default 2>/dev/null || true)"
      echo "IDrmFactory/widevine: $(service check android.hardware.drm.IDrmFactory/widevine 2>/dev/null || true) PID=$(pidof android.hardware.drm-service.widevine 2>/dev/null || echo none)"
      echo "ccodec=$(getprop debug.stagefright.ccodec) swcodec_PID=$(pidof mediaswcodec media.swcodec 2>/dev/null || echo none)"
      echo "Ignore-orientation-request: $(wm get-ignore-orientation-request 2>/dev/null | tr "\n" " " || true)"
      cmd wifi status 2>/dev/null | head -n 10 || true
      LPID=$(pidof android.hardware.light@2.0-service.waydroid 2>/dev/null || true)
      if [ -n "$LPID" ]; then
        echo "light-hal PID=$LPID $(grep -o libw737_light_fix.so /proc/$LPID/maps 2>/dev/null | head -n1 || echo NOT_PRELOADED)"
      else
        echo "light-hal PID: not running"
      fi
      dumpsys package com.w737.control 2>/dev/null | grep -E "versionCode=|versionName=|codePath=|pkgFlags=" | head -n 5 || true
      dumpsys audio 2>/dev/null | grep -A 5 "STREAM_MUSIC" | head -n 10 || true
      logcat -d 2>/dev/null | grep -E "W737LightFix|W737BrightnessSync" | tail -n 6 || true
    ' 2>/dev/null || true
  else
    echo "Waydroid container not running (skipping live container checks)"
  fi
}

if [[ "${MODE}" == "status" ]]; then
  print_native_status
  exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: sudo bash $0 $*" >&2
  exit 1
fi

if [[ -z "${W737_LOG_TEE_ACTIVE:-}" ]]; then
  export W737_LOG_TEE_ACTIVE=1
  rm -f /var/log/w737-native-hal.log
  exec > >(python3 -u -c '
import os
log_fd = os.open("/var/log/w737-native-hal.log", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
while True:
    chunk = os.read(0, 4096)
    if not chunk:
        break
    try:
        os.write(log_fd, chunk)
    except OSError:
        pass
    try:
        os.write(1, chunk)
    except OSError:
        pass
' ) 2>&1
fi

stage_system_control_apk() {
  local TMP_APK="/tmp/W737Control-native.apk"
  local LXC_PID=""
  rm -f "${TMP_APK}"
  if [[ ! -d /sys/class/net/wlan0 ]]; then
    if ! grep -qE '^\s*nameserver\s+1\.1\.1\.1\s*$' /etc/resolv.conf 2>/dev/null; then
      printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf 2>/dev/null || true
    fi
    LXC_PID="$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -pH 2>/dev/null | tr -d '[:space:]' || true)"
  fi
  if [[ -n "${LXC_PID}" && "${LXC_PID}" != "0" ]]; then
    nsenter -t "${LXC_PID}" -n curl -fL --retry 4 "${APK_URL}" -o "${TMP_APK}" 2>/dev/null || true
  fi
  if [[ ! -s "${TMP_APK}" ]] || [[ "$(wc -c < "${TMP_APK}")" -le 4096 ]]; then
    rm -f "${TMP_APK}"
    if ! (curl -fL --retry 4 "${APK_URL}" -o "${TMP_APK}" && [[ -s "${TMP_APK}" ]] && [[ "$(wc -c < "${TMP_APK}")" -gt 4096 ]]); then
      rm -f "${TMP_APK}"
      return 1
    fi
  fi
  mkdir -p "$(dirname "${OUT_SYS_APK}")"
  rm -rf "${RW_SYSTEM}/app/W737Control"
  chmod 0755 "$(dirname "${OUT_SYS_APK}")"
  cp -f "${TMP_APK}" "${OUT_SYS_APK}.tmp"
  chmod 0644 "${OUT_SYS_APK}.tmp"
  chown root:root "${OUT_SYS_APK}.tmp"
  mv -f "${OUT_SYS_APK}.tmp" "${OUT_SYS_APK}"
  rm -f "${TMP_APK}"
  echo "Staged W737Control.apk -> ${OUT_SYS_APK} ($(wc -c < "${OUT_SYS_APK}" | tr -d '[:space:]') bytes)"
  return 0
}

sync_control_app_runtime() {
  if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    return 0
  fi

  local TOKEN_FILE="/etc/w737-control.token"
  local APP_UG
  if [[ ! -s "${TOKEN_FILE}" ]]; then
    python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > "${TOKEN_FILE}"
    chmod 0600 "${TOKEN_FILE}"
  fi
  APP_UG="$(waydroid shell -- sh -c 'stat -c "%u:%g" /data/data/com.w737.control 2>/dev/null || true' | tr -d '\r\n')"
  if [[ -n "${APP_UG}" ]]; then
    cat "${TOKEN_FILE}" | waydroid shell -- sh -c "
      mkdir -p /data/data/com.w737.control/files &&
      cat > /data/data/com.w737.control/files/host_token &&
      chown -R ${APP_UG} /data/data/com.w737.control/files &&
      chmod 0700 /data/data/com.w737.control/files &&
      chmod 0600 /data/data/com.w737.control/files/host_token
    " >/dev/null 2>&1 || true
  fi

  local EXCLUDE_PKGS=""
  if [[ -f /etc/w737-compat-exclude.txt ]]; then
    EXCLUDE_PKGS="$(tr '\n' ' ' < /etc/w737-compat-exclude.txt | tr -cd 'A-Za-z0-9_. ')"
  fi

  local ENABLE_PKGS="com.facebook.katana com.facebook.orca com.instagram.android com.ss.android.ugc.trill com.zhiliaoapp.musically com.zhiliaoapp.musically.go com.ss.android.ugc.aweme vn.tv360.tv"
  if [[ -f /var/lib/w737-free-orient-apps.txt ]]; then
    ENABLE_PKGS="$(tr '\n' ' ' < /var/lib/w737-free-orient-apps.txt | tr -cd 'A-Za-z0-9_. ') ${ENABLE_PKGS}"
  fi

  waydroid shell -- sh -c '
    EXCL=" $1 "
    ENLIST="$2"
    if [ "$(settings get global device_provisioned 2>/dev/null | tr -d "\r\n")" != "1" ]; then
      settings put global device_provisioned 1 >/dev/null 2>&1 || true
      settings put secure user_setup_complete 1 >/dev/null 2>&1 || true
      am force-stop com.android.settings >/dev/null 2>&1 || true
    fi
    settings put secure voice_interaction_service "" >/dev/null 2>&1 || true
    settings put global disable_window_blurs 1 >/dev/null 2>&1 || true
    for svc in \
      com.google.android.googlequicksearchbox/com.google.android.voiceinteraction.GsaVoiceInteractionService \
      com.google.android.googlequicksearchbox/com.google.android.apps.gsa.hotword.hotworddetectionservice.GsaHotwordDetectionService \
      com.google.android.googlequicksearchbox/com.google.android.apps.gsa.nga.engine.viss.NgaService \
      com.google.android.googlequicksearchbox/com.google.android.apps.gsa.nowoverlayservice.DrawerOverlayService \
      "com.google.android.googlequicksearchbox/com.google.android.apps.gsa.shared.util.keepalive.StandaloneKeepAlive\$KeepAliveService"; do
      pm disable "$svc" >/dev/null 2>&1 || true
    done
    cmd appops set com.google.android.googlequicksearchbox RUN_IN_BACKGROUND ignore >/dev/null 2>&1 || true
    cmd appops set com.google.android.googlequicksearchbox RUN_ANY_IN_BACKGROUND ignore >/dev/null 2>&1 || true
    am force-stop com.google.android.googlequicksearchbox >/dev/null 2>&1 || true
    wm fixed-to-user-rotation disabled >/dev/null 2>&1 || wm fixed-to-user-rotation default >/dev/null 2>&1 || true
    wm set-ignore-orientation-request true >/dev/null 2>&1 || true
    settings put system accelerometer_rotation 1 >/dev/null 2>&1 || true
    for pkg in $(pm list packages -3 2>/dev/null | sed "s/^package://" | tr -d "\r"); do
      [ "$pkg" = "com.w737.control" ] && continue
      case "$EXCL" in
        *" $pkg "*) continue ;;
      esac
      for r in OVERRIDE_MIN_ASPECT_RATIO 265464455 265451093 265452344 255940284 181136395; do
        cmd activity compat reset --no-kill "$r" "$pkg" >/dev/null 2>&1 || true
      done
    done
    for pkg in $ENLIST; do
      [ -z "$pkg" ] && continue
      case "$EXCL" in
        *" $pkg "*) continue ;;
      esac
      if pm path "$pkg" >/dev/null 2>&1; then
        for f in 174042936 254631730 273509367 310816437; do
          cmd activity compat enable --no-kill "$f" "$pkg" >/dev/null 2>&1 || true
        done
        am force-stop "$pkg" >/dev/null 2>&1 || true
      fi
    done
    if [ -d /sys/class/net/wlan0 ]; then
      cmd statusbar remove-tile com.w737.control/com.w737.control.WifiTileService >/dev/null 2>&1 || true
    else
      cmd statusbar add-tile com.w737.control/com.w737.control.WifiTileService >/dev/null 2>&1 || true
    fi
    cmd statusbar add-tile com.w737.control/com.w737.control.BluetoothTileService >/dev/null 2>&1 || true
    cmd statusbar add-tile com.w737.control/com.w737.control.WindowsTileService >/dev/null 2>&1 || true
    dumpsys deviceidle whitelist +com.w737.control >/dev/null 2>&1 || true
    cmd appops set com.w737.control START_FOREGROUND allow >/dev/null 2>&1 || true
    cmd appops set com.w737.control RUN_IN_BACKGROUND allow >/dev/null 2>&1 || true
    cmd appops set com.w737.control RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1 || true
    am force-stop com.w737.control >/dev/null 2>&1 || true
    am start-foreground-service -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || am startservice -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || true
  ' _ "${EXCLUDE_PKGS}" "${ENABLE_PKGS}" >/dev/null 2>&1 || true
}

restart_waydroid_and_wait() {
  touch /run/w737-hw/wifi-setup.pause
  waydroid shell -- pm uninstall com.w737.control >/dev/null 2>&1 || true
  systemctl stop getty@tty1.service >/dev/null 2>&1 || true
  pkill -x cage 2>/dev/null || true
  waydroid session stop >/dev/null 2>&1 || true
  systemctl stop waydroid-container.service >/dev/null 2>&1 || true
  rm -rf \
    /home/tablet/.local/share/waydroid/data/app/*/com.w737.control* \
    /home/tablet/.local/share/waydroid/data/app/com.w737.control* \
    /home/tablet/.local/share/waydroid/data/system/package_cache/* 2>/dev/null || true
  rm -f /var/lib/w737-wifi-seeded
  if [[ -e /sys/class/net/wlan0 ]]; then
    nmcli dev set wlan0 managed no >/dev/null 2>&1 || true
    ip link set wlan0 down >/dev/null 2>&1 || true
  fi
  sleep 2
  local LIVE_VS="" DISK_VS=""
  LIVE_VS="$(cat /sys/module/venus_core/srcversion 2>/dev/null || true)"
  DISK_VS="$(modinfo -F srcversion venus_core 2>/dev/null || true)"
  if [[ "${VENUS_RELOAD_NEEDED:-0}" == "1" ]] || [[ -n "${LIVE_VS}" && -n "${DISK_VS}" && "${LIVE_VS}" != "${DISK_VS}" ]]; then
    for _vr in 1 2 3 4 5 6; do
      rmmod venus_dec >/dev/null 2>&1 || modprobe -r venus_dec >/dev/null 2>&1 || true
      rmmod venus_enc >/dev/null 2>&1 || modprobe -r venus_enc >/dev/null 2>&1 || true
      rmmod venus_core >/dev/null 2>&1 || modprobe -r venus_core >/dev/null 2>&1 || true
      if [[ ! -d /sys/module/venus_core ]]; then
        break
      fi
      sleep 0.5
    done
    modprobe venus_core >/dev/null 2>&1 || true
    modprobe venus_dec >/dev/null 2>&1 || true
    modprobe venus_enc >/dev/null 2>&1 || true
    chmod 0666 /dev/video12 /dev/video13 >/dev/null 2>&1 || true
    LIVE_VS="$(cat /sys/module/venus_core/srcversion 2>/dev/null || true)"
    if [[ -n "${LIVE_VS}" && -n "${DISK_VS}" && "${LIVE_VS}" == "${DISK_VS}" ]]; then
      echo "Activated 533MHz venus_core live in kernel RAM (srcversion=${DISK_VS})"
    else
      echo "WARNING: Old venus_core (live=${LIVE_VS:-?}, disk=${DISK_VS:-?}) still active in kernel RAM; run 'sudo reboot' once to activate 533MHz Venus OPP." >&2
    fi
    VENUS_RELOAD_NEEDED=0
  fi
  systemctl start waydroid-container.service
  chvt 1 >/dev/null 2>&1 || true
  systemctl start getty@tty1.service >/dev/null 2>&1 || true
  for _j in $(seq 1 10); do
    if waydroid status 2>/dev/null | grep -qE "Container:[[:space:]]+RUNNING"; then
      break
    fi
    sleep 1
  done
  rm -f /run/w737-hw/wifi-setup.pause
  for _i in $(seq 1 75); do
    sleep 2
    if waydroid status 2>/dev/null | grep -qE "Container:[[:space:]]+RUNNING"; then
      if [[ "$(waydroid shell -- sh -c '[ "$(getprop sys.boot_completed | tr -d "\r\n")" = "1" ] && [ "$(cmd user is-user-unlocked 0 2>/dev/null | tr -d "\r\n")" = "true" ] && echo ok' 2>/dev/null || true)" == "ok" ]]; then
        break
      fi
    fi
  done
}

install_native_control_apk() {
  if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    if [[ "${MODE}" == "apk-only" ]]; then
      echo "ERROR: Waydroid container is not RUNNING; start Waydroid first." >&2
      exit 1
    fi
    echo "WARNING: Waydroid container is not RUNNING; skipping W737Control.apk runtime sync." >&2
    return 0
  fi

  local PKG_FLAGS
  PKG_FLAGS="$(waydroid shell -- sh -c 'dumpsys package com.w737.control 2>/dev/null | grep -E "codePath=|pkgFlags=" | tr "\n" " "' | tr -d '\r' || true)"

  if [[ "${MODE}" == "apk-only" || "${PKG_FLAGS}" != *"/system/app/W737Control"* ]]; then
    if ! stage_system_control_apk; then
      if [[ "${MODE}" == "apk-only" ]]; then
        echo "ERROR: Could not download ${APK_URL}" >&2
        exit 1
      fi
      echo "WARNING: Could not download ${APK_URL}; skipping APK update" >&2
      sync_control_app_runtime
      return 0
    fi

    local APK_SZ OLD_TILES PM_OUT VER_INFO
    APK_SZ="$(wc -c < "${OUT_SYS_APK}" | tr -d '[:space:]')"
    OLD_TILES="$(waydroid shell -- settings get secure sysui_qs_tiles 2>/dev/null | tr -d '\r\n' || true)"

    PM_OUT="$(waydroid shell -- pm install -r -S "${APK_SZ}" < "${OUT_SYS_APK}" 2>&1 || true)"
    if [[ "${PM_OUT}" != *"Success"* ]]; then
      if [[ "${PKG_FLAGS}" == *"SYSTEM"* ]]; then
        if [[ "${MODE}" == "apk-only" ]]; then
          echo "System APK signature updated in ${OUT_SYS_APK}; restarting Waydroid to load v4.1 cleanly..."
          restart_waydroid_and_wait
          VER_INFO="$(waydroid shell -- sh -c 'dumpsys package com.w737.control 2>/dev/null | grep -E "versionCode=|versionName=|codePath=" | head -n 3 | tr "\n" " "' | tr -d '\r' || true)"
          echo "Loaded System W737Control.apk -> ${VER_INFO}"
        else
          echo "System APK signature updated in ${OUT_SYS_APK}; restart Waydroid to load new /system/app APK cleanly."
        fi
      else
        echo "Existing APK signature differs or upgrade rejected (${PM_OUT%%$'\n'*}); clean-reinstalling com.w737.control..."
        waydroid shell -- sh -c 'cat > /data/local/tmp/W737Control.apk && chmod 0644 /data/local/tmp/W737Control.apk' < "${OUT_SYS_APK}"
        waydroid shell -- pm uninstall com.w737.control >/dev/null 2>&1 || true
        PM_OUT="$(waydroid shell -- pm install -r /data/local/tmp/W737Control.apk 2>&1 || true)"
        waydroid shell -- rm -f /data/local/tmp/W737Control.apk >/dev/null 2>&1 || true
      fi
    fi

    if [[ "${PM_OUT}" == *"Success"* ]]; then
      VER_INFO="$(waydroid shell -- sh -c 'dumpsys package com.w737.control 2>/dev/null | grep -E "versionCode=|versionName=" | head -n 2 | tr "\n" " "' | tr -d '\r' || true)"
      echo "Installed W737Control.apk (${APK_SZ} bytes) -> ${VER_INFO}"
    elif [[ "${PKG_FLAGS}" != *"SYSTEM"* ]]; then
      echo "ERROR: Failed to install W737Control.apk: ${PM_OUT}" >&2
      exit 1
    fi

    if [[ -n "${OLD_TILES}" && "${OLD_TILES}" != "null" && "${OLD_TILES}" == *"com.w737.control"* ]]; then
      waydroid shell -- settings put secure sysui_qs_tiles "${OLD_TILES}" >/dev/null 2>&1 || true
    fi
  else
    local VER_INFO
    VER_INFO="$(waydroid shell -- sh -c 'dumpsys package com.w737.control 2>/dev/null | grep -E "versionCode=|versionName=|codePath=" | tr "\n" " "' | tr -d '\r' || true)"
    echo "Loaded System W737Control.apk -> ${VER_INFO}"
  fi

  sync_control_app_runtime
}

if [[ "${MODE}" == "apk-only" ]]; then
  echo "=== [APK-ONLY] Upgrading Native W737Control.apk v4.1 (Material You Settings) ==="
  install_native_control_apk
  print_native_status
  exit 0
fi

if [[ "${MODE}" == "rollback" ]]; then
  echo "=== [ROLLBACK] Reverting W737 native HAL overlays & daemon ==="
  systemctl stop w737-hw-daemon.service >/dev/null 2>&1 || true
  systemctl disable w737-hw-daemon.service >/dev/null 2>&1 || true
  rm -f \
    /etc/systemd/system/w737-hw-daemon.service \
    /usr/local/sbin/w737-hw-daemon \
    /etc/default/w737-native-hal \
    /etc/tmpfiles.d/w737-hw.conf \
    /etc/udev/rules.d/99-w737-backlight-hal.rules \
    /var/lib/w737-seed-wifi.json \
    /var/lib/w737-wifi-seeded \
    /etc/pipewire/pipewire.conf.d/52-w737-hal-smooth.conf \
    /etc/pipewire/pipewire-pulse.conf.d/52-w737-hal-smooth.conf \
    /etc/wireplumber/wireplumber.conf.d/52-w737-hal-headroom.conf \
    /etc/systemd/user/pipewire.service.d/w737-rt.conf \
    /etc/systemd/user/pipewire-pulse.service.d/w737-rt.conf \
    "${OUT_LIGHT_SO}" "${OUT_LIGHT_RC}" "${OUT_VOL_XML}" \
    "${OUT_SUPP_VINTF}" "${OUT_SUPP_RC}" "${OUT_WPA_CONF}" \
    "${OUT_MEDIA_CODECS_XML}" \
    "${OUT_WV_BIN}" "${OUT_WV_VINTF}" "${OUT_WV_RC}" \
    "${OVERLAY_VENDOR}/lib64/libaconfig_storage_read_api_cc.so" \
    "${OVERLAY_VENDOR}/lib64/wv_media_drm_flags_c_lib.so" \
    "${RW_VENDOR}/lib64/libw737_light_fix.so" \
    "${RW_VENDOR}/etc/init/android.hardware.light@2.0-service.waydroid.rc" \
    "${RW_VENDOR}/etc/audio_policy_volumes.xml" \
    "${RW_VENDOR}/etc/media_codecs.xml" \
    "${RW_VENDOR}/etc/vintf/manifest/android.hardware.wifi.supplicant.xml" \
    "${RW_VENDOR}/etc/init/android.hardware.wifi.supplicant-service.rc" \
    "${RW_VENDOR}/etc/wifi/wpa_supplicant.conf"
  rm -rf /run/w737-hw "${OVERLAY_SYSTEM}/app/W737Control" "${RW_SYSTEM}/app/W737Control" "${OUT_WV_LIB64_DIR}" "${RW_VENDOR}/lib64/widevine"
  ip route del default via 192.168.240.112 dev waydroid0 >/dev/null 2>&1 || true
  rfkill unblock wifi >/dev/null 2>&1 || true
  nmcli dev set wlan0 managed yes >/dev/null 2>&1 || true
  if [[ -f "${NODES_FILE}" ]]; then
    sed -i '\|w737_backlight|d; \|w737_hw|d; \|dev/rfkill|d' "${NODES_FILE}"
  fi
  if [[ -f "${PROP_FILE}" ]]; then
    sed -i '/^persist\.waydroid\.fake_wifi=/d; /^ro\.config\.media_vol_steps=/d' "${PROP_FILE}"
  fi
  udevadm control --reload-rules >/dev/null 2>&1 || true
  systemctl daemon-reload >/dev/null 2>&1 || true
  echo "Native HAL overlays removed cleanly. Restart Waydroid or reboot to apply."
  exit 0
fi

echo "=== [1/6] Configuring iw/rfkill, backlight permissions & w737-hw-daemon (Socket + AVRCP + phy0 netns) ==="
mkdir -p /etc/udev/rules.d /etc/tmpfiles.d /etc/systemd/system /etc/default /run/w737-hw
chmod 0755 /run/w737-hw
BUILD_DIR="/tmp/w737_native_hal_build"
trap 'rm -rf "${BUILD_DIR}" /run/w737-hw/wifi-setup.pause' EXIT
touch /run/w737-hw/wifi-setup.pause

HOST_TZ=""
if [[ -L /etc/localtime ]]; then
  HOST_TZ="$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|.*/zoneinfo/||p' || true)"
fi
if [[ -z "${HOST_TZ}" || "${HOST_TZ}" == "Etc/UTC" || "${HOST_TZ}" == "UTC" || "${HOST_TZ}" == "Etc/GMT" ]]; then
  HOST_TZ="Asia/Ho_Chi_Minh"
  if [[ -f "/usr/share/zoneinfo/${HOST_TZ}" ]]; then
    timedatectl set-timezone "${HOST_TZ}" 2>/dev/null || ln -sf "/usr/share/zoneinfo/${HOST_TZ}" /etc/localtime
    echo "${HOST_TZ}" > /etc/timezone
  fi
fi
timedatectl set-local-rtc 1 2>/dev/null || printf '0.0 0 0.0\n0\nLOCAL\n' > /etc/adjtime

if ! command -v iw >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends iw
fi

if [[ ! -f /etc/default/w737-native-hal ]]; then
  echo "NATIVE_ANDROID_WIFI=1" > /etc/default/w737-native-hal
  chmod 0644 /etc/default/w737-native-hal
fi

cat << 'BLUDEV' > /etc/udev/rules.d/99-w737-backlight-hal.rules
ACTION=="add|bind|change", SUBSYSTEM=="backlight", KERNEL=="w737_bl", RUN+="/bin/chown 1000:1000 /sys/class/backlight/%k/brightness /sys/class/backlight/%k/bl_power", RUN+="/bin/chmod 0664 /sys/class/backlight/%k/brightness /sys/class/backlight/%k/bl_power"
ACTION=="add|change", SUBSYSTEM=="misc", KERNEL=="rfkill", MODE="0666"
ACTION=="add|change", SUBSYSTEM=="devfreq", KERNEL=="5000000.gpu", ATTR{polling_interval}="10"
BLUDEV
chmod 0644 /etc/udev/rules.d/99-w737-backlight-hal.rules
chmod 0666 /dev/rfkill 2>/dev/null || true

for bf in /sys/class/backlight/w737_bl/brightness /sys/class/backlight/w737_bl/bl_power; do
  if [[ -e "${bf}" ]]; then
    chown 1000:1000 "${bf}" 2>/dev/null || true
    chmod 0664 "${bf}" 2>/dev/null || true
  fi
done

cat << 'HWTMP' > /etc/tmpfiles.d/w737-hw.conf
d /run/w737-hw 0755 root root -
HWTMP
chmod 0644 /etc/tmpfiles.d/w737-hw.conf

# Remove legacy host volume key interception in w737-button-daemon if still present so Android Owns 1 Unified Volume Bar
if [[ -f /usr/local/sbin/w737-button-daemon ]] && grep -q "KEY_VOLUMEUP" /usr/local/sbin/w737-button-daemon; then
  python3 - << 'BTNSTRIP'
from pathlib import Path
import py_compile

p = Path("/usr/local/sbin/w737-button-daemon")
src = p.read_text(encoding="utf-8")
updated = src.replace("WATCH_KEYS = {ecodes.KEY_POWER, ecodes.KEY_VOLUMEUP, ecodes.KEY_VOLUMEDOWN}", "WATCH_KEYS = {ecodes.KEY_POWER}")
if updated != src:
    p.write_text(updated, encoding="utf-8", newline="\n")
    py_compile.compile(str(p), doraise=True)
    print(f"Stripped duplicate host volume handling from {p}")
BTNSTRIP
  systemctl restart w737-button-daemon.service >/dev/null 2>&1 || true
fi

# Upgrade w737-battery-sync compat flags to Android 16 v4 (310816437 USER orientation; reset 265451093 NOSENSOR & min-aspect locks)
if [[ -f /usr/local/sbin/w737-battery-sync ]]; then
  python3 - /usr/local/sbin/w737-battery-sync << 'BATSYNCFIX'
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

p.write_text(src, encoding="utf-8", newline="\n")
py_compile.compile(str(p), doraise=True)
print(f"Upgraded {p} with Android 16 v4 free-orientation compat (310816437)")
BATSYNCFIX
  rm -f /var/lib/waydroid/.w737-compat-applied /var/lib/waydroid/.w737-compat-applied-v2 /var/lib/waydroid/.w737-compat-applied-v3 /var/lib/waydroid/.w737-compat-applied-v4
  systemctl restart w737-battery-sync.service >/dev/null 2>&1 || true
fi

cat << 'HWDAEMON' > /usr/local/sbin/w737-hw-daemon
#!/usr/bin/env python3
"""Native Unix-socket hardware control & real-time PipeWire AVRCP volume daemon for Galaxy Book2 W737."""
import configparser
from http.server import ThreadingHTTPServer
import hmac
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import shutil
import socket
import socketserver
import struct
import subprocess
import sys
import threading
import time

SOCK_DIR = Path("/run/w737-hw")
SOCK_PATH = SOCK_DIR / "control.sock"
WIFI_PAUSE_FILE = SOCK_DIR / "wifi-setup.pause"
NATIVE_HAL_ENV = Path("/etc/default/w737-native-hal")
WIFI_SEED_FILE = Path("/var/lib/w737-seed-wifi.json")
WIFI_SEEDED_FLAG = Path("/var/lib/w737-wifi-seeded")
TOKEN_PATH = Path("/etc/w737-control.token")
BRIGHTNESS_SAVE = Path("/run/w737-saved-brightness")
ORIENT_APPS_FILE = Path("/var/lib/w737-free-orient-apps.txt")
ORIENT_EXCLUDE_FILE = Path("/etc/w737-compat-exclude.txt")
DEFAULT_ORIENT_APPS = (
    "com.facebook.katana",
    "com.facebook.orca",
    "com.instagram.android",
    "com.ss.android.ugc.trill",
    "com.zhiliaoapp.musically",
    "com.zhiliaoapp.musically.go",
    "com.ss.android.ugc.aweme",
    "vn.tv360.tv",
)
ORIENT_ENABLE_FLAGS = ("174042936", "254631730", "273509367", "310816437")
ORIENT_RESET_FLAGS = ("OVERRIDE_MIN_ASPECT_RATIO", "265464455", "265451093", "265452344", "255940284", "181136395")
AB_CTL = Path("/usr/local/sbin/w737-autobrightness-ctl")
CAM_CTL = Path("/usr/local/sbin/w737-camera-ctl")
ANDROID_PKG_RE = re.compile(r"^[A-Za-z0-9_.]+$")

_SUB_LOCK = threading.Lock()
_SUBSCRIBERS: list[object] = []
_SUPPRESS_SINK_UNTIL = 0.0
_LAST_PUSHED_VOL: tuple[int, bool] | None = None
_SSH_RELAY_PROC: tuple[str, subprocess.Popen[bytes]] | None = None
_CACHED_LXC_PID: str = ""

SSH_RELAY_CODE = """
import fcntl
import os
import socket
import struct
import subprocess
import threading

def _wlan0_ipv4():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        res = fcntl.ioctl(s.fileno(), 0x8915, struct.pack("256s", b"wlan0"))
        s.close()
        return socket.inet_ntoa(res[20:24])
    except OSError:
        return ""

def _mdns_encode_name(name):
    out = bytearray()
    for part in name.rstrip(".").split("."):
        b = part.encode("utf-8")
        out.append(len(b))
        out.extend(b)
    out.append(0)
    return bytes(out)

def _mdns_parse_qname(pkt, off):
    labels = []
    n = len(pkt)
    while off < n:
        ln = pkt[off]
        off += 1
        if ln == 0:
            break
        if (ln & 0xC0) == 0xC0:
            if off < n:
                off += 1
            break
        labels.append(pkt[off:off + ln].decode("utf-8", "ignore").lower())
        off += ln
    return ".".join(labels), off

def mdns_loop():
    target = "galaxybook2-android.local"
    qname = _mdns_encode_name(target)
    sock = None
    last_mreq_ip = ""
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        except OSError:
            pass
        sock.bind(("", 5353))
        sock.settimeout(3.0)
    except OSError:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
        return
    while True:
        ip = _wlan0_ipv4()
        if ip and ip != last_mreq_ip:
            try:
                mreq = socket.inet_aton("224.0.0.251") + socket.inet_aton(ip)
                sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)
                last_mreq_ip = ip
            except OSError:
                pass
        try:
            data, addr = sock.recvfrom(2048)
        except OSError:
            continue
        if len(data) < 12 or not ip:
            continue
        flags = struct.unpack_from("!H", data, 2)[0]
        qdcount = struct.unpack_from("!H", data, 4)[0]
        if (flags & 0x8000) != 0 or qdcount == 0:
            continue
        off = 12
        hit = False
        for _ in range(min(qdcount, 8)):
            qn, off = _mdns_parse_qname(data, off)
            if off + 4 > len(data):
                break
            qtype, qclass = struct.unpack_from("!HH", data, off)
            off += 4
            if qn == target and qtype in (1, 255) and (qclass & 0x7FFF) in (1, 255):
                hit = True
        if hit:
            try:
                resp = (
                    struct.pack("!HHHHHH", 0, 0x8400, 0, 1, 0, 0)
                    + qname
                    + struct.pack("!HHIH", 1, 0x8001, 60, 4)
                    + socket.inet_aton(ip)
                )
                sock.sendto(resp, ("224.0.0.251", 5353))
            except OSError:
                pass

threading.Thread(target=mdns_loop, daemon=True).start()

def pipe(src, dst):
    try:
        while True:
            buf = src.recv(32768)
            if not buf:
                break
            dst.sendall(buf)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.close()
            except OSError:
                pass

def _self_heal_host0():
    env = dict(os.environ)
    env["PATH"] = env.get("PATH", "") + ":/usr/sbin:/sbin:/usr/bin:/bin"
    subprocess.run(
        [
            "/bin/sh",
            "-c",
            "if ip link show eth0 >/dev/null 2>&1; then ip link set eth0 down && ip link set eth0 name host0; fi; "
            "ip addr replace 192.168.240.112/24 dev host0 2>/dev/null || true; "
            "ip link set host0 up 2>/dev/null || true; "
            "ip link set lo up 2>/dev/null || true; "
            "ip route replace 192.168.240.0/24 dev host0 table main 2>/dev/null || true; "
            "ip rule show | grep -q '^100:' || ip rule add pref 100 to 192.168.240.0/24 lookup main 2>/dev/null || true; "
            "for ipt in iptables iptables-legacy; do command -v $ipt >/dev/null 2>&1 || continue; "
            "$ipt -C INPUT -s 192.168.240.1 -j ACCEPT 2>/dev/null || $ipt -I INPUT 1 -s 192.168.240.1 -j ACCEPT 2>/dev/null || true; "
            "$ipt -C OUTPUT -d 192.168.240.1 -j ACCEPT 2>/dev/null || $ipt -I OUTPUT 1 -d 192.168.240.1 -j ACCEPT 2>/dev/null || true; "
            "$ipt -C INPUT -p tcp --dport 22 -j ACCEPT 2>/dev/null || $ipt -I INPUT 1 -p tcp --dport 22 -j ACCEPT 2>/dev/null || true; "
            "$ipt -C OUTPUT -p tcp --sport 22 -j ACCEPT 2>/dev/null || $ipt -I OUTPUT 1 -p tcp --sport 22 -j ACCEPT 2>/dev/null || true; "
            "done",
        ],
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=5,
        check=False,
    )

def handle(client):
    try:
        client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    up = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    connected = False
    for attempt in (0, 1):
        try:
            up.settimeout(3.0 if attempt == 0 else 5.0)
            up.connect(("192.168.240.1", 22))
            up.settimeout(None)
            up.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            connected = True
            break
        except OSError:
            try:
                up.close()
            except OSError:
                pass
            if attempt == 0:
                _self_heal_host0()
                up = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    if not connected:
        try:
            client.close()
        except OSError:
            pass
        return
    threading.Thread(target=pipe, args=(client, up), daemon=True).start()
    threading.Thread(target=pipe, args=(up, client), daemon=True).start()

srv = None
try:
    srv = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    srv.bind(("::", 22))
except OSError:
    if srv is not None:
        try:
            srv.close()
        except OSError:
            pass
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", 22))
srv.listen(32)
while True:
    cli, _ = srv.accept()
    threading.Thread(target=handle, args=(cli,), daemon=True).start()
"""


def run_cmd(args: list[str], timeout: int = 12) -> tuple[int, str, str]:
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout, check=False)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except subprocess.TimeoutExpired:
        return 124, "", "Command timed out"
    except OSError as exc:
        return 127, "", str(exc)


def _tablet_pw() -> tuple[int, str]:
    try:
        pw = pwd.getpwnam("tablet")
        return pw.pw_uid, f"/run/user/{pw.pw_uid}"
    except KeyError:
        return 1000, "/run/user/1000"


def run_tablet_cmd(cmd_str: str, timeout: int = 5) -> tuple[int, str, str]:
    _, rt_dir = _tablet_pw()
    return run_cmd(
        ["su", "-s", "/bin/sh", "tablet", "-c", f"XDG_RUNTIME_DIR={rt_dir} {cmd_str}"],
        timeout=timeout,
    )


def load_host_token() -> str:
    try:
        return TOKEN_PATH.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def get_allowed_uids() -> set[int]:
    uids = {0, 1000}
    t_uid, _ = _tablet_pw()
    uids.add(t_uid)
    for base in (
        Path("/home/tablet/.local/share/waydroid/data"),
        Path("/var/lib/waydroid/data"),
        Path("/var/lib/waydroid/rootfs/data"),
    ):
        for sub in ("user/0/com.w737.control", "user_de/0/com.w737.control", "data/com.w737.control"):
            cand = base / sub
            try:
                if cand.exists():
                    uids.add(os.stat(cand).st_uid)
            except OSError:
                pass
        pkg_list = base / "system" / "packages.list"
        try:
            if pkg_list.is_file():
                for ln in pkg_list.read_text(encoding="utf-8", errors="ignore").splitlines():
                    parts = ln.split()
                    if len(parts) >= 2 and parts[0] == "com.w737.control" and parts[1].isdigit():
                        uids.add(int(parts[1]))
        except OSError:
            pass
    return uids


def authorize_peer(conn: socket.socket, req_token: str) -> bool:
    tok = load_host_token()
    if tok and req_token and hmac.compare_digest(tok, req_token):
        return True
    try:
        sz = struct.calcsize("3i")
        raw = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, sz)
        _, uid, _ = struct.unpack("3i", raw)
        return uid in get_allowed_uids()
    except OSError:
        return False


def find_backlight() -> Path | None:
    base = Path("/sys/class/backlight")
    if not base.is_dir():
        return None
    entries = sorted(base.iterdir())
    for preferred in ("w737_bl", "backlight"):
        for e in entries:
            if e.name == preferred:
                return e
    return entries[0] if entries else None


def get_brightness_pct() -> int:
    bl = find_backlight()
    if not bl:
        return -1
    try:
        cur = int((bl / "brightness").read_text(encoding="utf-8").strip())
        mx = int((bl / "max_brightness").read_text(encoding="utf-8").strip())
        return max(0, min(100, round(cur * 100 / mx))) if mx > 0 else 0
    except (OSError, ValueError):
        return -1


def set_brightness_pct(pct: int) -> int:
    bl = find_backlight()
    if not bl:
        raise RuntimeError("No backlight sysfs device found")
    mx = int((bl / "max_brightness").read_text(encoding="utf-8").strip())
    pct = max(2, min(100, int(pct)))
    val = max(1, round(mx * pct / 100))
    (bl / "brightness").write_text(f"{val}\n", encoding="utf-8")
    BRIGHTNESS_SAVE.write_text(f"{val}\n", encoding="utf-8")
    if AB_CTL.is_file():
        run_cmd([str(AB_CTL), "pause", "1800"], timeout=3)
    return pct


def get_volume_state() -> dict[str, object]:
    rc, out, _ = run_tablet_cmd("wpctl get-volume @DEFAULT_AUDIO_SINK@", timeout=4)
    if rc != 0:
        return {"percent": 50, "muted": False, "ok": False}
    m = re.search(r"Volume:\s*([0-9.]+)", out)
    pct = max(0, min(100, round(float(m.group(1)) * 100))) if m else 50
    muted = "[MUTED]" in out
    return {"percent": pct, "muted": muted, "ok": True}


def enforce_waydroid_stream_unity() -> None:
    """Keep Android's PulseAudio sink-inputs at 100% unity so only sink/AVRCP controls gain."""
    if not shutil.which("pactl"):
        return
    _, out, _ = run_tablet_cmd("pactl list sink-inputs 2>/dev/null", timeout=4)
    if not out:
        return
    cur_idx: str | None = None
    is_android = False
    need_unity = False
    blocks = re.split(r"(?m)^Sink Input #", out)
    for blk in blocks[1:]:
        lines = blk.splitlines()
        cur_idx = lines[0].strip() if lines else ""
        low = blk.lower()
        is_android = any(k in low for k in ("audioflinger", "audioout", "audioserver", "waydroid"))
        if not is_android or not cur_idx.isdigit():
            continue
        m = re.search(r"Volume:\s*.*?/\s*(\d+)%", blk)
        need_unity = (m is None) or (int(m.group(1)) != 100) or ("Mute: yes" in blk)
        if need_unity:
            run_tablet_cmd(f"pactl set-sink-input-mute {cur_idx} 0 && pactl set-sink-input-volume {cur_idx} 100%", timeout=4)


def broadcast_event(payload: dict[str, object]) -> None:
    line = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
    dead = []
    with _SUB_LOCK:
        for sock in _SUBSCRIBERS:
            try:
                sock.sendall(line)
            except OSError:
                dead.append(sock)
        for sock in dead:
            try:
                _SUBSCRIBERS.remove(sock)
            except ValueError:
                pass


def audio_watch_loop() -> None:
    """Event-driven PipeWire/AVRCP volume & sink watcher (0% idle CPU)."""
    global _LAST_PUSHED_VOL
    _, rt_dir = _tablet_pw()
    last_unity_at = 0.0
    while True:
        if not shutil.which("pactl"):
            time.sleep(10.0)
            continue
        enforce_waydroid_stream_unity()
        last_unity_at = time.monotonic()
        cur = get_volume_state()
        if cur.get("ok"):
            state = (int(cur["percent"]), bool(cur["muted"]))
            if state != _LAST_PUSHED_VOL:
                _LAST_PUSHED_VOL = state
                broadcast_event({"event": "sink_volume", "percent": state[0], "muted": state[1], "reason": "sync"})
        proc = None
        try:
            proc = subprocess.Popen(
                ["su", "-s", "/bin/sh", "tablet", "-c", f"XDG_RUNTIME_DIR={rt_dir} pactl subscribe"],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
            )
            assert proc.stdout is not None
            for raw_line in proc.stdout:
                if " on sink " not in raw_line and " on server " not in raw_line and " on sink-input " not in raw_line:
                    continue
                if ("sink-input" in raw_line or " on sink " in raw_line) and "new" in raw_line:
                    now_u = time.monotonic()
                    if (now_u - last_unity_at) >= 1.5:
                        last_unity_at = now_u
                        enforce_waydroid_stream_unity()
                if " on sink " in raw_line or " on server " in raw_line:
                    st = get_volume_state()
                    if not st.get("ok"):
                        continue
                    cur_pair = (int(st["percent"]), bool(st["muted"]))
                    if cur_pair != _LAST_PUSHED_VOL:
                        _LAST_PUSHED_VOL = cur_pair
                        if time.monotonic() >= _SUPPRESS_SINK_UNTIL:
                            broadcast_event({
                                "event": "sink_volume",
                                "percent": cur_pair[0],
                                "muted": cur_pair[1],
                                "reason": "change",
                            })
        except Exception:
            pass
        finally:
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except Exception:
                    proc.kill()
        time.sleep(2.0)


def get_waydroid_pid() -> str:
    global _CACHED_LXC_PID
    if _CACHED_LXC_PID and Path(f"/proc/{_CACHED_LXC_PID}/ns/net").exists():
        return _CACHED_LXC_PID
    for cmd in (
        ["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-pH"],
        ["lxc-info", "-n", "waydroid", "-pH"],
    ):
        rc, out, _ = run_cmd(cmd, timeout=4)
        pid = out.strip()
        if rc == 0 and pid.isdigit() and int(pid) > 1:
            _CACHED_LXC_PID = pid
            return pid
    _CACHED_LXC_PID = ""
    return ""


def _netns_state(lxc_pid: str, proc_root: Path | None = None) -> tuple[set[str], str]:
    base = proc_root if proc_root is not None else Path(f"/proc/{lxc_pid}/net")
    ifaces: set[str] = set()
    gw = ""
    try:
        for ln in (base / "dev").read_text(encoding="utf-8", errors="ignore").splitlines()[2:]:
            if ":" in ln:
                ifaces.add(ln.split(":", 1)[0].strip())
    except OSError:
        return set(), ""
    try:
        for ln in (base / "route").read_text(encoding="utf-8", errors="ignore").splitlines()[1:]:
            cols = ln.split()
            if len(cols) >= 4 and cols[0] == "wlan0" and cols[1] == "00000000" and cols[2] != "00000000":
                gw = socket.inet_ntoa(struct.pack("<I", int(cols[2], 16)))
                break
    except (OSError, ValueError, struct.error):
        pass
    return ifaces, gw


def _host0_needs_repair(lxc_pid: str) -> bool:
    try:
        if "192.168.240.112" not in Path(f"/proc/{lxc_pid}/net/fib_trie").read_text(encoding="utf-8", errors="ignore"):
            return True
    except OSError:
        return True
    try:
        rc_txt = RESOLV_CONF_PATH.read_text(encoding="utf-8") if RESOLV_CONF_PATH.is_file() else ""
        if not any(ln.strip() == "nameserver 1.1.1.1" for ln in rc_txt.splitlines()):
            return True
    except OSError:
        return True
    return False


def map_nm_security(key_mgmt: str) -> str:
    km = str(key_mgmt or "").strip().lower()
    if "sae" in km:
        return "wpa3"
    if "wpa" in km:
        return "wpa2"
    return "open"


def save_host_wifi_seed() -> None:
    if not Path("/sys/class/net/wlan0").exists():
        if not WIFI_SEED_FILE.is_file():
            wcfg = Path("/home/tablet/.local/share/waydroid/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml")
            if wcfg.is_file():
                try:
                    wtxt = wcfg.read_text(encoding="utf-8", errors="ignore")
                    m_ss = re.search(r'<string name="SSID">&quot;([^&<]+)&quot;</string>', wtxt)
                    m_pk = re.search(r'<string name="PreSharedKey">&quot;([^&<]+)&quot;</string>', wtxt)
                    if m_ss:
                        a_ssid = m_ss.group(1).strip()
                        a_psk = m_pk.group(1) if m_pk else ""
                        a_sec = "wpa2" if a_psk else "open"
                        if a_ssid:
                            tmp = WIFI_SEED_FILE.with_suffix(".tmp")
                            tmp.write_text(json.dumps({"ssid": a_ssid, "security": a_sec, "psk": a_psk}, ensure_ascii=False) + "\n", encoding="utf-8")
                            os.chmod(tmp, 0o600)
                            os.replace(tmp, WIFI_SEED_FILE)
                except OSError:
                    pass
        return
    ssid = ""
    key_mgmt = ""
    psk = ""
    rc, out, _ = run_cmd(
        ["nmcli", "-s", "-g", "802-11-wireless.ssid,802-11-wireless-security.key-mgmt,802-11-wireless-security.psk",
         "connection", "show", "--active"],
        timeout=5,
    )
    if rc == 0 and out:
        vals = [line.strip() for line in out.splitlines()]
        if len(vals) >= 1 and vals[0] and len(vals) <= 3:
            ssid = vals[0]
            key_mgmt = vals[1] if len(vals) >= 2 else ""
            psk = vals[2] if len(vals) >= 3 else ""
    if not ssid:
        rc_a, names_out, _ = run_cmd(["nmcli", "-t", "-f", "TYPE,UUID", "connection", "show", "--active"], timeout=5)
        if rc_a == 0:
            for ln in names_out.splitlines():
                if ln.startswith("802-11-wireless:"):
                    uuid = ln.split(":", 1)[1].strip()
                    rc_v, det, _ = run_cmd(
                        ["nmcli", "-s", "-g", "802-11-wireless.ssid,802-11-wireless-security.key-mgmt,802-11-wireless-security.psk",
                         "connection", "show", "uuid", uuid],
                        timeout=5,
                    )
                    if rc_v == 0 and det:
                        vals = det.splitlines()
                        if vals and vals[0].strip():
                            ssid = vals[0].strip()
                            key_mgmt = vals[1].strip() if len(vals) >= 2 else ""
                            psk = vals[2].strip() if len(vals) >= 3 else ""
                            break
    if not ssid:
        nm_dir = Path("/etc/NetworkManager/system-connections")
        if nm_dir.is_dir():
            files = sorted(nm_dir.glob("*.nmconnection"), key=lambda p: p.stat().st_mtime, reverse=True)
            for f in files:
                try:
                    cp = configparser.ConfigParser(interpolation=None)
                    cp.read(f, encoding="utf-8")
                    if cp.has_section("wifi") and cp.has_option("wifi", "ssid"):
                        ssid = cp.get("wifi", "ssid").strip()
                        key_mgmt = cp.get("wifi-security", "key-mgmt", fallback="").strip()
                        psk = cp.get("wifi-security", "psk", fallback="").strip()
                        if ssid:
                            break
                except Exception:
                    continue
    if ssid:
        payload = {"ssid": ssid, "security": map_nm_security(key_mgmt), "psk": psk}
        tmp = WIFI_SEED_FILE.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False) + "\n", encoding="utf-8")
        os.chmod(tmp, 0o600)
        os.replace(tmp, WIFI_SEED_FILE)


def native_wifi_enabled() -> bool:
    if not NATIVE_HAL_ENV.is_file():
        return True
    try:
        for ln in NATIVE_HAL_ENV.read_text(encoding="utf-8").splitlines():
            s = ln.strip()
            if s.startswith("NATIVE_ANDROID_WIFI="):
                val = s.split("=", 1)[1].strip().strip('"\'')
                return val not in ("0", "false", "no", "off")
    except OSError:
        pass
    return True


def _find_ipt_bins() -> list[str]:
    search_path = os.environ.get("PATH", "") + ":/usr/sbin:/sbin:/usr/bin:/bin"
    bins = []
    for bin_name in ("iptables", "iptables-legacy"):
        found = shutil.which(bin_name, path=search_path)
        if found and found not in bins:
            bins.append(found)
    return bins


def _ensure_ipt_rule(ns_prefix: list[str], table: str | None, chain: str, rule_args: list[str], insert_top: bool = False) -> None:
    rule_expr = " ".join(rule_args)
    for bin_path in _find_ipt_bins():
        base = ns_prefix + [bin_path] + (["-t", table] if table else [])
        rc, _, _ = run_cmd(base + ["-C", chain] + rule_args, timeout=4)
        if rc == 0:
            if insert_top:
                _, s_out, _ = run_cmd(base + ["-S", chain], timeout=4)
                top_lines = "\n".join(s_out.splitlines()[:5])
                if rule_expr in top_lines:
                    continue
                run_cmd(base + ["-D", chain] + rule_args, timeout=4)
            else:
                continue
        op = ["-I", chain, "1"] if insert_top else ["-A", chain]
        run_cmd(base + op + rule_args, timeout=4)


def _del_ipt_rule(ns_prefix: list[str], table: str | None, chain: str, rule_args: list[str]) -> None:
    for bin_path in _find_ipt_bins():
        base = ns_prefix + [bin_path] + (["-t", table] if table else [])
        run_cmd(base + ["-D", chain] + rule_args, timeout=4)


def _ensure_ip_rule(ns_prefix: list[str], pref: str, rule_expr: list[str]) -> None:
    _, out, _ = run_cmd(ns_prefix + ["ip", "rule", "show"], timeout=4)
    if f"{pref}:" in out:
        return
    run_cmd(ns_prefix + ["ip", "rule", "add", "pref", pref] + rule_expr, timeout=4)


def _stop_ssh_relay() -> None:
    global _SSH_RELAY_PROC
    if _SSH_RELAY_PROC is None:
        return
    _, proc = _SSH_RELAY_PROC
    _SSH_RELAY_PROC = None
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except Exception:
            proc.kill()


def _ensure_ssh_relay(lxc_pid: str) -> None:
    global _SSH_RELAY_PROC
    run_cmd(["ip", "addr", "replace", "192.168.240.1/24", "dev", "waydroid0"], timeout=4)
    run_cmd(["ip", "link", "set", "waydroid0", "up"], timeout=4)
    run_cmd(["sysctl", "-w", "net.ipv4.conf.waydroid0.rp_filter=0"], timeout=4)

    ns = ["nsenter", "-t", lxc_pid, "-n"]
    _, h0_out, _ = run_cmd(ns + ["ip", "-4", "-o", "addr", "show", "dev", "host0"], timeout=3)
    if "192.168.240.112" not in h0_out:
        run_cmd(ns + ["sh", "-c", "ip addr replace 192.168.240.112/24 dev host0 && ip link set host0 up && ip link set lo up && ip route del default dev host0 2>/dev/null || true"], timeout=4)
    run_cmd(ns + ["ip", "route", "replace", "192.168.240.0/24", "dev", "host0", "table", "main"], timeout=4)
    _ensure_ip_rule(ns, "100", ["to", "192.168.240.0/24", "lookup", "main"])
    _del_ipt_rule(ns, "nat", "PREROUTING", ["-i", "wlan0", "-p", "tcp", "--dport", "22", "-j", "DNAT", "--to-destination", "192.168.240.1:22"])
    _del_ipt_rule(ns, None, "FORWARD", ["-i", "wlan0", "-o", "host0", "-p", "tcp", "--dport", "22", "-j", "ACCEPT"])
    _ensure_ipt_rule(ns, None, "INPUT", ["-p", "tcp", "--dport", "22", "-j", "ACCEPT"], insert_top=True)
    _ensure_ipt_rule(ns, None, "INPUT", ["-s", "192.168.240.1", "-j", "ACCEPT"], insert_top=True)
    _ensure_ipt_rule(ns, None, "OUTPUT", ["-p", "tcp", "--sport", "22", "-j", "ACCEPT"], insert_top=True)
    _ensure_ipt_rule(ns, None, "OUTPUT", ["-d", "192.168.240.1", "-j", "ACCEPT"], insert_top=True)

    if _SSH_RELAY_PROC is not None:
        prev_pid, proc = _SSH_RELAY_PROC
        if prev_pid == lxc_pid and proc.poll() is None:
            return
        _stop_ssh_relay()
    else:
        _, ss_out, _ = run_cmd(ns + ["ss", "-tln"], timeout=3)
        if ":22 " in ss_out:
            return

    proc = subprocess.Popen(
        ["nsenter", "-t", lxc_pid, "-n", "/usr/bin/python3", "-c", SSH_RELAY_CODE],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    _SSH_RELAY_PROC = (lxc_pid, proc)


RESOLV_CONF_PATH = Path("/etc/resolv.conf")


def _ensure_host_resolv_conf(resolv_path: Path | None = None) -> None:
    rc_p = resolv_path or RESOLV_CONF_PATH
    try:
        rc_txt = rc_p.read_text(encoding="utf-8") if rc_p.is_file() else ""
        if any(ln.strip() == "nameserver 1.1.1.1" for ln in rc_txt.splitlines()):
            return
        rc_p.write_text("nameserver 1.1.1.1\nnameserver 8.8.8.8\n", encoding="utf-8", newline="\n")
    except OSError:
        pass


def boost_waydroid_media_pipeline() -> None:
    gpu_poll = Path("/sys/class/devfreq/5000000.gpu/polling_interval")
    try:
        if gpu_poll.is_file():
            gpu_poll.write_text("10\n", encoding="utf-8")
    except OSError:
        pass
    for pol in ("policy0", "policy4"):
        for attr, val in (("up_rate_limit_us", "500\n"), ("down_rate_limit_us", "20000\n")):
            try:
                sf = Path(f"/sys/devices/system/cpu/cpufreq/{pol}/schedutil/{attr}")
                if sf.is_file():
                    sf.write_text(val, encoding="utf-8")
            except OSError:
                pass
    try:
        host_pid_ns = os.readlink("/proc/1/ns/pid")
    except OSError:
        return
    all_cpus = set(range(os.cpu_count() or 8))
    targets = (
        b"media.c2",
        b"v4l2",
        b"surfaceflinger",
        b"graphics.composer",
        b"audioserver",
        b"drm-service.widevine",
        b"mediaswcodec",
        b"media.swcodec",
    )
    try:
        entries = list(Path("/proc").iterdir())
    except OSError:
        return
    for p in entries:
        if not p.name.isdigit():
            continue
        try:
            pid = int(p.name)
            if os.readlink(p / "ns" / "pid") == host_pid_ns:
                try:
                    if (p / "comm").read_text(encoding="utf-8", errors="ignore").strip() == "cage":
                        os.setpriority(os.PRIO_PROCESS, pid, -15)
                except OSError:
                    pass
                continue
            raw_cmd = (p / "cmdline").read_bytes()
            if not raw_cmd:
                continue
            if any(t in raw_cmd for t in targets):
                try:
                    os.setpriority(os.PRIO_PROCESS, pid, -12)
                except OSError:
                    pass
                try:
                    os.sched_setaffinity(pid, all_cpus)
                except (AttributeError, OSError):
                    pass
        except OSError:
            continue


def quiet_gsa_crash_loop() -> None:
    """Stop com.google.android.googlequicksearchbox voice/hotword 9s crash-respawn loop freeing ~350MB RAM."""
    cmd = (
        'settings put secure voice_interaction_service ""; '
        'settings put global disable_window_blurs 1; '
        'for svc in '
        'com.google.android.googlequicksearchbox/com.google.android.voiceinteraction.GsaVoiceInteractionService '
        'com.google.android.googlequicksearchbox/com.google.android.apps.gsa.hotword.hotworddetectionservice.GsaHotwordDetectionService '
        'com.google.android.googlequicksearchbox/com.google.android.apps.gsa.nga.engine.viss.NgaService '
        'com.google.android.googlequicksearchbox/com.google.android.apps.gsa.nowoverlayservice.DrawerOverlayService '
        '"com.google.android.googlequicksearchbox/com.google.android.apps.gsa.shared.util.keepalive.StandaloneKeepAlive\\$KeepAliveService"; do '
        'pm disable "$svc" >/dev/null 2>&1 || true; done; '
        'cmd appops set com.google.android.googlequicksearchbox RUN_IN_BACKGROUND ignore >/dev/null 2>&1 || true; '
        'cmd appops set com.google.android.googlequicksearchbox RUN_ANY_IN_BACKGROUND ignore >/dev/null 2>&1 || true; '
        'am force-stop com.google.android.googlequicksearchbox >/dev/null 2>&1 || true'
    )
    run_cmd(["waydroid", "shell", "--", "sh", "-c", cmd], timeout=10)


SNTP_PROBE_CODE = """
import email.utils
import socket
import struct
import sys
import time
import urllib.request

pkt = b"\\x23" + (b"\\x00" * 47)
for host in ("162.159.200.1", "216.239.35.0", "162.159.200.123", "216.239.35.4", "time.cloudflare.com", "time.google.com"):
    s = None
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(1.5)
        t1 = time.monotonic()
        s.sendto(pkt, (host, 123))
        data, _ = s.recvfrom(64)
        t4 = time.monotonic()
        if len(data) >= 48 and (data[0] & 0x07) in (4, 5):
            sec, frac = struct.unpack("!II", data[40:48])
            if sec > 2208988800:
                utc_ts = (sec - 2208988800) + (frac / 4294967296.0) + ((t4 - t1) / 2.0)
                if 1735689600.0 <= utc_ts <= 4102444800.0:
                    print(f"{utc_ts:.6f}")
                    sys.exit(0)
    except OSError:
        pass
    finally:
        if s is not None:
            try:
                s.close()
            except OSError:
                pass

for url in ("http://connectivitycheck.gstatic.com/generate_204", "http://clients3.google.com/generate_204"):
    try:
        with urllib.request.urlopen(url, timeout=3.0) as resp:
            dt_hdr = resp.headers.get("Date", "")
            if dt_hdr:
                utc_ts = email.utils.parsedate_to_datetime(dt_hdr).timestamp()
                if 1735689600.0 <= utc_ts <= 4102444800.0:
                    print(f"{utc_ts:.6f}")
                    sys.exit(0)
    except Exception:
        pass
sys.exit(1)
"""


def _detect_host_timezone() -> str:
    tz = "Asia/Ho_Chi_Minh"
    try:
        lt = Path("/etc/localtime")
        if lt.exists():
            rp = os.path.realpath(lt).replace("\\", "/")
            if "/zoneinfo/" in rp:
                cand = rp.split("/zoneinfo/", 1)[1].strip("/")
                for pfx in ("posix/", "right/"):
                    if cand.startswith(pfx):
                        cand = cand[len(pfx):]
                if cand not in ("", "UTC", "Etc/UTC", "Etc/GMT", "GMT", "Universal") and re.fullmatch(r"[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)+", cand):
                    return cand
    except OSError:
        pass
    return tz


def sync_android_timezone() -> None:
    tz = _detect_host_timezone()
    q_tz = shlex.quote(tz)
    cmd = (
        f"setprop persist.sys.timezone {q_tz} >/dev/null 2>&1 || true; "
        "settings put global auto_time 1 >/dev/null 2>&1 || true; "
        "settings put global auto_time_zone 0 >/dev/null 2>&1 || true; "
        "cmd time_zone_detector set_auto_detection_enabled false >/dev/null 2>&1 || true; "
        f"cmd time_zone_detector suggest_manual_time_zone --zone_id {q_tz} >/dev/null 2>&1 || true; "
        "am broadcast -a android.intent.action.TIME_SET >/dev/null 2>&1 || true"
    )
    run_cmd(["waydroid", "shell", "--", "sh", "-c", cmd], timeout=8)


def sync_network_time(lxc_pid: str = "", notify_android: bool = False) -> bool:
    cmd = ["/usr/bin/python3", "-c", SNTP_PROBE_CODE]
    if lxc_pid:
        cmd = ["nsenter", "-t", lxc_pid, "-n"] + cmd
    rc, out, _ = run_cmd(cmd, timeout=10)
    if rc != 0 or not out.strip():
        return False
    try:
        utc_ts = float(out.strip().splitlines()[-1])
    except ValueError:
        return False
    if not (1735689600.0 <= utc_ts <= 4102444800.0):
        return False
    if abs(utc_ts - time.time()) >= 0.5:
        try:
            time.clock_settime(time.CLOCK_REALTIME, utc_ts)
        except (AttributeError, OSError):
            run_cmd(["date", "-u", "-s", f"@{utc_ts:.3f}"], timeout=4)
    ts_clock = Path("/var/lib/systemd/timesync/clock")
    try:
        if ts_clock.parent.is_dir():
            ts_clock.touch(exist_ok=True)
    except OSError:
        pass
    run_cmd(["hwclock", "--systohc", "--localtime"], timeout=4)
    if notify_android:
        sync_android_timezone()
    return True


def _configure_container_routing(lxc_pid: str, gw: str) -> None:
    ns = ["nsenter", "-t", lxc_pid, "-n"]
    run_cmd(
        ns + [
            "sysctl",
            "-w",
            "net.ipv4.ip_forward=1",
            "net.ipv4.conf.all.rp_filter=0",
            "net.ipv4.conf.default.rp_filter=0",
            "net.ipv4.conf.wlan0.rp_filter=0",
            "net.ipv4.conf.host0.rp_filter=0",
            "net.core.rmem_max=16777216",
            "net.ipv4.tcp_rmem=4096 262144 16777216",
        ],
        timeout=4,
    )
    run_cmd(ns + ["iw", "dev", "wlan0", "set", "power_save", "off"], timeout=4)
    run_cmd(ns + ["ip", "route", "replace", "192.168.240.0/24", "dev", "host0", "table", "main"], timeout=4)
    run_cmd(ns + ["ip", "route", "replace", "default", "via", gw, "dev", "wlan0", "onlink", "metric", "500", "table", "main"], timeout=4)
    run_cmd(ns + ["ip", "route", "replace", "default", "via", gw, "dev", "wlan0", "onlink", "table", "240"], timeout=4)
    _ensure_ip_rule(ns, "100", ["to", "192.168.240.0/24", "lookup", "main"])
    _ensure_ip_rule(ns, "101", ["from", "192.168.240.0/24", "lookup", "240"])
    _ensure_ipt_rule(ns, "nat", "POSTROUTING", ["-s", "192.168.240.0/24", "-o", "wlan0", "-j", "MASQUERADE"])
    _ensure_ipt_rule(ns, None, "FORWARD", ["-i", "host0", "-o", "wlan0", "-j", "ACCEPT"], insert_top=True)
    _ensure_ipt_rule(ns, None, "FORWARD", ["-i", "wlan0", "-o", "host0", "-m", "state", "--state", "RELATED,ESTABLISHED", "-j", "ACCEPT"], insert_top=True)
    _ensure_ssh_relay(lxc_pid)

    run_cmd(["sysctl", "-w", "net.ipv4.ip_forward=1"], timeout=4)
    run_cmd(["sysctl", "-w", "net.ipv4.conf.waydroid0.rp_filter=0"], timeout=4)
    run_cmd(["ip", "addr", "replace", "192.168.240.1/24", "dev", "waydroid0"], timeout=4)
    run_cmd(["ip", "link", "set", "waydroid0", "up"], timeout=4)
    run_cmd(["ip", "route", "replace", "default", "via", "192.168.240.112", "dev", "waydroid0", "metric", "50"], timeout=4)
    _ensure_host_resolv_conf()


def _restore_host_wifi() -> bool:
    if not Path("/sys/class/net/wlan0").exists():
        phy_dirs = sorted(Path("/sys/class/ieee80211").glob("phy*"))
        if not phy_dirs:
            return False
        run_cmd(["iw", "phy", phy_dirs[0].name, "interface", "add", "wlan0", "type", "managed"], timeout=5)
        if not Path("/sys/class/net/wlan0").exists():
            return False
    run_cmd(["ip", "route", "del", "default", "via", "192.168.240.112", "dev", "waydroid0"], timeout=4)
    _, addr_out, _ = run_cmd(["ip", "-4", "-o", "addr", "show", "dev", "wlan0"], timeout=3)
    if "inet " in addr_out:
        return True
    run_cmd(["rfkill", "unblock", "wifi"], timeout=4)
    run_cmd(["nmcli", "radio", "wifi", "on"], timeout=4)
    run_cmd(["nmcli", "dev", "set", "wlan0", "managed", "yes"], timeout=5)
    run_cmd(["ip", "link", "set", "wlan0", "up"], timeout=4)
    run_cmd(["nmcli", "dev", "wifi", "rescan", "ifname", "wlan0"], timeout=6)
    s_ssid = ""
    if WIFI_SEED_FILE.is_file():
        try:
            s_ssid = str(json.loads(WIFI_SEED_FILE.read_text(encoding="utf-8")).get("ssid", "")).strip()
        except Exception:
            s_ssid = ""
    if s_ssid:
        rc_c, _, _ = run_cmd(["nmcli", "con", "up", s_ssid], timeout=12)
    else:
        rc_c = 1
    if rc_c != 0:
        run_cmd(["nmcli", "dev", "connect", "wlan0"], timeout=12)
    _, addr_out2, _ = run_cmd(["ip", "-4", "-o", "addr", "show", "dev", "wlan0"], timeout=3)
    return "inet " in addr_out2


def wifi_netns_loop() -> None:
    """Zero-fork event-driven WCN3990 phy0 netns bridge, routing health & media priority watcher."""
    global _CACHED_LXC_PID
    last_lxc_pid = ""
    last_gw = ""
    last_seed_save = 0.0
    last_repair_chk = 0.0
    last_media_boost = 0.0
    boot_init_done = False
    moved_to_container = False
    need_host_wifi = True
    host_wifi_tries = 0
    last_host_restore = 0.0
    ntp_synced = False
    last_ntp_attempt = 0.0

    while True:
        try:
            if WIFI_PAUSE_FILE.exists() or not native_wifi_enabled():
                time.sleep(0.5)
                continue

            lxc_pid = get_waydroid_pid()
            if lxc_pid:
                if lxc_pid != last_lxc_pid:
                    last_lxc_pid = lxc_pid
                    last_gw = ""
                    last_seed_save = 0.0
                    last_repair_chk = 0.0
                    last_media_boost = 0.0
                    last_ntp_attempt = 0.0
                    boot_init_done = False

                ns = ["nsenter", "-t", lxc_pid, "-n"]
                host_wlan = Path("/sys/class/net/wlan0")
                if host_wlan.exists():
                    save_host_wifi_seed()
                    last_seed_save = time.monotonic()
                    try:
                        phy_name = (host_wlan / "phy80211" / "name").read_text(encoding="utf-8").strip()
                    except OSError:
                        phy_name = ""
                    if phy_name:
                        run_cmd(["nmcli", "dev", "set", "wlan0", "managed", "no"], timeout=5)
                        run_cmd(["rfkill", "unblock", "wifi"], timeout=4)
                        run_cmd(["ip", "link", "set", "wlan0", "down"], timeout=4)
                        rc_mv, _, _ = run_cmd(["iw", "phy", phy_name, "set", "netns", lxc_pid], timeout=6)
                        if rc_mv == 0:
                            moved_to_container = True
                            need_host_wifi = True
                            host_wifi_tries = 0
                            last_host_restore = 0.0
                        else:
                            run_cmd(["nmcli", "dev", "set", "wlan0", "managed", "yes"], timeout=5)
                            time.sleep(10.0)
                            continue

                ifaces, gw = _netns_state(lxc_pid)
                if not ifaces:
                    rc_w, _, _ = run_cmd(ns + ["ip", "link", "show", "wlan0"], timeout=3)
                    if rc_w == 0:
                        ifaces.add("wlan0")
                if "wlan0" in ifaces:
                    if not gw:
                        _, r_out, _ = run_cmd(ns + ["ip", "-4", "route", "show", "table", "all", "dev", "wlan0"], timeout=4)
                        m_gw = re.search(r"default\s+via\s+(\d+\.\d+\.\d+\.\d+)", r_out)
                        if m_gw:
                            gw = m_gw.group(1)
                    now_m = time.monotonic()
                    if not WIFI_SEED_FILE.is_file() or (now_m - last_seed_save) >= 120.0:
                        save_host_wifi_seed()
                        last_seed_save = now_m
                    moved_to_container = True
                    need_host_wifi = True
                    host_wifi_tries = 0
                    last_host_restore = 0.0
                    if "eth0" in ifaces:
                        run_cmd(ns + ["sh", "-c", "ip link set eth0 down && ip link set eth0 name host0 && ip addr flush dev host0 && ip addr add 192.168.240.112/24 dev host0 && ip link set host0 up && ip link set lo up && ip route del default dev host0 2>/dev/null || true"], timeout=6)

                    if not boot_init_done:
                        rc_bc, bc_out, _ = run_cmd(
                            ["waydroid", "shell", "--", "sh", "-c", '[ "$(getprop sys.boot_completed | tr -d "\\r\\n")" = "1" ] && [ "$(cmd user is-user-unlocked 0 2>/dev/null | tr -d "\\r\\n")" = "true" ] && echo ok'],
                            timeout=5,
                        )
                        if rc_bc == 0 and bc_out.strip() == "ok":
                            boot_init_done = True
                            last_gw = ""
                            _ensure_ssh_relay(lxc_pid)
                            _, dp_out, _ = run_cmd(["waydroid", "shell", "--", "settings", "get", "global", "device_provisioned"], timeout=4)
                            if dp_out.strip() != "1":
                                run_cmd(
                                    ["waydroid", "shell", "--", "sh", "-c", "settings put global device_provisioned 1; settings put secure user_setup_complete 1; am force-stop com.android.settings >/dev/null 2>&1 || true"],
                                    timeout=6,
                                )
                            run_cmd(["waydroid", "shell", "--", "settings", "put", "global", "wifi_scan_always_enabled", "0"], timeout=5)
                            sync_android_free_orientation()
                            sync_android_timezone()
                            last_ntp_attempt = 0.0
                            quiet_gsa_crash_loop()
                            boost_waydroid_media_pipeline()
                            last_media_boost = time.monotonic()
                            run_cmd(
                                ["waydroid", "shell", "--", "sh", "-c", "am start-foreground-service -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || am startservice -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || true"],
                                timeout=6,
                            )
                            if not WIFI_SEEDED_FLAG.exists():
                                run_cmd(["waydroid", "shell", "--", "cmd", "wifi", "set-wifi-enabled", "enabled"], timeout=6)
                                for _ in range(16):
                                    _, wst, _ = run_cmd(["waydroid", "shell", "--", "cmd", "wifi", "status"], timeout=4)
                                    if "Wifi is enabled" in wst:
                                        break
                                    time.sleep(0.5)
                                if WIFI_SEED_FILE.is_file():
                                    try:
                                        seed = json.loads(WIFI_SEED_FILE.read_text(encoding="utf-8"))
                                        s_ssid = str(seed.get("ssid", "")).strip()
                                        s_sec = str(seed.get("security", "wpa2")).strip() or "wpa2"
                                        s_psk = str(seed.get("psk", ""))
                                        _, wst2, _ = run_cmd(["waydroid", "shell", "--", "cmd", "wifi", "status"], timeout=4)
                                        if s_ssid and "Wifi is connected to" not in wst2:
                                            cmd_str = f"cmd -w wifi connect-network {shlex.quote(s_ssid)} {shlex.quote(s_sec)}"
                                            if s_sec != "open" and s_psk:
                                                cmd_str += f" {shlex.quote(s_psk)}"
                                            cmd_str += " -r none"
                                            run_cmd(["waydroid", "shell", "--", "sh", "-c", cmd_str], timeout=15)
                                    except Exception:
                                        pass
                                try:
                                    WIFI_SEEDED_FLAG.write_text("1\n", encoding="utf-8")
                                except OSError:
                                    pass

                    relay_dead = (_SSH_RELAY_PROC is None) or (_SSH_RELAY_PROC[0] != lxc_pid) or (_SSH_RELAY_PROC[1].poll() is not None)
                    need_repair = False
                    if (now_m - last_repair_chk) >= 60.0:
                        last_repair_chk = now_m
                        need_repair = _host0_needs_repair(lxc_pid)
                    if gw and (gw != last_gw or relay_dead or need_repair):
                        _configure_container_routing(lxc_pid, gw)
                        last_gw = gw
                        last_repair_chk = now_m
                    elif relay_dead or need_repair:
                        _ensure_ssh_relay(lxc_pid)
                    if gw and ((not ntp_synced and (last_ntp_attempt == 0.0 or (now_m - last_ntp_attempt) >= 15.0)) or (now_m - last_ntp_attempt) >= 900.0):
                        last_ntp_attempt = now_m
                        if sync_network_time(lxc_pid, notify_android=boot_init_done):
                            ntp_synced = True
                    if (now_m - last_media_boost) >= 30.0:
                        boost_waydroid_media_pipeline()
                        last_media_boost = now_m
            else:
                _CACHED_LXC_PID = ""
                _stop_ssh_relay()
                if last_lxc_pid:
                    last_lxc_pid = ""
                    last_gw = ""
                    boot_init_done = False
                    moved_to_container = True
                    need_host_wifi = True
                    host_wifi_tries = 0
                    last_host_restore = 0.0
                now_m = time.monotonic()
                if need_host_wifi and host_wifi_tries < 12 and (now_m - last_host_restore) >= 3.0:
                    last_host_restore = now_m
                    host_wifi_tries += 1
                    if _restore_host_wifi():
                        moved_to_container = False
                        need_host_wifi = False
                    elif host_wifi_tries >= 12:
                        need_host_wifi = False
                if not need_host_wifi and ((not ntp_synced and (last_ntp_attempt == 0.0 or (now_m - last_ntp_attempt) >= 15.0)) or (now_m - last_ntp_attempt) >= 900.0):
                    last_ntp_attempt = now_m
                    if sync_network_time("", notify_android=False):
                        ntp_synced = True
        except Exception:
            pass
        time.sleep(2.0 if (boot_init_done and last_gw) else 0.5)


def get_wifi_status() -> dict[str, object]:
    if not Path("/sys/class/net/wlan0").exists():
        lxc_pid = get_waydroid_pid()
        if lxc_pid:
            ns = ["nsenter", "-t", lxc_pid, "-n"]
            _, link_out, _ = run_cmd(ns + ["ip", "link", "show", "wlan0"], timeout=3)
            enabled = "UP" in link_out
            _, iw_out, _ = run_cmd(ns + ["iw", "dev", "wlan0", "link"], timeout=4)
            ssid = ""
            m_s = re.search(r"SSID:\s*(.+)", iw_out)
            if m_s:
                ssid = m_s.group(1).strip()
            freq_mhz = 0
            m_f = re.search(r"freq:\s*(\d+)", iw_out)
            if m_f:
                freq_mhz = int(m_f.group(1))
            _, addr_out, _ = run_cmd(ns + ["ip", "-4", "-o", "addr", "show", "dev", "wlan0"], timeout=3)
            m_ip = re.search(r"inet\s+(\d+\.\d+\.\d+\.\d+)", addr_out)
            return {
                "enabled": enabled,
                "managed_by": "android",
                "state": "connected" if ssid else ("disconnected" if enabled else "disabled"),
                "ssid": ssid,
                "freq_mhz": freq_mhz,
                "ip": m_ip.group(1) if m_ip else "",
            }
    _, radio_out, _ = run_cmd(["nmcli", "radio", "wifi"], timeout=4)
    enabled = radio_out.strip().lower() != "disabled"
    _, out, _ = run_cmd(["nmcli", "-t", "-f", "TYPE,STATE,CONNECTION", "dev"], timeout=5)
    state = "disconnected"
    conn = ""
    for line in out.splitlines():
        parts = line.split(":", 2)
        if len(parts) >= 2 and parts[0] == "wifi":
            state = parts[1]
            conn = parts[2] if len(parts) > 2 else ""
            break
    freq_mhz = 0
    _, iw_out, _ = run_cmd(["iw", "dev", "wlan0", "link"], timeout=4)
    m_f = re.search(r"freq:\s*(\d+)", iw_out)
    if m_f:
        freq_mhz = int(m_f.group(1))
    _, ip_out, _ = run_cmd(["hostname", "-I"], timeout=4)
    ips = [x for x in ip_out.split() if not x.startswith(("192.168.240.", "10.0.3.")) and ":" not in x]
    return {
        "enabled": enabled,
        "state": state,
        "ssid": conn,
        "freq_mhz": freq_mhz,
        "ip": ips[0] if ips else "",
    }


def scan_wifi() -> list[dict[str, object]]:
    run_cmd(["nmcli", "dev", "wifi", "rescan"], timeout=10)
    _, out, _ = run_cmd(["nmcli", "-t", "-f", "IN-USE,SSID,SIGNAL,SECURITY,FREQ", "dev", "wifi", "list"], timeout=6)
    nets: dict[str, dict[str, object]] = {}
    for line in out.splitlines():
        parts = line.split(":")
        if len(parts) < 4:
            continue
        in_use, ssid, sig, sec = parts[0] == "*", parts[1], parts[2], parts[3]
        if not ssid:
            continue
        freq_mhz = 0
        if len(parts) >= 5:
            m_f = re.search(r"(\d+)", parts[4])
            if m_f:
                freq_mhz = int(m_f.group(1))
        sig_i = int(sig) if sig.isdigit() else 0
        if ssid not in nets or in_use or sig_i > int(nets[ssid]["signal"]):
            nets[ssid] = {"active": in_use, "ssid": ssid, "signal": sig_i, "security": sec, "freq_mhz": freq_mhz}
    return sorted(nets.values(), key=lambda x: (not bool(x["active"]), -int(x["signal"])))


def connect_wifi_network(ssid: str, pw: str = "") -> dict[str, object]:
    ssid = str(ssid or "").strip()
    pw = str(pw or "")
    if not ssid:
        return {"ok": False, "error": "missing ssid"}
    if not pw:
        rc, out, err = run_cmd(["nmcli", "connection", "up", "id", ssid], timeout=25)
        if rc == 0:
            return {"ok": True, "out": out, "error": err}
        rc2, out2, err2 = run_cmd(["nmcli", "dev", "wifi", "connect", ssid], timeout=25)
        return {"ok": rc2 == 0, "out": out2 or out, "error": err2 or err}
    rc, out, err = run_cmd(["nmcli", "dev", "wifi", "connect", ssid, "password", pw], timeout=25)
    if rc == 0:
        return {"ok": True, "out": out, "error": err}
    run_cmd(["nmcli", "connection", "delete", "id", ssid], timeout=8)
    rc2, out2, err2 = run_cmd(
        ["nmcli", "connection", "add", "type", "wifi", "ifname", "wlan0", "con-name", ssid, "ssid", ssid,
         "wifi-sec.key-mgmt", "wpa-psk", "wifi-sec.psk", pw],
        timeout=15,
    )
    if rc2 == 0:
        rc3, out3, err3 = run_cmd(["nmcli", "connection", "up", "id", ssid], timeout=25)
        return {"ok": rc3 == 0, "out": out3 or out2, "error": err3 or err2}
    return {"ok": False, "out": out2 or out, "error": err2 or err}


def _bt_dir_mtime(mac: str) -> float:
    best = 0.0
    bt_root = Path("/var/lib/bluetooth")
    if bt_root.is_dir():
        try:
            for ctrl in bt_root.iterdir():
                info_p = ctrl / mac.upper() / "info"
                if info_p.is_file():
                    best = max(best, info_p.stat().st_mtime)
        except OSError:
            pass
    return best


def _bt_entry_rank(info: str, icon: str) -> int:
    low = info.lower()
    has_audio = ("0000110b" in low) or (icon in ("audio-headset", "audio-headphones", "audio-card"))
    has_hid = ("00001812" in low) or ("00001124" in low) or (icon in ("input-mouse", "input-keyboard", "input-gaming"))
    is_classic = ("class:" in low) or ("addresstype: public" in low)
    has_uuids = "uuid:" in low
    return (8 if has_audio else 0) + (4 if has_hid else 0) + (3 if is_classic else 0) + (2 if has_uuids else 0)


def get_bt_devices(include_available: bool = False) -> dict[str, object]:
    _, show, _ = run_cmd(["bluetoothctl", "show"], timeout=5)
    powered = "Powered: yes" in show
    if not powered:
        return {"powered": False, "devices": []}
    _, all_out, _ = run_cmd(["bluetoothctl", "devices"], timeout=5)
    bonded_list: list[dict[str, object]] = []
    unbonded_list: list[dict[str, object]] = []
    for line in all_out.splitlines():
        if not line.startswith("Device "):
            continue
        parts = line.split(" ", 2)
        if len(parts) < 3:
            continue
        mac, name = parts[1], parts[2].strip()
        _, info, _ = run_cmd(["bluetoothctl", "info", mac], timeout=4)
        bonded = "Bonded: yes" in info
        paired = "Paired: yes" in info
        if paired and not bonded:
            run_cmd(["bluetoothctl", "remove", mac], timeout=4)
            continue
        m_icon = re.search(r"Icon:\s*(\S+)", info)
        icon_val = m_icon.group(1) if m_icon else ""
        m_bat = re.search(r"Battery Percentage:.*?\((\d+)\)", info)
        entry: dict[str, object] = {
            "mac": mac,
            "name": name,
            "paired": bonded,
            "bonded": bonded,
            "connected": "Connected: yes" in info,
            "icon": icon_val,
            "battery": int(m_bat.group(1)) if m_bat else -1,
            "_mtime": _bt_dir_mtime(mac),
            "_rank": _bt_entry_rank(info, icon_val),
        }
        if bonded:
            bonded_list.append(entry)
        else:
            unbonded_list.append(entry)

    # Deduplicate saved devices sharing the same human name (Classic A2DP/HID MAC always beats 0-UUID BLE ghost MAC)
    by_name: dict[str, list[dict[str, object]]] = {}
    unique_bonded: list[dict[str, object]] = []
    for d in bonded_list:
        nm = str(d["name"])
        mc = str(d["mac"])
        key = nm.strip().lower()
        if not key or key.replace("-", ":") == mc.lower():
            unique_bonded.append(d)
        else:
            by_name.setdefault(key, []).append(d)
    for grp in by_name.values():
        grp.sort(key=lambda x: (-int(x["_rank"]), not bool(x["connected"]), -float(x["_mtime"])))
        unique_bonded.append(grp[0])
        for stale in grp[1:]:
            run_cmd(["bluetoothctl", "remove", str(stale["mac"])], timeout=4)

    bonded_names = {str(d["name"]).strip().lower() for d in unique_bonded if int(d["_rank"]) > 0}
    clean_devices: list[dict[str, object]] = []
    for d in unique_bonded:
        d.pop("_mtime", None)
        d.pop("_rank", None)
        clean_devices.append(d)

    if include_available:
        seen_avail: set[str] = set()
        for d in sorted(unbonded_list, key=lambda x: (-int(x["_rank"]), str(x["mac"]))):
            nm = str(d["name"]).strip()
            mc = str(d["mac"]).strip()
            key = nm.lower()
            if not key or key.replace("-", ":") == mc.lower() or key in bonded_names or key in seen_avail:
                continue
            seen_avail.add(key)
            d.pop("_mtime", None)
            d.pop("_rank", None)
            clean_devices.append(d)

    clean_devices.sort(key=lambda d: (not bool(d["connected"]), not bool(d["bonded"]), str(d["name"]).lower()))
    return {"powered": True, "devices": clean_devices}


def connect_bt_device(mac: str) -> dict[str, object]:
    _, info_before, _ = run_cmd(["bluetoothctl", "info", mac], timeout=5)
    is_classic = "Class:" in info_before
    if "Paired: yes" in info_before and "Bonded: no" in info_before:
        run_cmd(["bluetoothctl", "remove", mac], timeout=6)
        info_before = ""
        is_classic = False
    bt_out = ""
    if "Bonded: yes" not in info_before:
        proc = None
        try:
            proc = subprocess.Popen(
                ["bluetoothctl"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            if proc.stdin is not None:
                if is_classic:
                    proc.stdin.write(f"agent NoInputNoOutput\ndefault-agent\npair {mac}\n")
                    proc.stdin.flush()
                    time.sleep(4.0)
                    proc.stdin.write(f"trust {mac}\nconnect {mac}\nquit\n")
                    proc.stdin.flush()
                else:
                    proc.stdin.write("agent NoInputNoOutput\ndefault-agent\nscan le\n")
                    proc.stdin.flush()
                    time.sleep(2.0)
                    proc.stdin.write(f"pair {mac}\n")
                    proc.stdin.flush()
                    time.sleep(3.5)
                    proc.stdin.write(f"trust {mac}\nconnect {mac}\nscan off\nquit\n")
                    proc.stdin.flush()
            bt_out, _ = proc.communicate(timeout=10)
        except Exception:
            if proc is not None and proc.poll() is None:
                proc.kill()
                try:
                    proc.communicate(timeout=2)
                except Exception:
                    pass
    rc, out, err = 0, "", ""
    _, info_after, _ = run_cmd(["bluetoothctl", "info", mac], timeout=5)
    if "Connected: yes" not in info_after:
        run_cmd(["bluetoothctl", "trust", mac], timeout=5)
        rc, out, err = run_cmd(["bluetoothctl", "connect", mac], timeout=12)
        _, info_after, _ = run_cmd(["bluetoothctl", "info", mac], timeout=5)
    return {
        "ok": "Connected: yes" in info_after,
        "bonded": "Bonded: yes" in info_after,
        "out": out or bt_out,
        "error": err,
    }


def get_battery_bundle() -> tuple[dict[str, object], dict[str, object]]:
    base = Path("/sys/class/power_supply")
    bat: dict[str, object] = {}
    extra: dict[str, object] = {"current_ma": None, "voltage_mv": None}
    if not base.is_dir():
        return bat, extra
    for e in sorted(base.iterdir()):
        try:
            if (e / "type").read_text(encoding="utf-8").strip() == "Battery":
                bat = {
                    "capacity": int((e / "capacity").read_text(encoding="utf-8").strip()),
                    "status": (e / "status").read_text(encoding="utf-8").strip(),
                }
                for name, key, div in (("current_now", "current_ma", 1000), ("voltage_now", "voltage_mv", 1000)):
                    fp = e / name
                    if fp.is_file():
                        extra[key] = round(int(fp.read_text(encoding="utf-8").strip()) / div)
                break
        except (OSError, ValueError):
            continue
    return bat, extra


def get_system_health() -> dict[str, object]:
    mem_total = mem_avail = 0
    try:
        for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
            if line.startswith("MemTotal:"):
                mem_total = round(int(line.split()[1]) / 1024)
            elif line.startswith("MemAvailable:"):
                mem_avail = round(int(line.split()[1]) / 1024)
    except OSError:
        pass
    zram_used = zram_total = 0
    try:
        z_stat = Path("/sys/block/zram0/mm_stat")
        if z_stat.is_file():
            parts = z_stat.read_text(encoding="utf-8").split()
            if len(parts) >= 3:
                zram_used = round(int(parts[1]) / (1024 * 1024))
        z_sz = Path("/sys/block/zram0/disksize")
        if z_sz.is_file():
            zram_total = round(int(z_sz.read_text(encoding="utf-8").strip()) / (1024 * 1024))
    except (OSError, ValueError):
        pass
    temp_c = None
    t_dir = Path("/sys/class/thermal")
    if t_dir.is_dir():
        temps = []
        for z in t_dir.glob("thermal_zone*/temp"):
            try:
                v = int(z.read_text(encoding="utf-8").strip())
                if 5000 < v < 120000:
                    temps.append(v / 1000.0)
            except (OSError, ValueError):
                pass
        if temps:
            temp_c = round(max(temps), 1)
    return {"mem_total_mb": mem_total, "mem_avail_mb": mem_avail, "zram_used_mb": zram_used, "zram_total_mb": zram_total, "temp_c": temp_c}


def get_camera_status() -> dict[str, object]:
    if CAM_CTL.is_file():
        rc, out, _ = run_cmd([str(CAM_CTL), "status"], timeout=4)
        if rc == 0 and out.startswith("{"):
            try:
                return json.loads(out)
            except json.JSONDecodeError:
                pass
    return {"mode": "idle", "preferred": "front", "focus": 280}


def get_autobrightness_status() -> dict[str, object]:
    if AB_CTL.is_file():
        rc, out, _ = run_cmd([str(AB_CTL), "status"], timeout=4)
        if rc == 0 and out.startswith("{"):
            try:
                return json.loads(out)
            except json.JSONDecodeError:
                pass
    return {"installed": False, "enabled": False}


def _load_orient_excludes() -> set[str]:
    if not ORIENT_EXCLUDE_FILE.is_file():
        return set()
    return {ln.strip() for ln in ORIENT_EXCLUDE_FILE.read_text(encoding="utf-8").splitlines() if ln.strip()}


def get_orientation_apps() -> dict[str, object]:
    excl = _load_orient_excludes()
    if not ORIENT_APPS_FILE.is_file():
        seeded = [p for p in DEFAULT_ORIENT_APPS if p not in excl]
        try:
            ORIENT_APPS_FILE.parent.mkdir(parents=True, exist_ok=True)
            ORIENT_APPS_FILE.write_text("\n".join(seeded) + ("\n" if seeded else ""), encoding="utf-8", newline="\n")
        except OSError:
            pass
        return {"ok": True, "enabled": seeded}
    enabled = [
        ln.strip()
        for ln in ORIENT_APPS_FILE.read_text(encoding="utf-8").splitlines()
        if ANDROID_PKG_RE.fullmatch(ln.strip()) and ln.strip() not in excl
    ]
    return {"ok": True, "enabled": enabled}


def _apply_orient_flags(pkg: str, enabled: bool, force_stop: bool = True) -> None:
    cmds: list[str] = []
    if enabled:
        cmds.extend([
            "wm fixed-to-user-rotation disabled >/dev/null 2>&1 || wm fixed-to-user-rotation default >/dev/null 2>&1 || true",
            "wm set-ignore-orientation-request true >/dev/null 2>&1 || true",
            "settings put system accelerometer_rotation 1 >/dev/null 2>&1 || true",
        ])
        cmds.extend(f"cmd activity compat enable --no-kill {f} {pkg} >/dev/null 2>&1 || true" for f in ORIENT_ENABLE_FLAGS)
        cmds.extend(f"cmd activity compat reset --no-kill {r} {pkg} >/dev/null 2>&1 || true" for r in ORIENT_RESET_FLAGS)
    else:
        cmds.extend(
            f"cmd activity compat reset --no-kill {f} {pkg} >/dev/null 2>&1 || true"
            for f in (ORIENT_ENABLE_FLAGS + ORIENT_RESET_FLAGS)
        )
    if force_stop:
        cmds.append(f"am force-stop {pkg} >/dev/null 2>&1 || true")
    run_cmd(["waydroid", "shell", "--", "sh", "-c", "; ".join(cmds)], timeout=10)


def sync_android_free_orientation() -> None:
    run_cmd(
        [
            "waydroid",
            "shell",
            "--",
            "sh",
            "-c",
            "wm fixed-to-user-rotation disabled >/dev/null 2>&1 || wm fixed-to-user-rotation default >/dev/null 2>&1 || true; "
            "wm set-ignore-orientation-request true >/dev/null 2>&1 || true; "
            "settings put system accelerometer_rotation 1 >/dev/null 2>&1 || true",
        ],
        timeout=6,
    )
    for pkg in get_orientation_apps().get("enabled", []):
        _apply_orient_flags(str(pkg), True, force_stop=False)


def set_orientation_app(pkg: str, enabled: bool) -> dict[str, object]:
    pkg = str(pkg or "").strip()
    if not ANDROID_PKG_RE.fullmatch(pkg) or "." not in pkg:
        return {"ok": False, "error": "invalid Android package"}
    cur = set(get_orientation_apps().get("enabled", []))
    if enabled:
        cur.add(pkg)
    else:
        cur.discard(pkg)
    ORIENT_APPS_FILE.parent.mkdir(parents=True, exist_ok=True)
    ORIENT_APPS_FILE.write_text("\n".join(sorted(cur)) + ("\n" if cur else ""), encoding="utf-8", newline="\n")
    excl = _load_orient_excludes()
    if enabled:
        excl.discard(pkg)
    else:
        excl.add(pkg)
    ORIENT_EXCLUDE_FILE.write_text("\n".join(sorted(excl)) + ("\n" if excl else ""), encoding="utf-8", newline="\n")
    _apply_orient_flags(pkg, enabled, force_stop=True)
    return {"ok": True, "package": pkg, "enabled": enabled}


def get_ssh_status() -> dict[str, object]:
    rc, out, _ = run_cmd(["systemctl", "is-active", "ssh"], timeout=4)
    return {"ok": True, "active": rc == 0 and out.strip() == "active"}


def handle_command(req: dict[str, object]) -> dict[str, object]:
    global _SUPPRESS_SINK_UNTIL, _LAST_PUSHED_VOL
    cmd = str(req.get("cmd", "")).strip()
    if cmd == "status":
        bat, bat_ex = get_battery_bundle()
        return {
            "ok": True,
            "brightness": get_brightness_pct(),
            "volume": get_volume_state(),
            "wifi": get_wifi_status(),
            "bluetooth": get_bt_devices(),
            "camera": get_camera_status(),
            "autobrightness": get_autobrightness_status(),
            "ssh": get_ssh_status(),
            "system": get_system_health(),
            "battery": bat,
            "battery_extra": bat_ex,
        }
    if cmd == "set_brightness":
        pct = set_brightness_pct(int(req.get("percent", 50)))
        return {"ok": True, "percent": pct}
    if cmd == "set_volume":
        _SUPPRESS_SINK_UNTIL = time.monotonic() + 0.45
        if req.get("toggle_mute"):
            run_tablet_cmd("wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle", timeout=4)
        else:
            pct = max(0, min(100, int(req.get("percent", 50))))
            muted = bool(req.get("muted", pct == 0))
            if muted:
                run_tablet_cmd("wpctl set-mute @DEFAULT_AUDIO_SINK@ 1", timeout=4)
            else:
                run_tablet_cmd(f"wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 && wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ {pct}%", timeout=4)
        st = get_volume_state()
        if st.get("ok"):
            _LAST_PUSHED_VOL = (int(st["percent"]), bool(st["muted"]))
        return {"ok": True, "volume": st}
    if cmd == "wifi_toggle":
        on = bool(req.get("on", True))
        rc, out, err = run_cmd(["nmcli", "radio", "wifi", "on" if on else "off"], timeout=8)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "wifi_scan":
        return {"ok": True, "networks": scan_wifi()}
    if cmd == "wifi_connect":
        return connect_wifi_network(str(req.get("ssid", "")), str(req.get("password", "")))
    if cmd == "wifi_disconnect":
        rc, out, err = run_cmd(["nmcli", "dev", "disconnect", "wlan0"], timeout=10)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "bt_devices":
        return {"ok": True, **get_bt_devices()}
    if cmd == "bt_power":
        on = bool(req.get("on", True))
        if on:
            run_cmd(["rfkill", "unblock", "bluetooth"], timeout=4)
            rc, out, err = run_cmd(["bluetoothctl", "power", "on"], timeout=8)
        else:
            rc, out, err = run_cmd(["bluetoothctl", "power", "off"], timeout=8)
            run_cmd(["rfkill", "block", "bluetooth"], timeout=4)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "bt_scan":
        _, b_out, _ = run_cmd(["bluetoothctl", "devices", "Bonded"], timeout=4)
        _, a_out, _ = run_cmd(["bluetoothctl", "devices"], timeout=4)
        b_macs = {ln.split()[1] for ln in b_out.splitlines() if ln.startswith("Device ") and len(ln.split()) >= 2}
        for ln in a_out.splitlines():
            if ln.startswith("Device ") and len(ln.split()) >= 2:
                m_old = ln.split()[1]
                if m_old not in b_macs:
                    run_cmd(["bluetoothctl", "remove", m_old], timeout=4)
        run_cmd(["bluetoothctl", "--timeout", "5", "scan", "bredr"], timeout=8)
        run_cmd(["bluetoothctl", "--timeout", "3", "scan", "le"], timeout=6)
        return {"ok": True, **get_bt_devices(include_available=True)}
    if cmd == "bt_connect":
        mac = str(req.get("mac", "")).strip()
        if not re.fullmatch(r"[0-9A-Fa-f:]{17}", mac):
            return {"ok": False, "error": "invalid mac"}
        return connect_bt_device(mac)
    if cmd == "bt_disconnect":
        mac = str(req.get("mac", "")).strip()
        if not re.fullmatch(r"[0-9A-Fa-f:]{17}", mac):
            return {"ok": False, "error": "invalid mac"}
        rc, out, err = run_cmd(["bluetoothctl", "disconnect", mac], timeout=10)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "bt_remove":
        mac = str(req.get("mac", "")).strip()
        if not re.fullmatch(r"[0-9A-Fa-f:]{17}", mac):
            return {"ok": False, "error": "invalid mac"}
        rc, out, err = run_cmd(["bluetoothctl", "remove", mac], timeout=8)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "camera_mode":
        mode = str(req.get("mode", "")).strip()
        if mode not in ("front", "back", "off"):
            return {"ok": False, "error": "invalid camera mode"}
        rc, out, err = run_cmd([str(CAM_CTL), "start" if mode != "off" else "stop"] + ([mode] if mode != "off" else []), timeout=8)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "camera_focus":
        f = max(0, min(1023, int(req.get("focus", 280))))
        rc, out, err = run_cmd([str(CAM_CTL), "focus", str(f)], timeout=5)
        return {"ok": rc == 0, "focus": f, "out": out, "error": err}
    if cmd == "camera_autofocus":
        rc, out, err = run_cmd([str(CAM_CTL), "autofocus"], timeout=12)
        if rc == 0 and out.startswith("{"):
            return json.loads(out)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "autobrightness":
        act = str(req.get("action", "status")).strip()
        if act not in ("enable", "disable", "pause", "status"):
            return {"ok": False, "error": "invalid action"}
        rc, out, err = run_cmd([str(AB_CTL), act], timeout=5)
        if rc == 0 and out.startswith("{"):
            return json.loads(out)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "orientation_apps":
        return get_orientation_apps()
    if cmd == "orientation_set":
        return set_orientation_app(str(req.get("package", "")), bool(req.get("enabled", True)))
    if cmd == "ssh_status":
        return get_ssh_status()
    if cmd == "ssh_set":
        en = bool(req.get("enabled", True))
        rc, _, err = run_cmd(["systemctl", "start" if en else "stop", "ssh"], timeout=8)
        return {"ok": rc == 0, "active": en, "error": err}
    if cmd == "power":
        act = str(req.get("action", "")).strip()
        if act == "screen_off":
            bl = find_backlight()
            if bl:
                cur = (bl / "brightness").read_text(encoding="utf-8").strip()
                if cur.isdigit() and int(cur) > 0:
                    BRIGHTNESS_SAVE.write_text(cur + "\n", encoding="utf-8")
                (bl / "brightness").write_text("0\n", encoding="utf-8")
            return {"ok": True}
        if act == "reboot":
            subprocess.Popen(["systemctl", "reboot"])
            return {"ok": True}
        if act == "shutdown":
            subprocess.Popen(["systemctl", "poweroff"])
            return {"ok": True}
        if act == "reboot_windows":
            run_cmd(["grub-editenv", "/boot/efi/EFI/BOOT/grubenv", "set", "next_entry=2"], timeout=5)
            subprocess.Popen(["systemctl", "reboot"])
            return {"ok": True}
        return {"ok": False, "error": "unknown power action"}
    return {"ok": False, "error": f"unknown command: {cmd}"}


class HwHandler(socketserver.StreamRequestHandler):
    def handle(self) -> None:
        raw_line = self.rfile.readline(65536)
        if not raw_line:
            return
        try:
            req = json.loads(raw_line.decode("utf-8"))
        except Exception as exc:
            self.wfile.write((json.dumps({"ok": False, "error": str(exc)}) + "\n").encode("utf-8"))
            self.wfile.flush()
            return
        if not authorize_peer(self.connection, str(req.get("token", ""))):
            self.wfile.write((json.dumps({"ok": False, "error": "unauthorized"}) + "\n").encode("utf-8"))
            self.wfile.flush()
            return
        if req.get("cmd") == "subscribe":
            cur = get_volume_state()
            if cur.get("ok"):
                init_ev = json.dumps({"event": "sink_volume", "percent": cur["percent"], "muted": cur["muted"], "reason": "sync"}) + "\n"
                self.connection.sendall(init_ev.encode("utf-8"))
            with _SUB_LOCK:
                _SUBSCRIBERS.append(self.connection)
            try:
                while self.rfile.readline(1024):
                    pass
            except OSError:
                pass
            finally:
                with _SUB_LOCK:
                    try:
                        _SUBSCRIBERS.remove(self.connection)
                    except ValueError:
                        pass
            return
        try:
            res = handle_command(req)
        except Exception as exc:
            res = {"ok": False, "error": str(exc)}
        self.wfile.write((json.dumps(res, ensure_ascii=False) + "\n").encode("utf-8"))
        self.wfile.flush()


class ThreadingUnixServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def main() -> None:
    if "--sync-time" in sys.argv[1:]:
        lxc_pid = get_waydroid_pid()
        if lxc_pid:
            ns = ["nsenter", "-t", lxc_pid, "-n"]
            _, gw = _netns_state(lxc_pid)
            if not gw:
                _, r_out, _ = run_cmd(ns + ["ip", "-4", "route", "show", "table", "all", "dev", "wlan0"], timeout=4)
                m_gw = re.search(r"default\s+via\s+(\d+\.\d+\.\d+\.\d+)", r_out)
                if m_gw:
                    gw = m_gw.group(1)
            if gw:
                run_cmd(ns + ["ip", "route", "replace", "default", "via", gw, "dev", "wlan0", "onlink", "metric", "500", "table", "main"], timeout=4)
            _ensure_host_resolv_conf()
            ok = sync_network_time(lxc_pid, notify_android=True)
        else:
            ok = sync_network_time("", notify_android=False)
        sys.exit(0 if ok else 1)

    SOCK_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(SOCK_DIR, 0o755)
    try:
        SOCK_PATH.unlink()
    except FileNotFoundError:
        pass
    t = threading.Thread(target=audio_watch_loop, daemon=True)
    t.start()
    tw = threading.Thread(target=wifi_netns_loop, daemon=True)
    tw.start()
    srv = ThreadingUnixServer(str(SOCK_PATH), HwHandler)
    os.chmod(SOCK_PATH, 0o666)
    srv.serve_forever()


if __name__ == "__main__":
    main()
HWDAEMON
chmod 0755 /usr/local/sbin/w737-hw-daemon

cat << 'HWSVC' > /etc/systemd/system/w737-hw-daemon.service
[Unit]
Description=W737 Native Unix-Socket Hardware & PipeWire AVRCP Daemon
After=systemd-tmpfiles-setup.service network.target NetworkManager.service bluetooth.service

[Service]
Type=simple
KillMode=process
ExecStart=/usr/local/sbin/w737-hw-daemon
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
HWSVC
chmod 0644 /etc/systemd/system/w737-hw-daemon.service

udevadm control --reload-rules >/dev/null 2>&1 || true
systemd-tmpfiles --create /etc/tmpfiles.d/w737-hw.conf >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl enable w737-hw-daemon.service >/dev/null 2>&1 || true
systemctl restart w737-hw-daemon.service
for _ in $(seq 1 20); do
  [[ -S /run/w737-hw/control.sock ]] && break
  sleep 0.25
done

echo "=== [2/6] Building 64-bit native libw737_light_fix.so (ILight@2.0 -> w737_bl) ==="
if ! command -v clang >/dev/null 2>&1 || ! command -v ld.lld >/dev/null 2>&1 || ! command -v readelf >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends clang lld binutils
fi

rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}/lib64"

extract_from_container_or_img() {
  local cpath="$1"
  local out_file="$2"
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    waydroid shell -- cat "${cpath}" > "${out_file}" 2>/dev/null || true
    if [[ -s "${out_file}" ]]; then
      return 0
    fi
  fi
  local img_dir img_file rel_path base_name mnt_dir cfg_dir
  cfg_dir=""
  if [[ -f "${CFG_FILE}" ]]; then
    cfg_dir="$(sed -n 's/^images_path[[:space:]]*=[[:space:]]*//p' "${CFG_FILE}" | head -n1 | tr -d '\r' | xargs || true)"
  fi
  if [[ "${cpath}" == /vendor/* ]]; then
    img_file="vendor.img"
    rel_path="${cpath#/vendor/}"
  else
    img_file="system.img"
    rel_path="${cpath#/system/}"
  fi
  base_name="$(basename "${rel_path}")"
  for img_dir in "${cfg_dir}" /etc/waydroid-extra/images /var/lib/waydroid/images; do
    [[ -n "${img_dir}" && -f "${img_dir}/${img_file}" ]] || continue
    mnt_dir="$(mktemp -d /tmp/w737-halmnt.XXXXXX)"
    if mount -o ro,loop "${img_dir}/${img_file}" "${mnt_dir}" 2>/dev/null; then
      for cand in \
        "${mnt_dir}/${rel_path}" \
        "${mnt_dir}/system/${rel_path}" \
        "${mnt_dir}/lib64/bootstrap/${base_name}" \
        "${mnt_dir}/system/lib64/bootstrap/${base_name}"; do
        if [[ -f "${cand}" && ! -L "${cand}" && -s "${cand}" ]]; then
          cp -f "${cand}" "${out_file}" || true
          break
        fi
      done
      umount "${mnt_dir}" >/dev/null 2>&1 || true
    fi
    rmdir "${mnt_dir}" >/dev/null 2>&1 || true
    if [[ -s "${out_file}" ]]; then
      return 0
    fi
  done
  return 0
}

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  waydroid shell -- sh -c 'cat /apex/com.android.runtime/lib64/bionic/libc.so 2>/dev/null || cat /system/lib64/libc.so' > "${BUILD_DIR}/lib64/libc.so" 2>/dev/null || true
  waydroid shell -- sh -c 'cat /apex/com.android.runtime/lib64/bionic/libdl.so 2>/dev/null || cat /system/lib64/libdl.so' > "${BUILD_DIR}/lib64/libdl.so" 2>/dev/null || true
  waydroid shell -- sh -c 'cat /system/lib64/liblog.so 2>/dev/null || cat /apex/com.android.vndk.v33/lib64/liblog.so 2>/dev/null || cat /vendor/lib64/liblog.so' > "${BUILD_DIR}/lib64/liblog.so" 2>/dev/null || true
  waydroid shell -- cat /vendor/etc/audio_policy_volumes.xml > "${BUILD_DIR}/audio_policy_volumes.orig.xml" 2>/dev/null || true
else
  extract_from_container_or_img /system/lib64/libc.so "${BUILD_DIR}/lib64/libc.so"
  extract_from_container_or_img /system/lib64/libdl.so "${BUILD_DIR}/lib64/libdl.so"
  extract_from_container_or_img /system/lib64/liblog.so "${BUILD_DIR}/lib64/liblog.so"
fi

if [[ ! -s "${BUILD_DIR}/audio_policy_volumes.orig.xml" ]]; then
  extract_from_container_or_img /vendor/etc/audio_policy_volumes.xml "${BUILD_DIR}/audio_policy_volumes.orig.xml" || true
fi
if [[ ! -s "${BUILD_DIR}/audio_policy_volumes.orig.xml" && -s "${OUT_VOL_XML}" ]]; then
  cp -f "${OUT_VOL_XML}" "${BUILD_DIR}/audio_policy_volumes.orig.xml"
fi

build_bionic_stub_so() {
  local lib_name="$1"
  local out_so="$2"
  local stub_c="${BUILD_DIR}/${lib_name}.stub.c"
  case "${lib_name}" in
    libc.so)
      cat << 'STUBC' > "${stub_c}"
int open(const char *p, int f, ...) { (void)p; (void)f; return -1; }
long read(int fd, void *b, unsigned long c) { (void)fd; (void)b; (void)c; return -1; }
long pwrite(int fd, const void *b, unsigned long c, long o) { (void)fd; (void)b; (void)c; (void)o; return -1; }
int close(int fd) { (void)fd; return 0; }
STUBC
      ;;
    libdl.so)
      cat << 'STUBC' > "${stub_c}"
void *dlsym(void *h, const char *s) { (void)h; (void)s; return (void *)0; }
STUBC
      ;;
    liblog.so)
      cat << 'STUBC' > "${stub_c}"
int __android_log_print(int p, const char *t, const char *f, ...) { (void)p; (void)t; (void)f; return 0; }
STUBC
      ;;
  esac
  clang --target=aarch64-linux-android33 -fuse-ld=lld -shared -fPIC -O2 -nostdlib \
    -Wl,-soname,"${lib_name}" -o "${out_so}" "${stub_c}"
}

for f in libc.so libdl.so liblog.so; do
  if [[ ! -s "${BUILD_DIR}/lib64/${f}" ]] || ! readelf -h "${BUILD_DIR}/lib64/${f}" 2>/dev/null | grep -q "ELF64"; then
    rm -f "${BUILD_DIR}/lib64/${f}"
    build_bionic_stub_so "${f}" "${BUILD_DIR}/lib64/${f}"
  fi
done

for f in libc.so libdl.so liblog.so; do
  if [[ ! -s "${BUILD_DIR}/lib64/${f}" ]] || ! readelf -h "${BUILD_DIR}/lib64/${f}" 2>/dev/null | grep -q "ELF64"; then
    echo "ERROR: Missing or invalid 64-bit Android library ${BUILD_DIR}/lib64/${f}" >&2
    exit 1
  fi
done

cat << 'LIGHTFIXC' > "${BUILD_DIR}/w737_light_fix.c"
typedef __UINT8_TYPE__ u8;
typedef __INT32_TYPE__ i32;
typedef __UINT32_TYPE__ u32;
typedef __SIZE_TYPE__ usize;

#define BIONIC_RTLD_NEXT ((void *)(__UINTPTR_TYPE__)-1L)
#define O_WRONLY 1
#define O_RDONLY 0

void *dlsym(void *handle, const char *symbol);
int __android_log_print(int prio, const char *tag, const char *fmt, ...);
int open(const char *pathname, int flags, ...);
long read(int fd, void *buf, usize count);
long pwrite(int fd, const void *buf, usize count, long offset);
int close(int fd);

static volatile i32 g_last_light_type = -1;
static int g_bl_fd = -1;
static int g_max_brightness = 400;
static int g_last_written = -1;
static int g_log_count = 0;

static void w737_ensure_backlight_open(void) {
    if (g_bl_fd >= 0) {
        return;
    }
    int max_fd = open("/dev/w737_backlight/max_brightness", O_RDONLY);
    if (max_fd >= 0) {
        char buf[32];
        long n = read(max_fd, buf, sizeof(buf) - 1);
        close(max_fd);
        if (n > 0) {
            buf[n] = '\0';
            int v = 0;
            for (long i = 0; i < n; i++) {
                if (buf[i] >= '0' && buf[i] <= '9') {
                    v = v * 10 + (buf[i] - '0');
                } else {
                    break;
                }
            }
            if (v >= 16 && v <= 65535) {
                g_max_brightness = v;
            }
        }
    }
    g_bl_fd = open("/dev/w737_backlight/brightness", O_WRONLY);
}

static int w737_map_color_to_raw(u32 color, int max_b) {
    u32 alpha = (color >> 24) & 0xffU;
    u32 r = (color >> 16) & 0xffU;
    u32 g = (color >> 8) & 0xffU;
    u32 b = color & 0xffU;
    u32 lvl = b;
    if (color == 0U) {
        return 0;
    }
    if ((r == 0U && g == 0U && b == 0U) || (r == 0xffU && g == 0xffU && b == 0xffU && alpha < 0xffU)) {
        lvl = alpha;
    }
    if (lvl == 0U) {
        return 0;
    }
    int raw = 1 + (int)((lvl * (u32)(max_b - 1) + 127U) / 255U);
    if (raw < 1) {
        raw = 1;
    }
    if (raw > max_b) {
        raw = max_b;
    }
    return raw;
}

static void w737_write_brightness_raw(int raw) {
    if (raw == g_last_written) {
        return;
    }
    w737_ensure_backlight_open();
    if (g_bl_fd < 0) {
        return;
    }
    char out[24];
    int n = 0;
    int tmp = raw < 0 ? 0 : raw;
    if (tmp == 0) {
        out[n++] = '0';
    } else {
        char rev[16];
        int rn = 0;
        while (tmp > 0 && rn < 15) {
            rev[rn++] = (char)('0' + (tmp % 10));
            tmp /= 10;
        }
        while (rn > 0) {
            out[n++] = rev[--rn];
        }
    }
    out[n++] = '\n';
    if (pwrite(g_bl_fd, out, (usize)n, 0) > 0) {
        g_last_written = raw;
        if (g_log_count < 6) {
            g_log_count++;
            __android_log_print(4, "W737LightFix", "ILight BACKLIGHT -> %d/%d", raw, g_max_brightness);
        }
    } else {
        close(g_bl_fd);
        g_bl_fd = -1;
    }
}

typedef int (*fn_read_i32)(const void *self, i32 *val);
typedef int (*fn_read_u32)(const void *self, u32 *val);
typedef int (*fn_read_buf)(const void *self, usize buffer_size, usize *parent_handle, const void **buffer);

int _ZNK7android8hardware6Parcel9readInt32EPi(const void *self, i32 *val) {
    static fn_read_i32 real_fn = 0;
    if (!real_fn) {
        real_fn = (fn_read_i32)dlsym(BIONIC_RTLD_NEXT, "_ZNK7android8hardware6Parcel9readInt32EPi");
    }
    if (!real_fn) {
        return -1;
    }
    int rc = real_fn(self, val);
    if (rc == 0 && val) {
        g_last_light_type = *val;
    }
    return rc;
}

int _ZNK7android8hardware6Parcel10readUint32EPj(const void *self, u32 *val) {
    static fn_read_u32 real_fn = 0;
    if (!real_fn) {
        real_fn = (fn_read_u32)dlsym(BIONIC_RTLD_NEXT, "_ZNK7android8hardware6Parcel10readUint32EPj");
    }
    if (!real_fn) {
        return -1;
    }
    int rc = real_fn(self, val);
    if (rc == 0 && val) {
        g_last_light_type = (i32)(*val);
    }
    return rc;
}

int _ZNK7android8hardware6Parcel10readBufferEmPmPPKv(
    const void *self, usize buffer_size, usize *parent_handle, const void **buffer) {
    static fn_read_buf real_fn = 0;
    if (!real_fn) {
        real_fn = (fn_read_buf)dlsym(BIONIC_RTLD_NEXT, "_ZNK7android8hardware6Parcel10readBufferEmPmPPKv");
    }
    if (!real_fn) {
        return -1;
    }
    int rc = real_fn(self, buffer_size, parent_handle, buffer);
    if (rc == 0 && buffer_size == 20 && buffer && *buffer && g_last_light_type == 0) {
        const u32 *w = (const u32 *)(*buffer);
        u32 color = w[0];
        u32 flash_mode = w[1];
        u32 brightness_mode = w[4];
        u32 r = (color >> 16) & 0xffU;
        u32 g = (color >> 8) & 0xffU;
        u32 b = color & 0xffU;
        if (flash_mode <= 2U && brightness_mode <= 2U && r == g && g == b) {
            int raw = w737_map_color_to_raw(color, g_max_brightness);
            w737_write_brightness_raw(raw);
            g_last_light_type = -1;
        }
    }
    return rc;
}
LIGHTFIXC

mkdir -p "$(dirname "${OUT_LIGHT_SO}")" "$(dirname "${OUT_LIGHT_RC}")" "$(dirname "${OUT_VOL_XML}")"
rm -f \
  "${RW_VENDOR}/lib64/libw737_light_fix.so" \
  "${RW_VENDOR}/etc/init/android.hardware.light@2.0-service.waydroid.rc" \
  "${RW_VENDOR}/etc/audio_policy_volumes.xml"

clang --target=aarch64-linux-android33 -fuse-ld=lld -shared -fPIC -O2 -nostdlib \
  -Wall -Wextra -Wl,-soname,libw737_light_fix.so \
  -o "${OUT_LIGHT_SO}.tmp" \
  "${BUILD_DIR}/w737_light_fix.c" \
  "${BUILD_DIR}/lib64/libc.so" \
  "${BUILD_DIR}/lib64/libdl.so" \
  "${BUILD_DIR}/lib64/liblog.so"
chmod 0644 "${OUT_LIGHT_SO}.tmp"
chown root:root "${OUT_LIGHT_SO}.tmp"
mv -f "${OUT_LIGHT_SO}.tmp" "${OUT_LIGHT_SO}"

NEEDED_OUT="$(readelf -d "${OUT_LIGHT_SO}" | grep NEEDED || true)"
echo "${NEEDED_OUT}"
if grep -qE "libc\.so\.6|/tmp/" <<< "${NEEDED_OUT}"; then
  echo "ERROR: Host glibc leaked into DT_NEEDED of libw737_light_fix.so" >&2
  exit 1
fi

cat << 'LIGHTRC' > "${OUT_LIGHT_RC}"
service vendor.light-hal-2-0 /vendor/bin/hw/android.hardware.light@2.0-service.waydroid
    interface android.hardware.light@2.0::ILight default
    class hal
    user system
    group system graphics
    shutdown critical
    setenv LD_PRELOAD /vendor/lib64/libw737_light_fix.so
LIGHTRC
chmod 0644 "${OUT_LIGHT_RC}"
chown root:root "${OUT_LIGHT_RC}"

echo "=== [3/6] Installing flat 0 dB AUDIO_STREAM_MUSIC curve (eliminates double-volume attenuation) ==="
if [[ -s "${BUILD_DIR}/audio_policy_volumes.orig.xml" ]]; then
  python3 - "${BUILD_DIR}/audio_policy_volumes.orig.xml" "${OUT_VOL_XML}.tmp" << 'VOLXMLPATCH'
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

src = Path(sys.argv[1]).read_text(encoding="utf-8")

# Match either self-closing <volume stream="AUDIO_STREAM_MUSIC" .../> or full <volume ...>...</volume>
pat = re.compile(
    r'<volume\b(?=[^>]*stream="AUDIO_STREAM_MUSIC")([^/>]*)(?:/>|>.*?</volume>)',
    flags=re.S,
)
cleaned_pat = re.compile(r'stream="AUDIO_STREAM_MUSIC"\s*')
out_lines_src = []
pos = 0
count = 0
for m in pat.finditer(src):
    out_lines_src.append(src[pos:m.start()])
    raw_attrs = cleaned_pat.sub("", m.group(1)).strip()
    out_lines_src.append(
        f'<volume stream="AUDIO_STREAM_MUSIC" {raw_attrs}>\n'
        f'        <point>1,0</point>\n'
        f'        <point>100,0</point>\n'
        f'    </volume>'
    )
    pos = m.end()
    count += 1
out_lines_src.append(src[pos:])
out_txt = "".join(out_lines_src)
if count == 0:
    raise RuntimeError("No AUDIO_STREAM_MUSIC blocks found in audio_policy_volumes.xml")
ET.fromstring(out_txt)
Path(sys.argv[2]).write_text(out_txt, encoding="utf-8", newline="\n")
print(f"Patched {count} AUDIO_STREAM_MUSIC curves to 0 dB unity in {sys.argv[2]}")
VOLXMLPATCH
  chmod 0644 "${OUT_VOL_XML}.tmp"
  chown root:root "${OUT_VOL_XML}.tmp"
  mv -f "${OUT_VOL_XML}.tmp" "${OUT_VOL_XML}"
else
  echo "WARNING: audio_policy_volumes.xml not found; skipping 0 dB unity volume curve overlay" >&2
fi

if ! command -v pactl >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update >/dev/null 2>&1 || true
  apt-get install -y --no-install-recommends pulseaudio-utils >/dev/null 2>&1 || true
fi

mkdir -p \
  /etc/pipewire/pipewire.conf.d \
  /etc/pipewire/pipewire-pulse.conf.d \
  /etc/wireplumber/wireplumber.conf.d \
  /etc/systemd/user/pipewire.service.d \
  /etc/systemd/user/pipewire-pulse.service.d

cat << 'PWSMOOTH' > /etc/pipewire/pipewire.conf.d/52-w737-hal-smooth.conf
context.properties = {
  default.clock.rate = 48000
  default.clock.allowed-rates = [ 44100 48000 ]
  default.clock.quantum = 960
  default.clock.min-quantum = 960
  default.clock.max-quantum = 8192
}
PWSMOOTH
chmod 0644 /etc/pipewire/pipewire.conf.d/52-w737-hal-smooth.conf

cat << 'PULSESMOOTH' > /etc/pipewire/pipewire-pulse.conf.d/52-w737-hal-smooth.conf
pulse.properties = {
  pulse.min.req = 960/48000
  pulse.default.req = 1920/48000
  pulse.min.frag = 960/48000
  pulse.default.frag = 1920/48000
  pulse.default.tlength = 3840/48000
  pulse.min.quantum = 960/48000
  pulse.idle.timeout = 0
}
PULSESMOOTH
chmod 0644 /etc/pipewire/pipewire-pulse.conf.d/52-w737-hal-smooth.conf

cat << 'WPSMOOTH' > /etc/wireplumber/wireplumber.conf.d/52-w737-hal-headroom.conf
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
        api.alsa.headroom = 2880
      }
    }
  }
]
WPSMOOTH
chmod 0644 /etc/wireplumber/wireplumber.conf.d/52-w737-hal-headroom.conf

cat << 'PWRTCONF' > /etc/systemd/user/pipewire.service.d/w737-rt.conf
[Service]
Nice=-15
PWRTCONF
cp -f /etc/systemd/user/pipewire.service.d/w737-rt.conf /etc/systemd/user/pipewire-pulse.service.d/w737-rt.conf
chmod 0644 /etc/systemd/user/pipewire.service.d/w737-rt.conf /etc/systemd/user/pipewire-pulse.service.d/w737-rt.conf

T_UID="$(id -u tablet 2>/dev/null || echo 1000)"
if [[ -d "/run/user/${T_UID}" ]]; then
  su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${T_UID} systemctl --user daemon-reload && XDG_RUNTIME_DIR=/run/user/${T_UID} systemctl --user restart pipewire pipewire-pulse wireplumber" >/dev/null 2>&1 || true
  if [[ "${RESTART_WAYDROID}" == "false" ]] && waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    waydroid shell -- pkill -x audioserver >/dev/null 2>&1 || true
  fi
fi

echo "=== [4/6] Configuring Wi-Fi Supplicant AIDL V5 HAL, /dev/rfkill, LXC mounts & A16 props ==="
mkdir -p "$(dirname "${OUT_SUPP_VINTF}")" "$(dirname "${OUT_SUPP_RC}")" "$(dirname "${OUT_WPA_CONF}")"
rm -f \
  "${OVERLAY_VENDOR}/etc/vintf/manifest.xml" \
  "${RW_VENDOR}/etc/vintf/manifest.xml" \
  "${RW_VENDOR}/etc/vintf/manifest/android.hardware.wifi.supplicant.xml" \
  "${RW_VENDOR}/etc/init/android.hardware.wifi.supplicant-service.rc" \
  "${RW_VENDOR}/etc/wifi/wpa_supplicant.conf"

cat << 'SUPPVINTF' > "${OUT_SUPP_VINTF}"
<manifest version="1.0" type="device">
    <hal format="aidl">
        <name>android.hardware.wifi.supplicant</name>
        <version>5</version>
        <interface>
            <name>ISupplicant</name>
            <instance>default</instance>
        </interface>
    </hal>
</manifest>
SUPPVINTF
chmod 0644 "${OUT_SUPP_VINTF}"
chown root:root "${OUT_SUPP_VINTF}"

cat << 'SUPPRC' > "${OUT_SUPP_RC}"
service wpa_supplicant /vendor/bin/hw/wpa_supplicant \
    -O/data/vendor/wifi/wpa/sockets \
    -g@android:wpa_wlan0
    interface aidl android.hardware.wifi.supplicant.ISupplicant/default
    class main
    socket wpa_wlan0 dgram 660 wifi wifi
    user wifi
    group wifi net_raw net_admin
    capabilities NET_RAW NET_ADMIN
    disabled
    oneshot
SUPPRC
chmod 0644 "${OUT_SUPP_RC}"
chown root:root "${OUT_SUPP_RC}"

cat << 'WPACONF' > "${OUT_WPA_CONF}"
update_config=1
eapol_version=1
ap_scan=1
fast_reauth=1
pmf=1
WPACONF
chmod 0644 "${OUT_WPA_CONF}"
chown root:root "${OUT_WPA_CONF}"

DATA_WPA_CONF="/home/tablet/.local/share/waydroid/data/vendor/wifi/wpa/wpa_supplicant.conf"
if [[ -f "${DATA_WPA_CONF}" ]] && grep -qE '^\s*ctrl_interface=wlan0\s*$' "${DATA_WPA_CONF}"; then
  sed -i '/^[[:space:]]*ctrl_interface=wlan0[[:space:]]*$/d' "${DATA_WPA_CONF}"
fi

if [[ -f "${CFG_FILE}" ]]; then
  python3 - "${CFG_FILE}" << 'FIXCFG'
from pathlib import Path
import re
import sys

cfg_p = Path(sys.argv[1])
txt = cfg_p.read_text(encoding="utf-8")
if re.search(r"(?m)^\s*mount_overlays\s*=", txt):
    txt = re.sub(r"(?m)^\s*mount_overlays\s*=.*$", "mount_overlays = True", txt, count=1)
elif "[waydroid]" in txt:
    txt = txt.replace("[waydroid]", "[waydroid]\nmount_overlays = True", 1)
cfg_p.write_text(txt, encoding="utf-8", newline="\n")
FIXCFG
fi

if [[ -f "${NODES_FILE}" ]]; then
  for entry in \
    "lxc.mount.entry = /sys/class/backlight/w737_bl dev/w737_backlight none bind,create=dir,optional 0 0" \
    "lxc.mount.entry = /run/w737-hw dev/w737_hw none bind,create=dir,optional 0 0" \
    "lxc.mount.entry = /dev/rfkill dev/rfkill none bind,create=file,optional 0 0"; do
    key="${entry%%=*}"
    target_rel="$(awk '{print $4}' <<< "${entry}")"
    if ! grep -qF " ${target_rel} " "${NODES_FILE}"; then
      echo "${entry}" >> "${NODES_FILE}"
    fi
  done
fi

touch "${PROP_FILE}"
PROP_TARGETS=("${PROP_FILE}")
if [[ -f /var/lib/waydroid/waydroid.prop ]]; then
  PROP_TARGETS+=("/var/lib/waydroid/waydroid.prop")
fi
python3 - "${PROP_TARGETS[@]}" << 'HALPROPS'
import os
from pathlib import Path
import re
import sys

tz = "Asia/Ho_Chi_Minh"
try:
    lt = Path("/etc/localtime")
    if lt.exists():
        rp = os.path.realpath(lt).replace("\\", "/")
        if "/zoneinfo/" in rp:
            cand = rp.split("/zoneinfo/", 1)[1].strip("/")
            for pfx in ("posix/", "right/"):
                if cand.startswith(pfx):
                    cand = cand[len(pfx):]
            if cand not in ("", "UTC", "Etc/UTC", "Etc/GMT", "GMT", "Universal") and re.fullmatch(r"[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)+", cand):
                tz = cand
except OSError:
    pass

desired_base = {
    "ro.config.media_vol_steps": "25",
    "persist.sys.timezone": tz,
}
remove_keys = {"persist.waydroid.fake_wifi", "debug.stagefright.ccodec"}
for idx, p_str in enumerate(sys.argv[1:]):
    p = Path(p_str)
    lines = p.read_text(encoding="utf-8").splitlines() if p.is_file() else []
    desired = desired_base if idx == 0 else {}
    out = []
    seen = set()
    for ln in lines:
        if "=" in ln and not ln.lstrip().startswith("#"):
            k = ln.split("=", 1)[0].strip()
            if k in remove_keys:
                continue
            if k in desired:
                out.append(f"{k}={desired[k]}")
                seen.add(k)
                continue
        out.append(ln)
    for k, v in desired.items():
        if k not in seen:
            out.append(f"{k}={v}")
    p.write_text("\n".join(out) + "\n", encoding="utf-8", newline="\n")
HALPROPS

# Remove stale Android 13 software VP9 override so c2.v4l2 hardware decode stays primary
rm -f \
  "${OVERLAY_VENDOR}/etc/media_codecs_google_video.xml" \
  "${RW_VENDOR}/etc/media_codecs_google_video.xml"

# Restore A16 swcodec (xHE-AAC audio + VP8 + 720p-capped AV1) alongside primary c2.v4l2 hardware decode
mkdir -p "$(dirname "${OUT_MEDIA_CODECS_XML}")"
rm -f "${RW_VENDOR}/etc/media_codecs.xml"
cat << 'MEDIACODECSXML' > "${OUT_MEDIA_CODECS_XML}.tmp"
<?xml version="1.0" encoding="utf-8" ?>
<MediaCodecs>
    <Settings>
        <Setting name="max-video-encoder-input-buffers" value="12" />
    </Settings>

    <Include href="media_codecs_v4l2_c2_video.xml" />
    <Include href="media_codecs_google_audio.xml" />
    <Include href="media_codecs_google_telephony.xml" />
    <Include href="media_codecs_google_video.xml" />

    <Decoders>
        <MediaCodec name="c2.android.vp8.decoder" type="video/x-vnd.on2.vp8" rank="512">
            <Limit name="size" min="2x2" max="1920x1080" />
            <Limit name="alignment" value="2x2" />
            <Limit name="block-size" value="16x16" />
            <Limit name="block-count" range="1-8160" />
            <Limit name="blocks-per-second" range="1-489600" />
            <Limit name="bitrate" range="1-40000000" />
            <Feature name="adaptive-playback" />
        </MediaCodec>
        <MediaCodec name="c2.android.av1-dav1d.decoder" type="video/av01" rank="512">
            <Limit name="size" min="2x2" max="1280x720" />
            <Limit name="alignment" value="2x2" />
            <Limit name="block-size" value="16x16" />
            <Limit name="block-count" range="1-3680" />
            <Limit name="blocks-per-second" range="1-220800" />
            <Limit name="bitrate" range="1-20000000" />
            <Feature name="adaptive-playback" />
        </MediaCodec>
    </Decoders>
</MediaCodecs>
MEDIACODECSXML
chmod 0644 "${OUT_MEDIA_CODECS_XML}.tmp"
chown root:root "${OUT_MEDIA_CODECS_XML}.tmp"
mv -f "${OUT_MEDIA_CODECS_XML}.tmp" "${OUT_MEDIA_CODECS_XML}"

# Ensure c2.v4l2 hardware decoders omit adaptive-playback (avoids DRC EBUSY -> 480p action.sfr fallback)
OUT_C2_XML="${OVERLAY_VENDOR}/etc/media_codecs_v4l2_c2_video.xml"
RW_C2_XML="${RW_VENDOR}/etc/media_codecs_v4l2_c2_video.xml"
C2_TMP_XML="${BUILD_DIR}/media_codecs_v4l2_c2_video.orig.xml"
rm -f "${C2_TMP_XML}"
extract_from_container_or_img /vendor/etc/media_codecs_v4l2_c2_video.xml "${C2_TMP_XML}"
if [[ ! -s "${C2_TMP_XML}" && -s "${OUT_C2_XML}" ]]; then
  cp -f "${OUT_C2_XML}" "${C2_TMP_XML}"
fi
if [[ -s "${C2_TMP_XML}" ]]; then
  mkdir -p "$(dirname "${OUT_C2_XML}")"
  rm -f "${RW_C2_XML}"
  { grep -v "adaptive-playback" "${C2_TMP_XML}" || true; } > "${OUT_C2_XML}.tmp"
  if [[ -s "${OUT_C2_XML}.tmp" ]]; then
    chmod 0644 "${OUT_C2_XML}.tmp"
    chown root:root "${OUT_C2_XML}.tmp"
    mv -f "${OUT_C2_XML}.tmp" "${OUT_C2_XML}"
    echo "Verified ${OUT_C2_XML} (adaptive-playback stripped for hardware c2.v4l2 decode)"
  else
    rm -f "${OUT_C2_XML}.tmp"
  fi
fi

# Tune Adreno 630 devfreq polling_interval to 10ms (matches 16.6ms 60Hz VSync budget)
if [[ -w /sys/class/devfreq/5000000.gpu/polling_interval ]]; then
  echo 10 > /sys/class/devfreq/5000000.gpu/polling_interval 2>/dev/null || true
fi

install_a16_widevine_l3_overlay() {
  local need_wv=1
  if [[ -s "${OUT_WV_BIN}" && -s "${OVERLAY_VENDOR}/lib64/wv_media_drm_flags_c_lib.so" && -s "${OUT_WV_VINTF}" && -s "${OUT_WV_RC}" ]]; then
    if readelf -h "${OUT_WV_BIN}" 2>/dev/null | grep -q "AArch64" && grep -q "LD_LIBRARY_PATH /vendor/lib64/widevine:/vendor/lib64" "${OUT_WV_RC}" 2>/dev/null; then
      need_wv=0
    fi
  fi

  if [[ "${need_wv}" == "1" ]]; then
    echo "Installing Android 16 64-bit Widevine L3 AIDL DRM HAL (for TV360 & DRM apps)..."
    local apex_zip="${BUILD_DIR}/widevine-a16.apex"
    local payload_img="${BUILD_DIR}/widevine_payload.img"
    local mnt_wv=""
    local lxc_pid=""
    rm -f "${apex_zip}" "${payload_img}"
    if [[ ! -d /sys/class/net/wlan0 ]]; then
      lxc_pid="$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -pH 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [[ -n "${lxc_pid}" && "${lxc_pid}" != "0" ]]; then
      nsenter -t "${lxc_pid}" -n curl -fsSL --retry 3 "${WV_A16_URL}" -o "${apex_zip}" 2>/dev/null || true
    fi
    if [[ ! -s "${apex_zip}" ]]; then
      if ! curl -fsSL --retry 3 "${WV_A16_URL}" -o "${apex_zip}"; then
        echo "WARNING: Could not download Android 16 Widevine APEX; skipping Widevine L3 overlay" >&2
        return 0
      fi
    fi
    if ! echo "${WV_A16_SHA256}  ${apex_zip}" | sha256sum -c -; then
      echo "WARNING: Android 16 Widevine APEX SHA-256 mismatch; skipping Widevine L3 overlay" >&2
      rm -f "${apex_zip}"
      return 0
    fi
    python3 - "${apex_zip}" "${payload_img}" << 'EXWVPAYLOAD'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    with open(sys.argv[2], "wb") as out:
        out.write(zf.read("apex_payload.img"))
EXWVPAYLOAD
    mnt_wv="$(mktemp -d /tmp/w737-wvmnt.XXXXXX)"
    if mount -o ro,loop "${payload_img}" "${mnt_wv}" 2>/dev/null; then
      rm -rf \
        "${OVERLAY_VENDOR}/lib/libwvaidl.so" \
        "${OVERLAY_VENDOR}/lib64/libwvaidl.so" \
        "${OVERLAY_VENDOR}/bin/move_widevine_data.sh" \
        "${OUT_WV_LIB64_DIR}" \
        "${RW_VENDOR}/bin/hw/android.hardware.drm-service.widevine" \
        "${RW_VENDOR}/etc/vintf/manifest/manifest_android.hardware.drm-service.widevine.xml" \
        "${RW_VENDOR}/etc/init/android.hardware.drm-service.widevine.rc" \
        "${RW_VENDOR}/lib64/widevine" \
        "${RW_VENDOR}/lib64/libaconfig_storage_read_api_cc.so" \
        "${RW_VENDOR}/lib64/wv_media_drm_flags_c_lib.so"
      mkdir -p "$(dirname "${OUT_WV_BIN}")" "$(dirname "${OUT_WV_VINTF}")" "$(dirname "${OUT_WV_RC}")" "${OUT_WV_LIB64_DIR}" "${OVERLAY_VENDOR}/lib64"
      cp -f "${mnt_wv}/bin/hw/android.hardware.drm-service.widevine" "${OUT_WV_BIN}"
      chmod 0755 "${OUT_WV_BIN}"
      chown root:root "${OUT_WV_BIN}"
      for so in "${mnt_wv}"/lib64/*.so; do
        [[ -f "${so}" ]] || continue
        base_so="$(basename "${so}")"
        if [[ "${base_so}" == "liboemcrypto.so" ]]; then
          continue
        fi
        cp -f "${so}" "${OUT_WV_LIB64_DIR}/${base_so}"
        chmod 0644 "${OUT_WV_LIB64_DIR}/${base_so}"
        chown root:root "${OUT_WV_LIB64_DIR}/${base_so}"
      done
      for extra_so in libaconfig_storage_read_api_cc.so wv_media_drm_flags_c_lib.so; do
        if [[ -f "${mnt_wv}/lib64/${extra_so}" ]]; then
          cp -f "${mnt_wv}/lib64/${extra_so}" "${OVERLAY_VENDOR}/lib64/${extra_so}"
          chmod 0644 "${OVERLAY_VENDOR}/lib64/${extra_so}"
          chown root:root "${OVERLAY_VENDOR}/lib64/${extra_so}"
        fi
      done
      umount "${mnt_wv}" >/dev/null 2>&1 || true
      cat << 'WVA16VINTF' > "${OUT_WV_VINTF}"
<manifest version="1.0" type="device">
    <hal format="aidl">
        <name>android.hardware.drm</name>
        <version>1</version>
        <fqname>IDrmFactory/widevine</fqname>
    </hal>
</manifest>
WVA16VINTF
      chmod 0644 "${OUT_WV_VINTF}"
      chown root:root "${OUT_WV_VINTF}"

      cat << 'WVA16RC' > "${OUT_WV_RC}"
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
WVA16RC
      chmod 0644 "${OUT_WV_RC}"
      chown root:root "${OUT_WV_RC}"
      echo "Installed Android 16 64-bit Widevine L3 AIDL HAL into ${OVERLAY_VENDOR}"
    else
      echo "WARNING: Could not loop-mount ${payload_img}; skipping Widevine L3 overlay" >&2
    fi
    rmdir "${mnt_wv}" >/dev/null 2>&1 || true
    rm -f "${apex_zip}" "${payload_img}"
  else
    echo "Android 16 64-bit Widevine L3 AIDL HAL already staged"
  fi

  local wd
  for wd in /home/tablet/.local/share/waydroid/data /var/lib/waydroid/data; do
    if [[ -d "${wd}/vendor" ]]; then
      mkdir -p "${wd}/vendor/mediadrm"
      chown 1013:1031 "${wd}/vendor/mediadrm" 2>/dev/null || true
      chmod 0770 "${wd}/vendor/mediadrm" 2>/dev/null || true
    fi
  done
}

upgrade_venus_1440p60_live_opp() {
  local vdec="/usr/src/gb2-venus-1.0/venus/vdec.c"
  local pm_c="/usr/src/gb2-venus-1.0/venus/pm_helpers.c"
  if [[ ! -f "${vdec}" || ! -f "${pm_c}" ]]; then
    echo "Skipping gb2-venus 1440p60 live OPP upgrade (${vdec} or ${pm_c} not found)"
    return 0
  fi
  if [[ ! -f "${vdec}.orig-30fps" ]]; then
    cp -a "${vdec}" "${vdec}.orig-30fps"
  fi
  if [[ ! -f "${pm_c}.orig-pm" ]]; then
    cp -a "${pm_c}" "${pm_c}.orig-pm"
  fi

  local res
  res="$(python3 - "${vdec}" "${pm_c}" << 'PATCHVENUSLIVE'
from pathlib import Path
import re
import sys

vdec_p = Path(sys.argv[1])
pm_p = Path(sys.argv[2])

vdec_txt = vdec_p.read_text(encoding="utf-8")
pm_txt = pm_p.read_text(encoding="utf-8")
changed = False

if not re.search(
    r"inst->fps\s*=\s*60;\r?\n[ \t]+inst->timeperframe\.numerator\s*=\s*1;\r?\n[ \t]+inst->timeperframe\.denominator\s*=\s*60;",
    vdec_txt,
):
    vdec_new, n_fps = re.subn(
        r"([ \t]+)inst->fps\s*=\s*30;(\r?\n)\1inst->timeperframe\.numerator\s*=\s*1;\2\1inst->timeperframe\.denominator\s*=\s*30;",
        r"\1inst->fps = 60;\n\1inst->timeperframe.numerator = 1;\n\1inst->timeperframe.denominator = 60;",
        vdec_txt,
        count=1,
    )
    if n_fps != 1:
        raise SystemExit(f"ERROR: Expected default 30fps block not found in {vdec_p}")
    vdec_p.write_text(vdec_new, encoding="utf-8", newline="\n")
    changed = True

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
    changed = True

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
    changed = True

if changed:
    pm_p.write_text(pm_txt, encoding="utf-8", newline="\n")
    print("PATCHED")
else:
    print("ALREADY_OK")
PATCHVENUSLIVE
)"

  local kver mod_path need_dkms=0
  kver="$(uname -r)"
  mod_path="$(modinfo -n venus_dec 2>/dev/null || true)"
  if [[ "${res}" == "PATCHED" || -z "${mod_path}" || "${pm_c}" -nt "${mod_path}" || "${vdec}" -nt "${mod_path}" ]]; then
    need_dkms=1
  fi

  if [[ "${need_dkms}" == "1" ]]; then
    echo "Rebuilding gb2-venus/1.0 DKMS for ${kver} (533MHz 1440p60 OPP + split-OPB BW)..."
    dkms remove -m gb2-venus -v 1.0 -k "${kver}" >/dev/null 2>&1 || true
    dkms build -m gb2-venus -v 1.0 -k "${kver}"
    dkms install -m gb2-venus -v 1.0 -k "${kver}" --force
    VENUS_RELOAD_NEEDED=1
    if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
      modprobe -r venus_dec venus_enc venus_core >/dev/null 2>&1 || true
      modprobe venus_core >/dev/null 2>&1 || true
      modprobe venus_dec >/dev/null 2>&1 || true
      modprobe venus_enc >/dev/null 2>&1 || true
      chmod 0666 /dev/video12 /dev/video13 >/dev/null 2>&1 || true
      VENUS_RELOAD_NEEDED=0
    fi
  else
    echo "gb2-venus/1.0 DKMS already has 533MHz 1440p60 live OPP & split-OPB BW"
  fi
}

upgrade_venus_1440p60_live_opp
install_a16_widevine_l3_overlay

echo "=== [5/6] Staging System W737Control.apk v4.1 & Activating Native Wi-Fi / Bluetooth / HALs ==="
if ! stage_system_control_apk; then
  echo "WARNING: Could not download ${APK_URL}; keeping existing W737Control.apk if present" >&2
fi

if [[ "${RESTART_WAYDROID}" == "true" ]]; then
  echo "Restarting Waydroid container to activate Wi-Fi (phy0 netns), System Bluetooth Settings & C Backlight HAL..."
  restart_waydroid_and_wait
else
  rm -f /run/w737-hw/wifi-setup.pause
fi

install_native_control_apk

if [[ -f /var/lib/w737-seed-wifi.json ]] && waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  for _w in $(seq 1 20); do
    if waydroid shell -- cmd wifi status 2>/dev/null | grep -q "Wifi is connected"; then
      break
    fi
    sleep 1
  done
fi

/usr/local/sbin/w737-hw-daemon --sync-time >/dev/null 2>&1 || true

echo "=== [6/6] Verification Summary ==="
print_native_status

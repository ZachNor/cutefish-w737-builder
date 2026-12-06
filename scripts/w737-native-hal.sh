#!/usr/bin/env bash
set -euo pipefail

MODE="apply"
RESTART_WAYDROID="true"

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
RW_VENDOR="/var/lib/waydroid/overlay_rw/vendor"
OUT_LIGHT_SO="${OVERLAY_VENDOR}/lib64/libw737_light_fix.so"
OUT_LIGHT_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.light@2.0-service.waydroid.rc"
OUT_VOL_XML="${OVERLAY_VENDOR}/etc/audio_policy_volumes.xml"
CFG_FILE="/var/lib/waydroid/waydroid.cfg"
PROP_FILE="/var/lib/waydroid/waydroid_base.prop"
NODES_FILE="/var/lib/waydroid/lxc/waydroid/config_nodes"
APK_URL="https://github.com/ZachNor/cutefish-w737-builder/releases/download/w737-control-latest/W737Control.apk"

print_native_status() {
  echo ""
  echo "=== [NATIVE HAL STATUS] W737 Display, Unified Audio, Unix Socket & App ==="
  systemctl is-active w737-hw-daemon.service 2>/dev/null | sed 's/^/w737-hw-daemon.service: /' || echo "w737-hw-daemon.service: inactive"
  ls -la /run/w737-hw/control.sock 2>/dev/null || echo "/run/w737-hw/control.sock: missing"
  ls -la /sys/class/backlight/w737_bl/brightness /sys/class/backlight/w737_bl/max_brightness 2>/dev/null || echo "w737_bl sysfs: missing"
  ls -la "${OUT_LIGHT_SO}" "${OUT_LIGHT_RC}" "${OUT_VOL_XML}" 2>/dev/null || true
  grep -E 'w737_backlight|w737_hw' "${NODES_FILE}" 2>/dev/null || echo "(no LXC w737_backlight/w737_hw mounts in config_nodes)"
  grep -E 'persist\.waydroid\.fake_wifi|ro\.config\.media_vol_steps' "${PROP_FILE}" 2>/dev/null || echo "(no fake_wifi / media_vol_steps in waydroid_base.prop)"

  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    waydroid shell -- sh -c '
      echo "Container /dev/w737_backlight:"; ls -la /dev/w737_backlight/brightness /dev/w737_backlight/max_brightness 2>/dev/null || echo "  missing"
      echo "Container /dev/w737_hw:"; ls -la /dev/w737_hw/control.sock 2>/dev/null || echo "  missing"
      echo "fake_wifi=$(getprop persist.waydroid.fake_wifi) media_vol_steps=$(getprop ro.config.media_vol_steps)"
      LPID=$(pidof android.hardware.light@2.0-service.waydroid 2>/dev/null || true)
      if [ -n "$LPID" ]; then
        echo "light-hal PID=$LPID $(grep -o libw737_light_fix.so /proc/$LPID/maps 2>/dev/null | head -n1 || echo NOT_PRELOADED)"
      else
        echo "light-hal PID: not running"
      fi
      dumpsys package com.w737.control 2>/dev/null | grep -E "versionCode=|versionName=" | head -n 3 || true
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

install_native_control_apk() {
  if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    if [[ "${MODE}" == "apk-only" ]]; then
      echo "ERROR: Waydroid container is not RUNNING; start Waydroid first." >&2
      exit 1
    fi
    echo "WARNING: Waydroid container is not RUNNING; skipping W737Control.apk install." >&2
    return 0
  fi

  local TMP_APK="/tmp/W737Control-native.apk"
  rm -f "${TMP_APK}"
  if ! (curl -fL --retry 4 "${APK_URL}" -o "${TMP_APK}" && [[ -s "${TMP_APK}" ]] && [[ "$(wc -c < "${TMP_APK}")" -gt 4096 ]]); then
    rm -f "${TMP_APK}"
    if [[ "${MODE}" == "apk-only" ]]; then
      echo "ERROR: Could not download ${APK_URL}" >&2
      exit 1
    fi
    echo "WARNING: Could not download ${APK_URL}; skipping APK update" >&2
    return 0
  fi

  local APK_SZ OLD_TILES PM_OUT VER_INFO TOKEN_FILE APP_UG
  APK_SZ="$(wc -c < "${TMP_APK}" | tr -d '[:space:]')"
  OLD_TILES="$(waydroid shell -- settings get secure sysui_qs_tiles 2>/dev/null | tr -d '\r\n' || true)"

  PM_OUT="$(waydroid shell -- pm install -r -S "${APK_SZ}" < "${TMP_APK}" 2>&1 || true)"
  if [[ "${PM_OUT}" != *"Success"* ]]; then
    echo "Existing APK signature differs or upgrade rejected (${PM_OUT%%$'\n'*}); clean-reinstalling com.w737.control..."
    waydroid shell -- sh -c 'cat > /data/local/tmp/W737Control.apk && chmod 0644 /data/local/tmp/W737Control.apk' < "${TMP_APK}"
    waydroid shell -- pm uninstall com.w737.control >/dev/null 2>&1 || true
    PM_OUT="$(waydroid shell -- pm install -r /data/local/tmp/W737Control.apk 2>&1 || true)"
    waydroid shell -- rm -f /data/local/tmp/W737Control.apk >/dev/null 2>&1 || true
  fi
  rm -f "${TMP_APK}"

  if [[ "${PM_OUT}" != *"Success"* ]]; then
    echo "ERROR: Failed to install W737Control.apk: ${PM_OUT}" >&2
    exit 1
  fi

  VER_INFO="$(waydroid shell -- sh -c 'dumpsys package com.w737.control 2>/dev/null | grep -E "versionCode=|versionName=" | head -n 2 | tr "\n" " "' | tr -d '\r' || true)"
  echo "Installed W737Control.apk (${APK_SZ} bytes) -> ${VER_INFO}"

  TOKEN_FILE="/etc/w737-control.token"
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

  if [[ -n "${OLD_TILES}" && "${OLD_TILES}" != "null" && "${OLD_TILES}" == *"com.w737.control"* ]]; then
    waydroid shell -- settings put secure sysui_qs_tiles "${OLD_TILES}" >/dev/null 2>&1 || true
  fi
  waydroid shell -- sh -c '
    cmd statusbar add-tile com.w737.control/com.w737.control.WifiTileService >/dev/null 2>&1 || true
    cmd statusbar add-tile com.w737.control/com.w737.control.BluetoothTileService >/dev/null 2>&1 || true
    cmd statusbar add-tile com.w737.control/com.w737.control.WindowsTileService >/dev/null 2>&1 || true
    dumpsys deviceidle whitelist +com.w737.control >/dev/null 2>&1 || true
    cmd appops set com.w737.control START_FOREGROUND allow >/dev/null 2>&1 || true
    cmd appops set com.w737.control RUN_IN_BACKGROUND allow >/dev/null 2>&1 || true
    cmd appops set com.w737.control RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1 || true
    am force-stop com.w737.control >/dev/null 2>&1 || true
    am start-foreground-service -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || am startservice -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || true
  ' >/dev/null 2>&1 || true
}

if [[ "${MODE}" == "apk-only" ]]; then
  echo "=== [APK-ONLY] Upgrading Native W737Control.apk v2.0 & Quick Settings tiles ==="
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
    /etc/tmpfiles.d/w737-hw.conf \
    /etc/udev/rules.d/99-w737-backlight-hal.rules \
    "${OUT_LIGHT_SO}" "${OUT_LIGHT_RC}" "${OUT_VOL_XML}" \
    "${RW_VENDOR}/lib64/libw737_light_fix.so" \
    "${RW_VENDOR}/etc/init/android.hardware.light@2.0-service.waydroid.rc" \
    "${RW_VENDOR}/etc/audio_policy_volumes.xml"
  rm -rf /run/w737-hw
  if [[ -f "${NODES_FILE}" ]]; then
    sed -i '\|w737_backlight|d; \|w737_hw|d' "${NODES_FILE}"
  fi
  if [[ -f "${PROP_FILE}" ]]; then
    sed -i '/^persist\.waydroid\.fake_wifi=/d; /^ro\.config\.media_vol_steps=/d' "${PROP_FILE}"
  fi
  udevadm control --reload-rules >/dev/null 2>&1 || true
  systemctl daemon-reload >/dev/null 2>&1 || true
  echo "Native HAL overlays removed cleanly. Restart Waydroid or reboot to apply."
  exit 0
fi

echo "=== [1/6] Configuring udev backlight permissions, tmpfiles & w737-hw-daemon (Unix Socket + AVRCP Sync) ==="
mkdir -p /etc/udev/rules.d /etc/tmpfiles.d /etc/systemd/system /run/w737-hw
chmod 0755 /run/w737-hw

cat << 'BLUDEV' > /etc/udev/rules.d/99-w737-backlight-hal.rules
ACTION=="add|bind|change", SUBSYSTEM=="backlight", KERNEL=="w737_bl", RUN+="/bin/chown 1000:1000 /sys/class/backlight/%k/brightness /sys/class/backlight/%k/bl_power", RUN+="/bin/chmod 0664 /sys/class/backlight/%k/brightness /sys/class/backlight/%k/bl_power"
BLUDEV
chmod 0644 /etc/udev/rules.d/99-w737-backlight-hal.rules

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

cat << 'HWDAEMON' > /usr/local/sbin/w737-hw-daemon
#!/usr/bin/env python3
"""Native Unix-socket hardware control & real-time PipeWire AVRCP volume daemon for Galaxy Book2 W737."""
from http.server import ThreadingHTTPServer
import hmac
import json
import os
from pathlib import Path
import pwd
import re
import socket
import socketserver
import struct
import subprocess
import threading
import time

SOCK_DIR = Path("/run/w737-hw")
SOCK_PATH = SOCK_DIR / "control.sock"
TOKEN_PATH = Path("/etc/w737-control.token")
BRIGHTNESS_SAVE = Path("/run/w737-saved-brightness")
ORIENT_APPS_FILE = Path("/var/lib/w737-free-orient-apps.txt")
ORIENT_EXCLUDE_FILE = Path("/etc/w737-compat-exclude.txt")
AB_CTL = Path("/usr/local/sbin/w737-autobrightness-ctl")
CAM_CTL = Path("/usr/local/sbin/w737-camera-ctl")
ANDROID_PKG_RE = re.compile(r"^[A-Za-z0-9_.]+$")

_SUB_LOCK = threading.Lock()
_SUBSCRIBERS: list[object] = []
_SUPPRESS_SINK_UNTIL = 0.0
_LAST_PUSHED_VOL: tuple[int, bool] | None = None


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
    for cand in (
        Path("/home/tablet/.local/share/waydroid/data/data/com.w737.control"),
        Path("/var/lib/waydroid/rootfs/data/data/com.w737.control"),
    ):
        try:
            if cand.exists():
                uids.add(os.stat(cand).st_uid)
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
    while True:
        enforce_waydroid_stream_unity()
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
                if "sink-input" in raw_line and ("new" in raw_line or "change" in raw_line):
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


def get_wifi_status() -> dict[str, object]:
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
    ips = [x for x in ip_out.split() if not x.startswith("192.168.240.") and ":" not in x]
    return {
        "enabled": enabled,
        "state": state,
        "ssid": conn,
        "freq_mhz": freq_mhz,
        "ip": ips[0] if ips else (ip_out.split()[0] if ip_out else ""),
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


def get_bt_devices() -> dict[str, object]:
    _, show, _ = run_cmd(["bluetoothctl", "show"], timeout=5)
    powered = "Powered: yes" in show
    _, paired_out, _ = run_cmd(["bluetoothctl", "devices", "Paired"], timeout=5)
    _, all_out, _ = run_cmd(["bluetoothctl", "devices"], timeout=5)
    paired_macs = {ln.split()[1] for ln in paired_out.splitlines() if ln.startswith("Device ") and len(ln.split()) >= 2}
    devices = []
    for line in all_out.splitlines():
        if not line.startswith("Device "):
            continue
        parts = line.split(" ", 2)
        if len(parts) < 3:
            continue
        mac, name = parts[1], parts[2]
        _, info, _ = run_cmd(["bluetoothctl", "info", mac], timeout=4)
        devices.append({
            "mac": mac,
            "name": name,
            "paired": mac in paired_macs,
            "bonded": "Bonded: yes" in info,
            "connected": "Connected: yes" in info,
        })
    devices.sort(key=lambda d: (not d["connected"], not d["paired"], d["name"].lower()))
    return {"powered": powered, "devices": devices}


def connect_bt_device(mac: str) -> dict[str, object]:
    _, info_before, _ = run_cmd(["bluetoothctl", "info", mac], timeout=5)
    if "Paired: yes" in info_before and "Bonded: no" in info_before:
        run_cmd(["bluetoothctl", "remove", mac], timeout=6)
        info_before = ""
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
                proc.stdin.write("agent NoInputNoOutput\ndefault-agent\nscan on\n")
                proc.stdin.flush()
                time.sleep(2.5)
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


def get_orientation_apps() -> dict[str, object]:
    enabled: list[str] = []
    if ORIENT_APPS_FILE.is_file():
        enabled = [ln.strip() for ln in ORIENT_APPS_FILE.read_text(encoding="utf-8").splitlines() if ANDROID_PKG_RE.fullmatch(ln.strip())]
    return {"ok": True, "enabled": enabled}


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
    ORIENT_APPS_FILE.write_text("\n".join(sorted(cur)) + ("\n" if cur else ""), encoding="utf-8")
    excl = set()
    if ORIENT_EXCLUDE_FILE.is_file():
        excl = {ln.strip() for ln in ORIENT_EXCLUDE_FILE.read_text(encoding="utf-8").splitlines() if ln.strip()}
    if enabled:
        excl.discard(pkg)
    else:
        excl.add(pkg)
    ORIENT_EXCLUDE_FILE.write_text("\n".join(sorted(excl)) + ("\n" if excl else ""), encoding="utf-8")
    if enabled:
        run_cmd(["waydroid", "shell", "--", "sh", "-c", f"am compat enable FORCE_RESIZE_APP {pkg}; am compat enable OVERRIDE_ENABLE_COMPAT_IGNORE_REQUESTED_ORIENTATION {pkg}; am force-stop {pkg}"], timeout=8)
    else:
        run_cmd(["waydroid", "shell", "--", "sh", "-c", f"am compat disable FORCE_RESIZE_APP {pkg}; am compat disable OVERRIDE_ENABLE_COMPAT_IGNORE_REQUESTED_ORIENTATION {pkg}; am force-stop {pkg}"], timeout=8)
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
        rc, out, err = run_cmd(["bluetoothctl", "power", "on" if on else "off"], timeout=8)
        return {"ok": rc == 0, "out": out, "error": err}
    if cmd == "bt_scan":
        run_cmd(["bluetoothctl", "--timeout", "6", "scan", "on"], timeout=10)
        return {"ok": True, **get_bt_devices()}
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
    SOCK_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(SOCK_DIR, 0o755)
    try:
        SOCK_PATH.unlink()
    except FileNotFoundError:
        pass
    t = threading.Thread(target=audio_watch_loop, daemon=True)
    t.start()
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

BUILD_DIR="/tmp/w737_native_hal_build"
trap 'rm -rf "${BUILD_DIR}"' EXIT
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
  local part img_name rel_path mnt_dir
  if [[ "${cpath}" == /vendor/* ]]; then
    img_name="/etc/waydroid-extra/images/vendor.img"
    rel_path="${cpath#/vendor/}"
  else
    img_name="/etc/waydroid-extra/images/system.img"
    rel_path="${cpath#/system/}"
  fi
  if [[ -f "${img_name}" ]]; then
    mnt_dir="$(mktemp -d /tmp/w737-halmnt.XXXXXX)"
    if mount -o ro,loop "${img_name}" "${mnt_dir}" 2>/dev/null; then
      for cand in "${mnt_dir}/${rel_path}" "${mnt_dir}/system/${rel_path}"; do
        if [[ -s "${cand}" ]]; then
          cp -f "${cand}" "${out_file}"
          break
        fi
      done
      umount "${mnt_dir}" >/dev/null 2>&1 || true
    fi
    rmdir "${mnt_dir}" >/dev/null 2>&1 || true
  fi
  [[ -s "${out_file}" ]]
}

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  waydroid shell -- sh -c 'cat /apex/com.android.runtime/lib64/bionic/libc.so 2>/dev/null || cat /system/lib64/libc.so' > "${BUILD_DIR}/lib64/libc.so"
  waydroid shell -- sh -c 'cat /apex/com.android.runtime/lib64/bionic/libdl.so 2>/dev/null || cat /system/lib64/libdl.so' > "${BUILD_DIR}/lib64/libdl.so"
  waydroid shell -- sh -c 'cat /system/lib64/liblog.so 2>/dev/null || cat /apex/com.android.vndk.v33/lib64/liblog.so 2>/dev/null || cat /vendor/lib64/liblog.so' > "${BUILD_DIR}/lib64/liblog.so"
  waydroid shell -- cat /vendor/etc/audio_policy_volumes.xml > "${BUILD_DIR}/audio_policy_volumes.orig.xml" 2>/dev/null || true
else
  extract_from_container_or_img /system/lib64/libc.so "${BUILD_DIR}/lib64/libc.so"
  extract_from_container_or_img /system/lib64/libdl.so "${BUILD_DIR}/lib64/libdl.so"
  extract_from_container_or_img /system/lib64/liblog.so "${BUILD_DIR}/lib64/liblog.so"
fi

if [[ ! -s "${BUILD_DIR}/audio_policy_volumes.orig.xml" ]]; then
  extract_from_container_or_img /vendor/etc/audio_policy_volumes.xml "${BUILD_DIR}/audio_policy_volumes.orig.xml" || true
fi

for f in libc.so libdl.so liblog.so; do
  if [[ ! -s "${BUILD_DIR}/lib64/${f}" ]] || ! file "${BUILD_DIR}/lib64/${f}" | grep -q "ELF 64-bit"; then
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

echo "=== [4/6] Configuring LXC bind-mounts & Android 16 props (fake_wifi=* + 25 volume steps) ==="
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
    "lxc.mount.entry = /run/w737-hw dev/w737_hw none bind,create=dir,optional 0 0"; do
    key="${entry%%=*}"
    target_rel="$(awk '{print $4}' <<< "${entry}")"
    if ! grep -qF " ${target_rel} " "${NODES_FILE}"; then
      echo "${entry}" >> "${NODES_FILE}"
    fi
  done
fi

touch "${PROP_FILE}"
python3 - "${PROP_FILE}" << 'HALPROPS'
from pathlib import Path
import sys

p = Path(sys.argv[1])
lines = p.read_text(encoding="utf-8").splitlines() if p.is_file() else []
desired = {
    "persist.waydroid.fake_wifi": "*",
    "ro.config.media_vol_steps": "25",
}
out = []
seen = set()
for ln in lines:
    if "=" in ln and not ln.lstrip().startswith("#"):
        k = ln.split("=", 1)[0].strip()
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

echo "=== [5/6] Installing Native W737Control.apk v2.0 & activating overlays ==="
if [[ "${RESTART_WAYDROID}" == "true" ]]; then
  echo "Restarting Waydroid container to activate C backlight HAL, 0 dB volume curve & /dev/w737_hw socket..."
  waydroid session stop >/dev/null 2>&1 || true
  systemctl stop waydroid-container.service >/dev/null 2>&1 || true
  pkill -x cage 2>/dev/null || true
  sleep 2
  systemctl start waydroid-container.service
  chvt 1 >/dev/null 2>&1 || true
  systemctl restart getty@tty1.service >/dev/null 2>&1 || true
  for _i in $(seq 1 45); do
    sleep 2
    if waydroid status 2>/dev/null | grep -qE "Container:[[:space:]]+RUNNING"; then
      if [[ "$(waydroid shell -- sh -c '[ "$(getprop sys.boot_completed | tr -d "\r\n")" = "1" ] && [ "$(cmd user is-user-unlocked 0 2>/dev/null | tr -d "\r\n")" = "true" ] && echo ok' 2>/dev/null || true)" == "ok" ]]; then
        break
      fi
    fi
  done
fi

install_native_control_apk

echo "=== [6/6] Verification Summary ==="
print_native_status

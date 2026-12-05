#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-install}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

if [[ "${MODE}" == "--status" ]]; then
  echo "=== ZRAM ==="
  zramctl 2>/dev/null || cat /proc/swaps 2>/dev/null || true
  cat /etc/systemd/zram-generator.conf 2>/dev/null || true
  echo "=== Sysctl VM & RTC ==="
  sysctl vm.swappiness vm.vfs_cache_pressure vm.page-cluster 2>/dev/null || true
  echo "RTC local mode: $(timedatectl show -p LocalRTC --value 2>/dev/null || tail -n 1 /etc/adjtime 2>/dev/null || echo unknown)"
  echo "=== Services ==="
  systemctl is-active w737-autobrightness.service iio-sensor-proxy.service 2>/dev/null || true
  if [[ -x /usr/local/sbin/w737-autobrightness-ctl ]]; then
    /usr/local/sbin/w737-autobrightness-ctl status || true
  fi
  exit 0
fi

if [[ "${MODE}" == "--uninstall" ]]; then
  echo "=== Reverting W737 Power & Auto-Brightness Tuning ==="
  systemctl disable --now w737-autobrightness.service 2>/dev/null || true
  rm -f /etc/systemd/system/w737-autobrightness.service
  rm -f /usr/local/sbin/w737-autobrightness /usr/local/sbin/w737-autobrightness-ctl
  rm -f /run/w737-autobrightness.state.json /run/w737-autobrightness.pause
  rm -f /etc/NetworkManager/conf.d/99-w737-wifi-powersave.conf
  rm -f /etc/systemd/journald.conf.d/99-w737-compact.conf
  systemctl unmask iio-sensor-proxy.service 2>/dev/null || true
  systemctl daemon-reload
  systemctl restart systemd-journald 2>/dev/null || true
  echo "Reverted auto-brightness & power configs cleanly."
  exit 0
fi

echo "=== [1/5] Tuning ZRAM (fast lz4 up to 4GiB) & balanced VM memory pressure ==="
mkdir -p /etc/systemd /etc/sysctl.d
cat << 'ZRAMCONF' > /etc/systemd/zram-generator.conf
[zram0]
zram-size = min(ram, 4096)
compression-algorithm = lz4
swap-priority = 100
ZRAMCONF
chmod 0644 /etc/systemd/zram-generator.conf

# Remove stale 99-zram-4gb.conf (sorts after 99-w737-vm.conf) so it cannot override swappiness on reboot
rm -f /etc/sysctl.d/99-zram-4gb.conf

cat << 'VMCONF' > /etc/sysctl.d/99-w737-vm.conf
vm.swappiness = 60
vm.vfs_cache_pressure = 100
vm.page-cluster = 0
vm.dirty_background_ratio = 5
vm.dirty_ratio = 15
VMCONF
chmod 0644 /etc/sysctl.d/99-w737-vm.conf
sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-w737-vm.conf >/dev/null 2>&1 || true

# Apply ZRAM algorithm/size live only when swap usage fits comfortably in MemAvailable
if [[ -b /dev/zram0 ]]; then
  CUR_ALGO="$(zramctl --noheadings -o ALGORITHM /dev/zram0 2>/dev/null | xargs || true)"
  if [[ "${CUR_ALGO}" != "lz4" ]]; then
    MEM_AVAIL_KB="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    SWAP_USED_KB="$(awk '/\/dev\/zram0/ {print $4}' /proc/swaps 2>/dev/null || echo 0)"
    if [[ "${MEM_AVAIL_KB}" -gt $((SWAP_USED_KB + 262144)) ]]; then
      echo "Refreshing live zram0 to lz4 (MemAvailable=${MEM_AVAIL_KB}kB > SwapUsed=${SWAP_USED_KB}kB + 256MB)..."
      systemctl restart systemd-zram-setup@zram0.service 2>/dev/null || true
    else
      echo "Updated /etc/systemd/zram-generator.conf to lz4 (live swap busy; activates on next reboot)."
    fi
  fi
fi

echo "=== [2/5] Disabling redundant iio-sensor-proxy.service ==="
systemctl disable --now iio-sensor-proxy.service 2>/dev/null || true
systemctl mask iio-sensor-proxy.service 2>/dev/null || true

echo "=== [3/5] Enabling Wi-Fi power_save & bounding systemd-journald writes ==="
mkdir -p /etc/NetworkManager/conf.d /etc/systemd/journald.conf.d
cat << 'NMWIFI' > /etc/NetworkManager/conf.d/99-w737-wifi-powersave.conf
[connection]
wifi.powersave = 3
NMWIFI
chmod 0644 /etc/NetworkManager/conf.d/99-w737-wifi-powersave.conf

if command -v iw >/dev/null 2>&1 && iw dev wlan0 info >/dev/null 2>&1; then
  iw dev wlan0 set power_save on 2>/dev/null || true
fi

cat << 'JRNCONF' > /etc/systemd/journald.conf.d/99-w737-compact.conf
[Journal]
SystemMaxUse=32M
RuntimeMaxUse=16M
ForwardToSyslog=no
JRNCONF
chmod 0644 /etc/systemd/journald.conf.d/99-w737-compact.conf
systemctl restart systemd-journald 2>/dev/null || true

# Keep hardware RTC in LOCAL time so dual-booting Windows 11 <-> Android never jumps +/-7h
timedatectl set-local-rtc 1 --adjust-system-clock 2>/dev/null || printf '0.0 0 0.0\n0\nLOCAL\n' > /etc/adjtime

echo "=== [4/5] Installing Adaptive Auto-Brightness daemon & CLI ==="
mkdir -p /usr/local/sbin /var/lib

cat << 'AUTOBRIGHT' > /usr/local/sbin/w737-autobrightness
#!/usr/bin/env python3
"""Galaxy Book2 W737 adaptive auto-brightness daemon & control CLI.

Safety invariants:
  - Never wakes a black/blanked screen (brightness == 0 or bl_power != 0).
  - Probes hardware ALS (IIO / SLPI) if exposed by future firmware; otherwise
    uses an adaptive time-of-day + AC/battery curve.
  - Pauses automatically for 30 minutes when user changes brightness manually.
  - Never touches battery charge limits, lid suspend (s2idle), or UFS clkgate.
"""

from __future__ import annotations

from datetime import datetime
import json
import math
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time

ENABLED_FILE = Path("/var/lib/w737-autobrightness-enabled")
PAUSE_FILE = Path("/run/w737-autobrightness.pause")
STATE_FILE = Path("/run/w737-autobrightness.state.json")


def find_backlight_dir() -> Path | None:
    base = Path("/sys/class/backlight")
    if not base.is_dir():
        return None
    preferred = base / "w737_bl"
    if preferred.is_dir() and (preferred / "brightness").is_file():
        return preferred
    for entry in sorted(base.iterdir()):
        if (entry / "brightness").is_file() and (entry / "max_brightness").is_file():
            return entry
    return None


def read_backlight() -> tuple[Path | None, int, int, int]:
    bl = find_backlight_dir()
    if bl is None:
        return None, 0, 100, 0
    try:
        cur = int((bl / "brightness").read_text(encoding="utf-8").strip())
        max_b = max(1, int((bl / "max_brightness").read_text(encoding="utf-8").strip()))
        bl_pwr = 0
        pwr_file = bl / "bl_power"
        if pwr_file.is_file():
            bl_pwr = int(pwr_file.read_text(encoding="utf-8").strip())
        return bl, cur, max_b, bl_pwr
    except (OSError, ValueError):
        return bl, 0, 100, 4


def pct_to_raw(pct: int, max_b: int) -> int:
    pct = max(1, min(100, int(pct)))
    return max(1, min(max_b, round(pct * max_b / 100.0)))


def raw_to_pct(raw: int, max_b: int) -> int:
    if max_b <= 0:
        return 0
    return max(0, min(100, round(raw * 100.0 / max_b)))


def is_discharging() -> bool:
    ps_dir = Path("/sys/class/power_supply")
    if not ps_dir.is_dir():
        return False
    for dev in sorted(ps_dir.iterdir()):
        st_file = dev / "status"
        if not st_file.is_file():
            continue
        try:
            st = st_file.read_text(encoding="utf-8").strip().lower()
            if st == "discharging":
                return True
        except OSError:
            continue
    return False


def probe_iio_lux() -> float | None:
    iio = Path("/sys/bus/iio/devices")
    if not iio.is_dir():
        return None
    for dev in sorted(iio.iterdir()):
        for name in ("in_illuminance_input", "in_illuminance_raw", "in_illuminance0_input"):
            fp = dev / name
            if fp.is_file():
                try:
                    return max(0.0, float(fp.read_text(encoding="utf-8").strip()))
                except (OSError, ValueError):
                    pass
    return None


def probe_als_sensor_kind() -> str:
    if probe_iio_lux() is not None:
        return "iio_als"
    return "adaptive_clock"


def compute_target_pct(hour: float, discharging: bool, lux: float | None = None) -> int:
    """Compute target screen brightness percentage (15..100)."""
    if lux is not None:
        base = 18.0 + 20.0 * math.log10(max(1.0, float(lux)))
        return max(12, min(100, int(round(base))))

    h = float(hour) % 24.0
    if 6.0 <= h < 8.5:
        base_pct = 55
    elif 8.5 <= h < 17.5:
        base_pct = 70
    elif 17.5 <= h < 21.5:
        base_pct = 50
    else:
        base_pct = 28

    if discharging:
        base_pct -= 10
    return max(15, min(100, base_pct))


def load_enabled() -> bool:
    try:
        return ENABLED_FILE.read_text(encoding="utf-8").strip() != "0"
    except OSError:
        return True


def save_enabled(enabled: bool) -> None:
    ENABLED_FILE.parent.mkdir(parents=True, exist_ok=True)
    ENABLED_FILE.write_text("1\n" if enabled else "0\n", encoding="utf-8")


def read_pause_remaining() -> int:
    try:
        until = float(PAUSE_FILE.read_text(encoding="utf-8").strip())
        rem = int(round(until - time.time()))
        return max(0, rem)
    except (OSError, ValueError):
        return 0


def set_pause(seconds: int = 1800) -> int:
    sec = max(0, int(seconds))
    if sec == 0:
        PAUSE_FILE.unlink(missing_ok=True)
        return 0
    until = time.time() + sec
    PAUSE_FILE.parent.mkdir(parents=True, exist_ok=True)
    PAUSE_FILE.write_text(f"{until:.3f}\n", encoding="utf-8")
    return sec


def write_state(data: dict[str, object]) -> None:
    try:
        tmp = STATE_FILE.with_suffix(".tmp")
        tmp.write_text(json.dumps(data), encoding="utf-8")
        os.replace(tmp, STATE_FILE)
    except OSError:
        pass


def build_status() -> dict[str, object]:
    bl, cur_raw, max_b, bl_pwr = read_backlight()
    now = datetime.now()
    hour = now.hour + now.minute / 60.0
    disch = is_discharging()
    lux = probe_iio_lux()
    sensor = "iio_als" if lux is not None else "adaptive_clock"
    target_pct = compute_target_pct(hour, disch, lux)
    cur_pct = raw_to_pct(cur_raw, max_b)
    return {
        "ok": True,
        "enabled": load_enabled(),
        "paused_remaining": read_pause_remaining(),
        "sensor": sensor,
        "target_pct": target_pct,
        "current_pct": cur_pct,
        "screen_on": (cur_raw > 0 and bl_pwr == 0),
        "discharging": disch,
        "backlight": str(bl) if bl else "",
    }


def step_once(last_applied_pct: int | None) -> tuple[int | None, dict[str, object]]:
    st = build_status()
    write_state(st)
    if not st["enabled"]:
        return None, st

    pause_rem = int(st["paused_remaining"])
    if pause_rem > 0:
        return None, st

    bl, cur_raw, max_b, bl_pwr = read_backlight()
    if bl is None or cur_raw <= 0 or bl_pwr != 0:
        # Screen is blank/off — NEVER wake it.
        return last_applied_pct, st

    cur_pct = int(st["current_pct"])
    target_pct = int(st["target_pct"])

    # Detect manual override (>= 6% difference from our last written brightness)
    if last_applied_pct is not None and abs(cur_pct - last_applied_pct) >= 6:
        set_pause(1800)
        st["paused_remaining"] = 1800
        write_state(st)
        return None, st

    if cur_pct == target_pct:
        return cur_pct, st

    diff = target_pct - cur_pct
    if abs(diff) <= 2:
        next_pct = target_pct
    else:
        next_pct = cur_pct + (2 if diff > 0 else -2)

    new_raw = pct_to_raw(next_pct, max_b)
    try:
        (bl / "brightness").write_text(f"{new_raw}\n", encoding="utf-8")
        applied = raw_to_pct(new_raw, max_b)
        st["current_pct"] = applied
        write_state(st)
        return applied, st
    except OSError:
        return last_applied_pct, st


def run_daemon() -> int:
    stop = False

    def _on_sig(_s: int, _f: object) -> None:
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)

    last_applied: int | None = None
    while not stop:
        last_applied, st = step_once(last_applied)
        # Fast ramp while converging towards target, slow idle cadence otherwise
        stepping = (
            st.get("enabled")
            and int(st.get("paused_remaining", 0)) == 0
            and st.get("screen_on")
            and abs(int(st.get("target_pct", 0)) - int(st.get("current_pct", 0))) > 0
        )
        time.sleep(1.5 if stepping else 20.0)
    return 0


def run_cli() -> int:
    args = sys.argv[1:]
    if "--daemon" in args or Path(sys.argv[0]).name == "w737-autobrightness":
        if not args or args[0] == "--daemon":
            return run_daemon()

    cmd = args[0] if args else "status"
    if cmd == "status":
        print(json.dumps(build_status()))
        return 0
    if cmd == "on":
        save_enabled(True)
        set_pause(0)
        subprocess.run(["systemctl", "start", "w737-autobrightness.service"], capture_output=True, check=False)
        _, st = step_once(None)
        print(json.dumps(st))
        return 0
    if cmd == "off":
        save_enabled(False)
        set_pause(0)
        st = build_status()
        write_state(st)
        print(json.dumps(st))
        return 0
    if cmd == "pause":
        secs = int(args[1]) if len(args) >= 2 else 1800
        set_pause(secs)
        st = build_status()
        write_state(st)
        print(json.dumps(st))
        return 0
    if cmd == "apply-now":
        set_pause(0)
        _, st = step_once(None)
        print(json.dumps(st))
        return 0

    print(json.dumps({"ok": False, "error": "usage: w737-autobrightness-ctl [status|on|off|pause [sec]|apply-now]"}))
    return 1


if __name__ == "__main__":
    raise SystemExit(run_cli())
AUTOBRIGHT
chmod 0755 /usr/local/sbin/w737-autobrightness
ln -sf /usr/local/sbin/w737-autobrightness /usr/local/sbin/w737-autobrightness-ctl

if [[ ! -f /var/lib/w737-autobrightness-enabled ]]; then
  echo "1" > /var/lib/w737-autobrightness-enabled
fi

cat << 'ABSVC' > /etc/systemd/system/w737-autobrightness.service
[Unit]
Description=Galaxy Book2 W737 Adaptive Auto-Brightness Daemon
After=multi-user.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/w737-autobrightness --daemon
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
ABSVC

echo "=== [5/5] Enabling w737-autobrightness.service & verifying state ==="
systemctl daemon-reload
systemctl enable --now w737-autobrightness.service
systemctl restart w737-autobrightness.service

/usr/local/sbin/w737-autobrightness-ctl status
echo "Done! Power tuning + auto-brightness active."

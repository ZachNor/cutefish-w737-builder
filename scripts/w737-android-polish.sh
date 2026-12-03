#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/4] Fixing Qualcomm wcd934x audio popping (PipeWire + WirePlumber) ==="
mkdir -p /etc/wireplumber/wireplumber.conf.d /etc/pipewire/pipewire.conf.d /etc/pipewire/pipewire-pulse.conf.d

cat << 'WPNOPOP' > /etc/wireplumber/wireplumber.conf.d/51-w737-no-pop.conf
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
        audio.rate = 48000
        api.alsa.period-size = 1024
        api.alsa.headroom = 1024
      }
    }
  }
]
WPNOPOP

cat << 'PWAUDIO' > /etc/pipewire/pipewire.conf.d/51-w737-audio.conf
context.properties = {
  default.clock.rate = 48000
  default.clock.allowed-rates = [ 48000 ]
  default.clock.min-quantum = 1024
}
PWAUDIO

cat << 'PWPULSE' > /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf
pulse.properties = {
  pulse.min.req = 1024/48000
  pulse.min.quantum = 1024/48000
}
PWPULSE

if id -u tablet >/dev/null 2>&1; then
  TABLET_UID="$(id -u tablet)"
  if [[ -d "/run/user/${TABLET_UID}" ]]; then
    su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${TABLET_UID} systemctl --user restart pipewire pipewire-pulse wireplumber" || true
  fi
fi

echo "=== [2/4] Installing Wacom W9013 S Pen direct touch bridge for Cage + Waydroid ==="
cat << 'SPEN' > /usr/local/sbin/w737-spen-bridge
#!/usr/bin/env python3
"""Bridge Wacom W9013 stylus events to a direct MT touch uinput device for Cage + Waydroid."""
import time
from evdev import AbsInfo, InputDevice, UInput, ecodes, list_devices


def find_stylus() -> InputDevice | None:
    fallback: InputDevice | None = None
    for path in list_devices():
        try:
            dev = InputDevice(path)
        except OSError:
            continue
        name_low = (dev.name or "").lower()
        caps = dev.capabilities()
        has_abs = (
            ecodes.EV_ABS in caps
            and any(code == ecodes.ABS_X for code, _ in caps[ecodes.EV_ABS])
            and any(code == ecodes.ABS_Y for code, _ in caps[ecodes.EV_ABS])
        )
        has_pen = ecodes.EV_KEY in caps and ecodes.BTN_TOOL_PEN in caps[ecodes.EV_KEY]
        if "w9013" in name_low and "stylus" in name_low and has_abs:
            if fallback is not None:
                fallback.close()
            return dev
        if fallback is None and has_pen and has_abs:
            fallback = dev
        else:
            dev.close()
    return fallback


def run_bridge() -> None:
    tracking_id = 1

    while True:
        dev = find_stylus()
        if dev is None:
            time.sleep(2)
            continue

        ui_touch: UInput | None = None
        ui_hover: UInput | None = None
        ui_keys: UInput | None = None
        grabbed = False
        try:
            abs_x = dev.absinfo(ecodes.ABS_X)
            abs_y = dev.absinfo(ecodes.ABS_Y)
            x_info = AbsInfo(0, abs_x.min, abs_x.max, 0, 0, abs_x.resolution)
            y_info = AbsInfo(0, abs_y.min, abs_y.max, 0, 0, abs_y.resolution)

            try:
                dev.grab()
                grabbed = True
            except OSError:
                grabbed = False

            touch_cap = {
                ecodes.EV_KEY: [ecodes.BTN_TOUCH],
                ecodes.EV_ABS: [
                    (ecodes.ABS_X, x_info),
                    (ecodes.ABS_Y, y_info),
                    (ecodes.ABS_MT_SLOT, AbsInfo(0, 0, 9, 0, 0, 0)),
                    (ecodes.ABS_MT_TRACKING_ID, AbsInfo(0, 0, 65535, 0, 0, 0)),
                    (ecodes.ABS_MT_POSITION_X, x_info),
                    (ecodes.ABS_MT_POSITION_Y, y_info),
                ],
            }
            hover_cap = {
                ecodes.EV_KEY: [ecodes.BTN_LEFT, ecodes.BTN_RIGHT],
                ecodes.EV_ABS: [
                    (ecodes.ABS_X, x_info),
                    (ecodes.ABS_Y, y_info),
                ],
            }
            keys_cap = {
                ecodes.EV_KEY: [ecodes.KEY_ESC, ecodes.KEY_BACK],
            }

            ui_touch = UInput(touch_cap, name="W737 S Pen Touch", input_props=[ecodes.INPUT_PROP_DIRECT])
            ui_hover = UInput(hover_cap, name="W737 S Pen Hover")
            ui_keys = UInput(keys_cap, name="W737 S Pen Keys")
            print(
                f"w737-spen-bridge: grabbed={grabbed} {dev.path} ({dev.name}) "
                f"X={abs_x.min}..{abs_x.max} Y={abs_y.min}..{abs_y.max}",
                flush=True,
            )

            cur_x = abs_x.value
            cur_y = abs_y.value
            touching = False
            pending_touch: bool | None = None
            moved = False
            last_back = 0.0

            for event in dev.read_loop():
                if event.type == ecodes.EV_ABS:
                    if event.code == ecodes.ABS_X:
                        cur_x = event.value
                        moved = True
                    elif event.code == ecodes.ABS_Y:
                        cur_y = event.value
                        moved = True
                elif event.type == ecodes.EV_KEY:
                    if event.code == ecodes.BTN_TOUCH:
                        pending_touch = bool(event.value)
                    elif event.code == ecodes.BTN_TOOL_PEN and event.value == 0 and touching:
                        pending_touch = False
                    elif event.code == ecodes.BTN_STYLUS and event.value == 1:
                        now = time.monotonic()
                        if now - last_back >= 0.30:
                            last_back = now
                            ui_keys.write(ecodes.EV_KEY, ecodes.KEY_ESC, 1)
                            ui_keys.syn()
                            ui_keys.write(ecodes.EV_KEY, ecodes.KEY_ESC, 0)
                            ui_keys.syn()
                elif event.type == ecodes.EV_SYN and event.code == ecodes.SYN_REPORT:
                    if pending_touch is True and not touching:
                        touching = True
                        ui_hover.write(ecodes.EV_ABS, ecodes.ABS_X, cur_x)
                        ui_hover.write(ecodes.EV_ABS, ecodes.ABS_Y, cur_y)
                        ui_hover.syn()
                        tracking_id = (tracking_id % 32000) + 1
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 0)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, tracking_id)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_X, cur_x)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_Y, cur_y)
                        ui_touch.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 1)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_X, cur_x)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_Y, cur_y)
                        ui_touch.syn()
                    elif pending_touch is False and touching:
                        touching = False
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 0)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
                        ui_touch.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 0)
                        ui_touch.syn()
                    elif touching and moved:
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 0)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_X, cur_x)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_Y, cur_y)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_X, cur_x)
                        ui_touch.write(ecodes.EV_ABS, ecodes.ABS_Y, cur_y)
                        ui_touch.syn()
                    elif not touching and moved:
                        ui_hover.write(ecodes.EV_ABS, ecodes.ABS_X, cur_x)
                        ui_hover.write(ecodes.EV_ABS, ecodes.ABS_Y, cur_y)
                        ui_hover.syn()
                    pending_touch = None
                    moved = False
        except OSError:
            time.sleep(2)
        finally:
            for u in (ui_touch, ui_hover, ui_keys):
                if u is not None:
                    try:
                        u.close()
                    except OSError:
                        pass
            if grabbed:
                try:
                    dev.ungrab()
                except OSError:
                    pass
            try:
                dev.close()
            except OSError:
                pass


if __name__ == "__main__":
    run_bridge()
SPEN
chmod +x /usr/local/sbin/w737-spen-bridge

cat << 'SPENSVC' > /etc/systemd/system/w737-spen-bridge.service
[Unit]
Description=Bridge Wacom W9013 S Pen events to direct MT touch for Cage and Waydroid
After=systemd-udev-settle.service

[Service]
Type=simple
ExecStartPre=/sbin/modprobe uinput
ExecStart=/usr/local/sbin/w737-spen-bridge
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
SPENSVC

systemctl daemon-reload
systemctl enable w737-spen-bridge.service w737-device-control.service
systemctl restart w737-spen-bridge.service

echo "=== [3/7] Fixing wlan0 IP, Android-native Rotate & Pitch-Black Screen Off in W737 Control ==="
if [[ -f /usr/local/sbin/w737-device-control ]]; then
  python3 - << 'IPPATCH'
from pathlib import Path

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")
old = (
    '    _, ip_out, _ = run_cmd(["hostname", "-I"])\n'
    '    return {"state": state, "ssid": conn, "ip": ip_out.split()[0] if ip_out else ""}'
)
new = (
    '    _, ip_out, _ = run_cmd(["ip", "-4", "-o", "addr", "show", "dev", "wlan0"])\n'
    '    m_ip = re.search(r"\\binet\\s+(\\d+\\.\\d+\\.\\d+\\.\\d+)", ip_out)\n'
    '    ip = m_ip.group(1) if m_ip else ""\n'
    '    return {"state": state, "ssid": conn, "ip": ip}'
)
if old in src:
    p.write_text(src.replace(old, new, 1), encoding="utf-8", newline="\n")
    print("Patched w737-device-control to show wlan0 IP")
IPPATCH
  python3 - << 'ROTPATCH'
from pathlib import Path
import re

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")

new_rot_helper = (
    'def rotate_display(transform: str) -> tuple[bool, str]:\n'
    '    rot_map = {"normal": "0", "0": "0", "90": "1", "1": "1", "180": "2", "2": "2", "270": "3", "3": "3"}\n'
    '    rot = rot_map.get(str(transform).strip())\n'
    '    if rot is None:\n'
    '        return False, "invalid transform"\n'
    '    rc, _, err = run_cmd(\n'
    '        ["waydroid", "shell", "--", "sh", "-c", f"settings put system accelerometer_rotation 0; wm user-rotation lock {rot}"],\n'
    '        timeout=5,\n'
    '    )\n'
    '    return rc == 0, err\n\n'
)

changed = False
if "def rotate_display(" in src:
    updated = re.sub(r"def rotate_display\(.*?\n(?=\n*def find_backlight)", new_rot_helper + "\n", src, count=1, flags=re.S)
    if updated != src:
        src = updated
        changed = True
else:
    replacements = [
        (
            'def find_backlight() -> Path | None:',
            new_rot_helper + '\ndef find_backlight() -> Path | None:',
        ),
        (
            '        elif path == "/api/power":',
            '        elif path == "/api/rotate":\n'
            '            tr = str(body.get("transform", "normal")).strip()\n'
            '            ok, err = rotate_display(tr)\n'
            '            self._send_json(HTTPStatus.OK if ok else HTTPStatus.BAD_REQUEST, {"ok": ok, "transform": tr, "error": err})\n'
            '        elif path == "/api/power":',
        ),
        (
            '        <button onclick="pwr(\'screen_off\')">Tắt màn hình</button>\n      </div>',
            '        <button onclick="pwr(\'screen_off\')">Tắt màn hình</button>\n'
            '      </div>\n'
            '      <div class="row">\n'
            '        <button onclick="rot(\'normal\')">Xoay Ngang</button>\n'
            '        <button onclick="rot(\'90\')">Xoay Dọc</button>\n'
            '      </div>',
        ),
        (
            'async function pwr(action) {',
            'async function rot(transform) {\n'
            '  await api("/api/rotate", "POST", { transform });\n'
            '}\n\n'
            'async function pwr(action) {',
        ),
    ]
    missing = [old for old, _ in replacements if old not in src]
    if missing:
        raise RuntimeError(f"ROTPATCH target(s) missing: {missing}")
    for old, new in replacements:
        src = src.replace(old, new, 1)
    changed = True

old_screen_off = (
    '            if act == "screen_off":\n'
    '                bl = find_backlight()\n'
    '                if bl:\n'
    '                    cur = (bl / "brightness").read_text().strip()\n'
    '                    if cur.isdigit() and int(cur) > 0:\n'
    '                        BRIGHTNESS_SAVE.write_text(cur + "\\n", encoding="utf-8")\n'
    '                    (bl / "brightness").write_text("0\\n", encoding="utf-8")\n'
    '                self._send_json(HTTPStatus.OK, {"ok": True})'
)
new_screen_off = (
    '            if act == "screen_off":\n'
    '                bl = find_backlight()\n'
    '                if bl:\n'
    '                    cur = (bl / "brightness").read_text().strip()\n'
    '                    if cur.isdigit() and int(cur) > 0:\n'
    '                        BRIGHTNESS_SAVE.write_text(cur + "\\n", encoding="utf-8")\n'
    '                    (bl / "brightness").write_text("0\\n", encoding="utf-8")\n'
    '                    if (bl / "bl_power").exists():\n'
    '                        (bl / "bl_power").write_text("4\\n", encoding="utf-8")\n'
    '                subprocess.Popen(["waydroid", "shell", "--", "input", "keyevent", "223"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n'
    '                self._send_json(HTTPStatus.OK, {"ok": True})'
)
if old_screen_off in src:
    src = src.replace(old_screen_off, new_screen_off, 1)
    changed = True

if changed:
    p.write_text(src, encoding="utf-8", newline="\n")
    print("Patched w737-device-control with Android-native /api/rotate + bl_power sleep")
ROTPATCH
  systemctl restart w737-device-control.service || true
fi

echo "=== [4/7] Fixing persistent Waydroid input props (no double-typing) ==="
if [[ -f /usr/local/sbin/w737-waydroid-init ]]; then
  python3 - << 'WDINITPATCH'
from pathlib import Path

p = Path("/usr/local/sbin/w737-waydroid-init")
src = p.read_text(encoding="utf-8")
updated = src
updated = updated.replace('"persist.waydroid.uevent": "true"', '"persist.waydroid.uevent": "false"')
updated = updated.replace('"persist.waydroid.cursor_on_subsurface": "false"', '"persist.waydroid.cursor_on_subsurface": "true"')
if updated != src:
    p.write_text(updated, encoding="utf-8", newline="\n")
    print("Patched /usr/local/sbin/w737-waydroid-init defaults")
WDINITPATCH
fi

python3 - << 'CURSORPROP'
from pathlib import Path

desired = {
    "persist.waydroid.cursor_on_subsurface": "true",
    "persist.waydroid.uevent": "false",
}
for prop_path in (
    Path("/var/lib/waydroid/waydroid_base.prop"),
    Path("/var/lib/waydroid/waydroid.prop"),
):
    if not prop_path.is_file():
        continue
    lines = prop_path.read_text(encoding="utf-8").splitlines()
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
    prop_path.write_text("\n".join(out) + "\n", encoding="utf-8", newline="\n")
    print(f"Updated {prop_path}: cursor_on_subsurface=true, uevent=false")
CURSORPROP

echo "=== [5/7] Updating button daemon (bl_power=4 + KEYCODE_SLEEP/WAKEUP + touch lock + native volume) ==="
cat << 'BTNDMN' > /usr/local/sbin/w737-button-daemon
#!/usr/bin/env python3
"""Handle Galaxy Book2 physical Power (short=bl_power+KEYCODE_SLEEP/WAKEUP+touch lock, long=poweroff).
Volume keys pass straight through to Waydroid/Android for native Volume HUD."""
from pathlib import Path
import select
import subprocess
import time
from evdev import InputDevice, ecodes, list_devices

BRIGHTNESS_SAVE = Path("/run/w737-saved-brightness")
WATCH_KEYS = {ecodes.KEY_POWER}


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


def is_screen_off() -> bool:
    bl = find_backlight()
    if not bl:
        return False
    bl_pwr_path = bl / "bl_power"
    if bl_pwr_path.exists():
        try:
            if int(bl_pwr_path.read_text().strip()) != 0:
                return True
        except (OSError, ValueError):
            pass
    try:
        return int((bl / "brightness").read_text().strip()) == 0
    except (OSError, ValueError):
        return False


def toggle_screen() -> bool:
    bl = find_backlight()
    if not bl:
        return False
    try:
        cur = int((bl / "brightness").read_text().strip())
        mx = int((bl / "max_brightness").read_text().strip())
    except (OSError, ValueError):
        return False

    bl_pwr_path = bl / "bl_power"
    bl_pwr = 0
    if bl_pwr_path.exists():
        try:
            bl_pwr = int(bl_pwr_path.read_text().strip())
        except (OSError, ValueError):
            bl_pwr = 0

    if cur > 0 and bl_pwr == 0:
        BRIGHTNESS_SAVE.write_text(f"{cur}\n", encoding="utf-8")
        (bl / "brightness").write_text("0\n", encoding="utf-8")
        if bl_pwr_path.exists():
            try:
                bl_pwr_path.write_text("4\n", encoding="utf-8")
            except OSError:
                pass
        subprocess.Popen(
            ["waydroid", "shell", "--", "input", "keyevent", "223"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return True

    if bl_pwr_path.exists():
        try:
            bl_pwr_path.write_text("0\n", encoding="utf-8")
        except OSError:
            pass
    target = max(1, round(mx * 0.45))
    if BRIGHTNESS_SAVE.is_file():
        try:
            saved = int(BRIGHTNESS_SAVE.read_text().strip())
            target = max(saved, max(1, round(mx * 0.10)))
        except ValueError:
            pass
    (bl / "brightness").write_text(f"{min(mx, target)}\n", encoding="utf-8")
    subprocess.Popen(
        ["waydroid", "shell", "--", "input", "keyevent", "224"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return False


def sync_touch_lock(locked: bool, grabbed: dict[str, InputDevice]) -> None:
    if not locked:
        for path in list(grabbed.keys()):
            dev = grabbed.pop(path)
            try:
                dev.ungrab()
            except OSError:
                pass
            try:
                dev.close()
            except OSError:
                pass
        return

    for path in list(grabbed.keys()):
        if not Path(path).exists():
            dev = grabbed.pop(path)
            try:
                dev.close()
            except OSError:
                pass

    for path in list_devices():
        if path in grabbed:
            continue
        try:
            dev = InputDevice(path)
        except OSError:
            continue
        try:
            caps = dev.capabilities()
            keys = set(caps.get(ecodes.EV_KEY, []))
            abs_codes = {c for c, _ in caps.get(ecodes.EV_ABS, [])}
            is_touch = (
                ecodes.KEY_POWER not in keys
                and (
                    (ecodes.BTN_TOUCH in keys and ecodes.ABS_MT_POSITION_X in abs_codes)
                    or dev.name in ("W737 S Pen Touch", "W737 S Pen")
                )
            )
            if is_touch:
                dev.grab()
                grabbed[path] = dev
            else:
                dev.close()
        except OSError:
            try:
                dev.close()
            except OSError:
                pass


def open_key_devices() -> dict[int, InputDevice]:
    devs: dict[int, InputDevice] = {}
    for path in list_devices():
        try:
            dev = InputDevice(path)
            caps = dev.capabilities()
            keys = set(caps.get(ecodes.EV_KEY, []))
            if keys & WATCH_KEYS:
                devs[dev.fd] = dev
            else:
                dev.close()
        except OSError:
            continue
    return devs


def main() -> None:
    power_down_at: float | None = None
    long_triggered = False
    grabbed_touch: dict[str, InputDevice] = {}

    try:
        while True:
            sync_touch_lock(is_screen_off(), grabbed_touch)
            devs = open_key_devices()
            if not devs:
                time.sleep(1.5)
                continue
            rescan_at = time.monotonic() + 15.0
            try:
                while devs and time.monotonic() < rescan_at:
                    timeout = 0.25 if power_down_at is not None else 1.5
                    rlist, _, _ = select.select(list(devs.keys()), [], [], timeout)

                    if power_down_at is not None and not long_triggered:
                        if time.monotonic() - power_down_at >= 3.0:
                            long_triggered = True
                            subprocess.run(["systemctl", "poweroff"], check=False)

                    for fd in rlist:
                        dev = devs.get(fd)
                        if dev is None:
                            continue
                        try:
                            events = list(dev.read())
                        except OSError:
                            dev.close()
                            devs.pop(fd, None)
                            continue
                        for ev in events:
                            if ev.type != ecodes.EV_KEY or ev.code != ecodes.KEY_POWER:
                                continue
                            if ev.value == 1:
                                power_down_at = time.monotonic()
                                long_triggered = False
                            elif ev.value == 0 and power_down_at is not None:
                                if not long_triggered and (time.monotonic() - power_down_at) < 1.5:
                                    screen_off = toggle_screen()
                                    sync_touch_lock(screen_off, grabbed_touch)
                                power_down_at = None
                                long_triggered = False

                    sync_touch_lock(is_screen_off(), grabbed_touch)
            finally:
                for dev in devs.values():
                    try:
                        dev.close()
                    except OSError:
                        pass
    finally:
        sync_touch_lock(False, grabbed_touch)


if __name__ == "__main__":
    main()
BTNDMN
chmod +x /usr/local/sbin/w737-button-daemon
systemctl restart w737-button-daemon.service || true

echo "=== [6/7] Installing battery sync + auto tablet-compat for all apps + lockscreen + 0.5x animations ==="
cat << 'BATSYNC' > /usr/local/sbin/w737-battery-sync
#!/usr/bin/env python3
"""Sync Galaxy Book2 battery/charger state and auto-apply Android tablet full-screen compat to all user apps."""
from pathlib import Path
import re
import subprocess
import sys
import time

POWER_SUPPLY = Path("/sys/class/power_supply")
COMPAT_STATE = Path("/var/lib/waydroid/.w737-compat-applied-v2")
COMPAT_EXCLUDE = Path("/etc/w737-compat-exclude.txt")
COMPAT_FLAGS = (
    "FORCE_RESIZE_APP",
    "OVERRIDE_ANY_ORIENTATION",
    "OVERRIDE_UNDEFINED_ORIENTATION_TO_NOSENSOR",
    "OVERRIDE_ENABLE_COMPAT_IGNORE_REQUESTED_ORIENTATION",
    "OVERRIDE_ENABLE_COMPAT_IGNORE_ORIENTATION_REQUEST_WHEN_LOOP_DETECTED",
    "OVERRIDE_USE_DISPLAY_LANDSCAPE_NATURAL_ORIENTATION",
)
PKG_RE = re.compile(r"^[A-Za-z0-9_.]+$")
STATUS_MAP = {
    "Charging": 2,
    "Discharging": 3,
    "Not charging": 4,
    "Full": 5,
}


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def load_set(path: Path) -> set[str]:
    if not path.is_file():
        return set()
    items: set[str] = set()
    for line in read_text(path).splitlines():
        s = line.strip()
        if s and not s.startswith("#"):
            items.add(s)
    return items


def save_set(path: Path, items: set[str]) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("\n".join(sorted(items)) + ("\n" if items else ""), encoding="utf-8", newline="\n")
    except OSError:
        pass


def read_battery_state() -> tuple[int, int, int, int | None, int | None] | None:
    if not POWER_SUPPLY.is_dir():
        return None
    bat_dir: Path | None = None
    usb_online = False
    for entry in sorted(POWER_SUPPLY.iterdir()):
        ps_type = read_text(entry / "type")
        if ps_type == "Battery" and bat_dir is None:
            bat_dir = entry
        elif ps_type in ("USB", "Mains") and read_text(entry / "online") == "1":
            usb_online = True
    if bat_dir is None:
        return None

    cap_str = read_text(bat_dir / "capacity")
    if not cap_str.isdigit():
        return None
    cap = max(0, min(100, int(cap_str)))
    raw_status = read_text(bat_dir / "status")
    st_code = STATUS_MAP.get(raw_status, 1)
    ac_on = 1 if (usb_online or raw_status in ("Charging", "Full")) else 0

    temp_val: int | None = None
    temp_str = read_text(bat_dir / "temp")
    if temp_str.lstrip("-").isdigit():
        temp_val = int(temp_str)

    volt_mv: int | None = None
    volt_str = read_text(bat_dir / "voltage_now")
    if volt_str.isdigit():
        volt_mv = int(volt_str) // 1000

    return (cap, st_code, ac_on, temp_val, volt_mv)


def waydroid_running() -> bool:
    try:
        r = subprocess.run(["waydroid", "status"], capture_output=True, text=True, timeout=4, check=False)
        return "RUNNING" in r.stdout
    except Exception:
        return False


def sync_tablet_compat(global_done: bool, applied: set[str]) -> tuple[bool, set[str], int]:
    if not global_done:
        try:
            r = subprocess.run(
                [
                    "waydroid", "shell", "--", "sh", "-c",
                    "wm set-ignore-orientation-request true; "
                    "settings put global force_resizable_activities 1; "
                    "settings put global enable_non_resizable_multi_window 1",
                ],
                capture_output=True,
                timeout=8,
                check=False,
            )
            global_done = r.returncode == 0
        except Exception:
            pass

    try:
        r = subprocess.run(
            ["waydroid", "shell", "--", "pm", "list", "packages", "-3"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except Exception:
        return global_done, applied, 0

    if r.returncode != 0:
        return global_done, applied, 0

    pkgs: set[str] = set()
    for line in r.stdout.splitlines():
        s = line.strip()
        if s.startswith("package:"):
            pkg = s[8:].strip()
            if PKG_RE.match(pkg):
                pkgs.add(pkg)

    excluded = load_set(COMPAT_EXCLUDE) | {"com.w737.control"}
    new_pkgs = sorted(pkgs - applied - excluded)
    applied_count = 0

    for i in range(0, len(new_pkgs), 15):
        chunk = new_pkgs[i:i + 15]
        cmds = [
            f"am compat enable {flag} {pkg}"
            for pkg in chunk
            for flag in COMPAT_FLAGS
        ]
        try:
            res = subprocess.run(
                ["waydroid", "shell", "--", "sh", "-c", "; ".join(cmds)],
                capture_output=True,
                timeout=15,
                check=False,
            )
            if res.returncode == 0:
                applied.update(chunk)
                applied_count += len(chunk)
                save_set(COMPAT_STATE, applied)
        except Exception:
            break

    return global_done, applied, applied_count


def main() -> None:
    applied = load_set(COMPAT_STATE)
    if "--once-compat" in sys.argv[1:]:
        if waydroid_running():
            _, applied, count = sync_tablet_compat(False, applied)
            print(f"Applied tablet full-screen compat to {count} app(s) (total tracked: {len(applied)})")
        return

    last_core: tuple[int, int, int] | None = None
    last_sync_at = 0.0
    global_done = False
    last_compat_at = 0.0

    while True:
        if not waydroid_running():
            last_core = None
            global_done = False
            time.sleep(2.0)
            continue

        now = time.monotonic()
        state = read_battery_state()
        if state is not None:
            cap, st_code, ac_on, temp_val, volt_mv = state
            core = (cap, st_code, ac_on)
            if core != last_core or (now - last_sync_at) >= 60.0:
                cmds = [
                    "dumpsys battery set present 1",
                    f"dumpsys battery set level {cap}",
                    f"dumpsys battery set status {st_code}",
                    f"dumpsys battery set ac {ac_on}",
                    "dumpsys battery set usb 0",
                ]
                if temp_val is not None:
                    cmds.append(f"dumpsys battery set temp {temp_val}")
                if volt_mv is not None and volt_mv > 0:
                    cmds.append(f"dumpsys battery set voltage {volt_mv}")
                try:
                    r = subprocess.run(
                        ["waydroid", "shell", "--", "sh", "-c", "; ".join(cmds)],
                        capture_output=True,
                        timeout=6,
                        check=False,
                    )
                    if r.returncode == 0:
                        last_core = core
                        last_sync_at = now
                except Exception:
                    pass

        if not global_done or (now - last_compat_at) >= 20.0:
            global_done, applied, _ = sync_tablet_compat(global_done, applied)
            last_compat_at = now

        time.sleep(10.0)


if __name__ == "__main__":
    main()
BATSYNC
chmod +x /usr/local/sbin/w737-battery-sync

cat << 'BATSYNCSVC' > /etc/systemd/system/w737-battery-sync.service
[Unit]
Description=W737 Hardware Battery + Tablet App Compat Sync to Android
After=waydroid-container.service
Wants=waydroid-container.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/w737-battery-sync
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
BATSYNCSVC

if id tablet >/dev/null 2>&1; then
  TABLET_UID="$(id -u tablet)"
  su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/$TABLET_UID WAYLAND_DISPLAY=wayland-0 wlr-randr --output DPI-1 --transform normal" >/dev/null 2>&1 || true
  su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/$TABLET_UID WAYLAND_DISPLAY=wayland-0 wlr-randr --output DSI-1 --transform normal" >/dev/null 2>&1 || true
  su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/$TABLET_UID wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 && wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 1.0" >/dev/null 2>&1 || true
fi

if waydroid status 2>/dev/null | grep -qi RUNNING; then
  /usr/local/sbin/w737-battery-sync --once-compat || true
  waydroid shell -- sh -c 'am force-stop com.facebook.katana; am force-stop com.facebook.orca' >/dev/null 2>&1 || true
  waydroid shell -- locksettings set-disabled false >/dev/null 2>&1 || true
  for k in window_animation_scale transition_animation_scale animator_duration_scale; do
    waydroid shell -- settings put global "$k" 0.5 >/dev/null 2>&1 || true
  done
  echo "Enabled native Android lockscreen + 0.5x animation scale + tablet full-screen compat"
fi

systemctl daemon-reload
systemctl enable w737-battery-sync.service
systemctl restart w737-battery-sync.service || true

echo ""
echo "=== [7/7] Service status & Port 0 (lower USB-C) diagnostics ==="
echo "w737-device-control: $(systemctl is-active w737-device-control.service || true)"
echo "w737-spen-bridge:    $(systemctl is-active w737-spen-bridge.service || true)"
echo "w737-button-daemon:  $(systemctl is-active w737-button-daemon.service || true)"
echo "w737-battery-sync:   $(systemctl is-active w737-battery-sync.service || true)"
ls -la /sys/class/typec_mux/ || true
dmesg | grep -iE "12-0033|12-001a|typec|sm5508|vbus_port0|registered typec port" | tail -n 35 || true
echo ""
echo "Audio pop fix + S Pen direct touch applied!"
echo "Open http://192.168.240.1:8737 inside Android browser for Wi-Fi / BT / Brightness / Windows reboot."

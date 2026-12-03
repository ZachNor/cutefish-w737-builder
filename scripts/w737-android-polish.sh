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

echo "=== [3/6] Fixing wlan0 IP, adding Rotate toggle in W737 Control ==="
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

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")
if "def rotate_display(" not in src:
    replacements = [
        (
            'def find_backlight() -> Path | None:',
            'def rotate_display(transform: str) -> tuple[bool, str]:\n'
            '    valid = {"normal", "90", "180", "270"}\n'
            '    if transform not in valid:\n'
            '        return False, "invalid transform"\n'
            '    try:\n'
            '        pw = pwd.getpwnam("tablet")\n'
            '        env_prefix = f"XDG_RUNTIME_DIR=/run/user/{pw.pw_uid} WAYLAND_DISPLAY=wayland-0 "\n'
            '        _, out, _ = run_cmd(["su", "-s", "/bin/sh", "tablet", "-c", env_prefix + "wlr-randr"], timeout=4)\n'
            '        output_name = "DSI-1"\n'
            '        for line in out.splitlines():\n'
            '            if line and not line[0].isspace():\n'
            '                cand = re.sub(r"[^A-Za-z0-9_.:-]", "", line.split()[0])\n'
            '                if cand:\n'
            '                    output_name = cand\n'
            '                break\n'
            '        rc, _, err = run_cmd(\n'
            '            ["su", "-s", "/bin/sh", "tablet", "-c", f"{env_prefix}wlr-randr --output {output_name} --transform {transform}"],\n'
            '            timeout=5,\n'
            '        )\n'
            '        return rc == 0, err\n'
            '    except Exception as exc:\n'
            '        return False, str(exc)\n\n\n'
            'def find_backlight() -> Path | None:',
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
    p.write_text(src, encoding="utf-8", newline="\n")
    print("Patched w737-device-control with /api/rotate + Xoay Ngang / Xoay Doc")
ROTPATCH
  systemctl restart w737-device-control.service || true
fi

echo "=== [4/6] Fixing persistent Waydroid input props (no double-typing) ==="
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

echo "=== [5/6] Updating button daemon (screen-off touch lock + native Android volume) ==="
cat << 'BTNDMN' > /usr/local/sbin/w737-button-daemon
#!/usr/bin/env python3
"""Handle Galaxy Book2 physical Power (short=screen toggle + touch lock, long=poweroff).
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
    if cur > 0:
        BRIGHTNESS_SAVE.write_text(f"{cur}\n", encoding="utf-8")
        (bl / "brightness").write_text("0\n", encoding="utf-8")
        return True
    target = max(1, round(mx * 0.45))
    if BRIGHTNESS_SAVE.is_file():
        try:
            saved = int(BRIGHTNESS_SAVE.read_text().strip())
            target = max(saved, max(1, round(mx * 0.10)))
        except ValueError:
            pass
    (bl / "brightness").write_text(f"{min(mx, target)}\n", encoding="utf-8")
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

if id tablet >/dev/null 2>&1; then
  TABLET_UID="$(id -u tablet)"
  su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/$TABLET_UID wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 && wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 1.0" >/dev/null 2>&1 || true
fi

if waydroid status 2>/dev/null | grep -qi RUNNING; then
  for k in window_animation_scale transition_animation_scale animator_duration_scale; do
    waydroid shell -- settings put global "$k" 0.5 >/dev/null 2>&1 || true
  done
  echo "Applied 0.5x Android animation scale"
fi

echo ""
echo "=== [6/6] Service status & Port 0 (lower USB-C) diagnostics ==="
echo "w737-device-control: $(systemctl is-active w737-device-control.service || true)"
echo "w737-spen-bridge:    $(systemctl is-active w737-spen-bridge.service || true)"
ls -la /sys/class/typec_mux/ || true
dmesg | grep -iE "12-0033|12-001a|typec|sm5508|vbus_port0|registered typec port" | tail -n 35 || true
echo ""
echo "Audio pop fix + S Pen direct touch applied!"
echo "Open http://192.168.240.1:8737 inside Android browser for Wi-Fi / BT / Brightness / Windows reboot."

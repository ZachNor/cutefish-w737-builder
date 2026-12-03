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

        ui: UInput | None = None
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

            cap = {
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
            ui = UInput(cap, name="W737 S Pen Touch", input_props=[ecodes.INPUT_PROP_DIRECT])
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
                elif event.type == ecodes.EV_SYN and event.code == ecodes.SYN_REPORT:
                    if pending_touch is True and not touching:
                        touching = True
                        tracking_id = (tracking_id % 32000) + 1
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 0)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, tracking_id)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_X, cur_x)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_Y, cur_y)
                        ui.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 1)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_X, cur_x)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_Y, cur_y)
                        ui.syn()
                    elif pending_touch is False and touching:
                        touching = False
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 0)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
                        ui.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 0)
                        ui.syn()
                    elif touching and moved:
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 0)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_X, cur_x)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_Y, cur_y)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_X, cur_x)
                        ui.write(ecodes.EV_ABS, ecodes.ABS_Y, cur_y)
                        ui.syn()
                    pending_touch = None
                    moved = False
        except OSError:
            time.sleep(2)
        finally:
            if ui is not None:
                try:
                    ui.close()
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

echo "=== [3/4] Fixing wlan0 IP display in W737 Control ==="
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
  systemctl restart w737-device-control.service || true
fi

echo ""
echo "=== [4/4] Service status & Port 0 (lower USB-C) diagnostics ==="
echo "w737-device-control: $(systemctl is-active w737-device-control.service || true)"
echo "w737-spen-bridge:    $(systemctl is-active w737-spen-bridge.service || true)"
ls -la /sys/class/typec_mux/ || true
dmesg | grep -iE "12-0033|12-001a|typec|sm5508|vbus_port0|registered typec port" | tail -n 35 || true
echo ""
echo "Audio pop fix + S Pen direct touch applied!"
echo "Open http://192.168.240.1:8737 inside Android browser for Wi-Fi / BT / Brightness / Windows reboot."

#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/4] Fixing Qualcomm wcd934x audio popping (PipeWire + WirePlumber + ASoC pmdown) ==="
mkdir -p /etc/wireplumber/wireplumber.conf.d /etc/pipewire/pipewire.conf.d /etc/pipewire/pipewire-pulse.conf.d /etc/tmpfiles.d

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
        node.pause-on-idle = false
        node.always-process = true
        audio.rate = 48000
        api.alsa.disable-tsched = true
        api.alsa.period-size = 960
        api.alsa.headroom = 1920
        dither.method = "wannamaker3"
        dither.noise = 2
      }
    }
  }
  {
    matches = [
      {
        node.name = "~alsa_input.*"
      }
    ]
    actions = {
      update-props = {
        session.suspend-timeout-seconds = 0
        node.pause-on-idle = false
        audio.rate = 48000
        api.alsa.disable-tsched = true
        api.alsa.period-size = 960
        api.alsa.headroom = 1920
      }
    }
  }
]
WPNOPOP

cat << 'PWAUDIO' > /etc/pipewire/pipewire.conf.d/51-w737-audio.conf
context.properties = {
  default.clock.rate = 48000
  default.clock.allowed-rates = [ 44100 48000 ]
  default.clock.quantum = 960
  default.clock.min-quantum = 480
  default.clock.max-quantum = 8192
}
PWAUDIO

cat << 'PWPULSE' > /etc/pipewire/pipewire-pulse.conf.d/51-w737-pulse.conf
pulse.properties = {
  pulse.min.req = 256/48000
  pulse.default.req = 480/48000
  pulse.min.quantum = 480/48000
  pulse.idle.timeout = 0
}
PWPULSE

for pm in /sys/devices/platform/sound/*/pmdown_time; do
  [[ -w "${pm}" ]] && echo -1 > "${pm}" 2>/dev/null || true
done
cat << 'PMDOWNTF' > /etc/tmpfiles.d/w737-audio-pmdown.conf
w /sys/devices/platform/sound/*/pmdown_time - - - - -1
PMDOWNTF

if id -u tablet >/dev/null 2>&1; then
  TABLET_UID="$(id -u tablet)"
  if [[ -d "/run/user/${TABLET_UID}" ]]; then
    su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${TABLET_UID} systemctl --user restart pipewire pipewire-pulse wireplumber" || true
  fi
fi

echo "=== [2/4] Installing Native S-Pen (SOURCE_STYLUS + 4096 Pressure + Eraser) & Palm Rejection ==="
mkdir -p /etc/udev/rules.d
cat << 'SPENUDEV' > /etc/udev/rules.d/99-w737-spen.rules
ATTRS{name}=="W737 S Pen Stylus", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="W737 Touch Proxy", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="gb2-volup", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="pm8941_resin", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="Book2 Headset Jack", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
ATTRS{name}=="pm8941_pwrkey", ENV{LIBINPUT_IGNORE_DEVICE}="1"
ATTRS{name}=="w737-tablet-switch", ENV{LIBINPUT_IGNORE_DEVICE}="1"
ATTRS{name}=="w9013*", ENV{LIBINPUT_IGNORE_DEVICE}="1"
ATTRS{name}=="hid-over-i2c 06CB:5810*", ENV{LIBINPUT_IGNORE_DEVICE}="1"
SPENUDEV
udevadm control --reload-rules >/dev/null 2>&1 || true
udevadm trigger --subsystem-match=input --action=change >/dev/null 2>&1 || true

if [[ -f /usr/local/bin/w737-android-kiosk ]] && ! grep -q 'WLR_LIBINPUT_NO_DEVICES=1' /usr/local/bin/w737-android-kiosk; then
  sed -i '/export XDG_CURRENT_DESKTOP="cage"/a export WLR_LIBINPUT_NO_DEVICES=1' /usr/local/bin/w737-android-kiosk
fi

sed -i '/lxc\.cgroup2\?\.devices\.allow = c 13:\* rwm/d' /var/lib/waydroid/lxc/waydroid/config_nodes /var/lib/waydroid/lxc/waydroid/config 2>/dev/null || true

cat << 'SPEN' > /usr/local/sbin/w737-spen-bridge
#!/usr/bin/env python3
"""Native S-Pen (SOURCE_STYLUS + pressure + hover + eraser) & capacitive Touch Proxy with hardware palm rejection."""
import os
from pathlib import Path
import select
import signal
import stat
import struct
import subprocess
import threading
import time
from evdev import AbsInfo, InputDevice, UInput, ecodes, list_devices

MT_TOOL_PALM = getattr(ecodes, "MT_TOOL_PALM", 2)
HOVER_DEX_HOST = Path("/usr/local/lib/w737-hover.dex")
HOVER_DEX_ANDROID = "/data/local/tmp/w737-hover.dex"


def _sysfs_is_virtual(ev_path: str) -> bool:
    name = Path(ev_path).name
    dev_link = Path("/sys/class/input") / name / "device"
    try:
        return "/devices/virtual/" in os.path.realpath(dev_link)
    except OSError:
        return False


def _clone_abs(info: AbsInfo, *, min_val: int | None = None, max_val: int | None = None) -> AbsInfo:
    mn = info.min if min_val is None else min(info.min, min_val)
    mx = info.max if max_val is None else max(info.max, max_val)
    return AbsInfo(0, mn, mx, info.fuzz, info.flat, info.resolution)


def find_stylus() -> InputDevice | None:
    fallback: InputDevice | None = None
    for path in list_devices():
        try:
            dev = InputDevice(path)
        except OSError:
            continue
        name = dev.name or ""
        name_low = name.lower()
        if name.startswith("W737 ") or _sysfs_is_virtual(path):
            dev.close()
            continue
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


def find_touchscreen() -> InputDevice | None:
    best: InputDevice | None = None
    best_score = -1
    for path in list_devices():
        try:
            dev = InputDevice(path)
        except OSError:
            continue
        name = dev.name or ""
        name_low = name.lower()
        if name.startswith("W737 ") or name_low.startswith("wayland") or _sysfs_is_virtual(path):
            dev.close()
            continue
        try:
            caps = dev.capabilities()
            keys = set(caps.get(ecodes.EV_KEY, []))
            abs_codes = {c for c, _ in caps.get(ecodes.EV_ABS, [])}
            props = set(dev.input_props())
        except OSError:
            dev.close()
            continue
        is_touch = (
            ecodes.BTN_TOUCH in keys
            and ecodes.ABS_MT_POSITION_X in abs_codes
            and ecodes.ABS_MT_POSITION_Y in abs_codes
            and ecodes.BTN_TOOL_PEN not in keys
            and ecodes.BTN_LEFT not in keys
            and ecodes.KEY_POWER not in keys
            and ecodes.INPUT_PROP_POINTER not in props
        )
        if not is_touch:
            dev.close()
            continue
        score = 1
        if ecodes.INPUT_PROP_DIRECT in props:
            score += 2
        if "sec_ts" in name_low or "touchscreen" in name_low or "w9013" in name_low:
            score += 4
        if score > best_score:
            if best is not None:
                best.close()
            best = dev
            best_score = score
        else:
            dev.close()
    return best


def find_virtual_event_node(target_name: str) -> str | None:
    base = Path("/sys/devices/virtual/input")
    if not base.is_dir():
        return None
    for inp_dir in sorted(base.iterdir()):
        name_file = inp_dir / "name"
        try:
            if name_file.read_text(encoding="utf-8").strip() != target_name:
                continue
        except OSError:
            continue
        for child in sorted(inp_dir.iterdir()):
            if child.name.startswith("event"):
                ev_path = f"/dev/input/{child.name}"
                if Path(ev_path).exists():
                    return ev_path
    return None


def find_event_node_by_name(target_name: str) -> str | None:
    cls_dir = Path("/sys/class/input")
    if cls_dir.is_dir():
        for entry in sorted(cls_dir.iterdir()):
            if not entry.name.startswith("event"):
                continue
            try:
                if (entry / "device" / "name").read_text(encoding="utf-8").strip() == target_name:
                    ev_path = f"/dev/input/{entry.name}"
                    if Path(ev_path).exists():
                        return ev_path
            except OSError:
                continue
    return find_virtual_event_node(target_name)


def _read_screen_off() -> bool:
    base = Path("/sys/class/backlight")
    if not base.is_dir():
        return False
    entries = sorted(base.iterdir())
    bl = next((e for e in entries if e.name in ("w737_bl", "backlight")), entries[0] if entries else None)
    if bl is None:
        return False
    bl_pwr = bl / "bl_power"
    if bl_pwr.exists():
        try:
            if int(bl_pwr.read_text(encoding="utf-8").strip()) != 0:
                return True
        except (OSError, ValueError):
            pass
    try:
        return int((bl / "brightness").read_text(encoding="utf-8").strip()) == 0
    except (OSError, ValueError):
        return False


class PalmRejectRouter:
    """Routes native stylus + MT touch proxy while deterministically suppressing palm contacts."""

    def __init__(
        self,
        ui_touch: object | None,
        ui_stylus: object,
        *,
        touch_has_finger: bool = True,
        touch_has_abs_xy: bool = True,
        touch_bounds: tuple[int, int, int, int] = (0, 4095, 0, 4095),
        stylus_bounds: tuple[int, int, int, int] = (0, 25000, 0, 17000),
        palm_tail_sec: float = 0.55,
        screen_off_fn: object | None = None,
        hover_client: object | None = None,
    ) -> None:
        self.ui_touch = ui_touch
        self.ui_stylus = ui_stylus
        self.touch_has_finger = touch_has_finger
        self.touch_has_abs_xy = touch_has_abs_xy
        self.tx_min, self.tx_max, self.ty_min, self.ty_max = touch_bounds
        self.sx_min, self.sx_max, self.sy_min, self.sy_max = stylus_bounds
        self.palm_tail_sec = palm_tail_sec
        self.screen_off_fn = screen_off_fn if screen_off_fn is not None else _read_screen_off
        self.hover_client = hover_client

        self.native_stylus_ready = False
        self._last_screen_check = 0.0
        self.screen_off = False

        # Stylus hardware + active emitted tool state
        self.raw_pen = False
        self.raw_rubber = False
        self.barrel_held = False
        self.barrel2_held = False
        self.tip_down = False
        self.eraser_latched = False
        self.active_tool: int | None = None
        self.emitted_tip = False
        self.stylus_x = self.sx_min
        self.stylus_y = self.sy_min
        self.stylus_pressure = 0
        self.stylus_distance = 0
        self.stylus_tilt_x = 0
        self.stylus_tilt_y = 0
        self.stylus_dirty_abs: set[int] = set()
        self.fallback_slot_active = False
        self.fallback_tid = 60001
        self.palm_hold_until = -1.0

        # Physical MT touchscreen tracking
        self.phys_cur_slot = 0
        self.phys_active_slots: set[int] = set()
        self.blocked_phys_slots: set[int] = set()
        self.phys_slot_is_palm: dict[int, bool] = {}
        self.frame_slot_events: dict[int, list[tuple[int, int, int]]] = {}
        self.frame_slot_tids: dict[int, int] = {}
        self.frame_slot_order: list[int] = []
        self.slot_coords: dict[int, tuple[int, int]] = {}

        # Proxy uinput emitted MT state
        self.proxy_active_slots: set[int] = set()
        self.proxy_btn_touch = False
        self.proxy_btn_finger = False

    def is_screen_off(self, now: float) -> bool:
        if (now - self._last_screen_check) >= 0.25:
            self._last_screen_check = now
            self.screen_off = bool(self.screen_off_fn())
        return self.screen_off

    @property
    def pen_in_range(self) -> bool:
        return self.raw_pen or self.raw_rubber or self.tip_down

    def palm_reject_active(self, now: float) -> bool:
        return self.is_screen_off(now) or self.pen_in_range or (now < self.palm_hold_until)

    def _scale_to_touch(self, sx: int, sy: int) -> tuple[int, int]:
        s_w = max(1, self.sx_max - self.sx_min)
        s_h = max(1, self.sy_max - self.sy_min)
        t_w = max(1, self.tx_max - self.tx_min)
        t_h = max(1, self.ty_max - self.ty_min)
        tx = self.tx_min + round((max(self.sx_min, min(self.sx_max, sx)) - self.sx_min) * t_w / s_w)
        ty = self.ty_min + round((max(self.sy_min, min(self.sy_max, sy)) - self.sy_min) * t_h / s_h)
        return tx, ty

    def cancel_all_proxy_touches(self, *, release_fallback: bool = False) -> None:
        if self.ui_touch is None:
            return
        self.blocked_phys_slots.update(self.phys_active_slots)
        wrote = False
        for slot in sorted(self.proxy_active_slots):
            self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, slot)
            self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
            wrote = True
        self.proxy_active_slots.clear()

        if release_fallback and self.fallback_slot_active:
            self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 9)
            self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
            self.fallback_slot_active = False
            wrote = True

        if not self.fallback_slot_active:
            if self.touch_has_finger and self.proxy_btn_finger:
                self.ui_touch.write(ecodes.EV_KEY, ecodes.BTN_TOOL_FINGER, 0)
                self.proxy_btn_finger = False
                wrote = True
            if self.proxy_btn_touch:
                self.ui_touch.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 0)
                self.proxy_btn_touch = False
                wrote = True

        if wrote:
            self.ui_touch.syn()

    def _enter_pen_proximity(self, now: float) -> None:
        self.palm_hold_until = max(self.palm_hold_until, now + self.palm_tail_sec)
        self.cancel_all_proxy_touches(release_fallback=False)

    def _sync_proxy_buttons(self) -> bool:
        if self.ui_touch is None:
            return False
        want = bool(self.proxy_active_slots) or self.fallback_slot_active
        wrote = False
        if self.touch_has_finger and want != self.proxy_btn_finger:
            self.ui_touch.write(ecodes.EV_KEY, ecodes.BTN_TOOL_FINGER, 1 if want else 0)
            self.proxy_btn_finger = want
            wrote = True
        if want != self.proxy_btn_touch:
            self.ui_touch.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 1 if want else 0)
            self.proxy_btn_touch = want
            wrote = True
        return wrote

    def on_stylus_event(self, etype: int, code: int, value: int, now: float) -> None:
        if etype == ecodes.EV_ABS:
            if code == ecodes.ABS_X:
                self.stylus_x = value
                self.stylus_dirty_abs.add(code)
            elif code == ecodes.ABS_Y:
                self.stylus_y = value
                self.stylus_dirty_abs.add(code)
            elif code == ecodes.ABS_PRESSURE:
                self.stylus_pressure = value
                self.stylus_dirty_abs.add(code)
            elif code == ecodes.ABS_DISTANCE:
                self.stylus_distance = value
                self.stylus_dirty_abs.add(code)
            elif code == ecodes.ABS_TILT_X:
                self.stylus_tilt_x = value
                self.stylus_dirty_abs.add(code)
            elif code == ecodes.ABS_TILT_Y:
                self.stylus_tilt_y = value
                self.stylus_dirty_abs.add(code)
            return

        if etype == ecodes.EV_KEY:
            was_in_range = self.pen_in_range
            if code == ecodes.BTN_TOOL_PEN:
                self.raw_pen = bool(value)
                if not self.raw_pen and not self.raw_rubber:
                    self.tip_down = False
                    self.eraser_latched = self.barrel_held
            elif code == ecodes.BTN_TOOL_RUBBER:
                self.raw_rubber = bool(value)
                if not self.raw_pen and not self.raw_rubber:
                    self.tip_down = False
            elif code == ecodes.BTN_STYLUS:
                self.barrel_held = bool(value)
                if not self.tip_down:
                    self.eraser_latched = self.barrel_held
            elif code == ecodes.BTN_STYLUS2:
                self.barrel2_held = bool(value)
            elif code == ecodes.BTN_TOUCH:
                new_tip = bool(value)
                if new_tip and not self.tip_down:
                    self.eraser_latched = self.barrel_held or self.raw_rubber
                elif not new_tip and self.tip_down:
                    self.eraser_latched = self.barrel_held
                self.tip_down = new_tip

            if self.pen_in_range and not was_in_range:
                self._enter_pen_proximity(now)
            elif not self.pen_in_range and was_in_range:
                self.palm_hold_until = max(self.palm_hold_until, now + self.palm_tail_sec)
            return

        if etype == ecodes.EV_SYN and code == ecodes.SYN_REPORT:
            self._commit_stylus_frame(now)

    def _commit_stylus_frame(self, now: float) -> None:
        if self.is_screen_off(now):
            self.raw_pen = False
            self.raw_rubber = False
            self.tip_down = False
            self.eraser_latched = False
            self.stylus_dirty_abs.clear()
            self._flush_stylus_off()
            self.cancel_all_proxy_touches(release_fallback=True)
            if self.hover_client is not None:
                self.hover_client.update(False, False, 0.0, 0.0)
            return

        in_range = self.pen_in_range
        if not in_range:
            desired_tool: int | None = None
        elif self.raw_rubber or self.eraser_latched:
            desired_tool = ecodes.BTN_TOOL_RUBBER
        else:
            desired_tool = ecodes.BTN_TOOL_PEN

        # Native Waydroid SOURCE_STYLUS path
        wrote_stylus = False
        if desired_tool != self.active_tool:
            if self.emitted_tip:
                self.ui_stylus.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 0)
                self.emitted_tip = False
            if self.active_tool is not None:
                self.ui_stylus.write(ecodes.EV_KEY, self.active_tool, 0)
            if desired_tool is not None:
                self.ui_stylus.write(ecodes.EV_KEY, desired_tool, 1)
            self.active_tool = desired_tool
            wrote_stylus = True

        if desired_tool is not None:
            for code in (ecodes.ABS_X, ecodes.ABS_Y, ecodes.ABS_PRESSURE, ecodes.ABS_DISTANCE, ecodes.ABS_TILT_X, ecodes.ABS_TILT_Y):
                if code in self.stylus_dirty_abs:
                    val = {
                        ecodes.ABS_X: self.stylus_x,
                        ecodes.ABS_Y: self.stylus_y,
                        ecodes.ABS_PRESSURE: self.stylus_pressure if self.tip_down else 0,
                        ecodes.ABS_DISTANCE: self.stylus_distance,
                        ecodes.ABS_TILT_X: self.stylus_tilt_x,
                        ecodes.ABS_TILT_Y: self.stylus_tilt_y,
                    }[code]
                    self.ui_stylus.write(ecodes.EV_ABS, code, val)
                    wrote_stylus = True

            if self.tip_down != self.emitted_tip:
                if not self.tip_down and ecodes.ABS_PRESSURE not in self.stylus_dirty_abs:
                    self.ui_stylus.write(ecodes.EV_ABS, ecodes.ABS_PRESSURE, 0)
                self.ui_stylus.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 1 if self.tip_down else 0)
                self.emitted_tip = self.tip_down
                wrote_stylus = True
        elif self.emitted_tip:
            self.ui_stylus.write(ecodes.EV_ABS, ecodes.ABS_PRESSURE, 0)
            self.ui_stylus.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 0)
            self.emitted_tip = False
            wrote_stylus = True

        if wrote_stylus:
            self.ui_stylus.syn()

        # Pre-Waydroid / fallback touch proxy path (slot 9) when Waydroid has not attached native stylus yet
        if self.ui_touch is not None and not self.native_stylus_ready:
            wrote_fb = False
            if self.tip_down:
                tx, ty = self._scale_to_touch(self.stylus_x, self.stylus_y)
                self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 9)
                if not self.fallback_slot_active:
                    self.fallback_tid = 60001 + ((self.fallback_tid - 60000) % 5000)
                    self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, self.fallback_tid)
                    self.fallback_slot_active = True
                self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_X, tx)
                self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_POSITION_Y, ty)
                wrote_fb = True
                wrote_fb |= self._sync_proxy_buttons()
                if self.touch_has_abs_xy:
                    self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_X, tx)
                    self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_Y, ty)
            elif self.fallback_slot_active:
                self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 9)
                self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
                self.fallback_slot_active = False
                wrote_fb = True
                wrote_fb |= self._sync_proxy_buttons()
            if wrote_fb:
                self.ui_touch.syn()
        elif self.ui_touch is not None and self.fallback_slot_active:
            self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, 9)
            self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
            self.fallback_slot_active = False
            self._sync_proxy_buttons()
            self.ui_touch.syn()

        self.stylus_dirty_abs.clear()
        if self.hover_client is not None:
            visible = self.pen_in_range and not self.tip_down and not self.is_screen_off(now)
            eraser = self.eraser_latched or self.raw_rubber or self.barrel_held or self.barrel2_held
            nx = max(0.0, min(1.0, (self.stylus_x - self.sx_min) / max(1, self.sx_max - self.sx_min)))
            ny = max(0.0, min(1.0, (self.stylus_y - self.sy_min) / max(1, self.sy_max - self.sy_min)))
            self.hover_client.update(visible, eraser, nx, ny)

    def _flush_stylus_off(self) -> None:
        wrote = False
        if self.emitted_tip:
            self.ui_stylus.write(ecodes.EV_ABS, ecodes.ABS_PRESSURE, 0)
            self.ui_stylus.write(ecodes.EV_KEY, ecodes.BTN_TOUCH, 0)
            self.emitted_tip = False
            wrote = True
        if self.active_tool is not None:
            self.ui_stylus.write(ecodes.EV_KEY, self.active_tool, 0)
            self.active_tool = None
            wrote = True
        if wrote:
            self.ui_stylus.syn()

    def _queue_slot_event(self, slot: int, etype: int, code: int, value: int) -> None:
        if slot not in self.frame_slot_events:
            self.frame_slot_events[slot] = []
            self.frame_slot_order.append(slot)
        self.frame_slot_events[slot].append((etype, code, value))

    def on_touch_event(self, etype: int, code: int, value: int, now: float) -> None:
        if self.ui_touch is None:
            return
        if etype == ecodes.EV_ABS:
            if code == ecodes.ABS_MT_SLOT:
                self.phys_cur_slot = value
                if self.phys_cur_slot not in self.frame_slot_events:
                    self.frame_slot_events[self.phys_cur_slot] = []
                    self.frame_slot_order.append(self.phys_cur_slot)
                return
            if code == ecodes.ABS_MT_TRACKING_ID:
                slot = self.phys_cur_slot
                if value >= 0:
                    self.phys_active_slots.add(slot)
                else:
                    self.phys_active_slots.discard(slot)
                self.frame_slot_tids[slot] = value
                self._queue_slot_event(slot, etype, code, value)
                return
            if code == ecodes.ABS_MT_TOOL_TYPE:
                slot = self.phys_cur_slot
                self.phys_slot_is_palm[slot] = (value == MT_TOOL_PALM)
                self._queue_slot_event(slot, etype, code, value)
                return
            if code in (ecodes.ABS_MT_POSITION_X, ecodes.ABS_MT_POSITION_Y):
                slot = self.phys_cur_slot
                prev_x, prev_y = self.slot_coords.get(slot, (self.tx_min, self.ty_min))
                self.slot_coords[slot] = (value, prev_y) if code == ecodes.ABS_MT_POSITION_X else (prev_x, value)
                self._queue_slot_event(slot, etype, code, value)
                return
            if code >= ecodes.ABS_MT_SLOT and code <= 0x3E:
                self._queue_slot_event(self.phys_cur_slot, etype, code, value)
                return
            return

        if etype == ecodes.EV_SYN and code == ecodes.SYN_REPORT:
            self._commit_touch_frame(now)

    def _commit_touch_frame(self, now: float) -> None:
        if self.ui_touch is None:
            self.frame_slot_events.clear()
            self.frame_slot_tids.clear()
            self.frame_slot_order.clear()
            return

        reject = self.palm_reject_active(now)
        if reject and (self.proxy_active_slots or self.proxy_btn_touch):
            self.cancel_all_proxy_touches(release_fallback=False)

        wrote = False
        for slot in self.frame_slot_order:
            tid = self.frame_slot_tids.get(slot)
            if tid == -1:
                self.phys_slot_is_palm.pop(slot, None)
                self.slot_coords.pop(slot, None)
                if slot in self.blocked_phys_slots:
                    self.blocked_phys_slots.discard(slot)
                    continue
                if slot in self.proxy_active_slots:
                    self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, slot)
                    self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
                    self.proxy_active_slots.discard(slot)
                    wrote = True
                continue

            is_palm_slot = self.phys_slot_is_palm.get(slot, False)
            if slot in self.blocked_phys_slots or reject or is_palm_slot:
                self.blocked_phys_slots.add(slot)
                if slot in self.proxy_active_slots:
                    self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, slot)
                    self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_TRACKING_ID, -1)
                    self.proxy_active_slots.discard(slot)
                    wrote = True
                continue

            ev_list = self.frame_slot_events.get(slot, [])
            if not ev_list:
                continue
            self.proxy_active_slots.add(slot)
            self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_MT_SLOT, slot)
            for etype, code, val in ev_list:
                self.ui_touch.write(etype, code, val)
            wrote = True

        wrote |= self._sync_proxy_buttons()
        if self.touch_has_abs_xy and self.proxy_active_slots:
            lead_slot = min(self.proxy_active_slots)
            if lead_slot in self.slot_coords:
                lx, ly = self.slot_coords[lead_slot]
                self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_X, lx)
                self.ui_touch.write(ecodes.EV_ABS, ecodes.ABS_Y, ly)
                wrote = True

        if wrote:
            self.ui_touch.syn()

        self.frame_slot_events.clear()
        self.frame_slot_tids.clear()
        self.frame_slot_order.clear()


def _waydroid_container_pid() -> int | None:
    try:
        r = subprocess.run(
            ["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-pH"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        txt = r.stdout.strip()
        if r.returncode == 0 and txt.isdigit() and int(txt) > 0:
            return int(txt)
    except Exception:
        pass
    return None


def _pid_alive(pid: int | None) -> bool:
    return pid is not None and Path(f"/proc/{pid}/comm").is_file()


def _cleanup_waydroid_nodes(ev_nodes: list[str]) -> None:
    if not ev_nodes or _waydroid_container_pid() is None:
        return
    try:
        subprocess.run(["waydroid", "shell", "--", "rm", "-f", *ev_nodes], capture_output=True, timeout=4, check=False)
    except Exception:
        pass


def _waydroid_input_watcher(router: PalmRejectRouter, stop_evt: threading.Event) -> None:
    attached: dict[str, tuple[int, int]] = {}
    required_targets = ("W737 S Pen Stylus", "W737 Touch Proxy")
    extra_targets = ("gb2-volup", "pm8941_resin", "Book2 Headset Jack")
    targets = required_targets + extra_targets
    container_pid: int | None = None

    while not stop_evt.is_set():
        nodes: list[tuple[str, str, int, int]] = []
        for label in targets:
            ev_node = find_event_node_by_name(label)
            if not ev_node or not Path(ev_node).exists():
                continue
            try:
                os.chmod(ev_node, 0o666)
                st = os.stat(ev_node)
                nodes.append((label, ev_node, os.major(st.st_rdev), os.minor(st.st_rdev)))
            except OSError:
                continue

        if not nodes:
            router.native_stylus_ready = False
            stop_evt.wait(2.0)
            continue

        if not _pid_alive(container_pid):
            container_pid = _waydroid_container_pid()
        if container_pid is None:
            router.native_stylus_ready = False
            attached.clear()
            stop_evt.wait(2.0)
            continue

        current_map = {ev_p: (mj, mn) for _, ev_p, mj, mn in nodes}
        if attached == current_map:
            all_ok = True
            try:
                dir_st = os.stat(f"/proc/{container_pid}/root/dev/input")
                if (dir_st.st_uid, dir_st.st_gid) != (1000, 1000) or (dir_st.st_mode & 0o777) != 0o775:
                    all_ok = False
            except OSError:
                all_ok = False
            for _, ev_p, mj, mn in nodes:
                if not all_ok:
                    break
                try:
                    c_st = os.stat(f"/proc/{container_pid}/root{ev_p}")
                    if not stat.S_ISCHR(c_st.st_mode) or (os.major(c_st.st_rdev), os.minor(c_st.st_rdev)) != (mj, mn):
                        all_ok = False
                        break
                except OSError:
                    all_ok = False
                    break
            if all_ok:
                stop_evt.wait(30.0)
                continue
            attached.clear()
            container_pid = None

        setup_cmds = ["mkdir -p /dev/input && chown 1000:1000 /dev/input && chmod 0775 /dev/input"]
        for _, ev_p, mj, mn in nodes:
            setup_cmds.append(
                f"CUR=$(stat -c '%t:%T' {ev_p} 2>/dev/null || true); "
                f"EXP=$(printf '%x:%x' {mj} {mn}); "
                f"if [ ! -c {ev_p} ] || [ \"$CUR\" != \"$EXP\" ]; then "
                f"rm -f {ev_p}; mknod -m 0666 {ev_p} c {mj} {mn}; "
                f"else chmod 0666 {ev_p}; fi"
            )
        try:
            subprocess.run(
                ["waydroid", "shell", "--", "sh", "-c", "; ".join(setup_cmds)],
                capture_output=True,
                timeout=8,
                check=False,
            )
            r = subprocess.run(
                ["waydroid", "shell", "--", "dumpsys", "input"],
                capture_output=True,
                text=True,
                timeout=6,
                check=False,
            )
            out = r.stdout
            router.native_stylus_ready = ("W737 S Pen Stylus" in out)
            required_present = [lbl for lbl, _, _, _ in nodes if lbl in required_targets]
            if required_present and all(lbl in out for lbl in required_present):
                attached = current_map
                stop_evt.wait(30.0)
                continue
        except Exception:
            router.native_stylus_ready = False

        stop_evt.wait(2.0)

    _cleanup_waydroid_nodes(list(attached.keys()))


class _HoverOverlayClient:
    """Non-blocking client driving the Waydroid SurfaceControl hover ring."""

    def __init__(self, stop_evt: threading.Event) -> None:
        self._stop_evt = stop_evt
        self._cond = threading.Condition()
        self._dirty = False
        self._flags = 0
        self._nx = 0.0
        self._ny = 0.0
        self._closed = False
        self._proc: subprocess.Popen[bytes] | None = None
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def update(self, visible: bool, eraser: bool, nx: float, ny: float) -> None:
        flags = (1 if visible else 0) | (2 if eraser else 0)
        with self._cond:
            self._flags = flags
            self._nx = nx
            self._ny = ny
            self._dirty = True
            self._cond.notify()

    def _kill_proc(self) -> None:
        proc = self._proc
        self._proc = None
        if proc is None:
            return
        try:
            if proc.stdin is not None:
                proc.stdin.close()
        except OSError:
            pass
        try:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=1.5)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass

    def _ensure_proc(self) -> subprocess.Popen[bytes] | None:
        if self._proc is not None and self._proc.poll() is None:
            return self._proc
        self._kill_proc()
        if not HOVER_DEX_HOST.is_file() or _waydroid_container_pid() is None:
            return None
        try:
            dex_bytes = HOVER_DEX_HOST.read_bytes()
            r = subprocess.run(
                ["waydroid", "shell", "--", "sh", "-c", f"cat > {HOVER_DEX_ANDROID} && chmod 0644 {HOVER_DEX_ANDROID}"],
                input=dex_bytes,
                capture_output=True,
                timeout=8,
                check=False,
            )
            if r.returncode != 0:
                return None
            self._proc = subprocess.Popen(
                [
                    "waydroid", "shell", "--", "sh", "-c",
                    f"CLASSPATH={HOVER_DEX_ANDROID} exec app_process64 /system/bin W737HoverOverlay",
                ],
                stdin=subprocess.PIPE,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            return self._proc
        except Exception:
            self._kill_proc()
            return None

    def _loop(self) -> None:
        last_sent_flags = 0
        last_sent_at = 0.0
        while True:
            with self._cond:
                while not self._dirty and not self._closed and not self._stop_evt.is_set():
                    self._cond.wait(timeout=0.5)
                if self._closed or self._stop_evt.is_set():
                    break
                flags = self._flags
                nx = self._nx
                ny = self._ny
                if flags == last_sent_flags:
                    elapsed = time.monotonic() - last_sent_at
                    if elapsed < 0.016:
                        wait_s = 0.016 - elapsed
                        self._cond.wait(timeout=wait_s)
                        if self._closed or self._stop_evt.is_set():
                            break
                        flags = self._flags
                        nx = self._nx
                        ny = self._ny
                self._dirty = False

            if not HOVER_DEX_HOST.is_file():
                continue
            if flags == 0 and last_sent_flags == 0 and self._proc is None:
                continue

            proc = self._ensure_proc()
            if proc is None or proc.stdin is None:
                time.sleep(0.25)
                continue

            try:
                proc.stdin.write(struct.pack("<Bff", flags, nx, ny))
                proc.stdin.flush()
                last_sent_flags = flags
                last_sent_at = time.monotonic()
            except Exception:
                self._kill_proc()
                last_sent_flags = 0

        if self._proc is not None and self._proc.stdin is not None:
            try:
                self._proc.stdin.write(struct.pack("<Bff", 0, 0.0, 0.0))
                self._proc.stdin.flush()
            except Exception:
                pass
        self._kill_proc()

    def close(self) -> None:
        with self._cond:
            self._closed = True
            self._cond.notify_all()
        self._thread.join(timeout=2.0)


def run_bridge() -> None:
    stopping = False

    def _on_sig(_signum: int, _frame: object) -> None:
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)

    while not stopping:
        stylus_dev = find_stylus()
        touch_dev = find_touchscreen()
        if stylus_dev is None and touch_dev is None:
            time.sleep(2.0)
            continue

        ui_touch: UInput | None = None
        ui_stylus: UInput | None = None
        stylus_grabbed = False
        touch_grabbed = False
        stop_evt = threading.Event()
        watcher: threading.Thread | None = None
        hover_client: _HoverOverlayClient | None = None

        try:
            if stylus_dev is not None:
                try:
                    stylus_dev.grab()
                    stylus_grabbed = True
                except OSError:
                    stylus_grabbed = False

                s_caps = stylus_dev.capabilities()
                s_abs_map = dict(s_caps.get(ecodes.EV_ABS, []))
                abs_x = stylus_dev.absinfo(ecodes.ABS_X)
                abs_y = stylus_dev.absinfo(ecodes.ABS_Y)
                s_abs_cap: list[tuple[int, AbsInfo]] = [
                    (ecodes.ABS_X, _clone_abs(abs_x)),
                    (ecodes.ABS_Y, _clone_abs(abs_y)),
                ]
                if ecodes.ABS_PRESSURE in s_abs_map:
                    s_abs_cap.append((ecodes.ABS_PRESSURE, _clone_abs(stylus_dev.absinfo(ecodes.ABS_PRESSURE))))
                else:
                    s_abs_cap.append((ecodes.ABS_PRESSURE, AbsInfo(0, 0, 4095, 0, 0, 0)))
                for opt_code in (ecodes.ABS_DISTANCE, ecodes.ABS_TILT_X, ecodes.ABS_TILT_Y):
                    if opt_code in s_abs_map:
                        s_abs_cap.append((opt_code, _clone_abs(stylus_dev.absinfo(opt_code))))

                stylus_cap = {
                    ecodes.EV_KEY: [
                        ecodes.BTN_TOUCH,
                        ecodes.BTN_TOOL_PEN,
                        ecodes.BTN_TOOL_RUBBER,
                        ecodes.BTN_STYLUS,
                        ecodes.BTN_STYLUS2,
                    ],
                    ecodes.EV_ABS: s_abs_cap,
                }
                ui_stylus = UInput(stylus_cap, name="W737 S Pen Stylus", input_props=[ecodes.INPUT_PROP_DIRECT])
                stylus_bounds = (abs_x.min, abs_x.max, abs_y.min, abs_y.max)
            else:
                stylus_bounds = (0, 25000, 0, 17000)

            touch_has_finger = True
            touch_has_abs_xy = False
            touch_bounds = (0, 4095, 0, 4095)
            if touch_dev is not None:
                try:
                    touch_dev.grab()
                    touch_grabbed = True
                except OSError:
                    touch_grabbed = False

                t_caps = touch_dev.capabilities()
                phys_keys = set(t_caps.get(ecodes.EV_KEY, []))
                touch_has_finger = ecodes.BTN_TOOL_FINGER in phys_keys
                t_keys = [ecodes.BTN_TOUCH]
                if touch_has_finger:
                    t_keys.append(ecodes.BTN_TOOL_FINGER)
                t_abs_list: list[tuple[int, AbsInfo]] = []
                for code, info in t_caps.get(ecodes.EV_ABS, []):
                    if code == ecodes.ABS_MT_SLOT:
                        t_abs_list.append((code, _clone_abs(info, max_val=9)))
                    elif code == ecodes.ABS_MT_TRACKING_ID:
                        t_abs_list.append((code, _clone_abs(info, max_val=65535)))
                    else:
                        t_abs_list.append((code, _clone_abs(info)))
                t_abs_codes = {c for c, _ in t_abs_list}
                touch_has_abs_xy = ecodes.ABS_X in t_abs_codes and ecodes.ABS_Y in t_abs_codes
                t_abs_map = dict(t_abs_list)
                if ecodes.ABS_MT_POSITION_X in t_abs_map and ecodes.ABS_MT_POSITION_Y in t_abs_map:
                    txi = t_abs_map[ecodes.ABS_MT_POSITION_X]
                    tyi = t_abs_map[ecodes.ABS_MT_POSITION_Y]
                    touch_bounds = (txi.min, txi.max, tyi.min, tyi.max)
                ui_touch = UInput(
                    {ecodes.EV_KEY: t_keys, ecodes.EV_ABS: t_abs_list},
                    name="W737 Touch Proxy",
                    input_props=[ecodes.INPUT_PROP_DIRECT],
                )

            if ui_stylus is None:
                ui_stylus = UInput(
                    {
                        ecodes.EV_KEY: [ecodes.BTN_TOUCH, ecodes.BTN_TOOL_PEN, ecodes.BTN_TOOL_RUBBER, ecodes.BTN_STYLUS],
                        ecodes.EV_ABS: [
                            (ecodes.ABS_X, AbsInfo(0, 0, 25000, 0, 0, 100)),
                            (ecodes.ABS_Y, AbsInfo(0, 0, 17000, 0, 0, 100)),
                            (ecodes.ABS_PRESSURE, AbsInfo(0, 0, 4095, 0, 0, 0)),
                        ],
                    },
                    name="W737 S Pen Stylus",
                    input_props=[ecodes.INPUT_PROP_DIRECT],
                )

            hover_client = _HoverOverlayClient(stop_evt)
            router = PalmRejectRouter(
                ui_touch=ui_touch,
                ui_stylus=ui_stylus,
                touch_has_finger=touch_has_finger,
                touch_has_abs_xy=touch_has_abs_xy,
                touch_bounds=touch_bounds,
                stylus_bounds=stylus_bounds,
                hover_client=hover_client,
            )

            watcher = threading.Thread(target=_waydroid_input_watcher, args=(router, stop_evt), daemon=True)
            watcher.start()

            print(
                f"w737-spen-bridge: stylus={stylus_dev.path if stylus_dev else 'none'}(grab={stylus_grabbed}) "
                f"touch={touch_dev.path if touch_dev else 'none'}(grab={touch_grabbed})",
                flush=True,
            )

            fd_map: dict[int, tuple[str, InputDevice]] = {}
            if stylus_dev is not None:
                fd_map[stylus_dev.fd] = ("stylus", stylus_dev)
            if touch_dev is not None:
                fd_map[touch_dev.fd] = ("touch", touch_dev)

            last_scan = time.monotonic()
            while not stopping:
                if (stylus_dev is None or touch_dev is None) and (time.monotonic() - last_scan) >= 2.5:
                    last_scan = time.monotonic()
                    missing_st = stylus_dev is None and find_stylus() is not None
                    missing_td = touch_dev is None and find_touchscreen() is not None
                    if missing_st or missing_td:
                        break
                rlist, _, _ = select.select(list(fd_map.keys()), [], [], 1.0)
                now = time.monotonic()
                for fd in rlist:
                    kind, dev = fd_map[fd]
                    for ev in dev.read():
                        if kind == "stylus":
                            router.on_stylus_event(ev.type, ev.code, ev.value, now)
                        else:
                            router.on_touch_event(ev.type, ev.code, ev.value, now)
        except OSError:
            if not stopping:
                time.sleep(2.0)
        finally:
            stop_evt.set()
            if hover_client is not None:
                hover_client.close()
            if watcher is not None:
                watcher.join(timeout=2.5)
            for u in (ui_touch, ui_stylus):
                if u is not None:
                    try:
                        u.close()
                    except OSError:
                        pass
            if stylus_dev is not None:
                if stylus_grabbed:
                    try:
                        stylus_dev.ungrab()
                    except OSError:
                        pass
                try:
                    stylus_dev.close()
                except OSError:
                    pass
            if touch_dev is not None:
                if touch_grabbed:
                    try:
                        touch_dev.ungrab()
                    except OSError:
                        pass
                try:
                    touch_dev.close()
                except OSError:
                    pass


if __name__ == "__main__":
    run_bridge()
SPEN
chmod +x /usr/local/sbin/w737-spen-bridge

cat << 'SPENSVC' > /etc/systemd/system/w737-spen-bridge.service
[Unit]
Description=Galaxy Book2 S-Pen Native Stylus & Palm-Reject Touch Proxy for Cage + Waydroid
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
    updated = re.sub(r"def rotate_display\(.*?\n(?=\n*(?:def |[A-Z_]+\s*=))", new_rot_helper + "\n", src, count=1, flags=re.S)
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

    all_devs: list[InputDevice] = []
    has_proxy = any(d.name == "W737 Touch Proxy" for d in grabbed.values())
    for path in list_devices():
        if path in grabbed:
            continue
        try:
            dev = InputDevice(path)
            if dev.name == "W737 Touch Proxy":
                has_proxy = True
            all_devs.append(dev)
        except OSError:
            continue

    for dev in all_devs:
        path = dev.path
        try:
            caps = dev.capabilities()
            keys = set(caps.get(ecodes.EV_KEY, []))
            abs_codes = {c for c, _ in caps.get(ecodes.EV_ABS, [])}
            if has_proxy:
                is_touch = dev.name in ("W737 Touch Proxy", "W737 S Pen Stylus", "W737 S Pen Touch", "W737 S Pen")
            else:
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
    "OVERRIDE_ENABLE_COMPAT_IGNORE_REQUESTED_ORIENTATION",
    "OVERRIDE_ENABLE_COMPAT_IGNORE_ORIENTATION_REQUEST_WHEN_LOOP_DETECTED",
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


_WAYDROID_PID_CACHE: list[int | None] = [None]


def waydroid_running() -> bool:
    pid = _WAYDROID_PID_CACHE[0]
    if pid is not None:
        try:
            if Path(f"/proc/{pid}/comm").read_text(encoding="utf-8", errors="ignore").strip():
                return True
        except OSError:
            pass
        _WAYDROID_PID_CACHE[0] = None
    try:
        r = subprocess.run(
            ["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-pH"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        txt = r.stdout.strip()
        if r.returncode == 0 and txt.isdigit() and int(txt) > 0:
            _WAYDROID_PID_CACHE[0] = int(txt)
            return True
    except Exception:
        pass
    return False


def sync_tablet_compat(global_done: bool, applied: set[str]) -> tuple[bool, set[str], int]:
    if not global_done:
        try:
            r = subprocess.run(
                [
                    "waydroid", "shell", "--", "sh", "-c",
                    "wm set-ignore-orientation-request true; "
                    "settings put global force_resizable_activities 1; "
                    "settings put secure show_ime_with_hard_keyboard 1; "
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
            if core != last_core or (now - last_sync_at) >= 120.0:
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

        if not global_done or (now - last_compat_at) >= 300.0:
            global_done, applied, _ = sync_tablet_compat(global_done, applied)
            last_compat_at = now

        time.sleep(30.0)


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
    waydroid shell -- settings put global "$k" 0.85 >/dev/null 2>&1 || true
  done
  echo "Enabled native Android lockscreen + 0.85x animation scale + tablet full-screen compat"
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

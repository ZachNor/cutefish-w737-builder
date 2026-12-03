#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run this script as root (e.g. curl ... | sudo bash)." >&2
  exit 1
fi

echo "=== [1/4] Removing wvkbd (if any) and installing PyQt6 + python3-evdev ==="
export DEBIAN_FRONTEND=noninteractive
apt-get purge -y wvkbd >/dev/null 2>&1 || true
apt-get update
apt-get install -y --no-install-recommends python3-pyqt6 python3-evdev

echo "=== [2/4] Configuring /dev/uinput permissions for group input ==="
mkdir -p /etc/modules-load.d /etc/udev/rules.d
cat << 'UINMOD' > /etc/modules-load.d/uinput.conf
uinput
UINMOD

cat << 'UINRULE' > /etc/udev/rules.d/99-w737-uinput.rules
KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="input", MODE="0660"
UINRULE

modprobe uinput || true
udevadm control --reload-rules || true
udevadm trigger /dev/uinput || true
if [[ -e /dev/uinput ]]; then
  chgrp input /dev/uinput || true
  chmod 0660 /dev/uinput || true
fi

echo "=== [3/4] Enabling automatic kernel/initrd PE-patch ESP sync on apt upgrade ==="
mkdir -p /etc/kernel/postinst.d /etc/apt/apt.conf.d
if [[ -x /etc/initramfs/post-update.d/99-w737-esp-sync ]]; then
  ln -sf /etc/initramfs/post-update.d/99-w737-esp-sync /etc/kernel/postinst.d/zz-w737-esp-sync
fi

cat << 'APTSYNC' > /etc/apt/apt.conf.d/99-w737-esp-sync
DPkg::Post-Invoke { "I=$(ls -1 /boot/initrd.img-* 2>/dev/null | sort -V | tail -n 1); V=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -n 1); if [ -n \"$I\" ] && [ \"$I\" -nt /boot/efi/w737-boot/initrd.img ] || [ -n \"$V\" ] && [ \"$V\" -nt /boot/efi/w737-boot/vmlinuz ]; then /etc/initramfs/post-update.d/99-w737-esp-sync; fi"; };
APTSYNC

if mountpoint -q /boot/efi && [[ -x /etc/initramfs/post-update.d/99-w737-esp-sync ]]; then
  /etc/initramfs/post-update.d/99-w737-esp-sync || true
fi

echo "=== [4/4] Installing W737 uinput On-Screen Keyboard (/usr/local/bin/w737-osk) ==="
cat << 'OSKBIN' > /usr/local/bin/w737-osk
#!/usr/bin/env python3
"""Floating uinput on-screen keyboard with evdev touch interception."""
import os
import selectors
import signal
import sys
import time
from pathlib import Path

os.environ["QT_ENABLE_HIGHDPI_SCALING"] = "0"
os.environ["QT_AUTO_SCREEN_SCALE_FACTOR"] = "0"
os.environ["QT_SCALE_FACTOR"] = "1"
os.environ.setdefault("QT_QPA_PLATFORM", "xcb")

from evdev import AbsInfo, InputDevice, UInput, ecodes, list_devices
from PyQt6.QtCore import QPoint, QThread, Qt, pyqtSignal
from PyQt6.QtWidgets import (
    QApplication,
    QHBoxLayout,
    QLabel,
    QPushButton,
    QVBoxLayout,
    QWidget,
)

# (normal_label, shift_label, keycode, stretch, kind)
ROWS = [
    [
        ("Esc", "Esc", ecodes.KEY_ESC, 12, "normal"),
        ("1", "!", ecodes.KEY_1, 10, "normal"),
        ("2", "@", ecodes.KEY_2, 10, "normal"),
        ("3", "#", ecodes.KEY_3, 10, "normal"),
        ("4", "$", ecodes.KEY_4, 10, "normal"),
        ("5", "%", ecodes.KEY_5, 10, "normal"),
        ("6", "^", ecodes.KEY_6, 10, "normal"),
        ("7", "&", ecodes.KEY_7, 10, "normal"),
        ("8", "*", ecodes.KEY_8, 10, "normal"),
        ("9", "(", ecodes.KEY_9, 10, "normal"),
        ("0", ")", ecodes.KEY_0, 10, "normal"),
        ("-", "_", ecodes.KEY_MINUS, 10, "normal"),
        ("=", "+", ecodes.KEY_EQUAL, 10, "normal"),
        ("Bksp", "Bksp", ecodes.KEY_BACKSPACE, 18, "normal"),
    ],
    [
        ("Tab", "Tab", ecodes.KEY_TAB, 15, "normal"),
        ("q", "Q", ecodes.KEY_Q, 10, "normal"),
        ("w", "W", ecodes.KEY_W, 10, "normal"),
        ("e", "E", ecodes.KEY_E, 10, "normal"),
        ("r", "R", ecodes.KEY_R, 10, "normal"),
        ("t", "T", ecodes.KEY_T, 10, "normal"),
        ("y", "Y", ecodes.KEY_Y, 10, "normal"),
        ("u", "U", ecodes.KEY_U, 10, "normal"),
        ("i", "I", ecodes.KEY_I, 10, "normal"),
        ("o", "O", ecodes.KEY_O, 10, "normal"),
        ("p", "P", ecodes.KEY_P, 10, "normal"),
        ("[", "{", ecodes.KEY_LEFTBRACE, 10, "normal"),
        ("]", "}", ecodes.KEY_RIGHTBRACE, 10, "normal"),
        ("\\", "|", ecodes.KEY_BACKSLASH, 15, "normal"),
    ],
    [
        ("Shift", "Shift", ecodes.KEY_LEFTSHIFT, 18, "mod"),
        ("a", "A", ecodes.KEY_A, 10, "normal"),
        ("s", "S", ecodes.KEY_S, 10, "normal"),
        ("d", "D", ecodes.KEY_D, 10, "normal"),
        ("f", "F", ecodes.KEY_F, 10, "normal"),
        ("g", "G", ecodes.KEY_G, 10, "normal"),
        ("h", "H", ecodes.KEY_H, 10, "normal"),
        ("j", "J", ecodes.KEY_J, 10, "normal"),
        ("k", "K", ecodes.KEY_K, 10, "normal"),
        ("l", "L", ecodes.KEY_L, 10, "normal"),
        (";", ":", ecodes.KEY_SEMICOLON, 10, "normal"),
        ("'", "\"", ecodes.KEY_APOSTROPHE, 10, "normal"),
        ("Enter", "Enter", ecodes.KEY_ENTER, 22, "accent"),
    ],
    [
        ("Ctrl", "Ctrl", ecodes.KEY_LEFTCTRL, 16, "mod"),
        ("z", "Z", ecodes.KEY_Z, 10, "normal"),
        ("x", "X", ecodes.KEY_X, 10, "normal"),
        ("c", "C", ecodes.KEY_C, 10, "normal"),
        ("v", "V", ecodes.KEY_V, 10, "normal"),
        ("b", "B", ecodes.KEY_B, 10, "normal"),
        ("n", "N", ecodes.KEY_N, 10, "normal"),
        ("m", "M", ecodes.KEY_M, 10, "normal"),
        (",", "<", ecodes.KEY_COMMA, 10, "normal"),
        (".", ">", ecodes.KEY_DOT, 10, "normal"),
        ("/", "?", ecodes.KEY_SLASH, 10, "normal"),
        ("↑", "↑", ecodes.KEY_UP, 11, "normal"),
        ("Del", "Del", ecodes.KEY_DELETE, 13, "normal"),
    ],
    [
        ("Alt", "Alt", ecodes.KEY_LEFTALT, 15, "mod"),
        ("Space", "Space", ecodes.KEY_SPACE, 62, "normal"),
        ("←", "←", ecodes.KEY_LEFT, 11, "normal"),
        ("↓", "↓", ecodes.KEY_DOWN, 11, "normal"),
        ("→", "→", ecodes.KEY_RIGHT, 11, "normal"),
        ("Enter", "Enter", ecodes.KEY_ENTER, 20, "accent"),
    ],
]


def toggle_existing_instance(pid_path: Path) -> bool:
    """Terminate an already-running w737-osk instance and report whether one existed."""
    if not pid_path.is_file():
        return False
    try:
        pid = int(pid_path.read_text(encoding="utf-8").strip())
        cmdline = Path(f"/proc/{pid}/cmdline").read_bytes()
        if b"w737-osk" in cmdline:
            os.kill(pid, signal.SIGTERM)
            return True
    except (OSError, ValueError):
        pass
    pid_path.unlink(missing_ok=True)
    return False


def find_touchscreen() -> InputDevice | None:
    """Find the physical touchscreen device, ignoring S Pen and W737 virtual devices."""
    for path in list_devices():
        try:
            dev = InputDevice(path)
        except OSError:
            continue
        name_low = (dev.name or "").lower()
        if "w737" in name_low or "virtual" in name_low:
            dev.close()
            continue
        caps = dev.capabilities()
        abs_codes = {code for code, _ in caps.get(ecodes.EV_ABS, [])}
        key_codes = set(caps.get(ecodes.EV_KEY, []))
        is_mt_touch = (
            ecodes.ABS_MT_POSITION_X in abs_codes
            and ecodes.ABS_MT_POSITION_Y in abs_codes
            and ecodes.BTN_TOUCH in key_codes
            and ecodes.BTN_TOOL_PEN not in key_codes
        )
        if is_mt_touch:
            return dev
        dev.close()
    return None


def _log(msg: str) -> None:
    line = f"[w737-osk] {msg}"
    print(line, file=sys.stderr, flush=True)
    try:
        with open("/tmp/w737-osk.log", "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


ALLOWED_ABS_CODES = {
    ecodes.ABS_X,
    ecodes.ABS_Y,
    ecodes.ABS_MT_SLOT,
    ecodes.ABS_MT_TRACKING_ID,
    ecodes.ABS_MT_POSITION_X,
    ecodes.ABS_MT_POSITION_Y,
    ecodes.ABS_MT_TOUCH_MAJOR,
    ecodes.ABS_MT_TOUCH_MINOR,
    ecodes.ABS_MT_WIDTH_MAJOR,
    ecodes.ABS_MT_PRESSURE,
}

ALLOWED_TOOL_KEYS = {
    ecodes.BTN_TOOL_FINGER,
    ecodes.BTN_TOOL_DOUBLETAP,
    ecodes.BTN_TOOL_TRIPLETAP,
    ecodes.BTN_TOOL_QUADTAP,
    ecodes.BTN_TOOL_QUINTTAP,
}


def build_passthrough_uinput(dev: InputDevice) -> UInput:
    """Create a sanitized passthrough UInput device preserving touch capabilities."""
    raw_caps = dev.capabilities(absinfo=True)
    orig_keys = set(raw_caps.get(ecodes.EV_KEY, []))
    keep_keys = sorted({ecodes.BTN_TOUCH} | (orig_keys & ALLOWED_TOOL_KEYS))

    keep_abs = []
    for code, info in raw_caps.get(ecodes.EV_ABS, []):
        if code in ALLOWED_ABS_CODES:
            keep_abs.append(
                (code, AbsInfo(0, info.min, info.max, info.fuzz, info.flat, info.resolution))
            )

    ui_caps: dict[int, object] = {ecodes.EV_KEY: keep_keys}
    if keep_abs:
        ui_caps[ecodes.EV_ABS] = keep_abs

    return UInput(
        ui_caps,
        name="W737 Touch Passthrough",
        input_props=[ecodes.INPUT_PROP_DIRECT],
    )


class TouchInterceptor(QThread):
    """Grab touchscreen via evdev, swallowing OSK taps and forwarding others."""

    touch_press = pyqtSignal(int, int)
    touch_move = pyqtSignal(int, int)
    touch_release = pyqtSignal()

    def __init__(self, win: "VirtualKeyboard", screen_geo: tuple[int, int, int, int]) -> None:
        super().__init__()
        self._win = win
        self._screen_geo = screen_geo
        self._stop = False

    def request_stop(self) -> None:
        self._stop = True

    def run(self) -> None:
        while not self._stop:
            dev = find_touchscreen()
            if dev is None:
                _log("Touch grab ERROR: no physical touchscreen device found")
                time.sleep(2.0)
                continue

            touch_ui: UInput | None = None
            grabbed = False
            try:
                touch_ui = build_passthrough_uinput(dev)
                dev.grab()
                grabbed = True

                ax = dev.absinfo(ecodes.ABS_MT_POSITION_X)
                if ax.max == 0:
                    ax = dev.absinfo(ecodes.ABS_X)
                ay = dev.absinfo(ecodes.ABS_MT_POSITION_Y)
                if ay.max == 0:
                    ay = dev.absinfo(ecodes.ABS_Y)
                min_x, span_x = ax.min, max(1, ax.max - ax.min)
                min_y, span_y = ay.min, max(1, ay.max - ay.min)
                sg_x, sg_y, sg_w, sg_h = self._screen_geo

                _log(
                    f"Touch grab ACTIVE on {dev.path} ({dev.name}) "
                    f"rect={self._win.current_rect()} screen={self._screen_geo}"
                )

                cur_x, cur_y = min_x, min_y
                slot = 0
                has_btn_touch = False
                btn_down = False
                mt_down = False
                prev_down = False
                swallowing = False
                frame = []

                sel = selectors.DefaultSelector()
                sel.register(dev.fd, selectors.EVENT_READ)
                try:
                    while not self._stop:
                        events = sel.select(timeout=0.1)
                        if not events:
                            continue
                        for ev in dev.read():
                            if ev.type == ecodes.EV_ABS:
                                if ev.code == ecodes.ABS_MT_SLOT:
                                    slot = ev.value
                                elif ev.code == ecodes.ABS_X or (
                                    ev.code == ecodes.ABS_MT_POSITION_X and slot == 0
                                ):
                                    cur_x = ev.value
                                elif ev.code == ecodes.ABS_Y or (
                                    ev.code == ecodes.ABS_MT_POSITION_Y and slot == 0
                                ):
                                    cur_y = ev.value
                                elif ev.code == ecodes.ABS_MT_TRACKING_ID and slot == 0:
                                    mt_down = ev.value >= 0
                            elif ev.type == ecodes.EV_KEY and ev.code == ecodes.BTN_TOUCH:
                                has_btn_touch = True
                                btn_down = bool(ev.value)

                            if ev.type == ecodes.EV_SYN and ev.code == ecodes.SYN_DROPPED:
                                frame.clear()
                                continue

                            if ev.type == ecodes.EV_SYN and ev.code == ecodes.SYN_REPORT:
                                now_down = btn_down if has_btn_touch else mt_down
                                nx = max(0.0, min(1.0, (cur_x - min_x) / span_x))
                                ny = max(0.0, min(1.0, (cur_y - min_y) / span_y))
                                sx = int(sg_x + nx * sg_w)
                                sy = int(sg_y + ny * sg_h)

                                if not prev_down and now_down:
                                    wx, wy, ww, wh = self._win.current_rect()
                                    if wx <= sx < wx + ww and wy <= sy < wy + wh:
                                        swallowing = True
                                        self.touch_press.emit(sx, sy)
                                    else:
                                        swallowing = False
                                        for fev in frame:
                                            touch_ui.write_event(fev)
                                        touch_ui.write_event(ev)
                                elif swallowing:
                                    if not now_down:
                                        swallowing = False
                                        self.touch_release.emit()
                                    else:
                                        self.touch_move.emit(sx, sy)
                                else:
                                    for fev in frame:
                                        touch_ui.write_event(fev)
                                    touch_ui.write_event(ev)

                                prev_down = now_down
                                frame.clear()
                            else:
                                frame.append(ev)
                finally:
                    sel.close()
            except OSError as exc:
                _log(f"Touch grab ERROR: {exc}")
                time.sleep(1.0)
            finally:
                if grabbed:
                    try:
                        dev.ungrab()
                    except OSError:
                        pass
                if touch_ui is not None:
                    try:
                        touch_ui.close()
                    except OSError:
                        pass
                try:
                    dev.close()
                except OSError:
                    pass


class DragBar(QWidget):
    """Frameless title bar allowing the floating keyboard to be dragged around."""

    def __init__(self, parent_window: "VirtualKeyboard") -> None:
        super().__init__(parent_window)
        self._win = parent_window
        self._drag_offset: QPoint | None = None
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.setFixedHeight(32)

    def mousePressEvent(self, event) -> None:  # type: ignore[override]
        if event.button() == Qt.MouseButton.LeftButton:
            self._drag_offset = event.globalPosition().toPoint() - self._win.frameGeometry().topLeft()
            event.accept()

    def mouseMoveEvent(self, event) -> None:  # type: ignore[override]
        if self._drag_offset is not None and (event.buttons() & Qt.MouseButton.LeftButton):
            self._win.move(event.globalPosition().toPoint() - self._drag_offset)
            event.accept()

    def mouseReleaseEvent(self, event) -> None:  # type: ignore[override]
        self._drag_offset = None
        event.accept()


class VirtualKeyboard(QWidget):
    """Touch-friendly floating Cutefish OSK sending keystrokes via /dev/uinput."""

    def __init__(self, ui: UInput, btn_h: int = 56, font_px: int = 19) -> None:
        super().__init__()
        self._ui = ui
        self._btn_h = btn_h
        self._font_px = font_px
        self._active_mods: set[int] = set()
        self._pressed_btn: QPushButton | None = None
        self._key_buttons: list[tuple[QPushButton, str, str, int, str]] = []
        self._button_map: dict[QPushButton, tuple[int, str]] = {}
        self._rect: tuple[int, int, int, int] = (0, 0, 0, 0)
        self._touch_drag_offset: QPoint | None = None

        self.setWindowTitle("W737 Keyboard")
        self.setWindowFlags(
            Qt.WindowType.X11BypassWindowManagerHint
            | Qt.WindowType.FramelessWindowHint
            | Qt.WindowType.WindowStaysOnTopHint
            | Qt.WindowType.WindowDoesNotAcceptFocus
        )
        self.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating, True)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)

        outer = QVBoxLayout(self)
        outer.setContentsMargins(0, 0, 0, 0)

        panel = QWidget(self)
        panel.setObjectName("panel")
        panel.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        outer.addWidget(panel)

        root = QVBoxLayout(panel)
        root.setContentsMargins(14, 10, 14, 14)
        root.setSpacing(8)

        bar_h = max(34, int(self._btn_h * 0.6))
        self._bar = DragBar(self)
        self._bar.setFixedHeight(bar_h)
        bar_layout = QHBoxLayout(self._bar)
        bar_layout.setContentsMargins(8, 0, 0, 0)
        title = QLabel("W737 Keyboard — drag to move", self._bar)
        title.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        title.setStyleSheet(
            f"color: #cfd8e3; font-size: {max(14, self._font_px - 3)}px; font-weight: 600;"
        )
        self._close_btn = QPushButton("✕", self._bar)
        self._close_btn.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self._close_btn.setFixedSize(max(44, bar_h + 10), max(30, bar_h - 4))
        self._close_btn.setStyleSheet(
            f"QPushButton {{ background: rgba(255,255,255,0.10); color: #ffffff; border: none; "
            f"border-radius: 8px; font-size: {max(16, self._font_px - 1)}px; font-weight: 700; }}"
            f"QPushButton:pressed {{ background: #e5484d; }}"
        )
        self._close_btn.clicked.connect(QApplication.quit)
        bar_layout.addWidget(title)
        bar_layout.addStretch()
        bar_layout.addWidget(self._close_btn)
        root.addWidget(self._bar)

        for row in ROWS:
            h = QHBoxLayout()
            h.setSpacing(8)
            for label, shift_label, code, stretch, kind in row:
                btn = QPushButton(label, panel)
                btn.setFocusPolicy(Qt.FocusPolicy.NoFocus)
                btn.setMinimumHeight(self._btn_h)
                btn.clicked.connect(
                    lambda _checked=False, c=code, k=kind: self._handle_key(c, k)
                )
                h.addWidget(btn, stretch)
                self._key_buttons.append((btn, label, shift_label, code, kind))
                self._button_map[btn] = (code, kind)
            root.addLayout(h)

        panel.setStyleSheet(
            "#panel { background-color: rgba(24, 28, 36, 238); "
            "border: 1px solid rgba(255, 255, 255, 0.16); border-radius: 16px; }"
        )
        self._refresh_buttons()

    def current_rect(self) -> tuple[int, int, int, int]:
        return self._rect

    def _sync_rect(self) -> None:
        g = self.geometry()
        self._rect = (g.x(), g.y(), g.width(), g.height())

    def moveEvent(self, event) -> None:  # type: ignore[override]
        super().moveEvent(event)
        self._sync_rect()

    def resizeEvent(self, event) -> None:  # type: ignore[override]
        super().resizeEvent(event)
        self._sync_rect()

    def showEvent(self, event) -> None:  # type: ignore[override]
        super().showEvent(event)
        self._sync_rect()

    def on_touch_press(self, sx: int, sy: int) -> None:
        local = QPoint(sx - self.x(), sy - self.y())
        widget = self.childAt(local)
        btn: QPushButton | None = None
        cur = widget
        while cur is not None:
            if isinstance(cur, QPushButton):
                btn = cur
                break
            cur = cur.parentWidget()

        if btn is self._close_btn:
            QApplication.quit()
            return

        if btn is not None and btn in self._button_map:
            self._pressed_btn = btn
            code, kind = self._button_map[btn]
            self._refresh_buttons()
            self._handle_key(code, kind)
            return

        if local.y() <= self._bar.y() + self._bar.height() + 8:
            self._touch_drag_offset = QPoint(sx - self.x(), sy - self.y())

    def on_touch_move(self, sx: int, sy: int) -> None:
        if self._touch_drag_offset is not None:
            self.move(sx - self._touch_drag_offset.x(), sy - self._touch_drag_offset.y())

    def on_touch_release(self) -> None:
        self._touch_drag_offset = None
        if self._pressed_btn is not None:
            self._pressed_btn = None
            self._refresh_buttons()

    def _refresh_buttons(self) -> None:
        shifted = ecodes.KEY_LEFTSHIFT in self._active_mods
        norm_px = self._font_px
        acc_px = max(15, norm_px - 1)
        mod_px = max(14, norm_px - 2)
        for btn, label, shift_label, code, kind in self._key_buttons:
            btn.setText(shift_label if shifted else label)
            if btn is self._pressed_btn:
                btn.setStyleSheet(
                    f"QPushButton {{ background: #60a5fa; color: #ffffff; border: none; "
                    f"border-radius: 10px; font-size: {norm_px}px; font-weight: 700; }}"
                )
            elif kind == "accent":
                btn.setStyleSheet(
                    f"QPushButton {{ background: #2f7df6; color: #ffffff; border: none; "
                    f"border-radius: 10px; font-size: {acc_px}px; font-weight: 700; }}"
                    f"QPushButton:pressed {{ background: #5a9bff; }}"
                )
            elif kind == "mod" and code in self._active_mods:
                btn.setStyleSheet(
                    f"QPushButton {{ background: #3b82f6; color: #ffffff; border: 1px solid #93c5fd; "
                    f"border-radius: 10px; font-size: {mod_px}px; font-weight: 700; }}"
                )
            elif kind == "mod":
                btn.setStyleSheet(
                    f"QPushButton {{ background: rgba(255,255,255,0.16); color: #e2e8f0; border: none; "
                    f"border-radius: 10px; font-size: {mod_px}px; font-weight: 600; }}"
                    f"QPushButton:pressed {{ background: rgba(255,255,255,0.30); }}"
                )
            else:
                btn.setStyleSheet(
                    f"QPushButton {{ background: rgba(255,255,255,0.10); color: #f8fafc; border: none; "
                    f"border-radius: 10px; font-size: {norm_px}px; font-weight: 500; }}"
                    f"QPushButton:pressed {{ background: rgba(255,255,255,0.28); }}"
                )

    def _handle_key(self, code: int, kind: str) -> None:
        if kind == "mod":
            if code in self._active_mods:
                self._active_mods.remove(code)
            else:
                self._active_mods.add(code)
            self._refresh_buttons()
            return

        mods = list(self._active_mods)
        for m in mods:
            self._ui.write(ecodes.EV_KEY, m, 1)
        self._ui.write(ecodes.EV_KEY, code, 1)
        self._ui.syn()
        self._ui.write(ecodes.EV_KEY, code, 0)
        for m in reversed(mods):
            self._ui.write(ecodes.EV_KEY, m, 0)
        self._ui.syn()

        if self._active_mods:
            self._active_mods.clear()
            self._refresh_buttons()


def main() -> int:
    pid_path = Path(f"/tmp/w737-osk-{os.getuid()}.pid")
    if toggle_existing_instance(pid_path):
        return 0

    pid_path.write_text(str(os.getpid()), encoding="utf-8")
    all_codes = sorted({code for row in ROWS for (_l, _s, code, _st, _k) in row})
    ui = UInput({ecodes.EV_KEY: all_codes}, name="W737 Virtual Keyboard")
    interceptor: TouchInterceptor | None = None
    try:
        app = QApplication(sys.argv)
        app.setQuitOnLastWindowClosed(True)
        signal.signal(signal.SIGTERM, lambda *_args: app.quit())
        signal.signal(signal.SIGINT, lambda *_args: app.quit())

        full_screen = app.primaryScreen().geometry()
        width = min(full_screen.width() - 120, 1760)
        height = min(max(int(full_screen.height() * 0.34), 340), 500)
        x = full_screen.x() + (full_screen.width() - width) // 2
        y = full_screen.y() + full_screen.height() - height - 120
        btn_h = max(48, (height - 76) // 5)
        font_px = max(16, int(btn_h * 0.34))

        win = VirtualKeyboard(ui, btn_h=btn_h, font_px=font_px)
        win.setGeometry(x, y, width, height)
        win.show()
        win.move(x, y)
        win._sync_rect()

        screen_tuple = (
            full_screen.x(),
            full_screen.y(),
            full_screen.width(),
            full_screen.height(),
        )
        interceptor = TouchInterceptor(win, screen_tuple)
        interceptor.touch_press.connect(win.on_touch_press)
        interceptor.touch_move.connect(win.on_touch_move)
        interceptor.touch_release.connect(win.on_touch_release)
        app.aboutToQuit.connect(interceptor.request_stop)
        interceptor.start()

        return app.exec()
    finally:
        if interceptor is not None:
            interceptor.request_stop()
            interceptor.wait(1000)
        try:
            ui.close()
        except OSError:
            pass
        if pid_path.is_file() and pid_path.read_text(encoding="utf-8").strip() == str(os.getpid()):
            pid_path.unlink(missing_ok=True)


if __name__ == "__main__":
    raise SystemExit(main())
OSKBIN
chmod +x /usr/local/bin/w737-osk

cat << 'OSKDESK' > /usr/share/applications/w737-osk.desktop
[Desktop Entry]
Type=Application
Name=On-Screen Keyboard
Comment=Toggle W737 floating virtual keyboard
Exec=/usr/local/bin/w737-osk
Icon=input-keyboard
Terminal=false
Categories=Utility;Accessibility;
StartupNotify=false
OSKDESK

echo ""
echo "=================================================================="
echo " W737 OSK + Auto Kernel ESP Sync Installed!"
echo " - Future 'apt upgrade' kernel/initrd updates now auto-sync to ESP."
echo " - Open/toggle keyboard from Terminal:  w737-osk &"
echo " - Or launch 'On-Screen Keyboard' from the app launcher & pin to Dock."
echo "=================================================================="

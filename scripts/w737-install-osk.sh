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
"""Floating uinput on-screen keyboard that does not steal window focus."""
import os
import signal
import sys
from pathlib import Path

os.environ.setdefault("QT_QPA_PLATFORM", "xcb")

from evdev import UInput, ecodes
from PyQt6.QtCore import QPoint, Qt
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


class DragBar(QWidget):
    """Frameless title bar allowing the floating keyboard to be dragged around."""

    def __init__(self, parent_window: QWidget) -> None:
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

    def __init__(self, ui: UInput) -> None:
        super().__init__()
        self._ui = ui
        self._active_mods: set[int] = set()
        self._key_buttons: list[tuple[QPushButton, str, str, int, str]] = []

        self.setWindowTitle("W737 Keyboard")
        self.setWindowFlags(
            Qt.WindowType.Tool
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
        root.setContentsMargins(12, 8, 12, 12)
        root.setSpacing(6)

        bar = DragBar(self)
        bar_layout = QHBoxLayout(bar)
        bar_layout.setContentsMargins(6, 0, 0, 0)
        title = QLabel("W737 Keyboard — drag to move", bar)
        title.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        title.setStyleSheet("color: #cfd8e3; font-size: 13px; font-weight: 600;")
        close_btn = QPushButton("✕", bar)
        close_btn.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        close_btn.setFixedSize(38, 28)
        close_btn.setStyleSheet(
            "QPushButton { background: rgba(255,255,255,0.10); color: #ffffff; border: none; "
            "border-radius: 7px; font-size: 15px; font-weight: 700; }"
            "QPushButton:pressed { background: #e5484d; }"
        )
        close_btn.clicked.connect(self.close)
        bar_layout.addWidget(title)
        bar_layout.addStretch()
        bar_layout.addWidget(close_btn)
        root.addWidget(bar)

        for row in ROWS:
            h = QHBoxLayout()
            h.setSpacing(6)
            for label, shift_label, code, stretch, kind in row:
                btn = QPushButton(label, panel)
                btn.setFocusPolicy(Qt.FocusPolicy.NoFocus)
                btn.setMinimumHeight(50)
                btn.clicked.connect(
                    lambda _checked=False, c=code, k=kind: self._handle_key(c, k)
                )
                h.addWidget(btn, stretch)
                self._key_buttons.append((btn, label, shift_label, code, kind))
            root.addLayout(h)

        panel.setStyleSheet(
            "#panel { background-color: rgba(24, 28, 36, 238); "
            "border: 1px solid rgba(255, 255, 255, 0.16); border-radius: 16px; }"
        )
        self._refresh_buttons()

    def _refresh_buttons(self) -> None:
        shifted = ecodes.KEY_LEFTSHIFT in self._active_mods
        for btn, label, shift_label, code, kind in self._key_buttons:
            btn.setText(shift_label if shifted else label)
            if kind == "accent":
                btn.setStyleSheet(
                    "QPushButton { background: #2f7df6; color: #ffffff; border: none; "
                    "border-radius: 10px; font-size: 16px; font-weight: 700; }"
                    "QPushButton:pressed { background: #5a9bff; }"
                )
            elif kind == "mod" and code in self._active_mods:
                btn.setStyleSheet(
                    "QPushButton { background: #3b82f6; color: #ffffff; border: 1px solid #93c5fd; "
                    "border-radius: 10px; font-size: 15px; font-weight: 700; }"
                )
            elif kind == "mod":
                btn.setStyleSheet(
                    "QPushButton { background: rgba(255,255,255,0.16); color: #e2e8f0; border: none; "
                    "border-radius: 10px; font-size: 15px; font-weight: 600; }"
                    "QPushButton:pressed { background: rgba(255,255,255,0.30); }"
                )
            else:
                btn.setStyleSheet(
                    "QPushButton { background: rgba(255,255,255,0.10); color: #f8fafc; border: none; "
                    "border-radius: 10px; font-size: 17px; font-weight: 500; }"
                    "QPushButton:pressed { background: rgba(255,255,255,0.28); }"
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
    try:
        app = QApplication(sys.argv)
        signal.signal(signal.SIGTERM, lambda *_args: app.quit())
        win = VirtualKeyboard(ui)
        screen = app.primaryScreen().availableGeometry()
        width = min(screen.width() - 40, 1280)
        height = 350
        x = screen.x() + (screen.width() - width) // 2
        y = screen.y() + screen.height() - height - 12
        win.setGeometry(x, y, width, height)
        win.show()
        return app.exec()
    finally:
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

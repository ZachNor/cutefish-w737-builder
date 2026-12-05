#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/5] Checking dependencies for GRUB theme & Wayland splash ==="
if ! python3 -c "import PIL, gi; gi.require_version('Gtk', '3.0'); from gi.repository import Gtk, Gdk, GdkPixbuf, GLib" >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    python3-pil python3-gi gir1.2-gtk-3.0 fonts-dejavu-core
fi

THEME_DIR="/boot/efi/EFI/BOOT/themes/w737"
ASSET_DIR="/usr/share/w737-boot"
mkdir -p "${THEME_DIR}/icons" "${ASSET_DIR}"

echo "=== [2/5] Generating HiDPI AMOLED GRUB fonts, icons & Galaxy Book2 splash ==="
FONT_REG="/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
grub-mkfont -s 34 -n "W737Item34" -o "${THEME_DIR}/w737-item-34.pf2" "${FONT_REG}"
grub-mkfont -s 22 -n "W737Sub22" -o "${THEME_DIR}/w737-sub-22.pf2" "${FONT_REG}"

python3 - << 'GENASSETS'
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

THEME_DIR = Path("/boot/efi/EFI/BOOT/themes/w737")
ICONS_DIR = THEME_DIR / "icons"
ASSET_DIR = Path("/usr/share/w737-boot")
W, H = 2160, 1440

FONT_BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
FONT_REG = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"


def draw_centered_text(draw: ImageDraw.ImageDraw, text: str, font_path: str, size: int, y_top: int, fill: tuple[int, int, int]) -> None:
    font = ImageFont.truetype(font_path, size)
    l, t, r, b = draw.textbbox((0, 0), text, font=font)
    x = (W - (r - l)) // 2 - l
    y = y_top - t
    draw.text((x, y), text, font=font, fill=fill)


def draw_android_robot(draw: ImageDraw.ImageDraw, cx: int, cy: int, scale: float, fill: tuple[int, int, int, int], eye_fill: tuple[int, int, int, int]) -> None:
    r = int(round(14 * scale))
    # Head dome (upper half circle)
    draw.pieslice((cx - r, cy - r, cx + r, cy + r), start=180, end=360, fill=fill)
    # Antennae
    ant_dx = int(round(8 * scale))
    ant_dy = int(round(12 * scale))
    ant_len = int(round(6 * scale))
    draw.line((cx - ant_dx, cy - int(round(9 * scale)), cx - ant_dx - ant_len // 2, cy - ant_dy - ant_len), fill=fill, width=max(2, int(round(2.4 * scale))))
    draw.line((cx + ant_dx, cy - int(round(9 * scale)), cx + ant_dx + ant_len // 2, cy - ant_dy - ant_len), fill=fill, width=max(2, int(round(2.4 * scale))))
    # Eyes
    er = max(1, int(round(2.0 * scale)))
    ex = int(round(5.5 * scale))
    ey = cy - int(round(5.0 * scale))
    draw.ellipse((cx - ex - er, ey - er, cx - ex + er, ey + er), fill=eye_fill)
    draw.ellipse((cx + ex - er, ey - er, cx + ex + er, ey + er), fill=eye_fill)
    # Body pill base
    bw = int(round(14 * scale))
    bh = int(round(11 * scale))
    draw.rounded_rectangle((cx - bw, cy + int(round(2 * scale)), cx + bw, cy + 2 + bh), radius=max(2, int(round(3 * scale))), fill=fill)


# 1. GRUB AMOLED background (2160x1440)
bg = Image.new("RGB", (W, H), (0, 0, 0))
d_bg = ImageDraw.Draw(bg)
draw_centered_text(d_bg, "G A L A X Y   B O O K 2", FONT_BOLD, 46, 240, (238, 242, 250))
d_bg.rounded_rectangle((W // 2 - 60, 318, W // 2 + 60, 321), radius=2, fill=(138, 180, 248))
draw_centered_text(d_bg, "Select operating system", FONT_REG, 24, 346, (122, 131, 153))
draw_centered_text(d_bg, "Up / Down  Select    \u2022    Enter  Boot", FONT_REG, 22, 1315, (86, 94, 114))
bg.save(THEME_DIR / "bg.png", "PNG")

# 2. 9-slice Material You selection pill (height 84px matching item_height)
pill = Image.new("RGBA", (200, 84), (0, 0, 0, 0))
d_pill = ImageDraw.Draw(pill)
d_pill.rounded_rectangle((1, 1, 198, 82), radius=24, fill=(23, 33, 52, 255), outline=(138, 180, 248, 220), width=2)
pill.crop((0, 0, 28, 84)).save(THEME_DIR / "select_w.png", "PNG")
pill.crop((96, 0, 104, 84)).save(THEME_DIR / "select_c.png", "PNG")
pill.crop((172, 0, 200, 84)).save(THEME_DIR / "select_e.png", "PNG")

# 3. 44x44 OS icons
ico_and = Image.new("RGBA", (44, 44), (0, 0, 0, 0))
draw_android_robot(ImageDraw.Draw(ico_and), 22, 23, 1.15, (61, 220, 132, 255), (12, 22, 18, 255))
ico_and.save(ICONS_DIR / "android.png", "PNG")

ico_win = Image.new("RGBA", (44, 44), (0, 0, 0, 0))
d_win = ImageDraw.Draw(ico_win)
blue = (56, 189, 248, 255)
for gx, gy in ((6, 6), (23, 6), (6, 23), (23, 23)):
    d_win.rounded_rectangle((gx, gy, gx + 15, gy + 15), radius=2, fill=blue)
ico_win.save(ICONS_DIR / "windows.png", "PNG")

ico_safe = Image.new("RGBA", (44, 44), (0, 0, 0, 0))
d_safe = ImageDraw.Draw(ico_safe)
slate = (148, 163, 184, 255)
d_safe.polygon([(22, 5), (36, 11), (35, 25), (22, 39), (9, 25), (8, 11)], outline=slate, fill=(30, 41, 59, 255))
d_safe.line([(16, 22), (20, 27), (29, 17)], fill=(226, 232, 240, 255), width=3)
ico_safe.save(ICONS_DIR / "safe.png", "PNG")

# 4. Boot splash image (2160x1440 AMOLED black, Samsung Galaxy Tab style)
splash = Image.new("RGB", (W, H), (0, 0, 0))
d_sp = ImageDraw.Draw(splash)
draw_centered_text(d_sp, "G A L A X Y   B O O K 2", FONT_BOLD, 68, 615, (255, 255, 255))

f_pby = ImageFont.truetype(FONT_REG, 24)
f_and = ImageFont.truetype(FONT_BOLD, 28)
pby_txt = "Powered by"
and_txt = "android"
pb_l, pb_t, pb_r, pb_b = d_sp.textbbox((0, 0), pby_txt, font=f_pby)
an_l, an_t, an_r, an_b = d_sp.textbbox((0, 0), and_txt, font=f_and)
pby_w = pb_r - pb_l
and_w = an_r - an_l
icon_w = 28
gap = 12
total_w = pby_w + gap + icon_w + 8 + and_w
start_x = (W - total_w) // 2
base_y = 1245

d_sp.text((start_x - pb_l, base_y + 4 - pb_t), pby_txt, font=f_pby, fill=(126, 135, 153))
ico_mini = Image.new("RGBA", (32, 32), (0, 0, 0, 0))
draw_android_robot(ImageDraw.Draw(ico_mini), 16, 18, 0.78, (61, 220, 132, 255), (0, 0, 0, 255))
splash.paste(ico_mini, (start_x + pby_w + gap - 2, base_y - 2), ico_mini)
d_sp.text((start_x + pby_w + gap + icon_w + 8 - an_l, base_y + 1 - an_t), and_txt, font=f_and, fill=(226, 232, 240))

splash.save(ASSET_DIR / "splash.png", "PNG")
print("Generated GRUB theme images and Galaxy Book2 splash.png")
GENASSETS

cat << 'THEME' > "${THEME_DIR}/theme.txt"
title-text: ""
desktop-image: "bg.png"
desktop-color: "#000000"
terminal-font: "W737Sub22"

+ boot_menu {
    left = 26%
    width = 48%
    top = 34%
    height = 36%
    item_font = "W737Item34"
    item_color = "#96A0B5"
    selected_item_color = "#FFFFFF"
    item_height = 84
    item_padding = 18
    item_spacing = 16
    icon_width = 44
    icon_height = 44
    item_icon_space = 24
    selected_item_pixmap_style = "select_*.png"
    scrollbar = false
}

+ progress_bar {
    id = "__timeout__"
    left = 34%
    width = 32%
    top = 77%
    height = 6
    show_text = false
    bg_color = "#1B202C"
    fg_color = "#8AB4F8"
    border_color = "#1B202C"
}

+ label {
    id = "__timeout__"
    left = 0
    width = 100%
    top = 80%
    align = "center"
    font = "W737Sub22"
    color = "#6E778A"
    text = "Starting in %d s..."
}
THEME

echo "=== [3/5] Updating /boot/efi/EFI/BOOT/grub.cfg (preserving Windows dual-boot + fallback) ==="
ROOT_UUID_FALLBACK="$(findmnt -no UUID / 2>/dev/null || true)"
python3 - "${ROOT_UUID_FALLBACK}" << 'GRUBPATCH'
from pathlib import Path
import re
import sys

grub_cfg = Path("/boot/efi/EFI/BOOT/grub.cfg")
bak = Path("/boot/efi/EFI/BOOT/grub.cfg.pre-theme.bak")
fallback_uuid = sys.argv[1].strip() if len(sys.argv) > 1 else ""

src = grub_cfg.read_text(encoding="utf-8") if grub_cfg.is_file() else ""
if grub_cfg.is_file() and not bak.exists():
    bak.write_text(src, encoding="utf-8", newline="\n")
    print(f"Backed up original grub.cfg -> {bak}")

m = re.search(r"root=UUID=([A-Za-z0-9-]+)", src)
root_uuid = m.group(1) if m else fallback_uuid
if not root_uuid:
    raise RuntimeError("Could not determine root filesystem UUID for grub.cfg")

new_cfg = f"""insmod part_gpt
insmod fat
insmod efi_gop
insmod fdt
insmod linux
insmod chain
insmod search_fs_file
insmod loadenv

set pager=1
set timeout=3
set default=0

search --no-floppy --file --set=root /w737-android-ufs.marker
if [ -s ($root)/EFI/BOOT/grubenv ]; then
    load_env -f ($root)/EFI/BOOT/grubenv
    if [ -n "${{next_entry}}" ]; then
        set default="${{next_entry}}"
        set next_entry=
        save_env -f ($root)/EFI/BOOT/grubenv next_entry
    fi
fi

if loadfont ($root)/EFI/BOOT/themes/w737/w737-item-34.pf2; then
    loadfont ($root)/EFI/BOOT/themes/w737/w737-sub-22.pf2
    insmod all_video
    insmod gfxterm
    insmod png
    insmod gfxmenu
    set gfxmode=2160x1440,auto
    set gfxpayload=keep
    terminal_output gfxterm
    set theme=($root)/EFI/BOOT/themes/w737/theme.txt
else
    terminal_output console
fi

menuentry "Android 13" --class android {{
    linux /w737-boot/vmlinuz root=UUID={root_uuid} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto mem_sleep_default=s2idle gb2entry=display systemd.mask=gb2-touch-power.service quiet loglevel=0 systemd.show_status=false rd.systemd.show_status=false logo.nologo vt.global_cursor_default=0 console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/w737-hotplug.dtb
}}

menuentry "Android 13 (Safe Mode)" --class safe {{
    linux /w737-boot/vmlinuz root=UUID={root_uuid} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc mem_sleep_default=s2idle loglevel=7 ignore_loglevel systemd.debug-shell=1 gb2kmsg console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/w737-stock119.dtb
}}

menuentry "Windows 11" --class windows {{
    insmod part_gpt
    insmod fat
    insmod chain
    search --no-floppy --file --set=root /EFI/Microsoft/Boot/bootmgfw.efi
    chainloader /EFI/Microsoft/Boot/bootmgfw.efi
}}

menuentry "Windows 11 (UEFI Direct)" --class windows {{
    exit
}}
"""

grub_cfg.write_text(new_cfg, encoding="utf-8", newline="\n")
print(f"Updated {grub_cfg} (root=UUID={root_uuid})")

boot_grub_cfg = Path("/boot/grub/grub.cfg")
if boot_grub_cfg.parent.is_dir():
    boot_grub_cfg.write_text(new_cfg, encoding="utf-8", newline="\n")
    print(f"Synced {boot_grub_cfg}")
GRUBPATCH

echo "=== [4/5] Silencing tty1 & installing early framebuffer boot splash ==="
touch /home/tablet/.hushlogin
chown tablet:tablet /home/tablet/.hushlogin

mkdir -p /etc/systemd/system/getty@tty1.service.d
cat << 'AUTOLOGIN' > /etc/systemd/system/getty@tty1.service.d/autologin.conf
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin tablet --noclear --noissue --skip-login %I $TERM
AUTOLOGIN

cat << 'PROFILE' > /home/tablet/.bash_profile
if [ -f "$HOME/.bashrc" ]; then
  . "$HOME/.bashrc"
fi
if [ "$(tty 2>/dev/null || true)" = "/dev/tty1" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
  exec /usr/local/bin/w737-android-kiosk >"${XDG_RUNTIME_DIR:-/tmp}/w737-kiosk.log" 2>&1
fi
PROFILE
chown tablet:tablet /home/tablet/.bash_profile

cat << 'FBSPLASH' > /usr/local/sbin/w737-fb-splash
#!/usr/bin/env python3
"""Blit Galaxy Book2 AMOLED splash directly onto /dev/fb0 early during boot."""
from pathlib import Path
from PIL import Image


def main() -> None:
    fb_dev = Path("/dev/fb0")
    fb_sys = Path("/sys/class/graphics/fb0")
    splash_path = Path("/usr/share/w737-boot/splash.png")
    if not fb_dev.exists() or not fb_sys.is_dir() or not splash_path.is_file():
        return

    try:
        tty1 = Path("/dev/tty1")
        if tty1.exists():
            tty1.write_text("\x1b[?25l\x1b[2J\x1b[H", encoding="utf-8")
    except OSError:
        pass

    try:
        w_s, h_s = (fb_sys / "virtual_size").read_text().strip().split(",", 1)
        w, h = int(w_s), int(h_s)
        bpp = int((fb_sys / "bits_per_pixel").read_text().strip())
        stride = int((fb_sys / "stride").read_text().strip())
    except (OSError, ValueError):
        return

    if bpp != 32 or w <= 0 or h <= 0 or stride < w * 4:
        return

    img = Image.open(splash_path).convert("RGB")
    if img.size != (w, h):
        img = img.resize((w, h), Image.Resampling.LANCZOS)
    raw = img.tobytes("raw", "BGRX")
    row_bytes = w * 4

    try:
        with fb_dev.open("wb") as fb:
            if stride == row_bytes:
                fb.write(raw)
            else:
                pad = b"\x00" * (stride - row_bytes)
                rows = [raw[y * row_bytes:(y + 1) * row_bytes] + pad for y in range(h)]
                fb.write(b"".join(rows))
    except OSError:
        pass


if __name__ == "__main__":
    main()
FBSPLASH
chmod +x /usr/local/sbin/w737-fb-splash

cat << 'FBSPLASHSVC' > /etc/systemd/system/w737-boot-splash.service
[Unit]
Description=W737 Early Framebuffer Boot Splash
DefaultDependencies=no
After=systemd-udevd.service
Before=getty@tty1.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/w737-fb-splash
RemainAfterExit=yes

[Install]
WantedBy=sysinit.target
FBSPLASHSVC

echo "=== [5/5] Installing smooth pure-GTK3 AMOLED Wayland animated boot splash ==="
cat << 'WLSPLASH' > /usr/local/bin/w737-boot-splash-ui
#!/usr/bin/env python3
"""Fullscreen pure-GTK3 AMOLED Galaxy Book2 + Android boot splash inside Cage."""
import os
import signal

os.environ.setdefault("GDK_BACKEND", "wayland")

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gtk

SPLASH_PATH = "/usr/share/w737-boot/splash.png"

CSS = b"""
window, overlay, box, image {
    background-color: #000000;
    background-image: none;
}
progressbar trough {
    background-color: #1a202e;
    border-radius: 4px;
    border: none;
    min-height: 6px;
}
progressbar progress {
    background-color: #8ab4f8;
    border-radius: 4px;
    border: none;
    min-height: 6px;
}
"""


class BootSplashWindow(Gtk.Window):
    def __init__(self) -> None:
        super().__init__(type=Gtk.WindowType.TOPLEVEL)
        self.set_decorated(False)
        self.fullscreen()

        css = Gtk.CssProvider()
        css.load_from_data(CSS)
        screen = Gdk.Screen.get_default()
        if screen is not None:
            Gtk.StyleContext.add_provider_for_screen(
                screen, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )

        w, h = 2160, 1440
        display = Gdk.Display.get_default()
        if display is not None:
            mon = display.get_monitor(0)
            if mon is not None:
                geom = mon.get_geometry()
                if geom.width > 0 and geom.height > 0:
                    w, h = geom.width, geom.height

        overlay = Gtk.Overlay()
        self.add(overlay)

        img = Gtk.Image()
        if os.path.isfile(SPLASH_PATH):
            try:
                pb = GdkPixbuf.Pixbuf.new_from_file_at_scale(SPLASH_PATH, w, h, True)
                img.set_from_pixbuf(pb)
            except Exception:
                pass
        overlay.add(img)

        self.progress = Gtk.ProgressBar()
        self.progress.set_size_request(280, 6)
        self.progress.set_halign(Gtk.Align.CENTER)
        self.progress.set_valign(Gtk.Align.CENTER)
        self.progress.set_margin_top(160)
        self.progress.set_pulse_step(0.03)
        overlay.add_overlay(self.progress)

        self.connect("realize", self.on_realize)
        self.connect("destroy", Gtk.main_quit)

        GLib.timeout_add(33, self.on_tick)

    def on_realize(self, _widget: Gtk.Widget) -> None:
        win = self.get_window()
        if win is not None:
            display = win.get_display()
            win.set_cursor(Gdk.Cursor.new_from_name(display, "none"))

    def on_tick(self) -> bool:
        self.progress.pulse()
        return True


def main() -> None:
    signal.signal(signal.SIGTERM, lambda *_: Gtk.main_quit())
    signal.signal(signal.SIGINT, lambda *_: Gtk.main_quit())
    GLib.unix_signal_add(GLib.PRIORITY_HIGH, signal.SIGTERM, lambda *_: (Gtk.main_quit(), False)[1])
    GLib.unix_signal_add(GLib.PRIORITY_HIGH, signal.SIGINT, lambda *_: (Gtk.main_quit(), False)[1])
    win = BootSplashWindow()
    win.show_all()
    Gtk.main()


if __name__ == "__main__":
    main()
WLSPLASH
chmod +x /usr/local/bin/w737-boot-splash-ui

cat << 'KIOSK' > /usr/local/bin/w737-android-kiosk
#!/usr/bin/env bash
set -u

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export XDG_CURRENT_DESKTOP="cage"
export WLR_LIBINPUT_NO_DEVICES=1

for _ in $(seq 1 60); do
  if [[ -f /run/w737-fw-just-synced ]]; then
    sleep 2
    continue
  fi
  if [[ -f /var/lib/w737-fw.done && -f /var/lib/waydroid/waydroid.cfg ]]; then
    break
  fi
  sleep 1
done

sudo /usr/local/sbin/w737-waydroid-init || true
systemctl --user start pipewire.socket pipewire-pulse.socket wireplumber.service >/dev/null 2>&1 || true

while true; do
  if [[ -f /run/w737-fw-just-synced ]]; then
    sleep 5
    continue
  fi
  sudo systemctl start waydroid-container.service >/dev/null 2>&1 || true
  cage -s -- /usr/local/bin/w737-waydroid-launch >"${XDG_RUNTIME_DIR:-/tmp}/w737-cage.log" 2>&1 || true
  sleep 3
done
KIOSK
chmod +x /usr/local/bin/w737-android-kiosk

cat << 'WDLAUNCH' > /usr/local/bin/w737-waydroid-launch
#!/usr/bin/env bash
set -u

RT_DIR="${XDG_RUNTIME_DIR:-/tmp}"
SESS_LOG="${RT_DIR}/waydroid-session.log"
TOOLS_LOG="${RT_DIR}/waydroid-tools.log"

waydroid -l "${TOOLS_LOG}" session stop >/dev/null 2>&1 || true

SPLASH_PID=""
if [[ -x /usr/local/bin/w737-boot-splash-ui ]]; then
  /usr/local/bin/w737-boot-splash-ui >/dev/null 2>&1 &
  SPLASH_PID=$!
fi
cleanup_splash() {
  if [[ -n "${SPLASH_PID}" ]]; then
    kill "${SPLASH_PID}" >/dev/null 2>&1 || true
    SPLASH_PID=""
  fi
}
trap cleanup_splash EXIT

PYTHONUNBUFFERED=1 waydroid -l "${TOOLS_LOG}" session start >"${SESS_LOG}" 2>&1 &
SESS_PID=$!

for _ in $(seq 1 90); do
  if ! kill -0 "${SESS_PID}" 2>/dev/null; then
    break
  fi
  if [[ "$(waydroid -l "${TOOLS_LOG}" prop get sys.boot_completed 2>/dev/null | tr -d '\r\n')" == "1" ]]; then
    break
  fi
  sleep 1
done

if kill -0 "${SESS_PID}" 2>/dev/null; then
  waydroid -l "${TOOLS_LOG}" show-full-ui >/dev/null 2>&1 || true
  for _ in $(seq 1 16); do
    if [[ "$(waydroid -l "${TOOLS_LOG}" prop get waydroid.open_windows 2>/dev/null | tr -d '\r\n')" =~ ^[1-9] ]]; then
      break
    fi
    sleep 0.5
  done
  sleep 0.5
  cleanup_splash
  wait "${SESS_PID}" || true
fi
WDLAUNCH
chmod +x /usr/local/bin/w737-waydroid-launch

systemctl daemon-reload
systemctl enable w737-boot-splash.service

echo ""
echo "Polished HiDPI GRUB theme + Galaxy Book2 boot splash installed!"
echo "Reboot to see the new GRUB menu & Samsung Galaxy Tab-style boot animation."

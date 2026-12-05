#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/5] Keeping YouTube PiP & background apps alive (Sleep/LMK/SurfaceFlinger/zram) ==="
mkdir -p /etc/systemd /etc/sysctl.d

cat << 'ZRAMCONF' > /etc/systemd/zram-generator.conf
[zram0]
zram-size = ram / 2
compression-algorithm = lz4
ZRAMCONF

cat << 'VMCONF' > /etc/sysctl.d/99-w737-vm.conf
vm.swappiness = 45
vm.vfs_cache_pressure = 80
vm.page-cluster = 0
VMCONF
sysctl -p /etc/sysctl.d/99-w737-vm.conf >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl start dev-zram0.swap 2>/dev/null || true

python3 - << 'PROPPATCH'
from pathlib import Path
import re

BOOST_PROPS = {
    "persist.sys.fflag.override.settings_enable_monitor_phantom_procs": "false",
    "persist.debug.input.force_enable_stylus_pointer_icon": "true",
}
REMOVE_PROPS = {
    "ro.lmk.use_psi",
    "ro.lmk.kill_heaviest_task",
    "ro.lmk.swap_free_low_percentage",
    "ro.lmk.critical_upgrade",
    "ro.surface_flinger.use_content_detection_for_refresh_rate",
    "ro.surface_flinger.enable_frame_rate_override",
    "debug.sf.latch_unsignaled",
    "debug.sf.enable_hwc_vds",
}

prop_path = Path("/var/lib/waydroid/waydroid_base.prop")
if prop_path.is_file():
    lines = prop_path.read_text(encoding="utf-8").splitlines()
    seen: set[str] = set()
    out: list[str] = []
    changed = False
    for line in lines:
        s = line.strip()
        if "=" in s and not s.startswith("#"):
            k, _v = s.split("=", 1)
            k = k.strip()
            if k in REMOVE_PROPS:
                changed = True
                continue
            if k in BOOST_PROPS:
                target = f"{k}={BOOST_PROPS[k]}"
                if line != target:
                    changed = True
                out.append(target)
                seen.add(k)
                continue
        out.append(line)
    for k, v in BOOST_PROPS.items():
        if k not in seen:
            out.append(f"{k}={v}")
            changed = True
    if changed:
        prop_path.write_text("\n".join(out) + "\n", encoding="utf-8", newline="\n")
        print(f"Updated {prop_path} with lean S-Pen/PiP properties")

init_path = Path("/usr/local/sbin/w737-waydroid-init")
if init_path.is_file():
    src = init_path.read_text(encoding="utf-8")
    m = re.search(r"(desired\s*=\s*\{)(.*?)(\n[ \t]*\})", src, flags=re.S)
    if m:
        body = m.group(2)
        indent = re.search(r'\n([ \t]+)"', body)
        pad = indent.group(1) if indent else "    "
        new_body = body
        for rk in REMOVE_PROPS:
            new_body = re.sub(
                rf'[ \t]*"{re.escape(rk)}"\s*:\s*"[^"]*",?\r?\n?',
                "",
                new_body,
            )
        for k, v in BOOST_PROPS.items():
            if f'"{k}":' in new_body:
                new_body = re.sub(
                    rf'("{re.escape(k)}"\s*:\s*)"[^"]*"',
                    rf'\1"{v}"',
                    new_body,
                    count=1,
                )
            else:
                if not new_body.endswith("\n"):
                    new_body += "\n"
                new_body += f'{pad}"{k}": "{v}",\n'
        if new_body != body:
            init_path.write_text(src[:m.start(2)] + new_body + src[m.end(2):], encoding="utf-8", newline="\n")
            print(f"Updated {init_path} desired property map")
PROPPATCH

python3 - << 'CODECPATCH'
import os
from pathlib import Path
import re
import xml.etree.ElementTree as ET

src_candidates = [
    Path("/var/lib/waydroid/rootfs/vendor/etc/media_codecs_google_video.xml"),
    Path("/var/lib/waydroid/overlay/vendor/etc/media_codecs_google_video.xml"),
]
src_path = next((p for p in src_candidates if p.is_file()), None)
dst_path = Path("/var/lib/waydroid/overlay/vendor/etc/media_codecs_google_video.xml")


def _patch_codec(xml_text: str, codec_name: str, rules: list[tuple[str, str]]) -> str:
    pattern = re.compile(
        rf'(<MediaCodec\b[^>]*name="{re.escape(codec_name)}"[^>]*>.*?</MediaCodec>)',
        flags=re.S,
    )

    def _repl(m: re.Match[str]) -> str:
        blk = m.group(1)
        for old_pat, new_str in rules:
            blk = re.sub(old_pat, new_str, blk, count=1)
        return blk

    return pattern.sub(_repl, xml_text, count=1)


if src_path is not None:
    raw_xml = src_path.read_text(encoding="utf-8")
    updated = _patch_codec(
        raw_xml,
        "OMX.google.vp9.decoder",
        [
            (r'<Limit\s+name="size"\s+min="2x2"\s+max="2048x2048"\s*/>', '<Limit name="size" min="2x2" max="4096x2160" />'),
            (r'<Limit\s+name="block-count"\s+range="1-16384"\s*/>', '<Limit name="block-count" range="1-32768" />'),
            (r'<Limit\s+name="blocks-per-second"\s+range="1-500000"\s*/>', '<Limit name="blocks-per-second" range="1-1966080" />'),
        ],
    )
    ET.fromstring(updated)
    if not dst_path.is_file() or dst_path.read_text(encoding="utf-8") != updated:
        dst_path.parent.mkdir(parents=True, exist_ok=True)
        dst_path.write_text(updated, encoding="utf-8", newline="\n")
        os.chmod(dst_path, 0o644)
        print(f"Updated {dst_path} to prefer OMX.google.vp9.decoder for 1080p60/1440p")
CODECPATCH

if [[ -f /usr/local/sbin/w737-battery-sync ]]; then
  python3 - << 'BATSYNCPATCH'
from pathlib import Path
import re

p = Path("/usr/local/sbin/w737-battery-sync")
src = p.read_text(encoding="utf-8")

new_cmd_block = (
    '                    "wm set-ignore-orientation-request true; "\n'
    '                    "settings put global force_resizable_activities 1; "\n'
    '                    "settings put global enable_non_resizable_multi_window 1; "\n'
    '                    "settings put global enable_freeform_support 0; "\n'
    '                    "settings put secure accessibility_display_magnification_enabled 0; "\n'
    '                    "settings put secure accessibility_display_magnification_navbar_enabled 0; "\n'
    '                    "settings put secure stylus_handwriting_enabled 1; "\n'
    '                    "settings put secure stylus_pointer_icon_enabled 1; "\n'
    '                    "settings put secure show_ime_with_hard_keyboard 1; "\n'
    '                    "settings put system screen_off_timeout 1800000; "\n'
    '                    "settings put global stay_on_while_plugged_in 3; "\n'
    '                    "device_config put activity_manager max_phantom_processes 64; "\n'
    '                    "settings put global window_animation_scale 0.85; "\n'
    '                    "settings put global transition_animation_scale 0.85; "\n'
    '                    "settings put global animator_duration_scale 0.85; "\n'
    '                    "for pkg in com.google.android.youtube app.revanced.android.youtube "\n'
    '                    "com.google.android.apps.youtube.music com.spotify.music "\n'
    '                    "app.lawnchair app.lawnchair.lawnicons com.termux com.android.chrome; do "\n'
    '                    "dumpsys deviceidle whitelist +$pkg >/dev/null 2>&1; "\n'
    '                    "cmd appops set $pkg RUN_IN_BACKGROUND allow >/dev/null 2>&1; "\n'
    '                    "cmd appops set $pkg RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1; done",'
)

pattern = re.compile(
    r'([ \t]*"wm set-ignore-orientation-request true; "\n'
    r'.*?"(?:settings put global enable_non_resizable_multi_window 1|settings put secure show_ime_with_hard_keyboard 1|cmd appops set \$pkg RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1; done)",)',
    flags=re.S,
)
m = pattern.search(src)
if not m:
    raise RuntimeError("BATSYNCPATCH could not locate global compat shell command")

updated = src[:m.start(1)] + new_cmd_block + src[m.end(1):]
updated = updated.replace(
    '                capture_output=True,\n                timeout=8,\n                check=False,',
    '                capture_output=True,\n                timeout=15,\n                check=False,',
    1,
)
new_wr_fn = (
    '_WAYDROID_PID_CACHE: list[int | None] = [None]\n\n\n'
    'def waydroid_running() -> bool:\n'
    '    pid = _WAYDROID_PID_CACHE[0]\n'
    '    if pid is not None:\n'
    '        try:\n'
    '            if Path(f"/proc/{pid}/comm").read_text(encoding="utf-8", errors="ignore").strip():\n'
    '                return True\n'
    '        except OSError:\n'
    '            pass\n'
    '        _WAYDROID_PID_CACHE[0] = None\n'
    '    try:\n'
    '        r = subprocess.run(\n'
    '            ["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-pH"],\n'
    '            capture_output=True,\n'
    '            text=True,\n'
    '            timeout=3,\n'
    '            check=False,\n'
    '        )\n'
    '        txt = r.stdout.strip()\n'
    '        if r.returncode == 0 and txt.isdigit() and int(txt) > 0:\n'
    '            _WAYDROID_PID_CACHE[0] = int(txt)\n'
    '            return True\n'
    '    except Exception:\n'
    '        pass\n'
    '    return False'
)

updated = re.sub(
    r"(?:_WAYDROID_PID_CACHE[^\n]*\n+)?def waydroid_running\(\) -> bool:.*?(?=\n\n\ndef sync_tablet_compat\()",
    new_wr_fn,
    updated,
    count=1,
    flags=re.S,
)
updated = re.sub(r"(core != last_core or \(now - last_sync_at\) >= )60\.0\b", r"\g<1>120.0", updated)
updated = re.sub(r"(if not global_done or \(now - last_compat_at\) >= )20\.0\b", r"\g<1>300.0", updated)
updated = re.sub(r"([ \t]*)time\.sleep\(10\.0\)", r"\g<1>time.sleep(30.0)", updated)

if updated != src:
    p.write_text(updated, encoding="utf-8", newline="\n")
    print("Patched w737-battery-sync with PiP keepalive, low-overhead PID check & 0.85x scale")
BATSYNCPATCH
fi

echo "=== [2/5] Eliminating 5s USB-C Hub delay (usbcore autosuspend=-1 & 100ms PD poll) ==="
mkdir -p /etc/modprobe.d /etc/udev/rules.d
cat << 'USBMOD' > /etc/modprobe.d/w737-usb-fast.conf
options usbcore autosuspend=-1
USBMOD

cat << 'USBUDEV' > /etc/udev/rules.d/99-w737-usb-power.rules
ACTION=="add", SUBSYSTEM=="usb", ATTR{power/control}="on"
USBUDEV

if [[ -w /sys/module/usbcore/parameters/autosuspend ]]; then
  echo -1 > /sys/module/usbcore/parameters/autosuspend 2>/dev/null || true
fi
for ctrl in /sys/bus/usb/devices/*/power/control; do
  [[ -w "$ctrl" ]] && echo on > "$ctrl" 2>/dev/null || true
done

python3 - << 'GRUBUSBPATCH'
from pathlib import Path
import re

grub_files = [Path("/boot/efi/EFI/BOOT/grub.cfg"), Path("/boot/grub/grub.cfg")]
for cfg in grub_files:
    if not cfg.is_file():
        continue
    src = cfg.read_text(encoding="utf-8")
    out: list[str] = []
    changed = False
    for line in src.splitlines(keepends=True):
        s = line.lstrip()
        if s.startswith(("linux ", "linux\t")) and not any(tok in s for tok in ("rescue", "recovery", "single")):
            if "usbcore.autosuspend=-1" not in s:
                line = re.sub(r"usbcore\.autosuspend=\S+", "", line).rstrip("\r\n")
                line = re.sub(r"[ \t]+$", "", line) + " usbcore.autosuspend=-1\n"
                changed = True
        out.append(line)
    if changed:
        cfg.write_text("".join(out), encoding="utf-8", newline="\n")
        print(f"Added usbcore.autosuspend=-1 to {cfg}")
GRUBUSBPATCH

USBC_SRC="/usr/src/gb2-power-1.0/usbc/gb2_usbc.c"
if [[ -f "${USBC_SRC}" ]]; then
  USBC_CHANGED="$(python3 - << 'USBCPAST'
from pathlib import Path
import re

p = Path("/usr/src/gb2-power-1.0/usbc/gb2_usbc.c")
src = p.read_text(encoding="utf-8")
updated = re.sub(r"(#define\s+GB2_POLL_MS\s+)\d+", r"\g<1>100", src, count=1)
updated = re.sub(r"(\+\+s->pd_retry\s*>=\s*)\d+\b", r"\g<1>5", updated, count=1)
if updated != src:
    p.write_text(updated, encoding="utf-8", newline="\n")
    print("1")
else:
    print("0")
USBCPAST
)"
  if [[ "${USBC_CHANGED}" == "1" ]] && command -v dkms >/dev/null 2>&1; then
    KVER="$(uname -r)"
    echo "Rebuilding gb2-power DKMS with 100ms PD poll (500ms retry ceiling)..."
    dkms remove -m gb2-power -v 1.0 --all || true
    dkms add -m gb2-power -v 1.0
    dkms install -m gb2-power -v 1.0 -k "${KVER}" --force
    depmod -a "${KVER}"
    TMPDIR=/tmp update-initramfs -u -k "${KVER}"
    if [[ -x /etc/initramfs/post-update.d/99-w737-esp-sync ]]; then
      /etc/initramfs/post-update.d/99-w737-esp-sync
    fi
  fi
fi

if [[ -f /usr/local/sbin/w737-button-daemon ]]; then
  python3 - << 'BTNFASPATCH'
from pathlib import Path
import re

p = Path("/usr/local/sbin/w737-button-daemon")
src = p.read_text(encoding="utf-8")
updated = re.sub(r"(rescan_at\s*=\s*time\.monotonic\(\)\s*\+\s*)15\.0\b", r"\g<1>2.0", src)

new_sync_fn = (
    'def sync_touch_lock(locked: bool, grabbed: dict[str, InputDevice]) -> None:\n'
    '    if not locked:\n'
    '        for path in list(grabbed.keys()):\n'
    '            dev = grabbed.pop(path)\n'
    '            try:\n'
    '                dev.ungrab()\n'
    '            except OSError:\n'
    '                pass\n'
    '            try:\n'
    '                dev.close()\n'
    '            except OSError:\n'
    '                pass\n'
    '        return\n\n'
    '    for path in list(grabbed.keys()):\n'
    '        if not Path(path).exists():\n'
    '            dev = grabbed.pop(path)\n'
    '            try:\n'
    '                dev.close()\n'
    '            except OSError:\n'
    '                pass\n\n'
    '    all_devs: list[InputDevice] = []\n'
    '    has_proxy = any(d.name == "W737 Touch Proxy" for d in grabbed.values())\n'
    '    for path in list_devices():\n'
    '        if path in grabbed:\n'
    '            continue\n'
    '        try:\n'
    '            dev = InputDevice(path)\n'
    '            if dev.name == "W737 Touch Proxy":\n'
    '                has_proxy = True\n'
    '            all_devs.append(dev)\n'
    '        except OSError:\n'
    '            continue\n\n'
    '    for dev in all_devs:\n'
    '        path = dev.path\n'
    '        try:\n'
    '            caps = dev.capabilities()\n'
    '            keys = set(caps.get(ecodes.EV_KEY, []))\n'
    '            abs_codes = {c for c, _ in caps.get(ecodes.EV_ABS, [])}\n'
    '            if has_proxy:\n'
    '                is_touch = dev.name in ("W737 Touch Proxy", "W737 S Pen Stylus", "W737 S Pen Touch", "W737 S Pen")\n'
    '            else:\n'
    '                is_touch = (\n'
    '                    ecodes.KEY_POWER not in keys\n'
    '                    and (\n'
    '                        (ecodes.BTN_TOUCH in keys and ecodes.ABS_MT_POSITION_X in abs_codes)\n'
    '                        or dev.name in ("W737 S Pen Touch", "W737 S Pen")\n'
    '                    )\n'
    '                )\n'
    '            if is_touch:\n'
    '                dev.grab()\n'
    '                grabbed[path] = dev\n'
    '            else:\n'
    '                dev.close()\n'
    '        except OSError:\n'
    '            try:\n'
    '                dev.close()\n'
    '            except OSError:\n'
    '                pass\n\n\n'
)

if 'dev.name == "W737 Touch Proxy"' not in updated and "def sync_touch_lock(" in updated:
    updated = re.sub(
        r"def sync_touch_lock\(.*?(?=\ndef open_key_devices\()",
        new_sync_fn,
        updated,
        count=1,
        flags=re.S,
    )

if updated != src:
    p.write_text(updated, encoding="utf-8", newline="\n")
    print("Patched w737-button-daemon (2.0s rescan + W737 Touch Proxy lock priority)")
BTNFASPATCH
  systemctl restart w737-button-daemon.service 2>/dev/null || true
fi

echo "=== [3/5] Tuning CPU/GPU responsiveness & 0.85x smooth animations ==="
cat << 'PERFTUNE' > /usr/local/sbin/w737-perf-tune
#!/usr/bin/env python3
"""Responsive SDM850 schedutil + Adreno devfreq tuning for Galaxy Book2 SM-W737."""
from pathlib import Path


def _write_text(p: Path, val: str) -> None:
    try:
        p.write_text(val + "\n", encoding="utf-8")
    except OSError:
        pass


def main() -> None:
    for gov in sorted(Path("/sys/devices/system/cpu").glob("cpu*/cpufreq/scaling_governor")):
        _write_text(gov, "schedutil")

    policy0 = Path("/sys/devices/system/cpu/cpufreq/policy0")
    if policy0.is_dir():
        max_f_p = policy0 / "scaling_max_freq"
        min_f_p = policy0 / "scaling_min_freq"
        try:
            max_f = int(max_f_p.read_text(encoding="utf-8").strip())
            if max_f >= 576000:
                _write_text(min_f_p, "576000")
        except (OSError, ValueError):
            pass

    for su_dir in sorted(Path("/sys/devices/system/cpu/cpufreq").glob("**/schedutil")):
        if not su_dir.is_dir():
            continue
        _write_text(su_dir / "up_rate_limit_us", "500")
        _write_text(su_dir / "down_rate_limit_us", "10000")

    for gpu_dir in sorted(Path("/sys/class/devfreq").glob("*5000000*")):
        if not gpu_dir.is_dir():
            continue
        _write_text(gpu_dir / "polling_interval", "20")


if __name__ == "__main__":
    main()
PERFTUNE
chmod +x /usr/local/sbin/w737-perf-tune

cat << 'PERFTUNESVC' > /etc/systemd/system/w737-perf-tune.service
[Unit]
Description=W737 SDM850 CPU schedutil & Adreno GPU Devfreq Responsiveness Tune
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/w737-perf-tune
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
PERFTUNESVC
systemctl daemon-reload
systemctl enable w737-perf-tune.service
/usr/local/sbin/w737-perf-tune || true

if waydroid status 2>/dev/null | grep -qi RUNNING; then
  waydroid shell -- sh -c '
    settings put system screen_off_timeout 1800000;
    settings put global stay_on_while_plugged_in 3;
    settings put global enable_freeform_support 0;
    settings put secure accessibility_display_magnification_enabled 0;
    settings put secure accessibility_display_magnification_navbar_enabled 0;
    settings put secure stylus_handwriting_enabled 1;
    settings put secure stylus_pointer_icon_enabled 1;
    device_config put activity_manager max_phantom_processes 64;
    settings put global window_animation_scale 0.85;
    settings put global transition_animation_scale 0.85;
    settings put global animator_duration_scale 0.85;
    for pkg in com.google.android.youtube app.revanced.android.youtube com.google.android.apps.youtube.music com.spotify.music app.lawnchair app.lawnchair.lawnicons com.termux com.android.chrome; do
      dumpsys deviceidle whitelist +$pkg >/dev/null 2>&1 || true;
      cmd appops set $pkg RUN_IN_BACKGROUND allow >/dev/null 2>&1 || true;
      cmd appops set $pkg RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1 || true;
    done
  ' >/dev/null 2>&1 || true
fi

echo "=== [4/5] Installing True S-Pen (SOURCE_STYLUS + 4096 Pressure + Eraser) & Hardware Palm Rejection ==="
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
systemctl enable w737-spen-bridge.service
systemctl restart w737-spen-bridge.service || true

echo "=== [5/5] Reloading services ==="
systemctl daemon-reload
systemctl restart w737-battery-sync.service 2>/dev/null || true
if systemctl is-enabled --quiet w737-device-control.service 2>/dev/null; then
  systemctl restart w737-device-control.service 2>/dev/null || true
fi

echo ""
echo "w737-system-boost + True S-Pen Palm Rejection complete!"
echo "Run 'sudo reboot' to load the new USB-C + SurfaceFlinger/LMK + S-Pen hover tuning."

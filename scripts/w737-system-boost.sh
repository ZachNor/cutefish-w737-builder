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
zram-size = ram
compression-algorithm = lz4
ZRAMCONF

cat << 'VMCONF' > /etc/sysctl.d/99-w737-vm.conf
vm.swappiness = 100
vm.vfs_cache_pressure = 50
vm.page-cluster = 0
VMCONF
sysctl -p /etc/sysctl.d/99-w737-vm.conf >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl restart systemd-zram-setup@zram0.service 2>/dev/null || true

python3 - << 'PROPPATCH'
from pathlib import Path
import re

BOOST_PROPS = {
    "ro.lmk.use_psi": "true",
    "ro.lmk.kill_heaviest_task": "false",
    "ro.lmk.swap_free_low_percentage": "10",
    "ro.lmk.critical_upgrade": "true",
    "ro.surface_flinger.use_content_detection_for_refresh_rate": "false",
    "ro.surface_flinger.enable_frame_rate_override": "false",
    "debug.sf.latch_unsignaled": "1",
    "debug.sf.enable_hwc_vds": "1",
    "persist.sys.fflag.override.settings_enable_monitor_phantom_procs": "false",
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
        print(f"Updated {prop_path} with LMK + SurfaceFlinger boost properties")

init_path = Path("/usr/local/sbin/w737-waydroid-init")
if init_path.is_file():
    src = init_path.read_text(encoding="utf-8")
    m = re.search(r"(desired\s*=\s*\{)(.*?)(\n[ \t]*\})", src, flags=re.S)
    if m:
        body = m.group(2)
        indent = re.search(r'\n([ \t]+)"', body)
        pad = indent.group(1) if indent else "    "
        new_body = body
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
    r'.*?"(?:settings put global enable_non_resizable_multi_window 1|cmd appops set \$pkg RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1; done)",)',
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
if updated != src:
    p.write_text(updated, encoding="utf-8", newline="\n")
    print("Patched w737-battery-sync with PiP keepalive, 30m screen timeout, whitelist & 0.85x scale")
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
if updated != src:
    p.write_text(updated, encoding="utf-8", newline="\n")
    print("Patched w737-button-daemon input rescan interval 15.0s -> 2.0s")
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

echo "=== [4/5] Reloading services ==="
systemctl daemon-reload
systemctl restart w737-battery-sync.service 2>/dev/null || true
if systemctl is-enabled --quiet w737-device-control.service 2>/dev/null; then
  systemctl restart w737-device-control.service 2>/dev/null || true
fi

echo "=== [5/5] Egis ET510 (TrustZone) Fingerprint Hardware Readiness Probe ==="
echo "kernel: $(uname -r)"
echo "dev_nodes: $(ls -la /dev/qseecom /dev/ion 2>/dev/null | tr '\n' ' ' || echo none)"
echo "kallsyms_qseecom: $(grep -E 'qcom_scm_qseecom|qseecom' /proc/kallsyms 2>/dev/null | head -n 5 | tr '\n' ';' || echo unavailable)"
echo "dt_nodes: $(find /sys/firmware/devicetree/base -iname '*fp*' -o -iname '*finger*' -o -iname '*egis*' -o -iname '*qsee*' 2>/dev/null | head -n 10 | tr '\n' ' ' || echo none)"
echo "dkms: $(dkms status 2>/dev/null | tr '\n' ';' || echo none)"
echo "lsmod_sec: $(lsmod 2>/dev/null | grep -iE 'qsee|egis|fp|tz|scm' | tr '\n' ';' || echo none)"
echo "kheaders: $(test -d /lib/modules/$(uname -r)/build && echo present || echo missing)"

echo ""
echo "w737-system-boost complete!"
echo "Paste section [5/5] output in chat, then run 'sudo reboot' to load the new USB-C + SurfaceFlinger/LMK tuning."

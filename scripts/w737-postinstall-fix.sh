#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run this script as root (e.g. curl ... | sudo bash)." >&2
  exit 1
fi

GB2_HW_URL="${GB2_HW_URL:-https://github.com/user-attachments/files/35511631/gb2-hw_1.1.9%2Bvaladis6_arm64.zip}"
GB2_HW_SHA256="${GB2_HW_SHA256:-63eaec29192d5880446e2741a838dd3885d7bf959e1b6c89126e9d69fc425b66}"
KVER="$(uname -r)"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== [1/6] Installing python3-evdev, alsa-utils, and systemd-timesyncd ==="
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends python3-evdev alsa-utils systemd-timesyncd
systemctl enable --now systemd-timesyncd.service || true

echo "=== [2/6] Restoring matched gb2-hw 1.1.9 USB-C & charger sources ==="
curl -fsSL --retry 3 -o "${TMP_DIR}/gb2-hw.zip" "${GB2_HW_URL}"
echo "${GB2_HW_SHA256}  ${TMP_DIR}/gb2-hw.zip" | sha256sum -c -

mkdir -p "${TMP_DIR}/unzip" "${TMP_DIR}/extract"
unzip -o "${TMP_DIR}/gb2-hw.zip" -d "${TMP_DIR}/unzip"
GB2_DEB="$(find "${TMP_DIR}/unzip" -name "*.deb" | head -n 1)"
if [[ -z "${GB2_DEB}" ]]; then
  echo "ERROR: No .deb found inside gb2-hw.zip" >&2
  exit 1
fi

dpkg-deb --fsys-tarfile "${GB2_DEB}" | tar -x -C "${TMP_DIR}/extract" \
  ./usr/src/gb2-power-1.0/usbc/gb2_usbc.c \
  ./usr/src/gb2-power-1.0/charger/gb2-charger.c

cp -f "${TMP_DIR}/extract/usr/src/gb2-power-1.0/usbc/gb2_usbc.c" /usr/src/gb2-power-1.0/usbc/gb2_usbc.c
cp -f "${TMP_DIR}/extract/usr/src/gb2-power-1.0/charger/gb2-charger.c" /usr/src/gb2-power-1.0/charger/gb2-charger.c

python3 - << 'PYPATCH'
from pathlib import Path

path = Path("/usr/src/gb2-power-1.0/charger/gb2-charger.c")
text = path.read_text(encoding="utf-8")

target = """\tif (req_mv < 0 || req_ma < 0) {
\t\tchg->reason = "battery charge request unreadable";
\t\treturn 0;
\t}
\tif (req_mv < chg->charge_mv) {"""

replacement = """\tif (req_mv < 0 || req_ma < 0) {
\t\tchg->reason = "battery charge request unreadable";
\t\treturn 0;
\t}
\tif (req_mv == 0 && req_ma == 0) {
\t\t/* SM-W737 SDI gauge reports 0/0 in Linux: fall back to firmware charge_mv and charge_ma */
\t\tchg->reason = "no pack request, using charger defaults";
\t\treturn min((int)charge_ma, GB2_CHG_MAX_MA);
\t}
\tif (req_mv < chg->charge_mv) {"""

if "no pack request, using charger defaults" in text:
    print(f"Already patched: {path}")
elif target not in text:
    raise RuntimeError(f"Expected anchor not found in {path}")
else:
    path.write_text(text.replace(target, replacement, 1), encoding="utf-8", newline="\n")
    print(f"Patched successfully: {path}")
PYPATCH

echo "=== [3/6] Rebuilding gb2-power DKMS & updating initramfs for ${KVER} ==="
dkms remove -m gb2-power -v 1.0 --all || true
dkms add -m gb2-power -v 1.0
dkms install -m gb2-power -v 1.0 -k "${KVER}" --force
depmod -a "${KVER}"
TMPDIR=/tmp update-initramfs -u -k "${KVER}"

mkdir -p /etc/kernel/postinst.d /etc/apt/apt.conf.d
if [[ -x /etc/initramfs/post-update.d/99-w737-esp-sync ]]; then
  /etc/initramfs/post-update.d/99-w737-esp-sync || true
  ln -sf /etc/initramfs/post-update.d/99-w737-esp-sync /etc/kernel/postinst.d/zz-w737-esp-sync
fi

cat << 'APTSYNC' > /etc/apt/apt.conf.d/99-w737-esp-sync
DPkg::Post-Invoke { "I=$(ls -1 /boot/initrd.img-* 2>/dev/null | sort -V | tail -n 1); V=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -n 1); if [ -n \"$I\" ] && [ \"$I\" -nt /boot/efi/w737-boot/initrd.img ] || [ -n \"$V\" ] && [ \"$V\" -nt /boot/efi/w737-boot/vmlinuz ]; then /etc/initramfs/post-update.d/99-w737-esp-sync; fi"; };
APTSYNC

echo "=== [4/6] Installing S Pen (W9013) cursor bridge service ==="
cat << 'SPEN' > /usr/local/sbin/w737-spen-bridge
#!/usr/bin/env python3
"""Bridge Wacom W9013 tablet events to an absolute uinput pointer for Cutefish."""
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
    while True:
        dev = find_stylus()
        if dev is None:
            time.sleep(2)
            continue

        ui: UInput | None = None
        try:
            abs_x = dev.absinfo(ecodes.ABS_X)
            abs_y = dev.absinfo(ecodes.ABS_Y)
            cap = {
                ecodes.EV_KEY: [ecodes.BTN_LEFT, ecodes.BTN_RIGHT, ecodes.BTN_MIDDLE],
                ecodes.EV_ABS: [
                    (ecodes.ABS_X, AbsInfo(0, abs_x.min, abs_x.max, 0, 0, abs_x.resolution)),
                    (ecodes.ABS_Y, AbsInfo(0, abs_y.min, abs_y.max, 0, 0, abs_y.resolution)),
                ],
            }
            ui = UInput(cap, name="W737 S Pen Pointer")
            for event in dev.read_loop():
                if event.type == ecodes.EV_ABS and event.code in (ecodes.ABS_X, ecodes.ABS_Y):
                    ui.write(ecodes.EV_ABS, event.code, event.value)
                elif event.type == ecodes.EV_KEY:
                    if event.code == ecodes.BTN_TOUCH:
                        ui.write(ecodes.EV_KEY, ecodes.BTN_LEFT, event.value)
                    elif event.code in (ecodes.BTN_STYLUS, ecodes.BTN_STYLUS2):
                        ui.write(ecodes.EV_KEY, ecodes.BTN_RIGHT, event.value)
                elif event.type == ecodes.EV_SYN and event.code == ecodes.SYN_REPORT:
                    ui.syn()
        except OSError:
            time.sleep(2)
        finally:
            if ui is not None:
                try:
                    ui.close()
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
Description=Bridge Wacom W9013 S Pen events to uinput pointer for Cutefish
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
systemctl enable --now w737-spen-bridge.service

echo "=== [5/6] Updating persistent ALSA UCM2 link helper ==="
cat << 'UCMLINK' > /usr/local/sbin/w737-ucm-link
#!/bin/sh
set -eu
UCM_DIR="/usr/share/alsa/ucm2/conf.d/sdm845"
TEMPLATE="$UCM_DIR/SAMSUNGELECTRONICSCO.LTD.-GalaxyBook2-2.1-SM_W737YZSBTEL.conf"
[ -f "$TEMPLATE" ] || exit 0
[ -r /proc/asound/cards ] || exit 0

lname="$(sed -n '2s/^[[:space:]]*//p' /proc/asound/cards | tr '/' '_')"
if [ -n "$lname" ] && [ ! -e "$UCM_DIR/$lname.conf" ]; then
  ln -s "$(basename "$TEMPLATE")" "$UCM_DIR/$lname.conf" || true
fi
UCMLINK
chmod +x /usr/local/sbin/w737-ucm-link
/usr/local/sbin/w737-ucm-link || true

echo "=== [6/6] Enabling quiet boot on GRUB Entry 1 ==="
if [[ -f /boot/efi/EFI/BOOT/grub.cfg ]]; then
  python3 - << 'GRUBQUIET'
from pathlib import Path

cfg_path = Path("/boot/efi/EFI/BOOT/grub.cfg")
lines = cfg_path.read_text(encoding="utf-8").splitlines(keepends=True)

in_first_entry = False
updated = False
out_lines = []

for line in lines:
    stripped = line.lstrip()
    if stripped.startswith("menuentry ") and not updated and not in_first_entry:
        in_first_entry = True
    elif in_first_entry and stripped.startswith("linux "):
        if " quiet" not in line and not stripped.startswith("linux quiet"):
            if " console=tty0" in line:
                line = line.replace(" console=tty0", " quiet loglevel=3 console=tty0", 1)
            else:
                line = line.rstrip("\r\n") + " quiet loglevel=3\n"
        updated = True
        in_first_entry = False
    out_lines.append(line)

cfg_path.write_text("".join(out_lines), encoding="utf-8", newline="\n")
print("Updated /boot/efi/EFI/BOOT/grub.cfg Entry 1 with quiet loglevel=3")
GRUBQUIET
  mkdir -p /boot/grub
  cp -f /boot/efi/EFI/BOOT/grub.cfg /boot/grub/grub.cfg
else
  echo "WARNING: /boot/efi/EFI/BOOT/grub.cfg not found; skipping quiet boot update." >&2
fi

echo ""
echo "=================================================================="
echo " W737 Post-Install Fix Complete!"
echo " - S Pen (hover + left-click + side-button right-click) is ACTIVE NOW."
echo " - Audio UCM2 link and systemd-timesyncd are persisted."
echo " - Reboot once ('sudo reboot') to activate USB-C hotplug,"
echo "   PD charging, and quiet boot."
echo "=================================================================="

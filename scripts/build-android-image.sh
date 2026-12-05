#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: build-android-image.sh must run as root." >&2
  exit 1
fi

ARCH="$(dpkg --print-architecture)"
if [[ "${ARCH}" != "arm64" ]]; then
  echo "ERROR: Native arm64 host/container required (found: ${ARCH})." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${OUT_DIR:-${REPO_DIR}/out}"
IMAGE_NAME="${IMAGE_NAME:-android13-w737-arm64}"
IMAGE_SIZE_MB="${IMAGE_SIZE_MB:-9216}"
ESP_FS="${ESP_FS:-fat32}"
INCLUDE_GAPPS="${INCLUDE_GAPPS:-true}"

GB2_HW_URL="${GB2_HW_URL:-https://github.com/user-attachments/files/35511631/gb2-hw_1.1.9%2Bvaladis6_arm64.zip}"
GB2_HW_SHA256="${GB2_HW_SHA256:-63eaec29192d5880446e2741a838dd3885d7bf959e1b6c89126e9d69fc425b66}"
GALAXYBOOK2_LINUX_SHA="${GALAXYBOOK2_LINUX_SHA:-9e2d524b402c71e507c53a270487f8328f6fdbf9}"

if [[ "${INCLUDE_GAPPS}" == "true" ]]; then
  WAYDROID_VARIANT="GAPPS"
else
  WAYDROID_VARIANT="VANILLA"
fi

if [[ "${IMAGE_SIZE_MB}" -lt 6144 ]]; then
  echo "ERROR: IMAGE_SIZE_MB must be >= 6144 (got ${IMAGE_SIZE_MB})." >&2
  exit 1
fi

if [[ "${ESP_FS}" != "fat16" && "${ESP_FS}" != "fat32" ]]; then
  echo "ERROR: ESP_FS must be fat16 or fat32 (got ${ESP_FS})." >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"
IMG="${OUT_DIR}/${IMAGE_NAME}.img"
ROOT_MNT="/mnt/w737-android-root"
DL_DIR="/tmp/w737-waydroid-dl"
LOOP_DEV=""
USED_KPARTX="0"

cleanup() {
  set +e
  rm -rf "${DL_DIR}" 2>/dev/null || true
  for d in run sys proc dev/pts dev; do
    if mountpoint -q "${ROOT_MNT}/${d}" 2>/dev/null; then
      umount -lf "${ROOT_MNT}/${d}" 2>/dev/null || true
    fi
  done
  if mountpoint -q "${ROOT_MNT}/boot/efi" 2>/dev/null; then
    umount -lf "${ROOT_MNT}/boot/efi" 2>/dev/null || true
  fi
  if mountpoint -q "${ROOT_MNT}" 2>/dev/null; then
    umount -lf "${ROOT_MNT}" 2>/dev/null || true
  fi
  if [[ "${USED_KPARTX}" == "1" && -n "${LOOP_DEV}" ]]; then
    kpartx -d "${LOOP_DEV}" 2>/dev/null || true
  fi
  if [[ -n "${LOOP_DEV}" ]]; then
    losetup -d "${LOOP_DEV}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

rm -f "${IMG}" "${IMG}.xz" "${IMG}.xz.sha256" "${OUT_DIR}/build-summary.txt"
truncate -s "${IMAGE_SIZE_MB}M" "${IMG}"

sgdisk --zap-all "${IMG}"
sgdisk --new=1:2048:+512M --typecode=1:ef00 --change-name=1:W737A_EFI "${IMG}"
sgdisk --new=2:0:0 --typecode=2:8300 --change-name=2:W737_ANDROID "${IMG}"

LOOP_DEV="$(losetup --find --show --partscan "${IMG}")"
sleep 1
partx -u "${LOOP_DEV}" 2>/dev/null || true
udevadm settle 2>/dev/null || true

P1="${LOOP_DEV}p1"
P2="${LOOP_DEV}p2"
if [[ ! -b "${P1}" || ! -b "${P2}" ]]; then
  kpartx -av "${LOOP_DEV}"
  USED_KPARTX="1"
  BASE_LOOP="$(basename "${LOOP_DEV}")"
  P1="/dev/mapper/${BASE_LOOP}p1"
  P2="/dev/mapper/${BASE_LOOP}p2"
  sleep 1
fi

if [[ ! -b "${P1}" || ! -b "${P2}" ]]; then
  echo "ERROR: Partition block devices ${P1} / ${P2} did not appear." >&2
  exit 1
fi

if [[ "${ESP_FS}" == "fat16" ]]; then
  mkfs.vfat -F 16 -n W737A_EFI "${P1}"
else
  mkfs.vfat -F 32 -n W737A_EFI "${P1}"
fi
mkfs.ext4 -F -L W737_ANDROID "${P2}"

mkdir -p "${ROOT_MNT}"
mount "${P2}" "${ROOT_MNT}"
mkdir -p "${ROOT_MNT}/boot/efi"
mount "${P1}" "${ROOT_MNT}/boot/efi"

echo "=== Bootstrapping Debian 13 (trixie) arm64 minimal base ==="
debootstrap --arch=arm64 --components=main,contrib,non-free-firmware \
  trixie "${ROOT_MNT}" https://deb.debian.org/debian

for d in dev dev/pts proc sys run; do
  mount --bind "/${d}" "${ROOT_MNT}/${d}"
done
cp -f /etc/resolv.conf "${ROOT_MNT}/etc/resolv.conf"

cat << 'EOF' > "${ROOT_MNT}/etc/apt/sources.list"
deb https://deb.debian.org/debian trixie main contrib non-free-firmware
deb https://deb.debian.org/debian-security trixie-security main contrib non-free-firmware
deb https://deb.debian.org/debian trixie-updates main contrib non-free-firmware
deb https://deb.debian.org/debian trixie-backports main contrib non-free-firmware
EOF

EFI_UUID="$(blkid -s UUID -o value "${P1}")"
ROOT_UUID="$(blkid -s UUID -o value "${P2}")"

cat << EOF > "${ROOT_MNT}/etc/fstab"
UUID=${ROOT_UUID} / ext4 defaults,noatime 0 1
UUID=${EFI_UUID} /boot/efi vfat umask=0077,nofail 0 1
EOF

cat << 'EOF' > "${ROOT_MNT}/usr/sbin/policy-rc.d"
#!/bin/sh
exit 101
EOF
chmod +x "${ROOT_MNT}/usr/sbin/policy-rc.d"

echo "=== Downloading and verifying gb2-hw_1.1.9+valadis6_arm64.zip ==="
curl -fsSL -o "${ROOT_MNT}/tmp/gb2-hw.zip" "${GB2_HW_URL}"
echo "${GB2_HW_SHA256}  ${ROOT_MNT}/tmp/gb2-hw.zip" | sha256sum -c -

df -h "${ROOT_MNT}" "${ROOT_MNT}/boot/efi"

echo "=== Bundling W737 enhancement & setup scripts into /usr/local/share/w737-scripts ==="
mkdir -p "${ROOT_MNT}/usr/local/share/w737-scripts" "${ROOT_MNT}/usr/local/sbin"
cp -f "${SCRIPT_DIR}"/w737-*.sh "${ROOT_MNT}/usr/local/share/w737-scripts/"
chmod 0755 "${ROOT_MNT}/usr/local/share/w737-scripts"/w737-*.sh
ln -sf /usr/local/share/w737-scripts/w737-setup-all.sh "${ROOT_MNT}/usr/local/sbin/w737-setup-all"

echo "=== Writing chroot setup script ==="
cat << 'CHROOTEOF' > "${ROOT_MNT}/tmp/chroot-setup.sh"
#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  linux-image-arm64 linux-headers-arm64 linux-source-6.12 \
  dkms build-essential bc bison flex libssl-dev libelf-dev python3 python3-evdev xz-utils unzip \
  grub-efi-arm64-bin grub2-common efibootmgr dosfstools gdisk device-tree-compiler lz4 file \
  parted e2fsprogs cloud-guest-utils rsync \
  firmware-qcom-soc firmware-atheros firmware-linux-nonfree bluez-firmware \
  cage wlr-randr mesa-vulkan-drivers mesa-va-drivers libgl1-mesa-dri libegl-mesa0 libgbm1 mesa-utils \
  lxc iptables nftables dnsmasq-base \
  network-manager wpasupplicant bluez ntfs-3g exfatprogs systemd-timesyncd \
  pipewire-audio pipewire-pulse libspa-0.2-bluetooth alsa-ucm-conf alsa-utils wireplumber systemd-zram-generator \
  sudo locales usbutils pciutils i2c-tools brightnessctl curl ca-certificates nano htop openssh-server

apt-get clean

if ! apt-get install -y -t trixie-backports --no-install-recommends waydroid; then
  echo "Waydroid not found in trixie-backports; adding repo.waydro.id..."
  mkdir -p /usr/share/keyrings
  curl -fsSL https://repo.waydro.id/waydroid.gpg -o /usr/share/keyrings/waydroid.gpg
  echo "deb [signed-by=/usr/share/keyrings/waydroid.gpg] https://repo.waydro.id/ trixie main" > /etc/apt/sources.list.d/waydroid.list
  if ! apt-get update; then
    echo "deb [signed-by=/usr/share/keyrings/waydroid.gpg] https://repo.waydro.id/ bookworm main" > /etc/apt/sources.list.d/waydroid.list
    apt-get update
  fi
  apt-get install -y --no-install-recommends waydroid
fi

if ! command -v waydroid >/dev/null 2>&1; then
  echo "ERROR: waydroid binary missing after installation!" >&2
  exit 1
fi

apt-get clean
echo "=== Disk usage before gb2-hw / DKMS ==="
df -h / /boot/efi

echo "galaxybook2-android" > /etc/hostname
cat << 'HOSTS' > /etc/hosts
127.0.0.1 localhost
127.0.1.1 galaxybook2-android
::1 localhost ip6-localhost ip6-loopback
HOSTS

sed -i "s/^# *en_US.UTF-8/en_US.UTF-8/" /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/default/locale
ln -sf /usr/share/zoneinfo/Asia/Ho_Chi_Minh /etc/localtime
printf '0.0 0 0.0\n0\nLOCAL\n' > /etc/adjtime

if ! id -u tablet >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,video,audio,render,input,plugdev,netdev tablet
fi
echo "tablet:tablet" | chpasswd
echo "tablet ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/90-tablet-nopasswd
chmod 0440 /etc/sudoers.d/90-tablet-nopasswd

KVER="$(ls -1 /lib/modules | sort -V | tail -n 1)"
echo "Detected target kernel: ${KVER}"

mkdir -p /boot/dtb
cp -f "/usr/lib/linux-image-${KVER}/qcom/sdm850-samsung-w737.dtb" /boot/dtb/sdm850-samsung-w737-mainline.dtb

mkdir -p /etc/udev/rules.d /etc/modules-load.d /etc/sysctl.d /etc/systemd/logind.conf.d
cat << 'UFS_UDEV' > /etc/udev/rules.d/99-w737-ufs-clkgate-safety.rules
ACTION=="add|bind", SUBSYSTEM=="platform", KERNEL=="1d84000.ufshc", TEST=="clkgate_enable", ATTR{power/control}="on", ATTR{clkgate_enable}="0"
UFS_UDEV

echo "uinput" > /etc/modules-load.d/uinput.conf
echo "uhid" > /etc/modules-load.d/w737-uhid.conf
cat << 'UINRULE' > /etc/udev/rules.d/99-w737-uinput.rules
KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="input", MODE="0660"
UINRULE

cat << 'ZRAM' > /etc/systemd/zram-generator.conf
[zram0]
zram-size = min(ram, 4096)
compression-algorithm = lz4
swap-priority = 100
ZRAM

cat << 'SYSCTL' > /etc/sysctl.d/99-zram-4gb.conf
vm.swappiness = 60
vm.vfs_cache_pressure = 100
vm.page-cluster = 0
vm.dirty_background_ratio = 5
vm.dirty_ratio = 15
SYSCTL

cat << 'WDNET' > /etc/sysctl.d/99-waydroid-net.conf
net.ipv4.ip_forward = 1
WDNET

unzip -o /tmp/gb2-hw.zip -d /tmp/gb2-hw-unzip
GB2_DEB="$(find /tmp/gb2-hw-unzip -name "*.deb" | head -n 1)"
if [[ -z "${GB2_DEB}" ]]; then
  echo "ERROR: No .deb found inside gb2-hw.zip" >&2
  exit 1
fi

mv /usr/bin/systemctl /usr/bin/systemctl.real
restore_systemctl() {
  if [[ -f /usr/bin/systemctl.real ]]; then
    mv -f /usr/bin/systemctl.real /usr/bin/systemctl
  fi
}
trap restore_systemctl EXIT

cat << 'SYSWRAP' > /usr/bin/systemctl
#!/usr/bin/env python3
import os
import sys

real = "/usr/bin/systemctl.real"
args = sys.argv[1:]
no_ops = {"start", "stop", "restart", "reload", "try-restart", "daemon-reload", "reset-failed"}
cmd = next((a for a in args if not a.startswith("-")), None)
if cmd in no_ops:
    sys.exit(0)
filtered = [a for a in args if a != "--now"]
os.execv(real, [real] + filtered)
SYSWRAP
chmod +x /usr/bin/systemctl

apt-get install -y --no-install-recommends "${GB2_DEB}"
restore_systemctl
trap - EXIT

apt-get purge -y gdm3 gnome-shell libpam-fprintd || true
apt-get autoremove -y --purge || true

echo "=== Installing 9e2d524 gb2_usbc.c & gb2-charger.c with dual-port hotplug fixes ==="
RAW_BASE="https://raw.githubusercontent.com/Valadis2701/GalaxyBook2-Linux/${GALAXYBOOK2_LINUX_SHA}"
curl -fsSL --retry 3 "${RAW_BASE}/dkms/gb2-power-1.0/usbc/gb2_usbc.c" -o /usr/src/gb2-power-1.0/usbc/gb2_usbc.c
curl -fsSL --retry 3 "${RAW_BASE}/dkms/gb2-power-1.0/charger/gb2-charger.c" -o /usr/src/gb2-power-1.0/charger/gb2-charger.c

python3 - << 'USBCPATCH'
from pathlib import Path

usbc_path = Path("/usr/src/gb2-power-1.0/usbc/gb2_usbc.c")
src = usbc_path.read_text(encoding="utf-8")

patches = [
    (
        "Port 1 consumer/path-owner release before provider_switch(true)",
        (
            "\t\t\tif (s->slot != 0) {\n"
            "\t\t\t\tgb2_s2m_provider_switch(s, true);\n"
            "\t\t\t\tgb2_path_update(s);\n"
            "\t\t\t}"
        ),
        (
            "\t\t\tif (s->slot != 0) {\n"
            "\t\t\t\tmutex_lock(&gb2_path_lock);\n"
            "\t\t\t\tgb2_s2m_consumer_switch(s, false);\n"
            "\t\t\t\tif (gb2_path_owner == s) {\n"
            "\t\t\t\t\tgb2_path_owner = NULL;\n"
            "\t\t\t\t\tpower_supply_changed(s->psy);\n"
            "\t\t\t\t}\n"
            "\t\t\t\tmsleep(50);\n"
            "\t\t\t\tgb2_s2m_provider_switch(s, true);\n"
            "\t\t\t\tmutex_unlock(&gb2_path_lock);\n"
            "\t\t\t\tgb2_path_update(s);\n"
            "\t\t\t}"
        ),
    ),
    (
        "-EPROBE_DEFER handling for fwnode_typec_switch_get / fwnode_typec_mux_get",
        (
            "\ts->sw = fwnode_typec_switch_get(dev_fwnode(dev));\n"
            "\tif (IS_ERR(s->sw)) {\n"
            "\t\tdev_dbg(dev, \"no typec switch: %ld\\n\", PTR_ERR(s->sw));\n"
            "\t\ts->sw = NULL;\n"
            "\t}\n"
            "\ts->mux = fwnode_typec_mux_get(dev_fwnode(dev));\n"
            "\tif (IS_ERR(s->mux)) {\n"
            "\t\tdev_dbg(dev, \"no typec mux: %ld\\n\", PTR_ERR(s->mux));\n"
            "\t\ts->mux = NULL;\n"
            "\t}"
        ),
        (
            "\ts->sw = fwnode_typec_switch_get(dev_fwnode(dev));\n"
            "\tif (IS_ERR(s->sw)) {\n"
            "\t\tret = PTR_ERR(s->sw);\n"
            "\t\ts->sw = NULL;\n"
            "\t\tif (ret == -EPROBE_DEFER) {\n"
            "\t\t\tfwnode_handle_put(connector);\n"
            "\t\t\treturn dev_err_probe(dev, ret, \"waiting for typec switch\\n\");\n"
            "\t\t}\n"
            "\t\tdev_dbg(dev, \"no typec switch: %d\\n\", ret);\n"
            "\t}\n"
            "\ts->mux = fwnode_typec_mux_get(dev_fwnode(dev));\n"
            "\tif (IS_ERR(s->mux)) {\n"
            "\t\tret = PTR_ERR(s->mux);\n"
            "\t\ts->mux = NULL;\n"
            "\t\tif (ret == -EPROBE_DEFER) {\n"
            "\t\t\ttypec_switch_put(s->sw);\n"
            "\t\t\ts->sw = NULL;\n"
            "\t\t\tfwnode_handle_put(connector);\n"
            "\t\t\treturn dev_err_probe(dev, ret, \"waiting for typec mux\\n\");\n"
            "\t\t}\n"
            "\t\tdev_dbg(dev, \"no typec mux: %d\\n\", ret);\n"
            "\t}"
        ),
    ),
    (
        "probe diagnostic handles log",
        "\tdev_info(dev, \"registered typec port\\n\");",
        (
            "\tdev_info(dev, \"registered typec port (sw=%d mux=%d vbus=%d muic=%d)\\n\",\n"
            "\t\t !!s->sw, !!s->mux, !!s->vbus, !!s->muic);"
        ),
    ),
]

for desc, old, new in patches:
    count = src.count(old)
    if count != 1:
        raise RuntimeError(f"Expected 1 occurrence for {desc} in gb2_usbc.c, found {count}")
    src = src.replace(old, new, 1)
    print(f"Patched gb2_usbc.c: {desc}")

usbc_path.write_text(src, encoding="utf-8", newline="\n")
USBCPATCH

if ! grep -q "req_mv == 0 && req_ma == 0" /usr/src/gb2-power-1.0/charger/gb2-charger.c; then
  echo "ERROR: Expected SDI 0/0 fallback missing in downloaded gb2-charger.c!" >&2
  exit 1
fi

dkms remove -m gb2-power -v 1.0 --all || true
dkms add -m gb2-power -v 1.0
dkms install -m gb2-power -v 1.0 -k "${KVER}" --force

for mod in msm ti-sn65dsi86 panel-w737 gb2_usbc gb2-charger; do
  if ! find "/lib/modules/${KVER}/updates/dkms" -name "${mod}.ko*" | grep -q .; then
    echo "ERROR: DKMS module ${mod} missing for ${KVER}" >&2
    exit 1
  fi
done

mkdir -p /var/lib/gb2-hw
TI_MOD="$(find "/lib/modules/${KVER}/updates/dkms" -name "ti-sn65dsi86.ko*" | head -n 1)"
if [[ "${TI_MOD}" == *.xz ]]; then
  xz -dc "${TI_MOD}" > /var/lib/gb2-hw/ti-sn65dsi86.ko
else
  cp -f "${TI_MOD}" /var/lib/gb2-hw/ti-sn65dsi86.ko
fi

echo "=== Building stock119 & dual-port hotplug DTBs ==="
dtc -q -I dtb -O dts -o /tmp/w737-base.dts /usr/lib/gb2-hw/dtbs/w737.dtb

python3 - /tmp/w737-base.dts /tmp/w737-stock119.dts << 'VBUSINJ'
from pathlib import Path
import re
import sys

src = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"(?m)^([ \t]*)regulator-vbus-port1[ \t]*\{[^\}]*?\};", src, re.S)
if not m:
    raise RuntimeError("regulator-vbus-port1 not found in w737-base.dts")
block = m.group(0)
if "regulator-boot-on" not in block:
    lines = block.splitlines(keepends=True)
    indent = m.group(1) + "\t"
    lines.insert(1, f"{indent}regulator-boot-on;\n")
    src = src[:m.start()] + "".join(lines) + src[m.end():]
Path(sys.argv[2]).write_text(src, encoding="utf-8", newline="\n")
print("Wrote USB-boot safe stock119 DTS")
VBUSINJ

python3 - /tmp/w737-base.dts /tmp/w737-hotplug.dts << 'DTSPATCH'
from pathlib import Path
import re
import sys


def find_node_span(text: str, name_pat: str, start: int = 0, end: int | None = None) -> tuple[int, int, int]:
    """Return (node_start, brace_open, after_semicolon) for a matching DTS node."""
    sub = text[start:end]
    m = re.search(rf"(?m)^[ \t]*{name_pat}[ \t]*\{{", sub)
    if not m:
        raise RuntimeError(f"DTS node not found: {name_pat}")
    node_start = start + m.start()
    brace_open = start + m.end() - 1
    depth = 0
    in_str = False
    escaped = False
    i = brace_open
    limit = len(text) if end is None else end
    while i < limit:
        ch = text[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == "\"":
                in_str = False
        else:
            if ch == "\"":
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    semi = text.find(";", i)
                    if semi < 0:
                        raise RuntimeError(f"Missing semicolon after closing brace for {name_pat}")
                    return node_start, brace_open, semi + 1
        i += 1
    raise RuntimeError(f"Unclosed braces for {name_pat}")


def get_own_prop(node_text: str, prop: str) -> str | None:
    """Read a top-level property line inside node_text (depth 1 only)."""
    depth = 0
    in_str = False
    escaped = False
    line_start = 0
    for idx, ch in enumerate(node_text):
        if ch == "\n":
            line = node_text[line_start:idx]
            if depth == 1:
                m = re.match(rf"^[ \t]*{re.escape(prop)}(?:[ \t]*=[ \t]*(.*?))?;[ \t]*$", line)
                if m:
                    return (m.group(1) or "").strip()
            line_start = idx + 1
            continue
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == "\"":
                in_str = False
        else:
            if ch == "\"":
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
    return None


def set_own_prop(node_text: str, prop: str, stmt: str, indent: str = "\t\t\t\t\t") -> str:
    """Replace or insert a top-level property statement inside node_text (depth 1)."""
    lines = node_text.splitlines(keepends=True)
    depth = 0
    in_str = False
    escaped = False
    out = []
    replaced = False
    closing_idx = -1

    for line in lines:
        did_replace_here = False
        if depth == 1 and not replaced:
            if re.match(rf"^[ \t]*{re.escape(prop)}(?:[ \t]*=|[ \t]*;)", line):
                lead = re.match(r"^[ \t]*", line).group(0)
                out.append(f"{lead}{stmt}\n")
                replaced = True
                did_replace_here = True
        if not did_replace_here:
            out.append(line)

        for ch in line:
            if in_str:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == "\"":
                    in_str = False
            else:
                if ch == "\"":
                    in_str = True
                elif ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        closing_idx = len(out) - 1

    if not replaced:
        if closing_idx < 0 or not out or "{" not in out[0]:
            raise RuntimeError(f"Could not find opening/closing brace while setting {prop}")
        out.insert(1, f"{indent}{stmt}\n")
    return "".join(out)


def del_own_prop(node_text: str, prop: str) -> str:
    """Delete any top-level property statement matching prop inside node_text (depth 1)."""
    lines = node_text.splitlines(keepends=True)
    depth = 0
    in_str = False
    escaped = False
    out = []

    for line in lines:
        drop_here = False
        if depth == 1 and re.match(rf"^[ \t]*{re.escape(prop)}(?:[ \t]*=|[ \t]*;)", line):
            drop_here = True
        if not drop_here:
            out.append(line)

        for ch in line:
            if in_str:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == "\"":
                    in_str = False
            else:
                if ch == "\"":
                    in_str = True
                elif ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1

    return "".join(out)


def get_or_alloc_phandle(node_text: str, indent: str, alloc_fn) -> tuple[int, str]:
    raw = get_own_prop(node_text, "phandle")
    if raw:
        m = re.search(r"0x([0-9a-fA-F]+)", raw)
        if not m:
            raise RuntimeError(f"Cannot parse phandle from {raw}")
        return int(m.group(1), 16), node_text
    ph = alloc_fn()
    return ph, set_own_prop(node_text, "phandle", f"phandle = <0x{ph:x}>;", indent)


def has_child_node(node_text: str, child_name: str) -> bool:
    depth = 0
    for line in node_text.splitlines():
        if depth == 1 and re.match(rf"^[ \t]*{re.escape(child_name)}[ \t]*\{{", line):
            return True
        depth += line.count("{") - line.count("}")
    return False


def insert_child_before_end(node_text: str, child_block: str) -> str:
    lines = node_text.splitlines(keepends=True)
    if not lines or "};" not in lines[-1]:
        raise RuntimeError("Malformed node block without closing };")
    lines.insert(len(lines) - 1, "\n" + child_block.rstrip("\n") + "\n")
    return "".join(lines)


def detect_indent(node_text: str) -> str:
    m = re.match(r"^([ \t]*)", node_text)
    base = m.group(1) if m else ""
    return base + "\t"


def patch_dts(text: str) -> str:
    phandles = [int(x, 16) for x in re.findall(r"phandle\s*=\s*<0x([0-9a-fA-F]+)>;", text)]
    next_ph = (max(phandles) + 1) if phandles else 0x200

    def alloc_phandle() -> int:
        nonlocal next_ph
        val = next_ph
        next_ph += 1
        return val

    ns, _, ne = find_node_span(text, r"regulator-vbus-port1")
    vbus1_block = text[ns:ne]
    vbus1_indent = detect_indent(vbus1_block)
    gpio_val = get_own_prop(vbus1_block, "gpio")
    if gpio_val:
        m_tlmm = re.search(r"0x([0-9a-fA-F]+)", gpio_val)
        if not m_tlmm:
            raise RuntimeError(f"Cannot parse TLMM phandle from gpio = {gpio_val}")
        tlmm_ph = int(m_tlmm.group(1), 16)
    else:
        ps, _, pe = find_node_span(text, r"pinctrl@[0-9a-fA-F]+")
        tlmm_raw = get_own_prop(text[ps:pe], "phandle")
        if not tlmm_raw:
            raise RuntimeError("Cannot find TLMM phandle in DTS")
        tlmm_ph = int(re.search(r"0x([0-9a-fA-F]+)", tlmm_raw).group(1), 16)

    vbus1_ph, vbus1_block = get_or_alloc_phandle(vbus1_block, vbus1_indent, alloc_phandle)
    vbus1_block = set_own_prop(vbus1_block, "regulator-boot-on", "regulator-boot-on;", vbus1_indent)
    text = text[:ns] + vbus1_block + text[ne:]

    i0s, _, i0e = find_node_span(text, r"i2c@880000")
    p1s, _, p1e = find_node_span(text, r"s2mm005@33", i0s, i0e)
    p1_block = text[p1s:p1e]
    p1_indent = detect_indent(p1_block)
    port1_ph, p1_block = get_or_alloc_phandle(p1_block, p1_indent, alloc_phandle)

    p1_props = [
        ("vbus-supply", f"vbus-supply = <0x{vbus1_ph:x}>;"),
        ("samsung,port-index", "samsung,port-index = <0x01>;"),
        ("ccdir-gpios", f"ccdir-gpios = <0x{tlmm_ph:x} 0x25 0x00>;"),
        ("ptn-role-gpios", f"ptn-role-gpios = <0x{tlmm_ph:x} 0x45 0x00>;"),
        ("ptn-orientation-gpios", f"ptn-orientation-gpios = <0x{tlmm_ph:x} 0x53 0x00>;"),
        ("ptn-enable0-gpios", f"ptn-enable0-gpios = <0x{tlmm_ph:x} 0x5c 0x00>;"),
        ("ptn-enable1-gpios", f"ptn-enable1-gpios = <0x{tlmm_ph:x} 0x10 0x00>;"),
        ("ptn-enable2-gpios", f"ptn-enable2-gpios = <0x{tlmm_ph:x} 0x23 0x00>;"),
        ("usb-hub-connect-gpios", f"usb-hub-connect-gpios = <0x{tlmm_ph:x} 0x28 0x00>;"),
    ]
    for pname, pstmt in p1_props:
        p1_block = set_own_prop(p1_block, pname, pstmt, p1_indent)

    if not has_child_node(p1_block, "connector"):
        conn1 = (
            f"{p1_indent}connector {{\n"
            f"{p1_indent}\tcompatible = \"usb-c-connector\";\n"
            f"{p1_indent}\tpower-role = \"dual\";\n"
            f"{p1_indent}\tdata-role = \"dual\";\n"
            f"{p1_indent}\ttry-power-role = \"sink\";\n"
            f"{p1_indent}\tvbus-supply = <0x{vbus1_ph:x}>;\n"
            f"{p1_indent}}};"
        )
        p1_block = insert_child_before_end(p1_block, conn1)
    text = text[:p1s] + p1_block + text[p1e:]

    try:
        v0s, _, v0e = find_node_span(text, r"regulator-vbus-port0")
        vbus0_block = text[v0s:v0e]
        vbus0_indent = detect_indent(vbus0_block)
        vbus0_ph, vbus0_block = get_or_alloc_phandle(vbus0_block, vbus0_indent, alloc_phandle)
        vbus0_block = del_own_prop(vbus0_block, "regulator-boot-on")
        text = text[:v0s] + vbus0_block + text[v0e:]
    except RuntimeError:
        vbus0_ph = alloc_phandle()
        rs, _, re_root = find_node_span(text, r"/")
        root_block = text[rs:re_root]
        r_indent = detect_indent(root_block)
        vbus0_child = (
            f"{r_indent}regulator-vbus-port0 {{\n"
            f"{r_indent}\tcompatible = \"regulator-fixed\";\n"
            f"{r_indent}\tregulator-name = \"vbus_port0\";\n"
            f"{r_indent}\tregulator-min-microvolt = <0x4c4b40>;\n"
            f"{r_indent}\tregulator-max-microvolt = <0x4c4b40>;\n"
            f"{r_indent}\tgpio = <0x{tlmm_ph:x} 0x68 0x00>;\n"
            f"{r_indent}\tenable-active-high;\n"
            f"{r_indent}\tphandle = <0x{vbus0_ph:x}>;\n"
            f"{r_indent}}};"
        )
        root_block = insert_child_before_end(root_block, vbus0_child)
        text = text[:rs] + root_block + text[re_root:]

    i14s, _, i14e = find_node_span(text, r"i2c@a98000")
    i14_block = text[i14s:i14e]
    i14_indent = detect_indent(i14_block)
    i14_block = set_own_prop(i14_block, "status", "status = \"okay\";", i14_indent)
    if get_own_prop(i14_block, "clock-frequency") is None:
        i14_block = set_own_prop(i14_block, "clock-frequency", "clock-frequency = <0x186a0>;", i14_indent)
    i2c14_ph, i14_block = get_or_alloc_phandle(i14_block, i14_indent, alloc_phandle)
    text = text[:i14s] + i14_block + text[i14e:]

    p0_phy_ep_ph = alloc_phandle()
    phys, _, phye = find_node_span(text, r"phy@88e8000")
    phy_ports_s, _, phy_ports_e = find_node_span(text, r"ports", phys, phye)
    phy_p0_s, _, phy_p0_e = find_node_span(text, r"port@0", phy_ports_s, phy_ports_e)
    phy_ep_s, _, phy_ep_e = find_node_span(text, r"endpoint", phy_p0_s, phy_p0_e)
    phy_ep_block = text[phy_ep_s:phy_ep_e]
    phy_ep_indent = detect_indent(phy_ep_block)
    phy_ep_ph, phy_ep_block = get_or_alloc_phandle(phy_ep_block, phy_ep_indent, alloc_phandle)
    phy_ep_block = set_own_prop(
        phy_ep_block,
        "remote-endpoint",
        f"remote-endpoint = <0x{p0_phy_ep_ph:x}>;",
        phy_ep_indent,
    )
    text = text[:phy_ep_s] + phy_ep_block + text[phy_ep_e:]

    i12s, _, i12e = find_node_span(text, r"i2c@a90000")
    i12_indent = detect_indent(text[i12s:i12e])
    p0_ptn_ep_ph = alloc_phandle()
    try:
        ptns, _, ptne = find_node_span(text, r"ptn36502@1a", i12s, i12e)
        ptn_block = text[ptns:ptne]
        ptn_indent = detect_indent(ptn_block)
        ptn_ph, ptn_block = get_or_alloc_phandle(ptn_block, ptn_indent, alloc_phandle)
        ptn_block = set_own_prop(ptn_block, "status", "status = \"okay\";", ptn_indent)
        ptn_block = set_own_prop(ptn_block, "orientation-switch", "orientation-switch;", ptn_indent)
        if has_child_node(ptn_block, "port"):
            pts, _, pte = find_node_span(ptn_block, r"port")
            eps, _, epe = find_node_span(ptn_block, r"endpoint", pts, pte)
            ep_block = ptn_block[eps:epe]
            ep_indent = detect_indent(ep_block)
            ptn_ep_ph, ep_block = get_or_alloc_phandle(ep_block, ep_indent, alloc_phandle)
            ep_block = set_own_prop(
                ep_block,
                "remote-endpoint",
                f"remote-endpoint = <0x{p0_ptn_ep_ph:x}>;",
                ep_indent,
            )
            ptn_block = ptn_block[:eps] + ep_block + ptn_block[epe:]
        else:
            ptn_ep_ph = alloc_phandle()
            ptn_port = (
                f"{ptn_indent}port {{\n"
                f"{ptn_indent}\tendpoint {{\n"
                f"{ptn_indent}\t\tremote-endpoint = <0x{p0_ptn_ep_ph:x}>;\n"
                f"{ptn_indent}\t\tphandle = <0x{ptn_ep_ph:x}>;\n"
                f"{ptn_indent}\t}};\n"
                f"{ptn_indent}}};"
            )
            ptn_block = insert_child_before_end(ptn_block, ptn_port)
        text = text[:ptns] + ptn_block + text[ptne:]
    except RuntimeError:
        ptn_ph = alloc_phandle()
        ptn_ep_ph = alloc_phandle()
        ptn_child = (
            f"{i12_indent}ptn36502@1a {{\n"
            f"{i12_indent}\tcompatible = \"nxp,ptn36502\";\n"
            f"{i12_indent}\treg = <0x1a>;\n"
            f"{i12_indent}\tstatus = \"okay\";\n"
            f"{i12_indent}\torientation-switch;\n"
            f"{i12_indent}\tphandle = <0x{ptn_ph:x}>;\n"
            f"{i12_indent}\tport {{\n"
            f"{i12_indent}\t\tendpoint {{\n"
            f"{i12_indent}\t\t\tremote-endpoint = <0x{p0_ptn_ep_ph:x}>;\n"
            f"{i12_indent}\t\t\tphandle = <0x{ptn_ep_ph:x}>;\n"
            f"{i12_indent}\t\t}};\n"
            f"{i12_indent}\t}};\n"
            f"{i12_indent}}};"
        )
        i12_block = insert_child_before_end(text[i12s:i12e], ptn_child)
        text = text[:i12s] + i12_block + text[i12e:]

    i12s, _, i12e = find_node_span(text, r"i2c@a90000")
    p0s, _, p0e = find_node_span(text, r"s2mm005@33", i12s, i12e)
    p0_block = text[p0s:p0e]
    p0_indent = detect_indent(p0_block)
    port0_ph, p0_block = get_or_alloc_phandle(p0_block, p0_indent, alloc_phandle)
    p0_block = del_own_prop(p0_block, "orientation-switch")

    p0_props = [
        ("status", "status = \"okay\";"),
        ("samsung,port-index", "samsung,port-index = <0x00>;"),
        ("ccdir-gpios", f"ccdir-gpios = <0x{tlmm_ph:x} 0x26 0x00>;"),
        ("vbus-supply", f"vbus-supply = <0x{vbus0_ph:x}>;"),
        ("samsung,muic-i2c-bus", f"samsung,muic-i2c-bus = <0x{i2c14_ph:x}>;"),
        ("mode-switch", f"mode-switch = <0x{ptn_ph:x}>;"),
    ]
    for pname, pstmt in p0_props:
        p0_block = set_own_prop(p0_block, pname, pstmt, p0_indent)

    if not has_child_node(p0_block, "ports"):
        ports0 = (
            f"{p0_indent}ports {{\n"
            f"{p0_indent}\t#address-cells = <0x01>;\n"
            f"{p0_indent}\t#size-cells = <0x00>;\n"
            f"{p0_indent}\tport@0 {{\n"
            f"{p0_indent}\t\treg = <0x00>;\n"
            f"{p0_indent}\t\tendpoint {{\n"
            f"{p0_indent}\t\t\tremote-endpoint = <0x{ptn_ep_ph:x}>;\n"
            f"{p0_indent}\t\t\tphandle = <0x{p0_ptn_ep_ph:x}>;\n"
            f"{p0_indent}\t\t}};\n"
            f"{p0_indent}\t}};\n"
            f"{p0_indent}\tport@1 {{\n"
            f"{p0_indent}\t\treg = <0x01>;\n"
            f"{p0_indent}\t\tendpoint {{\n"
            f"{p0_indent}\t\t\tremote-endpoint = <0x{phy_ep_ph:x}>;\n"
            f"{p0_indent}\t\t\tphandle = <0x{p0_phy_ep_ph:x}>;\n"
            f"{p0_indent}\t\t}};\n"
            f"{p0_indent}\t}};\n"
            f"{p0_indent}}};"
        )
        p0_block = insert_child_before_end(p0_block, ports0)

    if has_child_node(p0_block, "connector"):
        c0s, _, c0e = find_node_span(p0_block, r"connector")
        c0_block = p0_block[c0s:c0e]
        c0_indent = detect_indent(c0_block)
        c0_block = set_own_prop(c0_block, "vbus-supply", f"vbus-supply = <0x{vbus0_ph:x}>;", c0_indent)
        p0_block = p0_block[:c0s] + c0_block + p0_block[c0e:]
    else:
        conn0 = (
            f"{p0_indent}connector {{\n"
            f"{p0_indent}\tcompatible = \"usb-c-connector\";\n"
            f"{p0_indent}\tpower-role = \"dual\";\n"
            f"{p0_indent}\tdata-role = \"dual\";\n"
            f"{p0_indent}\ttry-power-role = \"sink\";\n"
            f"{p0_indent}\tvbus-supply = <0x{vbus0_ph:x}>;\n"
            f"{p0_indent}}};"
        )
        p0_block = insert_child_before_end(p0_block, conn0)
    text = text[:p0s] + p0_block + text[p0e:]

    bs, _, be = find_node_span(text, r"battery@b")
    bat_block = text[bs:be]
    bat_indent = detect_indent(bat_block)
    bat_ph, bat_block = get_or_alloc_phandle(bat_block, bat_indent, alloc_phandle)
    if bat_block != text[bs:be]:
        text = text[:bs] + bat_block + text[be:]

    cs, _, ce = find_node_span(text, r"charger@9")
    chg_block = text[cs:ce]
    chg_indent = detect_indent(chg_block)
    chg_block = set_own_prop(chg_block, "monitored-battery", f"monitored-battery = <0x{bat_ph:x}>;", chg_indent)
    chg_block = set_own_prop(
        chg_block,
        "power-supplies",
        f"power-supplies = <0x{port1_ph:x} 0x{port0_ph:x}>;",
        chg_indent,
    )
    text = text[:cs] + chg_block + text[ce:]

    search_pos = 0
    while True:
        try:
            ds, _, de = find_node_span(text, r"usb@[0-9a-fA-F]+", search_pos)
        except RuntimeError:
            break
        node = text[ds:de]
        if get_own_prop(node, "snps,dis_u2_susphy_quirk") is not None:
            d_indent = detect_indent(node)
            node = set_own_prop(node, "snps,dis_u3_susphy_quirk", "snps,dis_u3_susphy_quirk;", d_indent)
            text = text[:ds] + node + text[de:]
            search_pos = ds + len(node)
        else:
            search_pos = ds + 4

    return text


src_path = Path(sys.argv[1])
dst_path = Path(sys.argv[2])
patched = patch_dts(src_path.read_text(encoding="utf-8"))
dst_path.write_text(patched, encoding="utf-8", newline="\n")
print(f"Patched hybrid DTS written to {dst_path}")
DTSPATCH

dtc -q -I dts -O dtb -o /boot/dtb/w737-stock119.dtb /tmp/w737-stock119.dts
dtc -q -I dts -O dtb -o /boot/dtb/w737-hotplug.dtb /tmp/w737-hotplug.dts
cp -f /usr/lib/gb2-hw/dtbs/w737-safe.dtb /boot/dtb/w737-safe.dtb
rm -f /tmp/w737-base.dts /tmp/w737-stock119.dts /tmp/w737-hotplug.dts

cat << 'NOSLEEP' > /etc/systemd/logind.conf.d/gb2-no-sleep.conf
[Login]
HandlePowerKey=ignore
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
IdleAction=ignore
NOSLEEP

W737_USB_MODULES="nvmem_qfprom qcom_rpmh_regulator qcom_spmi_pmic qcom_spmi_regulator qcom_usb_vbus_regulator fixed reset_qcom_pdc qcom_gpi i2c_qcom_geni phy_qcom_qusb2 phy_qcom_qmp_combo phy_qcom_qmp_usb phy_qcom_qmp_ufs dwc3 dwc3_qcom xhci_hcd xhci_plat_hcd onboard_usb_dev usb3503 typec gb2_usbc sd_mod usb_storage uas usbhid hid_generic hid_samsung hid_multitouch i2c_hid_of ext4 vfat nls_cp437 nls_ascii qcom_pd_mapper ufs_qcom panel_simple ti_sn65dsi86"

mkdir -p /etc/initramfs-tools/hooks /etc/initramfs-tools/conf.d
cat << 'USBHOOK' > /etc/initramfs-tools/hooks/w737-usb-boot
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in
  prereqs) prereqs; exit 0 ;;
esac

. /usr/share/initramfs-tools/hook-functions

for m in nvmem_qfprom qcom_rpmh_regulator qcom_spmi_pmic qcom_spmi_regulator qcom_usb_vbus_regulator fixed reset_qcom_pdc qcom_gpi i2c_qcom_geni phy_qcom_qusb2 phy_qcom_qmp_combo phy_qcom_qmp_usb phy_qcom_qmp_ufs dwc3 dwc3_qcom xhci_hcd xhci_plat_hcd onboard_usb_dev usb3503 typec gb2_usbc sd_mod usb_storage uas usbhid hid_generic hid_samsung hid_multitouch i2c_hid_of ext4 vfat nls_cp437 nls_ascii qcom_pd_mapper ufs_qcom panel_simple ti_sn65dsi86; do
  manual_add_modules "$m" || true
done
USBHOOK
chmod +x /etc/initramfs-tools/hooks/w737-usb-boot

for m in ${W737_USB_MODULES}; do
  if modinfo -k "${KVER}" "${m}" >/dev/null 2>&1; then
    grep -qx "${m}" /etc/initramfs-tools/modules 2>/dev/null || echo "${m}" >> /etc/initramfs-tools/modules
  fi
done

echo "COMPRESS=lz4" > /etc/initramfs-tools/conf.d/w737-lz4.conf

cat << 'FWSYNC' > /usr/local/sbin/w737-firmware-sync
#!/usr/bin/env python3
"""Sync SM-W737 Qualcomm firmware blobs from ESP or read-only Windows DriverStore."""
import hashlib
import os
import shutil
import subprocess
import sys

REQ_FILES = (
    "qcadsp850.mbn",
    "qccdsp850.mbn",
    "qcdsp1v2850.mbn",
    "qcdsp2850.mbn",
    "qcdsp2850_nm.mbn",
    "qcslpi850.mbn",
    "qcvss850.mbn",
    "qcwdsp850.mbn",
    "wlanmdsp.mbn",
    "ipa_fws.elf",
    "qcdxkmsuc850.mbn",
)
SRC_DIR = "/boot/efi/W737_FIRMWARE"
WIN_MNT = "/run/w737-win-ro"
DONE_STAMP = "/var/lib/w737-fw.done"
HASH_STAMP = "/var/lib/w737-fw.sha256"
JUST_SYNCED_FLAG = "/run/w737-fw-just-synced"
FW_W737 = "/lib/firmware/qcom/sdm850/samsung/w737"
FW_ATH = "/lib/firmware/ath10k/WCN3990/hw1.0"
FW_SDM845 = "/lib/firmware/qcom/sdm845"


def nonempty(path: str) -> bool:
    try:
        return os.path.isfile(path) and os.path.getsize(path) > 0
    except OSError:
        return False


def all_present(directory: str) -> bool:
    return all(nonempty(os.path.join(directory, name)) for name in REQ_FILES)


def all_installed() -> bool:
    if not nonempty(DONE_STAMP):
        return False
    if not nonempty(os.path.join(FW_SDM845, "a630_zap.mbn")):
        return False
    if not nonempty(os.path.join(FW_ATH, "wlanmdsp.mbn")):
        return False
    return all(nonempty(os.path.join(FW_W737, name)) for name in REQ_FILES)


def find_ci_path(base: str, parts: list[str]) -> str | None:
    cur = base
    for part in parts:
        target = part.lower()
        try:
            entries = os.listdir(cur)
        except OSError:
            return None
        match = next((e for e in entries if e.lower() == target), None)
        if match is None:
            return None
        cur = os.path.join(cur, match)
    return cur if os.path.isdir(cur) else None


def ntfs_candidates() -> list[str]:
    devs: list[str] = []
    seen: set[str] = set()
    p1 = subprocess.run(["blkid", "-t", "TYPE=ntfs", "-o", "device"], capture_output=True, text=True, check=False)
    for line in p1.stdout.splitlines():
        d = line.strip()
        if d and d not in seen:
            seen.add(d)
            devs.append(d)
    p2 = subprocess.run(["lsblk", "-nrpo", "NAME,FSTYPE"], capture_output=True, text=True, check=False)
    for line in p2.stdout.splitlines():
        cols = line.split()
        if len(cols) >= 2 and cols[1].lower() == "ntfs" and cols[0] not in seen:
            seen.add(cols[0])
            devs.append(cols[0])
    return devs


def atomic_copy(src: str, dst: str) -> None:
    tmp = f"{dst}.tmp"
    with open(src, "rb") as src_fh, open(tmp, "wb") as dst_fh:
        shutil.copyfileobj(src_fh, dst_fh, 1024 * 1024)
        dst_fh.flush()
        os.fsync(dst_fh.fileno())
    os.chmod(tmp, 0o644)
    os.replace(tmp, dst)


def mount_ntfs_ro(dev: str) -> bool:
    os.makedirs(WIN_MNT, exist_ok=True)
    attempts = (
        ["mount", "-t", "ntfs3", "-o", "ro", dev, WIN_MNT],
        ["ntfs-3g", "-o", "ro", dev, WIN_MNT],
    )
    for cmd in attempts:
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode == 0:
            return True
    return False


def extract_from_windows_ro() -> None:
    subprocess.run(["modprobe", "ntfs3"], check=False)
    req_map = {name.lower(): name for name in REQ_FILES}
    os.makedirs(SRC_DIR, exist_ok=True)

    for dev in ntfs_candidates():
        if all_present(SRC_DIR):
            break
        if not mount_ntfs_ro(dev):
            continue
        try:
            repo_dir = find_ci_path(WIN_MNT, ["Windows", "System32", "DriverStore", "FileRepository"])
            if not repo_dir:
                continue
            print(f"[W737 First Boot] Scanning read-only Windows DriverStore on {dev}...")
            best: dict[str, tuple[tuple[int, float], str]] = {}
            for root, _dirs, files in os.walk(repo_dir):
                for fname in files:
                    canonical = req_map.get(fname.lower())
                    if not canonical:
                        continue
                    full_path = os.path.join(root, fname)
                    if not nonempty(full_path):
                        continue
                    low_root = root.lower()
                    pref = 1 if ("850" in low_root or "w737" in low_root or "7180" in low_root) else 0
                    try:
                        mtime = os.path.getmtime(full_path)
                    except OSError:
                        mtime = 0.0
                    score = (pref, mtime)
                    if canonical not in best or score > best[canonical][0]:
                        best[canonical] = (score, full_path)

            copied = 0
            for canonical, (_score, src_path) in best.items():
                dst_path = os.path.join(SRC_DIR, canonical)
                if not nonempty(dst_path):
                    atomic_copy(src_path, dst_path)
                    copied += 1
            print(f"[W737 First Boot] Extracted {copied} firmware file(s) from {dev} (read-only).")
        finally:
            subprocess.run(["umount", WIN_MNT], check=False)


def main() -> int:
    if all_installed():
        return 0

    if not all_present(SRC_DIR):
        extract_from_windows_ro()

    missing = [name for name in REQ_FILES if not nonempty(os.path.join(SRC_DIR, name))]
    if missing:
        sep = ", "
        print(
            f"[W737] Missing {len(missing)} firmware blob(s): {sep.join(missing)}. "
            "Place them in EFI:\\W737_FIRMWARE or boot with Windows NTFS accessible.",
            file=sys.stderr,
        )
        return 0

    os.makedirs(FW_W737, exist_ok=True)
    os.makedirs(FW_ATH, exist_ok=True)
    os.makedirs(FW_SDM845, exist_ok=True)

    h = hashlib.sha256()
    for name in REQ_FILES:
        src_path = os.path.join(SRC_DIR, name)
        dst_path = os.path.join(FW_W737, name)
        atomic_copy(src_path, dst_path)
        with open(src_path, "rb") as fh:
            while True:
                chunk = fh.read(1024 * 1024)
                if not chunk:
                    break
                h.update(chunk)

    ath_dst = os.path.join(FW_ATH, "wlanmdsp.mbn")
    atomic_copy(os.path.join(SRC_DIR, "wlanmdsp.mbn"), ath_dst)

    gpu_dst = os.path.join(FW_SDM845, "a630_zap.mbn")
    atomic_copy(os.path.join(SRC_DIR, "qcdxkmsuc850.mbn"), gpu_dst)

    if shutil.which("gb2-firmware"):
        subprocess.run(["gb2-firmware", "check"], check=False)

    print("[W737 First Boot] Updating initramfs with Qualcomm firmware (LZ4)...")
    subprocess.run(["update-initramfs", "-u", "-k", "all"], env={**os.environ, "TMPDIR": "/tmp"}, check=True)
    if os.access("/etc/initramfs/post-update.d/99-w737-esp-sync", os.X_OK):
        subprocess.run(["/etc/initramfs/post-update.d/99-w737-esp-sync"], check=False)

    digest = h.hexdigest()
    with open(HASH_STAMP, "w", encoding="utf-8") as fh:
        fh.write(digest + "\n")
    with open(DONE_STAMP, "w", encoding="utf-8") as fh:
        fh.write(digest + "\n")
    with open(JUST_SYNCED_FLAG, "w", encoding="utf-8") as fh:
        fh.write("1\n")
    os.sync()

    print("[W737 First Boot] Firmware synced! Rebooting once to enable Adreno 630 + Android 13 Tablet...")
    subprocess.run(["systemctl", "--no-block", "reboot"], check=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
FWSYNC
chmod +x /usr/local/sbin/w737-firmware-sync

cat << 'FWSVC' > /etc/systemd/system/w737-firmware-sync.service
[Unit]
Description=Sync W737 Qualcomm firmware from ESP or read-only Windows DriverStore on first boot
After=local-fs.target boot-efi.mount
Before=getty@tty1.service w737-waydroid-init.service systemd-user-sessions.service
RequiresMountsFor=/boot/efi

[Service]
Type=oneshot
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/usr/local/sbin/w737-firmware-sync

[Install]
WantedBy=multi-user.target
FWSVC

cat << 'GROW' > /usr/local/sbin/w737-firstboot-growfs
#!/bin/sh
set -eu

[ -f /run/w737-fw-just-synced ] && exit 0
DONE="/var/lib/w737-growfs.done"
[ -f "$DONE" ] && exit 0

ROOT_SRC="$(findmnt -n -o SOURCE /)"
[ -b "$ROOT_SRC" ] || exit 0
PART_SYS="/sys/class/block/$(basename "$ROOT_SRC")"
PKNAME="$(lsblk -no pkname "$ROOT_SRC" | head -n 1)"
PARTNUM="$(cat "$PART_SYS/partition" 2>/dev/null || true)"

if [ -n "$PKNAME" ] && [ -n "$PARTNUM" ]; then
  sgdisk -e "/dev/$PKNAME" || true
  growpart "/dev/$PKNAME" "$PARTNUM" || true
  resize2fs "$ROOT_SRC" || true
fi

touch "$DONE"
systemctl disable w737-firstboot-growfs.service || true
GROW
chmod +x /usr/local/sbin/w737-firstboot-growfs

cat << 'GROWSVC' > /etc/systemd/system/w737-firstboot-growfs.service
[Unit]
Description=Expand root partition and ext4 filesystem in background
After=multi-user.target w737-firmware-sync.service
ConditionPathExists=!/var/lib/w737-growfs.done

[Service]
Type=simple
Nice=19
IOSchedulingClass=idle
ExecStart=/usr/local/sbin/w737-firstboot-growfs

[Install]
WantedBy=multi-user.target
GROWSVC

cat << 'UCMLINK' > /usr/local/sbin/w737-ucm-link
#!/bin/sh
set -eu
UCM_DIR="/usr/share/alsa/ucm2/conf.d/sdm845"
TEMPLATE="$UCM_DIR/SAMSUNGELECTRONICSCO.LTD.-GalaxyBook2-2.1-SM_W737YZSBTEL.conf"
[ -f "$TEMPLATE" ] || exit 0
[ -r /proc/asound/cards ] || exit 0

lname="$(sed -n "2s/^[[:space:]]*//p" /proc/asound/cards | tr "/" "_")"
if [ -n "$lname" ] && [ ! -e "$UCM_DIR/$lname.conf" ]; then
  ln -s "$(basename "$TEMPLATE")" "$UCM_DIR/$lname.conf" || true
fi
UCMLINK
chmod +x /usr/local/sbin/w737-ucm-link

cat << 'UCMSVC' > /etc/systemd/system/w737-ucm-link.service
[Unit]
Description=Link ALSA UCM2 profile for SM-W737PZ variant
After=sound.target
Before=alsa-restore.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/w737-ucm-link

[Install]
WantedBy=multi-user.target
UCMSVC

cat << 'PEPATCH' > /usr/local/sbin/w737-patch-vmlinuz-pe
#!/usr/bin/env python3
"""Clear NX_COMPAT and PE security directory on staged ARM64 vmlinuz for W737 UEFI."""
import struct
import sys


def main() -> int:
    if len(sys.argv) != 2:
        sys.stderr.write("Usage: w737-patch-vmlinuz-pe <path>\n")
        return 2
    path = sys.argv[1]
    with open(path, "rb") as fh:
        data = bytearray(fh.read())
    if len(data) < 0x100 or data[0:2] != b"MZ":
        raise RuntimeError(f"{path}: not an MZ/PE binary")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if pe + 176 > len(data) or data[pe:pe + 4] != b"PE\x00\x00":
        raise RuntimeError(f"{path}: invalid PE header at 0x{pe:x}")
    machine = struct.unpack_from("<H", data, pe + 4)[0]
    magic = struct.unpack_from("<H", data, pe + 24)[0]
    if machine != 0xAA64 or magic != 0x020B:
        raise RuntimeError(f"{path}: unexpected PE machine=0x{machine:04x} magic=0x{magic:04x}")

    old_dll = struct.unpack_from("<H", data, pe + 94)[0]
    n_dir = struct.unpack_from("<I", data, pe + 132)[0]
    old_cert = struct.unpack_from("<II", data, pe + 168) if n_dir > 4 else (0, 0)

    struct.pack_into("<I", data, pe + 88, 0)
    struct.pack_into("<H", data, pe + 94, 0)
    if n_dir > 4:
        struct.pack_into("<II", data, pe + 168, 0, 0)

    with open(path, "wb") as fh:
        fh.write(data)
    print(
        f"w737-patch-vmlinuz-pe: patched {path} "
        f"(DllChar 0x{old_dll:04x}->0x0000, Cert 0x{old_cert[0]:x}/0x{old_cert[1]:x}->0/0)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PEPATCH
chmod +x /usr/local/sbin/w737-patch-vmlinuz-pe

mkdir -p /etc/initramfs/post-update.d /etc/kernel/postinst.d /etc/apt/apt.conf.d
cat << 'ESPSYNC' > /etc/initramfs/post-update.d/99-w737-esp-sync
#!/bin/sh
set -eu
ESP_BOOT="/boot/efi/w737-boot"
mountpoint -q /boot/efi || exit 0
mkdir -p "$ESP_BOOT"
LATEST_VMLINUZ="$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -n 1 || true)"
LATEST_INITRD="$(ls -1 /boot/initrd.img-* 2>/dev/null | sort -V | tail -n 1 || true)"
if [ -n "$LATEST_VMLINUZ" ]; then
  cp -f "$LATEST_VMLINUZ" "$ESP_BOOT/vmlinuz"
  if [ -x /usr/local/sbin/w737-patch-vmlinuz-pe ]; then
    /usr/local/sbin/w737-patch-vmlinuz-pe "$ESP_BOOT/vmlinuz"
  fi
fi
[ -n "$LATEST_INITRD" ] && cp -f "$LATEST_INITRD" "$ESP_BOOT/initrd.img"
exit 0
ESPSYNC
chmod +x /etc/initramfs/post-update.d/99-w737-esp-sync
ln -sf /etc/initramfs/post-update.d/99-w737-esp-sync /etc/kernel/postinst.d/zz-w737-esp-sync

cat << 'APTSYNC' > /etc/apt/apt.conf.d/99-w737-esp-sync
DPkg::Post-Invoke { "I=$(ls -1 /boot/initrd.img-* 2>/dev/null | sort -V | tail -n 1); V=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -n 1); if [ -n \"$I\" ] && [ \"$I\" -nt /boot/efi/w737-boot/initrd.img ] || [ -n \"$V\" ] && [ \"$V\" -nt /boot/efi/w737-boot/vmlinuz ]; then /etc/initramfs/post-update.d/99-w737-esp-sync; fi"; };
APTSYNC

echo "=== Installing Android 13 Waydroid init, Cage Kiosk, W737 Control, Button Daemon, and UFS Installer ==="
cat << EOF > /usr/local/sbin/w737-waydroid-init
#!/usr/bin/env bash
set -euo pipefail

if [[ -f /run/w737-fw-just-synced ]]; then
  exit 0
fi

if [[ ! -f /var/lib/waydroid/waydroid.cfg ]]; then
  echo "[W737 Waydroid] Initializing Android 13 (${WAYDROID_VARIANT}) from pre-baked images..."
  waydroid init -s "${WAYDROID_VARIANT}" -i /usr/share/waydroid-extra/images -f
fi

PROP_FILE="/var/lib/waydroid/waydroid_base.prop"
touch "\${PROP_FILE}"
python3 - "\${PROP_FILE}" << 'PYPROP'
from pathlib import Path
import sys

p = Path(sys.argv[1])
lines = p.read_text(encoding="utf-8").splitlines() if p.exists() else []
desired = {
    "ro.sf.lcd_density": "240",
    "persist.waydroid.multi_windows": "false",
    "persist.waydroid.uevent": "false",
    "persist.waydroid.cursor_on_subsurface": "true",
    "persist.waydroid.width_padding": "0",
    "persist.waydroid.height_padding": "0",
}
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
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PYPROP

systemctl start waydroid-container.service
EOF
chmod +x /usr/local/sbin/w737-waydroid-init

cat << 'WDINITSVC' > /etc/systemd/system/w737-waydroid-init.service
[Unit]
Description=Initialize pre-baked Android 13 Waydroid container and tablet props
After=local-fs.target systemd-udev-settle.service w737-firmware-sync.service
Wants=systemd-udev-settle.service
Before=getty@tty1.service

[Service]
Type=oneshot
RemainAfterExit=yes
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/usr/local/sbin/w737-waydroid-init

[Install]
WantedBy=multi-user.target
WDINITSVC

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

mkdir -p /etc/systemd/system/getty@tty1.service.d
cat << 'AUTOLOGIN' > /etc/systemd/system/getty@tty1.service.d/autologin.conf
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin tablet --noclear %I $TERM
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

cat << 'DEVCTRL' > /usr/local/sbin/w737-device-control
#!/usr/bin/env python3
"""Material You tablet control panel & JSON API for Galaxy Book2 Android 13 host controls."""
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pwd
import re
import subprocess
from urllib.parse import urlparse

PORT = 8737
BRIGHTNESS_SAVE = Path("/run/w737-saved-brightness")


def client_allowed(addr: str) -> bool:
    if addr.startswith("::ffff:"):
        addr = addr[7:]
    return addr.startswith("127.") or addr.startswith("192.168.240.")


def run_cmd(args: list[str], timeout: int = 12, env: dict[str, str] | None = None) -> tuple[int, str, str]:
    try:
        res = subprocess.run(
            args,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
            env=env,
        )
        return res.returncode, res.stdout.strip(), res.stderr.strip()
    except subprocess.TimeoutExpired:
        return 124, "", "Command timed out"
    except OSError as exc:
        return 127, "", str(exc)


def tablet_env() -> dict[str, str]:
    env = dict(os.environ)
    try:
        pw = pwd.getpwnam("tablet")
        env["XDG_RUNTIME_DIR"] = f"/run/user/{pw.pw_uid}"
    except KeyError:
        pass
    return env


def run_tablet_wpctl(args: list[str]) -> tuple[int, str, str]:
    try:
        pw = pwd.getpwnam("tablet")
        runtime_dir = f"/run/user/{pw.pw_uid}"
        cmd = [
            "su",
            "-s",
            "/bin/sh",
            "tablet",
            "-c",
            f"XDG_RUNTIME_DIR={runtime_dir} wpctl " + " ".join(args),
        ]
        return run_cmd(cmd, timeout=5)
    except KeyError:
        return 1, "", "tablet user not found"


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


def get_brightness_pct() -> int:
    bl = find_backlight()
    if not bl:
        return -1
    try:
        cur = int((bl / "brightness").read_text().strip())
        mx = int((bl / "max_brightness").read_text().strip())
        return max(0, min(100, round(cur * 100 / mx))) if mx > 0 else 0
    except OSError:
        return -1


def set_brightness_pct(pct: int) -> int:
    bl = find_backlight()
    if not bl:
        raise RuntimeError("No backlight sysfs device found")
    mx = int((bl / "max_brightness").read_text().strip())
    pct = max(2, min(100, int(pct)))
    val = max(1, round(mx * pct / 100))
    (bl / "brightness").write_text(f"{val}\n", encoding="utf-8")
    BRIGHTNESS_SAVE.write_text(f"{val}\n", encoding="utf-8")
    return pct


def get_volume_state() -> dict[str, object]:
    rc, out, _ = run_tablet_wpctl(["get-volume", "@DEFAULT_AUDIO_SINK@"])
    if rc != 0:
        return {"percent": 50, "muted": False, "ok": False}
    m = re.search(r"Volume:\s*([0-9.]+)", out)
    pct = round(float(m.group(1)) * 100) if m else 50
    muted = "[MUTED]" in out
    return {"percent": pct, "muted": muted, "ok": True}


def get_wifi_status() -> dict[str, object]:
    _, out, _ = run_cmd(["nmcli", "-t", "-f", "TYPE,STATE,CONNECTION", "dev"])
    state = "disconnected"
    conn = ""
    for line in out.splitlines():
        parts = line.split(":", 2)
        if len(parts) >= 2 and parts[0] == "wifi":
            state = parts[1]
            conn = parts[2] if len(parts) > 2 else ""
            break
    _, ip_out, _ = run_cmd(["hostname", "-I"])
    ips = [x for x in ip_out.split() if not x.startswith("192.168.240.") and ":" not in x]
    return {"state": state, "ssid": conn, "ip": ips[0] if ips else (ip_out.split()[0] if ip_out else "")}


def connect_wifi_network(ssid: str, pw: str = "") -> dict[str, object]:
    ssid = str(ssid or "").strip()
    pw = str(pw or "")
    if not ssid:
        return {"ok": False, "error": "missing ssid"}
    if not pw:
        rc, out, err = run_cmd(["nmcli", "connection", "up", "id", ssid], timeout=25)
        if rc == 0:
            return {"ok": True, "out": out, "error": err}
        rc2, out2, err2 = run_cmd(["nmcli", "dev", "wifi", "connect", ssid], timeout=25)
        return {"ok": rc2 == 0, "out": out2 or out, "error": err2 or err}
    rc, out, err = run_cmd(["nmcli", "dev", "wifi", "connect", ssid, "password", pw], timeout=25)
    if rc == 0:
        return {"ok": True, "out": out, "error": err}
    run_cmd(["nmcli", "connection", "delete", "id", ssid], timeout=8)
    rc2, out2, err2 = run_cmd(
        [
            "nmcli", "connection", "add",
            "type", "wifi",
            "ifname", "wlan0",
            "con-name", ssid,
            "ssid", ssid,
            "wifi-sec.key-mgmt", "wpa-psk",
            "wifi-sec.psk", pw,
        ],
        timeout=15,
    )
    if rc2 == 0:
        rc3, out3, err3 = run_cmd(["nmcli", "connection", "up", "id", ssid], timeout=25)
        return {"ok": rc3 == 0, "out": out3 or out2, "error": err3 or err2}
    return {"ok": False, "out": out2 or out, "error": err2 or err}


def scan_wifi() -> list[dict[str, object]]:
    run_cmd(["nmcli", "dev", "wifi", "rescan"], timeout=10)
    _, out, _ = run_cmd(["nmcli", "-t", "-f", "IN-USE,SSID,SIGNAL,SECURITY", "dev", "wifi", "list"])
    nets: dict[str, dict[str, object]] = {}
    for line in out.splitlines():
        parts = line.split(":")
        if len(parts) < 4:
            continue
        in_use, ssid, sig, sec = parts[0] == "*", parts[1], parts[2], parts[3]
        if not ssid:
            continue
        sig_i = int(sig) if sig.isdigit() else 0
        if ssid not in nets or in_use or sig_i > int(nets[ssid]["signal"]):
            nets[ssid] = {"active": in_use, "ssid": ssid, "signal": sig_i, "security": sec}
    return sorted(nets.values(), key=lambda x: (not bool(x["active"]), -int(x["signal"])))


def get_bt_devices() -> dict[str, object]:
    _, show, _ = run_cmd(["bluetoothctl", "show"])
    powered = "Powered: yes" in show
    _, paired_out, _ = run_cmd(["bluetoothctl", "devices", "Paired"])
    _, all_out, _ = run_cmd(["bluetoothctl", "devices"])
    paired_macs = set()
    for line in paired_out.splitlines():
        if line.startswith("Device "):
            paired_macs.add(line.split()[1])
    devices = []
    for line in all_out.splitlines():
        if not line.startswith("Device "):
            continue
        parts = line.split(" ", 2)
        if len(parts) < 3:
            continue
        mac, name = parts[1], parts[2]
        _, info, _ = run_cmd(["bluetoothctl", "info", mac])
        devices.append({
            "mac": mac,
            "name": name,
            "paired": mac in paired_macs,
            "connected": "Connected: yes" in info,
        })
    devices.sort(key=lambda d: (not d["connected"], not d["paired"], d["name"].lower()))
    return {"powered": powered, "devices": devices}


def get_battery() -> dict[str, object]:
    base = Path("/sys/class/power_supply")
    if not base.is_dir():
        return {}
    for e in sorted(base.iterdir()):
        try:
            if (e / "type").read_text().strip() == "Battery":
                cap = int((e / "capacity").read_text().strip())
                st = (e / "status").read_text().strip()
                return {"capacity": cap, "status": st}
        except OSError:
            continue
    return {}


HTML_PAGE = """<!DOCTYPE html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<meta name="theme-color" content="#121318">
<link rel="manifest" href="/manifest.json">
<title>W737 Control</title>
<style>
  :root {
    --bg:#121318; --card:#1d1f27; --card2:#262934; --text:#e6e8f0;
    --muted:#a1a7b8; --accent:#a8c7fa; --accent-fg:#0b2347; --danger:#f2b8b5;
  }
  * { box-sizing:border-box; -webkit-tap-highlight-color:transparent; }
  body { margin:0; padding:18px; font-family:system-ui,-apple-system,sans-serif; background:var(--bg); color:var(--text); }
  .wrap { max-width:900px; margin:0 auto; display:grid; gap:14px; }
  .hdr { display:flex; justify-content:space-between; align-items:center; flex-wrap:wrap; gap:10px; }
  .title { font-size:24px; font-weight:700; }
  .pill { background:var(--card2); padding:8px 14px; border-radius:999px; font-size:14px; color:var(--accent); }
  .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(300px,1fr)); gap:14px; }
  .card { background:var(--card); border-radius:24px; padding:18px; display:flex; flex-direction:column; gap:12px; }
  .card h2 { margin:0; font-size:18px; display:flex; justify-content:space-between; align-items:center; }
  input[type=range] { width:100%; height:36px; accent-color:var(--accent); }
  input[type=password], input[type=text] {
    width:100%; padding:12px 14px; border-radius:14px; border:1px solid #3c404d;
    background:var(--bg); color:var(--text); font-size:16px;
  }
  button {
    border:0; border-radius:16px; padding:12px 16px; font-size:15px; font-weight:600;
    background:var(--card2); color:var(--text); cursor:pointer;
  }
  button.pri { background:var(--accent); color:var(--accent-fg); }
  button.dang { background:#4b2325; color:var(--danger); }
  .row { display:flex; gap:10px; flex-wrap:wrap; align-items:center; }
  .list { display:flex; flex-direction:column; gap:8px; max-height:260px; overflow:auto; }
  .item {
    background:var(--card2); border-radius:16px; padding:12px 14px;
    display:flex; justify-content:space-between; align-items:center; gap:10px;
  }
  .sub { font-size:13px; color:var(--muted); }
</style>
</head>
<body>
<div class="wrap">
  <div class="hdr">
    <div class="title">Galaxy Book2 W737 Control</div>
    <div class="pill" id="sysPill">Đang tải...</div>
  </div>

  <div class="grid">
    <div class="card">
      <h2><span>Độ sáng AMOLED</span><span id="brVal">--%</span></h2>
      <input id="brRange" type="range" min="2" max="100" value="60">
      <h2><span>Âm lượng</span><span id="volVal">--%</span></h2>
      <input id="volRange" type="range" min="0" max="100" value="50">
      <div class="row">
        <button id="muteBtn">Tắt / Bật tiếng</button>
        <button onclick="pwr('screen_off')">Tắt màn hình</button>
      </div>
    </div>

    <div class="card">
      <h2><span>Nguồn & Khởi động</span></h2>
      <div class="sub">Chuyển sang Windows 11 khi cần xuất màn hình rời USB-C hoặc dùng app Windows.</div>
      <div class="row">
        <button class="pri" onclick="pwr('reboot_windows')">Chuyển sang Windows 11</button>
        <button onclick="pwr('reboot')">Khởi động lại</button>
        <button class="dang" onclick="pwr('shutdown')">Tắt máy</button>
      </div>
    </div>

    <div class="card">
      <h2><span>Wi-Fi</span><button onclick="loadWifi()">Quét lại</button></h2>
      <div class="sub" id="wifiStatus">...</div>
      <div class="list" id="wifiList"></div>
      <div id="wifiForm" style="display:none;gap:8px;flex-direction:column;">
        <div class="sub" id="wifiTarget"></div>
        <input id="wifiPass" type="password" placeholder="Mật khẩu Wi-Fi (để trống nếu mạng đã lưu / mạng mở)">
        <div class="row">
          <button class="pri" onclick="connectWifi()">Kết nối</button>
          <button onclick="document.getElementById('wifiForm').style.display='none'">Hủy</button>
        </div>
      </div>
    </div>

    <div class="card">
      <h2><span>Bluetooth</span><div class="row"><button id="btToggleBtn" onclick="toggleBt()">Bật/Tắt</button><button onclick="scanBt()">Quét</button></div></h2>
      <div class="sub" id="btStatus">...</div>
      <div class="list" id="btList"></div>
    </div>
  </div>
</div>

<script>
let selectedSsid = "";
let btPowered = false;

async function api(url, method="GET", body=null) {
  const opt = { method, headers: {} };
  if (body) { opt.headers["Content-Type"] = "application/json"; opt.body = JSON.stringify(body); }
  const r = await fetch(url, opt);
  return await r.json();
}

async function refreshStatus() {
  const s = await api("/api/status");
  if (s.brightness >= 0) {
    document.getElementById("brRange").value = s.brightness;
    document.getElementById("brVal").textContent = s.brightness + "%";
  }
  document.getElementById("volRange").value = s.volume.percent;
  document.getElementById("volVal").textContent = s.volume.percent + "%" + (s.volume.muted ? " (Im lặng)" : "");
  document.getElementById("wifiStatus").textContent =
    s.wifi.ssid ? ("Đang kết nối: " + s.wifi.ssid + (s.wifi.ip ? " (" + s.wifi.ip + ")" : "")) : ("Trạng thái: " + s.wifi.state);
  const bat = s.battery.capacity !== undefined ? (s.battery.capacity + "% (" + s.battery.status + ")") : "";
  document.getElementById("sysPill").textContent = bat || "W737";
  btPowered = !!s.bluetooth.powered;
  document.getElementById("btStatus").textContent = btPowered ? "Đang bật" : "Đang tắt";
  renderBt(s.bluetooth.devices || []);
}

async function loadWifi() {
  document.getElementById("wifiList").innerHTML = "<div class='sub'>Đang quét Wi-Fi...</div>";
  const r = await api("/api/wifi/scan");
  const el = document.getElementById("wifiList");
  el.innerHTML = "";
  (r.networks || []).forEach(n => {
    const d = document.createElement("div");
    d.className = "item";
    d.innerHTML = `<div><div>${n.ssid}</div><div class='sub'>Tín hiệu ${n.signal}% • ${n.security || "Mở"}</div></div>`;
    const b = document.createElement("button");
    b.textContent = n.active ? "Đang dùng" : "Chọn";
    if (n.active) b.className = "pri";
    b.onclick = () => {
      selectedSsid = n.ssid;
      document.getElementById("wifiTarget").textContent = "Kết nối tới: " + n.ssid;
      document.getElementById("wifiPass").value = "";
      document.getElementById("wifiForm").style.display = "flex";
    };
    d.appendChild(b);
    el.appendChild(d);
  });
}

async function connectWifi() {
  const pw = document.getElementById("wifiPass").value;
  document.getElementById("wifiStatus").textContent = "Đang kết nối " + selectedSsid + "...";
  const r = await api("/api/wifi/connect", "POST", { ssid: selectedSsid, password: pw });
  document.getElementById("wifiForm").style.display = "none";
  alert(r.ok ? ("Đã kết nối " + selectedSsid) : ("Lỗi: " + (r.error || "Không kết nối được")));
  refreshStatus();
  loadWifi();
}

function renderBt(devs) {
  const el = document.getElementById("btList");
  el.innerHTML = "";
  devs.forEach(dev => {
    const d = document.createElement("div");
    d.className = "item";
    d.innerHTML = `<div><div>${dev.name}</div><div class='sub'>${dev.mac} • ${dev.connected ? "Đã kết nối" : (dev.paired ? "Đã ghép đôi" : "Mới")}</div></div>`;
    const b = document.createElement("button");
    b.textContent = dev.connected ? "Ngắt" : "Kết nối";
    if (dev.connected) b.className = "dang"; else b.className = "pri";
    b.onclick = async () => {
      await api(dev.connected ? "/api/bt/disconnect" : "/api/bt/connect", "POST", { mac: dev.mac });
      refreshStatus();
    };
    d.appendChild(b);
    el.appendChild(d);
  });
}

async function toggleBt() {
  await api("/api/bt/power", "POST", { on: !btPowered });
  refreshStatus();
}

async function scanBt() {
  document.getElementById("btStatus").textContent = "Đang quét Bluetooth (6s)...";
  await api("/api/bt/scan", "POST", {});
  refreshStatus();
}

async function pwr(action) {
  if (action !== "screen_off" && !confirm("Xác nhận thực hiện: " + action + "?")) return;
  await api("/api/power", "POST", { action });
}

let brT = null;
document.getElementById("brRange").oninput = (e) => {
  const v = e.target.value;
  document.getElementById("brVal").textContent = v + "%";
  clearTimeout(brT);
  brT = setTimeout(() => api("/api/brightness", "POST", { percent: Number(v) }), 60);
};

let volT = null;
document.getElementById("volRange").oninput = (e) => {
  const v = e.target.value;
  document.getElementById("volVal").textContent = v + "%";
  clearTimeout(volT);
  volT = setTimeout(() => api("/api/volume", "POST", { percent: Number(v) }), 60);
};

document.getElementById("muteBtn").onclick = async () => {
  await api("/api/volume", "POST", { toggle_mute: true });
  refreshStatus();
};

refreshStatus();
loadWifi();
</script>
</body>
</html>
"""

MANIFEST_JSON = json.dumps({
    "name": "W737 Control",
    "short_name": "W737 Control",
    "start_url": "/",
    "display": "standalone",
    "background_color": "#121318",
    "theme_color": "#121318",
    "icons": [{"src": "/icon.svg", "sizes": "any", "type": "image/svg+xml"}],
})

ICON_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">'
    '<rect width="128" height="128" rx="28" fill="#1d1f27"/>'
    '<circle cx="64" cy="64" r="34" fill="#a8c7fa"/>'
    '<circle cx="64" cy="64" r="14" fill="#0b2347"/>'
    '</svg>'
)


class ControlHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: object) -> None:
        return

    def _send(self, code: int, ctype: str, data: bytes) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _send_json(self, code: int, obj: object) -> None:
        self._send(code, "application/json; charset=utf-8", json.dumps(obj).encode("utf-8"))

    def _read_json(self) -> dict:
        n = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(n) if n > 0 else b"{}"
        return json.loads(raw.decode("utf-8"))

    def _guard(self) -> bool:
        if not client_allowed(self.client_address[0]):
            self._send_json(HTTPStatus.FORBIDDEN, {"ok": False, "error": "forbidden client IP"})
            return False
        return True

    def do_GET(self) -> None:
        if not self._guard():
            return
        path = urlparse(self.path).path
        if path == "/":
            self._send(HTTPStatus.OK, "text/html; charset=utf-8", HTML_PAGE.encode("utf-8"))
        elif path == "/manifest.json":
            self._send(HTTPStatus.OK, "application/manifest+json", MANIFEST_JSON.encode("utf-8"))
        elif path == "/icon.svg":
            self._send(HTTPStatus.OK, "image/svg+xml", ICON_SVG.encode("utf-8"))
        elif path == "/api/status":
            self._send_json(HTTPStatus.OK, {
                "ok": True,
                "brightness": get_brightness_pct(),
                "volume": get_volume_state(),
                "wifi": get_wifi_status(),
                "bluetooth": get_bt_devices(),
                "battery": get_battery(),
            })
        elif path == "/api/wifi/scan":
            self._send_json(HTTPStatus.OK, {"ok": True, "networks": scan_wifi()})
        elif path == "/api/bt/devices":
            self._send_json(HTTPStatus.OK, {"ok": True, **get_bt_devices()})
        else:
            self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "not found"})

    def do_POST(self) -> None:
        if not self._guard():
            return
        path = urlparse(self.path).path
        try:
            body = self._read_json()
        except Exception as exc:
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": str(exc)})
            return

        if path == "/api/brightness":
            pct = set_brightness_pct(int(body.get("percent", 50)))
            self._send_json(HTTPStatus.OK, {"ok": True, "percent": pct})
        elif path == "/api/volume":
            if body.get("toggle_mute"):
                run_tablet_wpctl(["set-mute", "@DEFAULT_AUDIO_SINK@", "toggle"])
            else:
                pct = max(0, min(100, int(body.get("percent", 50))))
                run_tablet_wpctl(["set-volume", "-l", "1.0", "@DEFAULT_AUDIO_SINK@", f"{pct}%"])
            self._send_json(HTTPStatus.OK, {"ok": True, "volume": get_volume_state()})
        elif path == "/api/wifi/connect":
            ssid = str(body.get("ssid", "")).strip()
            pw = str(body.get("password", ""))
            res = connect_wifi_network(ssid, pw)
            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)
        elif path == "/api/wifi/disconnect":
            rc, out, err = run_cmd(["nmcli", "dev", "disconnect", "wlan0"])
            self._send_json(HTTPStatus.OK, {"ok": rc == 0, "out": out, "error": err})
        elif path == "/api/bt/power":
            on = bool(body.get("on", True))
            rc, out, err = run_cmd(["bluetoothctl", "power", "on" if on else "off"])
            self._send_json(HTTPStatus.OK, {"ok": rc == 0, "out": out, "error": err})
        elif path == "/api/bt/scan":
            run_cmd(["bluetoothctl", "--timeout", "6", "scan", "on"], timeout=10)
            self._send_json(HTTPStatus.OK, {"ok": True, **get_bt_devices()})
        elif path == "/api/bt/connect":
            mac = str(body.get("mac", "")).strip()
            if not re.fullmatch(r"[0-9A-Fa-f:]{17}", mac):
                self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "invalid mac"})
                return
            run_cmd(["bluetoothctl", "pair", mac], timeout=15)
            run_cmd(["bluetoothctl", "trust", mac], timeout=5)
            rc, out, err = run_cmd(["bluetoothctl", "connect", mac], timeout=15)
            self._send_json(HTTPStatus.OK, {"ok": rc == 0, "out": out, "error": err})
        elif path == "/api/bt/disconnect":
            mac = str(body.get("mac", "")).strip()
            rc, out, err = run_cmd(["bluetoothctl", "disconnect", mac], timeout=10)
            self._send_json(HTTPStatus.OK, {"ok": rc == 0, "out": out, "error": err})
        elif path == "/api/power":
            act = str(body.get("action", ""))
            if act == "screen_off":
                bl = find_backlight()
                if bl:
                    cur = (bl / "brightness").read_text().strip()
                    if cur.isdigit() and int(cur) > 0:
                        BRIGHTNESS_SAVE.write_text(cur + "\n", encoding="utf-8")
                    (bl / "brightness").write_text("0\n", encoding="utf-8")
                self._send_json(HTTPStatus.OK, {"ok": True})
            elif act == "reboot":
                self._send_json(HTTPStatus.OK, {"ok": True})
                subprocess.Popen(["systemctl", "reboot"])
            elif act == "shutdown":
                self._send_json(HTTPStatus.OK, {"ok": True})
                subprocess.Popen(["systemctl", "poweroff"])
            elif act == "reboot_windows":
                run_cmd(["grub-editenv", "/boot/efi/EFI/BOOT/grubenv", "set", "next_entry=2"])
                self._send_json(HTTPStatus.OK, {"ok": True})
                subprocess.Popen(["systemctl", "reboot"])
            else:
                self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "unknown action"})
        else:
            self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "not found"})


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), ControlHandler)
    srv.serve_forever()
DEVCTRL
chmod +x /usr/local/sbin/w737-device-control

cat << 'DEVCTRLSVC' > /etc/systemd/system/w737-device-control.service
[Unit]
Description=W737 Material You Device Control Web Panel (Wi-Fi / BT / Brightness / Power)
After=network.target NetworkManager.service bluetooth.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/w737-device-control
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
DEVCTRLSVC

cat << 'BTNDMN' > /usr/local/sbin/w737-button-daemon
#!/usr/bin/env python3
"""Handle Galaxy Book2 physical Power (short=screen toggle, long=poweroff) and Volume keys."""
from pathlib import Path
import pwd
import select
import subprocess
import time
from evdev import InputDevice, ecodes, list_devices

BRIGHTNESS_SAVE = Path("/run/w737-saved-brightness")
WATCH_KEYS = {ecodes.KEY_POWER, ecodes.KEY_VOLUMEUP, ecodes.KEY_VOLUMEDOWN}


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


def toggle_screen() -> None:
    bl = find_backlight()
    if not bl:
        return
    try:
        cur = int((bl / "brightness").read_text().strip())
        mx = int((bl / "max_brightness").read_text().strip())
    except OSError:
        return
    if cur > 0:
        BRIGHTNESS_SAVE.write_text(f"{cur}\n", encoding="utf-8")
        (bl / "brightness").write_text("0\n", encoding="utf-8")
    else:
        target = max(1, round(mx * 0.45))
        if BRIGHTNESS_SAVE.is_file():
            try:
                saved = int(BRIGHTNESS_SAVE.read_text().strip())
                target = max(saved, max(1, round(mx * 0.10)))
            except ValueError:
                pass
        (bl / "brightness").write_text(f"{min(mx, target)}\n", encoding="utf-8")


def adjust_volume(delta: str) -> None:
    try:
        pw = pwd.getpwnam("tablet")
        subprocess.run(
            [
                "su", "-s", "/bin/sh", "tablet", "-c",
                f"XDG_RUNTIME_DIR=/run/user/{pw.pw_uid} wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ {delta}",
            ],
            check=False,
            capture_output=True,
            timeout=3,
        )
    except Exception:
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

    while True:
        devs = open_key_devices()
        if not devs:
            time.sleep(2)
            continue
        rescan_at = time.monotonic() + 15.0
        try:
            while devs and time.monotonic() < rescan_at:
                timeout = 0.25 if power_down_at is not None else 2.0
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
                        if ev.type != ecodes.EV_KEY:
                            continue
                        if ev.code == ecodes.KEY_POWER:
                            if ev.value == 1:
                                power_down_at = time.monotonic()
                                long_triggered = False
                            elif ev.value == 0 and power_down_at is not None:
                                if not long_triggered and (time.monotonic() - power_down_at) < 1.5:
                                    toggle_screen()
                                power_down_at = None
                                long_triggered = False
                        elif ev.code == ecodes.KEY_VOLUMEUP and ev.value in (1, 2):
                            adjust_volume("5%+")
                        elif ev.code == ecodes.KEY_VOLUMEDOWN and ev.value in (1, 2):
                            adjust_volume("5%-")
        finally:
            for d in devs.values():
                try:
                    d.close()
                except OSError:
                    pass


if __name__ == "__main__":
    main()
BTNDMN
chmod +x /usr/local/sbin/w737-button-daemon

cat << 'BTNSVC' > /etc/systemd/system/w737-button-daemon.service
[Unit]
Description=W737 Hardware Button Daemon (Power screen toggle/poweroff + Volume keys)
After=systemd-udevd.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/w737-button-daemon
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
BTNSVC

cat << 'UFSINST' > /usr/local/sbin/w737-install-to-ufs
#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run as root: sudo w737-install-to-ufs" >&2
  exit 1
fi

ROOT_DEV="$(findmnt -n -o SOURCE /)"
SRC_DISK="/dev/$(lsblk -no pkname "${ROOT_DEV}" | head -n 1)"
TARGET_DISK="$(lsblk -bdnrpo NAME,SIZE,TYPE,MODEL | awk '$3=="disk" && $2 > 80000000000 && $0 ~ /KLUDG4U1EA/ {print $1}' | head -n 1)"

if [[ -z "${TARGET_DISK}" || ! -b "${TARGET_DISK}" ]]; then
  echo "ERROR: Main >80 GiB SAMSUNG KLUDG4U1EA UFS disk not found!" >&2
  lsblk -d -o NAME,SIZE,MODEL >&2
  exit 1
fi

if [[ "${SRC_DISK}" == "${TARGET_DISK}" ]]; then
  echo "ERROR: Already running from ${TARGET_DISK}!" >&2
  exit 1
fi

WIN_ESP_PART="${TARGET_DISK}1"
if [[ ! -b "${WIN_ESP_PART}" ]] || [[ "$(blkid -s TYPE -o value "${WIN_ESP_PART}" || true)" != "vfat" ]]; then
  echo "ERROR: Windows FAT32 EFI partition ${WIN_ESP_PART} not found on ${TARGET_DISK}!" >&2
  exit 1
fi
echo "Detected main UFS disk: ${TARGET_DISK} (Windows ESP: ${WIN_ESP_PART})"

echo "=== [1/6] Locating unallocated free space (>= 20 GiB) on ${TARGET_DISK} ==="
FREE_INFO="$(python3 - "${TARGET_DISK}" << 'FINDFREE'
import subprocess
import sys

disk = sys.argv[1]
res = subprocess.run(["parted", "-sm", disk, "unit", "s", "print", "free"], capture_output=True, text=True, check=True)
best = None
for line in res.stdout.splitlines():
    parts = line.rstrip(";").split(":")
    if len(parts) >= 5 and parts[4] == "free":
        start_s = int(parts[1].rstrip("s"))
        end_s = int(parts[2].rstrip("s"))
        size_s = int(parts[3].rstrip("s"))
        if best is None or size_s > best[2]:
            best = (start_s, end_s, size_s)

# UFS uses 4096-byte logical sectors: 20 GiB = 20 * 1024^3 / 4096 = 5242880 sectors (or 41943040 for 512B)
ssz = int(subprocess.check_output(["blockdev", "--getss", disk], text=True).strip())
min_sectors = (20 * 1024 * 1024 * 1024) // ssz
if best is None or best[2] < min_sectors:
    avail_gb = (best[2] * ssz / (1024 ** 3)) if best else 0.0
    raise SystemExit(f"ERROR: Need >= 20 GiB unallocated space on {disk}, largest free gap is {avail_gb:.2f} GiB")

# Align start to 1 MiB boundary and reserve 512 MiB for EFI
align = max(1, (1024 * 1024) // ssz)
efi_sectors = (512 * 1024 * 1024) // ssz
start_aligned = ((best[0] + align - 1) // align) * align
efi_end = start_aligned + efi_sectors - 1
root_start = efi_end + 1
root_end = (best[1] // align) * align - 1
if root_end <= root_start + align:
    raise SystemExit("ERROR: Free region too small after alignment")
print(f"{start_aligned} {efi_end} {root_start} {root_end}")
FINDFREE
)"

read -r EFI_START EFI_END ROOT_START ROOT_END <<< "${FREE_INFO}"
echo "Found clean unallocated gap: EFI=${EFI_START}..${EFI_END}, ROOT=${ROOT_START}..${ROOT_END}"

BEFORE_PARTS="$(lsblk -nrpo NAME,TYPE "${TARGET_DISK}" | awk '$2=="part"{print $1}' | sort)"

sgdisk \
  --new=0:"${EFI_START}:${EFI_END}" --typecode=0:ef00 --change-name=0:W737A_EFI \
  --new=0:"${ROOT_START}:${ROOT_END}" --typecode=0:8300 --change-name=0:W737_ANDROID \
  "${TARGET_DISK}"
partprobe "${TARGET_DISK}" || true
udevadm settle || true
sleep 2

NEW_PARTS="$(comm -13 <(printf '%s\n' "${BEFORE_PARTS}") <(lsblk -nrpo NAME,TYPE "${TARGET_DISK}" | awk '$2=="part"{print $1}' | sort))"
UFS_EFI_PART="$(printf '%s\n' "${NEW_PARTS}" | sed -n '1p')"
UFS_ROOT_PART="$(printf '%s\n' "${NEW_PARTS}" | sed -n '2p')"

if [[ ! -b "${UFS_EFI_PART}" || ! -b "${UFS_ROOT_PART}" ]]; then
  echo "ERROR: Newly created partitions did not appear cleanly (${UFS_EFI_PART:-?} / ${UFS_ROOT_PART:-?})." >&2
  exit 1
fi
echo "Created UFS EFI=${UFS_EFI_PART}, UFS ROOT=${UFS_ROOT_PART}"

echo "=== [2/6] Formatting new UFS partitions ==="
mkfs.vfat -F 32 -n W737A_EFI "${UFS_EFI_PART}"
mkfs.ext4 -F -L W737_ANDROID "${UFS_ROOT_PART}"

UFS_EFI_UUID="$(blkid -s UUID -o value "${UFS_EFI_PART}")"
UFS_ROOT_UUID="$(blkid -s UUID -o value "${UFS_ROOT_PART}")"

UFS_MNT="/mnt/w737-ufs-install"
WIN_ESP_MNT="/mnt/w737-win-esp"
cleanup_ufs() {
  set +e
  umount -lf "${WIN_ESP_MNT}" 2>/dev/null || true
  umount -lf "${UFS_MNT}/boot/efi" 2>/dev/null || true
  umount -lf "${UFS_MNT}" 2>/dev/null || true
}
trap cleanup_ufs EXIT

mkdir -p "${UFS_MNT}" "${WIN_ESP_MNT}"
mount "${UFS_ROOT_PART}" "${UFS_MNT}"
mkdir -p "${UFS_MNT}/boot/efi"
mount "${UFS_EFI_PART}" "${UFS_MNT}/boot/efi"

echo "=== [3/6] Copying Android 13 Tablet rootfs & firmware to UFS ==="
rsync -aAXH \
  --exclude='/boot/efi/*' \
  --exclude='/dev/*' \
  --exclude='/proc/*' \
  --exclude='/sys/*' \
  --exclude='/run/*' \
  --exclude='/tmp/*' \
  --exclude='/mnt/*' \
  --exclude='/media/*' \
  --exclude='/lost+found' \
  / "${UFS_MNT}/"

mkdir -p "${UFS_MNT}/dev" "${UFS_MNT}/proc" "${UFS_MNT}/sys" "${UFS_MNT}/run" "${UFS_MNT}/tmp"
chmod 1777 "${UFS_MNT}/tmp"

mkdir -p "${UFS_MNT}/boot/efi/w737-boot" "${UFS_MNT}/boot/efi/EFI/BOOT" "${UFS_MNT}/boot/efi/W737_FIRMWARE" "${UFS_MNT}/boot/grub"
cp -a /boot/efi/w737-boot/. "${UFS_MNT}/boot/efi/w737-boot/"
if [[ -d /boot/efi/W737_FIRMWARE ]]; then
  cp -a /boot/efi/W737_FIRMWARE/. "${UFS_MNT}/boot/efi/W737_FIRMWARE/"
fi
echo "${UFS_ROOT_UUID}" > "${UFS_MNT}/boot/efi/w737-android-ufs.marker"

cat << EOF > "${UFS_MNT}/etc/fstab"
UUID=${UFS_ROOT_UUID} / ext4 defaults,noatime 0 1
UUID=${UFS_EFI_UUID} /boot/efi vfat umask=0077,nofail 0 1
EOF

echo "=== [4/6] Writing UFS GRUB config (Entry 0=Android 13 Dual-USB-C, 1=Safe Mode, 2=Windows 11) ==="
grub-editenv "${UFS_MNT}/boot/efi/EFI/BOOT/grubenv" create

cat << EOF > "${UFS_MNT}/boot/efi/EFI/BOOT/grub.cfg"
insmod part_gpt
insmod fat
insmod efi_gop
insmod fdt
insmod linux
insmod chain
insmod search_fs_file
insmod loadenv

terminal_output console
set pager=1
set timeout=3
set default=0

search --no-floppy --file --set=root /w737-android-ufs.marker
if [ -s (\$root)/EFI/BOOT/grubenv ]; then
    load_env -f (\$root)/EFI/BOOT/grubenv
    if [ -n "\${next_entry}" ]; then
        set default="\${next_entry}"
        set next_entry=
        save_env -f (\$root)/EFI/BOOT/grubenv next_entry
    fi
fi

menuentry "1. Android 13 Tablet - Galaxy Book2 W737 (Dual USB-C Hotplug)" {
    linux /w737-boot/vmlinuz root=UUID=${UFS_ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto mem_sleep_default=s2idle gb2entry=display systemd.mask=gb2-touch-power.service quiet loglevel=0 systemd.show_status=false vt.global_cursor_default=0 console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/w737-hotplug.dtb
}

menuentry "2. Android 13 Tablet - Safe Mode + Debug F9" {
    linux /w737-boot/vmlinuz root=UUID=${UFS_ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc mem_sleep_default=s2idle loglevel=7 ignore_loglevel systemd.debug-shell=1 gb2kmsg console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/w737-stock119.dtb
}

menuentry "3. Windows 11 ARM" {
    insmod part_gpt
    insmod fat
    insmod chain
    search --no-floppy --file --set=win_esp /EFI/Microsoft/Boot/bootmgfw.efi
    chainloader (\$win_esp)/EFI/Microsoft/Boot/bootmgfw.efi
}
EOF
cp -f "${UFS_MNT}/boot/efi/EFI/BOOT/grub.cfg" "${UFS_MNT}/boot/grub/grub.cfg"

echo "=== [5/6] Installing standalone GRUB chainloader onto ${WIN_ESP_PART}:\\EFI\\w737android\\BOOTAA64.EFI ==="
cat << 'UFSEMBED' > /tmp/w737-ufs-embed.cfg
insmod part_gpt
insmod fat
insmod efi_gop
insmod chain
insmod search_fs_file
insmod configfile
insmod normal
terminal_output console
search --no-floppy --file --set=esp /w737-android-ufs.marker
set root=$esp
configfile /EFI/BOOT/grub.cfg
UFSEMBED

grub-mkstandalone \
  --format=arm64-efi \
  --locales="" \
  --themes="" \
  --fonts="" \
  --output="${UFS_MNT}/boot/efi/EFI/BOOT/BOOTAA64.EFI" \
  "boot/grub/grub.cfg=/tmp/w737-ufs-embed.cfg"

mount "${WIN_ESP_PART}" "${WIN_ESP_MNT}"
mkdir -p "${WIN_ESP_MNT}/EFI/w737android"
cp -f "${UFS_MNT}/boot/efi/EFI/BOOT/BOOTAA64.EFI" "${WIN_ESP_MNT}/EFI/w737android/BOOTAA64.EFI"
rm -f /tmp/w737-ufs-embed.cfg
sync

cleanup_ufs
trap - EXIT

echo ""
echo "=================================================================="
echo " Android 13 Tablet installed cleanly onto UFS!"
echo " Next step: boot Windows 11 ARM once, open PowerShell (Admin), run:"
echo '   bcdedit /copy '\''{bootmgr}'\'' /d "Android 13 Tablet"'
echo '   bcdedit /set '\''{PASTE-NEW-GUID}'\'' path \EFI\w737android\BOOTAA64.EFI'
echo '   bcdedit /set '\''{fwbootmgr}'\'' displayorder '\''{PASTE-NEW-GUID}'\'' /addfirst'
echo "=================================================================="
UFSINST
chmod +x /usr/local/sbin/w737-install-to-ufs

systemctl enable \
  w737-firmware-sync.service \
  w737-firstboot-growfs.service \
  w737-ucm-link.service \
  w737-waydroid-init.service \
  w737-device-control.service \
  w737-button-daemon.service \
  systemd-timesyncd.service \
  NetworkManager.service \
  bluetooth.service \
  ssh.service

systemctl disable NetworkManager-wait-online.service || true
systemctl disable iio-sensor-proxy.service 2>/dev/null || true
systemctl mask iio-sensor-proxy.service 2>/dev/null || true
mkdir -p /etc/NetworkManager/conf.d /etc/systemd/journald.conf.d
cat << 'NMWIFI' > /etc/NetworkManager/conf.d/99-w737-wifi-powersave.conf
[connection]
wifi.powersave = 3
NMWIFI
cat << 'JRNCONF' > /etc/systemd/journald.conf.d/99-w737-compact.conf
[Journal]
SystemMaxUse=32M
RuntimeMaxUse=16M
ForwardToSyslog=no
JRNCONF
if [[ -e /usr/lib/systemd/system/networking.service || -e /lib/systemd/system/networking.service ]]; then
  systemctl disable networking.service || true
fi

depmod -a "${KVER}"
TMPDIR=/tmp update-initramfs -u -k "${KVER}"

lsinitramfs "/boot/initrd.img-${KVER}" > /tmp/initrd-list.txt
for pat in nvmem[-_]qfprom phy[-_]qcom[-_]qusb2 phy[-_]qcom[-_]qmp[-_]combo phy[-_]qcom[-_]qmp[-_]usb dwc3[-_]qcom xhci[-_]plat[-_]hcd sd_mod usb[-_]storage usbhid qcom[-_]rpmh[-_]regulator gb2_usbc; do
  if ! grep -Eq "${pat}\.ko" /tmp/initrd-list.txt; then
    echo "ERROR: Required initramfs module matching ${pat} missing from initrd.img-${KVER}" >&2
    rm -f /tmp/initrd-list.txt
    exit 1
  fi
done
rm -f /tmp/initrd-list.txt

mkdir -p /boot/efi/w737-boot /boot/efi/EFI/BOOT /boot/efi/W737_FIRMWARE /boot/grub
cp -f "/boot/vmlinuz-${KVER}" /boot/efi/w737-boot/vmlinuz
/usr/local/sbin/w737-patch-vmlinuz-pe /boot/efi/w737-boot/vmlinuz
cp -f "/boot/initrd.img-${KVER}" /boot/efi/w737-boot/initrd.img
cp -f /boot/dtb/w737-hotplug.dtb /boot/efi/w737-boot/w737-hotplug.dtb
cp -f /boot/dtb/w737-stock119.dtb /boot/efi/w737-boot/w737-stock119.dtb
cp -f /boot/dtb/w737-safe.dtb /boot/efi/w737-boot/w737-safe.dtb
cp -f /boot/dtb/sdm850-samsung-w737-mainline.dtb /boot/efi/w737-boot/sdm850-samsung-w737-mainline.dtb

cat << 'EMBEDCFG' > /tmp/grub-standalone-embed.cfg
insmod part_gpt
insmod fat
insmod efi_gop
insmod chain
insmod search_fs_file
insmod configfile
insmod normal
terminal_output console
echo "Android 13 W737 GRUB starting..."
search --no-floppy --file --set=esp /EFI/BOOT/grub.cfg
set root=$esp
configfile /EFI/BOOT/grub.cfg
EMBEDCFG

grub-mkstandalone \
  --format=arm64-efi \
  --locales="" \
  --themes="" \
  --fonts="" \
  --output=/boot/efi/EFI/BOOT/BOOTAA64.EFI \
  "boot/grub/grub.cfg=/tmp/grub-standalone-embed.cfg"
rm -f /tmp/grub-standalone-embed.cfg

grub-editenv /boot/efi/EFI/BOOT/grubenv create

cat << EOF > /boot/efi/EFI/BOOT/grub.cfg
insmod part_gpt
insmod fat
insmod efi_gop
insmod fdt
insmod linux
insmod chain
insmod search_fs_file
insmod loadenv

terminal_output console
set pager=1
set timeout=5
set default=0

search --no-floppy --file --set=root /w737-boot/vmlinuz
if [ -s (\$root)/EFI/BOOT/grubenv ]; then
    load_env -f (\$root)/EFI/BOOT/grubenv
    if [ -n "\${next_entry}" ]; then
        set default="\${next_entry}"
        set next_entry=
        save_env -f (\$root)/EFI/BOOT/grubenv next_entry
    fi
fi

menuentry "1. Android 13 Tablet - Galaxy Book2 W737 (USB-Boot Safe)" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc usbcore.autosuspend=-1 mem_sleep_default=s2idle gb2entry=display systemd.mask=gb2-touch-power.service quiet loglevel=3 console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/w737-stock119.dtb
}

menuentry "2. Android 13 Tablet - Galaxy Book2 W737 (Dual USB-C Hotplug)" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto mem_sleep_default=s2idle gb2entry=display systemd.mask=gb2-touch-power.service quiet loglevel=3 console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/w737-hotplug.dtb
}

menuentry "3. Windows 11 ARM" {
    insmod part_gpt
    insmod fat
    insmod chain
    search --no-floppy --file --set=win_esp /EFI/Microsoft/Boot/bootmgfw.efi
    chainloader (\$win_esp)/EFI/Microsoft/Boot/bootmgfw.efi
}

menuentry "4. Android 13 Tablet - Safe Mode + Debug F9" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc mem_sleep_default=s2idle usbcore.autosuspend=-1 loglevel=7 ignore_loglevel systemd.debug-shell=1 gb2kmsg console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/w737-stock119.dtb
}
EOF
cp -f /boot/efi/EFI/BOOT/grub.cfg /boot/grub/grub.cfg

cat << 'FWREADME' > /boot/efi/W737_FIRMWARE/README.txt
On first boot on your Galaxy Book2 (SM-W737), w737-firmware-sync automatically
extracts the 11 Qualcomm firmware blobs read-only from your internal Windows
DriverStore into this folder and /lib/firmware.
You may also populate this folder manually via scripts\copy-w737-firmware.ps1.
FWREADME

rm -f /usr/sbin/policy-rc.d /tmp/gb2-hw.zip
rm -rf /tmp/gb2-hw-unzip
apt-get clean
rm -rf /var/lib/apt/lists/*
ldconfig
systemd-hwdb update || true
journalctl --update-catalog || true
touch /etc/.updated /var/.updated
CHROOTEOF
chmod +x "${ROOT_MNT}/tmp/chroot-setup.sh"

echo "=== Running chroot installation ==="
chroot "${ROOT_MNT}" /usr/bin/env \
  WAYDROID_VARIANT="${WAYDROID_VARIANT}" \
  GALAXYBOOK2_LINUX_SHA="${GALAXYBOOK2_LINUX_SHA}" \
  ROOT_UUID="${ROOT_UUID}" \
  /bin/bash -euxo pipefail /tmp/chroot-setup.sh

rm -f "${ROOT_MNT}/tmp/chroot-setup.sh"

echo "=== Pre-downloading LineageOS 20 (Android 13) ARM64 ${WAYDROID_VARIANT} images ==="
rm -rf "${DL_DIR}"
mkdir -p "${DL_DIR}" "${ROOT_MNT}/usr/share/waydroid-extra/images"

python3 - "${WAYDROID_VARIANT}" "${DL_DIR}" << 'WAYDROID_OTA'
import json
import os
import sys
import urllib.request

variant = sys.argv[1]
dl_dir = sys.argv[2]

feeds = {
    "system": f"https://ota.waydro.id/system/lineage/waydroid_arm64/{variant}.json",
    "vendor": "https://ota.waydro.id/vendor/waydroid_arm64/MAINLINE.json",
}

for kind, url in feeds.items():
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    items = data.get("response") or []
    if not items:
        raise RuntimeError(f"Empty OTA response for {kind} from {url}")
    entry = items[0]
    dl_url = entry["url"]
    filename = entry.get("filename", f"{kind}.zip")
    print(f"Resolved {kind}: {filename} ({round(entry.get('size', 0) / 1048576, 1)} MiB)")
    with open(os.path.join(dl_dir, f"{kind}.url"), "w", encoding="utf-8") as fh:
        fh.write(dl_url + "\n")
    with open(os.path.join(dl_dir, f"{kind}.id"), "w", encoding="utf-8") as fh:
        fh.write(str(entry.get("id", "")) + "\n")
WAYDROID_OTA

SYS_URL="$(cat "${DL_DIR}/system.url")"
VEN_URL="$(cat "${DL_DIR}/vendor.url")"
curl -fSL --retry 5 -L -o "${DL_DIR}/system.zip" "${SYS_URL}"
curl -fSL --retry 5 -L -o "${DL_DIR}/vendor.zip" "${VEN_URL}"

unzip -o "${DL_DIR}/system.zip" -d "${ROOT_MNT}/usr/share/waydroid-extra/images"
unzip -o "${DL_DIR}/vendor.zip" -d "${ROOT_MNT}/usr/share/waydroid-extra/images"
rm -rf "${DL_DIR}"

for img_name in system.img vendor.img; do
  IMG_PATH="${ROOT_MNT}/usr/share/waydroid-extra/images/${img_name}"
  if [[ ! -s "${IMG_PATH}" ]]; then
    echo "ERROR: Missing unpacked ${IMG_PATH}" >&2
    exit 1
  fi
  IMG_SZ="$(stat -c %s "${IMG_PATH}")"
  if [[ "${IMG_SZ}" -lt 52428800 ]]; then
    echo "ERROR: Unpacked ${IMG_PATH} unexpectedly small (${IMG_SZ} bytes)" >&2
    exit 1
  fi
  echo "Verified ${img_name}: ${IMG_SZ} bytes"
done

df -h "${ROOT_MNT}" "${ROOT_MNT}/boot/efi"

echo "=== Compacting free blocks for compression ==="
dd if=/dev/zero of="${ROOT_MNT}/zero.fill" bs=4M status=none || true
sync
rm -f "${ROOT_MNT}/zero.fill"
sync

KVER_BUILT="$(ls -1 "${ROOT_MNT}/lib/modules" | sort -V | tail -n 1)"
BOOT_FILE_INFO="$(file "${ROOT_MNT}/boot/efi/EFI/BOOT/BOOTAA64.EFI" || ls -lh "${ROOT_MNT}/boot/efi/EFI/BOOT/BOOTAA64.EFI")"

cleanup
trap - EXIT

echo "=== Compressing image with xz ==="
xz -T0 -6 "${IMG}"
(cd "${OUT_DIR}" && sha256sum "${IMAGE_NAME}.img.xz" > "${IMAGE_NAME}.img.xz.sha256")

cat << EOF > "${OUT_DIR}/build-summary.txt"
Android 13 Tablet W737 ARM64 Image Build Summary
================================================
Image file:       ${IMAGE_NAME}.img.xz
Image size (raw): ${IMAGE_SIZE_MB} MiB
ESP filesystem:   ${ESP_FS}
Waydroid image:   LineageOS 20 (Android 13) ARM64 ${WAYDROID_VARIANT}
Kernel version:   ${KVER_BUILT}
W737 Control URL: http://192.168.240.1:8737
EFI_UUID:         ${EFI_UUID}
ROOT_UUID:        ${ROOT_UUID}
BOOTAA64.EFI:     ${BOOT_FILE_INFO}
SHA256:           $(cat "${OUT_DIR}/${IMAGE_NAME}.img.xz.sha256")
EOF

echo "=== Build complete ==="
cat "${OUT_DIR}/build-summary.txt"

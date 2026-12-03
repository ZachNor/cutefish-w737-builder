#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: build-image.sh must run as root." >&2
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
IMAGE_NAME="${IMAGE_NAME:-cutefish-w737-arm64-usb}"
if [[ -z "${IMAGE_SIZE_MB:-}" ]]; then
  if [[ -n "${IMAGE_SIZE_GB:-}" && "${IMAGE_SIZE_GB}" -gt 0 ]]; then
    IMAGE_SIZE_MB=$(( IMAGE_SIZE_GB * 1024 ))
  else
    IMAGE_SIZE_MB="6656"
  fi
fi
ESP_FS="${ESP_FS:-fat32}"
INCLUDE_GB2_HW="${INCLUDE_GB2_HW:-true}"
ALLOW_LID_S2IDLE="${ALLOW_LID_S2IDLE:-false}"

GB2_HW_URL="${GB2_HW_URL:-https://github.com/user-attachments/files/35511631/gb2-hw_1.1.9%2Bvaladis6_arm64.zip}"
GB2_HW_SHA256="${GB2_HW_SHA256:-63eaec29192d5880446e2741a838dd3885d7bf959e1b6c89126e9d69fc425b66}"
CUTEFISH_FPR="5F527F0CB9764BA0AF99BAE5F4A430BC9E1091A7"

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
ROOT_MNT="/mnt/w737-cutefish-root"
LOOP_DEV=""
USED_KPARTX="0"

cleanup() {
  set +e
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
sgdisk --new=1:2048:+512M --typecode=1:ef00 --change-name=1:EFI "${IMG}"
sgdisk --new=2:0:0 --typecode=2:8300 --change-name=2:CUTEFISH "${IMG}"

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
  mkfs.vfat -F 16 -n EFI "${P1}"
else
  mkfs.vfat -F 32 -n EFI "${P1}"
fi
mkfs.ext4 -F -L CUTEFISH "${P2}"

mkdir -p "${ROOT_MNT}"
mount "${P2}" "${ROOT_MNT}"
mkdir -p "${ROOT_MNT}/boot/efi"
mount "${P1}" "${ROOT_MNT}/boot/efi"

echo "=== Bootstrapping Debian 13 (trixie) arm64 ==="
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
EOF

mkdir -p "${ROOT_MNT}/etc/apt/keyrings"
curl -fsSLo "${ROOT_MNT}/etc/apt/keyrings/cutefish.asc" https://download.cutefish.org/debian/cutefish.asc
FOUND_FPR="$(gpg --show-keys --with-colons "${ROOT_MNT}/etc/apt/keyrings/cutefish.asc" | awk -F: '/^fpr:/ { print $10; exit }')"
if [[ "${FOUND_FPR}" != "${CUTEFISH_FPR}" ]]; then
  echo "ERROR: Cutefish GPG fingerprint mismatch! Expected ${CUTEFISH_FPR}, got ${FOUND_FPR}" >&2
  exit 1
fi
echo "Verified Cutefish GPG fingerprint: ${FOUND_FPR}"

echo "deb [signed-by=/etc/apt/keyrings/cutefish.asc] https://download.cutefish.org/debian trixie-nightly main" \
  > "${ROOT_MNT}/etc/apt/sources.list.d/cutefish.list"

EFI_UUID="$(blkid -s UUID -o value "${P1}")"
ROOT_UUID="$(blkid -s UUID -o value "${P2}")"

cat << EOF > "${ROOT_MNT}/etc/fstab"
UUID=${ROOT_UUID} / ext4 defaults,noatime 0 1
UUID=${EFI_UUID} /boot/efi vfat umask=0077,nofail 0 1
EOF

# Prevent daemon startup during chroot apt operations
cat << 'EOF' > "${ROOT_MNT}/usr/sbin/policy-rc.d"
#!/bin/sh
exit 101
EOF
chmod +x "${ROOT_MNT}/usr/sbin/policy-rc.d"

cp "${REPO_DIR}/scripts/patch-gb2-charger.py" "${ROOT_MNT}/tmp/patch-gb2-charger.py"

if [[ "${INCLUDE_GB2_HW}" == "true" ]]; then
  echo "=== Downloading and verifying gb2-hw_1.1.9+valadis6_arm64.zip ==="
  curl -fsSL -o "${ROOT_MNT}/tmp/gb2-hw.zip" "${GB2_HW_URL}"
  echo "${GB2_HW_SHA256}  ${ROOT_MNT}/tmp/gb2-hw.zip" | sha256sum -c -
fi

echo "=== Installing Cutefish 1.0, Debian kernel, and W737 hardware stack in chroot ==="
chroot "${ROOT_MNT}" /usr/bin/env \
  INCLUDE_GB2_HW="${INCLUDE_GB2_HW}" \
  ALLOW_LID_S2IDLE="${ALLOW_LID_S2IDLE}" \
  ROOT_UUID="${ROOT_UUID}" \
  /bin/bash -euxo pipefail -c '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    linux-image-arm64 linux-headers-arm64 linux-source-6.12 \
    dkms build-essential bc bison flex libssl-dev libelf-dev python3 python3-evdev xz-utils unzip \
    grub-efi-arm64-bin grub2-common efibootmgr dosfstools gdisk device-tree-compiler lz4 file \
    firmware-qcom-soc firmware-atheros firmware-linux-nonfree bluez-firmware \
    cutefish-desktop xwayland xdg-user-dirs mesa-vulkan-drivers mesa-va-drivers \
    qt6-wayland qt6-svg-plugins qtwayland5 librsvg2-common at-spi2-core \
    fonts-inter fonts-noto-core fonts-noto-color-emoji \
    network-manager wpasupplicant bluez ntfs-3g exfatprogs systemd-timesyncd \
    pipewire-audio alsa-ucm-conf alsa-utils wireplumber pipewire-libcamera \
    systemd-zram-generator cloud-guest-utils e2fsprogs parted \
    sudo locales usbutils pciutils i2c-tools mesa-utils vulkan-tools libinput-tools \
    brightnessctl curl ca-certificates nano htop

  apt-get clean
  echo "=== Disk usage before gb2-hw / DKMS ==="
  df -h / /boot/efi

  echo "galaxybook2-cutefish" > /etc/hostname
  cat << "HOSTS" > /etc/hosts
127.0.0.1 localhost
127.0.1.1 galaxybook2-cutefish
::1 localhost ip6-localhost ip6-loopback
HOSTS

  sed -i "s/^# *en_US.UTF-8/en_US.UTF-8/" /etc/locale.gen
  locale-gen
  echo "LANG=en_US.UTF-8" > /etc/default/locale

  if ! id -u cutefish >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G sudo,video,audio,render,input,plugdev,netdev cutefish
  fi
  echo "cutefish:cutefish" | chpasswd

  KVER="$(ls -1 /lib/modules | sort -V | tail -n 1)"
  echo "Detected target kernel: ${KVER}"

  mkdir -p /boot/dtb
  cp -f "/usr/lib/linux-image-${KVER}/qcom/sdm850-samsung-w737.dtb" /boot/dtb/sdm850-samsung-w737-mainline.dtb

  # Ensure fallback UFS clock-gating safety rule is always present
  cat << "UFS_UDEV" > /etc/udev/rules.d/99-w737-ufs-clkgate-safety.rules
ACTION=="add|bind", SUBSYSTEM=="platform", KERNEL=="1d84000.ufshc", TEST=="clkgate_enable", ATTR{power/control}="on", ATTR{clkgate_enable}="0"
UFS_UDEV

  if [[ "${INCLUDE_GB2_HW}" == "true" ]]; then
    unzip -o /tmp/gb2-hw.zip -d /tmp/gb2-hw-unzip
    GB2_DEB="$(find /tmp/gb2-hw-unzip -name "*.deb" | head -n 1)"
    if [[ -z "${GB2_DEB}" ]]; then
      echo "ERROR: No .deb found inside gb2-hw.zip" >&2
      exit 1
    fi

    # Wrap systemctl during gb2-hw postinst because it calls "enable --now" and "restart" inside chroot
    mv /usr/bin/systemctl /usr/bin/systemctl.real
    restore_systemctl() {
      if [[ -f /usr/bin/systemctl.real ]]; then
        mv -f /usr/bin/systemctl.real /usr/bin/systemctl
      fi
    }
    trap restore_systemctl EXIT

    cat << "SYSWRAP" > /usr/bin/systemctl
#!/usr/bin/env python3
import os, sys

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

    # Never keep GNOME/GDM3 around; Cutefish 1.0 uses cutefish-dm.service exclusively
    apt-get purge -y gdm3 gnome-shell libpam-fprintd || true
    apt-get autoremove -y --purge || true

    # Apply Hyoko-Mos SM-W737 SDI gauge (0/0 request) charger fallback while keeping matched 1.1.9 gb2_usbc.c
    python3 /tmp/patch-gb2-charger.py /usr/src/gb2-power-1.0/charger/gb2-charger.c
    dkms remove -m gb2-power -v 1.0 --all || true
    dkms add -m gb2-power -v 1.0
    dkms install -m gb2-power -v 1.0 -k "${KVER}" --force

    # Verify required DKMS modules compiled for target kernel
    for mod in msm ti-sn65dsi86 panel-w737 gb2_usbc gb2-charger; do
      if ! find "/lib/modules/${KVER}/updates/dkms" -name "${mod}.ko*" | grep -q .; then
        echo "ERROR: DKMS module ${mod} missing for ${KVER}" >&2
        exit 1
      fi
    done

    echo "=== Disk usage after gb2-hw / DKMS ==="
    df -h / /boot/efi

    # gb2-hw postinst uses host uname -r to stage ti-sn65dsi86.ko; stage explicitly for KVER
    mkdir -p /var/lib/gb2-hw
    TI_MOD="$(find "/lib/modules/${KVER}/updates/dkms" -name "ti-sn65dsi86.ko*" | head -n 1)"
    if [[ "${TI_MOD}" == *.xz ]]; then
      xz -dc "${TI_MOD}" > /var/lib/gb2-hw/ti-sn65dsi86.ko
    else
      cp -f "${TI_MOD}" /var/lib/gb2-hw/ti-sn65dsi86.ko
    fi

    # Build dual-port USB-C DTB with regulator-boot-on so boot USB/hub never drops power
    cat << "VBUSINJ" > /tmp/inject-vbus-boot-on.py
#!/usr/bin/env python3
"""Ensure VBUS fixed regulators keep boot power on during probe."""
import sys


def main() -> int:
    if len(sys.argv) != 2:
        sys.stderr.write("Usage: inject-vbus-boot-on.py <dts-path>\n")
        return 2
    path = sys.argv[1]
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
    changed = 0
    for reg_name in ("vbus_port0", "vbus_port1"):
        needle = f"regulator-name = \"{reg_name}\";"
        if needle not in text:
            continue
        idx = text.index(needle)
        block_start = text.rfind("{", 0, idx)
        block_end = text.find("};", idx)
        if block_start < 0 or block_end < 0:
            raise RuntimeError(f"Malformed regulator block for {reg_name} in {path}")
        block = text[block_start:block_end]
        if "regulator-boot-on" not in block:
            text = text[:idx + len(needle)] + "\n\t\tregulator-boot-on;" + text[idx + len(needle):]
            changed += 1
    if changed < 1:
        raise RuntimeError(f"No vbus_port regulator updated in {path}")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    print(f"inject-vbus-boot-on: updated {changed} regulator(s) in {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
VBUSINJ

    dtc -q -I dtb -O dts -o /tmp/w737.dts /usr/lib/gb2-hw/dtbs/w737.dtb
    python3 /tmp/inject-vbus-boot-on.py /tmp/w737.dts
    dtc -q -I dts -O dtb -o /boot/dtb/w737.dtb /tmp/w737.dts

    rm -f /tmp/w737.dts /tmp/inject-vbus-boot-on.py
    cp -f /usr/lib/gb2-hw/dtbs/w737-safe.dtb /boot/dtb/w737-safe.dtb

    if [[ "${ALLOW_LID_S2IDLE}" == "true" ]]; then
      cat << "S2IDLE" > /etc/systemd/logind.conf.d/gb2-no-sleep.conf
[Login]
# Experimental s2idle enabled via build option (warning: GMU may hang after suspend)
HandleLidSwitch=suspend
HandleLidSwitchExternalPower=suspend
HandleLidSwitchDocked=ignore
HandleSuspendKey=suspend
HandleHibernateKey=ignore
IdleAction=ignore
S2IDLE
    fi
  fi

  # Ensure initramfs includes all Qualcomm SDM850 USB/PHY/DWC3/regulator/HID/USB-C modules
  # required to mount external USB rootfs and use the Pogo keyboard from initramfs.
  W737_USB_MODULES="nvmem_qfprom qcom_rpmh_regulator qcom_spmi_pmic qcom_spmi_regulator qcom_usb_vbus_regulator fixed reset_qcom_pdc qcom_gpi i2c_qcom_geni phy_qcom_qusb2 phy_qcom_qmp_combo phy_qcom_qmp_usb phy_qcom_qmp_ufs dwc3 dwc3_qcom xhci_hcd xhci_plat_hcd onboard_usb_dev usb3503 typec gb2_usbc sd_mod usb_storage uas usbhid hid_generic hid_samsung hid_multitouch i2c_hid_of ext4 vfat nls_cp437 nls_ascii qcom_pd_mapper ufs_qcom panel_simple ti_sn65dsi86"

  mkdir -p /etc/initramfs-tools/hooks
  cat << "USBHOOK" > /etc/initramfs-tools/hooks/w737-usb-boot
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

  # 4GB RAM ZRAM + sysctl tuning
  cat << "ZRAM" > /etc/systemd/zram-generator.conf
[zram0]
zram-size = min(ram, 4096)
compression-algorithm = zstd
swap-priority = 100
ZRAM

  cat << "SYSCTL" > /etc/sysctl.d/99-zram-4gb.conf
vm.swappiness = 100
vm.vfs_cache_pressure = 50
vm.page-cluster = 0
SYSCTL

  # Use fast LZ4 initramfs compression to avoid 15-minute zstd stalls on slow USB flash
  mkdir -p /etc/initramfs-tools/conf.d
  cat << "LZ4CONF" > /etc/initramfs-tools/conf.d/w737-lz4.conf
COMPRESS=lz4
LZ4CONF

  # First-boot firmware sync script (imports from EFI:\W737_FIRMWARE or read-only Windows DriverStore)
  cat << "FWSYNC" > /usr/local/sbin/w737-firmware-sync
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

    print("[W737 First Boot] Firmware synced! Rebooting once to enable Adreno 630 GPU + Cutefish 1.0...")
    subprocess.run(["systemctl", "--no-block", "reboot"], check=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
FWSYNC
  chmod +x /usr/local/sbin/w737-firmware-sync

  cat << "FWSVC" > /etc/systemd/system/w737-firmware-sync.service
[Unit]
Description=Sync W737 Qualcomm firmware from ESP or read-only Windows DriverStore on first boot
After=local-fs.target boot-efi.mount
Before=display-manager.service cutefish-dm.service systemd-user-sessions.service
RequiresMountsFor=/boot/efi

[Service]
Type=oneshot
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/usr/local/sbin/w737-firmware-sync

[Install]
WantedBy=multi-user.target
FWSVC

  # Boot #2 background rootfs expand script (avoids Boot #1 USB write contention)
  cat << "GROW" > /usr/local/sbin/w737-firstboot-growfs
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

  cat << "GROWSVC" > /etc/systemd/system/w737-firstboot-growfs.service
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

  # Automatic ALSA UCM2 card-name link for SM-W737PZ / PAHF variants
  cat << "UCMLINK" > /usr/local/sbin/w737-ucm-link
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

  cat << "UCMSVC" > /etc/systemd/system/w737-ucm-link.service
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

  # Helper to toggle safe lock vs experimental s2idle sleep
  cat << "SLEEPHELPER" > /usr/local/sbin/w737-sleep-mode
#!/bin/sh
set -eu
CFG="/etc/systemd/logind.conf.d/gb2-no-sleep.conf"
mkdir -p /etc/systemd/logind.conf.d

case "${1:-status}" in
  status)
    echo "=== Kernel mem_sleep ==="
    cat /sys/power/mem_sleep 2>/dev/null || echo "N/A"
    echo "=== logind config ==="
    cat "$CFG" 2>/dev/null || echo "No custom config"
    ;;
  safe)
    cat << EOF > "$CFG"
[Login]
HandleLidSwitch=lock
HandleLidSwitchExternalPower=lock
HandleLidSwitchDocked=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
IdleAction=ignore
EOF
    systemctl restart systemd-logind || true
    echo "Set lid/sleep mode to SAFE (lock, avoids Adreno 630 GMU hang)."
    ;;
  s2idle)
    cat << EOF > "$CFG"
[Login]
HandleLidSwitch=suspend
HandleLidSwitchExternalPower=suspend
HandleLidSwitchDocked=ignore
HandleSuspendKey=suspend
HandleHibernateKey=ignore
IdleAction=ignore
EOF
    systemctl unmask sleep.target suspend.target || true
    systemctl restart systemd-logind || true
    echo "Set lid/sleep mode to EXPERIMENTAL s2idle. Warning: Adreno 630 GMU may fail on resume."
    ;;
  *)
    echo "Usage: sudo w737-sleep-mode [status|safe|s2idle]"
    exit 2
    ;;
esac
SLEEPHELPER
  chmod +x /usr/local/sbin/w737-sleep-mode

  # Bridge Wacom W9013 S Pen tablet events to absolute uinput pointer for Cutefish compositor
  cat << "SPEN" > /usr/local/sbin/w737-spen-bridge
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

  cat << "SPENSVC" > /etc/systemd/system/w737-spen-bridge.service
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

  if [[ ! -e /lib/systemd/system/cutefish-dm.service && ! -e /usr/lib/systemd/system/cutefish-dm.service ]]; then
    echo "ERROR: cutefish-dm.service unit not found!" >&2
    exit 1
  fi
  systemctl enable cutefish-dm.service w737-firmware-sync.service w737-firstboot-growfs.service w737-ucm-link.service w737-spen-bridge.service systemd-timesyncd.service NetworkManager.service bluetooth.service
  systemctl disable NetworkManager-wait-online.service || true
  if [[ -e /usr/lib/systemd/system/networking.service || -e /lib/systemd/system/networking.service ]]; then
    systemctl disable networking.service || true
  fi

  # Helper to strip NX_COMPAT + PE Security Directory from staged ESP vmlinuz
  # so Samsung Galaxy Book2 P02AHF.005 UEFI does not hard-power-off on LoadImage/StartImage.
  cat << "PEPATCH" > /usr/local/sbin/w737-patch-vmlinuz-pe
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

  mkdir -p /etc/initramfs/post-update.d /etc/kernel/postinst.d /etc/apt/apt.conf.d /etc/modules-load.d /etc/udev/rules.d
  cat << "UINMOD" > /etc/modules-load.d/uinput.conf
uinput
UINMOD
  cat << "UINRULE" > /etc/udev/rules.d/99-w737-uinput.rules
KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="input", MODE="0660"
UINRULE

  cat << "ESPSYNC" > /etc/initramfs/post-update.d/99-w737-esp-sync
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

  cat << "APTSYNC" > /etc/apt/apt.conf.d/99-w737-esp-sync
DPkg::Post-Invoke { "I=$(ls -1 /boot/initrd.img-* 2>/dev/null | sort -V | tail -n 1); V=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -n 1); if [ -n \"$I\" ] && [ \"$I\" -nt /boot/efi/w737-boot/initrd.img ] || [ -n \"$V\" ] && [ \"$V\" -nt /boot/efi/w737-boot/vmlinuz ]; then /etc/initramfs/post-update.d/99-w737-esp-sync; fi"; };
APTSYNC

  depmod -a "${KVER}"
  update-initramfs -u -k "${KVER}"

  # Verify critical USB boot / PHY / regulator / HID modules exist in initrd.img
  lsinitramfs "/boot/initrd.img-${KVER}" > /tmp/initrd-list.txt
  echo "=== Critical USB boot modules inside initrd.img-${KVER} ==="
  grep -E "qfprom|qusb2|qmp[-_]combo|qmp[-_]usb|dwc3|xhci|usb[-_]storage|sd_mod|usbhid|hid[-_]samsung|onboard_usb_dev|gb2_usbc|rpmh" /tmp/initrd-list.txt || true
  REQUIRED_INITRD_REGEXES="nvmem[-_]qfprom phy[-_]qcom[-_]qusb2 phy[-_]qcom[-_]qmp[-_]combo phy[-_]qcom[-_]qmp[-_]usb dwc3[-_]qcom xhci[-_]plat[-_]hcd sd_mod usb[-_]storage usbhid qcom[-_]rpmh[-_]regulator"
  if [[ "${INCLUDE_GB2_HW}" == "true" ]]; then
    REQUIRED_INITRD_REGEXES="${REQUIRED_INITRD_REGEXES} gb2_usbc"
  fi
  for pat in ${REQUIRED_INITRD_REGEXES}; do
    if ! grep -Eq "${pat}\.ko" /tmp/initrd-list.txt; then
      echo "ERROR: Required initramfs module matching ${pat} missing from initrd.img-${KVER}" >&2
      rm -f /tmp/initrd-list.txt
      exit 1
    fi
  done
  rm -f /tmp/initrd-list.txt

  # Stage kernel (PE-patched for P02AHF.005), initrd, and DTBs directly on FAT32 ESP
  mkdir -p /boot/efi/w737-boot /boot/efi/EFI/BOOT /boot/grub
  cp -f "/boot/vmlinuz-${KVER}" /boot/efi/w737-boot/vmlinuz
  /usr/local/sbin/w737-patch-vmlinuz-pe /boot/efi/w737-boot/vmlinuz
  cp -f "/boot/initrd.img-${KVER}" /boot/efi/w737-boot/initrd.img
  cp -f /boot/dtb/sdm850-samsung-w737-mainline.dtb /boot/efi/w737-boot/sdm850-samsung-w737-mainline.dtb

  if [[ "${INCLUDE_GB2_HW}" == "true" ]]; then
    cp -f /boot/dtb/w737.dtb /boot/efi/w737-boot/w737.dtb
    cp -f /boot/dtb/w737-safe.dtb /boot/efi/w737-boot/w737-safe.dtb
    NATIVE_DTB_ESP="/w737-boot/w737.dtb"
    SAFE_DTB_ESP="/w737-boot/w737-safe.dtb"
  else
    cp -f /boot/dtb/sdm850-samsung-w737-mainline.dtb /boot/efi/w737-boot/w737.dtb
    cp -f /boot/dtb/sdm850-samsung-w737-mainline.dtb /boot/efi/w737-boot/w737-safe.dtb
    NATIVE_DTB_ESP="/w737-boot/sdm850-samsung-w737-mainline.dtb"
    SAFE_DTB_ESP="/w737-boot/sdm850-samsung-w737-mainline.dtb"
  fi

  # Optional EDK2 UEFI Shell fallback for direct vmlinuz EFI-stub launching
  HAS_SHELL="false"
  SHELL_URL="https://github.com/pbatard/UEFI-Shell/releases/download/26H2/shellaa64.efi"
  if curl -fsSL --retry 3 "${SHELL_URL}" -o /boot/efi/EFI/BOOT/shellaa64.efi; then
    SHELL_BYTES="$(stat -c %s /boot/efi/EFI/BOOT/shellaa64.efi)"
    SHELL_MAGIC="$(head -c 2 /boot/efi/EFI/BOOT/shellaa64.efi || true)"
    if [[ "${SHELL_BYTES}" -ge 500000 && "${SHELL_MAGIC}" == "MZ" ]]; then
      HAS_SHELL="true"
      NATIVE_DTB_WIN="$(printf "%s" "${NATIVE_DTB_ESP}" | tr "/" "\\")"
      cat << NSH > /tmp/w737-startup.nsh
@echo -off
for %i in 0 1 2 3 4 5 6 7
  if exist fs%i:\w737-boot\vmlinuz then
    fs%i:
    echo "Launching Cutefish W737 kernel directly via UEFI Shell..."
    stall 2000000
    \w737-boot\vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime dtb=${NATIVE_DTB_WIN} initrd=\w737-boot\initrd.img clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc usbcore.autosuspend=-1 mem_sleep_default=s2idle gb2entry=display systemd.mask=gb2-touch-power.service quiet loglevel=3 console=tty0
    echo "Kernel exited with lasterror = %lasterror%"
    goto END
  endif
endfor
echo "ERROR: \w737-boot\vmlinuz not found on fs0..fs7!"
:END
NSH
      python3 -c "import pathlib; s = pathlib.Path(\"/tmp/w737-startup.nsh\").read_text().replace(chr(13) + chr(10), chr(10)).replace(chr(10), chr(13) + chr(10)); pathlib.Path(\"/boot/efi/startup.nsh\").write_bytes(s.encode(\"utf-8\"))"
      rm -f /tmp/w737-startup.nsh
    else
      echo "WARNING: Downloaded shellaa64.efi failed validation; omitting UEFI Shell fallback." >&2
      rm -f /boot/efi/EFI/BOOT/shellaa64.efi
    fi
  else
    echo "WARNING: Could not download EDK2 shellaa64.efi; omitting UEFI Shell fallback." >&2
    rm -f /boot/efi/EFI/BOOT/shellaa64.efi
  fi

  # Build self-contained non-shim standalone GRUB EFI binary with all arm64-efi modules baked in
  cat << "EMBEDCFG" > /tmp/grub-standalone-embed.cfg
insmod part_gpt
insmod fat
insmod efi_gop
insmod chain
insmod search_fs_file
insmod configfile
insmod normal
terminal_output console
echo "Cutefish W737 Standalone GRUB starting..."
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

  BOOT_BYTES="$(stat -c %s /boot/efi/EFI/BOOT/BOOTAA64.EFI)"
  echo "Standalone BOOTAA64.EFI size: ${BOOT_BYTES} bytes"
  if [[ "${BOOT_BYTES}" -lt 512000 ]]; then
    echo "ERROR: Standalone BOOTAA64.EFI unexpectedly small (${BOOT_BYTES} bytes)." >&2
    exit 1
  fi

  cat << EOF > /boot/efi/EFI/BOOT/grub.cfg
insmod part_gpt
insmod fat
insmod efi_gop
insmod fdt
insmod linux
insmod chain
insmod search_fs_file

terminal_output console
set pager=1
set timeout=8
set default=0

search --no-floppy --file --set=root /w737-boot/vmlinuz

menuentry "1. Cutefish 1.0 - Galaxy Book2 W737 (USB-Boot Safe + Native 2160x1440 + Adreno 630)" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc mem_sleep_default=s2idle usbcore.autosuspend=-1 gb2entry=display systemd.mask=gb2-touch-power.service quiet loglevel=3 console=tty0
    initrd /w737-boot/initrd.img
    devicetree ${NATIVE_DTB_ESP}
}

menuentry "2. Cutefish 1.0 - Galaxy Book2 W737 (Full USB-C Hotplug + Charging + Adreno 630)" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto mem_sleep_default=s2idle gb2entry=display systemd.mask=gb2-touch-power.service quiet loglevel=3 console=tty0
    initrd /w737-boot/initrd.img
    devicetree ${NATIVE_DTB_ESP}
}

menuentry "3. Cutefish 1.0 - Safe Display (panel-w737)" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc,ti_sn65dsi86 mem_sleep_default=s2idle usbcore.autosuspend=-1 gb2entry=display systemd.mask=gb2-touch-power.service console=tty0
    initrd /w737-boot/initrd.img
    devicetree ${SAFE_DTB_ESP}
}

menuentry "4. Cutefish 1.0 - Mainline Upstream DTB Fallback (1280p)" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto console=tty0
    initrd /w737-boot/initrd.img
    devicetree /w737-boot/sdm850-samsung-w737-mainline.dtb
}

menuentry "5. Cutefish 1.0 - Verbose Debug + Debug Shell F9 + Capture kmsg" {
    linux /w737-boot/vmlinuz root=UUID=${ROOT_UUID} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc mem_sleep_default=s2idle usbcore.autosuspend=-1 loglevel=7 ignore_loglevel systemd.debug-shell=1 gb2kmsg console=tty0
    initrd /w737-boot/initrd.img
    devicetree ${NATIVE_DTB_ESP}
}
EOF

  if [[ "${HAS_SHELL}" == "true" ]]; then
    cat << "SHELLENTRY" >> /boot/efi/EFI/BOOT/grub.cfg

menuentry "6. Cutefish 1.0 - Direct UEFI Shell Fallback" {
    chainloader /EFI/BOOT/shellaa64.efi
}
SHELLENTRY
  fi

  cp -f /boot/efi/EFI/BOOT/grub.cfg /boot/grub/grub.cfg

  mkdir -p /boot/efi/W737_FIRMWARE
  cat << "FWREADME" > /boot/efi/W737_FIRMWARE/README.txt
On first boot on your Galaxy Book2 (SM-W737), w737-firmware-sync automatically
extracts the 11 Qualcomm firmware blobs read-only from your internal Windows
DriverStore into this folder and /lib/firmware.
You may also populate this folder manually via scripts\copy-w737-firmware.ps1.
FWREADME

  rm -f /usr/sbin/policy-rc.d /tmp/patch-gb2-charger.py /tmp/gb2-hw.zip
  rm -rf /tmp/gb2-hw-unzip
  apt-get clean
  rm -rf /var/lib/apt/lists/*
  ldconfig
  systemd-hwdb update || true
  journalctl --update-catalog || true
  touch /etc/.updated /var/.updated
'

# Zero-fill free space on rootfs for much smaller .img.xz compression
echo "=== Compacting free blocks for compression ==="
dd if=/dev/zero of="${ROOT_MNT}/zero.fill" bs=4M status=none || true
sync
rm -f "${ROOT_MNT}/zero.fill"
sync

# Write build summary before unmounting
KVER_BUILT="$(ls -1 "${ROOT_MNT}/lib/modules" | sort -V | tail -n 1)"
BOOT_FILE_INFO="$(file "${ROOT_MNT}/boot/efi/EFI/BOOT/BOOTAA64.EFI" || ls -lh "${ROOT_MNT}/boot/efi/EFI/BOOT/BOOTAA64.EFI")"

cleanup
trap - EXIT

echo "=== Compressing image with xz ==="
xz -T0 -6 "${IMG}"
(cd "${OUT_DIR}" && sha256sum "${IMAGE_NAME}.img.xz" > "${IMAGE_NAME}.img.xz.sha256")

cat << EOF > "${OUT_DIR}/build-summary.txt"
Cutefish W737 ARM64 USB Image Build Summary
===========================================
Image file:       ${IMAGE_NAME}.img.xz
Image size (raw): ${IMAGE_SIZE_MB} MiB
ESP filesystem:   ${ESP_FS}
Kernel version:   ${KVER_BUILT}
gb2-hw included:  ${INCLUDE_GB2_HW}
Allow lid s2idle: ${ALLOW_LID_S2IDLE}
EFI_UUID:         ${EFI_UUID}
ROOT_UUID:        ${ROOT_UUID}
BOOTAA64.EFI:     ${BOOT_FILE_INFO}
SHA256:           $(cat "${OUT_DIR}/${IMAGE_NAME}.img.xz.sha256")
EOF

echo "=== Build complete ==="
cat "${OUT_DIR}/build-summary.txt"

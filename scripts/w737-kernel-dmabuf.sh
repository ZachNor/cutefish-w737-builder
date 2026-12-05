#!/usr/bin/env bash
set -euo pipefail

MODE="install"
RELEASE_BASE="https://github.com/ZachNor/cutefish-w737-builder/releases/download/w737-kernel-dmabuf-latest"

for arg in "$@"; do
  case "${arg}" in
    install|--install)
      MODE="install"
      ;;
    --status|status)
      MODE="status"
      ;;
    --rollback|rollback)
      MODE="rollback"
      ;;
    --udev-only|udev-only)
      MODE="udev-only"
      ;;
    -h|--help)
      echo "Usage: sudo bash $0 [install | --udev-only | --status | --rollback]"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 2
      ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

EFI_BOOT_DIR="/boot/efi/w737-boot"
GRUB_EFI_CFG="/boot/efi/EFI/BOOT/grub.cfg"
GRUB_MAIN_CFG="/boot/grub/grub.cfg"
TI_MOD_DST="/var/lib/gb2-hw/ti-sn65dsi86.ko"
NODES_FILE="/var/lib/waydroid/lxc/waydroid/config_nodes"

configure_dmabuf_udev_and_lxc() {
  cat << 'DMABUFUDEV' > /etc/udev/rules.d/99-w737-dmabuf.rules
SUBSYSTEM=="dma_heap", KERNEL=="system", MODE="0666"
SUBSYSTEM=="dma_heap", KERNEL=="reserved", RUN+="/bin/rm -f /dev/dma_heap/reserved"
DMABUFUDEV
  chmod 0644 /etc/udev/rules.d/99-w737-dmabuf.rules
  udevadm control --reload-rules 2>/dev/null || true
  chmod 0666 /dev/dma_heap/system 2>/dev/null || true
  rm -f /dev/dma_heap/reserved 2>/dev/null || true

  if [[ -f "${NODES_FILE}" ]]; then
    if ! grep -qE "^lxc\.mount\.entry\s*=\s*/dev/dma_heap\s" "${NODES_FILE}"; then
      echo "lxc.mount.entry = /dev/dma_heap dev/dma_heap none bind,create=dir,optional 0 0" >> "${NODES_FILE}"
      echo "Added /dev/dma_heap bind entry to ${NODES_FILE}"
    else
      echo "/dev/dma_heap bind entry already present in ${NODES_FILE}"
    fi
  fi
}

if [[ "${MODE}" == "udev-only" ]]; then
  configure_dmabuf_udev_and_lxc
  echo "Applied DMA-BUF udev rule cleanly (/dev/dma_heap/system=0666, reserved removed)."
  exit 0
fi

if [[ "${MODE}" == "status" ]]; then
  echo "=== W737 DMA-BUF Kernel Status ==="
  echo "Running kernel: $(uname -r)"
  grep -E 'CONFIG_DMABUF_HEAPS|CONFIG_PSI\b' "/boot/config-$(uname -r)" 2>/dev/null || true
  echo "Host /dev/dma_heap:"
  ls -la /dev/dma_heap 2>/dev/null || echo "  (missing)"
  echo "EFI boot directory (${EFI_BOOT_DIR}):"
  ls -lh "${EFI_BOOT_DIR}" 2>/dev/null || echo "  (missing)"
  echo "DKMS status:"
  dkms status 2>/dev/null || true
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    echo "Container /dev/dma_heap:"
    waydroid shell -- ls -la /dev/dma_heap 2>/dev/null || echo "  (missing)"
  fi
  exit 0
fi

if [[ "${MODE}" == "rollback" ]]; then
  echo "=== [1/2] Checking stock kernel backup in ${EFI_BOOT_DIR} ==="
  if [[ ! -s "${EFI_BOOT_DIR}/vmlinuz.stock" || ! -s "${EFI_BOOT_DIR}/initrd.img.stock" ]]; then
    echo "ERROR: Stock backup files missing (${EFI_BOOT_DIR}/vmlinuz.stock or initrd.img.stock)." >&2
    exit 1
  fi

  echo "=== [2/2] Restoring stock Debian 6.12 kernel, initrd & GRUB config ==="
  cp -f "${EFI_BOOT_DIR}/vmlinuz.stock" "${EFI_BOOT_DIR}/vmlinuz"
  cp -f "${EFI_BOOT_DIR}/initrd.img.stock" "${EFI_BOOT_DIR}/initrd.img"
  if [[ -s "${TI_MOD_DST}.stock" ]]; then
    cp -f "${TI_MOD_DST}.stock" "${TI_MOD_DST}"
  fi
  if [[ -s "${GRUB_EFI_CFG}.stock" ]]; then
    cp -f "${GRUB_EFI_CFG}.stock" "${GRUB_EFI_CFG}"
    if [[ -d "$(dirname "${GRUB_MAIN_CFG}")" ]]; then
      cp -f "${GRUB_EFI_CFG}" "${GRUB_MAIN_CFG}"
    fi
  fi
  sync
  echo "Rollback complete! Run 'sudo reboot' to boot back into the stock Debian 6.12 kernel."
  exit 0
fi

echo "=== [1/7] Checking disk space & W737 boot layout ==="
if [[ ! -s "${EFI_BOOT_DIR}/vmlinuz" || ! -s "${EFI_BOOT_DIR}/initrd.img" ]]; then
  echo "ERROR: Expected ${EFI_BOOT_DIR}/vmlinuz and initrd.img not found." >&2
  exit 1
fi
ROOT_AVAIL_MB="$(df -Pm / | awk 'NR==2 {print $4}')"
if [[ "${ROOT_AVAIL_MB}" -lt 1200 ]]; then
  echo "ERROR: Need at least 1200 MiB free on / (available: ${ROOT_AVAIL_MB} MiB)." >&2
  exit 1
fi
if mountpoint -q /boot/efi 2>/dev/null || [[ -d /boot/efi ]]; then
  EFI_AVAIL_MB="$(df -Pm /boot/efi | awk 'NR==2 {print $4}')"
  if [[ "${EFI_AVAIL_MB}" -lt 150 ]]; then
    echo "ERROR: Need at least 150 MiB free on /boot/efi (available: ${EFI_AVAIL_MB} MiB)." >&2
    exit 1
  fi
fi
echo "Checks OK: root=${ROOT_AVAIL_MB} MiB free, efi=${EFI_AVAIL_MB:-?} MiB free"

STAGING="/var/tmp/w737_kdmabuf"
cleanup() {
  rm -rf "${STAGING}"
}
trap cleanup EXIT
rm -rf "${STAGING}"
mkdir -p "${STAGING}"

echo "=== [2/7] Downloading & verifying ARM64 DMA-BUF kernel packages ==="
curl -fL --retry 3 "${RELEASE_BASE}/w737-kernel-dmabuf.sha256" -o "${STAGING}/w737-kernel-dmabuf.sha256"
curl -fL --retry 3 "${RELEASE_BASE}/w737-linux-image-dmabuf_arm64.deb" -o "${STAGING}/w737-linux-image-dmabuf_arm64.deb"
curl -fL --retry 3 "${RELEASE_BASE}/w737-linux-headers-dmabuf_arm64.deb" -o "${STAGING}/w737-linux-headers-dmabuf_arm64.deb"

(cd "${STAGING}" && sha256sum -c w737-kernel-dmabuf.sha256)

IMG_PKG="$(dpkg-deb -f "${STAGING}/w737-linux-image-dmabuf_arm64.deb" Package)"
HDR_PKG="$(dpkg-deb -f "${STAGING}/w737-linux-headers-dmabuf_arm64.deb" Package)"
NEW_KVER="${IMG_PKG#linux-image-}"
if [[ -z "${NEW_KVER}" || "${NEW_KVER}" == "${IMG_PKG}" || "${NEW_KVER}" != *w737-dmabuf* ]]; then
  echo "ERROR: Unexpected kernel package/release: '${IMG_PKG}'" >&2
  exit 1
fi
echo "Verified package ${IMG_PKG} (kernel release: ${NEW_KVER})"

echo "=== [3/7] Backing up stock boot files & installing headers/kernel (.deb) ==="
if [[ ! -f "${EFI_BOOT_DIR}/vmlinuz.stock" ]]; then
  cp -a "${EFI_BOOT_DIR}/vmlinuz" "${EFI_BOOT_DIR}/vmlinuz.stock"
fi
if [[ ! -f "${EFI_BOOT_DIR}/initrd.img.stock" ]]; then
  cp -a "${EFI_BOOT_DIR}/initrd.img" "${EFI_BOOT_DIR}/initrd.img.stock"
fi
if [[ -f "${GRUB_EFI_CFG}" && ! -f "${GRUB_EFI_CFG}.stock" ]]; then
  cp -a "${GRUB_EFI_CFG}" "${GRUB_EFI_CFG}.stock"
fi
if [[ -f "${TI_MOD_DST}" && ! -f "${TI_MOD_DST}.stock" ]]; then
  cp -a "${TI_MOD_DST}" "${TI_MOD_DST}.stock"
fi

dpkg -i "${STAGING}/w737-linux-headers-dmabuf_arm64.deb" "${STAGING}/w737-linux-image-dmabuf_arm64.deb" || true

MAGIC="$(od -An -tx1 -N2 "/boot/vmlinuz-${NEW_KVER}" 2>/dev/null | tr -d ' \n')"
if [[ "${MAGIC}" == "1f8b" ]]; then
  echo "Decompressing gzip Image.gz (/boot/vmlinuz-${NEW_KVER}) -> raw ARM64 MZ/PE EFI stub..."
  gzip -dc "/boot/vmlinuz-${NEW_KVER}" > "/boot/vmlinuz-${NEW_KVER}.raw"
  RAW_MAGIC="$(od -An -tx1 -N2 "/boot/vmlinuz-${NEW_KVER}.raw" 2>/dev/null | tr -d ' \n')"
  if [[ "${RAW_MAGIC}" != "4d5a" ]]; then
    rm -f "/boot/vmlinuz-${NEW_KVER}.raw"
    echo "ERROR: Decompressed /boot/vmlinuz-${NEW_KVER} is not an MZ/PE binary (magic=${RAW_MAGIC})" >&2
    exit 1
  fi
  chmod 0644 "/boot/vmlinuz-${NEW_KVER}.raw"
  mv -f "/boot/vmlinuz-${NEW_KVER}.raw" "/boot/vmlinuz-${NEW_KVER}"
fi
dpkg --configure -a

echo "=== [4/7] Building & verifying all 5 W737 DKMS modules for ${NEW_KVER} ==="
dkms autoinstall -k "${NEW_KVER}" || true

MISSING_MODS=()
for mod in msm ti-sn65dsi86 panel-w737 gb2_usbc gb2-charger; do
  if ! find "/lib/modules/${NEW_KVER}/updates/dkms" -name "${mod}.ko*" 2>/dev/null | grep -q .; then
    MISSING_MODS+=("${mod}")
  fi
done
if [[ "${#MISSING_MODS[@]}" -gt 0 ]]; then
  echo "ERROR: Mandatory W737 DKMS modules failed for ${NEW_KVER}: ${MISSING_MODS[*]}" >&2
  dkms status || true
  echo "Purging ${IMG_PKG} and ${HDR_PKG} & restoring stock EFI boot files..." >&2
  dpkg --purge "${IMG_PKG}" "${HDR_PKG}" >/dev/null 2>&1 || true
  if [[ -s "${EFI_BOOT_DIR}/vmlinuz.stock" ]]; then
    cp -f "${EFI_BOOT_DIR}/vmlinuz.stock" "${EFI_BOOT_DIR}/vmlinuz"
  fi
  if [[ -s "${EFI_BOOT_DIR}/initrd.img.stock" ]]; then
    cp -f "${EFI_BOOT_DIR}/initrd.img.stock" "${EFI_BOOT_DIR}/initrd.img"
  fi
  sync
  exit 1
fi
echo "All 5 W737 DKMS modules built cleanly for ${NEW_KVER}"

if ! find "/lib/modules/${NEW_KVER}" -name "v4l2loopback.ko*" 2>/dev/null | grep -q .; then
  echo "WARNING: v4l2loopback module was not found for ${NEW_KVER}; camera bridge may need 'apt install --reinstall v4l2loopback-dkms'." >&2
fi

echo "=== [5/7] Refreshing ${TI_MOD_DST} & updating initramfs ==="

TI_NEW_MOD="$(find "/lib/modules/${NEW_KVER}/updates/dkms" -name "ti-sn65dsi86.ko*" | head -n 1)"
mkdir -p "$(dirname "${TI_MOD_DST}")"
case "${TI_NEW_MOD}" in
  *.xz)
    xz -dc "${TI_NEW_MOD}" > "${TI_MOD_DST}"
    ;;
  *.zst)
    zstd -dc "${TI_NEW_MOD}" > "${TI_MOD_DST}"
    ;;
  *.gz)
    gzip -dc "${TI_NEW_MOD}" > "${TI_MOD_DST}"
    ;;
  *)
    cp -f "${TI_NEW_MOD}" "${TI_MOD_DST}"
    ;;
esac

if [[ -f "/boot/initrd.img-${NEW_KVER}" ]]; then
  update-initramfs -u -k "${NEW_KVER}"
else
  update-initramfs -c -k "${NEW_KVER}"
fi

if [[ ! -s "/boot/vmlinuz-${NEW_KVER}" || ! -s "/boot/initrd.img-${NEW_KVER}" ]]; then
  echo "ERROR: /boot/vmlinuz-${NEW_KVER} or /boot/initrd.img-${NEW_KVER} missing/empty." >&2
  exit 1
fi

INITRD_LIST="$(lsinitramfs "/boot/initrd.img-${NEW_KVER}" 2>/dev/null || true)"
if ! grep -qiE 'ti[-_]sn65dsi86' <<< "${INITRD_LIST}" || ! grep -qiE 'ufs[-_]qcom' <<< "${INITRD_LIST}"; then
  echo "ERROR: initrd.img-${NEW_KVER} missing critical boot module (ti-sn65dsi86 or ufs_qcom); aborting EFI copy!" >&2
  exit 1
fi

echo "=== [6/7] Installing kernel into ${EFI_BOOT_DIR}, patching PE header & adding GRUB Fallback Entry #4 ==="
cp -f "/boot/vmlinuz-${NEW_KVER}" "${EFI_BOOT_DIR}/vmlinuz"
if [[ -x /usr/local/sbin/w737-patch-vmlinuz-pe ]]; then
  /usr/local/sbin/w737-patch-vmlinuz-pe "${EFI_BOOT_DIR}/vmlinuz"
fi
cp -f "/boot/initrd.img-${NEW_KVER}" "${EFI_BOOT_DIR}/initrd.img"

if [[ -f "${GRUB_EFI_CFG}" ]]; then
  python3 - "${GRUB_EFI_CFG}" "${GRUB_MAIN_CFG}" << 'GRUBFALLBACK'
from pathlib import Path
import re
import shutil
import sys

efi_cfg = Path(sys.argv[1])
main_cfg = Path(sys.argv[2])
txt = efi_cfg.read_text(encoding="utf-8")

if "Stock Debian 6.12 Kernel Fallback (Safe)" in txt:
    print(f"GRUB fallback entry already present in {efi_cfg}")
else:
    m = re.search(r"\broot=(UUID=\S+)", txt)
    if not m:
        raise RuntimeError(f"Could not locate root=UUID=... in {efi_cfg}")
    root_arg = m.group(1)
    fallback_block = (
        '\nmenuentry "4. Stock Debian 6.12 Kernel Fallback (Safe)" {\n'
        f'    linux /w737-boot/vmlinuz.stock root={root_arg} rw rootwait nokaslr efi=noruntime clk_ignore_unused pd_ignore_unused regulator_ignore_unused module_blacklist=ipa,qcrypto,gb2_usbc mem_sleep_default=s2idle gb2entry=display systemd.mask=gb2-touch-power.service console=tty0\n'
        '    initrd /w737-boot/initrd.img.stock\n'
        '    devicetree /w737-boot/w737-stock119.dtb\n'
        '}\n'
    )
    txt = txt.rstrip() + "\n" + fallback_block
    efi_cfg.write_text(txt, encoding="utf-8", newline="\n")
    print(f"Added GRUB Entry 4 (Stock Debian 6.12 Fallback) to {efi_cfg}")

if main_cfg.parent.is_dir():
    shutil.copy2(efi_cfg, main_cfg)
GRUBFALLBACK
fi

echo "=== [7/7] Configuring /dev/dma_heap permissions & Waydroid LXC bind ==="
configure_dmabuf_udev_and_lxc

sync
echo ""
echo "DMA-BUF kernel (${NEW_KVER}) installed cleanly!"
echo "- Stock Debian 6.12 backup saved at ${EFI_BOOT_DIR}/vmlinuz.stock + initrd.img.stock"
echo "- GRUB Entry 4 boots stock fallback anytime; or run: sudo bash $0 --rollback"
echo "Run 'sudo reboot' now to boot into ${NEW_KVER} with /dev/dma_heap/system!"

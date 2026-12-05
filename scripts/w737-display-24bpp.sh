#!/usr/bin/env bash
set -euo pipefail

MODE="install"
SRC="/usr/src/gb2-display-1.0/sn65/ti-sn65dsi86.c"
EFI_BOOT_DIR="/boot/efi/w737-boot"
TI_MOD_DST="/var/lib/gb2-hw/ti-sn65dsi86.ko"
REG_PATH="/sys/kernel/debug/regmap/3-002c/registers"

for arg in "$@"; do
  case "${arg}" in
    install|--install)
      MODE="install"
      ;;
    --patch-only|patch-only)
      MODE="patch-only"
      ;;
    --status|status)
      MODE="status"
      ;;
    --rollback|rollback)
      MODE="rollback"
      ;;
    -h|--help)
      echo "Usage: sudo bash $0 [install | --patch-only | --status | --rollback]"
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

read_sn65_reg() {
  local reg="$1"
  if [[ -r "${REG_PATH}" ]]; then
    awk -F: -v r="${reg}" '$1==r {gsub(/[[:space:]]/, "", $2); print $2; exit}' "${REG_PATH}" 2>/dev/null || true
  fi
}

if [[ "${MODE}" == "status" ]]; then
  echo "=== W737 SN65DSI86 eDP Color Depth Status ==="
  REG_5B="$(read_sn65_reg 5b)"
  REG_93="$(read_sn65_reg 93)"
  REG_94="$(read_sn65_reg 94)"
  REG_96="$(read_sn65_reg 96)"
  if [[ "${REG_5B}" == "00" ]]; then
    echo "Live hardware format: 24-bpp (8-bpc True Color, reg 0x5b=00, lanes=0x${REG_93:-?}, rate=0x${REG_94:-?}, train=0x${REG_96:-?})"
  elif [[ "${REG_5B}" == "01" ]]; then
    echo "Live hardware format: 18-bpp (6-bpc banding, reg 0x5b=01, lanes=0x${REG_93:-?}, rate=0x${REG_94:-?}, train=0x${REG_96:-?})"
  else
    echo "Live hardware format: unavailable (reg 0x5b=${REG_5B:-unreadable})"
  fi
  if [[ -f "${SRC}" ]]; then
    if grep -q "connector->display_info.bpc && connector->display_info.bpc <= 6" "${SRC}"; then
      echo "DKMS source (${SRC}): PATCHED (24-bpp default)"
    elif grep -q "connector->display_info.bpc <= 6" "${SRC}"; then
      echo "DKMS source (${SRC}): STOCK (18-bpp when bpc=0)"
    else
      echo "DKMS source (${SRC}): UNKNOWN"
    fi
  else
    echo "DKMS source missing: ${SRC}"
  fi
  exit 0
fi

if [[ ! -f "${SRC}" ]]; then
  echo "ERROR: Expected DKMS source not found: ${SRC}" >&2
  exit 1
fi

run_patch() {
  local action="$1"
  python3 - "${action}" "${SRC}" << 'PATCH24BPP'
from pathlib import Path
import re
import sys

action = sys.argv[1]
src_path = Path(sys.argv[2])
text = src_path.read_text(encoding="utf-8")

fn_re = re.compile(
    r"(static\s+unsigned\s+int\s+ti_sn_bridge_get_bpp\s*\(\s*struct\s+drm_connector\s*\*\s*connector\s*\)\s*\{\s*\n\s*if\s*\()"
    r"(connector->display_info\.bpc(?:\s*&&\s*connector->display_info\.bpc)?\s*<=\s*6)"
    r"(\))",
    flags=re.S,
)
matches = list(fn_re.finditer(text))
if len(matches) != 1:
    raise RuntimeError(f"Expected exactly 1 ti_sn_bridge_get_bpp match in {src_path}, found {len(matches)}")

m = matches[0]
cur = m.group(2)
has_nz_guard = "&&" in cur

if action == "apply":
    if has_nz_guard:
        print(f"Already patched {src_path} (24-bpp default)")
    else:
        new_cond = "connector->display_info.bpc && connector->display_info.bpc <= 6"
        patched = text[:m.start(2)] + new_cond + text[m.end(2):]
        src_path.write_text(patched, encoding="utf-8", newline="\n")
        print(f"Patched {src_path} cleanly: bpc==0 defaults to 24-bpp (8-bpc True Color)")
elif action == "revert":
    if not has_nz_guard:
        print(f"Already stock {src_path} (18-bpp when bpc=0)")
    else:
        new_cond = "connector->display_info.bpc <= 6"
        patched = text[:m.start(2)] + new_cond + text[m.end(2):]
        src_path.write_text(patched, encoding="utf-8", newline="\n")
        print(f"Reverted {src_path} cleanly to stock 18-bpp condition")
else:
    raise ValueError(f"Unknown action: {action}")
PATCH24BPP
}

if [[ "${MODE}" == "patch-only" ]]; then
  echo "=== Patching DKMS ti-sn65dsi86.c source only (--patch-only) ==="
  run_patch apply
  echo "DKMS source patched! Now run w737-kernel-dmabuf.sh (or rebuild gb2-display) before rebooting."
  exit 0
fi

ACTION="apply"
if [[ "${MODE}" == "rollback" ]]; then
  ACTION="revert"
fi

echo "=== [1/4] Updating ${SRC} (${ACTION}) ==="
run_patch "${ACTION}"

echo "=== [2/4] Backing up boot artifacts & rebuilding gb2-display DKMS for $(uname -r) ==="
KVER="$(uname -r)"
if [[ -f "${EFI_BOOT_DIR}/vmlinuz" && ! -f "${EFI_BOOT_DIR}/vmlinuz.stock" ]]; then
  cp -a "${EFI_BOOT_DIR}/vmlinuz" "${EFI_BOOT_DIR}/vmlinuz.stock"
fi
if [[ -f "${EFI_BOOT_DIR}/initrd.img" && ! -f "${EFI_BOOT_DIR}/initrd.img.stock" ]]; then
  cp -a "${EFI_BOOT_DIR}/initrd.img" "${EFI_BOOT_DIR}/initrd.img.stock"
fi
if [[ -f "${TI_MOD_DST}" && ! -f "${TI_MOD_DST}.stock" ]]; then
  cp -a "${TI_MOD_DST}" "${TI_MOD_DST}.stock"
fi

dkms remove -m gb2-display -v 1.0 -k "${KVER}" >/dev/null 2>&1 || true
dkms install -m gb2-display -v 1.0 -k "${KVER}" --force

for mod in msm ti-sn65dsi86 panel-w737; do
  if ! find "/lib/modules/${KVER}/updates/dkms" -name "${mod}.ko*" 2>/dev/null | grep -q .; then
    echo "ERROR: Mandatory display DKMS module missing for ${KVER}: ${mod}" >&2
    exit 1
  fi
done
echo "Verified msm, ti-sn65dsi86, and panel-w737 DKMS modules for ${KVER}"

echo "=== [3/4] Refreshing ${TI_MOD_DST} & updating initramfs for ${KVER} ==="
TI_NEW_MOD="$(find "/lib/modules/${KVER}/updates/dkms" -name "ti-sn65dsi86.ko*" | head -n 1)"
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

update-initramfs -u -k "${KVER}"
INITRD_LIST="$(lsinitramfs "/boot/initrd.img-${KVER}" 2>/dev/null || true)"
if ! grep -qiE 'ti[-_]sn65dsi86' <<< "${INITRD_LIST}" || ! grep -qiE 'ufs[-_]qcom' <<< "${INITRD_LIST}"; then
  echo "ERROR: initrd.img-${KVER} missing critical module (ti-sn65dsi86 or ufs_qcom); aborting EFI copy!" >&2
  exit 1
fi

echo "=== [4/4] Copying updated initrd.img to ${EFI_BOOT_DIR} ==="
cp -f "/boot/initrd.img-${KVER}" "${EFI_BOOT_DIR}/initrd.img"
sync

if [[ "${MODE}" == "rollback" ]]; then
  echo "Reverted ti-sn65dsi86 to stock 18-bpp! Run 'sudo reboot' to apply."
else
  echo "Installed 24-bpp (8-bpc True Color) ti-sn65dsi86 fix cleanly!"
  echo "Run 'sudo reboot' now to activate banding-free 24-bit color on Super AMOLED."
fi

#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run this script as root (e.g. curl ... | sudo bash)." >&2
  exit 1
fi

if ! mountpoint -q /boot/efi; then
  echo "ERROR: /boot/efi is not mounted!" >&2
  exit 1
fi

GALAXYBOOK2_LINUX_SHA="${GALAXYBOOK2_LINUX_SHA:-9e2d524b402c71e507c53a270487f8328f6fdbf9}"
RAW_BASE="https://raw.githubusercontent.com/Valadis2701/GalaxyBook2-Linux/${GALAXYBOOK2_LINUX_SHA}"
STOCK_DTB="/usr/lib/gb2-hw/dtbs/w737.dtb"
HOTPLUG_DTB="/boot/efi/w737-boot/w737-hotplug.dtb"
BACKUP_DIR="/var/backups/w737-usbc-119"
KVER="$(uname -r)"

if [[ ! -f "${STOCK_DTB}" ]]; then
  echo "ERROR: Stock 1.1.9 DTB not found at ${STOCK_DTB}" >&2
  exit 1
fi

if ! command -v dtc >/dev/null 2>&1; then
  echo "Installing device-tree-compiler..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends device-tree-compiler
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== [1/6] Saving one-time backup of working 1.1.9 setup ==="
if [[ ! -d "${BACKUP_DIR}" ]]; then
  mkdir -p "${BACKUP_DIR}"
  cp -f /usr/src/gb2-power-1.0/usbc/gb2_usbc.c "${BACKUP_DIR}/gb2_usbc.c"
  cp -f /usr/src/gb2-power-1.0/charger/gb2-charger.c "${BACKUP_DIR}/gb2-charger.c"
  if [[ -f /boot/efi/EFI/BOOT/grub.cfg ]]; then
    cp -f /boot/efi/EFI/BOOT/grub.cfg "${BACKUP_DIR}/grub.cfg"
  fi
  echo "Backup created at ${BACKUP_DIR}"
else
  echo "Backup already exists at ${BACKUP_DIR}; keeping original clean 1.1.9 backup."
fi

echo "=== [2/6] Building hybrid DTB (1.1.9 display + 9e2d524 USB-C hotplug) ==="
dtc -q -I dtb -O dts -o "${TMP_DIR}/w737-base.dts" "${STOCK_DTB}"

python3 - "${TMP_DIR}/w737-base.dts" "${TMP_DIR}/w737-hotplug.dts" << 'DTSPATCH'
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
    """Read a top-level property line inside node_text (depth 1 only). Returns '' for boolean flags."""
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
                lead = re.match(r"^[ \t]*", line).group(0)  # type: ignore[union-attr]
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

    # 1. regulator-vbus-port1: ensure regulator-boot-on, read TLMM & vbus1 phandles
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
        tlmm_ph = int(re.search(r"0x([0-9a-fA-F]+)", tlmm_raw).group(1), 16)  # type: ignore[union-attr]

    vbus1_ph_raw = get_own_prop(vbus1_block, "phandle")
    if vbus1_ph_raw:
        vbus1_ph = int(re.search(r"0x([0-9a-fA-F]+)", vbus1_ph_raw).group(1), 16)  # type: ignore[union-attr]
    else:
        vbus1_ph = alloc_phandle()
        vbus1_block = set_own_prop(vbus1_block, "phandle", f"phandle = <0x{vbus1_ph:x}>;", vbus1_indent)
    vbus1_block = set_own_prop(vbus1_block, "regulator-boot-on", "regulator-boot-on;", vbus1_indent)
    text = text[:ns] + vbus1_block + text[ne:]

    # 2. Port 1 (upper hub port): i2c@880000 -> s2mm005@33
    i0s, _, i0e = find_node_span(text, r"i2c@880000")
    p1s, _, p1e = find_node_span(text, r"s2mm005@33", i0s, i0e)
    p1_block = text[p1s:p1e]
    p1_indent = detect_indent(p1_block)
    p1_ph_raw = get_own_prop(p1_block, "phandle")
    if p1_ph_raw:
        port1_ph = int(re.search(r"0x([0-9a-fA-F]+)", p1_ph_raw).group(1), 16)  # type: ignore[union-attr]
    else:
        port1_ph = alloc_phandle()
        p1_block = set_own_prop(p1_block, "phandle", f"phandle = <0x{port1_ph:x}>;", p1_indent)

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

    # 3. Port 0 (lower charging port): i2c@a90000 -> s2mm005@33 (display/DP untouched)
    i12s, _, i12e = find_node_span(text, r"i2c@a90000")
    p0s, _, p0e = find_node_span(text, r"s2mm005@33", i12s, i12e)
    p0_block = text[p0s:p0e]
    p0_indent = detect_indent(p0_block)
    p0_ph_raw = get_own_prop(p0_block, "phandle")
    if p0_ph_raw:
        port0_ph = int(re.search(r"0x([0-9a-fA-F]+)", p0_ph_raw).group(1), 16)  # type: ignore[union-attr]
    else:
        port0_ph = alloc_phandle()
        p0_block = set_own_prop(p0_block, "phandle", f"phandle = <0x{port0_ph:x}>;", p0_indent)

    p0_props = [
        ("status", "status = \"okay\";"),
        ("samsung,port-index", "samsung,port-index = <0x00>;"),
        ("ccdir-gpios", f"ccdir-gpios = <0x{tlmm_ph:x} 0x26 0x00>;"),
    ]
    for pname, pstmt in p0_props:
        p0_block = set_own_prop(p0_block, pname, pstmt, p0_indent)

    if not has_child_node(p0_block, "connector"):
        conn0 = (
            f"{p0_indent}connector {{\n"
            f"{p0_indent}\tcompatible = \"usb-c-connector\";\n"
            f"{p0_indent}\tpower-role = \"dual\";\n"
            f"{p0_indent}\tdata-role = \"dual\";\n"
            f"{p0_indent}\ttry-power-role = \"sink\";\n"
            f"{p0_indent}}};"
        )
        p0_block = insert_child_before_end(p0_block, conn0)
    text = text[:p0s] + p0_block + text[p0e:]

    # 4. battery@b -> phandle
    bs, _, be = find_node_span(text, r"battery@b")
    bat_block = text[bs:be]
    bat_indent = detect_indent(bat_block)
    bat_ph_raw = get_own_prop(bat_block, "phandle")
    if bat_ph_raw:
        bat_ph = int(re.search(r"0x([0-9a-fA-F]+)", bat_ph_raw).group(1), 16)  # type: ignore[union-attr]
    else:
        bat_ph = alloc_phandle()
        bat_block = set_own_prop(bat_block, "phandle", f"phandle = <0x{bat_ph:x}>;", bat_indent)
        text = text[:bs] + bat_block + text[be:]

    # 5. charger@9 -> monitored-battery & power-supplies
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

    # 6. dwc3 nodes: inject snps,dis_u3_susphy_quirk next to snps,dis_u2_susphy_quirk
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

dtc -q -I dts -O dtb -o "${HOTPLUG_DTB}" "${TMP_DIR}/w737-hotplug.dts"
if [[ ! -s "${HOTPLUG_DTB}" ]]; then
  echo "ERROR: Compiled ${HOTPLUG_DTB} is missing or empty!" >&2
  exit 1
fi
ls -lh "${HOTPLUG_DTB}"

echo "=== [3/6] Installing 9e2d524 gb2_usbc.c & gb2-charger.c ==="
curl -fsSL --retry 3 "${RAW_BASE}/dkms/gb2-power-1.0/usbc/gb2_usbc.c" -o /usr/src/gb2-power-1.0/usbc/gb2_usbc.c
curl -fsSL --retry 3 "${RAW_BASE}/dkms/gb2-power-1.0/charger/gb2-charger.c" -o /usr/src/gb2-power-1.0/charger/gb2-charger.c

if ! grep -q "req_mv == 0 && req_ma == 0" /usr/src/gb2-power-1.0/charger/gb2-charger.c; then
  echo "ERROR: Expected SDI 0/0 fallback missing in downloaded gb2-charger.c!" >&2
  exit 1
fi

echo "=== [4/6] Rebuilding gb2-power DKMS & syncing initrd.img for ${KVER} ==="
dkms remove -m gb2-power -v 1.0 --all || true
dkms add -m gb2-power -v 1.0
dkms install -m gb2-power -v 1.0 -k "${KVER}" --force
depmod -a "${KVER}"
TMPDIR=/tmp update-initramfs -u -k "${KVER}"
if [[ -x /etc/initramfs/post-update.d/99-w737-esp-sync ]]; then
  /etc/initramfs/post-update.d/99-w737-esp-sync
fi

echo "=== [5/6] Switching GRUB Entry 1 to w737-hotplug.dtb ==="
if [[ -f /boot/efi/EFI/BOOT/grub.cfg ]]; then
  python3 - << 'GRUBUPD'
from pathlib import Path

cfg_path = Path("/boot/efi/EFI/BOOT/grub.cfg")
lines = cfg_path.read_text(encoding="utf-8").splitlines(keepends=True)

in_first = False
done_first = False
out = []
for line in lines:
    stripped = line.lstrip()
    if stripped.startswith("menuentry ") and not done_first and not in_first:
        in_first = True
    elif in_first and stripped.startswith("devicetree "):
        lead = line[:len(line) - len(stripped)]
        line = f"{lead}devicetree /w737-boot/w737-hotplug.dtb\n"
        done_first = True
        in_first = False
    elif in_first and stripped.startswith("}"):
        in_first = False
    out.append(line)

if not done_first:
    raise RuntimeError("Could not locate devicetree line in GRUB Entry 1")

cfg_path.write_text("".join(out), encoding="utf-8", newline="\n")
print("Updated /boot/efi/EFI/BOOT/grub.cfg Entry 1 -> /w737-boot/w737-hotplug.dtb")
GRUBUPD
  mkdir -p /boot/grub
  cp -f /boot/efi/EFI/BOOT/grub.cfg /boot/grub/grub.cfg
fi

echo "=== [6/6] Installing one-command rollback (/usr/local/sbin/w737-rollback-usbc) ==="
cat << 'ROLLBACK' > /usr/local/sbin/w737-rollback-usbc
#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run as root (sudo w737-rollback-usbc)." >&2
  exit 1
fi

BACKUP_DIR="/var/backups/w737-usbc-119"
KVER="$(uname -r)"

if [[ ! -f "${BACKUP_DIR}/gb2_usbc.c" || ! -f "${BACKUP_DIR}/gb2-charger.c" ]]; then
  echo "ERROR: Clean 1.1.9 backup not found in ${BACKUP_DIR}." >&2
  exit 1
fi

cp -f "${BACKUP_DIR}/gb2_usbc.c" /usr/src/gb2-power-1.0/usbc/gb2_usbc.c
cp -f "${BACKUP_DIR}/gb2-charger.c" /usr/src/gb2-power-1.0/charger/gb2-charger.c
if [[ -f "${BACKUP_DIR}/grub.cfg" ]] && mountpoint -q /boot/efi; then
  cp -f "${BACKUP_DIR}/grub.cfg" /boot/efi/EFI/BOOT/grub.cfg
  mkdir -p /boot/grub
  cp -f "${BACKUP_DIR}/grub.cfg" /boot/grub/grub.cfg
fi

dkms remove -m gb2-power -v 1.0 --all || true
dkms add -m gb2-power -v 1.0
dkms install -m gb2-power -v 1.0 -k "${KVER}" --force
depmod -a "${KVER}"
TMPDIR=/tmp update-initramfs -u -k "${KVER}"
if [[ -x /etc/initramfs/post-update.d/99-w737-esp-sync ]]; then
  /etc/initramfs/post-update.d/99-w737-esp-sync
fi

echo "Rolled back cleanly to 1.1.9 USB-C + DTB setup. Reboot now (sudo reboot)."
ROLLBACK
chmod +x /usr/local/sbin/w737-rollback-usbc

echo ""
echo "=================================================================="
echo " Hybrid USB-C Hotplug Experiment Ready!"
echo " - Reboot now:  sudo reboot"
echo " - Then test unplugging and replugging your USB-C hub."
echo " - Safe fallback: Entry 2 ('Safe Mode + Debug F9') & Entry 3"
echo "   ('Windows 11 ARM') were NOT modified."
echo " - One-command revert anytime:  sudo w737-rollback-usbc"
echo "=================================================================="

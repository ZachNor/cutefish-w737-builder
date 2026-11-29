#!/usr/bin/env python3
"""Patch gb2-charger.c so SM-W737 Samsung SDI gauges reporting 0/0 still charge."""

from pathlib import Path
import sys

DEFAULT_PATH = Path("/usr/src/gb2-power-1.0/charger/gb2-charger.c")

TARGET = """\tif (req_mv < 0 || req_ma < 0) {
\t\tchg->reason = "battery charge request unreadable";
\t\treturn 0;
\t}
\tif (req_mv < chg->charge_mv) {"""

REPLACEMENT = """\tif (req_mv < 0 || req_ma < 0) {
\t\tchg->reason = "battery charge request unreadable";
\t\treturn 0;
\t}
\tif (req_mv == 0 && req_ma == 0) {
\t\t/* SM-W737 SDI gauge reports 0/0 in Linux: fall back to firmware charge_mv and charge_ma */
\t\tchg->reason = "no pack request, using charger defaults";
\t\treturn min((int)charge_ma, GB2_CHG_MAX_MA);
\t}
\tif (req_mv < chg->charge_mv) {"""


def patch_file(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    if "no pack request, using charger defaults" in text:
        print(f"Already patched: {path}")
        return
    if TARGET not in text:
        raise RuntimeError(f"Expected anchor not found in {path}")
    path.write_text(text.replace(TARGET, REPLACEMENT, 1), encoding="utf-8", newline="\n")
    print(f"Patched successfully: {path}")


def main() -> int:
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_PATH
    patch_file(target)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

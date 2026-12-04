#!/usr/bin/env bash
set -euo pipefail

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "Run as root: sudo bash $0" >&2
  exit 1
fi

echo "=== [1/4] Stopping, disabling & removing fingerprint systemd services ==="
for svc in w737-fp-unlockd.service w737-fp-init.service qsee-supplicant-egis.service; do
  systemctl stop "${svc}" 2>/dev/null || true
  systemctl disable "${svc}" 2>/dev/null || true
  rm -f "/etc/systemd/system/${svc}"
done
systemctl daemon-reload
systemctl reset-failed 2>/dev/null || true

echo "=== [2/4] Unloading & removing w737_egisfp DKMS module and firmware ==="
modprobe -r w737_egisfp 2>/dev/null || rmmod w737_egisfp 2>/dev/null || true
dkms remove -m w737-egisfp -v 1.0 --all >/dev/null 2>&1 || true
rm -rf /usr/src/w737-egisfp-1.0
rm -f /var/lib/dkms/w737-egisfp-1.0.src.sha256
rm -f /etc/modules-load.d/w737-egisfp.conf
rm -f /etc/modprobe.d/w737-egisfp-blacklist.conf
rm -f /lib/firmware/egisfp64.mbn
depmod -a "$(uname -r)" 2>/dev/null || true

echo "=== [3/4] Removing fingerprint binaries, sources & runtime state ==="
rm -rf /usr/local/sbin/qsee-supplicant-egis \
  /usr/local/src/qsee-supplicant \
  /var/lib/qsee-supplicant \
  /usr/local/sbin/w737-fp-ctl \
  /usr/local/sbin/w737-fp-unlockd \
  /var/lib/w737-fp \
  /run/w737-fp.lock \
  /run/w737-fp-enroll.json

echo "=== [4/4] Cleaning W737 Control UI patch & restarting control service ==="
if [[ -f /usr/local/sbin/w737-device-control ]]; then
  python3 - << 'FPUNPATCH'
import os
from pathlib import Path
import py_compile
import tempfile

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")
orig = src

def remove_span(text: str, start_marker: str, end_marker: str) -> str:
    s_idx = text.find(start_marker)
    if s_idx == -1:
        return text
    e_idx = text.find(end_marker, s_idx)
    if e_idx == -1:
        raise RuntimeError(f"FPUNPATCH end marker missing after {start_marker!r}: {end_marker!r}")
    return text[:s_idx] + text[e_idx:]

src = remove_span(src, 'FP_CTL = "/usr/local/sbin/w737-fp-ctl"\n\n\n', 'def get_battery() -> dict[str, object]:')
src = src.replace('\n                "fp": get_fp_status(),', '')
src = src.replace(
    '        elif path == "/api/fp":\n            self._send_json(HTTPStatus.OK, {"ok": True, **get_fp_status()})\n',
    '',
)
src = src.replace(
    '        elif path == "/api/fp":\n'
    '            act = str(body.get("action", "")).strip()\n'
    '            res = fp_action(act, body)\n'
    '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)\n',
    '',
)
src = remove_span(
    src,
    '    <div class="card">\n      <h2><span>Vân tay (Egis ET510)</span>',
    '    <div class="card">\n      <h2><span>Bluetooth</span>',
)
src = src.replace('\n  if (s.fp) renderFp(s.fp);', '')
src = remove_span(src, 'let fpAutoUnlock = true;\n', 'async function pwr(action) {')

if src != orig:
    fd, tmp_name = tempfile.mkstemp(prefix=".w737-devctrl-", suffix=".py", dir=str(p.parent))
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        tmp_path.write_text(src, encoding="utf-8", newline="\n")
        py_compile.compile(str(tmp_path), doraise=True)
        os.chmod(tmp_path, 0o755)
        os.replace(tmp_path, p)
        print("Removed Egis ET510 Fingerprint controls from /usr/local/sbin/w737-device-control")
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise
else:
    print("w737-device-control already clean")
FPUNPATCH
fi

if systemctl is-enabled --quiet w737-device-control.service 2>/dev/null; then
  systemctl restart w737-device-control.service || true
fi

echo ""
echo "Fingerprint stack completely removed:"
echo "- Services remaining: $(systemctl list-unit-files 'w737-fp*' 'qsee-supplicant*' --no-legend 2>/dev/null | wc -l)"
echo "- DKMS w737-egisfp: $(dkms status w737-egisfp 2>/dev/null | wc -l)"
echo "Run 'sudo reboot' once to flush any remaining kernel/TrustZone state cleanly."

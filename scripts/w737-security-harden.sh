#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

TOKEN_FILE="/etc/w737-control.token"
APK_URL="https://github.com/ZachNor/cutefish-w737-builder/releases/download/w737-control-latest/W737Control.apk"
TMP_APK="/tmp/W737Control.apk"

echo "=== [1/5] Generating control token & upgrading W737Control APK ==="
if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  echo "ERROR: Waydroid container must be RUNNING so W737Control APK & token can be synced." >&2
  exit 1
fi

if [[ ! -s "${TOKEN_FILE}" ]]; then
  python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > "${TOKEN_FILE}"
fi
chown root:root "${TOKEN_FILE}"
chmod 0600 "${TOKEN_FILE}"

rm -f "${TMP_APK}"
curl -fsSL --retry 3 "${APK_URL}" -o "${TMP_APK}"
if [[ ! -s "${TMP_APK}" ]] || [[ $(wc -c < "${TMP_APK}") -lt 4096 ]]; then
  echo "ERROR: Downloaded W737Control.apk is missing or invalid." >&2
  rm -f "${TMP_APK}"
  exit 1
fi

cat "${TMP_APK}" | waydroid shell -- sh -c 'cat > /data/local/tmp/W737Control.apk'
rm -f "${TMP_APK}"

waydroid shell -- sh -c '
  pm uninstall com.w737.control >/dev/null 2>&1 || true
  pm install -r /data/local/tmp/W737Control.apk
  rm -f /data/local/tmp/W737Control.apk
'

APP_UG="$(waydroid shell -- sh -c 'stat -c "%u:%g" /data/data/com.w737.control 2>/dev/null || true' | tr -d '\r\n')"
if [[ -z "${APP_UG}" ]]; then
  echo "ERROR: Failed to locate /data/data/com.w737.control after APK install." >&2
  exit 1
fi

cat "${TOKEN_FILE}" | waydroid shell -- sh -c "
  mkdir -p /data/data/com.w737.control/files &&
  cat > /data/data/com.w737.control/files/host_token &&
  chown -R ${APP_UG} /data/data/com.w737.control/files &&
  chmod 0700 /data/data/com.w737.control/files &&
  chmod 0600 /data/data/com.w737.control/files/host_token &&
  dumpsys deviceidle whitelist +com.w737.control >/dev/null 2>&1 || true &&
  cmd appops set com.w737.control START_FOREGROUND allow >/dev/null 2>&1 || true &&
  cmd appops set com.w737.control RUN_IN_BACKGROUND allow >/dev/null 2>&1 || true &&
  cmd appops set com.w737.control RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1 || true &&
  am start-foreground-service -n com.w737.control/.BrightnessSyncService >/dev/null 2>&1 || true
"
echo "Installed token-authenticated W737Control.apk and synced ${TOKEN_FILE}"

echo "=== [2/5] Hardening /usr/local/sbin/w737-device-control (192.168.240.1 + token/CSRF guard) ==="
python3 - << 'W737DEVCTRLSEC'
from pathlib import Path
import py_compile
import re

dev_path = Path("/usr/local/sbin/w737-device-control")
if not dev_path.is_file():
    raise FileNotFoundError(f"{dev_path} does not exist")

src = dev_path.read_text(encoding="utf-8")

# 1. Ensure hmac + socket imports
if "import hmac\n" not in src or "import socket\n" not in src:
    imp_lines = []
    if "import hmac\n" not in src:
        imp_lines.append("import hmac\n")
    if "import socket\n" not in src:
        imp_lines.append("import socket\n")
    src = src.replace(
        "from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer\n",
        "from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer\n" + "".join(imp_lines),
        1,
    )

# 2. Add auth helpers + FreebindThreadingHTTPServer
if "def extract_cookie_token(" not in src:
    sec_helpers = (
        'TOKEN_PATH = Path("/etc/w737-control.token")\n'
        'BIND_HOST = "192.168.240.1"\n'
        'ALLOWED_HOSTS = {\n'
        '    f"{BIND_HOST}:{PORT}",\n'
        '    f"127.0.0.1:{PORT}",\n'
        '    f"localhost:{PORT}",\n'
        '    BIND_HOST,\n'
        '    "127.0.0.1",\n'
        '    "localhost",\n'
        '}\n'
        'ALLOWED_ORIGINS = {\n'
        '    f"http://{BIND_HOST}:{PORT}",\n'
        '    f"http://127.0.0.1:{PORT}",\n'
        '    f"http://localhost:{PORT}",\n'
        '}\n\n\n'
        'def load_auth_token() -> str:\n'
        '    try:\n'
        '        return TOKEN_PATH.read_text(encoding="utf-8").strip()\n'
        '    except OSError:\n'
        '        return ""\n\n\n'
        'def extract_cookie_token(cookie_header: str) -> str:\n'
        '    for part in cookie_header.split(";"):\n'
        '        k, sep, v = part.strip().partition("=")\n'
        '        if sep and k.strip() == "w737_tok":\n'
        '            return v.strip()\n'
        '    return ""\n\n\n'
        'class FreebindThreadingHTTPServer(ThreadingHTTPServer):\n'
        '    allow_reuse_address = True\n\n'
        '    def server_bind(self) -> None:\n'
        '        try:\n'
        '            self.socket.setsockopt(getattr(socket, "SOL_IP", 0), 15, 1)\n'
        '        except OSError:\n'
        '            pass\n'
        '        super().server_bind()\n\n\n'
    )
    if "def client_allowed(" not in src:
        raise RuntimeError("Could not find client_allowed() in w737-device-control")
    src = src.replace("def client_allowed(", sec_helpers + "def client_allowed(", 1)

# 3. Update ControlHandler._send to add security headers + Set-Cookie on header auth
if "X-Content-Type-Options" not in src:
    old_send = (
        '    def _send(self, code: int, ctype: str, data: bytes) -> None:\n'
        '        self.send_response(code)\n'
        '        self.send_header("Content-Type", ctype)\n'
        '        self.send_header("Content-Length", str(len(data)))\n'
        '        self.send_header("Cache-Control", "no-store")\n'
        '        self.end_headers()\n'
        '        self.wfile.write(data)\n'
    )
    new_send = (
        '    def _send(self, code: int, ctype: str, data: bytes) -> None:\n'
        '        self.send_response(code)\n'
        '        self.send_header("Content-Type", ctype)\n'
        '        self.send_header("Content-Length", str(len(data)))\n'
        '        self.send_header("Cache-Control", "no-store")\n'
        '        self.send_header("X-Content-Type-Options", "nosniff")\n'
        '        self.send_header("X-Frame-Options", "DENY")\n'
        '        tok = getattr(self, "_set_auth_cookie", None)\n'
        '        if tok:\n'
        '            self.send_header("Set-Cookie", f"w737_tok={tok}; Path=/; HttpOnly; SameSite=Strict")\n'
        '        self.end_headers()\n'
        '        self.wfile.write(data)\n'
    )
    if old_send not in src:
        raise RuntimeError("Could not find ControlHandler._send() in w737-device-control")
    src = src.replace(old_send, new_send, 1)

# 4. Update ControlHandler._guard to check IP, Host, Origin/Sec-Fetch-Site, and timing-safe token
if "forbidden host" not in src:
    guard_pattern = re.compile(
        r'    def _guard\(self\) -> bool:\n'
        r'        if not client_allowed\(self\.client_address\[0\]\):\n'
        r'            self\._send_json\(HTTPStatus\.FORBIDDEN, \{"ok": False, "error": "forbidden client IP"\}\)\n'
        r'            return False\n'
        r'        return True\n',
        flags=re.M,
    )
    new_guard = (
        '    def _guard(self) -> bool:\n'
        '        self._set_auth_cookie = None\n'
        '        if not client_allowed(self.client_address[0]):\n'
        '            self._send_json(HTTPStatus.FORBIDDEN, {"ok": False, "error": "forbidden client IP"})\n'
        '            return False\n'
        '        host = (self.headers.get("Host") or "").strip().lower()\n'
        '        if host not in ALLOWED_HOSTS:\n'
        '            self._send_json(HTTPStatus.FORBIDDEN, {"ok": False, "error": "forbidden host"})\n'
        '            return False\n'
        '        if getattr(self, "command", "") == "POST":\n'
        '            origin = (self.headers.get("Origin") or "").strip().lower()\n'
        '            if origin and origin not in ALLOWED_ORIGINS:\n'
        '                self._send_json(HTTPStatus.FORBIDDEN, {"ok": False, "error": "forbidden origin"})\n'
        '                return False\n'
        '            fetch_site = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()\n'
        '            if fetch_site == "cross-site":\n'
        '                self._send_json(HTTPStatus.FORBIDDEN, {"ok": False, "error": "cross-site blocked"})\n'
        '                return False\n'
        '        expected = load_auth_token()\n'
        '        if not expected:\n'
        '            self._send_json(HTTPStatus.UNAUTHORIZED, {"ok": False, "error": "auth token not configured"})\n'
        '            return False\n'
        '        hdr_tok = (self.headers.get("X-W737-Token") or "").strip()\n'
        '        auth_hdr = (self.headers.get("Authorization") or "").strip()\n'
        '        bearer_tok = auth_hdr[7:].strip() if auth_hdr.lower().startswith("bearer ") else ""\n'
        '        cookie_tok = extract_cookie_token(self.headers.get("Cookie") or "")\n'
        '        if hdr_tok and hmac.compare_digest(hdr_tok, expected):\n'
        '            self._set_auth_cookie = expected\n'
        '            return True\n'
        '        if bearer_tok and hmac.compare_digest(bearer_tok, expected):\n'
        '            return True\n'
        '        if cookie_tok and hmac.compare_digest(cookie_tok, expected):\n'
        '            return True\n'
        '        self._send_json(HTTPStatus.UNAUTHORIZED, {"ok": False, "error": "unauthorized"})\n'
        '        return False\n'
    )
    src, n = guard_pattern.subn(new_guard, src, count=1)
    if n != 1:
        raise RuntimeError("Could not find ControlHandler._guard() in w737-device-control")

# 5. Bind strictly to 192.168.240.1:8737 using FreebindThreadingHTTPServer
if "FreebindThreadingHTTPServer((BIND_HOST" not in src:
    src, n = re.subn(
        r'ThreadingHTTPServer\(\([^)]+\),\s*ControlHandler\)',
        'FreebindThreadingHTTPServer((BIND_HOST, PORT), ControlHandler)',
        src,
        count=1,
    )
    if n != 1:
        raise RuntimeError("Could not patch ThreadingHTTPServer bind call in w737-device-control")

dev_path.write_text(src, encoding="utf-8", newline="\n")
py_compile.compile(str(dev_path), doraise=True)
print(f"Patched & compiled {dev_path} cleanly")
W737DEVCTRLSEC

systemctl restart w737-device-control.service

echo "=== [3/5] Installing dedicated nftables host firewall (input-only, preserving Waydroid NAT) ==="
if ! command -v nft >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nftables
fi

mkdir -p /etc/nftables.d
cat << 'NFTFW' > /etc/nftables.d/w737-fw.nft
table inet w737_fw
delete table inet w737_fw

table inet w737_fw {
    chain input {
        type filter hook input priority 0; policy drop;

        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop

        iifname "waydroid0" accept

        # DHCPv4 & DHCPv6 client replies
        udp sport 67 udp dport 68 accept
        ip6 daddr fe80::/10 udp sport 547 udp dport 546 accept

        # Rate-limited ICMP & ICMPv6 discovery
        ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded, parameter-problem } limit rate 10/second accept
        ip6 nexthdr icmpv6 icmpv6 type { echo-request, destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } limit rate 20/second accept

        # LAN-only rate-limited SSH
        ip saddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } tcp dport 22 ct state new limit rate 10/minute accept
        ip6 saddr { fe80::/10, fc00::/7 } tcp dport 22 ct state new limit rate 10/minute accept
    }
}
NFTFW
chmod 0644 /etc/nftables.d/w737-fw.nft

NFT_BIN="$(command -v nft)"
cat << FWSVC > /etc/systemd/system/w737-firewall.service
[Unit]
Description=Galaxy Book2 W737 Host Input Firewall (preserves Waydroid NAT/forward)
After=network-pre.target
Before=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${NFT_BIN} -f /etc/nftables.d/w737-fw.nft
ExecReload=${NFT_BIN} -f /etc/nftables.d/w737-fw.nft
ExecStop=${NFT_BIN} delete table inet w737_fw

[Install]
WantedBy=multi-user.target
FWSVC

systemctl daemon-reload
systemctl enable --now w737-firewall.service
systemctl restart w737-firewall.service

echo "=== [4/5] Hardening SSH (zero-lockout) & tightening sudoers ==="
mkdir -p /etc/ssh/sshd_config.d
PASS_AUTH="yes"
if [[ -f /home/tablet/.ssh/authorized_keys ]] && grep -qE '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-)' /home/tablet/.ssh/authorized_keys; then
  PASS_AUTH="no"
fi

cat << SSHCONF > /etc/ssh/sshd_config.d/99-w737-hardening.conf
PermitRootLogin no
PermitEmptyPasswords no
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowTcpForwarding no
AllowUsers tablet
ClientAliveInterval 300
ClientAliveCountMax 2
PasswordAuthentication ${PASS_AUTH}
KbdInteractiveAuthentication ${PASS_AUTH}
SSHCONF
chmod 0644 /etc/ssh/sshd_config.d/99-w737-hardening.conf

sshd -t
systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service 2>/dev/null || true

cat << 'SSHCTL' > /usr/local/sbin/w737-ssh-ctl
#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run with sudo: sudo w737-ssh-ctl <status|lock-keys|enable-pass|off|on>" >&2
  exit 1
fi

CONF="/etc/ssh/sshd_config.d/99-w737-hardening.conf"
AUTH_KEYS="/home/tablet/.ssh/authorized_keys"

reload_sshd() {
  sshd -t
  systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service 2>/dev/null || true
}

cmd="${1:-status}"
case "${cmd}" in
  status)
    echo "SSH service: $(systemctl is-active ssh.service 2>/dev/null || systemctl is-active sshd.service 2>/dev/null || echo inactive)"
    echo "Port 22 listeners:"
    ss -tulpn 2>/dev/null | grep -E ':22\b' || echo "  (none)"
    grep -E '^(PasswordAuthentication|KbdInteractiveAuthentication)' "${CONF}" 2>/dev/null || true
    key_count=0
    if [[ -f "${AUTH_KEYS}" ]]; then
      key_count="$(grep -cE '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-)' "${AUTH_KEYS}" || true)"
    fi
    echo "Authorized keys for tablet: ${key_count}"
    ;;
  lock-keys)
    if [[ ! -f "${AUTH_KEYS}" ]] || ! grep -qE '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-)' "${AUTH_KEYS}"; then
      echo "REFUSED: No SSH public key found in ${AUTH_KEYS}. Run ssh-copy-id tablet@<IP> first to avoid lockout." >&2
      exit 1
    fi
    sed -i 's/^PasswordAuthentication .*/PasswordAuthentication no/; s/^KbdInteractiveAuthentication .*/KbdInteractiveAuthentication no/' "${CONF}"
    reload_sshd
    echo "SSH locked to public-key authentication only."
    ;;
  enable-pass)
    sed -i 's/^PasswordAuthentication .*/PasswordAuthentication yes/; s/^KbdInteractiveAuthentication .*/KbdInteractiveAuthentication yes/' "${CONF}"
    reload_sshd
    echo "SSH password authentication enabled."
    ;;
  off)
    systemctl disable --now ssh.service 2>/dev/null || systemctl disable --now sshd.service 2>/dev/null || true
    systemctl disable --now ssh.socket 2>/dev/null || true
    echo "SSH server disabled and stopped."
    ;;
  on)
    systemctl enable --now ssh.service 2>/dev/null || systemctl enable --now sshd.service 2>/dev/null || true
    echo "SSH server enabled and started."
    ;;
  *)
    echo "Usage: sudo w737-ssh-ctl {status|lock-keys|enable-pass|off|on}" >&2
    exit 2
    ;;
esac
SSHCTL
chmod 0755 /usr/local/sbin/w737-ssh-ctl

usermod -aG sudo tablet
SUDO_TMP="/tmp/90-tablet-nopasswd.tmp"
cat << 'SUDOCONF' > "${SUDO_TMP}"
tablet ALL=(ALL:ALL) ALL
tablet ALL=(root) NOPASSWD: /usr/local/sbin/w737-waydroid-init, /usr/bin/systemctl start waydroid-container.service, /bin/systemctl start waydroid-container.service
SUDOCONF
chmod 0440 "${SUDO_TMP}"
visudo -cf "${SUDO_TMP}"
mv -f "${SUDO_TMP}" /etc/sudoers.d/90-tablet-nopasswd
chown root:root /etc/sudoers.d/90-tablet-nopasswd
chmod 0440 /etc/sudoers.d/90-tablet-nopasswd

echo "=== [5/5] Applying kernel network sysctl hardening & running self-test ==="
cat << 'SYSCTLSEC' > /etc/sysctl.d/98-w737-security.conf
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
kernel.kptr_restrict = 1
kernel.dmesg_restrict = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.suid_dumpable = 0
SYSCTLSEC
chmod 0644 /etc/sysctl.d/98-w737-security.conf
sysctl --system >/dev/null

sleep 1
echo "--- Listener check ---"
ss -tulpn | grep -E ':(22|8737)\b' || true
if ss -tulpn | grep -q '0\.0\.0\.0:8737'; then
  echo "ERROR: port 8737 is still bound to 0.0.0.0!" >&2
  exit 1
fi

UNAUTH_CODE="$(curl -s -o /dev/null -w '%{http_code}' http://192.168.240.1:8737/api/status || true)"
AUTH_CODE="$(curl -s -o /dev/null -w '%{http_code}' -H "X-W737-Token: $(cat "${TOKEN_FILE}")" http://192.168.240.1:8737/api/status || true)"
echo "HTTP /api/status unauth=${UNAUTH_CODE}, auth=${AUTH_CODE}"
if [[ "${UNAUTH_CODE}" != "401" ]] || [[ "${AUTH_CODE}" != "200" ]]; then
  echo "ERROR: Token authentication self-test failed (expected unauth=401, auth=200)" >&2
  exit 1
fi

nft list table inet w737_fw >/dev/null
sshd -t
/usr/local/sbin/w737-ssh-ctl status

echo ""
echo "W737 Security Hardening COMPLETE!"

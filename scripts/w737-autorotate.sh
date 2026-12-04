#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-install}"

if [[ "${MODE}" == "--probe" ]]; then
  echo "=== W737 SLPI Accelerometer Probe ==="
  echo "Services (tqftpserv/rmtfs/pd-mapper):"
  systemctl is-active tqftpserv rmtfs pd-mapper 2>/dev/null || true
  ls -la /var/lib/tqftpserv /lib/firmware/qcom/sdm850/SAMSUNG/W737/ 2>/dev/null | head -n 25 || true
  python3 - << 'SLPIPROBE'
import ctypes
import os
import select
import struct
import subprocess
import time

out = subprocess.check_output(["qrtr-lookup"], text=True)
node = port = None
for line in out.splitlines():
    parts = line.split()
    if len(parts) >= 5 and parts[0] == "400":
        node, port = int(parts[3]), int(parts[4])
        break
assert node is not None, "QRTR service 400 (Snapdragon Sensor Core service) not found"
print(f"Found SLPI SSC service 400 at node={node} port={port}")


def vi(n: int) -> bytes:
    o = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        o.append(b | 0x80 if n else b)
        if not n:
            return bytes(o)


def pbb(f: int, d: bytes) -> bytes:
    return vi((f << 3) | 2) + vi(len(d)) + d


def pbf64(f: int, v: int) -> bytes:
    return vi((f << 3) | 1) + struct.pack("<Q", v)


def pbf32(f: int, v: int) -> bytes:
    return vi((f << 3) | 5) + struct.pack("<I", v)


def pbv(f: int, v: int) -> bytes:
    return vi((f << 3) | 0) + vi(v)


def pbf(f: int, v: float) -> bytes:
    return vi((f << 3) | 5) + struct.pack("<f", v)


def pbd(b: bytes) -> list[tuple[int, int, object]]:
    i, items = 0, []
    n = len(b)
    while i < n:
        tag = s = 0
        while True:
            c = b[i]
            i += 1
            tag |= (c & 0x7F) << s
            if not (c & 0x80):
                break
            s += 7
        f, w = tag >> 3, tag & 7
        if w == 0:
            v = s = 0
            while True:
                c = b[i]
                i += 1
                v |= (c & 0x7F) << s
                if not (c & 0x80):
                    break
                s += 7
        elif w == 1:
            v = b[i:i + 8]
            i += 8
        elif w == 2:
            ln = s = 0
            while True:
                c = b[i]
                i += 1
                ln |= (c & 0x7F) << s
                if not (c & 0x80):
                    break
                s += 7
            v = b[i:i + ln]
            i += ln
        elif w == 5:
            v = b[i:i + 4]
            i += 4
        else:
            break
        items.append((f, w, v))
    return items


def qmi_req(txn: int, pb: bytes) -> bytes:
    tlv1 = struct.pack("<BHH", 0x01, 2 + len(pb), len(pb)) + pb
    tlv10 = struct.pack("<BHB", 0x10, 1, 1)
    tlvs = tlv1 + tlv10
    return struct.pack("<BHHH", 0x00, txn, 0x0020, len(tlvs)) + tlvs


def ssc_req(low: int, high: int, msg_id: int, inner: bytes = b"") -> bytes:
    uid = pbf64(1, low) + pbf64(2, high)
    cfg = pbv(1, 1) + pbv(2, 0)
    body = (pbb(2, inner) if inner else b"") + pbv(3, 0)
    return pbb(1, uid) + pbf32(2, msg_id) + pbb(3, cfg) + pbb(4, body)


libc = ctypes.CDLL("libc.so.6", use_errno=True)
libc.socket.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
libc.socket.restype = ctypes.c_int
libc.sendto.argtypes = [
    ctypes.c_int,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_int,
    ctypes.c_void_p,
    ctypes.c_uint32,
]
libc.sendto.restype = ctypes.c_ssize_t
libc.recvfrom.argtypes = [
    ctypes.c_int,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_int,
    ctypes.c_void_p,
    ctypes.c_void_p,
]
libc.recvfrom.restype = ctypes.c_ssize_t

fd = libc.socket(42, 2, 0)
assert fd >= 0, f"socket AF_QIPCRTR failed errno={ctypes.get_errno()}"
addr = struct.pack("<HxxII", 42, node, port)
buf = ctypes.create_string_buffer(65536)


def send_pb(txn: int, pb: bytes) -> None:
    pkt = qmi_req(txn, pb)
    rc = libc.sendto(fd, pkt, len(pkt), 0, addr, len(addr))
    assert rc == len(pkt), f"sendto rc={rc} errno={ctypes.get_errno()}"


def recv_msg(timeout: float = 1.5):
    r, _, _ = select.select([fd], [], [], timeout)
    if not r:
        return None
    n = libc.recvfrom(fd, buf, len(buf), 0, None, None)
    if n < 7:
        return None
    pkt = buf.raw[:n]
    flags, _txn, mid, tlen = struct.unpack_from("<BHHH", pkt, 0)
    if flags != 0x04 or mid not in (0x0021, 0x0022):
        return ("qmi", flags, mid, pkt[7:7 + tlen])
    off = 7
    while off + 3 <= 7 + tlen:
        t, l = struct.unpack_from("<BH", pkt, off)
        v = pkt[off + 3:off + 3 + l]
        off += 3 + l
        if t == 0x02 and len(v) >= 2:
            plen = struct.unpack_from("<H", v, 0)[0]
            return ("pb", v[2:2 + plen])
    return None


accel_uid = None
raw_qmi_logs = 0
try:
    send_pb(1, ssc_req(0xABABABABABABABAB, 0xABABABABABABABAB, 512, pbb(1, b"accel") + pbv(3, 1)))
    send_pb(2, ssc_req(0xABABABABABABABAB, 0xABABABABABABABAB, 512, pbb(1, b"")))
    deadline = time.time() + 3.0
    while time.time() < deadline:
        item = recv_msg(0.6)
        if not item:
            if accel_uid:
                break
            continue
        if item[0] == "qmi":
            if raw_qmi_logs < 10:
                raw_qmi_logs += 1
                print(f"qmi flags=0x{item[1]:02x} mid=0x{item[2]:04x} tlvs={item[3].hex()}")
            continue
        for f, w, v in pbd(item[1]):
            if f == 2 and w == 2 and isinstance(v, bytes):
                ev = {ef: evv for ef, _, evv in pbd(v)}
                if 1 in ev and 3 in ev and struct.unpack("<I", ev[1])[0] == 768:
                    suid_fields = pbd(ev[3])
                    dtype = ""
                    uids: list[tuple[int, int]] = []
                    for sf, sw, sv in suid_fields:
                        if sf == 1 and sw == 2 and isinstance(sv, bytes):
                            dtype = sv.decode("utf-8", "ignore")
                        elif sf == 2 and sw == 2 and isinstance(sv, bytes):
                            ud = {uf: uv for uf, _, uv in pbd(sv)}
                            if 1 in ud and 2 in ud:
                                uids.append((
                                    struct.unpack("<Q", ud[1])[0],
                                    struct.unpack("<Q", ud[2])[0],
                                ))
                    print(f"SUID resp: data_type={dtype!r}, count={len(uids)}")
                    if dtype == "accel" and uids and not accel_uid:
                        accel_uid = uids[0]
    print("Accel SUID:", tuple(hex(x) for x in accel_uid) if accel_uid else None)
    if accel_uid:
        send_pb(3, ssc_req(accel_uid[0], accel_uid[1], 1))
        send_pb(4, ssc_req(accel_uid[0], accel_uid[1], 513, pbf(1, 5.0)))
        samples = 0
        deadline = time.time() + 4.5
        while time.time() < deadline and samples < 6:
            item = recv_msg(1.0)
            if not item or item[0] != "pb":
                continue
            for f, w, v in pbd(item[1]):
                if f == 2 and w == 2 and isinstance(v, bytes):
                    ev = {ef: evv for ef, _, evv in pbd(v)}
                    if 1 not in ev or 3 not in ev:
                        continue
                    emid = struct.unpack("<I", ev[1])[0]
                    if emid == 128:
                        for af, aw, av in pbd(ev[3]):
                            if af == 1 and aw == 2 and isinstance(av, bytes):
                                ad = pbd(av)
                                aid = next((vv for ff, _, vv in ad if ff == 1), None)
                                if aid in (0, 1, 20):
                                    vals = []
                                    for ff, ww, vv in ad:
                                        if ff == 2 and ww == 2 and isinstance(vv, bytes):
                                            for vf, vw, vvv in pbd(vv):
                                                if vf == 1 and vw == 2 and isinstance(vvv, bytes):
                                                    for xf, _xw, xv in pbd(vvv):
                                                        if xf == 2 and isinstance(xv, bytes):
                                                            vals.append(xv.decode("utf-8", "ignore"))
                                                        elif xf == 3 and isinstance(xv, bytes):
                                                            vals.append(round(struct.unpack("<f", xv)[0], 3))
                                    print(f"Attr {aid}: {vals}")
                    elif emid == 1025:
                        floats: list[float] = []
                        for df, dw, dv in pbd(ev[3]):
                            if df == 1 and dw == 5 and isinstance(dv, bytes):
                                floats.append(struct.unpack("<f", dv)[0])
                            elif df == 1 and dw == 2 and isinstance(dv, bytes):
                                floats.extend(struct.unpack(f"<{len(dv) // 4}f", dv))
                        if len(floats) >= 3:
                            samples += 1
                            print(
                                f"Sample {samples}: ax={floats[0]:+.3f}, "
                                f"ay={floats[1]:+.3f}, az={floats[2]:+.3f}"
                            )
finally:
    if accel_uid:
        try:
            send_pb(5, ssc_req(accel_uid[0], accel_uid[1], 10))
        except Exception:
            pass
    os.close(fd)
SLPIPROBE

  if [[ "${EUID}" -eq 0 ]]; then
    echo "=== Waydroid wm subcommands ==="
    timeout 3 waydroid shell -- wm 2>&1 | head -n 25 || true
  fi
  exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/4] Installing /usr/local/sbin/w737-autorotate (SLPI QRTR 400 daemon) ==="
cat << 'AUTOROTATED' > /usr/local/sbin/w737-autorotate
#!/usr/bin/env python3
"""Sleep-aware Qualcomm SLPI (QRTR 400) hardware auto-rotate daemon for Galaxy Book2 SM-W737."""
import ctypes
import math
import os
from pathlib import Path
import select
import signal
import struct
import subprocess
import time

SSC_SERVICE_ID = 400
AF_QIPCRTR = 42
SUID_LOW = 0xABABABABABABABAB
SUID_HIGH = 0xABABABABABABABAB
MSG_REQUEST_SUID = 512
MSG_RESPONSE_SUID = 768
MSG_ENABLE_CONTINUOUS = 513
MSG_DISABLE = 10
MSG_REPORT_MEASUREMENT = 1025
STABLE_SAMPLES = 3
RETRY_INTERVAL_S = 1.5

SWAP_1_3 = os.environ.get("SWAP_1_3", "0") == "1"
ALLOW_UPSIDE_DOWN = os.environ.get("ALLOW_UPSIDE_DOWN", "1") == "1"
SAMPLE_HZ = max(1.0, min(20.0, float(os.environ.get("SAMPLE_HZ", "5.0"))))

_STOP_REQUESTED = False


def _handle_sig(_signum: int, _frame: object) -> None:
    global _STOP_REQUESTED
    _STOP_REQUESTED = True


def vi(n: int) -> bytes:
    o = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        o.append(b | 0x80 if n else b)
        if not n:
            return bytes(o)


def pbb(f: int, d: bytes) -> bytes:
    return vi((f << 3) | 2) + vi(len(d)) + d


def pbf64(f: int, v: int) -> bytes:
    return vi((f << 3) | 1) + struct.pack("<Q", v)


def pbf32(f: int, v: int) -> bytes:
    return vi((f << 3) | 5) + struct.pack("<I", v)


def pbv(f: int, v: int) -> bytes:
    return vi((f << 3) | 0) + vi(v)


def pbf(f: int, v: float) -> bytes:
    return vi((f << 3) | 5) + struct.pack("<f", v)


def pbd(b: bytes) -> list[tuple[int, int, object]]:
    i, items = 0, []
    n = len(b)
    while i < n:
        tag = s = 0
        while True:
            c = b[i]
            i += 1
            tag |= (c & 0x7F) << s
            if not (c & 0x80):
                break
            s += 7
        f, w = tag >> 3, tag & 7
        if w == 0:
            v = s = 0
            while True:
                c = b[i]
                i += 1
                v |= (c & 0x7F) << s
                if not (c & 0x80):
                    break
                s += 7
        elif w == 1:
            v = b[i:i + 8]
            i += 8
        elif w == 2:
            ln = s = 0
            while True:
                c = b[i]
                i += 1
                ln |= (c & 0x7F) << s
                if not (c & 0x80):
                    break
                s += 7
            v = b[i:i + ln]
            i += ln
        elif w == 5:
            v = b[i:i + 4]
            i += 4
        else:
            break
        items.append((f, w, v))
    return items


def qmi_req(txn: int, pb: bytes) -> bytes:
    tlv1 = struct.pack("<BHH", 0x01, 2 + len(pb), len(pb)) + pb
    tlv10 = struct.pack("<BHB", 0x10, 1, 1)
    tlvs = tlv1 + tlv10
    return struct.pack("<BHHH", 0x00, txn, 0x0020, len(tlvs)) + tlvs


def ssc_req(low: int, high: int, msg_id: int, inner: bytes = b"") -> bytes:
    uid = pbf64(1, low) + pbf64(2, high)
    cfg = pbv(1, 1) + pbv(2, 0)
    body = (pbb(2, inner) if inner else b"") + pbv(3, 0)
    return pbb(1, uid) + pbf32(2, msg_id) + pbb(3, cfg) + pbb(4, body)


def classify_orientation(
    ax: float,
    ay: float,
    _az: float,
    swap_1_3: bool = False,
    allow_upside_down: bool = True,
) -> int | None:
    """Map SM-W737 SLPI accelerometer (m/s^2) to Android Surface rotation 0..3."""
    if math.hypot(ax, ay) < 5.0:
        return None
    abs_x, abs_y = abs(ax), abs(ay)
    if max(abs_x, abs_y) < min(abs_x, abs_y) * 1.45:
        return None
    if abs_y >= abs_x:
        if ay > 0:
            return 0
        return 2 if allow_upside_down else None
    if ax > 0:
        return 3 if swap_1_3 else 1
    return 1 if swap_1_3 else 3


def find_backlight_dir() -> Path | None:
    preferred = Path("/sys/class/backlight/w737_bl")
    if preferred.is_dir():
        return preferred
    base = Path("/sys/class/backlight")
    if base.is_dir():
        for child in sorted(base.iterdir()):
            if child.is_dir():
                return child
    return None


def is_display_awake(bl_dir: Path | None) -> bool:
    if bl_dir is None:
        return True
    try:
        bl_pwr = (bl_dir / "bl_power").read_text(encoding="utf-8").strip()
        if bl_pwr and bl_pwr != "0":
            return False
    except OSError:
        pass
    try:
        bright = (bl_dir / "brightness").read_text(encoding="utf-8").strip()
        if bright == "0":
            return False
    except OSError:
        pass
    return True


def waydroid_running() -> bool:
    try:
        res = subprocess.run(
            ["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-sH"],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
        return res.returncode == 0 and res.stdout.strip() == "RUNNING"
    except (OSError, subprocess.SubprocessError):
        return False


def apply_android_rotation(rot: int) -> str:
    """Apply rotation in Android only when native Auto-rotate tile is enabled.

    Returns 'applied', 'locked', or 'retry'.
    """
    if not waydroid_running():
        return "retry"
    cmd_str = (
        "export PATH=/system/bin:/system/xbin; "
        'cur="$(settings get system accelerometer_rotation 2>/dev/null)"; '
        'if [ "$cur" = "1" ]; then '
        f"wm user-rotation lock {rot} >/dev/null 2>&1 && "
        "wm user-rotation free >/dev/null 2>&1 && echo APPLIED; "
        "else echo LOCKED; fi"
    )
    try:
        res = subprocess.run(
            [
                "lxc-attach",
                "-P",
                "/var/lib/waydroid/lxc",
                "-n",
                "waydroid",
                "--clear-env",
                "--",
                "/system/bin/sh",
                "-c",
                cmd_str,
            ],
            capture_output=True,
            text=True,
            timeout=4,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return "retry"
    if res.returncode != 0:
        return "retry"
    out = res.stdout.strip()
    if "APPLIED" in out:
        return "applied"
    if "LOCKED" in out:
        return "locked"
    return "retry"


def find_ssc_node_port() -> tuple[int, int] | None:
    try:
        out = subprocess.check_output(["qrtr-lookup"], text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return None
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 5 and parts[0] == str(SSC_SERVICE_ID):
            return int(parts[3]), int(parts[4])
    return None


class SlpiAccelStream:
    def __init__(self, libc: ctypes.CDLL, node: int, port: int) -> None:
        self.libc = libc
        self.fd = libc.socket(AF_QIPCRTR, 2, 0)
        if self.fd < 0:
            raise OSError(ctypes.get_errno(), "socket(AF_QIPCRTR) failed")
        self.addr = struct.pack("<HxxII", AF_QIPCRTR, node, port)
        self.buf = ctypes.create_string_buffer(65536)
        self.txn = 0
        self.accel_uid: tuple[int, int] | None = None

    def _send_pb(self, pb: bytes) -> None:
        self.txn = (self.txn + 1) & 0xFFFF
        pkt = qmi_req(self.txn, pb)
        rc = self.libc.sendto(self.fd, pkt, len(pkt), 0, self.addr, len(self.addr))
        if rc != len(pkt):
            raise OSError(ctypes.get_errno(), "sendto(QRTR) failed")

    def _recv_pb(self, timeout: float = 1.0) -> bytes | None:
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return None
        n = self.libc.recvfrom(self.fd, self.buf, len(self.buf), 0, None, None)
        if n < 7:
            return None
        pkt = self.buf.raw[:n]
        flags, _txn, mid, tlen = struct.unpack_from("<BHHH", pkt, 0)
        if flags != 0x04 or mid not in (0x0021, 0x0022):
            return None
        off = 7
        while off + 3 <= 7 + tlen:
            t, l = struct.unpack_from("<BH", pkt, off)
            v = pkt[off + 3:off + 3 + l]
            off += 3 + l
            if t == 0x02 and len(v) >= 2:
                plen = struct.unpack_from("<H", v, 0)[0]
                return v[2:2 + plen]
        return None

    def start(self) -> bool:
        self._send_pb(ssc_req(SUID_LOW, SUID_HIGH, MSG_REQUEST_SUID, pbb(1, b"accel") + pbv(3, 1)))
        deadline = time.time() + 3.0
        while time.time() < deadline and not _STOP_REQUESTED:
            pb = self._recv_pb(0.6)
            if not pb:
                continue
            for f, w, v in pbd(pb):
                if f == 2 and w == 2 and isinstance(v, bytes):
                    ev = {ef: evv for ef, _, evv in pbd(v)}
                    if 1 in ev and 3 in ev and struct.unpack("<I", ev[1])[0] == MSG_RESPONSE_SUID:
                        for sf, sw, sv in pbd(ev[3]):
                            if sf == 2 and sw == 2 and isinstance(sv, bytes):
                                ud = {uf: uv for uf, _, uv in pbd(sv)}
                                if 1 in ud and 2 in ud:
                                    self.accel_uid = (
                                        struct.unpack("<Q", ud[1])[0],
                                        struct.unpack("<Q", ud[2])[0],
                                    )
                                    break
            if self.accel_uid:
                break
        if not self.accel_uid:
            return False
        self._send_pb(ssc_req(self.accel_uid[0], self.accel_uid[1], MSG_ENABLE_CONTINUOUS, pbf(1, SAMPLE_HZ)))
        return True

    def read_sample(self, timeout: float = 1.0) -> tuple[float, float, float] | None:
        pb = self._recv_pb(timeout)
        if not pb:
            return None
        for f, w, v in pbd(pb):
            if f == 2 and w == 2 and isinstance(v, bytes):
                ev = {ef: evv for ef, _, evv in pbd(v)}
                if 1 not in ev or 3 not in ev:
                    continue
                if struct.unpack("<I", ev[1])[0] != MSG_REPORT_MEASUREMENT:
                    continue
                floats: list[float] = []
                for df, dw, dv in pbd(ev[3]):
                    if df == 1 and dw == 5 and isinstance(dv, bytes):
                        floats.append(struct.unpack("<f", dv)[0])
                    elif df == 1 and dw == 2 and isinstance(dv, bytes):
                        floats.extend(struct.unpack(f"<{len(dv) // 4}f", dv))
                if len(floats) >= 3:
                    return floats[0], floats[1], floats[2]
        return None

    def close(self) -> None:
        if self.fd >= 0:
            if self.accel_uid:
                try:
                    self._send_pb(ssc_req(self.accel_uid[0], self.accel_uid[1], MSG_DISABLE))
                except OSError:
                    pass
            try:
                os.close(self.fd)
            except OSError:
                pass
            self.fd = -1


def init_libc() -> ctypes.CDLL:
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    libc.socket.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
    libc.socket.restype = ctypes.c_int
    libc.sendto.argtypes = [
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.c_uint32,
    ]
    libc.sendto.restype = ctypes.c_ssize_t
    libc.recvfrom.argtypes = [
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    libc.recvfrom.restype = ctypes.c_ssize_t
    return libc


def main() -> None:
    signal.signal(signal.SIGTERM, _handle_sig)
    signal.signal(signal.SIGINT, _handle_sig)

    libc = init_libc()
    bl_dir = find_backlight_dir()
    stream: SlpiAccelStream | None = None
    last_applied_rot: int | None = None
    candidate_rot: int | None = None
    candidate_count = 0
    last_apply_attempt = 0.0

    try:
        while not _STOP_REQUESTED:
            if not is_display_awake(bl_dir):
                if stream is not None:
                    stream.close()
                    stream = None
                candidate_rot = None
                candidate_count = 0
                time.sleep(1.0)
                continue

            if stream is None:
                loc = find_ssc_node_port()
                if loc is None:
                    time.sleep(2.0)
                    continue
                try:
                    candidate = SlpiAccelStream(libc, loc[0], loc[1])
                    if not candidate.start():
                        candidate.close()
                        time.sleep(2.0)
                        continue
                    stream = candidate
                except OSError:
                    time.sleep(2.0)
                    continue

            try:
                sample = stream.read_sample(timeout=1.0)
            except OSError:
                stream.close()
                stream = None
                time.sleep(1.0)
                continue

            if sample is None:
                continue

            rot = classify_orientation(
                sample[0], sample[1], sample[2],
                swap_1_3=SWAP_1_3,
                allow_upside_down=ALLOW_UPSIDE_DOWN,
            )
            if rot is None:
                candidate_rot = None
                candidate_count = 0
                continue

            if rot == candidate_rot:
                candidate_count += 1
            else:
                candidate_rot = rot
                candidate_count = 1

            if candidate_count >= STABLE_SAMPLES and rot != last_applied_rot:
                now = time.monotonic()
                if now - last_apply_attempt < RETRY_INTERVAL_S:
                    continue
                last_apply_attempt = now
                status = apply_android_rotation(rot)
                if status == "applied":
                    last_applied_rot = rot
                    print(f"Rotated Android display to {rot} (ax={sample[0]:+.2f}, ay={sample[1]:+.2f})", flush=True)
                elif status == "locked":
                    last_applied_rot = None
    finally:
        if stream is not None:
            stream.close()


if __name__ == "__main__":
    main()
AUTOROTATED
chmod 0755 /usr/local/sbin/w737-autorotate

if [[ ! -f /etc/default/w737-autorotate ]]; then
  cat << 'ROTENV' > /etc/default/w737-autorotate
# Optional tuning for w737-autorotate:
# SWAP_1_3=1 flips 90deg and 270deg portrait orientations if upside-down on your tablet.
SWAP_1_3=0
ALLOW_UPSIDE_DOWN=1
SAMPLE_HZ=5.0
ROTENV
  chmod 0644 /etc/default/w737-autorotate
fi

echo "=== [2/4] Installing & enabling w737-autorotate.service ==="
cat << 'ROTSVC' > /etc/systemd/system/w737-autorotate.service
[Unit]
Description=Galaxy Book2 W737 Qualcomm SLPI Hardware Auto-Rotate Daemon
After=multi-user.target waydroid-container.service

[Service]
Type=simple
EnvironmentFile=-/etc/default/w737-autorotate
ExecStart=/usr/local/sbin/w737-autorotate
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
ROTSVC
chmod 0644 /etc/systemd/system/w737-autorotate.service

systemctl daemon-reload
systemctl enable w737-autorotate.service
systemctl restart w737-autorotate.service

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  waydroid shell -- sh -c 'settings put system accelerometer_rotation 1' >/dev/null 2>&1 || true
fi

echo "=== [3/4] Removing landscape-locking compat flags so Portrait apps fill 100% screen ==="
python3 - << 'COMPATFIX'
from pathlib import Path
import py_compile
import re

p = Path("/usr/local/sbin/w737-battery-sync")
if p.is_file():
    src = p.read_text(encoding="utf-8")
    bad_flags = (
        "OVERRIDE_ANY_ORIENTATION",
        "OVERRIDE_UNDEFINED_ORIENTATION_TO_NOSENSOR",
        "OVERRIDE_USE_DISPLAY_LANDSCAPE_NATURAL_ORIENTATION",
    )
    updated = src
    for flag in bad_flags:
        updated = re.sub(rf'^[ \t]*"{re.escape(flag)}",?\r?\n', "", updated, flags=re.M)
    if updated != src:
        p.write_text(updated, encoding="utf-8", newline="\n")
        py_compile.compile(str(p), doraise=True)
        print(f"Cleaned landscape-only compat flags in {p}")
COMPATFIX

systemctl restart w737-battery-sync.service 2>/dev/null || true

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  waydroid shell -- sh -c '
    for pkg in $(pm list packages -3 2>/dev/null | sed "s/^package://"); do
      [ "${pkg}" = "com.w737.control" ] && continue
      am compat reset OVERRIDE_ANY_ORIENTATION "${pkg}" >/dev/null 2>&1 || true
      am compat reset OVERRIDE_UNDEFINED_ORIENTATION_TO_NOSENSOR "${pkg}" >/dev/null 2>&1 || true
      am compat reset OVERRIDE_USE_DISPLAY_LANDSCAPE_NATURAL_ORIENTATION "${pkg}" >/dev/null 2>&1 || true
    done
  ' || true
  echo "Reset landscape-forcing compat flags for existing 3rd-party Android apps."
fi

echo "=== [4/4] Status ==="
sleep 1
systemctl is-active w737-autorotate.service
journalctl -u w737-autorotate.service -n 10 --no-pager || true
echo ""
echo "W737 Auto-Rotate installed! Tilt tablet to test Portrait / Landscape."
echo "Toggling Android's built-in Quick Settings 'Auto-rotate' tile OFF/ON pauses/resumes rotation."

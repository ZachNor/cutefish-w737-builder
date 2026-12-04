#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-}"
if [[ "${MODE}" != "--probe" ]]; then
  echo "Run sensor calibration probe first (no sudo needed for SLPI read):"
  echo "  curl -fsSL ... | bash -s -- --probe"
  exit 1
fi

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
    # Query both specific "accel" and "" (all registered SLPI sensor types)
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

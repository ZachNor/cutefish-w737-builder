#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/4] Installing v4l2loopback + GStreamer libcamera & configuring /dev/video20 ==="
if ! command -v gst-launch-1.0 >/dev/null 2>&1 || ! command -v v4l2-ctl >/dev/null 2>&1 || ! modinfo v4l2loopback >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    v4l2loopback-dkms gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
    gstreamer1.0-libcamera libcamera-tools v4l-utils
fi

echo "v4l2loopback" > /etc/modules-load.d/v4l2loopback.conf
cat << 'MODOPT' > /etc/modprobe.d/v4l2loopback.conf
options v4l2loopback video_nr=20 card_label="Galaxy Book2 Camera" exclusive_caps=1 max_buffers=4
MODOPT

cat << 'UDEVRULE' > /etc/udev/rules.d/99-w737-v4l2loopback.rules
KERNEL=="video20", MODE="0666"
UDEVRULE

[[ -x /usr/local/sbin/w737-camera-ctl ]] && /usr/local/sbin/w737-camera-ctl stop >/dev/null 2>&1 || true
pkill -x gst-launch-1.0 2>/dev/null || true

V4L2_VER="$(python3 - << 'V4L2PATCH'
from pathlib import Path
import re

changed_ver = ""
for hdr in sorted(Path("/usr/src").glob("v4l2loopback-*/v4l2loopback_formats.h")):
    src = hdr.read_text(encoding="utf-8")
    updated = re.sub(
        r"(V4L2_PIX_FMT_MJPEG\b[^}]*?\.depth\s*=\s*)32",
        r"\g<1>8",
        src,
        count=1,
        flags=re.S,
    )
    if updated != src:
        hdr.write_text(updated, encoding="utf-8", newline="\n")
        changed_ver = hdr.parent.name.removeprefix("v4l2loopback-")
        break
print(changed_ver)
V4L2PATCH
)"

if [[ -n "${V4L2_VER}" ]]; then
  echo "Rebuilding v4l2loopback ${V4L2_VER} (MJPG depth=8 for Android 1843200 buffer limit)..."
  dkms build -m v4l2loopback -v "${V4L2_VER}" -k "$(uname -r)" --force
  dkms install -m v4l2loopback -v "${V4L2_VER}" -k "$(uname -r)" --force
fi

modprobe -r v4l2loopback 2>/dev/null || true
modprobe v4l2loopback video_nr=20 card_label="Galaxy Book2 Camera" exclusive_caps=1 max_buffers=4
chmod 0666 /dev/video20 2>/dev/null || true

NODES_FILE="/var/lib/waydroid/lxc/waydroid/config_nodes"
if [[ -f "${NODES_FILE}" ]] && ! grep -q "/dev/video20" "${NODES_FILE}"; then
  echo "lxc.mount.entry = /dev/video20 dev/video20 none bind,create=file,optional 0 0" >> "${NODES_FILE}"
  echo "Added /dev/video20 bind mount to ${NODES_FILE}"
fi

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  HOST_DEV="$(stat -c '%t:%T' /dev/video20 2>/dev/null || true)"
  CONT_DEV="$(waydroid shell -- stat -c '%t:%T' /dev/video20 2>/dev/null | tr -d '\r\n' || true)"
  if [[ -z "${CONT_DEV}" || "${HOST_DEV}" != "${CONT_DEV}" ]]; then
    waydroid shell -- umount /dev/video20 >/dev/null 2>&1 || true
    waydroid shell -- rm -f /dev/video20 >/dev/null 2>&1 || true
    lxc-device -P /var/lib/waydroid/lxc -n waydroid add /dev/video20 >/dev/null 2>&1 || true
    CONT_DEV="$(waydroid shell -- stat -c '%t:%T' /dev/video20 2>/dev/null | tr -d '\r\n' || true)"
    if [[ -n "${HOST_DEV}" && "${HOST_DEV}" != "${CONT_DEV}" ]]; then
      echo "NOTE: Container /dev/video20 (${CONT_DEV:-none}) differs from host (${HOST_DEV}) — run 'sudo reboot' once to bind the patched module."
    fi
  fi
  waydroid shell -- chmod 0666 /dev/video20 >/dev/null 2>&1 || true
fi

echo "=== [2/4] Installing /usr/local/sbin/w737-camera-ctl ==="
cat << 'CAMCTL' > /usr/local/sbin/w737-camera-ctl
#!/usr/bin/env python3
"""On-demand Galaxy Book2 Front (s5k5e3yx) / Back (s5k4h5yc) MJPEG camera bridge to /dev/video20."""
import fcntl
import json
import os
from pathlib import Path
import signal
import struct
import subprocess
import sys
import time

CAMERAS = {
    "front": "/base/soc@0/cci@ac4a000/i2c-bus@1/camera@10",
    "back": "/base/soc@0/cci@ac4a000/i2c-bus@0/camera@37",
}
DEV = "/dev/video20"
PID_FILE = Path("/run/w737-camera.pid")
MODE_FILE = Path("/run/w737-camera.mode")
LOG_FILE = Path("/tmp/w737-camera.log")

VIDIOC_S_FMT = 0xC0D05605
VIDIOC_S_PARM = 0xC0CC5616
V4L2_BUF_TYPE_VIDEO_OUTPUT = 2
V4L2_PIX_FMT_MJPEG = 0x47504A4D
V4L2_FIELD_NONE = 1
V4L2_COLORSPACE_JPEG = 7
V4L2_CAP_TIMEPERFRAME = 0x1000


def waydroid_running() -> bool:
    try:
        r = subprocess.run(["waydroid", "status"], capture_output=True, text=True, timeout=4, check=False)
        return "RUNNING" in r.stdout
    except Exception:
        return False


def restart_android_camera_hal() -> None:
    if not waydroid_running():
        return
    try:
        r = subprocess.run(["waydroid", "shell", "--", "test", "-e", DEV], capture_output=True, timeout=4, check=False)
        if r.returncode != 0:
            subprocess.run(
                ["lxc-device", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "add", DEV],
                capture_output=True,
                timeout=5,
                check=False,
            )
        subprocess.run(
            [
                "waydroid", "shell", "--", "sh", "-c",
                f"chmod 0666 {DEV} 2>/dev/null; "
                "killall android.hardware.camera.provider@2.7-external-service 2>/dev/null || "
                "kill -9 $(pidof android.hardware.camera.provider@2.7-external-service) 2>/dev/null || true",
            ],
            capture_output=True,
            timeout=8,
            check=False,
        )
    except Exception:
        pass


def get_status() -> dict[str, object]:
    if PID_FILE.is_file():
        try:
            pid = int(PID_FILE.read_text(encoding="utf-8").strip())
            if Path(f"/proc/{pid}").is_dir():
                mode = MODE_FILE.read_text(encoding="utf-8").strip() if MODE_FILE.is_file() else "unknown"
                if mode not in CAMERAS:
                    mode = "front"
                return {"mode": mode, "running": True, "pid": pid}
        except (OSError, ValueError):
            pass
    return {"mode": "off", "running": False}


def _kill_pid(pid: int, sig: int) -> None:
    try:
        os.killpg(pid, sig)
    except OSError:
        try:
            os.kill(pid, sig)
        except OSError:
            pass


def stop_camera(restart_hal: bool = True) -> dict[str, object]:
    if PID_FILE.is_file():
        try:
            pid = int(PID_FILE.read_text(encoding="utf-8").strip())
            _kill_pid(pid, signal.SIGTERM)
            deadline = time.monotonic() + 1.5
            while time.monotonic() < deadline and Path(f"/proc/{pid}").is_dir():
                time.sleep(0.1)
            if Path(f"/proc/{pid}").is_dir():
                _kill_pid(pid, signal.SIGKILL)
        except (OSError, ValueError):
            pass
    subprocess.run(["pkill", "-x", "gst-launch-1.0"], capture_output=True, check=False)
    PID_FILE.unlink(missing_ok=True)
    MODE_FILE.unlink(missing_ok=True)
    if restart_hal:
        restart_android_camera_hal()
    return {"ok": True, "mode": "off", "running": False}


def stream_camera(mode: str) -> int:
    if mode not in CAMERAS:
        return 1
    v4l_fd = os.open(DEV, os.O_RDWR)
    proc: subprocess.Popen[bytes] | None = None
    stopping = False

    def _on_stop(_signum: int, _frame: object) -> None:
        nonlocal stopping
        stopping = True
        if proc is not None and proc.poll() is None:
            proc.terminate()

    signal.signal(signal.SIGTERM, _on_stop)
    signal.signal(signal.SIGINT, _on_stop)

    try:
        fmt = struct.pack(
            "<IIIIIIIII172s",
            V4L2_BUF_TYPE_VIDEO_OUTPUT,
            0,
            1280,
            720,
            V4L2_PIX_FMT_MJPEG,
            V4L2_FIELD_NONE,
            0,
            524288,
            V4L2_COLORSPACE_JPEG,
            b"",
        )
        fcntl.ioctl(v4l_fd, VIDIOC_S_FMT, fmt)

        parm = struct.pack(
            "<IIIII184s",
            V4L2_BUF_TYPE_VIDEO_OUTPUT,
            V4L2_CAP_TIMEPERFRAME,
            0,
            1,
            30,
            b"",
        )
        try:
            fcntl.ioctl(v4l_fd, VIDIOC_S_PARM, parm)
        except OSError:
            pass

        cam_name = CAMERAS[mode]
        cmd = [
            "gst-launch-1.0", "-q",
            "libcamerasrc", f"camera-name={cam_name}",
            "!", "video/x-raw,width=1280,height=720",
            "!", "videoconvert",
            "!", "video/x-raw,format=I420,width=1280,height=720",
            "!", "jpegenc", "quality=85",
            "!", "fdsink", "fd=1",
        ]
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=sys.stderr, bufsize=0)
        assert proc.stdout is not None
        out_fd = proc.stdout.fileno()
        buf = bytearray()
        while not stopping:
            try:
                data = os.read(out_fd, 65536)
            except OSError:
                break
            if not data:
                break
            buf.extend(data)
            while True:
                soi = buf.find(b"\xff\xd8")
                if soi < 0:
                    if len(buf) > 2:
                        del buf[:-1]
                    break
                if soi > 0:
                    del buf[:soi]
                eoi = buf.find(b"\xff\xd9", 2)
                if eoi < 0:
                    if len(buf) > 2_000_000:
                        buf.clear()
                    break
                frame = bytes(buf[:eoi + 2])
                del buf[:eoi + 2]
                try:
                    os.write(v4l_fd, frame)
                except OSError:
                    pass
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                proc.kill()
        try:
            os.close(v4l_fd)
        except OSError:
            pass
    return 0


def start_camera(mode: str) -> dict[str, object]:
    if mode not in CAMERAS:
        return {"ok": False, "error": f"unknown mode: {mode}"}
    stop_camera(restart_hal=False)

    if not Path(DEV).exists():
        subprocess.run(
            ["modprobe", "v4l2loopback", "video_nr=20", "card_label=Galaxy Book2 Camera", "exclusive_caps=1", "max_buffers=4"],
            capture_output=True,
            check=False,
        )
    if not Path(DEV).exists():
        return {"ok": False, "error": f"{DEV} not found"}
    try:
        os.chmod(DEV, 0o666)
    except OSError:
        pass

    with LOG_FILE.open("w", encoding="utf-8") as log_fh:
        proc = subprocess.Popen(
            [sys.executable, "/usr/local/sbin/w737-camera-ctl", "--stream", mode],
            stdout=log_fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

    PID_FILE.write_text(f"{proc.pid}\n", encoding="utf-8")
    MODE_FILE.write_text(f"{mode}\n", encoding="utf-8")

    time.sleep(2.0)
    if proc.poll() is not None:
        stop_camera(restart_hal=False)
        err = LOG_FILE.read_text(encoding="utf-8", errors="ignore")[-400:] if LOG_FILE.is_file() else "pipeline exited"
        return {"ok": False, "mode": "off", "error": err}

    restart_android_camera_hal()
    return {"ok": True, "mode": mode, "running": True, "pid": proc.pid}


def main() -> int:
    args = sys.argv[1:]
    if len(args) >= 2 and args[0] == "--stream":
        return stream_camera(args[1])
    if not args or args[0] == "status":
        print(json.dumps(get_status()))
        return 0
    if args[0] == "stop":
        print(json.dumps(stop_camera(restart_hal=True)))
        return 0
    if args[0] == "start" and len(args) >= 2:
        res = start_camera(args[1])
        print(json.dumps(res))
        return 0 if res.get("ok") else 1
    print(json.dumps({"ok": False, "error": "usage: w737-camera-ctl [start front|back | stop | status]"}))
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
CAMCTL
chmod +x /usr/local/sbin/w737-camera-ctl

echo "=== [3/4] Patching W737 Control & button daemon (auto-stop camera on sleep) ==="
if [[ -f /usr/local/sbin/w737-device-control ]]; then
  python3 - << 'CAMPATCH'
from pathlib import Path

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")

if "get_camera_status(" not in src:
    helper_block = (
        'def get_camera_status() -> dict[str, object]:\n'
        '    rc, out, _ = run_cmd(["/usr/local/sbin/w737-camera-ctl", "status"], timeout=5)\n'
        '    if rc == 0 and out.strip():\n'
        '        try:\n'
        '            return json.loads(out)\n'
        '        except Exception:\n'
        '            pass\n'
        '    return {"mode": "off", "running": False}\n\n\n'
        'def set_camera_mode(mode: str) -> dict[str, object]:\n'
        '    cmd = ["/usr/local/sbin/w737-camera-ctl", "stop"] if mode == "off" else ["/usr/local/sbin/w737-camera-ctl", "start", mode]\n'
        '    rc, out, err = run_cmd(cmd, timeout=15)\n'
        '    if out.strip():\n'
        '        try:\n'
        '            return json.loads(out)\n'
        '        except Exception:\n'
        '            pass\n'
        '    return {"ok": rc == 0, "mode": mode if rc == 0 else "off", "error": err}\n\n\n'
    )

    replacements = [
        (
            'def find_backlight() -> Path | None:',
            helper_block + 'def find_backlight() -> Path | None:',
        ),
        (
            '                "battery": get_battery(),\n            })',
            '                "battery": get_battery(),\n                "camera": get_camera_status(),\n            })',
        ),
        (
            '        elif path == "/api/bt/devices":\n            self._send_json(HTTPStatus.OK, {"ok": True, **get_bt_devices()})',
            '        elif path == "/api/bt/devices":\n'
            '            self._send_json(HTTPStatus.OK, {"ok": True, **get_bt_devices()})\n'
            '        elif path == "/api/camera":\n'
            '            self._send_json(HTTPStatus.OK, {"ok": True, **get_camera_status()})',
        ),
        (
            '        elif path == "/api/power":',
            '        elif path == "/api/camera":\n'
            '            mode = str(body.get("mode", "off")).strip()\n'
            '            res = set_camera_mode(mode)\n'
            '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)\n'
            '        elif path == "/api/power":',
        ),
        (
            '    <div class="card">\n      <h2><span>Wi-Fi</span>',
            '    <div class="card">\n'
            '      <h2><span>Camera (5MP / 8MP)</span><span class="sub" id="camStatus">Đang tắt</span></h2>\n'
            '      <div class="sub">Bật khi cần chụp/video call; tự tắt khi tắt màn hình để tiết kiệm pin.</div>\n'
            '      <div class="row">\n'
            '        <button class="pri" onclick="setCam(\'front\')">Camera Trước</button>\n'
            '        <button class="pri" onclick="setCam(\'back\')">Camera Sau</button>\n'
            '        <button class="dang" onclick="setCam(\'off\')">Tắt Camera</button>\n'
            '      </div>\n'
            '    </div>\n\n'
            '    <div class="card">\n      <h2><span>Wi-Fi</span>',
        ),
        (
            '  renderBt(s.bluetooth.devices || []);',
            '  renderBt(s.bluetooth.devices || []);\n'
            '  if (s.camera) {\n'
            '    const cm = s.camera.mode;\n'
            '    const elCam = document.getElementById("camStatus");\n'
            '    if (elCam) elCam.textContent = cm === "front" ? "Camera Trước (Đang bật)" : (cm === "back" ? "Camera Sau (Đang bật)" : "Đang tắt");\n'
            '  }',
        ),
        (
            'async function pwr(action) {',
            'async function setCam(mode) {\n'
            '  const el = document.getElementById("camStatus");\n'
            '  if (el) el.textContent = mode === "off" ? "Đang tắt..." : "Đang bật...";\n'
            '  await api("/api/camera", "POST", { mode });\n'
            '  refreshStatus();\n'
            '}\n\n'
            'async function pwr(action) {',
        ),
    ]
    missing = [old for old, _ in replacements if old not in src]
    if missing:
        raise RuntimeError(f"CAMPATCH target(s) missing: {missing}")
    for old, new in replacements:
        src = src.replace(old, new, 1)
    p.write_text(src, encoding="utf-8", newline="\n")
    print("Patched w737-device-control with Camera Trước / Sau / Tắt Camera UI + API")
CAMPATCH
  systemctl restart w737-device-control.service || true
fi

if [[ -f /usr/local/sbin/w737-button-daemon ]]; then
  python3 - << 'BTNCAMPATCH'
from pathlib import Path

p = Path("/usr/local/sbin/w737-button-daemon")
src = p.read_text(encoding="utf-8")
if "/usr/local/sbin/w737-camera-ctl" not in src:
    target_sleep = (
        '        subprocess.Popen(\n'
        '            ["waydroid", "shell", "--", "input", "keyevent", "223"],\n'
        '            stdout=subprocess.DEVNULL,\n'
        '            stderr=subprocess.DEVNULL,\n'
        '        )'
    )
    add_stop = (
        '\n        subprocess.Popen(\n'
        '            ["/usr/local/sbin/w737-camera-ctl", "stop"],\n'
        '            stdout=subprocess.DEVNULL,\n'
        '            stderr=subprocess.DEVNULL,\n'
        '        )'
    )
    if target_sleep in src:
        src = src.replace(target_sleep, target_sleep + add_stop, 1)
    else:
        fallback = '        (bl / "brightness").write_text("0\\n", encoding="utf-8")'
        if fallback in src:
            src = src.replace(fallback, fallback + add_stop, 1)
        else:
            raise RuntimeError("BTNCAMPATCH could not locate screen-off block")
    p.write_text(src, encoding="utf-8", newline="\n")
    print("Patched w737-button-daemon to auto-stop camera on screen off")
BTNCAMPATCH
  systemctl restart w737-button-daemon.service || true
fi

echo "=== [4/4] Quick live test: starting Front Camera (MJPG 1280x720) & checking Android Camera HAL ==="
/usr/local/sbin/w737-camera-ctl start front || true
v4l2-ctl -d /dev/video20 --get-fmt-video | grep -E "Width/Height|Pixel Format|Size Image" || true
v4l2-ctl -d /dev/video20 --list-formats-ext || true
if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  sleep 2.5
  waydroid shell -- dumpsys media.camera 2>/dev/null | grep -iE "Number of camera|Camera ID|Facing|external" | head -n 20 || true
fi

echo ""
echo "Camera bridge ready! Open W737 Control (http://192.168.240.1:8737) to switch Camera Trước / Camera Sau / Tắt Camera."

#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/4] Installing v4l2loopback + GStreamer libcamera & configuring dual /dev/video20 + /dev/video21 ==="
if ! command -v gst-launch-1.0 >/dev/null 2>&1 || ! command -v v4l2-ctl >/dev/null 2>&1 || ! modinfo v4l2loopback >/dev/null 2>&1 || ! python3 -c "import PIL" >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    v4l2loopback-dkms gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
    gstreamer1.0-libcamera libcamera-tools v4l-utils python3-pil
fi

echo "v4l2loopback" > /etc/modules-load.d/v4l2loopback.conf
cat << 'MODOPT' > /etc/modprobe.d/v4l2loopback.conf
options v4l2loopback devices=2 video_nr=20,21 card_label="Galaxy Book2 Back Camera,Galaxy Book2 Front Camera" exclusive_caps=1,1 max_buffers=4
MODOPT

cat << 'UDEVRULE' > /etc/udev/rules.d/99-w737-v4l2loopback.rules
KERNEL=="video20|video21", MODE="0666"
UDEVRULE

[[ -x /usr/local/sbin/w737-camera-ctl ]] && /usr/local/sbin/w737-camera-ctl stop >/dev/null 2>&1 || true
systemctl stop w737-camera-autod.service 2>/dev/null || true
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
modprobe v4l2loopback devices=2 video_nr=20,21 card_label="Galaxy Book2 Back Camera,Galaxy Book2 Front Camera" exclusive_caps=1,1 max_buffers=4
chmod 0666 /dev/video20 /dev/video21 2>/dev/null || true

NODES_FILE="/var/lib/waydroid/lxc/waydroid/config_nodes"
if [[ -f "${NODES_FILE}" ]]; then
  for vnode in /dev/video20 /dev/video21; do
    rel_node="${vnode#/}"
    if ! grep -q "${vnode}" "${NODES_FILE}"; then
      echo "lxc.mount.entry = ${vnode} ${rel_node} none bind,create=file,optional 0 0" >> "${NODES_FILE}"
      echo "Added ${vnode} bind mount to ${NODES_FILE}"
    fi
  done
fi

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  for vnode in /dev/video20 /dev/video21; do
    HOST_DEV="$(stat -c '%t:%T' "${vnode}" 2>/dev/null || true)"
    CONT_DEV="$(waydroid shell -- stat -c '%t:%T' "${vnode}" 2>/dev/null | tr -d '\r\n' || true)"
    if [[ -z "${CONT_DEV}" || "${HOST_DEV}" != "${CONT_DEV}" ]]; then
      waydroid shell -- umount "${vnode}" >/dev/null 2>&1 || true
      waydroid shell -- rm -f "${vnode}" >/dev/null 2>&1 || true
      lxc-device -P /var/lib/waydroid/lxc -n waydroid add "${vnode}" >/dev/null 2>&1 || true
      CONT_DEV="$(waydroid shell -- stat -c '%t:%T' "${vnode}" 2>/dev/null | tr -d '\r\n' || true)"
      if [[ -n "${HOST_DEV}" && "${HOST_DEV}" != "${CONT_DEV}" ]]; then
        echo "NOTE: Container ${vnode} (${CONT_DEV:-none}) differs from host (${HOST_DEV}) — run 'sudo reboot' once to bind the dual camera nodes."
      fi
    fi
    waydroid shell -- chmod 0666 "${vnode}" >/dev/null 2>&1 || true
  done
fi

echo "=== [2/4] Installing /usr/local/sbin/w737-camera-ctl & w737-camera-autod ==="
cat << 'CAMCTL' > /usr/local/sbin/w737-camera-ctl
#!/usr/bin/env python3
"""On-demand Galaxy Book2 Dual Camera bridge (/dev/video20 Back + /dev/video21 Front) + auto-daemon."""
import fcntl
import io
import json
import os
from pathlib import Path
import re
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

CAMERAS = {
    "front": {
        "name": "/base/soc@0/cci@ac4a000/i2c-bus@1/camera@10",
        "src_w": 2568,
        "src_h": 1932,
        "out_w": 1440,
        "out_h": 1080,
    },
    "back": {
        "name": "/base/soc@0/cci@ac4a000/i2c-bus@0/camera@37",
        "src_w": 3256,
        "src_h": 2448,
        "out_w": 1440,
        "out_h": 1080,
    },
}
DEV_MAP = {
    "back": "/dev/video20",
    "front": "/dev/video21",
}
CAM_ID_MAP = {
    "120": "back",
    "121": "front",
}
SOCK_PATH = Path("/run/w737-camera.sock")
PID_FILE = Path("/run/w737-camera.pid")
MODE_FILE = Path("/run/w737-camera.mode")
FRAME_FILE = Path("/run/w737-camera-frame.jpg")
FRAME_TMP = Path("/run/w737-camera-frame.tmp")
LOG_FILE = Path("/tmp/w737-camera.log")
FOCUS_FILE = Path("/var/lib/w737-camera-focus")
AUTO_AF_FILE = Path("/var/lib/w737-camera-auto-af")
PREF_FILE = Path("/var/lib/w737-camera-default-mode")

VIDIOC_S_FMT = 0xC0D05605
VIDIOC_S_PARM = 0xC0CC5616
V4L2_BUF_TYPE_VIDEO_OUTPUT = 2
V4L2_PIX_FMT_MJPEG = 0x47504A4D
V4L2_FIELD_NONE = 1
V4L2_COLORSPACE_JPEG = 7
V4L2_CAP_TIMEPERFRAME = 0x1000

OPEN_RE = re.compile(
    r"\bCamera\s+(120|121)\s*:\s*Opened\b|Opening camera\s+(120|121)\b|connect call\b.*?\bcamera ID\s+(120|121)\b",
    re.I,
)
CLOSE_RE = re.compile(
    r"\bClosed Camera\s+(120|121)\b|\bdisconnect\b.*\bcamera\s+(120|121)\b|\bCamera\s+(120|121)\s*:\s*Shutting down\b",
    re.I,
)


def waydroid_running() -> bool:
    try:
        r = subprocess.run(
            ["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-sH"],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
        return r.returncode == 0 and r.stdout.strip() == "RUNNING"
    except Exception:
        return False


def waydroid_boot_completed() -> bool:
    try:
        r = subprocess.run(
            ["waydroid", "shell", "--", "getprop", "sys.boot_completed"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        return r.returncode == 0 and r.stdout.strip() == "1"
    except Exception:
        return False


def ensure_waydroid_video_nodes() -> bool:
    """Ensure host permissions and LXC config_nodes entries for /dev/video20 and /dev/video21."""
    for dev in DEV_MAP.values():
        if Path(dev).exists():
            try:
                os.chmod(dev, 0o666)
            except OSError:
                pass
    nodes_path = Path("/var/lib/waydroid/lxc/waydroid/config_nodes")
    if nodes_path.is_file():
        try:
            txt = nodes_path.read_text(encoding="utf-8")
            added = False
            for dev in DEV_MAP.values():
                rel = dev.lstrip("/")
                if not re.search(rf"(?m)^lxc\.mount\.entry\s*=\s*{re.escape(dev)}\s", txt):
                    txt = txt.rstrip("\n") + f"\nlxc.mount.entry = {dev} {rel} none bind,create=file,optional 0 0\n"
                    added = True
            if added:
                nodes_path.write_text(txt, encoding="utf-8", newline="\n")
        except OSError:
            pass
    return False


def restart_android_camera_hal() -> None:
    if not waydroid_running():
        return
    try:
        ensure_waydroid_video_nodes()
        subprocess.run(
            [
                "waydroid", "shell", "--", "sh", "-c",
                "chmod 0666 /dev/video20 /dev/video21 2>/dev/null; "
                "killall android.hardware.camera.provider@2.7-external-service 2>/dev/null || "
                "kill -9 $(pidof android.hardware.camera.provider@2.7-external-service) 2>/dev/null || true",
            ],
            capture_output=True,
            timeout=8,
            check=False,
        )
    except Exception:
        pass


def load_preferred_mode() -> str:
    try:
        val = PREF_FILE.read_text(encoding="utf-8").strip()
        if val in CAMERAS:
            return val
    except OSError:
        pass
    return "front"


def save_preferred_mode(mode: str) -> None:
    if mode not in CAMERAS:
        return
    try:
        PREF_FILE.parent.mkdir(parents=True, exist_ok=True)
        PREF_FILE.write_text(f"{mode}\n", encoding="utf-8")
    except OSError:
        pass


def make_dark_jpeg(w: int = 1440, h: int = 1080) -> bytes:
    try:
        from PIL import Image
        buf = io.BytesIO()
        Image.new("RGB", (w, h), (10, 12, 16)).save(buf, "JPEG", quality=70)
        return buf.getvalue()
    except Exception:
        return b""


def configure_v4l_output(v4l_fd: int, w: int = 1440, h: int = 1080) -> None:
    fmt = struct.pack(
        "<IIIIIIIII172s",
        V4L2_BUF_TYPE_VIDEO_OUTPUT,
        0,
        w,
        h,
        V4L2_PIX_FMT_MJPEG,
        V4L2_FIELD_NONE,
        0,
        1048576,
        V4L2_COLORSPACE_JPEG,
        b"",
    )
    try:
        fcntl.ioctl(v4l_fd, VIDIOC_S_FMT, fmt)
    except OSError:
        pass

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


def find_vcm_subdev() -> str | None:
    base = Path("/sys/class/video4linux")
    if not base.is_dir():
        return None
    for entry in sorted(base.iterdir()):
        if not entry.name.startswith("v4l-subdev"):
            continue
        try:
            name = (entry / "name").read_text(encoding="utf-8").strip().lower()
            if "dw9807" in name:
                return f"/dev/{entry.name}"
        except OSError:
            continue
    return None


def load_saved_focus() -> int:
    try:
        return max(0, min(1023, int(FOCUS_FILE.read_text(encoding="utf-8").strip())))
    except (OSError, ValueError):
        return 280


def load_auto_af() -> bool:
    try:
        return AUTO_AF_FILE.read_text(encoding="utf-8").strip() == "1"
    except OSError:
        return False


def save_auto_af(enabled: bool) -> None:
    try:
        AUTO_AF_FILE.parent.mkdir(parents=True, exist_ok=True)
        AUTO_AF_FILE.write_text("1\n" if enabled else "0\n", encoding="utf-8")
    except OSError:
        pass


def compute_sharpness(jpeg_bytes: bytes) -> float:
    """Measure center-crop Laplacian variance of a JPEG frame for contrast AF."""
    if not jpeg_bytes:
        return 0.0
    try:
        from PIL import Image, ImageFilter, ImageStat

        img = Image.open(io.BytesIO(jpeg_bytes)).convert("L")
        w, h = img.size
        if w >= 64 and h >= 64:
            img = img.crop((w // 4, h // 4, (3 * w) // 4, (3 * h) // 4))
        img.thumbnail((320, 240))
        edges = img.filter(
            ImageFilter.Kernel((3, 3), [0, 1, 0, 1, -4, 1, 0, 1, 0], scale=2, offset=128)
        )
        return float(ImageStat.Stat(edges).var[0])
    except Exception:
        return 0.0


_VCM_CUR_FOCUS: list[int] = [0]


def _ramp_vcm(
    subdev: str,
    target_val: int,
    max_step: int = 96,
    step_delay_s: float = 0.032,
    *,
    run_fn: object | None = None,
    sleep_fn: object | None = None,
) -> tuple[bool, str]:
    """Step dw9807 focus_absolute smoothly to avoid audible VCM spring clicks."""
    target = max(0, min(1023, int(target_val)))
    cur = max(0, min(1023, _VCM_CUR_FOCUS[0]))
    step = max(1, int(max_step))
    runner = run_fn or subprocess.run
    sleeper = sleep_fn or time.sleep

    steps: list[int] = []
    pos = cur
    while pos != target:
        pos = min(target, pos + step) if target > pos else max(target, pos - step)
        steps.append(pos)
    if not steps:
        steps = [target]

    last_err = ""
    for idx, step_val in enumerate(steps):
        r = runner(
            ["v4l2-ctl", "-d", subdev, "--set-ctrl", f"focus_absolute={step_val}"],
            capture_output=True,
            text=True,
            timeout=4,
            check=False,
        )
        if r.returncode != 0:
            return False, (r.stderr or "").strip()
        _VCM_CUR_FOCUS[0] = step_val
        last_err = (r.stderr or "").strip()
        if idx + 1 < len(steps) and step_delay_s > 0:
            sleeper(step_delay_s)
    return True, last_err


def _drive_vcm(subdev: str, focus_val: int) -> bool:
    ok, _ = _ramp_vcm(subdev, focus_val)
    return ok


def set_focus(val: int) -> dict[str, object]:
    subdev = find_vcm_subdev()
    if not subdev:
        return {"ok": False, "error": "dw9807 VCM not found"}
    focus_val = max(0, min(1023, int(val)))
    try:
        FOCUS_FILE.parent.mkdir(parents=True, exist_ok=True)
        FOCUS_FILE.write_text(f"{focus_val}\n", encoding="utf-8")
    except OSError:
        pass
    ok, err = _ramp_vcm(subdev, focus_val)
    return {"ok": ok, "focus": focus_val, "subdev": subdev, "error": err}


def _build_gst_cmd(cfg: dict[str, object]) -> list[str]:
    return [
        "gst-launch-1.0", "-q",
        "libcamerasrc", f"camera-name={cfg['name']}",
        "!", f"video/x-raw,width={cfg['src_w']},height={cfg['src_h']}",
        "!", "queue", "max-size-buffers=2", "leaky=downstream",
        "!", "videoscale", "method=1", "add-borders=false",
        "!", f"video/x-raw,width={cfg['out_w']},height={cfg['out_h']},pixel-aspect-ratio=1/1",
        "!", "videoconvert",
        "!", "video/x-raw,format=I420",
        "!", "queue", "max-size-buffers=2", "leaky=downstream",
        "!", "jpegenc", "quality=85",
        "!", "fdsink", "fd=1",
    ]


class CameraDaemon:
    """Manages standby /dev/video20 + /dev/video21 outputs, Android logcat triggers, and on-demand gst-launch-1.0."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.v4l_write_lock = threading.Lock()
        self.af_lock = threading.Lock()
        self.reconcile_evt = threading.Event()
        self.frame_ready_evt = threading.Event()
        self.shutdown_evt = threading.Event()
        self.frame_seq_cond = threading.Condition(self.lock)

        self.preferred_mode = load_preferred_mode()
        self.pinned_mode: str | None = None
        self.android_mode: str | None = None
        self.active_mode: str | None = None
        self.has_real_frame = False
        self.af_busy = False
        self.frame_seq = 0
        self.latest_frame = b""
        self.last_error = ""
        self.generation = 0

        self.v4l_fds: dict[str, int] = {}
        self.vcm_fd: int | None = None
        self.proc: subprocess.Popen[bytes] | None = None
        self.log_fh: object | None = None
        self.close_timer: threading.Timer | None = None
        self.dark_jpeg = make_dark_jpeg(1440, 1080)

    def ensure_v4l_open(self, target_mode: str | None = None) -> dict[str, int]:
        modes = (target_mode,) if target_mode in DEV_MAP else tuple(DEV_MAP.keys())
        for mode in modes:
            if mode in self.v4l_fds:
                continue
            dev_path = DEV_MAP[mode]
            if not Path(dev_path).exists():
                continue
            try:
                os.chmod(dev_path, 0o666)
            except OSError:
                pass
            try:
                fd = os.open(dev_path, os.O_RDWR)
            except OSError:
                continue
            configure_v4l_output(fd, 1440, 1080)
            self.v4l_fds[mode] = fd
            self.write_v4l_frame(mode, self.dark_jpeg)
        return self.v4l_fds

    def write_v4l_frame(self, mode: str, frame: bytes) -> None:
        if not frame:
            return
        with self.v4l_write_lock:
            fd = self.v4l_fds.get(mode)
            if fd is None:
                return
            try:
                os.write(fd, frame)
            except OSError:
                pass

    def write_dark_all(self) -> None:
        for mode in list(self.v4l_fds.keys()):
            self.write_v4l_frame(mode, self.dark_jpeg)

    def desired_mode_locked(self) -> str | None:
        if self.pinned_mode in CAMERAS:
            return self.pinned_mode
        if self.android_mode in CAMERAS:
            return self.android_mode
        return None

    def status_dict(self) -> dict[str, object]:
        with self.lock:
            mode = self.active_mode or "off"
            return {
                "ok": True,
                "mode": mode,
                "running": self.active_mode is not None,
                "preferred": self.preferred_mode,
                "pinned": self.pinned_mode,
                "android_active": self.android_mode is not None,
                "android_mode": self.android_mode,
                "standby": len(self.v4l_fds) == len(DEV_MAP),
                "devices": {m: m in self.v4l_fds for m in DEV_MAP},
                "has_frame": FRAME_FILE.is_file(),
                "focus": load_saved_focus(),
                "auto_af": load_auto_af(),
                "af_busy": self.af_busy,
                "error": self.last_error,
            }

    def _cancel_close_timer_locked(self) -> None:
        if self.close_timer is not None:
            self.close_timer.cancel()
            self.close_timer = None

    def _on_android_open(self, mode: str) -> None:
        if mode not in CAMERAS:
            return
        with self.lock:
            self._cancel_close_timer_locked()
            if self.android_mode != mode:
                self.android_mode = mode
                self.reconcile_evt.set()

    def _on_android_close(self, mode: str) -> None:
        if mode not in CAMERAS:
            return
        with self.lock:
            if self.android_mode != mode:
                return
            self._cancel_close_timer_locked()
            gen = self.generation + 1
            self.generation = gen

            def _expire() -> None:
                with self.lock:
                    if self.generation != gen:
                        return
                    self.close_timer = None
                    if self.android_mode == mode:
                        self.android_mode = None
                        self.reconcile_evt.set()

            t = threading.Timer(2.0, _expire)
            t.daemon = True
            self.close_timer = t
            t.start()

    def _stop_pipeline(self) -> None:
        with self.lock:
            proc = self.proc
            vcm_fd = self.vcm_fd
            log_fh = self.log_fh
            self.proc = None
            self.vcm_fd = None
            self.log_fh = None
            self.active_mode = None
            self.has_real_frame = False
            self.frame_seq = 0
            self.latest_frame = b""
            self.frame_ready_evt.clear()
            self.frame_seq_cond.notify_all()

        # Park VCM to 0 BEFORE stopping gst-launch-1.0, because s5k4h5yc owns the shared VCM power rail.
        if vcm_fd is not None:
            vcm_dev = find_vcm_subdev()
            if vcm_dev and _VCM_CUR_FOCUS[0] > 0:
                _ramp_vcm(vcm_dev, 0, max_step=96, step_delay_s=0.032)
                time.sleep(0.025)
            try:
                os.close(vcm_fd)
            except OSError:
                pass
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                proc.kill()
            except Exception:
                pass
        subprocess.run(["pkill", "-x", "gst-launch-1.0"], capture_output=True, check=False)
        if log_fh is not None:
            try:
                log_fh.close()
            except Exception:
                pass
        PID_FILE.unlink(missing_ok=True)
        MODE_FILE.unlink(missing_ok=True)
        FRAME_FILE.unlink(missing_ok=True)
        FRAME_TMP.unlink(missing_ok=True)
        self.write_dark_all()

    def _start_pipeline(self, mode: str) -> None:
        cfg = CAMERAS[mode]
        self.ensure_v4l_open(mode)
        self.write_v4l_frame(mode, self.dark_jpeg)

        # Open dw9807 only after s5k4h5yc streams first frame (s5k4h5yc powers the shared VCM rail).
        vcm_fd: int | None = None

        err_fh = LOG_FILE.open("w", encoding="utf-8")
        proc = subprocess.Popen(
            _build_gst_cmd(cfg),
            stdout=subprocess.PIPE,
            stderr=err_fh,
            bufsize=0,
        )

        with self.lock:
            self.proc = proc
            self.vcm_fd = vcm_fd
            self.log_fh = err_fh
            self.active_mode = mode
            self.has_real_frame = False
            self.last_error = ""
            self.frame_ready_evt.clear()
            gen = self.generation + 1
            self.generation = gen

        PID_FILE.write_text(f"{os.getpid()}\n", encoding="utf-8")
        MODE_FILE.write_text(f"{mode}\n", encoding="utf-8")

        t = threading.Thread(target=self._reader_loop, args=(proc, gen, mode), daemon=True)
        t.start()

    def _reader_loop(self, proc: subprocess.Popen[bytes], gen: int, mode: str) -> None:
        assert proc.stdout is not None
        out_fd = proc.stdout.fileno()
        buf = bytearray()
        frame_idx = 0
        first_frame_ts: float | None = None
        while not self.shutdown_evt.is_set():
            with self.lock:
                if self.proc is not proc or self.generation != gen:
                    return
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
                frame_idx += 1
                if first_frame_ts is None:
                    first_frame_ts = time.monotonic()
                if frame_idx < 12 and (time.monotonic() - first_frame_ts) < 2.0:
                    continue
                try:
                    FRAME_TMP.write_bytes(frame)
                    os.replace(FRAME_TMP, FRAME_FILE)
                except OSError:
                    pass
                just_became_ready = False
                with self.lock:
                    self.latest_frame = frame
                    self.frame_seq += 1
                    self.frame_seq_cond.notify_all()
                    if not self.has_real_frame:
                        self.has_real_frame = True
                        self.frame_ready_evt.set()
                        just_became_ready = (mode == "back")
                self.write_v4l_frame(mode, frame)
                if just_became_ready:
                    threading.Thread(target=self._init_back_vcm_on_ready, args=(gen,), daemon=True).start()

        rc = proc.poll()
        if rc is None:
            rc = proc.wait()
        with self.lock:
            if self.proc is proc:
                if rc not in (0, -15, -9, None):
                    self.last_error = LOG_FILE.read_text(encoding="utf-8", errors="ignore")[-300:] if LOG_FILE.is_file() else f"gst exit {rc}"
                self.proc = None
                self.active_mode = None
                self.has_real_frame = False
                self.reconcile_evt.set()

    def reconciler_loop(self) -> None:
        while not self.shutdown_evt.is_set():
            self.ensure_v4l_open()
            with self.lock:
                desired = self.desired_mode_locked()
                current = self.active_mode
                warming = (desired is not None and current == desired and not self.has_real_frame and self.android_mode == desired)
            if desired != current:
                if current is not None:
                    self._stop_pipeline()
                if desired is not None:
                    self._start_pipeline(desired)
                continue
            if warming and desired is not None:
                self.write_v4l_frame(desired, self.dark_jpeg)
                self.reconcile_evt.wait(0.05)
            else:
                self.reconcile_evt.wait(1.0)
            self.reconcile_evt.clear()
        self._stop_pipeline()

    def logcat_loop(self) -> None:
        hal_checked_for_boot = False
        while not self.shutdown_evt.is_set():
            if not waydroid_running() or not waydroid_boot_completed():
                if not waydroid_running():
                    hal_checked_for_boot = False
                    with self.lock:
                        if self.android_mode is not None:
                            self.android_mode = None
                            self.reconcile_evt.set()
                self.shutdown_evt.wait(2.0)
                continue

            self.ensure_v4l_open()
            newly_bound = ensure_waydroid_video_nodes()
            if newly_bound or not hal_checked_for_boot:
                try:
                    r = subprocess.run(
                        ["waydroid", "shell", "--", "dumpsys", "media.camera"],
                        capture_output=True,
                        text=True,
                        timeout=6,
                        check=False,
                    )
                    has_120 = bool(re.search(r"(?:Camera|Device)\s+120\b|/dev/video20|external/120\b", r.stdout))
                    has_121 = bool(re.search(r"(?:Camera|Device)\s+121\b|/dev/video21|external/121\b", r.stdout))
                    if newly_bound or not (has_120 and has_121):
                        self.write_dark_all()
                        restart_android_camera_hal()
                    hal_checked_for_boot = True
                except Exception:
                    pass

            log_proc: subprocess.Popen[str] | None = None
            try:
                log_proc = subprocess.Popen(
                    ["waydroid", "shell", "--", "logcat", "-v", "brief", "-T", "1", "Camera2ClientBase:D", "CameraService:I", "*:S"],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    errors="ignore",
                )
                assert log_proc.stdout is not None
                for line in log_proc.stdout:
                    if self.shutdown_evt.is_set():
                        break
                    m_open = OPEN_RE.search(line)
                    if m_open:
                        cam_id = next((g for g in m_open.groups() if g), None)
                        if cam_id in CAM_ID_MAP:
                            self._on_android_open(CAM_ID_MAP[cam_id])
                        continue
                    m_close = CLOSE_RE.search(line)
                    if m_close:
                        cam_id = next((g for g in m_close.groups() if g), None)
                        if cam_id in CAM_ID_MAP:
                            self._on_android_close(CAM_ID_MAP[cam_id])
            except Exception:
                pass
            finally:
                if log_proc is not None and log_proc.poll() is None:
                    log_proc.terminate()
            self.shutdown_evt.wait(2.0)

    def _wait_fresh_frame(self, min_seq: int, gen: int, timeout: float = 0.45) -> bytes:
        deadline = time.monotonic() + timeout
        with self.frame_seq_cond:
            while not self.shutdown_evt.is_set():
                if self.generation != gen or self.active_mode != "back":
                    return b""
                if self.frame_seq > min_seq and self.latest_frame:
                    return self.latest_frame
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return self.latest_frame if (self.generation == gen and self.active_mode == "back") else b""
                self.frame_seq_cond.wait(rem)
        return b""

    def _init_back_vcm_on_ready(self, gen: int) -> None:
        vcm_dev = find_vcm_subdev()
        vcm_fd: int | None = None
        if vcm_dev:
            try:
                vcm_fd = os.open(vcm_dev, os.O_RDWR)
            except OSError:
                vcm_fd = None
        with self.lock:
            if self.generation != gen or self.active_mode != "back":
                if vcm_fd is not None:
                    try:
                        os.close(vcm_fd)
                    except OSError:
                        pass
                return
            if vcm_fd is not None:
                self.vcm_fd = vcm_fd
        if vcm_dev and vcm_fd is not None:
            _VCM_CUR_FOCUS[0] = 0
            _ramp_vcm(vcm_dev, load_saved_focus(), max_step=96, step_delay_s=0.032)
        if load_auto_af():
            self._auto_af_on_open(gen)

    def _auto_af_on_open(self, gen: int) -> None:
        if self.shutdown_evt.wait(0.15):
            return
        with self.lock:
            if self.generation != gen or self.active_mode != "back":
                return
        self.run_autofocus(expected_gen=gen)

    def run_autofocus(self, expected_gen: int | None = None) -> dict[str, object]:
        subdev = find_vcm_subdev()
        if not subdev:
            return {"ok": False, "error": "dw9807 VCM not found"}
        if expected_gen is None:
            with self.lock:
                desired = self.desired_mode_locked()
            if desired == "back" and not self.frame_ready_evt.is_set():
                self.frame_ready_evt.wait(4.5)
        with self.lock:
            if self.active_mode != "back":
                return {"ok": False, "error": "Camera Sau chưa bật"}
            gen = self.generation
            if expected_gen is not None and gen != expected_gen:
                return {"ok": False, "error": "generation changed"}
        if not self.af_lock.acquire(blocking=False):
            return {"ok": False, "error": "Đang lấy nét tự động"}
        try:
            with self.lock:
                if self.active_mode != "back" or self.generation != gen:
                    return {"ok": False, "error": "Camera Sau đã chuyển hoặc tắt"}
                self.af_busy = True

            def _probe(pos: int) -> float | None:
                if not _drive_vcm(subdev, pos):
                    return None
                if self.shutdown_evt.wait(0.065):
                    return None
                with self.lock:
                    if self.active_mode != "back" or self.generation != gen:
                        return None
                    seq_before = self.frame_seq
                frame = self._wait_fresh_frame(seq_before, gen, timeout=0.35)
                if not frame:
                    return None
                return compute_sharpness(frame)

            best_pos = load_saved_focus()
            best_score = -1.0
            probes = 0
            for pos in (80, 200, 320, 440, 560, 680, 820):
                sc = _probe(pos)
                if sc is None:
                    set_focus(best_pos)
                    return {"ok": False, "error": "Quá trình lấy nét bị hủy"}
                probes += 1
                if sc > best_score:
                    best_score = sc
                    best_pos = pos

            fine_candidates = []
            for delta in (-60, -30, 30, 60):
                cand = max(0, min(1023, best_pos + delta))
                if cand != best_pos and cand not in fine_candidates:
                    fine_candidates.append(cand)
            for pos in fine_candidates:
                sc = _probe(pos)
                if sc is None:
                    set_focus(best_pos)
                    return {"ok": False, "error": "Quá trình lấy nét bị hủy"}
                probes += 1
                if sc > best_score:
                    best_score = sc
                    best_pos = pos

            res = set_focus(best_pos)
            res["sharpness"] = round(best_score, 2)
            res["probes"] = probes
            return res
        finally:
            with self.lock:
                self.af_busy = False
            self.af_lock.release()

    def handle_request(self, req: dict[str, object]) -> dict[str, object]:
        cmd = str(req.get("cmd", "status")).strip()
        with_hal = bool(req.get("with_hal", False))
        if cmd == "status":
            return self.status_dict()
        if cmd == "focus":
            return set_focus(int(req.get("value", 400)))
        if cmd == "autofocus":
            return self.run_autofocus()
        if cmd == "auto-af":
            if "enabled" in req:
                save_auto_af(bool(req["enabled"]))
            return {"ok": True, "auto_af": load_auto_af()}
        if cmd == "stop":
            with self.lock:
                self._cancel_close_timer_locked()
                self.pinned_mode = None
                self.android_mode = None
            self._stop_pipeline()
            if with_hal:
                restart_android_camera_hal()
            return self.status_dict()
        if cmd == "unpin":
            with self.lock:
                self.pinned_mode = None
                self.reconcile_evt.set()
            if with_hal:
                restart_android_camera_hal()
            return self.status_dict()
        if cmd in ("start", "prefer"):
            mode = str(req.get("mode", "")).strip()
            if mode not in CAMERAS:
                return {"ok": False, "error": f"unknown mode: {mode}"}
            save_preferred_mode(mode)
            with self.lock:
                self.preferred_mode = mode
                if cmd == "start":
                    self._cancel_close_timer_locked()
                    self.pinned_mode = mode
                self.reconcile_evt.set()
                need_wait = (cmd == "start" or self.android_mode is not None or self.pinned_mode is not None)
            if need_wait:
                self.frame_ready_evt.wait(6.5)
            if with_hal:
                restart_android_camera_hal()
            st = self.status_dict()
            if need_wait and not st.get("running") and st.get("error"):
                st["ok"] = False
            return st
        return {"ok": False, "error": f"unknown cmd: {cmd}"}

    def serve_forever(self) -> int:
        def _on_stop(_signum: int, _frame: object) -> None:
            self.shutdown_evt.set()
            self.reconcile_evt.set()

        signal.signal(signal.SIGTERM, _on_stop)
        signal.signal(signal.SIGINT, _on_stop)

        self.ensure_v4l_open()
        threading.Thread(target=self.reconciler_loop, daemon=True).start()
        threading.Thread(target=self.logcat_loop, daemon=True).start()

        SOCK_PATH.unlink(missing_ok=True)
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(str(SOCK_PATH))
        os.chmod(SOCK_PATH, 0o666)
        srv.listen(8)
        srv.settimeout(1.0)

        def _client(conn: socket.socket) -> None:
            try:
                data = conn.recv(4096).decode("utf-8", errors="ignore").strip()
                req = json.loads(data) if data else {"cmd": "status"}
                resp = self.handle_request(req)
            except Exception as exc:
                resp = {"ok": False, "error": str(exc)}
            try:
                conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
            except OSError:
                pass
            finally:
                conn.close()

        try:
            while not self.shutdown_evt.is_set():
                try:
                    conn, _ = srv.accept()
                    threading.Thread(target=_client, args=(conn,), daemon=True).start()
                except socket.timeout:
                    continue
        finally:
            srv.close()
            SOCK_PATH.unlink(missing_ok=True)
            for fd in list(self.v4l_fds.values()):
                try:
                    os.close(fd)
                except OSError:
                    pass
            self.v4l_fds.clear()
        return 0


def send_daemon_cmd(payload: dict[str, object], timeout: float = 12.0) -> dict[str, object] | None:
    if not SOCK_PATH.exists():
        return None
    try:
        cli = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        cli.settimeout(timeout)
        cli.connect(str(SOCK_PATH))
        cli.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        chunks: list[bytes] = []
        while True:
            part = cli.recv(4096)
            if not part:
                break
            chunks.append(part)
            if b"\n" in part:
                break
        cli.close()
        raw = b"".join(chunks).decode("utf-8", errors="ignore").strip()
        if raw:
            return json.loads(raw)
    except Exception:
        return None
    return None


def main() -> int:
    args = sys.argv[1:]
    if Path(sys.argv[0]).name == "w737-camera-autod" or "--daemon" in args:
        return CameraDaemon().serve_forever()

    with_hal = "--with-hal" in args
    clean_args = [a for a in args if a != "--with-hal"]
    cmd = clean_args[0] if clean_args else "status"

    if cmd == "focus" and len(clean_args) >= 2:
        try:
            val = int(clean_args[1])
        except ValueError:
            print(json.dumps({"ok": False, "error": "invalid focus value"}))
            return 1
        res = send_daemon_cmd({"cmd": "focus", "value": val}, timeout=6.0) or set_focus(val)
        print(json.dumps(res))
        return 0 if res.get("ok") else 1

    if cmd == "autofocus":
        res = send_daemon_cmd({"cmd": "autofocus"}, timeout=15.0) or {
            "ok": False,
            "error": "w737-camera-autod service not running",
        }
        print(json.dumps(res))
        return 0 if res.get("ok") else 1

    if cmd == "auto-af":
        sub = clean_args[1].lower() if len(clean_args) >= 2 else "status"
        if sub in ("on", "1", "true"):
            res = send_daemon_cmd({"cmd": "auto-af", "enabled": True}, timeout=3.0)
            if res is None:
                save_auto_af(True)
                res = {"ok": True, "auto_af": True}
        elif sub in ("off", "0", "false"):
            res = send_daemon_cmd({"cmd": "auto-af", "enabled": False}, timeout=3.0)
            if res is None:
                save_auto_af(False)
                res = {"ok": True, "auto_af": False}
        else:
            res = {"ok": True, "auto_af": load_auto_af()}
        print(json.dumps(res))
        return 0

    if cmd == "status":
        res = send_daemon_cmd({"cmd": "status"}, timeout=3.0) or {
            "ok": True,
            "mode": "off",
            "running": False,
            "preferred": load_preferred_mode(),
            "standby": False,
            "has_frame": FRAME_FILE.is_file(),
        }
        print(json.dumps(res))
        return 0

    if cmd in ("stop", "unpin"):
        res = send_daemon_cmd({"cmd": cmd, "with_hal": with_hal}, timeout=10.0)
        if res is None:
            subprocess.run(["pkill", "-x", "gst-launch-1.0"], capture_output=True, check=False)
            if with_hal:
                restart_android_camera_hal()
            res = {"ok": True, "mode": "off", "running": False, "preferred": load_preferred_mode()}
        print(json.dumps(res))
        return 0 if res.get("ok") else 1

    if cmd in ("start", "prefer") and len(clean_args) >= 2:
        mode = clean_args[1]
        res = send_daemon_cmd({"cmd": cmd, "mode": mode, "with_hal": with_hal}, timeout=15.0)
        if res is None:
            res = {"ok": False, "error": "w737-camera-autod service not running"}
        print(json.dumps(res))
        return 0 if res.get("ok") else 1

    print(json.dumps({"ok": False, "error": "usage: w737-camera-ctl [start|prefer front|back [--with-hal] | unpin | focus 0..1023 | autofocus | auto-af on|off | stop | status | --daemon]"}))
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
CAMCTL
chmod +x /usr/local/sbin/w737-camera-ctl
ln -sf /usr/local/sbin/w737-camera-ctl /usr/local/sbin/w737-camera-autod

cat << 'AUTODSVC' > /etc/systemd/system/w737-camera-autod.service
[Unit]
Description=Galaxy Book2 W737 Auto-On-Demand Dual Camera Daemon (/dev/video20 & /dev/video21)
After=waydroid-container.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/w737-camera-autod
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
AUTODSVC
systemctl daemon-reload
systemctl enable w737-camera-autod.service
systemctl restart w737-camera-autod.service
sleep 1

mkdir -p /usr/share/w737-camera
cat << 'CAMICON' > /usr/share/w737-camera/camera-icon.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">
  <rect width="128" height="128" rx="32" fill="#181b22"/>
  <rect x="20" y="34" width="88" height="64" rx="18" fill="#262b36" stroke="#8ab4f8" stroke-width="3"/>
  <path d="M46 34l6-10h24l6 10" fill="#262b36" stroke="#8ab4f8" stroke-width="3" stroke-linejoin="round"/>
  <circle cx="64" cy="66" r="21" fill="#0d1117" stroke="#a8c7fa" stroke-width="3.5"/>
  <circle cx="64" cy="66" r="10" fill="#8ab4f8"/>
  <circle cx="92" cy="48" r="4" fill="#3ddc84"/>
</svg>
CAMICON

cat << 'CAMHTML' > /usr/share/w737-camera/camera.html
<!DOCTYPE html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="theme-color" content="#000000">
<meta name="mobile-web-app-capable" content="yes">
<link rel="manifest" href="/camera-manifest.json">
<link rel="icon" href="/camera-icon.svg" type="image/svg+xml">
<title>Pixel Camera</title>
<style>
  :root {
    --bg: #000000;
    --surface: #1d2027;
    --surface-glass: rgba(24, 27, 34, 0.74);
    --tonal: #272b35;
    --text: #eef2fa;
    --muted: #a1a7b8;
    --accent: #a8c7fa;
    --accent-fg: #0b2347;
    --ok: #3ddc84;
  }
  * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; user-select: none; }
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100dvh; overflow: hidden;
    background: var(--bg); color: var(--text);
    font-family: system-ui, -apple-system, Roboto, sans-serif;
  }
  .app {
    display: flex; flex-direction: row; width: 100%; height: 100dvh;
    padding: env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left);
  }
  .stage {
    position: relative; flex: 1; min-width: 0; min-height: 0;
    margin: 12px 0 12px 12px; border-radius: 28px; overflow: hidden;
    background: #08090c; display: flex; align-items: center; justify-content: center;
  }
  #stream {
    width: 100%; height: 100%; object-fit: contain;
    transition: transform 0.2s ease, opacity 0.2s ease;
    opacity: 0;
  }
  #stream.ready { opacity: 1; }
  .grid-overlay {
    position: absolute; inset: 0; pointer-events: none; display: none;
  }
  .grid-overlay.on { display: block; }
  .grid-overlay::before, .grid-overlay::after {
    content: ""; position: absolute; inset: 0;
  }
  .grid-overlay::before {
    background:
      linear-gradient(to right, transparent 33.2%, rgba(255,255,255,0.22) 33.3%, transparent 33.5%, transparent 66.5%, rgba(255,255,255,0.22) 66.6%, transparent 66.8%),
      linear-gradient(to bottom, transparent 33.2%, rgba(255,255,255,0.22) 33.3%, transparent 33.5%, transparent 66.5%, rgba(255,255,255,0.22) 66.6%, transparent 66.8%);
  }
  .flash {
    position: absolute; inset: 0; background: #ffffff; opacity: 0;
    pointer-events: none; transition: opacity 0.16s ease-out;
  }
  .flash.fire { opacity: 0.85; transition: none; }
  .top-pill {
    position: absolute; top: 16px; left: 16px; z-index: 5;
    display: flex; align-items: center; gap: 10px;
    background: var(--surface-glass); backdrop-filter: blur(12px);
    padding: 6px 14px 6px 6px; border-radius: 999px;
    border: 1px solid rgba(255,255,255,0.08);
  }
  .back-btn {
    width: 34px; height: 34px; border-radius: 50%; border: 0;
    background: rgba(255,255,255,0.1); color: var(--text);
    display: grid; place-items: center; cursor: pointer; font-size: 18px;
  }
  .dot {
    width: 9px; height: 9px; border-radius: 50%; background: var(--muted);
  }
  .dot.live { background: var(--ok); box-shadow: 0 0 8px var(--ok); }
  .sensor-label { font-size: 13px; font-weight: 600; letter-spacing: 0.2px; }
  .placeholder {
    position: absolute; inset: 0; display: flex; flex-direction: column;
    align-items: center; justify-content: center; gap: 10px; color: var(--muted);
    pointer-events: none; font-size: 14px;
  }
  .placeholder.hide { display: none; }
  .toast {
    position: absolute; bottom: 20px; left: 50%; transform: translateX(-50%) translateY(16px);
    background: var(--surface-glass); backdrop-filter: blur(12px);
    color: var(--text); padding: 10px 18px; border-radius: 999px;
    font-size: 13px; font-weight: 500; opacity: 0; pointer-events: none;
    transition: opacity 0.2s, transform 0.2s; z-index: 6;
    border: 1px solid rgba(168,199,250,0.28);
  }
  .toast.show { opacity: 1; transform: translateX(-50%) translateY(0); }
  .focus-pill {
    position: absolute; bottom: 16px; left: 16px; z-index: 5;
    display: none; align-items: center; gap: 10px;
    background: var(--surface-glass); backdrop-filter: blur(12px);
    padding: 8px 14px; border-radius: 999px;
    border: 1px solid rgba(255,255,255,0.08); font-size: 12px; color: var(--muted);
  }
  .focus-pill.show { display: flex; }
  .focus-pill input[type=range] { width: 150px; height: 24px; accent-color: var(--accent); margin: 0; }
  .af-mini-btn {
    border: 0; border-radius: 999px; padding: 5px 10px;
    background: var(--accent); color: var(--accent-fg);
    font-size: 11px; font-weight: 700; cursor: pointer;
  }
  .af-mini-btn:disabled { opacity: 0.5; cursor: default; }

  .rail {
    width: 126px; display: flex; flex-direction: column;
    align-items: center; justify-content: space-between;
    padding: 22px 12px;
  }
  .tools { display: flex; flex-direction: column; gap: 12px; align-items: center; }
  .tool-btn {
    width: 44px; height: 44px; border-radius: 50%; border: 0;
    background: var(--tonal); color: var(--text);
    display: grid; place-items: center; cursor: pointer;
    transition: background 0.15s, color 0.15s, transform 0.12s;
  }
  .tool-btn:active { transform: scale(0.92); }
  .tool-btn.active { background: var(--accent); color: var(--accent-fg); }

  .shutter-wrap { display: flex; align-items: center; justify-content: center; }
  .shutter {
    width: 82px; height: 82px; border-radius: 50%;
    border: 4px solid rgba(255,255,255,0.92); background: transparent;
    padding: 5px; cursor: pointer; display: grid; place-items: center;
  }
  .shutter-core {
    width: 100%; height: 100%; border-radius: 50%; background: #ffffff;
    transition: transform 0.12s ease, background 0.12s ease;
  }
  .shutter:active .shutter-core, .shutter.busy .shutter-core {
    transform: scale(0.86); background: var(--accent);
  }

  .bottom-actions { display: flex; flex-direction: column; gap: 16px; align-items: center; }
  .flip-btn {
    width: 52px; height: 52px; border-radius: 50%; border: 0;
    background: var(--tonal); color: var(--text);
    display: grid; place-items: center; cursor: pointer;
  }
  .flip-btn svg { transition: transform 0.35s cubic-bezier(0.2, 0.8, 0.2, 1); }
  .flip-btn.spin svg { transform: rotate(180deg); }
  .thumb {
    width: 52px; height: 52px; border-radius: 50%; overflow: hidden;
    border: 2px solid rgba(255,255,255,0.3); background: var(--surface);
    cursor: pointer; padding: 0; display: grid; place-items: center;
  }
  .thumb img { width: 100%; height: 100%; object-fit: cover; display: none; }
  .thumb img.has { display: block; }

  .modal {
    position: fixed; inset: 0; background: rgba(0,0,0,0.94); z-index: 20;
    display: none; flex-direction: column; align-items: center; justify-content: center; padding: 20px;
  }
  .modal.open { display: flex; }
  .modal img { max-width: 100%; max-height: 82dvh; border-radius: 18px; object-fit: contain; }
  .modal button {
    margin-top: 16px; border: 0; border-radius: 999px; padding: 12px 26px;
    background: var(--accent); color: var(--accent-fg); font-size: 15px; font-weight: 600; cursor: pointer;
  }

  @media (orientation: portrait) {
    .app { flex-direction: column; }
    .stage { margin: 12px 12px 0 12px; }
    .rail {
      width: 100%; height: 158px; flex-direction: column;
      justify-content: center; gap: 14px; padding: 10px 18px 14px;
    }
    .tools { flex-direction: row; gap: 18px; }
    .bottom-actions {
      position: relative; width: 100%; flex-direction: row; justify-content: space-around;
    }
    .rail-main {
      width: 100%; display: flex; flex-direction: row;
      align-items: center; justify-content: space-evenly;
    }
  }
  @media (orientation: landscape) {
    .rail-main {
      display: flex; flex-direction: column; align-items: center; gap: 26px;
    }
  }
</style>
</head>
<body>
<div class="app">
  <div class="stage">
    <div class="top-pill">
      <button class="back-btn" onclick="goBack()" title="Quay lại W737 Control">&#8592;</button>
      <span class="dot" id="liveDot"></span>
      <span class="sensor-label" id="sensorLabel">Đang khởi động Camera...</span>
    </div>
    <div class="placeholder" id="placeholder">Đang cân bằng màu & khởi động camera...</div>
    <img id="stream" alt="Camera preview">
    <div class="grid-overlay" id="gridOverlay"></div>
    <div class="flash" id="flash"></div>
    <div class="focus-pill" id="focusPill">
      <button class="af-mini-btn" id="afMiniBtn" onclick="runAutoFocus()">AF</button>
      <input id="focusRange" type="range" min="0" max="1023" value="400">
      <span id="focusVal">400</span>
    </div>
    <div class="toast" id="toast"></div>
  </div>

  <div class="rail">
    <div class="tools">
      <button class="tool-btn" id="gridBtn" onclick="toggleGrid()" title="Lưới 3x3">
        <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M9 3v18M15 3v18M3 9h18M3 15h18"/>
        </svg>
      </button>
      <button class="tool-btn" id="mirrorBtn" onclick="toggleMirror()" title="Lật gương">
        <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M12 3v18M8 7l-4 5 4 5V7zM16 7l4 5-4 5V7z"/>
        </svg>
      </button>
      <button class="tool-btn" id="rotBtn" onclick="cycleRotate()" title="Xoay 90 độ">
        <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M21 12a9 9 0 1 1-3-6.7L21 8"/><path d="M21 3v5h-5"/>
        </svg>
      </button>
      <button class="tool-btn" id="afBtn" onclick="runAutoFocus()" title="Lấy nét tự động AF (Camera Sau)" style="display:none">
        <span style="font-size:12px;font-weight:800;letter-spacing:0.3px;">AF</span>
      </button>
      <button class="tool-btn" id="focusBtn" onclick="toggleFocusBar()" title="Chỉnh nét tay (Camera Sau)" style="display:none">
        <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M4 8V6a2 2 0 0 1 2-2h2M16 4h2a2 2 0 0 1 2 2v2M4 16v2a2 2 0 0 0 2 2h2M16 20h2a2 2 0 0 0 2-2v-2"/>
          <circle cx="12" cy="12" r="3"/>
        </svg>
      </button>
    </div>

    <div class="rail-main">
      <button class="flip-btn" id="flipBtn" onclick="flipCamera()" title="Đổi Camera Trước / Sau">
        <svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
          <path d="M17 2l4 4-4 4"/><path d="M3 11v-1a4 4 0 0 1 4-4h14"/>
          <path d="M7 22l-4-4 4-4"/><path d="M21 13v1a4 4 0 0 1-4 4H3"/>
        </svg>
      </button>
      <div class="shutter-wrap">
        <button class="shutter" id="shutterBtn" onclick="capturePhoto()" title="Chụp ảnh">
          <span class="shutter-core"></span>
        </button>
      </div>
      <button class="thumb" onclick="openPreview()" title="Ảnh vừa chụp">
        <img id="thumbImg" alt="">
      </button>
    </div>
  </div>
</div>

<div class="modal" id="previewModal" onclick="closePreview()">
  <img id="modalImg" src="" alt="Preview">
  <button onclick="closePreview()">Đóng</button>
</div>

<script>
let curMode = "front";
let gridOn = localStorage.getItem("w737_cam_grid") === "1";
let toastTimer = null;
let starting = false;

function getPrefs(mode) {
  try {
    const raw = localStorage.getItem("w737_cam_prefs_" + mode);
    if (raw) return JSON.parse(raw);
  } catch (e) {}
  return { mirror: mode === "front", rotate: 0 };
}

function savePrefs(mode, prefs) {
  try { localStorage.setItem("w737_cam_prefs_" + mode, JSON.stringify(prefs)); } catch (e) {}
}

function applyVisualPrefs() {
  const p = getPrefs(curMode);
  const t = [];
  if (p.rotate) t.push(`rotate(${p.rotate}deg)`);
  if (p.mirror) t.push("scaleX(-1)");
  document.getElementById("stream").style.transform = t.join(" ");
  document.getElementById("mirrorBtn").classList.toggle("active", !!p.mirror);
  document.getElementById("rotBtn").classList.toggle("active", p.rotate !== 0);
  document.getElementById("gridBtn").classList.toggle("active", gridOn);
  document.getElementById("gridOverlay").classList.toggle("on", gridOn);
}

function showToast(msg) {
  const el = document.getElementById("toast");
  el.textContent = msg;
  el.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.remove("show"), 2600);
}

async function startCamera(mode) {
  if (starting) return;
  starting = true;
  curMode = mode;
  applyVisualPrefs();
  const dot = document.getElementById("liveDot");
  const lbl = document.getElementById("sensorLabel");
  const img = document.getElementById("stream");
  const ph = document.getElementById("placeholder");
  dot.classList.remove("live");
  img.classList.remove("ready");
  ph.classList.remove("hide");
  lbl.textContent = mode === "front" ? "Đang bật Camera Trước..." : "Đang bật Camera Sau...";

  try {
    const r = await fetch("/api/camera", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ mode, hal: false, pin: true }),
    });
    const d = await r.json();
    if (d.ok) {
      img.onload = () => {
        img.classList.add("ready");
        ph.classList.add("hide");
        dot.classList.add("live");
      };
      img.src = "/api/camera/stream?t=" + Date.now();
      lbl.textContent = mode === "front" ? "Camera Trước 5MP • Full 4:3" : "Camera Sau 8MP • Full 4:3";
      const fp = document.getElementById("focusPill");
      const fb = document.getElementById("focusBtn");
      const ab = document.getElementById("afBtn");
      if (mode === "back") {
        fb.style.display = "grid";
        ab.style.display = "grid";
        fp.classList.toggle("show", focusOpen);
        fb.classList.toggle("active", focusOpen);
        if (d.focus !== undefined) {
          focusRange.value = String(d.focus);
          document.getElementById("focusVal").textContent = String(d.focus);
        }
        if (d.auto_af === false) {
          const sf = localStorage.getItem("w737_cam_focus");
          if (sf !== null) sendFocus(sf);
        } else {
          setTimeout(async () => {
            try {
              const sr = await fetch("/api/camera");
              const sd = await sr.json();
              if (sd.focus !== undefined && curMode === "back") {
                focusRange.value = String(sd.focus);
                document.getElementById("focusVal").textContent = String(sd.focus);
              }
            } catch (e) {}
          }, 1800);
        }
      } else {
        fb.style.display = "none";
        ab.style.display = "none";
        fp.classList.remove("show");
        fb.classList.remove("active");
      }
    } else {
      lbl.textContent = "Lỗi bật camera";
      showToast(d.error || "Không mở được camera");
    }
  } catch (e) {
    lbl.textContent = "Lỗi kết nối";
  } finally {
    starting = false;
  }
}

function stopCameraBeacon() {
  const img = document.getElementById("stream");
  img.src = "";
  img.classList.remove("ready");
  document.getElementById("liveDot").classList.remove("live");
  try {
    navigator.sendBeacon("/api/camera", new Blob([JSON.stringify({ mode: "unpin", hal: false })], { type: "application/json" }));
  } catch (e) {}
}

function flipCamera() {
  const btn = document.getElementById("flipBtn");
  btn.classList.toggle("spin");
  startCamera(curMode === "front" ? "back" : "front");
}

function toggleGrid() {
  gridOn = !gridOn;
  try { localStorage.setItem("w737_cam_grid", gridOn ? "1" : "0"); } catch (e) {}
  applyVisualPrefs();
}

function toggleMirror() {
  const p = getPrefs(curMode);
  p.mirror = !p.mirror;
  savePrefs(curMode, p);
  applyVisualPrefs();
}

function cycleRotate() {
  const p = getPrefs(curMode);
  p.rotate = (p.rotate + 90) % 360;
  savePrefs(curMode, p);
  applyVisualPrefs();
  showToast(`Xoay ${p.rotate}°`);
}

async function capturePhoto() {
  const btn = document.getElementById("shutterBtn");
  if (btn.classList.contains("busy")) return;
  btn.classList.add("busy");
  const fl = document.getElementById("flash");
  fl.classList.add("fire");
  setTimeout(() => fl.classList.remove("fire"), 40);

  const p = getPrefs(curMode);
  try {
    const r = await fetch("/api/camera/capture", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ rotate: p.rotate, mirror: p.mirror }),
    });
    const d = await r.json();
    if (d.ok) {
      refreshThumb();
      showToast(d.saved_android ? `Đã lưu: ${d.file} (DCIM/Camera)` : `Đã chụp: ${d.file}`);
    } else {
      showToast(d.error || "Chụp thất bại");
    }
  } catch (e) {
    showToast("Lỗi khi lưu ảnh");
  } finally {
    btn.classList.remove("busy");
  }
}

function refreshThumb() {
  const t = document.getElementById("thumbImg");
  const url = "/api/camera/latest.jpg?t=" + Date.now();
  const probe = new Image();
  probe.onload = () => { t.src = url; t.classList.add("has"); };
  probe.src = url;
}

function openPreview() {
  const t = document.getElementById("thumbImg");
  if (!t.classList.contains("has")) {
    showToast("Chưa có ảnh nào được chụp");
    return;
  }
  document.getElementById("modalImg").src = "/api/camera/latest.jpg?t=" + Date.now();
  document.getElementById("previewModal").classList.add("open");
}

function closePreview() {
  document.getElementById("previewModal").classList.remove("open");
}

async function goBack() {
  stopCameraBeacon();
  window.location.href = "/";
}

document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") {
    stopCameraBeacon();
  } else if (document.visibilityState === "visible") {
    startCamera(curMode);
  }
});
window.addEventListener("pagehide", stopCameraBeacon);

let focusOpen = false;
let focusTimer = null;
function toggleFocusBar() {
  focusOpen = !focusOpen;
  document.getElementById("focusPill").classList.toggle("show", focusOpen && curMode === "back");
  document.getElementById("focusBtn").classList.toggle("active", focusOpen);
}
function sendFocus(v) {
  fetch("/api/camera/focus", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ value: Number(v) }),
  }).catch(() => {});
}

let afRunning = false;
async function runAutoFocus() {
  if (afRunning || curMode !== "back") return;
  afRunning = true;
  const ab = document.getElementById("afBtn");
  const mb = document.getElementById("afMiniBtn");
  if (ab) ab.classList.add("active");
  if (mb) mb.disabled = true;
  showToast("Đang lấy nét tự động...");
  try {
    const r = await fetch("/api/camera/autofocus", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: "{}",
    });
    const d = await r.json();
    if (d.ok && d.focus !== undefined) {
      focusRange.value = String(d.focus);
      document.getElementById("focusVal").textContent = String(d.focus);
      try { localStorage.setItem("w737_cam_focus", String(d.focus)); } catch (err) {}
      showToast(`Đã lấy nét (${d.focus})`);
    } else {
      showToast(d.error || "Lấy nét thất bại");
    }
  } catch (e) {
    showToast("Lỗi kết nối lấy nét");
  } finally {
    afRunning = false;
    if (ab) ab.classList.remove("active");
    if (mb) mb.disabled = false;
  }
}

const focusRange = document.getElementById("focusRange");
const savedFocus = localStorage.getItem("w737_cam_focus");
if (savedFocus !== null) {
  focusRange.value = savedFocus;
  document.getElementById("focusVal").textContent = savedFocus;
}
focusRange.oninput = (e) => {
  const v = e.target.value;
  document.getElementById("focusVal").textContent = v;
  try { localStorage.setItem("w737_cam_focus", v); } catch (err) {}
  clearTimeout(focusTimer);
  focusTimer = setTimeout(() => sendFocus(v), 60);
};

applyVisualPrefs();
refreshThumb();
startCamera("front");
</script>
</body>
</html>
CAMHTML

echo "=== [3/4] Patching W737 Control (Pixel Camera PWA + API) & button daemon ==="
if [[ -f /usr/local/sbin/w737-device-control ]]; then
  python3 - << 'CAMPATCH'
from pathlib import Path
import re

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")
changed = False

get_cam_fn = (
    'def get_camera_status() -> dict[str, object]:\n'
    '    rc, out, _ = run_cmd(["/usr/local/sbin/w737-camera-ctl", "status"], timeout=5)\n'
    '    if rc == 0 and out.strip():\n'
    '        try:\n'
    '            return json.loads(out)\n'
    '        except Exception:\n'
    '            pass\n'
    '    return {"mode": "off", "running": False}\n\n\n'
)
set_cam_fn = (
    'def set_camera_mode(mode: str, with_hal: bool = True, pin: bool = False) -> dict[str, object]:\n'
    '    if mode == "off":\n'
    '        cmd = ["/usr/local/sbin/w737-camera-ctl", "stop"]\n'
    '    elif mode == "unpin":\n'
    '        cmd = ["/usr/local/sbin/w737-camera-ctl", "unpin"]\n'
    '    else:\n'
    '        cmd = ["/usr/local/sbin/w737-camera-ctl", "start" if pin else "prefer", mode]\n'
    '    if with_hal and mode != "unpin":\n'
    '        cmd.append("--with-hal")\n'
    '    rc, out, err = run_cmd(cmd, timeout=15)\n'
    '    if out.strip():\n'
    '        try:\n'
    '            return json.loads(out)\n'
    '        except Exception:\n'
    '            pass\n'
    '    return {"ok": rc == 0, "mode": mode if rc == 0 else "off", "error": err}\n\n\n'
)

anchor_fn = 'def get_battery() -> dict[str, object]:'
if anchor_fn not in src:
    raise RuntimeError(f"CAMPATCH anchor missing: {anchor_fn}")

if "def get_camera_status(" not in src:
    src = src.replace(anchor_fn, get_cam_fn + anchor_fn, 1)
    changed = True
if "def set_camera_mode(" not in src:
    src = src.replace(anchor_fn, set_cam_fn + anchor_fn, 1)
    changed = True
elif "with_hal: bool" not in src or "pin: bool" not in src:
    updated = re.sub(
        r"def set_camera_mode\(.*?\n(?=\n*(?:def |[A-Z_]+\s*=))",
        set_cam_fn.rstrip() + "\n\n",
        src,
        count=1,
        flags=re.S,
    )
    if updated != src:
        src = updated
        changed = True

if '"camera": get_camera_status()' not in src:
    replacements = [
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
            '      <div class="sub">Mở giao diện Pixel Camera full màn hình hoặc bật nhanh cảm biến (tự tắt khi tắt màn hình).</div>\n'
            '      <div class="row">\n'
            '        <button class="pri" onclick="window.location.href=\'/camera\'">Mở Pixel Camera</button>\n'
            '        <button onclick="setCam(\'front\')">Camera Trước</button>\n'
            '        <button onclick="setCam(\'back\')">Camera Sau</button>\n'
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
            '    const pref = s.camera.preferred || "front";\n'
            '    const elCam = document.getElementById("camStatus");\n'
            '    if (elCam) elCam.textContent = cm === "front" ? "Camera Trước (Đang phát)" : (cm === "back" ? "Camera Sau (Đang phát)" : ("Tự động chờ (" + (pref === "back" ? "Sau" : "Trước") + ")"));\n'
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
    changed = True
elif "Mở Pixel Camera" not in src:
    old_btn = '        <button class="pri" onclick="setCam(\'front\')">Camera Trước</button>'
    new_btn = (
        '        <button class="pri" onclick="window.location.href=\'/camera\'">Mở Pixel Camera</button>\n'
        '        <button onclick="setCam(\'front\')">Camera Trước</button>'
    )
    if old_btn in src:
        src = src.replace(old_btn, new_btn, 1)
        changed = True

if "def capture_camera_photo(" not in src:
    pixel_block = (
        'CAMERA_FRAME = Path("/run/w737-camera-frame.jpg")\n'
        'CAMERA_LAST = Path("/run/w737-camera-last-capture.jpg")\n'
        'CAMERA_MANIFEST = json.dumps({\n'
        '    "name": "Pixel Camera W737",\n'
        '    "short_name": "Camera",\n'
        '    "start_url": "/camera",\n'
        '    "display": "fullscreen",\n'
        '    "background_color": "#000000",\n'
        '    "theme_color": "#000000",\n'
        '    "icons": [{"src": "/camera-icon.svg", "sizes": "any", "type": "image/svg+xml"}],\n'
        '})\n\n\n'
        'def capture_camera_photo(rotate: int = 0, mirror: bool = False) -> dict[str, object]:\n'
        '    from datetime import datetime\n'
        '    import io\n'
        '    if not CAMERA_FRAME.is_file():\n'
        '        return {"ok": False, "error": "Camera chưa sẵn sàng khung hình"}\n'
        '    try:\n'
        '        raw = CAMERA_FRAME.read_bytes()\n'
        '    except OSError as exc:\n'
        '        return {"ok": False, "error": str(exc)}\n'
        '    rot = int(rotate) % 360\n'
        '    if rot not in (0, 90, 180, 270):\n'
        '        rot = 0\n'
        '    jpg_bytes = raw\n'
        '    if mirror or rot != 0:\n'
        '        try:\n'
        '            from PIL import Image\n'
        '            img = Image.open(io.BytesIO(raw)).convert("RGB")\n'
        '            if mirror:\n'
        '                transpose_enum = getattr(Image, "Transpose", Image)\n'
        '                img = img.transpose(transpose_enum.FLIP_LEFT_RIGHT)\n'
        '            if rot != 0:\n'
        '                img = img.rotate(-rot, expand=True)\n'
        '            buf = io.BytesIO()\n'
        '            img.save(buf, "JPEG", quality=92)\n'
        '            jpg_bytes = buf.getvalue()\n'
        '        except Exception:\n'
        '            pass\n'
        '    try:\n'
        '        CAMERA_LAST.write_bytes(jpg_bytes)\n'
        '    except OSError:\n'
        '        pass\n'
        '    fname = f"IMG_{datetime.now().strftime(\'%Y%m%d_%H%M%S\')}.jpg"\n'
        '    saved_android = False\n'
        '    try:\n'
        '        r = subprocess.run(\n'
        '            [\n'
        '                "waydroid", "shell", "--", "sh", "-c",\n'
        '                f"mkdir -p /sdcard/DCIM/Camera && cat > /sdcard/DCIM/Camera/{fname} && "\n'
        '                f"am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/DCIM/Camera/{fname} >/dev/null 2>&1",\n'
        '            ],\n'
        '            input=jpg_bytes,\n'
        '            capture_output=True,\n'
        '            timeout=10,\n'
        '            check=False,\n'
        '        )\n'
        '        saved_android = r.returncode == 0\n'
        '    except Exception:\n'
        '        saved_android = False\n'
        '    return {"ok": True, "file": fname, "saved_android": saved_android}\n\n\n'
    )
    src = src.replace(anchor_fn, pixel_block + anchor_fn, 1)
    changed = True

if 'elif path == "/camera":' not in src:
    old_get = '        elif path == "/api/camera":\n            self._send_json(HTTPStatus.OK, {"ok": True, **get_camera_status()})'
    new_get = (
        old_get + '\n'
        '        elif path == "/camera":\n'
        '            hp = Path("/usr/share/w737-camera/camera.html")\n'
        '            if hp.is_file():\n'
        '                self._send(HTTPStatus.OK, "text/html; charset=utf-8", hp.read_bytes())\n'
        '            else:\n'
        '                self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "camera UI missing"})\n'
        '        elif path == "/camera-manifest.json":\n'
        '            self._send(HTTPStatus.OK, "application/manifest+json", CAMERA_MANIFEST.encode("utf-8"))\n'
        '        elif path == "/camera-icon.svg":\n'
        '            ip = Path("/usr/share/w737-camera/camera-icon.svg")\n'
        '            if ip.is_file():\n'
        '                self._send(HTTPStatus.OK, "image/svg+xml", ip.read_bytes())\n'
        '            else:\n'
        '                self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "icon missing"})\n'
        '        elif path == "/api/camera/latest.jpg":\n'
        '            if CAMERA_LAST.is_file():\n'
        '                self._send(HTTPStatus.OK, "image/jpeg", CAMERA_LAST.read_bytes())\n'
        '            else:\n'
        '                self._send(HTTPStatus.NOT_FOUND, "text/plain", b"none")\n'
        '        elif path == "/api/camera/stream":\n'
        '            import time\n'
        '            self.send_response(HTTPStatus.OK)\n'
        '            self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")\n'
        '            self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")\n'
        '            self.end_headers()\n'
        '            last_mtime = 0\n'
        '            idle_deadline = time.monotonic() + 10.0\n'
        '            while True:\n'
        '                try:\n'
        '                    st = CAMERA_FRAME.stat()\n'
        '                    if st.st_mtime_ns != last_mtime:\n'
        '                        data = CAMERA_FRAME.read_bytes()\n'
        '                        if data:\n'
        '                            last_mtime = st.st_mtime_ns\n'
        '                            idle_deadline = time.monotonic() + 10.0\n'
        '                            hdr = f"--frame\\r\\nContent-Type: image/jpeg\\r\\nContent-Length: {len(data)}\\r\\n\\r\\n".encode("ascii")\n'
        '                            self.wfile.write(hdr + data + b"\\r\\n")\n'
        '                            self.wfile.flush()\n'
        '                except FileNotFoundError:\n'
        '                    if time.monotonic() > idle_deadline:\n'
        '                        break\n'
        '                except (BrokenPipeError, ConnectionResetError, OSError):\n'
        '                    break\n'
        '                if time.monotonic() > idle_deadline:\n'
        '                    break\n'
        '                time.sleep(0.02)'
    )
    if old_get not in src:
        raise RuntimeError("CAMPATCH GET /api/camera anchor missing")
    src = src.replace(old_get, new_get, 1)
    changed = True

if "def set_camera_focus(" not in src:
    focus_fn = (
        'def set_camera_focus(value: int) -> dict[str, object]:\n'
        '    rc, out, err = run_cmd(["/usr/local/sbin/w737-camera-ctl", "focus", str(int(value))], timeout=5)\n'
        '    if out.strip():\n'
        '        try:\n'
        '            return json.loads(out)\n'
        '        except Exception:\n'
        '            pass\n'
        '    return {"ok": rc == 0, "error": err}\n\n\n'
    )
    src = src.replace(anchor_fn, focus_fn + anchor_fn, 1)
    changed = True

if "def trigger_camera_autofocus(" not in src:
    autofocus_fn = (
        'def trigger_camera_autofocus() -> dict[str, object]:\n'
        '    rc, out, err = run_cmd(["/usr/local/sbin/w737-camera-ctl", "autofocus"], timeout=16)\n'
        '    if out.strip():\n'
        '        try:\n'
        '            return json.loads(out)\n'
        '        except Exception:\n'
        '            pass\n'
        '    return {"ok": rc == 0, "error": err}\n\n\n'
    )
    src = src.replace(anchor_fn, autofocus_fn + anchor_fn, 1)
    changed = True

if 'elif path == "/api/camera/capture":' not in src:
    old_post = (
        '        elif path == "/api/camera":\n'
        '            mode = str(body.get("mode", "off")).strip()\n'
        '            res = set_camera_mode(mode)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)'
    )
    new_post = (
        old_post + '\n'
        '        elif path == "/api/camera/capture":\n'
        '            rot = int(body.get("rotate", 0))\n'
        '            mir = bool(body.get("mirror", False))\n'
        '            res = capture_camera_photo(rot, mir)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.SERVICE_UNAVAILABLE, res)'
    )
    if old_post not in src:
        raise RuntimeError("CAMPATCH POST /api/camera anchor missing")
    src = src.replace(old_post, new_post, 1)
    changed = True

if 'elif path == "/api/camera/focus":' not in src:
    old_cap_post = (
        '        elif path == "/api/camera/capture":\n'
        '            rot = int(body.get("rotate", 0))\n'
        '            mir = bool(body.get("mirror", False))\n'
        '            res = capture_camera_photo(rot, mir)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.SERVICE_UNAVAILABLE, res)'
    )
    new_focus_post = (
        old_cap_post + '\n'
        '        elif path == "/api/camera/focus":\n'
        '            val = int(body.get("value", 350))\n'
        '            res = set_camera_focus(val)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)'
    )
    if old_cap_post not in src:
        raise RuntimeError("CAMPATCH POST /api/camera/capture anchor missing")
    src = src.replace(old_cap_post, new_focus_post, 1)
    changed = True

if 'elif path == "/api/camera/autofocus":' not in src:
    old_focus_post = (
        '        elif path == "/api/camera/focus":\n'
        '            val = int(body.get("value", 350))\n'
        '            res = set_camera_focus(val)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)'
    )
    new_af_post = (
        old_focus_post + '\n'
        '        elif path == "/api/camera/autofocus":\n'
        '            res = trigger_camera_autofocus()\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)'
    )
    if old_focus_post not in src:
        raise RuntimeError("CAMPATCH POST /api/camera/focus anchor missing")
    src = src.replace(old_focus_post, new_af_post, 1)
    changed = True

if 'pin = bool(body.get("pin", False))' not in src:
    if '            with_hal = bool(body.get("hal", True))\n            res = set_camera_mode(mode, with_hal)\n' in src:
        src = src.replace(
            '            with_hal = bool(body.get("hal", True))\n            res = set_camera_mode(mode, with_hal)\n',
            '            with_hal = bool(body.get("hal", True))\n            pin = bool(body.get("pin", False))\n            res = set_camera_mode(mode, with_hal, pin)\n',
            1,
        )
        changed = True
    elif '            res = set_camera_mode(mode)\n' in src:
        src = src.replace(
            '            res = set_camera_mode(mode)\n',
            '            with_hal = bool(body.get("hal", True))\n            pin = bool(body.get("pin", False))\n            res = set_camera_mode(mode, with_hal, pin)\n',
            1,
        )
        changed = True

old_cam_status_js = (
    '    const cm = s.camera.mode;\n'
    '    const elCam = document.getElementById("camStatus");\n'
    '    if (elCam) elCam.textContent = cm === "front" ? "Camera Trước (Đang bật)" : (cm === "back" ? "Camera Sau (Đang bật)" : "Đang tắt");'
)
new_cam_status_js = (
    '    const cm = s.camera.mode;\n'
    '    const pref = s.camera.preferred || "front";\n'
    '    const elCam = document.getElementById("camStatus");\n'
    '    if (elCam) elCam.textContent = cm === "front" ? "Camera Trước (Đang phát)" : (cm === "back" ? "Camera Sau (Đang phát)" : ("Tự động chờ (" + (pref === "back" ? "Sau" : "Trước") + ")"));'
)
if old_cam_status_js in src:
    src = src.replace(old_cam_status_js, new_cam_status_js, 1)
    changed = True

if changed:
    p.write_text(src, encoding="utf-8", newline="\n")
    print("Patched w737-device-control cleanly (Camera helpers + Pixel Camera PWA)")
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

echo "=== [4/4] Quick camera frame smoke test (front + back, stops cleanly afterwards) ==="
for m in front back; do
  /usr/local/sbin/w737-camera-ctl start "$m" || true
  if [[ -s /run/w737-camera-frame.jpg ]]; then
    DIMS="$(python3 -c 'from PIL import Image; print("x".join(map(str, Image.open("/run/w737-camera-frame.jpg").size)))' 2>/dev/null || echo unknown)"
    echo "Smoke test ($m) OK: $(stat -c '%s' /run/w737-camera-frame.jpg) bytes (${DIMS})"
  fi
done
/usr/local/sbin/w737-camera-ctl stop >/dev/null 2>&1 || true

echo ""
echo "Pixel Camera UI + Auto-On-Demand Daemon ready!"
echo "- Apps in Android (Chrome, Meet, etc.) will auto-start the camera on open and turn sensors off on close."
echo "- Open http://192.168.240.1:8737/camera in Chrome on Android, then menu -> Add to Home screen for a standalone Pixel Camera icon!"

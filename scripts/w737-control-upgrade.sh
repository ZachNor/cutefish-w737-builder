#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

TARGET="/usr/local/sbin/w737-device-control"
if [[ ! -f "${TARGET}" ]]; then
  echo "ERROR: ${TARGET} not found. Run on a Galaxy Book2 W737 Cutefish/Debian system." >&2
  exit 1
fi

echo "=== Upgrading ${TARGET} (Telemetry, Auto-Brightness, Camera AF, Per-App Orientation, SSH) ==="
python3 - << 'CTRLUPGRADE'
from pathlib import Path
import py_compile
import re

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")
changed = False

anchor_fn = "def get_battery() -> dict[str, object]:"
if anchor_fn not in src:
    raise RuntimeError(f"CTRLUPGRADE anchor missing: {anchor_fn}")

helper_block = (
    'ORIENT_STATE_FILE = Path("/var/lib/w737-free-orientation-apps.json")\n'
    'ORIENT_OVERLAY_JAR = Path("/var/lib/waydroid/overlay/system/framework/services.jar")\n'
    'ORIENT_DEFAULT_APPS = ["com.facebook.katana", "com.facebook.orca", "com.ss.android.ugc.trill"]\n'
    'ORIENT_PKG_RE = re.compile(r"^[a-zA-Z0-9_]+(?:\\.[a-zA-Z0-9_]+)+$")\n\n\n'
    'def is_valid_android_pkg(pkg: str) -> bool:\n'
    '    s = str(pkg or "").strip()\n'
    '    return 3 <= len(s) <= 128 and bool(ORIENT_PKG_RE.fullmatch(s))\n\n\n'
    'def get_battery_extra() -> dict[str, object]:\n'
    '    ps_dir = Path("/sys/class/power_supply")\n'
    '    current_ma: int | None = None\n'
    '    if ps_dir.is_dir():\n'
    '        for dev in sorted(ps_dir.iterdir()):\n'
    '            cf = dev / "current_now"\n'
    '            if not cf.is_file():\n'
    '                continue\n'
    '            try:\n'
    '                ua = int(cf.read_text(encoding="utf-8").strip())\n'
    '                current_ma = round(ua / 1000.0)\n'
    '                break\n'
    '            except (OSError, ValueError):\n'
    '                continue\n'
    '    return {"current_ma": current_ma}\n\n\n'
    'def get_system_health() -> dict[str, object]:\n'
    '    mem_total_mb = 0\n'
    '    mem_avail_mb = 0\n'
    '    try:\n'
    '        for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():\n'
    '            if line.startswith("MemTotal:"):\n'
    '                mem_total_mb = int(line.split()[1]) // 1024\n'
    '            elif line.startswith("MemAvailable:"):\n'
    '                mem_avail_mb = int(line.split()[1]) // 1024\n'
    '    except OSError:\n'
    '        pass\n'
    '    zram_total_mb = 0\n'
    '    zram_used_mb = 0\n'
    '    zram_algo = "unknown"\n'
    '    try:\n'
    '        for line in Path("/proc/swaps").read_text(encoding="utf-8").splitlines()[1:]:\n'
    '            parts = line.split()\n'
    '            if len(parts) >= 4 and "zram" in parts[0]:\n'
    '                zram_total_mb += int(parts[2]) // 1024\n'
    '                zram_used_mb += int(parts[3]) // 1024\n'
    '    except OSError:\n'
    '        pass\n'
    '    algo_path = Path("/sys/block/zram0/comp_algorithm")\n'
    '    if algo_path.is_file():\n'
    '        try:\n'
    '            txt = algo_path.read_text(encoding="utf-8")\n'
    '            m = re.search(r"\\[([^\\]]+)\\]", txt)\n'
    '            if m:\n'
    '                zram_algo = m.group(1)\n'
    '        except OSError:\n'
    '            pass\n'
    '    temp_c: int | None = None\n'
    '    tz_dir = Path("/sys/class/thermal")\n'
    '    if tz_dir.is_dir():\n'
    '        best = -100000\n'
    '        for tz in tz_dir.glob("thermal_zone*/temp"):\n'
    '            try:\n'
    '                val = int(tz.read_text(encoding="utf-8").strip())\n'
    '                if 0 < val < 130000 and val > best:\n'
    '                    best = val\n'
    '            except (OSError, ValueError):\n'
    '                pass\n'
    '        if best > 0:\n'
    '            temp_c = round(best / 1000.0)\n'
    '    return {\n'
    '        "mem_total_mb": mem_total_mb,\n'
    '        "mem_avail_mb": mem_avail_mb,\n'
    '        "zram_total_mb": zram_total_mb,\n'
    '        "zram_used_mb": zram_used_mb,\n'
    '        "zram_algo": zram_algo,\n'
    '        "temp_c": temp_c,\n'
    '    }\n\n\n'
    'def get_autobrightness_status() -> dict[str, object]:\n'
    '    ctl = Path("/usr/local/sbin/w737-autobrightness-ctl")\n'
    '    if not ctl.is_file():\n'
    '        return {"installed": False, "enabled": False, "paused_remaining": 0, "sensor": "none"}\n'
    '    rc, out, _ = run_cmd([str(ctl), "status"], timeout=3)\n'
    '    if rc == 0 and out.strip():\n'
    '        try:\n'
    '            d = json.loads(out)\n'
    '            d["installed"] = True\n'
    '            return d\n'
    '        except Exception:\n'
    '            pass\n'
    '    return {"installed": True, "enabled": False, "paused_remaining": 0, "sensor": "adaptive_clock"}\n\n\n'
    'def set_autobrightness(action: str) -> dict[str, object]:\n'
    '    ctl = Path("/usr/local/sbin/w737-autobrightness-ctl")\n'
    '    if not ctl.is_file():\n'
    '        return {"ok": False, "error": "w737-power-tune.sh chưa được cài đặt"}\n'
    '    if action not in ("on", "off", "apply-now", "pause"):\n'
    '        return {"ok": False, "error": f"invalid action: {action}"}\n'
    '    cmd = [str(ctl), action]\n'
    '    if action == "pause":\n'
    '        cmd.append("1800")\n'
    '    rc, out, err = run_cmd(cmd, timeout=5)\n'
    '    if out.strip():\n'
    '        try:\n'
    '            d = json.loads(out)\n'
    '            d["installed"] = True\n'
    '            return d\n'
    '        except Exception:\n'
    '            pass\n'
    '    return {"ok": rc == 0, "error": err}\n\n\n'
    'def get_ssh_status() -> dict[str, object]:\n'
    '    rc, out, _ = run_cmd(["systemctl", "is-active", "ssh.service"], timeout=2)\n'
    '    if rc != 0:\n'
    '        rc2, out2, _ = run_cmd(["systemctl", "is-active", "sshd.service"], timeout=2)\n'
    '        active = (rc2 == 0 and out2.strip() == "active")\n'
    '    else:\n'
    '        active = (out.strip() == "active")\n'
    '    pass_auth = True\n'
    '    conf = Path("/etc/ssh/sshd_config.d/99-w737-hardening.conf")\n'
    '    if conf.is_file():\n'
    '        try:\n'
    '            for line in conf.read_text(encoding="utf-8").splitlines():\n'
    '                if line.startswith("PasswordAuthentication"):\n'
    '                    pass_auth = line.split()[-1].lower() == "yes"\n'
    '        except OSError:\n'
    '            pass\n'
    '    return {"active": active, "password_auth": pass_auth, "has_ctl": Path("/usr/local/sbin/w737-ssh-ctl").is_file()}\n\n\n'
    'def set_ssh_enabled(enabled: bool) -> dict[str, object]:\n'
    '    ctl = Path("/usr/local/sbin/w737-ssh-ctl")\n'
    '    if ctl.is_file():\n'
    '        rc, out, err = run_cmd([str(ctl), "on" if enabled else "off"], timeout=6)\n'
    '        return {"ok": rc == 0, "ssh": get_ssh_status(), "message": (out or err).strip()}\n'
    '    sub = "enable" if enabled else "disable"\n'
    '    rc, _, err = run_cmd(["systemctl", sub, "--now", "ssh.service"], timeout=6)\n'
    '    return {"ok": rc == 0, "ssh": get_ssh_status(), "error": err.strip()}\n\n\n'
    'def _load_orient_enabled() -> list[str]:\n'
    '    if ORIENT_STATE_FILE.is_file():\n'
    '        try:\n'
    '            data = json.loads(ORIENT_STATE_FILE.read_text(encoding="utf-8"))\n'
    '            if isinstance(data, list):\n'
    '                return sorted({str(x) for x in data if is_valid_android_pkg(str(x))})\n'
    '        except Exception:\n'
    '            pass\n'
    '    return list(ORIENT_DEFAULT_APPS)\n\n\n'
    'def _save_orient_enabled(pkgs: list[str]) -> None:\n'
    '    try:\n'
    '        ORIENT_STATE_FILE.parent.mkdir(parents=True, exist_ok=True)\n'
    '        clean = sorted({p for p in pkgs if is_valid_android_pkg(p)})\n'
    '        ORIENT_STATE_FILE.write_text(json.dumps(clean), encoding="utf-8")\n'
    '    except OSError:\n'
    '        pass\n\n\n'
    'def get_orientation_apps() -> dict[str, object]:\n'
    '    installed: list[str] = []\n'
    '    waydroid_up = False\n'
    '    rc, st_out, _ = run_cmd(["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-sH"], timeout=2)\n'
    '    if rc == 0 and st_out.strip() == "RUNNING":\n'
    '        waydroid_up = True\n'
    '        prc, pout, _ = run_cmd(["waydroid", "shell", "--", "pm", "list", "packages", "-3"], timeout=5)\n'
    '        if prc == 0 and pout:\n'
    '            for line in pout.splitlines():\n'
    '                line = line.strip()\n'
    '                if line.startswith("package:"):\n'
    '                    pkg = line[8:].strip()\n'
    '                    if is_valid_android_pkg(pkg):\n'
    '                        installed.append(pkg)\n'
    '    enabled = _load_orient_enabled()\n'
    '    for d in ORIENT_DEFAULT_APPS:\n'
    '        if d not in installed:\n'
    '            installed.append(d)\n'
    '    installed = sorted(set(installed))\n'
    '    return {\n'
    '        "ok": True,\n'
    '        "overlay_installed": ORIENT_OVERLAY_JAR.is_file(),\n'
    '        "waydroid_running": waydroid_up,\n'
    '        "enabled_apps": enabled,\n'
    '        "packages": installed,\n'
    '    }\n\n\n'
    'def set_orientation_app(pkg: str, enabled: bool) -> dict[str, object]:\n'
    '    pkg = str(pkg or "").strip()\n'
    '    if not is_valid_android_pkg(pkg):\n'
    '        return {"ok": False, "error": "Tên package Android không hợp lệ (vd: com.example.app)"}\n'
    '    rc, st_out, _ = run_cmd(["lxc-info", "-P", "/var/lib/waydroid/lxc", "-n", "waydroid", "-sH"], timeout=2)\n'
    '    if rc != 0 or st_out.strip() != "RUNNING":\n'
    '        return {"ok": False, "error": "Waydroid chưa chạy"}\n'
    '    if enabled:\n'
    '        script = (\n'
    '            \'wm fixed-to-user-rotation default; \'\n'
    '            \'wm set-ignore-orientation-request true; \'\n'
    '            \'for cid in 174042936 254631730 273509367 265464455 265451093; do am compat enable --no-kill "$cid" "$1"; done; \'\n'
    '            \'am compat reset --no-kill 255940284 "$1"; \'\n'
    '            \'am force-stop "$1" >/dev/null 2>&1 || true\'\n'
    '        )\n'
    '    else:\n'
    '        script = (\n'
    '            \'for cid in 174042936 254631730 273509367 265464455 265451093 255940284; do am compat reset --no-kill "$cid" "$1" >/dev/null 2>&1 || true; done; \'\n'
    '            \'am force-stop "$1" >/dev/null 2>&1 || true\'\n'
    '        )\n'
    '    crc, cout, cerr = run_cmd(["waydroid", "shell", "--", "sh", "-c", script, "_", pkg], timeout=10)\n'
    '    if crc != 0:\n'
    '        return {"ok": False, "error": (cerr or cout or "am compat failed").strip()}\n'
    '    cur = set(_load_orient_enabled())\n'
    '    if enabled:\n'
    '        cur.add(pkg)\n'
    '    else:\n'
    '        cur.discard(pkg)\n'
    '    _save_orient_enabled(sorted(cur))\n'
    '    return {"ok": True, "package": pkg, "enabled": enabled, **get_orientation_apps()}\n\n\n'
)

if "def get_system_health(" not in src:
    src = src.replace(anchor_fn, helper_block + anchor_fn, 1)
    changed = True

if "def trigger_camera_autofocus(" not in src:
    autofocus_fn = (
        'def trigger_camera_autofocus() -> dict[str, object]:\n'
        '    ctl = Path("/usr/local/sbin/w737-camera-ctl")\n'
        '    if not ctl.is_file():\n'
        '        return {"ok": False, "error": "w737-camera-ctl not installed"}\n'
        '    rc, out, err = run_cmd([str(ctl), "autofocus"], timeout=16)\n'
        '    if out.strip():\n'
        '        try:\n'
        '            return json.loads(out)\n'
        '        except Exception:\n'
        '            pass\n'
        '    return {"ok": rc == 0, "error": err}\n\n\n'
    )
    src = src.replace(anchor_fn, autofocus_fn + anchor_fn, 1)
    changed = True

# Add extended telemetry fields into get_status()
if '"system": get_system_health()' not in src:
    bat_line = '                "battery": get_battery(),'
    if bat_line not in src:
        raise RuntimeError("CTRLUPGRADE get_status battery anchor missing")
    src = src.replace(
        bat_line,
        '                "battery_extra": get_battery_extra(),\n'
        '                "system": get_system_health(),\n'
        '                "autobrightness": get_autobrightness_status(),\n'
        '                "ssh": get_ssh_status(),\n'
        + bat_line,
        1,
    )
    changed = True

# Add GET endpoints cleanly right before /api/bt/devices (preserving /api/bt/devices anchor for CAMPATCH)
if 'elif path == "/api/orientation/apps":' not in src:
    bt_get_anchor = '        elif path == "/api/bt/devices":\n            self._send_json(HTTPStatus.OK, {"ok": True, **get_bt_devices()})'
    if bt_get_anchor not in src:
        raise RuntimeError("CTRLUPGRADE GET /api/bt/devices anchor missing")
    new_gets = (
        '        elif path == "/api/autobrightness":\n'
        '            self._send_json(HTTPStatus.OK, get_autobrightness_status())\n'
        '        elif path == "/api/orientation/apps":\n'
        '            self._send_json(HTTPStatus.OK, get_orientation_apps())\n'
        '        elif path == "/api/ssh":\n'
        '            self._send_json(HTTPStatus.OK, {"ok": True, **get_ssh_status()})\n'
        + bt_get_anchor
    )
    src = src.replace(bt_get_anchor, new_gets, 1)
    changed = True

# Pause auto-brightness for 30 min when manual brightness is changed via /api/brightness
if 'w737-autobrightness-ctl", "pause"' not in src:
    br_post_anchor = '        if path == "/api/brightness":'
    if br_post_anchor in src:
        src = src.replace(
            br_post_anchor,
            br_post_anchor + '\n'
            '            if Path("/usr/local/sbin/w737-autobrightness-ctl").is_file():\n'
            '                run_cmd(["/usr/local/sbin/w737-autobrightness-ctl", "pause", "1800"], timeout=3)',
            1,
        )
        changed = True

# Add POST endpoints cleanly right before /api/power (preserving /api/power anchor for CAMPATCH)
if 'elif path == "/api/orientation/app":' not in src:
    pwr_post_anchor = '        elif path == "/api/power":'
    if pwr_post_anchor not in src:
        raise RuntimeError("CTRLUPGRADE POST /api/power anchor missing")
    new_posts = (
        '        elif path == "/api/autobrightness":\n'
        '            action = str(body.get("action", "")).strip()\n'
        '            res = set_autobrightness(action)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)\n'
        '        elif path == "/api/orientation/app":\n'
        '            pkg = str(body.get("package", "")).strip()\n'
        '            enabled = bool(body.get("enabled", True))\n'
        '            res = set_orientation_app(pkg, enabled)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)\n'
        '        elif path == "/api/ssh":\n'
        '            enabled = bool(body.get("enabled", True))\n'
        '            res = set_ssh_enabled(enabled)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)\n'
        + pwr_post_anchor
    )
    src = src.replace(pwr_post_anchor, new_posts, 1)
    changed = True

if 'elif path == "/api/camera/autofocus":' not in src:
    pwr_post_anchor = '        elif path == "/api/power":'
    if pwr_post_anchor not in src:
        raise RuntimeError("CTRLUPGRADE POST autofocus anchor missing")
    src = src.replace(
        pwr_post_anchor,
        '        elif path == "/api/camera/autofocus":\n'
        '            res = trigger_camera_autofocus()\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)\n'
        + pwr_post_anchor,
        1,
    )
    changed = True

# Inject 1-tap Camera AF button onto existing Camera card if present
if 'runCamAf()' not in src:
    cam_back_btn = '<button onclick="setCam(\'back\')">Camera Sau</button>'
    if cam_back_btn in src:
        src = src.replace(
            cam_back_btn,
            cam_back_btn + '\n        <button onclick="runCamAf()">Lấy nét AF</button>',
            1,
        )
        changed = True

# Inject Auto-Brightness, Per-App Orientation & System/SSH cards right before Wi-Fi card
if 'id="abStatus"' not in src:
    wifi_card_anchor = '    <div class="card">\n      <h2><span>Wi-Fi</span>'
    if wifi_card_anchor not in src:
        raise RuntimeError("CTRLUPGRADE HTML Wi-Fi card anchor missing")
    new_cards = (
        '    <div class="card">\n'
        '      <h2><span>Độ sáng tự động</span><span class="sub" id="abStatus">Đang kiểm tra...</span></h2>\n'
        '      <div class="sub" id="abDetail">Tự cân bằng sáng theo khung giờ &amp; pin (tạm dừng 30p nếu kéo thanh sáng tay).</div>\n'
        '      <div class="row">\n'
        '        <button class="pri" onclick="setAutoBright(\'on\')">Bật tự động</button>\n'
        '        <button onclick="setAutoBright(\'apply-now\')">Áp dụng ngay</button>\n'
        '        <button class="dang" onclick="setAutoBright(\'off\')">Tắt</button>\n'
        '      </div>\n'
        '    </div>\n\n'
        '    <div class="card">\n'
        '      <h2><span>Xoay tự do App Android</span><span class="sub" id="orientBadge">Waydroid</span></h2>\n'
        '      <div class="sub">Ép app bị khóa dọc (Facebook, Messenger, TikTok, v.v.) xoay ngang/dọc theo tablet.</div>\n'
        '      <div class="row" style="margin-top:8px;">\n'
        '        <select id="orientPkgSel" style="flex:1;min-width:180px;padding:10px;border-radius:12px;border:1px solid #35373d;background:#111318;color:#e3e2e6;font-size:13px;"></select>\n'
        '        <button onclick="loadOrientApps()">Làm mới</button>\n'
        '      </div>\n'
        '      <div class="row" style="margin-top:8px;">\n'
        '        <input id="orientPkgInput" type="text" placeholder="Hoặc nhập package (vd: com.ss.android.ugc.trill)" style="flex:1;min-width:180px;padding:10px;border-radius:12px;border:1px solid #35373d;background:#111318;color:#e3e2e6;font-size:13px;">\n'
        '      </div>\n'
        '      <div class="row" style="margin-top:8px;">\n'
        '        <button class="pri" onclick="applyOrientApp(true)">Bật xoay tự do</button>\n'
        '        <button class="dang" onclick="applyOrientApp(false)">Tắt (mặc định)</button>\n'
        '      </div>\n'
        '      <div class="sub" id="orientEnabledList" style="margin-top:8px;"></div>\n'
        '    </div>\n\n'
        '    <div class="card">\n'
        '      <h2><span>Hệ thống, Pin &amp; SSH</span><span class="sub" id="sshBadge">...</span></h2>\n'
        '      <div class="sub" id="sysTelemetry">Đang đọc cảm biến hệ thống...</div>\n'
        '      <div class="row" style="margin-top:8px;">\n'
        '        <button onclick="setSsh(true)">Bật SSH</button>\n'
        '        <button class="dang" onclick="setSsh(false)">Tắt SSH</button>\n'
        '      </div>\n'
        '    </div>\n\n'
        + wifi_card_anchor
    )
    src = src.replace(wifi_card_anchor, new_cards, 1)
    changed = True

# Inject JS state updates inside refreshStatus()
if 'renderUpgradeStatus(s);' not in src:
    bt_js_anchor = '  renderBt(s.bluetooth.devices || []);'
    if bt_js_anchor not in src:
        raise RuntimeError("CTRLUPGRADE JS renderBt anchor missing")
    src = src.replace(
        bt_js_anchor,
        bt_js_anchor + '\n  if (typeof renderUpgradeStatus === "function") renderUpgradeStatus(s);',
        1,
    )
    changed = True

# Inject JS helper functions before async function pwr(action)
if 'async function setAutoBright(' not in src:
    pwr_js_anchor = 'async function pwr(action) {'
    if pwr_js_anchor not in src:
        raise RuntimeError("CTRLUPGRADE JS pwr anchor missing")
    js_funcs = (
        'function renderUpgradeStatus(s) {\n'
        '  const abEl = document.getElementById("abStatus");\n'
        '  const abDet = document.getElementById("abDetail");\n'
        '  if (abEl && s.autobrightness) {\n'
        '    const ab = s.autobrightness;\n'
        '    if (!ab.installed) {\n'
        '      abEl.textContent = "Chưa cài";\n'
        '    } else if (!ab.enabled) {\n'
        '      abEl.textContent = "Đã tắt";\n'
        '    } else if (ab.paused_remaining > 0) {\n'
        '      abEl.textContent = "Tạm dừng (" + Math.ceil(ab.paused_remaining / 60) + "p)";\n'
        '    } else {\n'
        '      abEl.textContent = "Đang bật (" + (ab.target_pct || "--") + "%)";\n'
        '    }\n'
        '    if (abDet && ab.installed) {\n'
        '      const modeTxt = ab.sensor === "iio_als" ? "Cảm biến ALS" : "Adaptive theo giờ & pin";\n'
        '      abDet.textContent = modeTxt + " • Mục tiêu: " + (ab.target_pct || "--") + "% • Hiện tại: " + (ab.current_pct || "--") + "%";\n'
        '    }\n'
        '  }\n'
        '  const sysEl = document.getElementById("sysTelemetry");\n'
        '  const sshEl = document.getElementById("sshBadge");\n'
        '  if (sysEl && s.system) {\n'
        '    const sys = s.system;\n'
        '    const ma = (s.battery_extra && s.battery_extra.current_ma !== null && s.battery_extra.current_ma !== undefined) ? (s.battery_extra.current_ma + " mA") : "N/A";\n'
        '    const tmp = sys.temp_c !== null && sys.temp_c !== undefined ? (sys.temp_c + "°C") : "N/A";\n'
        '    sysEl.textContent = "Dòng pin: " + ma + " • RAM trống: " + sys.mem_avail_mb + "/" + sys.mem_total_mb + " MiB • ZRAM (" + sys.zram_algo + "): " + sys.zram_used_mb + "/" + sys.zram_total_mb + " MiB • SoC: " + tmp;\n'
        '  }\n'
        '  if (sshEl && s.ssh) {\n'
        '    sshEl.textContent = s.ssh.active ? (s.ssh.password_auth ? "SSH Bật (Mật khẩu)" : "SSH Bật (Key)") : "SSH Đang tắt";\n'
        '  }\n'
        '}\n\n'
        'async function runCamAf() {\n'
        '  const el = document.getElementById("camStatus");\n'
        '  if (el) el.textContent = "Đang lấy nét AF...";\n'
        '  const r = await api("/api/camera/autofocus", "POST", {});\n'
        '  if (el) el.textContent = r && r.ok ? ("AF nét tại " + r.focus) : ((r && r.error) || "AF thất bại");\n'
        '  refreshStatus();\n'
        '}\n\n'
        'async function setAutoBright(action) {\n'
        '  await api("/api/autobrightness", "POST", { action });\n'
        '  refreshStatus();\n'
        '}\n\n'
        'async function setSsh(enabled) {\n'
        '  await api("/api/ssh", "POST", { enabled });\n'
        '  refreshStatus();\n'
        '}\n\n'
        'async function loadOrientApps() {\n'
        '  const d = await api("/api/orientation/apps");\n'
        '  const sel = document.getElementById("orientPkgSel");\n'
        '  const badge = document.getElementById("orientBadge");\n'
        '  const listEl = document.getElementById("orientEnabledList");\n'
        '  if (!d || !d.ok) return;\n'
        '  if (badge) badge.textContent = d.overlay_installed ? "services.jar OK" : "Chưa cài overlay";\n'
        '  if (sel) {\n'
        '    const prev = sel.value;\n'
        '    sel.innerHTML = "";\n'
        '    (d.packages || []).forEach((p) => {\n'
        '      const o = document.createElement("option");\n'
        '      o.value = p;\n'
        '      o.textContent = p + ((d.enabled_apps || []).includes(p) ? " ✓" : "");\n'
        '      sel.appendChild(o);\n'
        '    });\n'
        '    if (prev && (d.packages || []).includes(prev)) sel.value = prev;\n'
        '  }\n'
        '  if (listEl) listEl.textContent = "Đã bật tự xoay: " + ((d.enabled_apps || []).join(", ") || "(chưa có)");\n'
        '}\n\n'
        'async function applyOrientApp(enabled) {\n'
        '  const inp = document.getElementById("orientPkgInput");\n'
        '  const sel = document.getElementById("orientPkgSel");\n'
        '  const pkg = ((inp && inp.value.trim()) || (sel && sel.value) || "").trim();\n'
        '  if (!pkg) return;\n'
        '  const listEl = document.getElementById("orientEnabledList");\n'
        '  if (listEl) listEl.textContent = "Đang áp dụng cho " + pkg + "...";\n'
        '  const r = await api("/api/orientation/app", "POST", { package: pkg, enabled });\n'
        '  if (r && r.ok) {\n'
        '    if (inp) inp.value = "";\n'
        '    loadOrientApps();\n'
        '  } else if (listEl) {\n'
        '    listEl.textContent = "Lỗi: " + ((r && r.error) || "Không thể áp dụng");\n'
        '  }\n'
        '}\n'
        'setTimeout(() => { if (typeof loadOrientApps === "function") loadOrientApps(); }, 400);\n\n'
        + pwr_js_anchor
    )
    src = src.replace(pwr_js_anchor, js_funcs, 1)
    changed = True

if changed:
    pass

wifi_fn_block = (
    'def connect_wifi_network(ssid: str, pw: str = "") -> dict[str, object]:\n'
    '    ssid = str(ssid or "").strip()\n'
    '    pw = str(pw or "")\n'
    '    if not ssid:\n'
    '        return {"ok": False, "error": "missing ssid"}\n'
    '    if not pw:\n'
    '        rc, out, err = run_cmd(["nmcli", "connection", "up", "id", ssid], timeout=25)\n'
    '        if rc == 0:\n'
    '            return {"ok": True, "out": out, "error": err}\n'
    '        rc2, out2, err2 = run_cmd(["nmcli", "dev", "wifi", "connect", ssid], timeout=25)\n'
    '        return {"ok": rc2 == 0, "out": out2 or out, "error": err2 or err}\n'
    '    rc, out, err = run_cmd(["nmcli", "dev", "wifi", "connect", ssid, "password", pw], timeout=25)\n'
    '    if rc == 0:\n'
    '        return {"ok": True, "out": out, "error": err}\n'
    '    run_cmd(["nmcli", "connection", "delete", "id", ssid], timeout=8)\n'
    '    rc2, out2, err2 = run_cmd(\n'
    '        [\n'
    '            "nmcli", "connection", "add",\n'
    '            "type", "wifi",\n'
    '            "ifname", "wlan0",\n'
    '            "con-name", ssid,\n'
    '            "ssid", ssid,\n'
    '            "wifi-sec.key-mgmt", "wpa-psk",\n'
    '            "wifi-sec.psk", pw,\n'
    '        ],\n'
    '        timeout=15,\n'
    '    )\n'
    '    if rc2 == 0:\n'
    '        rc3, out3, err3 = run_cmd(["nmcli", "connection", "up", "id", ssid], timeout=25)\n'
    '        return {"ok": rc3 == 0, "out": out3 or out2, "error": err3 or err2}\n'
    '    return {"ok": False, "out": out2 or out, "error": err2 or err}\n\n\n'
)

if "def connect_wifi_network(" not in src:
    src = src.replace(anchor_fn, wifi_fn_block + anchor_fn, 1)
    changed = True

if 'res = connect_wifi_network(ssid, pw)' not in src:
    old_wifi_post = (
        '        elif path == "/api/wifi/connect":\n'
        '            ssid = str(body.get("ssid", "")).strip()\n'
        '            pw = str(body.get("password", ""))\n'
        '            if not ssid:\n'
        '                self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "missing ssid"})\n'
        '                return\n'
        '            cmd = ["nmcli", "dev", "wifi", "connect", ssid]\n'
        '            if pw:\n'
        '                cmd += ["password", pw]\n'
        '            rc, out, err = run_cmd(cmd, timeout=25)\n'
        '            self._send_json(HTTPStatus.OK, {"ok": rc == 0, "out": out, "error": err})'
    )
    new_wifi_post = (
        '        elif path == "/api/wifi/connect":\n'
        '            ssid = str(body.get("ssid", "")).strip()\n'
        '            pw = str(body.get("password", ""))\n'
        '            res = connect_wifi_network(ssid, pw)\n'
        '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)'
    )
    if old_wifi_post not in src:
        raise RuntimeError("CTRLUPGRADE POST /api/wifi/connect anchor missing")
    src = src.replace(old_wifi_post, new_wifi_post, 1)
    changed = True

if 'not x.startswith("192.168.240.")' not in src:
    old_wifi_ip = '    return {"state": state, "ssid": conn, "ip": ip_out.split()[0] if ip_out else ""}'
    new_wifi_ip = (
        '    ips = [x for x in ip_out.split() if not x.startswith("192.168.240.") and ":" not in x]\n'
        '    return {"state": state, "ssid": conn, "ip": ips[0] if ips else (ip_out.split()[0] if ip_out else "")}'
    )
    if old_wifi_ip in src:
        src = src.replace(old_wifi_ip, new_wifi_ip, 1)
        changed = True

old_wifi_ph = 'placeholder="Nhập mật khẩu Wi-Fi (bỏ trống nếu mạng mở)"'
new_wifi_ph = 'placeholder="Mật khẩu Wi-Fi (để trống nếu mạng đã lưu / mạng mở)"'
if old_wifi_ph in src:
    src = src.replace(old_wifi_ph, new_wifi_ph, 1)
    changed = True

if changed:
    p.write_text(src, encoding="utf-8", newline="\n")
    py_compile.compile(str(p), doraise=True)
    print(f"Upgraded & verified {p} cleanly!")
else:
    print(f"{p} already up to date.")
CTRLUPGRADE

systemctl restart w737-device-control.service || true
echo "Done! Reload W737 Control (Ctrl+Shift+R) to see the upgraded dashboard."

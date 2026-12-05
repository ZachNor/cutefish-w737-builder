#!/usr/bin/env bash
set -euo pipefail

MODE="apply"
ENABLE_SBC_XQ="false"

for arg in "$@"; do
  case "${arg}" in
    --status|--diagnose)
      MODE="status"
      ;;
    --sbc-xq)
      ENABLE_SBC_XQ="true"
      ;;
    -h|--help)
      echo "Usage: sudo bash w737-bluetooth-fix.sh [--status | --diagnose] [--sbc-xq]"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 2
      ;;
  esac
done

print_bt_diagnostics() {
  echo ""
  echo "=== [DIAGNOSTIC] Qualcomm WCN3990 Bluetooth, Input & Audio State ==="
  echo "--- Kernel modules & serial UART PM ---"
  lsmod 2>/dev/null | grep -E '^(uhid|hidp|hid_generic|hid_playstation|hid_sony|hid_nintendo|hid_microsoft|joydev|hci_uart|btqca|bluetooth)\b' || echo "(no matching BT/HID modules printed)"
  for pc in /sys/bus/platform/devices/898000.serial/power/control /sys/bus/platform/devices/898000.serial/serial*/power/control; do
    [[ -r "${pc}" ]] && echo "${pc}=$(cat "${pc}" 2>/dev/null || echo '?')"
  done
  ls -la /dev/uhid 2>/dev/null || echo "/dev/uhid missing"

  echo ""
  echo "--- BlueZ adapter & devices (Paired / Bonded / Connected) ---"
  if command -v bluetoothctl >/dev/null 2>&1; then
    timeout 4 bluetoothctl show 2>/dev/null | grep -E 'Controller|Name:|Alias:|Powered:|Pairable:|Discovering:|UUID:' || true
    python3 - << 'BTDIAG'
import subprocess

r = subprocess.run(["bluetoothctl", "devices"], capture_output=True, text=True, timeout=5, check=False)
lines = [ln for ln in r.stdout.splitlines() if ln.startswith("Device ")]
if not lines:
    print("(no cached/paired Bluetooth devices)")
for ln in lines:
    parts = ln.split(" ", 2)
    mac = parts[1]
    name = parts[2] if len(parts) > 2 else "?"
    ri = subprocess.run(["bluetoothctl", "info", mac], capture_output=True, text=True, timeout=5, check=False)
    info = ri.stdout
    paired = "Paired: yes" in info
    bonded = "Bonded: yes" in info
    trusted = "Trusted: yes" in info
    conn = "Connected: yes" in info
    uuids = [u.split("UUID:", 1)[1].strip() for u in info.splitlines() if "UUID:" in u]
    flag = " [WARN: Paired but Bonded=no -> remove & re-pair]" if (paired and not bonded) else ""
    print(f"  {mac} | {name} | Paired={paired} Bonded={bonded} Trusted={trusted} Connected={conn}{flag}")
    for u in uuids[:6]:
        print(f"      UUID: {u}")
BTDIAG
  else
    echo "bluetoothctl not installed"
  fi

  echo ""
  echo "--- PipeWire / WirePlumber Bluetooth Audio & Coexistence ---"
  if command -v iw >/dev/null 2>&1; then
    iw dev wlan0 link 2>/dev/null | grep -E 'Connected|SSID|freq:|signal:' || echo "wlan0 not associated"
  fi
  if [[ -f /etc/pipewire/pipewire.conf.d/51-w737-audio.conf ]]; then
    cat /etc/pipewire/pipewire.conf.d/51-w737-audio.conf
  fi
  if [[ -f /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf ]]; then
    echo "51-w737-bluetooth.conf: present"
  else
    echo "51-w737-bluetooth.conf: missing"
  fi
  if id -u tablet >/dev/null 2>&1; then
    local t_uid
    t_uid="$(id -u tablet)"
    if [[ -d "/run/user/${t_uid}" ]]; then
      su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${t_uid} wpctl status" 2>/dev/null || true
      su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${t_uid} pactl list cards 2>/dev/null | grep -E 'Name:|Driver:|Active Profile:|bluez|codec'" || true
    fi
  fi

  echo ""
  echo "--- Host & Waydroid Input / Gamepad Passthrough ---"
  local ev_sys dev_real bt_bus ev_name ev_perm joy_tag
  for ev_sys in /sys/class/input/event*; do
    [[ -e "${ev_sys}" ]] || continue
    dev_real="$(readlink -f "${ev_sys}/device" 2>/dev/null || true)"
    bt_bus="$(cat "${ev_sys}/device/id/bustype" 2>/dev/null || true)"
    if [[ "${bt_bus}" == "0005" || "${dev_real}" == */usb* || "${dev_real}" == */bluetooth* || "${dev_real}" == */virtual/input/* ]]; then
      ev_name="$(cat "${ev_sys}/device/name" 2>/dev/null || echo '?')"
      ev_perm="$(stat -c '%a' "/dev/input/${ev_sys##*/}" 2>/dev/null || echo '?')"
      joy_tag=""
      if udevadm info -q property -p "${ev_sys}" 2>/dev/null | grep -q 'ID_INPUT_JOYSTICK=1'; then
        joy_tag=" [JOYSTICK]"
      elif udevadm info -q property -p "${ev_sys}" 2>/dev/null | grep -q 'ID_INPUT_MOUSE=1'; then
        joy_tag=" [MOUSE]"
      fi
      echo "  /dev/input/${ev_sys##*/} bus=${bt_bus:-?} mode=${ev_perm} name='${ev_name}'${joy_tag} (${dev_real})"
    fi
  done
  if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    waydroid shell -- ls -la /dev/input 2>/dev/null || true
    waydroid shell -- dumpsys input 2>/dev/null | grep -E 'Path:|Name:|Sources:|wayland_|gamepad|Bluetooth|HID|Controller|Mouse' | head -n 40 || true
  else
    echo "Waydroid container not running (skipping /dev/input container check)"
  fi
}

if [[ "${MODE}" == "status" ]]; then
  print_bt_diagnostics
  exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: sudo bash $0 $*" >&2
  exit 1
fi

echo "=== [1/5] Ensuring BlueZ/PipeWire BT packages, uhid/gamepad modules & GENI UART wake lock ==="
MISSING_PKGS=()
for pkg in bluez libspa-0.2-bluetooth; do
  if ! dpkg -s "${pkg}" >/dev/null 2>&1; then
    MISSING_PKGS+=("${pkg}")
  fi
done
if (( ${#MISSING_PKGS[@]} > 0 )); then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends "${MISSING_PKGS[@]}"
fi

mkdir -p /etc/modules-load.d /etc/systemd/system/bluetooth.service.d /etc/udev/rules.d
cat << 'BTMODS' > /etc/modules-load.d/w737-bluetooth.conf
uhid
hidp
hid_generic
hid_playstation
hid_sony
hid_nintendo
hid_microsoft
ff_memless
joydev
BTMODS
chmod 0644 /etc/modules-load.d/w737-bluetooth.conf

for mod in uhid hidp hid_generic hid_playstation hid_sony hid_nintendo hid_microsoft ff_memless joydev; do
  modprobe "${mod}" 2>/dev/null || true
done

BT_UNIT=""
for cand in /usr/lib/systemd/system/bluetooth.service /lib/systemd/system/bluetooth.service; do
  if [[ -f "${cand}" ]]; then
    BT_UNIT="${cand}"
    break
  fi
done
{
  echo "[Service]"
  echo "ExecStartPre=+/sbin/modprobe -abq uhid hidp hid_generic"
  if [[ -n "${BT_UNIT}" ]] && grep -qE '^\s*(DeviceAllow=|DevicePolicy=(closed|strict)\b)' "${BT_UNIT}"; then
    echo "DeviceAllow=/dev/uhid rw"
  fi
} > /etc/systemd/system/bluetooth.service.d/w737-uhid.conf
chmod 0644 /etc/systemd/system/bluetooth.service.d/w737-uhid.conf

cat << 'BTUDEV' > /etc/udev/rules.d/99-w737-bluetooth.rules
ACTION=="add|bind", SUBSYSTEM=="platform", KERNEL=="898000.serial", ATTR{power/control}="on"
ACTION=="add|bind", SUBSYSTEM=="serial", KERNEL=="serial*", ATTR{power/control}="on"
KERNEL=="uhid", SUBSYSTEM=="misc", MODE="0660"
ACTION=="add|change", SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_JOYSTICK}=="1", ATTRS{name}!="W737*", ATTRS{name}!="w9013*", ATTRS{name}!="hid-over-i2c*", ENV{LIBINPUT_IGNORE_DEVICE}="1", MODE="0666"
BTUDEV
chmod 0644 /etc/udev/rules.d/99-w737-bluetooth.rules

for pc in /sys/bus/platform/devices/898000.serial/power/control /sys/bus/platform/devices/898000.serial/serial*/power/control; do
  [[ -w "${pc}" ]] && echo on > "${pc}" 2>/dev/null || true
done

echo "=== [2/5] Configuring BlueZ input.conf/main.conf & BLE bonding in w737-device-control ==="
mkdir -p /etc/bluetooth
cat << 'BTINPUT' > /etc/bluetooth/input.conf.tmp
[General]
UserspaceHID=true
ClassicBondedOnly=false
LEAutoSecurity=true
IdleTimeout=0
BTINPUT
chmod 0644 /etc/bluetooth/input.conf.tmp
if [[ ! -f /etc/bluetooth/input.conf ]] || ! cmp -s /etc/bluetooth/input.conf.tmp /etc/bluetooth/input.conf; then
  mv -f /etc/bluetooth/input.conf.tmp /etc/bluetooth/input.conf
else
  rm -f /etc/bluetooth/input.conf.tmp
fi

python3 - << 'BTMAINCFG'
from pathlib import Path
import re

p = Path("/etc/bluetooth/main.conf")
raw = p.read_text(encoding="utf-8") if p.is_file() else "[General]\n\n[Policy]\n"
desired = {
    "General": [
        ("FastConnectable", "true"),
        ("JustWorksRepairing", "always"),
        ("Experimental", "true"),
    ],
    "Policy": [
        ("AutoEnable", "true"),
    ],
}

lines = raw.splitlines(keepends=True)
sections: list[tuple[str | None, list[str]]] = []
cur_sec: str | None = None
cur_lines: list[str] = []
for ln in lines:
    m = re.match(r"^\s*\[([^\]]+)\]\s*$", ln)
    if m:
        sections.append((cur_sec, cur_lines))
        cur_sec = m.group(1).strip()
        cur_lines = [ln]
    else:
        cur_lines.append(ln)
sections.append((cur_sec, cur_lines))

seen_sections = {s for s, _ in sections if s is not None}
for req_sec in desired:
    if req_sec not in seen_sections:
        if sections and sections[-1][1] and not sections[-1][1][-1].endswith("\n"):
            sections[-1][1][-1] += "\n"
        sections.append((req_sec, [f"[{req_sec}]\n"]))

out_chunks: list[str] = []
for sec_name, sec_lines in sections:
    if sec_name in desired:
        wanted = dict(desired[sec_name])
        seen_keys: set[str] = set()
        new_sec_lines: list[str] = []
        for ln in sec_lines:
            matched_active = False
            for k, v in wanted.items():
                if re.match(rf"^[ \t]*{re.escape(k)}[ \t]*=", ln):
                    new_sec_lines.append(f"{k} = {v}\n")
                    seen_keys.add(k)
                    matched_active = True
                    break
            if not matched_active:
                new_sec_lines.append(ln)
        missing_lines = [f"{k} = {v}\n" for k, v in desired[sec_name] if k not in seen_keys]
        if missing_lines and new_sec_lines:
            new_sec_lines = [new_sec_lines[0]] + missing_lines + new_sec_lines[1:]
        out_chunks.extend(new_sec_lines)
    else:
        out_chunks.extend(sec_lines)

updated = "".join(out_chunks)
if updated != raw:
    p.write_text(updated, encoding="utf-8", newline="\n")
    print(f"Updated {p} (FastConnectable=true, JustWorksRepairing=always, AutoEnable=true)")
else:
    print(f"{p} already configured cleanly")
BTMAINCFG

if [[ -f /usr/local/sbin/w737-device-control ]]; then
  python3 - << 'BTPATCH'
from pathlib import Path
import py_compile

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")

if "def connect_bt_device(" in src and '"bonded": "Bonded: yes" in info' in src:
    print("ALREADY_OK")
else:
    updated = src
    if "import time\n" not in updated:
        if "import subprocess\n" in updated:
            updated = updated.replace("import subprocess\n", "import subprocess\nimport time\n", 1)
        else:
            raise RuntimeError("BTPATCH import subprocess anchor missing")

    if "def connect_bt_device(" not in updated:
        bt_anchor = "def get_bt_devices() -> dict[str, object]:"
        if bt_anchor not in updated:
            raise RuntimeError("BTPATCH get_bt_devices anchor missing")
        helper = (
            'def connect_bt_device(mac: str) -> dict[str, object]:\n'
            '    _, info_before, _ = run_cmd(["bluetoothctl", "info", mac], timeout=5)\n'
            '    if "Paired: yes" in info_before and "Bonded: no" in info_before:\n'
            '        run_cmd(["bluetoothctl", "remove", mac], timeout=6)\n'
            '        info_before = ""\n'
            '    bt_out = ""\n'
            '    if "Bonded: yes" not in info_before:\n'
            '        proc = None\n'
            '        try:\n'
            '            proc = subprocess.Popen(\n'
            '                ["bluetoothctl"],\n'
            '                stdin=subprocess.PIPE,\n'
            '                stdout=subprocess.PIPE,\n'
            '                stderr=subprocess.STDOUT,\n'
            '                text=True,\n'
            '            )\n'
            '            if proc.stdin is not None:\n'
            '                proc.stdin.write("agent NoInputNoOutput\\ndefault-agent\\nscan on\\n")\n'
            '                proc.stdin.flush()\n'
            '                time.sleep(2.5)\n'
            '                proc.stdin.write(f"pair {mac}\\n")\n'
            '                proc.stdin.flush()\n'
            '                time.sleep(3.5)\n'
            '                proc.stdin.write(f"trust {mac}\\nconnect {mac}\\nscan off\\nquit\\n")\n'
            '                proc.stdin.flush()\n'
            '            bt_out, _ = proc.communicate(timeout=10)\n'
            '        except Exception:\n'
            '            if proc is not None and proc.poll() is None:\n'
            '                proc.kill()\n'
            '                try:\n'
            '                    proc.communicate(timeout=2)\n'
            '                except Exception:\n'
            '                    pass\n'
            '    rc, out, err = 0, "", ""\n'
            '    _, info_after, _ = run_cmd(["bluetoothctl", "info", mac], timeout=5)\n'
            '    if "Connected: yes" not in info_after:\n'
            '        run_cmd(["bluetoothctl", "trust", mac], timeout=5)\n'
            '        rc, out, err = run_cmd(["bluetoothctl", "connect", mac], timeout=12)\n'
            '        _, info_after, _ = run_cmd(["bluetoothctl", "info", mac], timeout=5)\n'
            '    connected = "Connected: yes" in info_after\n'
            '    bonded = "Bonded: yes" in info_after\n'
            '    return {"ok": connected, "bonded": bonded, "out": out or bt_out, "error": err}\n\n\n'
        )
        updated = updated.replace(bt_anchor, helper + bt_anchor, 1)

    if '"bonded": "Bonded: yes" in info' not in updated:
        paired_anchor = '            "paired": mac in paired_macs,\n'
        if paired_anchor not in updated:
            raise RuntimeError("BTPATCH get_bt_devices paired anchor missing")
        updated = updated.replace(
            paired_anchor,
            paired_anchor + '            "bonded": "Bonded: yes" in info,\n',
            1,
        )

    old_connect_route = (
        '            run_cmd(["bluetoothctl", "pair", mac], timeout=15)\n'
        '            run_cmd(["bluetoothctl", "trust", mac], timeout=5)\n'
        '            rc, out, err = run_cmd(["bluetoothctl", "connect", mac], timeout=15)\n'
        '            self._send_json(HTTPStatus.OK, {"ok": rc == 0, "out": out, "error": err})'
    )
    new_connect_route = (
        '            res = connect_bt_device(mac)\n'
        '            self._send_json(HTTPStatus.OK, res)'
    )
    if old_connect_route in updated:
        updated = updated.replace(old_connect_route, new_connect_route, 1)
    elif "res = connect_bt_device(mac)" not in updated:
        raise RuntimeError("BTPATCH /api/bt/connect route anchor missing")

    p.write_text(updated, encoding="utf-8", newline="\n")
    py_compile.compile(str(p), doraise=True)
    print(f"Patched {p} with BLE agent/scan bonding & unbonded auto-repair")
BTPATCH
fi

echo "=== [3/5] Tuning PipeWire & WirePlumber 0.5 for clean A2DP Bluetooth audio ==="
mkdir -p /etc/wireplumber/wireplumber.conf.d /etc/pipewire/pipewire.conf.d
AUDIO_BT_CHANGED=0

SBC_XQ_BOOL="false"
CODEC_LIST="sbc aac"
if [[ "${ENABLE_SBC_XQ}" == "true" ]]; then
  SBC_XQ_BOOL="true"
  CODEC_LIST="sbc sbc_xq aac"
fi

cat << WPBTEOF > /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf.tmp
# W737 Bluetooth A2DP-only & anti-static rules (Qualcomm WCN3990)
wireplumber.settings = {
  bluetooth.autoswitch-to-headset-profile = false
}

monitor.bluez.properties = {
  bluez5.roles = [ a2dp_sink a2dp_source ]
  bluez5.hfphsp-backend = "none"
  bluez5.enable-msbc = false
  bluez5.enable-sbc-xq = ${SBC_XQ_BOOL}
  bluez5.enable-hw-volume = true
  bluez5.codecs = [ ${CODEC_LIST} ]
}

monitor.bluez.rules = [
  {
    matches = [
      {
        device.name = "~bluez_card.*"
      }
    ]
    actions = {
      update-props = {
        bluez5.auto-connect = [ a2dp_sink ]
        bluez5.hw-volume = [ a2dp_sink ]
      }
    }
  }
  {
    matches = [
      {
        node.name = "~bluez_output.*"
      }
    ]
    actions = {
      update-props = {
        session.suspend-timeout-seconds = 0
        node.pause-on-idle = false
        api.bluez5.a2dp-duplex = false
      }
    }
  }
]
WPBTEOF
chmod 0644 /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf.tmp
if [[ ! -f /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf ]] || ! cmp -s /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf.tmp /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf; then
  mv -f /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf.tmp /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf
  AUDIO_BT_CHANGED=1
else
  rm -f /etc/wireplumber/wireplumber.conf.d/51-w737-bluetooth.conf.tmp
fi

cat << 'PWAUDIO' > /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp
context.properties = {
  default.clock.rate = 48000
  default.clock.allowed-rates = [ 44100 48000 ]
  default.clock.quantum = 960
  default.clock.min-quantum = 480
  default.clock.max-quantum = 8192
}
PWAUDIO
chmod 0644 /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp
if [[ ! -f /etc/pipewire/pipewire.conf.d/51-w737-audio.conf ]] || ! cmp -s /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp /etc/pipewire/pipewire.conf.d/51-w737-audio.conf; then
  mv -f /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp /etc/pipewire/pipewire.conf.d/51-w737-audio.conf
  AUDIO_BT_CHANGED=1
else
  rm -f /etc/pipewire/pipewire.conf.d/51-w737-audio.conf.tmp
fi

echo "=== [4/5] Adding Waydroid /dev/input init .rc & dynamic Gamepad EventHub bridge ==="
OVERLAY_INIT="/var/lib/waydroid/overlay/vendor/etc/init"
mkdir -p "${OVERLAY_INIT}"
rm -f /var/lib/waydroid/overlay_rw/vendor/etc/init/w737-input-perms.rc
cat << 'INPUTRC' > "${OVERLAY_INIT}/w737-input-perms.rc"
on post-fs-data
    mkdir /dev/input 0775 system system
    chown system system /dev/input
    chmod 0775 /dev/input
INPUTRC
chmod 0644 "${OVERLAY_INIT}/w737-input-perms.rc"
chown root:root "${OVERLAY_INIT}/w737-input-perms.rc"

SPEN_BIN="/usr/local/sbin/w737-spen-bridge"
SPEN_UPDATED="0"
if [[ -f "${SPEN_BIN}" ]]; then
  SPEN_RES="$(python3 - "${SPEN_BIN}" << 'UPGSPENGAMEPAD'
from pathlib import Path
import py_compile
import sys

p = Path(sys.argv[1])
src = p.read_text(encoding="utf-8")

if "_discover_external_gamepads" in src:
    print("ALREADY_OK")
    sys.exit(0)

updated = src

# Upgrade legacy pre-UPGSPENHID watcher directory/verify blocks if present, preserving exact UPGSPENHID markers.
if '(dir_st.st_uid, dir_st.st_gid) != (1000, 1000)' not in updated:
    old_verify = (
        '        if attached == current_map:\n'
        '            all_ok = True\n'
        '            for _, ev_p, mj, mn in nodes:\n'
        '                try:\n'
        '                    c_st = os.stat(f"/proc/{container_pid}/root{ev_p}")\n'
        '                    if not stat.S_ISCHR(c_st.st_mode) or (os.major(c_st.st_rdev), os.minor(c_st.st_rdev)) != (mj, mn):\n'
        '                        all_ok = False\n'
        '                        break\n'
        '                except OSError:\n'
        '                    all_ok = False\n'
        '                    break\n'
        '            if all_ok:\n'
        '                stop_evt.wait(30.0)\n'
        '                continue\n'
        '            attached.clear()\n'
        '            container_pid = None\n\n'
        '        setup_cmds = []\n'
        '        for _, ev_p, mj, mn in nodes:\n'
        '            setup_cmds.append(\n'
        '                f"CUR=$(stat -c \'%t:%T\' {ev_p} 2>/dev/null || true); "\n'
        '                f"EXP=$(printf \'%x:%x\' {mj} {mn}); "\n'
        '                f"if [ ! -c {ev_p} ] || [ \\"$CUR\\" != \\"$EXP\\" ]; then "\n'
        '                f"rm -f {ev_p}; mkdir -p /dev/input; mknod -m 0666 {ev_p} c {mj} {mn}; "\n'
        '                f"else chmod 0666 {ev_p}; fi"\n'
        '            )'
    )
    new_verify = (
        '        if attached == current_map:\n'
        '            all_ok = True\n'
        '            try:\n'
        '                dir_st = os.stat(f"/proc/{container_pid}/root/dev/input")\n'
        '                if (dir_st.st_uid, dir_st.st_gid) != (1000, 1000) or (dir_st.st_mode & 0o777) != 0o775:\n'
        '                    all_ok = False\n'
        '            except OSError:\n'
        '                all_ok = False\n'
        '            for _, ev_p, mj, mn in nodes:\n'
        '                if not all_ok:\n'
        '                    break\n'
        '                try:\n'
        '                    c_st = os.stat(f"/proc/{container_pid}/root{ev_p}")\n'
        '                    if not stat.S_ISCHR(c_st.st_mode) or (os.major(c_st.st_rdev), os.minor(c_st.st_rdev)) != (mj, mn):\n'
        '                        all_ok = False\n'
        '                        break\n'
        '                except OSError:\n'
        '                    all_ok = False\n'
        '                    break\n'
        '            if all_ok:\n'
        '                stop_evt.wait(30.0)\n'
        '                continue\n'
        '            attached.clear()\n'
        '            container_pid = None\n\n'
        '        setup_cmds = ["mkdir -p /dev/input && chown 1000:1000 /dev/input && chmod 0775 /dev/input"]\n'
        '        for _, ev_p, mj, mn in nodes:\n'
        '            setup_cmds.append(\n'
        '                f"CUR=$(stat -c \'%t:%T\' {ev_p} 2>/dev/null || true); "\n'
        '                f"EXP=$(printf \'%x:%x\' {mj} {mn}); "\n'
        '                f"if [ ! -c {ev_p} ] || [ \\"$CUR\\" != \\"$EXP\\" ]; then "\n'
        '                f"rm -f {ev_p}; mknod -m 0666 {ev_p} c {mj} {mn}; "\n'
        '                f"else chmod 0666 {ev_p}; fi"\n'
        '            )'
    )
    if old_verify in updated:
        updated = updated.replace(old_verify, new_verify, 1)

watcher_anchor = "def _waydroid_input_watcher(router: PalmRejectRouter, stop_evt: threading.Event) -> None:"
if watcher_anchor not in updated:
    raise RuntimeError(f"UPGSPENGAMEPAD watcher anchor missing in {p}")

helper_fn = (
    'def _discover_external_gamepads(\n'
    '    sys_input_dir: Path = Path("/sys/class/input"),\n'
    '    udev_data_dir: Path = Path("/run/udev/data"),\n'
    '    bits_per_word: int | None = None,\n'
    '    stat_fn: object | None = None,\n'
    '    chmod_fn: object | None = None,\n'
    ') -> list[tuple[str, str, int, int]]:\n'
    '    """Discover connected host joystick/gamepad evdev nodes for Waydroid EventHub passthrough."""\n'
    '    skip_prefixes = ("W737", "w9013", "hid-over-i2c", "gb2-", "pm8941", "Book2", "w737-", "wayland_")\n'
    '    skip_substrings = ("motion sensors", "accelerometer", "gyroscope", "imu")\n'
    '    bpw = bits_per_word or (struct.calcsize("L") * 8)\n'
    '    statter = stat_fn or (lambda path: ((lambda st: (os.major(st.st_rdev), os.minor(st.st_rdev)))(os.stat(path))))\n'
    '    chmodder = chmod_fn or os.chmod\n'
    '    gamepads: list[tuple[str, str, int, int]] = []\n'
    '    if not sys_input_dir.is_dir():\n'
    '        return gamepads\n'
    '    for ev_sys in sorted(sys_input_dir.glob("event*")):\n'
    '        dev_dir = ev_sys / "device"\n'
    '        if not dev_dir.is_dir():\n'
    '            continue\n'
    '        try:\n'
    '            name = (dev_dir / "name").read_text(encoding="utf-8", errors="ignore").strip()\n'
    '        except OSError:\n'
    '            name = ""\n'
    '        if not name or name.startswith(skip_prefixes):\n'
    '            continue\n'
    '        low = name.lower()\n'
    '        if any(tok in low for tok in skip_substrings):\n'
    '            continue\n'
    '        ev_path = f"/dev/input/{ev_sys.name}"\n'
    '        try:\n'
    '            mj, mn = statter(ev_path)\n'
    '        except OSError:\n'
    '            continue\n'
    '        is_pad = False\n'
    '        udev_file = udev_data_dir / f"c{mj}:{mn}"\n'
    '        try:\n'
    '            if udev_file.is_file() and "E:ID_INPUT_JOYSTICK=1" in udev_file.read_text(encoding="utf-8", errors="ignore").splitlines():\n'
    '                is_pad = True\n'
    '        except OSError:\n'
    '            pass\n'
    '        if not is_pad:\n'
    '            try:\n'
    '                words = (dev_dir / "capabilities" / "key").read_text(encoding="utf-8", errors="ignore").split()\n'
    '                for idx, w in enumerate(reversed(words)):\n'
    '                    val = int(w, 16)\n'
    '                    base_bit = idx * bpw\n'
    '                    for bit in range(base_bit, base_bit + bpw):\n'
    '                        if ((0x120 <= bit <= 0x13F) or (0x220 <= bit <= 0x223)) and ((val >> (bit - base_bit)) & 1):\n'
    '                            is_pad = True\n'
    '                            break\n'
    '                    if is_pad:\n'
    '                        break\n'
    '            except (OSError, ValueError):\n'
    '                pass\n'
    '        if not is_pad:\n'
    '            continue\n'
    '        try:\n'
    '            chmodder(ev_path, 0o666)\n'
    '        except OSError:\n'
    '            pass\n'
    '        gamepads.append((f"gamepad:{name}", ev_path, mj, mn))\n'
    '    return gamepads\n\n\n'
)
updated = updated.replace(watcher_anchor, helper_fn + watcher_anchor, 1)

nodes_loop_anchor = (
    '            except OSError:\n'
    '                continue\n\n'
    '        if not nodes:'
)
if nodes_loop_anchor not in updated:
    raise RuntimeError(f"UPGSPENGAMEPAD nodes loop anchor missing in {p}")
updated = updated.replace(
    nodes_loop_anchor,
    '            except OSError:\n'
    '                continue\n'
    '        nodes.extend(_discover_external_gamepads())\n\n'
    '        if not nodes:',
    1,
)

setup_anchor = '        setup_cmds = ["mkdir -p /dev/input && chown 1000:1000 /dev/input && chmod 0775 /dev/input"]'
if setup_anchor not in updated:
    raise RuntimeError(f"UPGSPENGAMEPAD setup_cmds anchor missing in {p}")
updated = updated.replace(
    setup_anchor,
    setup_anchor + '\n'
    '        stale_ev = sorted(set(attached.keys()) - set(current_map.keys()))\n'
    '        if stale_ev:\n'
    '            setup_cmds.append("rm -f " + " ".join(stale_ev))',
    1,
)

if updated.count("stop_evt.wait(30.0)") < 2:
    raise RuntimeError(f"UPGSPENGAMEPAD wait(30.0) anchors missing in {p}")
updated = updated.replace("stop_evt.wait(30.0)", "stop_evt.wait(2.0)")

p.write_text(updated, encoding="utf-8", newline="\n")
py_compile.compile(str(p), doraise=True)
print("PATCHED")
UPGSPENGAMEPAD
)"
  if [[ "${SPEN_RES}" == "PATCHED" ]]; then
    SPEN_UPDATED="1"
    echo "Upgraded ${SPEN_BIN} with 2s dynamic external Gamepad/Joystick EventHub passthrough"
  else
    echo "${SPEN_BIN} already has dynamic external Gamepad/Joystick passthrough"
  fi
fi

echo "=== [5/5] Reloading Bluetooth, udev, PipeWire/WirePlumber & Waydroid services ==="
udevadm control --reload-rules >/dev/null 2>&1 || true
udevadm trigger --subsystem-match=input --action=change >/dev/null 2>&1 || true
systemctl daemon-reload >/dev/null 2>&1 || true
systemctl restart bluetooth.service >/dev/null 2>&1 || true
systemctl restart w737-device-control.service >/dev/null 2>&1 || true
if [[ "${SPEN_UPDATED}" == "1" ]] || systemctl is-active --quiet w737-spen-bridge.service; then
  systemctl restart w737-spen-bridge.service >/dev/null 2>&1 || true
fi

if id -u tablet >/dev/null 2>&1; then
  TABLET_UID="$(id -u tablet)"
  if [[ -d "/run/user/${TABLET_UID}" ]]; then
    if [[ "${AUDIO_BT_CHANGED}" -eq 1 ]] || ! su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${TABLET_UID} systemctl --user is-active --quiet wireplumber" 2>/dev/null; then
      su -s /bin/sh tablet -c "XDG_RUNTIME_DIR=/run/user/${TABLET_UID} systemctl --user restart pipewire pipewire-pulse wireplumber" >/dev/null 2>&1 || true
    fi
  fi
fi

if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  waydroid shell -- sh -c '
    mkdir -p /dev/input && chown 1000:1000 /dev/input && chmod 0775 /dev/input
    setprop ctl.restart audioserver >/dev/null 2>&1 || pkill -x audioserver >/dev/null 2>&1 || true
  ' >/dev/null 2>&1 || true

  if waydroid shell -- sh -c '[ ! -p /dev/input/wl_pointer_events ]' 2>/dev/null; then
    EXT_HID_NODES=()
    for ev_sys in /sys/class/input/event*; do
      [[ -e "${ev_sys}" ]] || continue
      dev_real="$(readlink -f "${ev_sys}/device" 2>/dev/null || true)"
      bt_bus="$(cat "${ev_sys}/device/id/bustype" 2>/dev/null || true)"
      if [[ "${bt_bus}" == "0005" || "${dev_real}" == */usb* || "${dev_real}" == */bluetooth* ]]; then
        if ! udevadm info -q property -p "${ev_sys}" 2>/dev/null | grep -q 'ID_INPUT_JOYSTICK=1'; then
          EXT_HID_NODES+=("${ev_sys}")
        fi
      fi
    done
    if (( ${#EXT_HID_NODES[@]} > 0 )); then
      for ev_sys in "${EXT_HID_NODES[@]}"; do
        udevadm trigger --action=remove "${ev_sys}" >/dev/null 2>&1 || true
      done
      sleep 0.3
      for ev_sys in "${EXT_HID_NODES[@]}"; do
        udevadm trigger --action=add "${ev_sys}" >/dev/null 2>&1 || true
      done
      sleep 0.5
    fi
  fi
fi

print_bt_diagnostics
echo ""
echo "================================================================"
echo "Bluetooth fix applied! If a BT mouse or gamepad was previously"
echo "paired without encryption, disconnect & reconnect it once in"
echo "W737 Control (or toggle BT power on the accessory)."
echo "================================================================"

#!/usr/bin/env bash
set -euo pipefail

MODE="apply"
for arg in "$@"; do
  case "${arg}" in
    --play-store|play-store)
      MODE="play-store"
      ;;
    --debloat-only|debloat-only)
      MODE="debloat-only"
      ;;
    --restore|--restore-stock|restore)
      MODE="restore"
      ;;
    --status|status)
      MODE="status"
      ;;
    -h|--help)
      echo "Usage: sudo bash $0 [--play-store | --debloat-only | --restore | --status]"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 2
      ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

rm -rf /tmp/w737-gapps-* 2>/dev/null || true

wait_for_waydroid() {
  local _i
  for _i in $(seq 1 30); do
    if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
      if waydroid shell -- sh -c '[ "$(getprop sys.boot_completed | tr -d "\r\n")" = "1" ] && [ "$(cmd user is-user-unlocked 0 2>/dev/null | tr -d "\r\n")" = "true" ]' >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 2
  done
  echo "ERROR: Waydroid container is not booted & unlocked after 60s." >&2
  return 1
}

wait_for_waydroid

if [[ "${MODE}" == "status" ]]; then
  echo "=== Default Home & Active Launcher Activities ==="
  waydroid shell -- sh -c '
    echo "HOME role: $(cmd role get-role-holders android.app.role.HOME 2>/dev/null || true)"
    echo "NOTES role: $(cmd role get-role-holders android.app.role.NOTES 2>/dev/null || true)"
    cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>/dev/null | grep "/" | sort
  '
  exit 0
fi

STOCK_PKGS=(
  "com.android.deskclock"
  "com.android.calculator2"
  "org.lineageos.glimpse"
  "com.android.gallery3d"
  "org.lineageos.jelly"
  "org.lineageos.etar"
  "com.android.contacts"
  "org.lineageos.twelve"
  "org.lineageos.recorder"
  "com.android.inputmethod.latin"
)

if [[ "${MODE}" == "restore" ]]; then
  echo "=== Restoring default stock LineageOS/AOSP apps ==="
  waydroid shell -- sh -c '
    for pkg in "$@"; do
      if pm path "$pkg" >/dev/null 2>&1; then
        pm enable --user 0 "$pkg" >/dev/null 2>&1 || true
      fi
    done
    pm enable --user 0 com.android.documentsui/com.android.documentsui.LauncherActivity >/dev/null 2>&1 || true
  ' sh "${STOCK_PKGS[@]}"
  echo "Restored stock apps cleanly."
  exit 0
fi

if [[ "${MODE}" == "apply" ]]; then
  echo "=== [1/3] Installing missing official Google Apps (Keep, Calendar, Contacts, Files, YouTube Music) ==="
  python3 - << 'GAPPSINSTALL'
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import urllib.request
import zipfile

APPS = [
    {
        "name": "Google Keep",
        "pkg": "com.google.android.keep",
        "url": "https://master.dl.sourceforge.net/project/nikgapps/Releases/Android-16/22-Feb-2026/Addons/NikGapps-Addon-16-GoogleKeep-20260222-signed.zip?viasf=1",
        "size": 15642492,
        "sha256": "9975645e4c04dbe9dcfd6190990c6faea9049e4632663b5b14080eed30c8d63e",
        "inner_zip": "AppSet/GoogleKeep/GoogleKeep.zip",
        "apk_entry": "___priv-app___PrebuiltKeep/PrebuiltKeep.apk",
    },
    {
        "name": "Google Calendar",
        "pkg": "com.google.android.calendar",
        "url": "https://master.dl.sourceforge.net/project/nikgapps/Releases/Android-16/22-Feb-2026/Addons/NikGapps-Addon-16-GoogleCalendar-20260222-signed.zip?viasf=1",
        "size": 20236166,
        "sha256": "3f6e3896bd2f35f4841b6882952137014a5f78d88775e63711a9f571b0f11bdf",
        "inner_zip": "AppSet/GoogleCalendar/GoogleCalendar.zip",
        "apk_entry": "___app___CalendarGooglePrebuilt/CalendarGooglePrebuilt.apk",
    },
    {
        "name": "Google Contacts",
        "pkg": "com.google.android.contacts",
        "url": "https://master.dl.sourceforge.net/project/nikgapps/Releases/Android-16/22-Feb-2026/Addons/NikGapps-Addon-16-GoogleContacts-20260222-signed.zip?viasf=1",
        "size": 14147070,
        "sha256": "94e132b2171f8676c8d36bcb634461891fd04057fc9b8ae3ae8515e7e4b55b21",
        "inner_zip": "AppSet/GoogleContacts/GoogleContacts.zip",
        "apk_entry": "___app___GoogleContacts/GoogleContacts.apk",
    },
    {
        "name": "Files by Google",
        "pkg": "com.google.android.apps.nbu.files",
        "url": "https://master.dl.sourceforge.net/project/nikgapps/Releases/Android-16/22-Feb-2026/Addons/NikGapps-Addon-16-GoogleFiles-20260222-signed.zip?viasf=1",
        "size": 17464780,
        "sha256": "ec5f04ce9561ef59455f053a88f2c70a54eb4f941a1f2438525251a3d96ab2e7",
        "inner_zip": "AppSet/GoogleFiles/GoogleFiles.zip",
        "apk_entry": "___priv-app___FilesPrebuilt/FilesPrebuilt.apk",
    },
    {
        "name": "YouTube Music",
        "pkg": "com.google.android.apps.youtube.music",
        "url": "https://master.dl.sourceforge.net/project/nikgapps/Releases/Android-16/22-Feb-2026/Addons/NikGapps-Addon-16-YouTubeMusic-20260222-signed.zip?viasf=1",
        "size": 34393333,
        "sha256": "37919ff50bbaf1d29a2e0a1bcc7b965182fd3495616be66c6e08ca594023d9a7",
        "inner_zip": "AppSet/YouTubeMusic/YouTubeMusic.zip",
        "apk_entry": "___app___YouTubeMusicPrebuilt/YouTubeMusicPrebuilt.apk",
    },
]


def pkg_installed(pkg: str) -> bool:
    r = subprocess.run(
        ["waydroid", "shell", "--", "pm", "path", pkg],
        capture_output=True,
        text=True,
        check=False,
    )
    return r.returncode == 0 and bool(r.stdout.strip())


def download_chunk(job: tuple[str, int, str, int, int]) -> tuple[str, int, bytes]:
    pkg, idx, url, start, end = job
    last_err: Exception | None = None
    for attempt in range(4):
        try:
            req = urllib.request.Request(
                url,
                headers={"User-Agent": "curl/8.5.0", "Range": f"bytes={start}-{end}"},
            )
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
            if len(data) != (end - start + 1):
                raise IOError(f"Short range read for {pkg}[{idx}]: got {len(data)}, expected {end - start + 1}")
            return pkg, idx, data
        except Exception as exc:
            last_err = exc
            time.sleep(0.5 * (attempt + 1))
    raise RuntimeError(f"Failed downloading chunk {pkg}[{idx}]: {last_err}")


def download_single_stream(app: dict[str, object]) -> bytes:
    url = str(app["url"])
    for attempt in range(3):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "curl/8.5.0"})
            with urllib.request.urlopen(req, timeout=90) as resp:
                return resp.read()
        except Exception:
            if attempt == 2:
                raise
            time.sleep(1.0 * (attempt + 1))
    raise RuntimeError("Unreachable")


def main() -> None:
    missing = [app for app in APPS if not pkg_installed(str(app["pkg"]))]
    for app in APPS:
        if app not in missing:
            print(f"Already installed: {app['name']} ({app['pkg']})", flush=True)

    if missing:
        chunk_size = 1200 * 1024
        jobs: list[tuple[str, int, str, int, int]] = []
        for app in missing:
            sz = int(app["size"])
            for idx, s in enumerate(range(0, sz, chunk_size)):
                e = min(sz - 1, s + chunk_size - 1)
                jobs.append((str(app["pkg"]), idx, str(app["url"]), s, e))

        print(f"Downloading {len(missing)} Google addon archive(s) ({len(jobs)} ranged chunks)...", flush=True)
        by_pkg: dict[str, dict[int, bytes]] = {str(a["pkg"]): {} for a in missing}
        try:
            done = 0
            with ThreadPoolExecutor(max_workers=24) as pool:
                futures = [pool.submit(download_chunk, j) for j in jobs]
                for fut in as_completed(futures):
                    pkg, idx, data = fut.result()
                    by_pkg[pkg][idx] = data
                    done += 1
                    if done % 10 == 0 or done == len(jobs):
                        print(f"Downloaded {done}/{len(jobs)} chunks...", flush=True)
        except Exception as exc:
            print(f"Parallel range fetch warning ({exc}); falling back per package...", flush=True)
            for app in missing:
                pkg = str(app["pkg"])
                raw = download_single_stream(app)
                by_pkg[pkg] = {0: raw}

        tmp_dir = Path(tempfile.mkdtemp(prefix="w737-gapps-"))
        try:
            for app in missing:
                pkg = str(app["pkg"])
                raw = b"".join(by_pkg[pkg][i] for i in sorted(by_pkg[pkg]))
                if len(raw) != int(app["size"]):
                    raise SystemExit(f"ERROR: Size mismatch for {app['name']}: got {len(raw)}, expected {app['size']}")
                digest = hashlib.sha256(raw).hexdigest()
                if digest != str(app["sha256"]):
                    raise SystemExit(f"ERROR: SHA-256 mismatch for {app['name']}: got {digest}, expected {app['sha256']}")

                outer = zipfile.ZipFile(io.BytesIO(raw))
                inner_bytes = outer.read(str(app["inner_zip"]))
                inner = zipfile.ZipFile(io.BytesIO(inner_bytes))
                apk_data = inner.read(str(app["apk_entry"]))

                apk_path = tmp_dir / f"{pkg}.apk"
                fd = os.open(apk_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "wb") as f:
                    f.write(apk_data)

                with open(apk_path, "rb") as f_in:
                    res = subprocess.run(
                        ["waydroid", "shell", "--", "pm", "install", "-r", "-S", str(len(apk_data))],
                        stdin=f_in,
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                apk_path.unlink(missing_ok=True)
                if res.returncode != 0 or "Success" not in (res.stdout + res.stderr):
                    raise SystemExit(
                        f"ERROR: pm install failed for {app['name']} ({pkg}): rc={res.returncode} out={res.stdout!r} err={res.stderr!r}"
                    )
                if not pkg_installed(pkg):
                    raise SystemExit(f"ERROR: {pkg} still missing after pm install Success!")
                print(f"Installed {app['name']} ({pkg}) cleanly ({len(apk_data)} bytes APK)", flush=True)
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

    subprocess.run(
        [
            "waydroid", "shell", "--", "sh", "-c",
            "pm enable --user 0 com.google.android.keep >/dev/null 2>&1 || true; "
            "cmd role add-role-holder --user 0 android.app.role.NOTES com.google.android.keep >/dev/null 2>&1 || true",
        ],
        check=False,
    )


if __name__ == "__main__":
    main()
GAPPSINSTALL
fi

FORCE_DEBLOAT="0"
if [[ "${MODE}" == "play-store" ]]; then
  FORCE_DEBLOAT="1"
fi

echo "=== [2/3] Replacing redundant default LineageOS/AOSP apps safely ==="
waydroid shell -- sh -c '
  force_debloat="$1"
  home_pkg="$(cmd role get-role-holders android.app.role.HOME 2>/dev/null | tr -d "\r\n" || true)"
  echo "Protected Home launcher: ${home_pkg:-com.android.launcher3}"

  safe_disable_if_replaced() {
    local old_pkg="$1"
    local new_pkg="$2"
    case " com.android.launcher3 org.lineageos.aperture com.android.settings com.android.vending com.w737.control com.android.documentsui ${home_pkg} " in
      *" ${old_pkg} "*)
        echo "Skipping protected package: ${old_pkg}"
        return 0
        ;;
    esac
    if ! pm path "${old_pkg}" >/dev/null 2>&1; then
      return 0
    fi
    if [ "${force_debloat}" != "1" ] && [ -n "${new_pkg}" ] && ! pm path "${new_pkg}" >/dev/null 2>&1; then
      echo "Keeping ${old_pkg} (counterpart ${new_pkg} not installed)"
      return 0
    fi
    if pm disable-user --user 0 "${old_pkg}" >/dev/null 2>&1; then
      echo "Disabled redundant stock app: ${old_pkg} -> replaced by ${new_pkg:-none}"
    fi
  }

  safe_disable_if_replaced com.android.deskclock com.google.android.deskclock
  safe_disable_if_replaced com.android.calculator2 com.google.android.calculator
  safe_disable_if_replaced org.lineageos.glimpse com.google.android.apps.photos
  safe_disable_if_replaced com.android.gallery3d com.google.android.apps.photos
  safe_disable_if_replaced org.lineageos.jelly com.android.chrome
  safe_disable_if_replaced org.lineageos.etar com.google.android.calendar
  safe_disable_if_replaced com.android.contacts com.google.android.contacts
  safe_disable_if_replaced org.lineageos.twelve com.google.android.apps.youtube.music
  safe_disable_if_replaced org.lineageos.recorder ""

  if pm path com.android.inputmethod.latin >/dev/null 2>&1 && pm path com.google.android.inputmethod.latin >/dev/null 2>&1; then
    gboard_id="com.google.android.inputmethod.latin/com.android.inputmethod.latin.LatinIME"
    if ime enable "${gboard_id}" >/dev/null 2>&1 && ime set "${gboard_id}" >/dev/null 2>&1; then
      pm disable-user --user 0 com.android.inputmethod.latin >/dev/null 2>&1 || true
      echo "Switched IME to Gboard and disabled AOSP LatinIME"
    fi
  fi

  # Hide only the duplicate Files launcher shortcut when Files by Google is installed; keep DocumentsUI SAF picker intact!
  if pm path com.google.android.apps.nbu.files >/dev/null 2>&1 && pm path com.android.documentsui >/dev/null 2>&1; then
    pm disable --user 0 com.android.documentsui/com.android.documentsui.LauncherActivity >/dev/null 2>&1 || true
    echo "Hid duplicate AOSP Files launcher icon (DocumentsUI SAF picker preserved)"
  fi
' sh "${FORCE_DEBLOAT}"

echo "=== [3/3] Refreshing tablet orientation compat & verifying launcher apps ==="
rm -f /var/lib/waydroid/.w737-compat-applied-v3
if [[ -x /usr/local/sbin/w737-battery-sync ]]; then
  /usr/local/sbin/w737-battery-sync --once-compat >/dev/null 2>&1 || true
fi

if [[ "${MODE}" == "play-store" ]]; then
  echo "Opening Google Play Store directly to Google Keep (tap Install for ~2s Vietnam CDN download)..."
  waydroid shell -- am start -a android.intent.action.VIEW -d "market://details?id=com.google.android.keep" com.android.vending >/dev/null 2>&1 || true
fi

waydroid shell -- sh -c '
  echo "Active launcher activities:"
  cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>/dev/null | grep "/" | sort
'

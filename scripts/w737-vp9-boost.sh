#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

OVERLAY_VENDOR="/var/lib/waydroid/overlay/vendor"

echo "=== [1/3] Removing custom libstagefrighthw.so OMX wrapper ==="
if [[ -e "${OVERLAY_VENDOR}/lib/libstagefrighthw.so" ]]; then
  rm -f "${OVERLAY_VENDOR}/lib/libstagefrighthw.so"
  echo "Removed ${OVERLAY_VENDOR}/lib/libstagefrighthw.so"
else
  echo "No custom libstagefrighthw.so found in overlay"
fi

echo "=== [2/3] Boosting OMX.google.vp9.decoder & cleaning spoofed build props ==="
python3 - << 'VP9XMLPATCH'
import os
from pathlib import Path
import re
import xml.etree.ElementTree as ET

rootfs_etc = Path("/var/lib/waydroid/rootfs/vendor/etc")
overlay_etc = Path("/var/lib/waydroid/overlay/vendor/etc")
overlay_etc.mkdir(parents=True, exist_ok=True)


def _strip_codec(xml_text: str, codec_name: str) -> str:
    return re.sub(
        rf'[ \t]*<MediaCodec\b[^>]*name="{re.escape(codec_name)}"[^>]*>.*?</MediaCodec>\r?\n?',
        "",
        xml_text,
        flags=re.S,
    )


def _patch_codec(xml_text: str, codec_name: str, rules: list[tuple[str, str]]) -> str:
    pattern = re.compile(
        rf'(<MediaCodec\b[^>]*name="{re.escape(codec_name)}"[^>]*>.*?</MediaCodec>)',
        flags=re.S,
    )

    def _repl(m: re.Match[str]) -> str:
        blk = m.group(1)
        for old_pat, new_str in rules:
            blk = re.sub(old_pat, new_str, blk, count=1)
        return blk

    return pattern.sub(_repl, xml_text, count=1)


def _upsert_perf_limits(xml_text: str, codec_name: str, limits: list[tuple[str, str]]) -> str:
    pattern = re.compile(
        rf'(<MediaCodec\b[^>]*name="{re.escape(codec_name)}"[^>]*>.*?</MediaCodec>)',
        flags=re.S,
    )

    def _repl(m: re.Match[str]) -> str:
        blk = m.group(1)
        indent_m = re.search(r'\n([ \t]+)<Limit\b', blk)
        pad = indent_m.group(1) if indent_m else "            "
        for lim_name, lim_range in limits:
            tag = f'<Limit name="{lim_name}" range="{lim_range}" />'
            pat = rf'<Limit\s+name="{re.escape(lim_name)}"\s+range="[^"]+"\s*/>'
            if re.search(pat, blk):
                blk = re.sub(pat, tag, blk, count=1)
            else:
                blk = re.sub(r'(\n[ \t]*</MediaCodec>)', f'\n{pad}{tag}\\1', blk, count=1)
        return blk

    return pattern.sub(_repl, xml_text, count=1)


# 1. media_codecs_google_video.xml
vid_src = overlay_etc / "media_codecs_google_video.xml"
if not vid_src.is_file():
    vid_src = rootfs_etc / "media_codecs_google_video.xml"
vid_dst = overlay_etc / "media_codecs_google_video.xml"

if vid_src.is_file():
    vid_xml = vid_src.read_text(encoding="utf-8")
    for stale_name in ("OMX.qcom.video.decoder.vp9", "OMX.w737.vp9.decoder"):
        vid_xml = _strip_codec(vid_xml, stale_name)
    vid_xml = _patch_codec(
        vid_xml,
        "OMX.google.h264.decoder",
        [
            (r'<Limit\s+name="size"\s+min="2x2"\s+max="[^"]+"\s*/>', '<Limit name="size" min="2x2" max="4080x4080" />'),
            (r'<Limit\s+name="block-count"\s+range="[^"]+"\s*/>', '<Limit name="block-count" range="1-32768" />'),
            (r'<Limit\s+name="blocks-per-second"\s+range="[^"]+"\s*/>', '<Limit name="blocks-per-second" range="1-1966080" />'),
        ],
    )
    vid_xml = _patch_codec(
        vid_xml,
        "OMX.google.vp9.decoder",
        [
            (r'<Limit\s+name="size"\s+min="2x2"\s+max="[^"]+"\s*/>', '<Limit name="size" min="2x2" max="4096x2160" />'),
            (r'<Limit\s+name="block-count"\s+range="[^"]+"\s*/>', '<Limit name="block-count" range="1-32768" />'),
            (r'<Limit\s+name="blocks-per-second"\s+range="[^"]+"\s*/>', '<Limit name="blocks-per-second" range="1-1966080" />'),
        ],
    )
    ET.fromstring(vid_xml)
    if not vid_dst.is_file() or vid_dst.read_text(encoding="utf-8") != vid_xml:
        vid_dst.write_text(vid_xml, encoding="utf-8", newline="\n")
        os.chmod(vid_dst, 0o644)
        print(f"Updated {vid_dst} with stock H.264 & 4096x2160 OMX.google.vp9.decoder")

# 2. media_codecs_performance.xml
perf_src = overlay_etc / "media_codecs_performance.xml"
if not perf_src.is_file():
    perf_src = rootfs_etc / "media_codecs_performance.xml"
perf_dst = overlay_etc / "media_codecs_performance.xml"

if perf_src.is_file():
    perf_xml = perf_src.read_text(encoding="utf-8")
    for stale_name in ("OMX.qcom.video.decoder.vp9", "OMX.w737.vp9.decoder"):
        perf_xml = _strip_codec(perf_xml, stale_name)
    perf_xml = _upsert_perf_limits(
        perf_xml,
        "OMX.google.vp9.decoder",
        [
            ("measured-frame-rate-1920x1080", "178-240"),
            ("measured-frame-rate-2560x1440", "110-150"),
            ("measured-frame-rate-3840x2160", "60-90"),
        ],
    )
    ET.fromstring(perf_xml)
    if not perf_dst.is_file() or perf_dst.read_text(encoding="utf-8") != perf_xml:
        perf_dst.write_text(perf_xml, encoding="utf-8", newline="\n")
        os.chmod(perf_dst, 0o644)
        print(f"Updated {perf_dst} with OMX.google.vp9.decoder performance table")
VP9XMLPATCH

python3 - << 'VP9PROPPATCH'
from pathlib import Path
import re

REMOVE_PROPS = {
    "ro.product.brand",
    "ro.product.manufacturer",
    "ro.product.model",
    "ro.product.device",
    "ro.product.name",
    "ro.product.system.brand",
    "ro.product.system.manufacturer",
    "ro.product.system.model",
    "ro.product.system.device",
    "ro.product.system.name",
    "ro.product.vendor.brand",
    "ro.product.vendor.manufacturer",
    "ro.product.vendor.model",
    "ro.product.vendor.device",
    "ro.product.vendor.name",
    "ro.build.product",
    "ro.build.fingerprint",
    "ro.system.build.fingerprint",
    "ro.vendor.build.fingerprint",
    "ro.build.tags",
    "ro.system.build.tags",
    "ro.vendor.build.tags",
    "ro.build.type",
    "ro.system.build.type",
    "ro.vendor.build.type",
    "ro.build.characteristics",
    "ro.soc.manufacturer",
    "ro.soc.model",
}

prop_path = Path("/var/lib/waydroid/waydroid_base.prop")
if prop_path.is_file():
    lines = prop_path.read_text(encoding="utf-8").splitlines()
    out: list[str] = []
    changed = False
    for line in lines:
        s = line.strip()
        if "=" in s and not s.startswith("#"):
            k = s.split("=", 1)[0].strip()
            if k in REMOVE_PROPS:
                changed = True
                continue
        out.append(line)
    if changed:
        prop_path.write_text("\n".join(out) + ("\n" if out else ""), encoding="utf-8", newline="\n")
        print(f"Cleaned spoofed build/identity props from {prop_path}")

init_path = Path("/usr/local/sbin/w737-waydroid-init")
if init_path.is_file():
    src = init_path.read_text(encoding="utf-8")
    m = re.search(r"(desired\s*=\s*\{)(.*?)(\n[ \t]*\})", src, flags=re.S)
    if m:
        body = m.group(2)
        kept: list[str] = []
        changed = False
        for line in body.splitlines(keepends=True):
            km = re.match(r'^\s*"([^"]+)"\s*:', line)
            if km and km.group(1) in REMOVE_PROPS:
                changed = True
                continue
            kept.append(line)
        new_body = "".join(kept).rstrip("\n")
        if changed and new_body != body:
            init_path.write_text(src[:m.start(2)] + new_body + src[m.end(2):], encoding="utf-8", newline="\n")
            print(f"Cleaned spoofed build/identity props from {init_path}")
VP9PROPPATCH

echo "=== [3/3] Done ==="
echo "Removed custom libstagefrighthw.so, restored stock H.264/props, and boosted OMX.google.vp9.decoder (178-240 fps)."
echo "Reboot once ('sudo reboot') so Waydroid mounts the clean overlay without libstagefrighthw.so."

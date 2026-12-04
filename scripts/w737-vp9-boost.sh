#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

BUILD_DIR="/tmp/w737_vp9_build"
OVERLAY_VENDOR="/var/lib/waydroid/overlay/vendor"
OUT_SO="${OVERLAY_VENDOR}/lib/libstagefrighthw.so"

trap 'rm -rf "${BUILD_DIR}"' EXIT
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"

echo "=== [1/4] Installing clang/lld & extracting 32-bit Bionic runtime libs ==="
if ! command -v clang >/dev/null 2>&1 || ! command -v ld.lld >/dev/null 2>&1 || ! command -v readelf >/dev/null 2>&1 || ! command -v file >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends clang lld binutils file
fi

if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  echo "ERROR: Waydroid container must be RUNNING so 32-bit Bionic libs & XML files can be extracted." >&2
  exit 1
fi

waydroid shell -- sh -c "cat /apex/com.android.runtime/lib/bionic/libc.so 2>/dev/null || cat /system/lib/libc.so" > "${BUILD_DIR}/libc.so"
waydroid shell -- sh -c "cat /apex/com.android.runtime/lib/bionic/libdl.so 2>/dev/null || cat /system/lib/libdl.so" > "${BUILD_DIR}/libdl.so"
waydroid shell -- sh -c "cat /system/lib/liblog.so 2>/dev/null || cat /apex/com.android.vndk.v33/lib/liblog.so" > "${BUILD_DIR}/liblog.so"

for f in libc.so libdl.so liblog.so; do
  if [[ ! -s "${BUILD_DIR}/${f}" ]] || ! file "${BUILD_DIR}/${f}" | grep -q "ELF 32-bit"; then
    echo "ERROR: Extracted ${f} is not a valid 32-bit ELF." >&2
    exit 1
  fi
done
echo "Extracted 32-bit Bionic libc.so, libdl.so, liblog.so"

echo "=== [2/4] Building /var/lib/waydroid/overlay/vendor/lib/libstagefrighthw.so (OMX.qcom.video.decoder.vp9) ==="
cat << 'VP9OMXC' > "${BUILD_DIR}/w737_stagefrighthw.c"
typedef __SIZE_TYPE__ size_t;

void *malloc(size_t size);
void free(void *ptr);
void *dlopen(const char *filename, int flags);
void *dlsym(void *handle, const char *symbol);
int dlclose(void *handle);
int __android_log_print(int prio, const char *tag, const char *fmt, ...);

#define RTLD_NOW 2
#define RTLD_LOCAL 0

#define OMX_ErrorNone 0x00000000U
#define OMX_ErrorUndefined 0x80001001U
#define OMX_ErrorComponentNotFound 0x80001003U
#define OMX_ErrorNoMore 0x8000100EU

#define OMX_IndexParamVideoProfileLevelQuerySupported 0x0600000FU
#define OMX_VIDEO_VP9Level52 0x400U

static const char W737_CODEC_NAME[] = "OMX.qcom.video.decoder.vp9";
static const char REAL_CODEC_NAME[] = "OMX.google.vp9.decoder";

typedef void *(*fn_create_plugin)(void);
typedef void *(*fn_dtor)(void *self);
typedef unsigned int (*fn_make)(void *self, const char *name, const void *callbacks, void *appData, void **component);
typedef unsigned int (*fn_destroy)(void *self, void *component);
typedef unsigned int (*fn_roles)(void *self, const char *name, void *roles);
typedef unsigned int (*fn_get_param)(void *hComponent, unsigned int nParamIndex, void *pStructure);

typedef struct {
    void **vptr;
    void *dl_handle;
    void *real_plugin;
} W737OMXPlugin;

typedef struct {
    unsigned int nSize;
    unsigned int nVersion;
    void *pComponentPrivate;
    void *pApplicationPrivate;
    void *GetComponentVersion;
    void *SendCommand;
    fn_get_param GetParameter;
} W737OMXCompHead;

typedef struct {
    unsigned int nSize;
    unsigned int nVersion;
    unsigned int nPortIndex;
    unsigned int eProfile;
    unsigned int eLevel;
    unsigned int nProfileIndex;
} W737ProfileLevel;

static fn_get_param g_real_get_param = 0;

static int w737_streq(const char *a, const char *b) {
    if (!a || !b) {
        return 0;
    }
    while (*a && *b) {
        if (*a != *b) {
            return 0;
        }
        a++;
        b++;
    }
    return *a == *b;
}

static void *w737_dtor1(void *self) {
    W737OMXPlugin *p = (W737OMXPlugin *)self;
    if (p) {
        if (p->real_plugin) {
            void **real_vt = *(void ***)p->real_plugin;
            if (real_vt && real_vt[1]) {
                ((fn_dtor)real_vt[1])(p->real_plugin);
            }
            p->real_plugin = 0;
        }
        if (p->dl_handle) {
            dlclose(p->dl_handle);
            p->dl_handle = 0;
        }
    }
    return self;
}

static void *w737_dtor0(void *self) {
    w737_dtor1(self);
    free(self);
    return self;
}

static unsigned int w737_get_param(void *hComponent, unsigned int nParamIndex, void *pStructure) {
    unsigned int rc = g_real_get_param
        ? g_real_get_param(hComponent, nParamIndex, pStructure)
        : OMX_ErrorUndefined;
    if (rc == OMX_ErrorNone && nParamIndex == OMX_IndexParamVideoProfileLevelQuerySupported && pStructure) {
        W737ProfileLevel *pl = (W737ProfileLevel *)pStructure;
        if (pl->nSize >= sizeof(W737ProfileLevel) && pl->eLevel > 0 && pl->eLevel < OMX_VIDEO_VP9Level52) {
            pl->eLevel = OMX_VIDEO_VP9Level52;
        }
    }
    return rc;
}

static unsigned int w737_make(
    void *self, const char *name, const void *callbacks, void *appData, void **component) {
    W737OMXPlugin *p = (W737OMXPlugin *)self;
    if (!p || !p->real_plugin || !name || !w737_streq(name, W737_CODEC_NAME)) {
        return OMX_ErrorComponentNotFound;
    }
    void **real_vt = *(void ***)p->real_plugin;
    fn_make fn = (fn_make)real_vt[2];
    if (!fn) {
        return OMX_ErrorUndefined;
    }
    unsigned int err = fn(p->real_plugin, REAL_CODEC_NAME, callbacks, appData, component);
    if (err == OMX_ErrorNone && component && *component) {
        W737OMXCompHead *comp = (W737OMXCompHead *)(*component);
        if (comp->GetParameter && comp->GetParameter != w737_get_param) {
            g_real_get_param = comp->GetParameter;
        }
        if (g_real_get_param) {
            comp->GetParameter = w737_get_param;
        }
    }
    __android_log_print(
        4, "W737Vp9OMX", "makeComponentInstance(%s -> %s) = 0x%x",
        name, REAL_CODEC_NAME, err);
    return err;
}

static unsigned int w737_destroy(void *self, void *component) {
    W737OMXPlugin *p = (W737OMXPlugin *)self;
    if (!p || !p->real_plugin) {
        return OMX_ErrorUndefined;
    }
    void **real_vt = *(void ***)p->real_plugin;
    fn_destroy fn = (fn_destroy)real_vt[3];
    return fn ? fn(p->real_plugin, component) : OMX_ErrorUndefined;
}

static unsigned int w737_enum(void *self, char *name, size_t size, unsigned int index) {
    (void)self;
    if (index > 0 || !name || size == 0) {
        return OMX_ErrorNoMore;
    }
    size_t i = 0;
    while (W737_CODEC_NAME[i] && i + 1 < size) {
        name[i] = W737_CODEC_NAME[i];
        i++;
    }
    name[i] = '\0';
    return OMX_ErrorNone;
}

static unsigned int w737_roles(void *self, const char *name, void *roles) {
    W737OMXPlugin *p = (W737OMXPlugin *)self;
    if (!p || !p->real_plugin || !name || !w737_streq(name, W737_CODEC_NAME)) {
        return OMX_ErrorComponentNotFound;
    }
    void **real_vt = *(void ***)p->real_plugin;
    fn_roles fn = (fn_roles)real_vt[5];
    return fn ? fn(p->real_plugin, REAL_CODEC_NAME, roles) : OMX_ErrorUndefined;
}

static void *g_vtable[8] = {
    (void *)0,
    (void *)0,
    (void *)w737_dtor1,
    (void *)w737_dtor0,
    (void *)w737_make,
    (void *)w737_destroy,
    (void *)w737_enum,
    (void *)w737_roles,
};

__attribute__((visibility("default")))
void *createOMXPlugin(void) {
    void *h = dlopen("libstagefright_softomx_plugin.so", RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        __android_log_print(6, "W737Vp9OMX", "dlopen(libstagefright_softomx_plugin.so) failed");
        return 0;
    }
    fn_create_plugin create_fn = (fn_create_plugin)dlsym(h, "createOMXPlugin");
    if (!create_fn) {
        create_fn = (fn_create_plugin)dlsym(h, "_ZN7android15createOMXPluginEv");
    }
    void *real_plugin = create_fn ? create_fn() : 0;
    if (!real_plugin) {
        __android_log_print(6, "W737Vp9OMX", "SoftOMX createOMXPlugin failed");
        dlclose(h);
        return 0;
    }
    W737OMXPlugin *wrap = (W737OMXPlugin *)malloc(sizeof(W737OMXPlugin));
    if (!wrap) {
        void **real_vt = *(void ***)real_plugin;
        if (real_vt && real_vt[1]) {
            ((fn_dtor)real_vt[1])(real_plugin);
        }
        dlclose(h);
        return 0;
    }
    wrap->vptr = &g_vtable[2];
    wrap->dl_handle = h;
    wrap->real_plugin = real_plugin;
    __android_log_print(4, "W737Vp9OMX", "Registered vendor OMX plugin %s", W737_CODEC_NAME);
    return (void *)wrap;
}

__attribute__((visibility("default")))
void *_ZN7android15createOMXPluginEv(void) {
    return createOMXPlugin();
}
VP9OMXC

clang --target=armv7a-linux-androideabi33 -fuse-ld=lld -shared -fPIC -O2 -nostdlib \
  -Wall -Wextra -Wl,-soname,libstagefrighthw.so \
  -o "${BUILD_DIR}/libstagefrighthw.so" \
  "${BUILD_DIR}/w737_stagefrighthw.c" \
  "${BUILD_DIR}/libc.so" \
  "${BUILD_DIR}/libdl.so" \
  "${BUILD_DIR}/liblog.so"

file "${BUILD_DIR}/libstagefrighthw.so"
readelf -Ws "${BUILD_DIR}/libstagefrighthw.so" | grep -E "createOMXPlugin"
readelf -d "${BUILD_DIR}/libstagefrighthw.so" | grep -E "NEEDED|SONAME"

mkdir -p "${OVERLAY_VENDOR}/lib"
install -m 0644 "${BUILD_DIR}/libstagefrighthw.so" "${OUT_SO}"
ls -lh "${OUT_SO}"

echo "=== [3/4] Registering OMX.qcom.video.decoder.vp9, H.264 720p30 cap & SM-T870/release-keys props ==="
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


# 1. media_codecs_google_video.xml
vid_src = overlay_etc / "media_codecs_google_video.xml"
if not vid_src.is_file():
    vid_src = rootfs_etc / "media_codecs_google_video.xml"
vid_dst = overlay_etc / "media_codecs_google_video.xml"

if vid_src.is_file():
    vid_xml = _strip_codec(vid_src.read_text(encoding="utf-8"), "OMX.w737.vp9.decoder")
    if 'name="OMX.qcom.video.decoder.vp9"' not in vid_xml:
        w737_block = (
            '        <MediaCodec name="OMX.qcom.video.decoder.vp9" type="video/x-vnd.on2.vp9">\n'
            '            <Limit name="size" min="2x2" max="4096x2160" />\n'
            '            <Limit name="alignment" value="2x2" />\n'
            '            <Limit name="block-size" value="16x16" />\n'
            '            <Limit name="block-count" range="1-32768" />\n'
            '            <Limit name="blocks-per-second" range="1-1966080" />\n'
            '            <Limit name="bitrate" range="1-40000000" />\n'
            '            <Feature name="adaptive-playback" />\n'
            '        </MediaCodec>\n'
        )
        vid_xml, n = re.subn(r'(<Decoders>\s*\r?\n)', r'\1' + w737_block, vid_xml, count=1)
        if n != 1:
            raise RuntimeError("Could not find <Decoders> tag in media_codecs_google_video.xml")
    vid_xml = _patch_codec(
        vid_xml,
        "OMX.google.h264.decoder",
        [
            (r'<Limit\s+name="size"\s+min="2x2"\s+max="[^"]+"\s*/>', '<Limit name="size" min="2x2" max="1280x1280" />'),
            (r'<Limit\s+name="block-count"\s+range="[^"]+"\s*/>', '<Limit name="block-count" range="1-3600" />'),
            (r'<Limit\s+name="blocks-per-second"\s+range="[^"]+"\s*/>', '<Limit name="blocks-per-second" range="1-120000" />'),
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
        print(f"Updated {vid_dst} with OMX.qcom.video.decoder.vp9")

# 2. media_codecs_performance.xml
perf_src = overlay_etc / "media_codecs_performance.xml"
if not perf_src.is_file():
    perf_src = rootfs_etc / "media_codecs_performance.xml"
perf_dst = overlay_etc / "media_codecs_performance.xml"

if perf_src.is_file():
    perf_xml = _strip_codec(perf_src.read_text(encoding="utf-8"), "OMX.w737.vp9.decoder")
    if 'name="OMX.qcom.video.decoder.vp9"' not in perf_xml:
        perf_block = (
            '        <MediaCodec name="OMX.qcom.video.decoder.vp9" type="video/x-vnd.on2.vp9" update="true">\n'
            '            <Limit name="measured-frame-rate-320x180" range="800-1000" />\n'
            '            <Limit name="measured-frame-rate-640x360" range="500-700" />\n'
            '            <Limit name="measured-frame-rate-1280x720" range="300-400" />\n'
            '            <Limit name="measured-frame-rate-1920x1080" range="178-240" />\n'
            '            <Limit name="measured-frame-rate-2560x1440" range="110-150" />\n'
            '            <Limit name="measured-frame-rate-3840x2160" range="60-90" />\n'
            '        </MediaCodec>\n'
        )
        perf_xml, n = re.subn(r'(<Decoders>\s*\r?\n)', r'\1' + perf_block, perf_xml, count=1)
        if n != 1:
            raise RuntimeError("Could not find <Decoders> tag in media_codecs_performance.xml")
    ET.fromstring(perf_xml)
    if not perf_dst.is_file() or perf_dst.read_text(encoding="utf-8") != perf_xml:
        perf_dst.write_text(perf_xml, encoding="utf-8", newline="\n")
        os.chmod(perf_dst, 0o644)
        print(f"Updated {perf_dst} with OMX.qcom.video.decoder.vp9 performance table")
VP9XMLPATCH

python3 - << 'VP9PROPPATCH'
from pathlib import Path
import re

FINGERPRINT = "samsung/gts7lwifixx/gts7lwifi:13/TP1A.220624.014/T870XXS4DWI1:user/release-keys"
ID_PROPS = {
    "ro.product.brand": "samsung",
    "ro.product.manufacturer": "samsung",
    "ro.product.model": "SM-T870",
    "ro.product.device": "gts7lwifi",
    "ro.product.name": "gts7lwifixx",
    "ro.product.system.brand": "samsung",
    "ro.product.system.manufacturer": "samsung",
    "ro.product.system.model": "SM-T870",
    "ro.product.system.device": "gts7lwifi",
    "ro.product.system.name": "gts7lwifixx",
    "ro.product.vendor.brand": "samsung",
    "ro.product.vendor.manufacturer": "samsung",
    "ro.product.vendor.model": "SM-T870",
    "ro.product.vendor.device": "gts7lwifi",
    "ro.product.vendor.name": "gts7lwifixx",
    "ro.build.product": "gts7lwifi",
    "ro.build.fingerprint": FINGERPRINT,
    "ro.system.build.fingerprint": FINGERPRINT,
    "ro.vendor.build.fingerprint": FINGERPRINT,
    "ro.build.tags": "release-keys",
    "ro.system.build.tags": "release-keys",
    "ro.vendor.build.tags": "release-keys",
    "ro.build.type": "user",
    "ro.system.build.type": "user",
    "ro.vendor.build.type": "user",
    "ro.build.characteristics": "tablet",
    "ro.soc.manufacturer": "Qualcomm",
    "ro.soc.model": "SDM850",
}

prop_path = Path("/var/lib/waydroid/waydroid_base.prop")
if prop_path.is_file():
    lines = prop_path.read_text(encoding="utf-8").splitlines()
    seen: set[str] = set()
    out: list[str] = []
    changed = False
    for line in lines:
        s = line.strip()
        if "=" in s and not s.startswith("#"):
            k, _v = s.split("=", 1)
            k = k.strip()
            if k in ID_PROPS:
                target = f"{k}={ID_PROPS[k]}"
                if line != target:
                    changed = True
                out.append(target)
                seen.add(k)
                continue
        out.append(line)
    for k, v in ID_PROPS.items():
        if k not in seen:
            out.append(f"{k}={v}")
            changed = True
    if changed:
        prop_path.write_text("\n".join(out) + "\n", encoding="utf-8", newline="\n")
        print(f"Updated {prop_path} with Samsung/Qualcomm SDM850 identity props")

init_path = Path("/usr/local/sbin/w737-waydroid-init")
if init_path.is_file():
    src = init_path.read_text(encoding="utf-8")
    m = re.search(r"(desired\s*=\s*\{)(.*?)(\n[ \t]*\})", src, flags=re.S)
    if m:
        body = m.group(2)
        indent = re.search(r'\n([ \t]+)"', body)
        pad = indent.group(1) if indent else "    "
        new_body = body
        for k, v in ID_PROPS.items():
            if f'"{k}":' in new_body:
                new_body = re.sub(
                    rf'("{re.escape(k)}"\s*:\s*)"[^"]*"',
                    rf'\1"{v}"',
                    new_body,
                    count=1,
                )
            else:
                if not new_body.endswith("\n"):
                    new_body += "\n"
                new_body += f'{pad}"{k}": "{v}",\n'
        if new_body != body:
            init_path.write_text(src[:m.start(2)] + new_body + src[m.end(2):], encoding="utf-8", newline="\n")
            print(f"Updated {init_path} desired property map")
VP9PROPPATCH

waydroid shell -- sh -c 'am force-stop com.google.android.youtube; rm -rf /data/data/com.google.android.youtube/cache/* /data/data/com.google.android.youtube/code_cache/* /data/data/com.google.android.youtube/files/cfg/* /data/data/com.google.android.youtube/files/innertube/*' 2>/dev/null || true

echo "=== [4/4] Done ==="
echo "Installed /var/lib/waydroid/overlay/vendor/lib/libstagefrighthw.so (OMX.qcom.video.decoder.vp9)"
echo "Reboot once ('sudo reboot') so Waydroid mounts the new vendor overlay and identity props."

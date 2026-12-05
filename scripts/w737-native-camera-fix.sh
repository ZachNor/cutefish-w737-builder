#!/usr/bin/env bash
set -euo pipefail

RESTART_WAYDROID="false"
APERTURE_ONLY="false"
for arg in "$@"; do
  case "${arg}" in
    --restart|restart)
      RESTART_WAYDROID="true"
      ;;
    --aperture-only|aperture-only)
      APERTURE_ONLY="true"
      ;;
    -h|--help)
      echo "Usage: sudo bash $0 [--restart | --aperture-only]"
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

install_aperture_aux_overlay() {
  if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
    return 0
  fi
  if ! waydroid shell -- pm path org.lineageos.aperture >/dev/null 2>&1; then
    return 0
  fi

  local apk_url="https://github.com/ZachNor/cutefish-w737-builder/releases/download/w737-control-latest/W737ApertureOverlay.apk"
  local tmp_apk="/tmp/W737ApertureOverlay.apk"
  rm -f "${tmp_apk}"
  if ! curl -fL --retry 4 "${apk_url}" -o "${tmp_apk}" || [[ ! -s "${tmp_apk}" ]] || [[ "$(wc -c < "${tmp_apk}")" -le 1024 ]]; then
    echo "WARNING: Could not download W737ApertureOverlay.apk from ${apk_url}" >&2
    rm -f "${tmp_apk}"
    return 1
  fi

  local apk_sz
  apk_sz="$(wc -c < "${tmp_apk}" | tr -d '[:space:]')"
  if waydroid shell -- pm install -r -S "${apk_sz}" < "${tmp_apk}"; then
    rm -f "${tmp_apk}"
    waydroid shell -- sh -c '
      pm grant org.lineageos.aperture android.permission.CAMERA >/dev/null 2>&1 || true
      pm grant org.lineageos.aperture android.permission.RECORD_AUDIO >/dev/null 2>&1 || true
      am force-stop org.lineageos.aperture >/dev/null 2>&1 || true
    ' >/dev/null 2>&1 || true
    echo "Installed Aperture aux-camera RRO config (org.lineageos.aperture.auto_generated_rro_vendor__)"
    return 0
  else
    rm -f "${tmp_apk}"
    echo "WARNING: Failed installing W737ApertureOverlay.apk into Waydroid" >&2
    return 1
  fi
}

if [[ "${APERTURE_ONLY}" == "true" ]]; then
  for _i in $(seq 1 30); do
    if waydroid status 2>/dev/null | grep -qi "RUNNING"; then
      if waydroid shell -- sh -c '[ "$(getprop sys.boot_completed | tr -d "\r\n")" = "1" ] && [ "$(cmd user is-user-unlocked 0 2>/dev/null | tr -d "\r\n")" = "true" ]' >/dev/null 2>&1; then
        break
      fi
    fi
    sleep 2
  done
  install_aperture_aux_overlay
  waydroid shell -- pm path org.lineageos.aperture.auto_generated_rro_vendor__ || exit 1
  exit 0
fi

BUILD_DIR="/tmp/w737_camfix_build"
OVERLAY_VENDOR="/var/lib/waydroid/overlay/vendor"
OUT_CAMFIX_32="${OVERLAY_VENDOR}/lib/libw737_camfix.so"
OUT_CAM34="${OVERLAY_VENDOR}/lib/camera.device@3.4-external-impl.so"
OUT_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.camera.provider@2.7-external-service.rc"
OUT_FIX_32="${OVERLAY_VENDOR}/lib/libminigbm_gralloc_w737_fix.so"
OUT_FIX_64="${OVERLAY_VENDOR}/lib64/libminigbm_gralloc_w737_fix.so"
OUT_MAP_32="${OVERLAY_VENDOR}/lib/hw/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so"
OUT_MAP_64="${OVERLAY_VENDOR}/lib64/hw/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so"
OUT_ALLOC_64="${OVERLAY_VENDOR}/bin/hw/android.hardware.graphics.allocator@4.0-service.minigbm_gbm_mesa"

trap 'rm -rf "${BUILD_DIR}"' EXIT
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}/lib" "${BUILD_DIR}/lib64"

echo "=== [1/4] Installing clang/lld & extracting 32/64-bit Android libs ==="
if ! command -v clang >/dev/null 2>&1 || ! command -v ld.lld >/dev/null 2>&1 || ! command -v readelf >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends clang lld binutils
fi

if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  echo "ERROR: Waydroid container is not RUNNING. Start Waydroid first so APEX/vendor libs can be extracted." >&2
  exit 1
fi

extract_abi() {
  local abi="$1"
  local ld="$2"
  local arch_tag="$3"
  local dir="${BUILD_DIR}/${ld}"

  waydroid shell -- sh -c "cat /apex/com.android.runtime/${ld}/bionic/libc.so 2>/dev/null || cat /system/${ld}/libc.so" > "${dir}/libc.so"
  waydroid shell -- sh -c "cat /apex/com.android.runtime/${ld}/bionic/libdl.so 2>/dev/null || cat /system/${ld}/libdl.so" > "${dir}/libdl.so"
  waydroid shell -- sh -c "cat /system/${ld}/liblog.so 2>/dev/null || cat /apex/com.android.vndk.v33/${ld}/liblog.so 2>/dev/null || cat /vendor/${ld}/liblog.so" > "${dir}/liblog.so"
  waydroid shell -- cat "/vendor/${ld}/libminigbm_gralloc_gbm_mesa.so" > "${dir}/libminigbm_gralloc_gbm_mesa.so"
  waydroid shell -- cat "/vendor/${ld}/hw/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so" > "${dir}/mapper4.orig.so"

  for f in libc.so libdl.so liblog.so libminigbm_gralloc_gbm_mesa.so mapper4.orig.so; do
    if [[ ! -s "${dir}/${f}" ]] || ! file "${dir}/${f}" | grep -q "${arch_tag}"; then
      echo "ERROR: Extracted ${abi} ${dir}/${f} is not a valid ${arch_tag} ELF." >&2
      exit 1
    fi
  done
  echo "Extracted ${abi} libs cleanly (${dir})"
}

extract_abi "32-bit" "lib" "ELF 32-bit"
extract_abi "64-bit" "lib64" "ELF 64-bit"

waydroid shell -- cat /vendor/lib/camera.device@3.4-external-impl.so > "${BUILD_DIR}/lib/cam34.orig.so"
if [[ ! -s "${BUILD_DIR}/lib/cam34.orig.so" ]] || ! file "${BUILD_DIR}/lib/cam34.orig.so" | grep -q "ELF 32-bit"; then
  echo "ERROR: Extracted ${BUILD_DIR}/lib/cam34.orig.so is not a valid ELF 32-bit binary." >&2
  exit 1
fi
echo "Extracted 32-bit camera.device@3.4-external-impl.so cleanly (${BUILD_DIR}/lib/cam34.orig.so)"

waydroid shell -- cat /vendor/bin/hw/android.hardware.graphics.allocator@4.0-service.minigbm_gbm_mesa > "${BUILD_DIR}/lib64/alloc4.orig"
if [[ ! -s "${BUILD_DIR}/lib64/alloc4.orig" ]] || ! file "${BUILD_DIR}/lib64/alloc4.orig" | grep -q "ELF 64-bit"; then
  echo "ERROR: Extracted ${BUILD_DIR}/lib64/alloc4.orig is not a valid ELF 64-bit binary." >&2
  exit 1
fi
echo "Extracted 64-bit allocator@4.0 binary cleanly (${BUILD_DIR}/lib64/alloc4.orig)"

echo "=== [2/4] Compiling 32/64-bit minigbm dmabuf shim & patching mapper@4.0 DT_NEEDED ==="
cat << 'MINIGBMFIXC' > "${BUILD_DIR}/w737_minigbm_fix.c"
typedef __UINT8_TYPE__ u8;
typedef __UINT32_TYPE__ u32;
typedef __UINT64_TYPE__ u64;
typedef __UINTPTR_TYPE__ uptr;
typedef __SIZE_TYPE__ usize;

#ifdef __LP64__
#define BIONIC_RTLD_NEXT ((void *)(__UINTPTR_TYPE__)-1L)
#else
#define BIONIC_RTLD_NEXT ((void *)0xfffffffeU)
#endif
#define BIONIC_RTLD_LAZY 0x00001
#define BIONIC_RTLD_NOLOAD 0x00004

#define DMA_BUF_IOCTL_SYNC 0x40086200U
#define DMA_BUF_SYNC_START_RW 3ULL
#define DMA_BUF_SYNC_END_RW 7ULL
#define DMA_BUF_SYNC_START_R 1ULL
#define DMA_BUF_SYNC_END_R 5ULL
#define MAX_DMABUF_MAPS 32

void *dlopen(const char *filename, int flag);
void *dlsym(void *handle, const char *symbol);
int __android_log_print(int prio, const char *tag, const char *fmt, ...);
long lseek(int fd, long offset, int whence);
void *mmap(void *addr, usize length, int prot, int flags, int fd, long offset);
int munmap(void *addr, usize length);
int ioctl(int fd, int request, ...);

typedef struct {
    int version;
    int numFds;
    int numInts;
    int data[1];
} native_handle_t;

typedef struct {
    u64 flags;
} dma_buf_sync_t;

typedef struct {
    const void *handle;
    void *ptr;
    usize size;
    int fd;
    int ro;
    int used;
} dmabuf_map_t;

typedef int (*fn_cros_lock)(
    void *self, const native_handle_t *handle, int acquire_fence,
    int close_acquire_fence, const void *rect, unsigned int map_flags, u8 **addr);

typedef int (*fn_cros_unlock)(
    void *self, const native_handle_t *handle, int *release_fence);

typedef int (*fn_cros_is_supported)(void *self, const void *desc);
typedef int (*fn_cros_allocate)(void *self, const void *desc, native_handle_t **out_handle);

static dmabuf_map_t g_maps[MAX_DMABUF_MAPS];
static volatile int g_map_lock = 0;

static void map_lock(void) {
    while (__sync_lock_test_and_set(&g_map_lock, 1)) {}
}

static void map_unlock(void) {
    __sync_lock_release(&g_map_lock);
}

static void record_map(const void *handle, void *ptr, usize size, int fd, int ro) {
    int free_idx = -1;
    map_lock();
    for (int i = 0; i < MAX_DMABUF_MAPS; i++) {
        if (g_maps[i].used && g_maps[i].handle == handle) {
            g_maps[i].ptr = ptr;
            g_maps[i].size = size;
            g_maps[i].fd = fd;
            g_maps[i].ro = ro;
            map_unlock();
            return;
        }
        if (!g_maps[i].used && free_idx < 0) {
            free_idx = i;
        }
    }
    if (free_idx >= 0) {
        g_maps[free_idx].handle = handle;
        g_maps[free_idx].ptr = ptr;
        g_maps[free_idx].size = size;
        g_maps[free_idx].fd = fd;
        g_maps[free_idx].ro = ro;
        g_maps[free_idx].used = 1;
    }
    map_unlock();
}

static int take_map(const void *handle, void **out_ptr, usize *out_size, int *out_fd, int *out_ro) {
    int found = 0;
    map_lock();
    for (int i = 0; i < MAX_DMABUF_MAPS; i++) {
        if (g_maps[i].used && g_maps[i].handle == handle) {
            *out_ptr = g_maps[i].ptr;
            *out_size = g_maps[i].size;
            *out_fd = g_maps[i].fd;
            *out_ro = g_maps[i].ro;
            g_maps[i].used = 0;
            g_maps[i].handle = 0;
            g_maps[i].ptr = 0;
            found = 1;
            break;
        }
    }
    map_unlock();
    return found;
}

static void *resolve_minigbm_sym(const char *sym, void *self_fn) {
    static void *h = 0;
    void *p = 0;

    if (!h) {
        h = dlopen("libminigbm_gralloc_gbm_mesa.so", BIONIC_RTLD_LAZY | BIONIC_RTLD_NOLOAD);
        if (!h) {
            h = dlopen("libminigbm_gralloc_gbm_mesa.so", BIONIC_RTLD_LAZY);
        }
    }
    if (h) {
        p = dlsym(h, sym);
        if (p && p != self_fn) {
            return p;
        }
    }
    p = dlsym(BIONIC_RTLD_NEXT, sym);
    if (p && p != self_fn) {
        return p;
    }
    return 0;
}

int _ZN19cros_gralloc_driver4lockEPK13native_handleibPK9rectanglejPPh(
    void *self, const native_handle_t *handle, int acquire_fence,
    int close_acquire_fence, const void *rect, unsigned int map_flags, u8 **addr) {
    static fn_cros_lock real_fn = 0;
    static int log_fb = 0;
    static int log_fail = 0;

    if (!real_fn) {
        real_fn = (fn_cros_lock)resolve_minigbm_sym(
            "_ZN19cros_gralloc_driver4lockEPK13native_handleibPK9rectanglejPPh",
            (void *)_ZN19cros_gralloc_driver4lockEPK13native_handleibPK9rectanglejPPh);
    }

    int ret = real_fn ? real_fn(self, handle, acquire_fence, close_acquire_fence, rect, map_flags, addr) : -1;
    if (ret == 0) {
        return 0;
    }

    int fd = (handle && handle->numFds >= 1) ? handle->data[0] : -1;
    long sz = -1;
    if (fd >= 0 && addr) {
        sz = lseek(fd, 0, 2);
        if (sz > 0) {
            int ro = 0;
            void *p = mmap(0, (usize)sz, 3, 1, fd, 0);
            if (p == (void *)(-1)) {
                p = mmap(0, (usize)sz, 1, 1, fd, 0);
                ro = 1;
            }
            if (p != (void *)(-1)) {
                dma_buf_sync_t sync_start;
                sync_start.flags = ro ? DMA_BUF_SYNC_START_R : DMA_BUF_SYNC_START_RW;
                ioctl(fd, (int)DMA_BUF_IOCTL_SYNC, &sync_start);
                record_map(handle, p, (usize)sz, fd, ro);
                u32 num_planes = 0;
                u32 off1 = 0;
                if (handle->numFds >= 1 && handle->numFds <= 5 &&
                    (handle->numFds + handle->numInts) >= 31) {
                    const u32 *hwords = (const u32 *)(const void *)handle;
                    u32 magic = hwords[29];
                    u32 np = 0;
                    if ((handle->numFds + handle->numInts) >= 35 && hwords[34] >= 1 && hwords[34] <= 4) {
                        np = hwords[34];
                    } else if (hwords[33] >= 1 && hwords[33] <= 4) {
                        np = hwords[33];
                    }
                    if (magic == 0xabcddcbaU && np >= 1 && np <= 4) {
                        num_planes = np;
                        for (u32 pi = 0; pi < np; pi++) {
                            u32 poff = hwords[12 + pi];
                            addr[pi] = ((usize)poff < (usize)sz) ? ((u8 *)p + poff) : (u8 *)p;
                        }
                        if (np > 1) {
                            off1 = hwords[13];
                        }
                    }
                }
                if (num_planes == 0) {
                    addr[0] = (u8 *)p;
                }
                if (log_fb < 5) {
                    log_fb++;
                    __android_log_print(
                        4, "W737MinigbmFix",
                        "dmabuf lock fallback #%d handle=%p fd=%d sz=%u ro=%d ptr=%p planes=%u off1=%u (real_ret=%d)",
                        log_fb, (const void *)handle, fd, (unsigned int)sz, ro, p,
                        (unsigned int)num_planes, (unsigned int)off1, ret);
                }
                return 0;
            }
        }
    }
    if (log_fail < 5) {
        log_fail++;
        __android_log_print(
            6, "W737MinigbmFix",
            "dmabuf lock fallback failed real_ret=%d handle=%p numFds=%d fd=%d sz=%ld",
            ret, (const void *)handle, handle ? handle->numFds : -1, fd, sz);
    }
    return ret;
}

int _ZN19cros_gralloc_driver6unlockEPK13native_handlePi(
    void *self, const native_handle_t *handle, int *release_fence) {
    static fn_cros_unlock real_fn = 0;
    void *ptr = 0;
    usize sz = 0;
    int fd = -1;
    int ro = 0;

    if (handle && take_map(handle, &ptr, &sz, &fd, &ro)) {
        dma_buf_sync_t sync_end;
        sync_end.flags = ro ? DMA_BUF_SYNC_END_R : DMA_BUF_SYNC_END_RW;
        ioctl(fd, (int)DMA_BUF_IOCTL_SYNC, &sync_end);
        munmap(ptr, sz);
        if (release_fence) {
            *release_fence = -1;
        }
        return 0;
    }

    if (!real_fn) {
        real_fn = (fn_cros_unlock)resolve_minigbm_sym(
            "_ZN19cros_gralloc_driver6unlockEPK13native_handlePi",
            (void *)_ZN19cros_gralloc_driver6unlockEPK13native_handlePi);
    }
    if (!real_fn) {
        return -1;
    }
    return real_fn(self, handle, release_fence);
}

static int w737_is_cam_rgba_desc(const void *desc) {
    if (!desc) {
        return 0;
    }
    const u8 *b = (const u8 *)desc;
    u32 droid_fmt = *(const u32 *)(const void *)(b + 8);
    u32 drm_fmt = *(const u32 *)(const void *)(b + 16);
    u64 use_flags = *(const u64 *)(const void *)(b + 24);
    if ((droid_fmt == 1U || droid_fmt == 2U) &&
        (drm_fmt == 0x34324241U || drm_fmt == 0x34324258U) &&
        ((use_flags & 0xc0ULL) != 0ULL)) {
        return 1;
    }
    return 0;
}

int _ZN19cros_gralloc_driver12is_supportedEPK30cros_gralloc_buffer_descriptor(
    void *self, const void *desc) {
    static fn_cros_is_supported real_fn = 0;
    if (!real_fn) {
        real_fn = (fn_cros_is_supported)resolve_minigbm_sym(
            "_ZN19cros_gralloc_driver12is_supportedEPK30cros_gralloc_buffer_descriptor",
            (void *)_ZN19cros_gralloc_driver12is_supportedEPK30cros_gralloc_buffer_descriptor);
    }
    if (!real_fn) {
        return 0;
    }
    int ret = real_fn(self, desc);
    if (!ret && w737_is_cam_rgba_desc(desc)) {
        u64 *flags_ptr = (u64 *)(void *)((u8 *)(uptr)desc + 24);
        u64 orig_flags = *flags_ptr;
        *flags_ptr = orig_flags & ~0xc0ULL;
        ret = real_fn(self, desc);
        *flags_ptr = orig_flags;
    }
    return ret;
}

int _ZN19cros_gralloc_driver8allocateEPK30cros_gralloc_buffer_descriptorPP13native_handle(
    void *self, const void *desc, native_handle_t **out_handle) {
    static fn_cros_allocate real_fn = 0;
    static int log_cnt = 0;
    if (!real_fn) {
        real_fn = (fn_cros_allocate)resolve_minigbm_sym(
            "_ZN19cros_gralloc_driver8allocateEPK30cros_gralloc_buffer_descriptorPP13native_handle",
            (void *)_ZN19cros_gralloc_driver8allocateEPK30cros_gralloc_buffer_descriptorPP13native_handle);
    }
    if (!real_fn) {
        return -1;
    }
    int ret = real_fn(self, desc, out_handle);
    if (ret != 0 && w737_is_cam_rgba_desc(desc)) {
        u64 *flags_ptr = (u64 *)(void *)((u8 *)(uptr)desc + 24);
        u64 orig_flags = *flags_ptr;
        *flags_ptr = orig_flags & ~0xc0ULL;
        ret = real_fn(self, desc, out_handle);
        *flags_ptr = orig_flags;
        if (log_cnt < 4) {
            log_cnt++;
            __android_log_print(
                4, "W737MinigbmFix",
                "allocate RGBA_8888 camera retry #%d ret=%d",
                log_cnt, ret);
        }
    }
    return ret;
}
MINIGBMFIXC

build_minigbm_shim() {
  local target="$1"
  local ld="$2"
  local arch_tag="$3"
  local dir="${BUILD_DIR}/${ld}"
  local out_so="${dir}/libminigbm_gralloc_w737_fix.so"

  clang --target="${target}" -fuse-ld=lld -shared -fPIC -O2 -nostdlib \
    -Wall -Wextra -Wl,-soname,libminigbm_gralloc_w737_fix.so \
    -o "${out_so}" \
    "${BUILD_DIR}/w737_minigbm_fix.c" \
    "${dir}/libminigbm_gralloc_gbm_mesa.so" \
    "${dir}/libc.so" \
    "${dir}/libdl.so" \
    "${dir}/liblog.so"

  local f_out
  f_out="$(file "${out_so}")"
  echo "Built (${ld}): ${f_out}"
  if ! grep -q "${arch_tag}" <<< "${f_out}"; then
    echo "ERROR: Unexpected ELF architecture for ${out_so}" >&2
    exit 1
  fi

  local needed_out
  needed_out="$(readelf -d "${out_so}" | grep NEEDED || true)"
  echo "${needed_out}"
  for req in libminigbm_gralloc_gbm_mesa.so libc.so libdl.so liblog.so; do
    if ! grep -q "${req}" <<< "${needed_out}"; then
      echo "ERROR: Missing DT_NEEDED ${req} in ${out_so}" >&2
      exit 1
    fi
  done
  if grep -qE "libc\.so\.6|/tmp/" <<< "${needed_out}"; then
    echo "ERROR: Host glibc or /tmp path leaked into DT_NEEDED of ${out_so}" >&2
    exit 1
  fi

  local syms_out
  syms_out="$(readelf -Ws "${out_so}")"
  for sym in \
    _ZN19cros_gralloc_driver4lockEPK13native_handleibPK9rectanglejPPh \
    _ZN19cros_gralloc_driver6unlockEPK13native_handlePi \
    _ZN19cros_gralloc_driver12is_supportedEPK30cros_gralloc_buffer_descriptor \
    _ZN19cros_gralloc_driver8allocateEPK30cros_gralloc_buffer_descriptorPP13native_handle; do
    if ! grep -qw "${sym}" <<< "${syms_out}"; then
      echo "ERROR: Exported symbol missing in ${out_so}: ${sym}" >&2
      exit 1
    fi
  done
}

build_minigbm_shim "armv7a-linux-androideabi33" "lib" "ELF 32-bit"
build_minigbm_shim "aarch64-linux-android33" "lib64" "ELF 64-bit"

python3 - "${BUILD_DIR}" << 'PATCHMAPPER'
from pathlib import Path
import sys

build_dir = Path(sys.argv[1])
old = b"libminigbm_gralloc_gbm_mesa.so\x00"
new = b"libminigbm_gralloc_w737_fix.so\x00"
assert len(old) == len(new) == 31

targets = [
    (build_dir / "lib" / "mapper4.orig.so", build_dir / "lib" / "android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so"),
    (build_dir / "lib64" / "mapper4.orig.so", build_dir / "lib64" / "android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so"),
    (build_dir / "lib64" / "alloc4.orig", build_dir / "lib64" / "android.hardware.graphics.allocator@4.0-service.minigbm_gbm_mesa"),
]
for src, dst in targets:
    data = src.read_bytes()
    if data.count(old) == 1:
        patched = data.replace(old, new, 1)
        assert len(patched) == len(data)
        dst.write_bytes(patched)
        print(f"Patched DT_NEEDED in {dst} cleanly (31-byte exact swap)")
    elif data.count(new) == 1:
        dst.write_bytes(data)
        print(f"Preserved already-patched DT_NEEDED in {dst}")
    else:
        raise AssertionError(f"{src}: expected 1 occurrence of {old!r} or {new!r}")
PATCHMAPPER

for ld in lib lib64; do
  if ! readelf -d "${BUILD_DIR}/${ld}/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so" | grep NEEDED | grep -q "libminigbm_gralloc_w737_fix.so"; then
    echo "ERROR: mapper@4.0 (${ld}) missing libminigbm_gralloc_w737_fix.so in DT_NEEDED" >&2
    exit 1
  fi
done
if ! readelf -d "${BUILD_DIR}/lib64/android.hardware.graphics.allocator@4.0-service.minigbm_gbm_mesa" | grep NEEDED | grep -q "libminigbm_gralloc_w737_fix.so"; then
  echo "ERROR: allocator@4.0 missing libminigbm_gralloc_w737_fix.so in DT_NEEDED" >&2
  exit 1
fi

python3 - "${BUILD_DIR}" << 'PATCHCAM34'
from pathlib import Path
import sys

build_dir = Path(sys.argv[1])
src = build_dir / "lib" / "cam34.orig.so"
dst = build_dir / "lib" / "camera.device@3.4-external-impl.so"

mid = bytes.fromhex("41 f8 1c 0c 31 68 da f8 00 00 39 44 38 44")
ldr_r6 = bytes.fromhex("51 f8 1c 6c")
mov_r6 = bytes.fromhex("4f f0 23 06")

head_yv12  = bytes.fromhex("4f f0 23 00 39 44 58 bf 45 f2 59 60 58 bf c3 f2 31 20")
head_ycbcr = bytes.fromhex("4f f0 23 00 39 44 00 bf 00 bf 00 bf 00 bf 00 bf 00 bf")
head_rgba  = bytes.fromhex("4f f0 23 00 39 44 58 bf 4f f0 01 00 00 bf 00 bf 00 bf")

p_orig   = head_yv12  + mid + ldr_r6
p_ycbcr  = head_ycbcr + mid + ldr_r6
p_rgba1  = head_rgba  + mid + ldr_r6
p_target = head_rgba  + mid + mov_r6
assert len(p_orig) == len(p_ycbcr) == len(p_rgba1) == len(p_target) == 36

a16_mid    = bytes.fromhex("48 60 10 68 d9 f8 00 10 58 44 59 44")
a16_orig   = bytes.fromhex("4f f0 23 00 5c bf 45 f2 59 60 c3 f2 31 20") + a16_mid + bytes.fromhex("45 68")
a16_target = bytes.fromhex("4f f0 23 00 58 bf 4f f0 01 00 00 bf 00 bf") + a16_mid + bytes.fromhex("23 25")
assert len(a16_orig) == len(a16_target) == 28

data = src.read_bytes()
orig_cnt = data.count(p_orig)
ycbcr_cnt = data.count(p_ycbcr)
rgba1_cnt = data.count(p_rgba1)
target_cnt = data.count(p_target)
a16_orig_cnt = data.count(a16_orig)
a16_target_cnt = data.count(a16_target)
if orig_cnt == 1:
    patched = data.replace(p_orig, p_target, 1)
    assert len(patched) == len(data)
    dst.write_bytes(patched)
    print(f"Patched configureStreams YV12 -> RGBA_8888 (mStreamMap YCBCR_420_888) in {dst} cleanly")
elif ycbcr_cnt == 1:
    patched = data.replace(p_ycbcr, p_target, 1)
    assert len(patched) == len(data)
    dst.write_bytes(patched)
    print(f"Patched configureStreams YCBCR_420_888 -> RGBA_8888 (mStreamMap YCBCR_420_888) in {dst} cleanly")
elif rgba1_cnt == 1:
    patched = data.replace(p_rgba1, p_target, 1)
    assert len(patched) == len(data)
    dst.write_bytes(patched)
    print(f"Upgraded configureStreams RGBA_8888 (mStreamMap YCBCR_420_888) in {dst} cleanly")
elif target_cnt == 1:
    dst.write_bytes(data)
    print(f"Preserved already-patched configureStreams RGBA_8888 (mStreamMap YCBCR_420_888) in {dst}")
elif a16_orig_cnt == 1:
    patched = data.replace(a16_orig, a16_target, 1)
    assert len(patched) == len(data)
    dst.write_bytes(patched)
    print(f"Patched A16 configureStreams YV12 -> RGBA_8888 (mStreamMap YCBCR_420_888) in {dst} cleanly")
elif a16_target_cnt == 1:
    dst.write_bytes(data)
    print(f"Preserved already-patched A16 configureStreams RGBA_8888 (mStreamMap YCBCR_420_888) in {dst}")
else:
    raise AssertionError(
        f"{src}: expected 1 match (orig_cnt={orig_cnt}, ycbcr_cnt={ycbcr_cnt}, rgba1_cnt={rgba1_cnt}, target_cnt={target_cnt}, a16_orig_cnt={a16_orig_cnt}, a16_target_cnt={a16_target_cnt})"
    )
PATCHCAM34

echo "Compiling streamlined 32-bit libw737_camfix.so (libyuv safety hooks)..."
cat << 'CAMFIXC' > "${BUILD_DIR}/w737_camfix.c"
typedef __UINT8_TYPE__ u8;
typedef __UINT32_TYPE__ u32;
typedef __UINT64_TYPE__ u64;
typedef __UINTPTR_TYPE__ uptr;
typedef __SIZE_TYPE__ usize;

#define BIONIC_RTLD_NEXT ((void *)0xfffffffeU)
#define BIONIC_RTLD_LAZY 0x00001
#define BIONIC_RTLD_NOLOAD 0x00004
#define W737_RGBA_MAGIC_CSTRIDE 0x57375247U
#define O_CREAT_BIONIC 00000100
#define O_TMPFILE_BIONIC 020000000
#define ANDROID_LENS_FACING 0x00080005U
#define ANDROID_LENS_FACING_FRONT 0U
#define ANDROID_LENS_FACING_BACK 1U
#define ANDROID_LENS_FACING_EXTERNAL 2U

void *dlopen(const char *filename, int flag);
void *dlsym(void *handle, const char *symbol);
int __android_log_print(int prio, const char *tag, const char *fmt, ...);

typedef int (*fn_open)(const char *pathname, int flags, ...);
typedef int (*fn_openat)(int dirfd, const char *pathname, int flags, ...);
typedef int (*fn_open2)(const char *pathname, int flags);
typedef int (*fn_add_meta)(void *dst, u32 tag, const void *data, usize data_count);
typedef int (*fn_update_meta)(void *dst, usize index, const void *data, usize data_count, void *updated_entry);
typedef int (*fn_get_meta)(void *src, usize index, void *entry);

typedef struct {
    usize index;
    u32 tag;
    u8 pad[56];
} W737MetaEntry;

typedef struct {
    int version;
    int numFds;
    int numInts;
    int data[1];
} w737_native_handle_t;

typedef struct {
    void *y;
    void *cb;
    void *cr;
    u32 yStride;
    u32 cStride;
    u32 chromaStep;
} W737YCbCrLayout;

typedef struct {
    void *y;
    void *cb;
    void *cr;
    usize ystride;
    usize cstride;
    usize chroma_step;
    u32 reserved[8];
} W737AndroidYCbCr;

static void *resolve_cam_sym(const char *lib_name, const char *sym, void *self_fn) {
    void *p = dlsym(BIONIC_RTLD_NEXT, sym);
    if (p && p != self_fn) {
        return p;
    }
    if (lib_name) {
        void *h = dlopen(lib_name, BIONIC_RTLD_LAZY | BIONIC_RTLD_NOLOAD);
        if (!h) {
            h = dlopen(lib_name, BIONIC_RTLD_LAZY);
        }
        if (h) {
            p = dlsym(h, sym);
            if (p && p != self_fn) {
                return p;
            }
        }
    }
    return 0;
}

static volatile int g_last_video_id = -1;

static int w737_match_video_id(const char *path) {
    static const char prefix[] = "/dev/video";
    int i;
    if (!path) {
        return -1;
    }
    for (i = 0; i < 10; i++) {
        if (path[i] != prefix[i]) {
            return -1;
        }
    }
    if (path[10] == '2' && path[11] == '0' && path[12] == '\0') {
        return 20;
    }
    if (path[10] == '2' && path[11] == '1' && path[12] == '\0') {
        return 21;
    }
    return -1;
}

static void w737_record_video_path(const char *path) {
    int vid = w737_match_video_id(path);
    if (vid == 20 || vid == 21) {
        g_last_video_id = vid;
    }
}

static int w737_override_facing(const void *data, usize data_count, u8 *out_facing) {
    if (!data || data_count != 1 || *(const u8 *)data != ANDROID_LENS_FACING_EXTERNAL) {
        return 0;
    }
    int vid = g_last_video_id;
    if (vid == 20) {
        *out_facing = ANDROID_LENS_FACING_BACK;
        return 1;
    }
    if (vid == 21) {
        *out_facing = ANDROID_LENS_FACING_FRONT;
        return 1;
    }
    return 0;
}

int open(const char *pathname, int flags, ...) {
    static fn_open real_fn = 0;
    if (!real_fn) {
        real_fn = (fn_open)dlsym(BIONIC_RTLD_NEXT, "open");
    }
    if (!real_fn) {
        return -1;
    }
    w737_record_video_path(pathname);
    if ((flags & O_CREAT_BIONIC) || (flags & O_TMPFILE_BIONIC) == O_TMPFILE_BIONIC) {
        __builtin_va_list ap;
        __builtin_va_start(ap, flags);
        unsigned int mode = __builtin_va_arg(ap, unsigned int);
        __builtin_va_end(ap);
        return real_fn(pathname, flags, mode);
    }
    return real_fn(pathname, flags);
}

int openat(int dirfd, const char *pathname, int flags, ...) {
    static fn_openat real_fn = 0;
    if (!real_fn) {
        real_fn = (fn_openat)dlsym(BIONIC_RTLD_NEXT, "openat");
    }
    if (!real_fn) {
        return -1;
    }
    w737_record_video_path(pathname);
    if ((flags & O_CREAT_BIONIC) || (flags & O_TMPFILE_BIONIC) == O_TMPFILE_BIONIC) {
        __builtin_va_list ap;
        __builtin_va_start(ap, flags);
        unsigned int mode = __builtin_va_arg(ap, unsigned int);
        __builtin_va_end(ap);
        return real_fn(dirfd, pathname, flags, mode);
    }
    return real_fn(dirfd, pathname, flags);
}

int __open_2(const char *pathname, int flags) {
    static fn_open2 real_fn = 0;
    if (!real_fn) {
        real_fn = (fn_open2)dlsym(BIONIC_RTLD_NEXT, "__open_2");
    }
    if (!real_fn) {
        return -1;
    }
    w737_record_video_path(pathname);
    return real_fn(pathname, flags);
}

int add_camera_metadata_entry(void *dst, u32 tag, const void *data, usize data_count) {
    static fn_add_meta real_fn = 0;
    static int log_cnt = 0;
    if (!real_fn) {
        real_fn = (fn_add_meta)dlsym(BIONIC_RTLD_NEXT, "add_camera_metadata_entry");
    }
    if (!real_fn) {
        return -1;
    }
    u8 facing = 0;
    if (tag == ANDROID_LENS_FACING && w737_override_facing(data, data_count, &facing)) {
        if (log_cnt < 6) {
            log_cnt++;
            __android_log_print(
                4, "W737CamFix",
                "add_camera_metadata_entry LENS_FACING external -> %u for /dev/video%d",
                (unsigned int)facing, g_last_video_id);
        }
        return real_fn(dst, tag, &facing, 1);
    }
    return real_fn(dst, tag, data, data_count);
}

int update_camera_metadata_entry(
    void *dst, usize index, const void *data, usize data_count, void *updated_entry) {
    static fn_update_meta real_fn = 0;
    static fn_get_meta real_get = 0;
    static int log_cnt = 0;
    if (!real_fn) {
        real_fn = (fn_update_meta)dlsym(BIONIC_RTLD_NEXT, "update_camera_metadata_entry");
    }
    if (!real_get) {
        real_get = (fn_get_meta)dlsym(BIONIC_RTLD_NEXT, "get_camera_metadata_entry");
    }
    if (!real_fn) {
        return -1;
    }
    u8 facing = 0;
    if (real_get && dst) {
        W737MetaEntry entry;
        entry.index = 0;
        entry.tag = 0;
        if (real_get(dst, index, &entry) == 0 &&
            entry.tag == ANDROID_LENS_FACING &&
            w737_override_facing(data, data_count, &facing)) {
            if (log_cnt < 6) {
                log_cnt++;
                __android_log_print(
                    4, "W737CamFix",
                    "update_camera_metadata_entry LENS_FACING external -> %u for /dev/video%d",
                    (unsigned int)facing, g_last_video_id);
            }
            return real_fn(dst, index, &facing, 1, updated_entry);
        }
    }
    return real_fn(dst, index, data, data_count, updated_entry);
}

typedef int (*fn_I420Copy)(
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_y, int dst_stride_y,
    u8 *dst_u, int dst_stride_u,
    u8 *dst_v, int dst_stride_v,
    int width, int height);

typedef int (*fn_I420ToNV)(
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_y, int dst_stride_y,
    u8 *dst_uv, int dst_stride_uv,
    int width, int height);

static int ptr_sane(const u8 *p, const u8 *base, usize min_off, usize max_span) {
    if (!p || !base) return 0;
    uptr pv = (uptr)p;
    uptr bv = (uptr)base;
    if (pv < bv + min_off) return 0;
    if ((pv - bv) >= max_span) return 0;
    return 1;
}

__attribute__((constructor))
static void w737_camfix_init(void) {
    __android_log_print(4, "W737CamFix", "W737CamFix loaded (32-bit ARM libyuv + dual lens-facing guard)");
}

int I420Copy(
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_y, int dst_stride_y,
    u8 *dst_u, int dst_stride_u,
    u8 *dst_v, int dst_stride_v,
    int width, int height) {
    static fn_I420Copy real_fn = 0;
    static int log_repairs = 0;
    static int log_pass = 0;

    if (!real_fn) {
        real_fn = (fn_I420Copy)dlsym(BIONIC_RTLD_NEXT, "I420Copy");
    }
    if (!real_fn) {
        __android_log_print(6, "W737CamFix", "I420Copy dlsym(RTLD_NEXT) failed");
        return -1;
    }

    int abs_h = height < 0 ? -height : height;
    if (dst_y && width > 0 && abs_h > 0 && dst_stride_y >= width) {
        usize y_size = (usize)dst_stride_y * (usize)abs_h;
        usize max_span = (y_size << 2) + (32U << 20);
        int half_w = (width + 1) >> 1;
        int half_h = (abs_h + 1) >> 1;
        int u_ok = ptr_sane(dst_u, dst_y, 1U, max_span) && (dst_stride_u >= half_w);
        int v_ok = ptr_sane(dst_v, dst_y, 1U, max_span) && (dst_stride_v >= half_w);

        if (!u_ok || !v_ok) {
            int c_stride = dst_stride_y >> 1;
            if (c_stride < half_w) {
                c_stride = (half_w + 15) & ~15;
            }
            usize c_size = (usize)c_stride * (usize)half_h;
            u8 *new_v = dst_y + y_size;
            u8 *new_u = new_v + c_size;

            if (log_repairs < 5) {
                log_repairs++;
                __android_log_print(
                    4, "W737CamFix",
                    "I420Copy repair #%d %dx%d y=%p(%d) orig u=%p(%d) v=%p(%d) -> yv12 u=%p v=%p cs=%d",
                    log_repairs, width, height,
                    (const void *)dst_y, dst_stride_y,
                    (const void *)dst_u, dst_stride_u,
                    (const void *)dst_v, dst_stride_v,
                    (const void *)new_u, (const void *)new_v, c_stride);
            }
            dst_u = new_u;
            dst_v = new_v;
            dst_stride_u = c_stride;
            dst_stride_v = c_stride;
        } else if (abs_h >= 64 && log_pass < 2) {
            log_pass++;
            __android_log_print(
                4, "W737CamFix",
                "I420Copy passthrough #%d %dx%d y=%p(%d) u=%p(%d) v=%p(%d)",
                log_pass, width, height,
                (const void *)dst_y, dst_stride_y,
                (const void *)dst_u, dst_stride_u,
                (const void *)dst_v, dst_stride_v);
        }
    }

    return real_fn(
        src_y, src_stride_y,
        src_u, src_stride_u,
        src_v, src_stride_v,
        dst_y, dst_stride_y,
        dst_u, dst_stride_u,
        dst_v, dst_stride_v,
        width, height);
}

static int call_nv_hook(
    const char *sym, fn_I420ToNV *cache, int *log_repairs,
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_y, int dst_stride_y,
    u8 *dst_uv, int dst_stride_uv,
    int width, int height) {
    if (!*cache) {
        *cache = (fn_I420ToNV)dlsym(BIONIC_RTLD_NEXT, sym);
    }
    if (!*cache) {
        __android_log_print(6, "W737CamFix", "%s dlsym(RTLD_NEXT) failed", sym);
        return -1;
    }

    int abs_h = height < 0 ? -height : height;
    if (dst_y && width > 0 && abs_h > 0 && dst_stride_y >= width) {
        usize y_size = (usize)dst_stride_y * (usize)abs_h;
        usize max_span = (y_size << 2) + (32U << 20);
        if (!ptr_sane(dst_uv, dst_y, 1U, max_span) || dst_stride_uv < width) {
            u8 *new_uv = dst_y + y_size;
            if (*log_repairs < 5) {
                (*log_repairs)++;
                __android_log_print(
                    4, "W737CamFix",
                    "%s repair #%d %dx%d y=%p(%d) orig uv=%p(%d) -> uv=%p(%d)",
                    sym, *log_repairs, width, height,
                    (const void *)dst_y, dst_stride_y,
                    (const void *)dst_uv, dst_stride_uv,
                    (const void *)new_uv, dst_stride_y);
            }
            dst_uv = new_uv;
            dst_stride_uv = dst_stride_y;
        }
    }

    return (*cache)(
        src_y, src_stride_y,
        src_u, src_stride_u,
        src_v, src_stride_v,
        dst_y, dst_stride_y,
        dst_uv, dst_stride_uv,
        width, height);
}

int I420ToNV21(
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_y, int dst_stride_y,
    u8 *dst_vu, int dst_stride_vu,
    int width, int height) {
    static fn_I420ToNV real_fn = 0;
    static int log_repairs = 0;
    return call_nv_hook(
        "I420ToNV21", &real_fn, &log_repairs,
        src_y, src_stride_y, src_u, src_stride_u, src_v, src_stride_v,
        dst_y, dst_stride_y, dst_vu, dst_stride_vu, width, height);
}

typedef int (*fn_I420ToABGR)(
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_abgr, int dst_stride_abgr,
    int width, int height);

typedef void *(*fn_importer_lock)(
    void *self, const void * const *buf_ref, u64 cpu_usage, const void *access_region);

typedef W737YCbCrLayout (*fn_importer_lock_ycbcr)(
    void *self, const void * const *buf_ref, u64 cpu_usage, const void *access_region);

typedef W737AndroidYCbCr (*fn_importer_lock_ycbcr_a16)(
    void *self, const void * const *buf_ref, u64 cpu_usage, const void *access_region);

W737YCbCrLayout _ZN7android8hardware6camera6common4V1_06helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS0_8graphics6mapper4V2_07IMapper4RectE(
    void *self, const void * const *buf_ref, u64 cpu_usage, const void *access_region) {
    static fn_importer_lock real_lock = 0;
    static fn_importer_lock_ycbcr real_lock_ycbcr = 0;
    static int log_rgba = 0;
    W737YCbCrLayout out;
    out.y = 0;
    out.cb = 0;
    out.cr = 0;
    out.yStride = 0;
    out.cStride = 0;
    out.chromaStep = 0;

    const w737_native_handle_t *h = (buf_ref && *buf_ref) ? (const w737_native_handle_t *)(*buf_ref) : 0;
    if (h && h->numFds >= 1 && h->numFds <= 5 && (h->numFds + h->numInts) >= 31) {
        const u32 *hw = (const u32 *)(const void *)h;
        u32 bstride = hw[8];
        u32 drm_fmt = hw[23];
        u32 magic = hw[29];
        u32 droid_fmt = hw[31];
        if (magic == 0xabcddcbaU &&
            (droid_fmt == 1U || droid_fmt == 2U) &&
            (drm_fmt == 0x34324241U || drm_fmt == 0x34324258U) &&
            bstride > 0U) {
            if (!real_lock) {
                real_lock = (fn_importer_lock)resolve_cam_sym(
                    "camera.device@3.4-external-impl.so",
                    "_ZN7android8hardware6camera6common4V1_06helper14HandleImporter4lockERPK13native_handleyRKNS0_8graphics6mapper4V2_07IMapper4RectE",
                    0);
            }
            if (real_lock) {
                void *rgba = real_lock(self, buf_ref, cpu_usage, access_region);
                if (rgba) {
                    if (log_rgba < 4) {
                        log_rgba++;
                        __android_log_print(
                            4, "W737CamFix",
                            "lockYCbCr RGBA_8888 #%d handle=%p fmt=%u drm=0x%x bstride=%u ptr=%p",
                            log_rgba, (const void *)h,
                            (unsigned int)droid_fmt, (unsigned int)drm_fmt,
                            (unsigned int)bstride, rgba);
                    }
                    out.y = rgba;
                    out.cb = (u8 *)rgba + 1;
                    out.cr = (u8 *)rgba + 2;
                    out.yStride = bstride;
                    out.cStride = W737_RGBA_MAGIC_CSTRIDE;
                    out.chromaStep = 2U;
                    return out;
                }
                if (log_rgba < 4) {
                    log_rgba++;
                    __android_log_print(
                        6, "W737CamFix",
                        "lockYCbCr RGBA_8888 real_lock returned NULL (fmt=%u bstride=%u)",
                        (unsigned int)droid_fmt, (unsigned int)bstride);
                }
            }
        }
    }

    if (!real_lock_ycbcr) {
        real_lock_ycbcr = (fn_importer_lock_ycbcr)resolve_cam_sym(
            "camera.device@3.4-external-impl.so",
            "_ZN7android8hardware6camera6common4V1_06helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS0_8graphics6mapper4V2_07IMapper4RectE",
            (void *)_ZN7android8hardware6camera6common4V1_06helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS0_8graphics6mapper4V2_07IMapper4RectE);
    }
    if (real_lock_ycbcr) {
        return real_lock_ycbcr(self, buf_ref, cpu_usage, access_region);
    }
    return out;
}

W737AndroidYCbCr _ZN7android8hardware6camera6common6helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS_4RectE(
    void *self, const void * const *buf_ref, u64 cpu_usage, const void *access_region) {
    static fn_importer_lock real_lock_a16 = 0;
    static fn_importer_lock_ycbcr_a16 real_lock_ycbcr_a16 = 0;
    static int log_rgba = 0;
    W737AndroidYCbCr out;
    out.y = 0;
    out.cb = 0;
    out.cr = 0;
    out.ystride = 0;
    out.cstride = 0;
    out.chroma_step = 0;
    for (int i = 0; i < 8; i++) {
        out.reserved[i] = 0U;
    }

    const w737_native_handle_t *h = (buf_ref && *buf_ref) ? (const w737_native_handle_t *)(*buf_ref) : 0;
    if (h && h->numFds >= 1 && h->numFds <= 5 && (h->numFds + h->numInts) >= 31) {
        const u32 *hw = (const u32 *)(const void *)h;
        u32 bstride = hw[8];
        u32 drm_fmt = hw[23];
        u32 magic = hw[29];
        u32 droid_fmt = hw[31];
        if (magic == 0xabcddcbaU &&
            (droid_fmt == 1U || droid_fmt == 2U) &&
            (drm_fmt == 0x34324241U || drm_fmt == 0x34324258U) &&
            bstride > 0U) {
            if (!real_lock_a16) {
                real_lock_a16 = (fn_importer_lock)resolve_cam_sym(
                    "camera.device@3.4-external-impl.so",
                    "_ZN7android8hardware6camera6common6helper14HandleImporter4lockERPK13native_handleyRKNS_4RectE",
                    0);
            }
            if (real_lock_a16) {
                void *rgba = real_lock_a16(self, buf_ref, cpu_usage, access_region);
                if (rgba) {
                    if (log_rgba < 4) {
                        log_rgba++;
                        __android_log_print(
                            4, "W737CamFix",
                            "lockYCbCr A16 RGBA_8888 #%d handle=%p fmt=%u drm=0x%x bstride=%u ptr=%p",
                            log_rgba, (const void *)h,
                            (unsigned int)droid_fmt, (unsigned int)drm_fmt,
                            (unsigned int)bstride, rgba);
                    }
                    out.y = rgba;
                    out.cb = (u8 *)rgba + 1;
                    out.cr = (u8 *)rgba + 2;
                    out.ystride = (usize)bstride;
                    out.cstride = (usize)W737_RGBA_MAGIC_CSTRIDE;
                    out.chroma_step = 2U;
                    return out;
                }
                if (log_rgba < 4) {
                    log_rgba++;
                    __android_log_print(
                        6, "W737CamFix",
                        "lockYCbCr A16 RGBA_8888 real_lock returned NULL (fmt=%u bstride=%u)",
                        (unsigned int)droid_fmt, (unsigned int)bstride);
                }
            }
        }
    }

    if (!real_lock_ycbcr_a16) {
        real_lock_ycbcr_a16 = (fn_importer_lock_ycbcr_a16)resolve_cam_sym(
            "camera.device@3.4-external-impl.so",
            "_ZN7android8hardware6camera6common6helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS_4RectE",
            (void *)_ZN7android8hardware6camera6common6helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS_4RectE);
    }
    if (real_lock_ycbcr_a16) {
        return real_lock_ycbcr_a16(self, buf_ref, cpu_usage, access_region);
    }
    return out;
}

int I420ToNV12(
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_y, int dst_stride_y,
    u8 *dst_uv, int dst_stride_uv,
    int width, int height) {
    static fn_I420ToNV real_fn = 0;
    static fn_I420ToABGR real_abgr = 0;
    static int log_repairs = 0;
    static int log_abgr = 0;
    if ((u32)dst_stride_uv == W737_RGBA_MAGIC_CSTRIDE && dst_y && dst_uv == dst_y + 1) {
        if (!real_abgr) {
            real_abgr = (fn_I420ToABGR)resolve_cam_sym("libyuv.so", "I420ToABGR", 0);
        }
        if (real_abgr) {
            if (log_abgr < 4) {
                log_abgr++;
                __android_log_print(
                    4, "W737CamFix",
                    "I420ToABGR RGBA_8888 #%d %dx%d dst=%p stride=%d",
                    log_abgr, width, height, (const void *)dst_y, dst_stride_y);
            }
            return real_abgr(
                src_y, src_stride_y, src_u, src_stride_u, src_v, src_stride_v,
                dst_y, dst_stride_y, width, height);
        }
    }
    return call_nv_hook(
        "I420ToNV12", &real_fn, &log_repairs,
        src_y, src_stride_y, src_u, src_stride_u, src_v, src_stride_v,
        dst_y, dst_stride_y, dst_uv, dst_stride_uv, width, height);
}
CAMFIXC

clang --target=armv7a-linux-androideabi33 -fuse-ld=lld -shared -fPIC -O2 -nostdlib \
  -Wall -Wextra -Wl,-soname,libw737_camfix.so \
  -o "${BUILD_DIR}/libw737_camfix.so" \
  "${BUILD_DIR}/w737_camfix.c" \
  "${BUILD_DIR}/lib/libdl.so" \
  "${BUILD_DIR}/lib/liblog.so"

FILE_OUT="$(file "${BUILD_DIR}/libw737_camfix.so")"
echo "Built: ${FILE_OUT}"
if ! grep -q "ELF 32-bit LSB shared object, ARM" <<< "${FILE_OUT}"; then
  echo "ERROR: Unexpected ELF format for libw737_camfix.so" >&2
  exit 1
fi

NEEDED_OUT="$(readelf -d "${BUILD_DIR}/libw737_camfix.so" | grep NEEDED || true)"
echo "${NEEDED_OUT}"
if ! grep -q "libdl.so" <<< "${NEEDED_OUT}" || ! grep -q "liblog.so" <<< "${NEEDED_OUT}"; then
  echo "ERROR: Missing libdl.so or liblog.so DT_NEEDED in libw737_camfix.so" >&2
  exit 1
fi
if grep -qE "libc\.so\.6|/tmp/" <<< "${NEEDED_OUT}"; then
  echo "ERROR: Host glibc or /tmp path leaked into DT_NEEDED of libw737_camfix.so" >&2
  exit 1
fi

SYMS_OUT="$(readelf -Ws "${BUILD_DIR}/libw737_camfix.so")"
for sym in \
  I420Copy I420ToNV21 I420ToNV12 open openat __open_2 add_camera_metadata_entry update_camera_metadata_entry \
  _ZN7android8hardware6camera6common4V1_06helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS0_8graphics6mapper4V2_07IMapper4RectE \
  _ZN7android8hardware6camera6common6helper14HandleImporter9lockYCbCrERPK13native_handleyRKNS_4RectE; do
  if ! grep -qw "${sym}" <<< "${SYMS_OUT}"; then
    echo "ERROR: Exported symbol missing in libw737_camfix.so: ${sym}" >&2
    exit 1
  fi
done
echo "Verified all 32/64-bit shims and patched mapper@4.0 libraries"

echo "=== [3/4] Installing all 8 overlay files into Waydroid /vendor overlay ==="
RW_VENDOR="/var/lib/waydroid/overlay_rw/vendor"
rm -f \
  "${RW_VENDOR}/lib/libminigbm_gralloc_w737_fix.so" \
  "${RW_VENDOR}/lib64/libminigbm_gralloc_w737_fix.so" \
  "${RW_VENDOR}/lib/hw/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so" \
  "${RW_VENDOR}/lib64/hw/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so" \
  "${RW_VENDOR}/bin/hw/android.hardware.graphics.allocator@4.0-service.minigbm_gbm_mesa" \
  "${RW_VENDOR}/lib/libw737_camfix.so" \
  "${RW_VENDOR}/lib/camera.device@3.4-external-impl.so" \
  "${RW_VENDOR}/etc/init/android.hardware.camera.provider@2.7-external-service.rc"
install -D -m 0644 "${BUILD_DIR}/lib/libminigbm_gralloc_w737_fix.so" "${OUT_FIX_32}"
install -D -m 0644 "${BUILD_DIR}/lib64/libminigbm_gralloc_w737_fix.so" "${OUT_FIX_64}"
install -D -m 0644 "${BUILD_DIR}/lib/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so" "${OUT_MAP_32}"
install -D -m 0644 "${BUILD_DIR}/lib64/android.hardware.graphics.mapper@4.0-impl.minigbm_gbm_mesa.so" "${OUT_MAP_64}"
install -D -m 0755 "${BUILD_DIR}/lib64/android.hardware.graphics.allocator@4.0-service.minigbm_gbm_mesa" "${OUT_ALLOC_64}"
install -D -m 0644 "${BUILD_DIR}/libw737_camfix.so" "${OUT_CAMFIX_32}"
install -D -m 0644 "${BUILD_DIR}/lib/camera.device@3.4-external-impl.so" "${OUT_CAM34}"

mkdir -p "$(dirname "${OUT_RC}")"
cat << 'RCFILE' > "${OUT_RC}"
service vendor.camera-provider-2-7-ext /vendor/bin/hw/android.hardware.camera.provider@2.7-external-service
    interface android.hardware.camera.provider@2.4::ICameraProvider external/0
    interface android.hardware.camera.provider@2.5::ICameraProvider external/0
    interface android.hardware.camera.provider@2.6::ICameraProvider external/0
    interface android.hardware.camera.provider@2.7::ICameraProvider external/0
    class hal
    user cameraserver
    group audio camera input drmrpc usb
    ioprio rt 4
    capabilities SYS_NICE
    task_profiles CameraServiceCapacity MaxPerformance
    setenv LD_PRELOAD /vendor/lib/libw737_camfix.so
RCFILE
chmod 0644 "${OUT_RC}"

if [[ -f /var/lib/waydroid/waydroid.cfg ]] && ! grep -qE '^\s*mount_overlays\s*=\s*True' /var/lib/waydroid/waydroid.cfg; then
  echo "WARNING: mount_overlays = True was not found in /var/lib/waydroid/waydroid.cfg; Waydroid will ignore overlay/vendor unless enabled." >&2
fi

echo "Installed overlay files:"
ls -la "${OUT_FIX_32}" "${OUT_FIX_64}" "${OUT_MAP_32}" "${OUT_MAP_64}" "${OUT_ALLOC_64}" "${OUT_CAMFIX_32}" "${OUT_CAM34}" "${OUT_RC}"

echo "=== [4/4] Next steps ==="
echo "1. Reboot to remount Waydroid vendor overlay: sudo reboot"
echo "2. After reboot, start /dev/video20 + HAL: sudo /usr/local/sbin/w737-camera-ctl start front --with-hal"
echo "3. Open Chrome (webcammictest.com) or Messenger and verify: sudo waydroid shell -- logcat -d | grep -iE 'W737MinigbmFix|W737CamFix|cr_VideoCapture' | tail -n 35"
echo "Rollback anytime: sudo rm -f '${OUT_FIX_32}' '${OUT_FIX_64}' '${OUT_MAP_32}' '${OUT_MAP_64}' '${OUT_ALLOC_64}' '${OUT_CAMFIX_32}' '${OUT_CAM34}' '${OUT_RC}' && sudo reboot"

if [[ "${RESTART_WAYDROID}" == "true" ]]; then
  echo "=== Restarting Waydroid container & Cage session to activate native camera overlays ==="
  waydroid session stop >/dev/null 2>&1 || true
  systemctl stop waydroid-container.service >/dev/null 2>&1 || true
  lxc-stop -P /var/lib/waydroid/lxc -n waydroid -k >/dev/null 2>&1 || true
  sleep 1
  systemctl start waydroid-container.service >/dev/null 2>&1 || true
  chvt 1 >/dev/null 2>&1 || true
  systemctl restart getty@tty1.service >/dev/null 2>&1 || true
  for _i in $(seq 1 45); do
    sleep 2
    if waydroid status 2>/dev/null | grep -qE "Container:[[:space:]]+RUNNING"; then
      if waydroid shell -- sh -c '[ "$(getprop sys.boot_completed | tr -d "\r\n")" = "1" ] && [ "$(cmd user is-user-unlocked 0 2>/dev/null | tr -d "\r\n")" = "true" ]' >/dev/null 2>&1; then
        break
      fi
    fi
  done
  if waydroid shell -- test -s /vendor/lib/libw737_camfix.so 2>/dev/null; then
    echo "Verified /vendor/lib/libw737_camfix.so is mounted live inside Waydroid!"
  else
    echo "WARNING: /vendor/lib/libw737_camfix.so not visible yet; check waydroid status" >&2
  fi
  install_aperture_aux_overlay || true
else
  install_aperture_aux_overlay || true
fi

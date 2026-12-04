#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

BUILD_DIR="/tmp/w737_camfix_build"
OVERLAY_VENDOR="/var/lib/waydroid/overlay/vendor"
OUT_SO="${OVERLAY_VENDOR}/lib/libw737_camfix.so"
OUT_RC="${OVERLAY_VENDOR}/etc/init/android.hardware.camera.provider@2.7-external-service.rc"

trap 'rm -rf "${BUILD_DIR}"' EXIT
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"

echo "=== [1/4] Installing clang/lld & extracting 32-bit Android libdl.so + liblog.so ==="
if ! command -v clang >/dev/null 2>&1 || ! command -v ld.lld >/dev/null 2>&1 || ! command -v readelf >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends clang lld binutils
fi

if ! waydroid status 2>/dev/null | grep -qi "RUNNING"; then
  echo "ERROR: Waydroid container is not RUNNING. Start Waydroid first so APEX/Bionic libs can be read." >&2
  exit 1
fi

waydroid shell -- sh -c 'cat /apex/com.android.runtime/lib/bionic/libdl.so 2>/dev/null || cat /system/lib/libdl.so' > "${BUILD_DIR}/libdl.so"
waydroid shell -- sh -c 'cat /system/lib/liblog.so 2>/dev/null || cat /apex/com.android.vndk.v33/lib/liblog.so' > "${BUILD_DIR}/liblog.so"

for lib in "${BUILD_DIR}/libdl.so" "${BUILD_DIR}/liblog.so"; do
  if [[ ! -s "${lib}" ]] || ! file "${lib}" | grep -q "ELF 32-bit"; then
    echo "ERROR: Extracted ${lib} is not a valid 32-bit ARM ELF shared object." >&2
    exit 1
  fi
done
echo "Extracted 32-bit libdl.so ($(stat -c '%s' "${BUILD_DIR}/libdl.so") B) and liblog.so ($(stat -c '%s' "${BUILD_DIR}/liblog.so") B)"

echo "=== [2/4] Compiling 32-bit ARM LD_PRELOAD shim (libw737_camfix.so) ==="
cat << 'CAMFIXC' > "${BUILD_DIR}/w737_camfix.c"
typedef __UINT8_TYPE__ u8;
typedef __UINTPTR_TYPE__ uptr;
typedef __SIZE_TYPE__ usize;

#define BIONIC_RTLD_NEXT ((void *)0xfffffffeU)

void *dlsym(void *handle, const char *symbol);
int __android_log_print(int prio, const char *tag, const char *fmt, ...);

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
    __android_log_print(4, "W737CamFix", "W737CamFix loaded (32-bit ARM)");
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
        usize max_span = (y_size << 2) + 65536U;
        int half_w = (width + 1) >> 1;
        int half_h = (abs_h + 1) >> 1;
        int u_ok = ptr_sane(dst_u, dst_y, y_size >> 1, max_span) && (dst_stride_u >= half_w);
        int v_ok = ptr_sane(dst_v, dst_y, y_size >> 1, max_span) && (dst_stride_v >= half_w);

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
        } else if (log_pass < 2) {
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
        usize max_span = (y_size << 2) + 65536U;
        if (!ptr_sane(dst_uv, dst_y, y_size >> 1, max_span) || dst_stride_uv < width) {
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

int I420ToNV12(
    const u8 *src_y, int src_stride_y,
    const u8 *src_u, int src_stride_u,
    const u8 *src_v, int src_stride_v,
    u8 *dst_y, int dst_stride_y,
    u8 *dst_uv, int dst_stride_uv,
    int width, int height) {
    static fn_I420ToNV real_fn = 0;
    static int log_repairs = 0;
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
  "${BUILD_DIR}/libdl.so" \
  "${BUILD_DIR}/liblog.so"

FILE_OUT="$(file "${BUILD_DIR}/libw737_camfix.so")"
echo "Built: ${FILE_OUT}"
if ! grep -q "ELF 32-bit LSB shared object, ARM" <<< "${FILE_OUT}"; then
  echo "ERROR: Unexpected ELF format for libw737_camfix.so" >&2
  exit 1
fi

NEEDED_OUT="$(readelf -d "${BUILD_DIR}/libw737_camfix.so" | grep NEEDED || true)"
echo "${NEEDED_OUT}"
if ! grep -q "libdl.so" <<< "${NEEDED_OUT}" || ! grep -q "liblog.so" <<< "${NEEDED_OUT}"; then
  echo "ERROR: Missing libdl.so or liblog.so DT_NEEDED" >&2
  exit 1
fi
if grep -qE "libc\.so\.6|/tmp/" <<< "${NEEDED_OUT}"; then
  echo "ERROR: Host glibc or /tmp path leaked into DT_NEEDED" >&2
  exit 1
fi

SYMS_OUT="$(readelf -Ws "${BUILD_DIR}/libw737_camfix.so")"
for sym in I420Copy I420ToNV21 I420ToNV12; do
  if ! grep -qw "${sym}" <<< "${SYMS_OUT}"; then
    echo "ERROR: Exported symbol missing: ${sym}" >&2
    exit 1
  fi
done
echo "Verified exported hooks: I420Copy, I420ToNV21, I420ToNV12"

echo "=== [3/4] Installing into Waydroid /vendor overlay ==="
install -D -m 0644 "${BUILD_DIR}/libw737_camfix.so" "${OUT_SO}"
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
ls -la "${OUT_SO}" "${OUT_RC}"

echo "=== [4/4] Next steps ==="
echo "1. Reboot to remount Waydroid vendor overlay: sudo reboot"
echo "2. After reboot, start /dev/video20 + HAL: sudo /usr/local/sbin/w737-camera-ctl start front --with-hal"
echo "3. Open Android Camera / Messenger and verify logs: sudo waydroid shell -- logcat -d | grep W737CamFix"
echo "Rollback anytime: sudo rm -f '${OUT_SO}' '${OUT_RC}' && sudo reboot"

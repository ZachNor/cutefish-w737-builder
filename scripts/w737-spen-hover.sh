#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

echo "=== [1/3] Checking javac + Google D8 toolchain for Android SurfaceControl overlay ==="
if dpkg -s dx >/dev/null 2>&1 || dpkg -s ecj >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get purge -y dx ecj >/dev/null 2>&1 || true
  DEBIAN_FRONTEND=noninteractive apt-get autoremove -y >/dev/null 2>&1 || true
fi
if ! command -v javac >/dev/null 2>&1 || ! command -v java >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends default-jdk-headless
fi

echo "=== [2/3] Building /usr/local/lib/w737-hover.dex ==="
BUILD="$(mktemp -d /tmp/w737-hover.XXXXXX)"
trap 'rm -rf "${BUILD}"' EXIT

mkdir -p \
  "${BUILD}/stubs/android/graphics" \
  "${BUILD}/stubs/android/view" \
  "${BUILD}/stubs_out" \
  "${BUILD}/src" \
  "${BUILD}/app_out" \
  "${BUILD}/dex_out"

cat << 'JAVA' > "${BUILD}/stubs/android/graphics/PixelFormat.java"
package android.graphics;
public class PixelFormat {
    public static final int RGBA_8888 = 1;
}
JAVA

cat << 'JAVA' > "${BUILD}/stubs/android/graphics/PorterDuff.java"
package android.graphics;
public class PorterDuff {
    public enum Mode { CLEAR }
}
JAVA

cat << 'JAVA' > "${BUILD}/stubs/android/graphics/Rect.java"
package android.graphics;
public class Rect {}
JAVA

cat << 'JAVA' > "${BUILD}/stubs/android/graphics/Paint.java"
package android.graphics;
public class Paint {
    public static final int ANTI_ALIAS_FLAG = 1;
    public enum Style { FILL, STROKE }
    public Paint() {}
    public Paint(int flags) {}
    public void setStyle(Style style) {}
    public void setColor(int color) {}
    public void setStrokeWidth(float width) {}
}
JAVA

cat << 'JAVA' > "${BUILD}/stubs/android/graphics/Canvas.java"
package android.graphics;
public class Canvas {
    public void drawColor(int color, PorterDuff.Mode mode) {}
    public void drawCircle(float cx, float cy, float radius, Paint paint) {}
}
JAVA

cat << 'JAVA' > "${BUILD}/stubs/android/view/SurfaceControl.java"
package android.view;
public class SurfaceControl {
    public void release() {}
    public static class Builder {
        public Builder() {}
        public Builder setName(String name) { return this; }
        public Builder setBufferSize(int width, int height) { return this; }
        public Builder setFormat(int format) { return this; }
        public Builder setOpaque(boolean isOpaque) { return this; }
        public SurfaceControl build() { return new SurfaceControl(); }
    }
    public static class Transaction {
        public Transaction() {}
        public Transaction setLayer(SurfaceControl sc, int z) { return this; }
        public Transaction setPosition(SurfaceControl sc, float x, float y) { return this; }
        public Transaction setVisibility(SurfaceControl sc, boolean visible) { return this; }
        public void apply() {}
        public void close() {}
    }
}
JAVA

cat << 'JAVA' > "${BUILD}/stubs/android/view/Surface.java"
package android.view;
import android.graphics.Canvas;
import android.graphics.Rect;
public class Surface {
    public Surface(SurfaceControl from) {}
    public Canvas lockCanvas(Rect inOutDirty) { return new Canvas(); }
    public void unlockCanvasAndPost(Canvas canvas) {}
    public void release() {}
}
JAVA

cat << 'JAVA' > "${BUILD}/src/W737HoverOverlay.java"
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.PixelFormat;
import android.graphics.PorterDuff;
import android.graphics.Rect;
import android.view.Surface;
import android.view.SurfaceControl;
import java.io.EOFException;
import java.io.InputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

public class W737HoverOverlay {
    private static final int SIZE = 48;
    private static final float HALF = 24.0f;
    private static final int Z_LAYER = 2147483640;
    private static boolean sTrustedOk = false;

    private static boolean applyTrustedOverlay(SurfaceControl.Transaction tx, SurfaceControl sc) {
        try {
            Method m = SurfaceControl.Transaction.class.getMethod(
                "setTrustedOverlay", SurfaceControl.class, boolean.class);
            m.invoke(tx, sc, Boolean.TRUE);
            return true;
        } catch (Throwable ignored) {
        }
        try {
            Method m = SurfaceControl.Transaction.class.getMethod(
                "setTrustedOverlay", SurfaceControl.class, int.class);
            m.invoke(tx, sc, Integer.valueOf(2));
            return true;
        } catch (Throwable ignored) {
        }
        return false;
    }

    private static final class DispInfo {
        int width = 2160;
        int height = 1440;
        int rotation = 0;
    }

    private static DispInfo readDisplayInfo() {
        DispInfo info = new DispInfo();
        try {
            Class<?> dmgCls = Class.forName("android.hardware.display.DisplayManagerGlobal");
            Method getInst = dmgCls.getMethod("getInstance");
            Object dmg = getInst.invoke(null);
            Method getDi = dmgCls.getMethod("getDisplayInfo", int.class);
            Object di = getDi.invoke(dmg, 0);
            if (di != null) {
                Field lw = di.getClass().getField("logicalWidth");
                Field lh = di.getClass().getField("logicalHeight");
                Field rot = di.getClass().getField("rotation");
                int w = lw.getInt(di);
                int h = lh.getInt(di);
                if (w > 0 && h > 0) {
                    info.width = w;
                    info.height = h;
                }
                info.rotation = rot.getInt(di) & 3;
            }
        } catch (Throwable ignored) {
        }
        return info;
    }

    private static SurfaceControl createRingLayer(String name, boolean eraser) {
        SurfaceControl sc = new SurfaceControl.Builder()
            .setName(name)
            .setBufferSize(SIZE, SIZE)
            .setFormat(PixelFormat.RGBA_8888)
            .setOpaque(false)
            .build();
        Surface surf = new Surface(sc);
        try {
            Canvas c = surf.lockCanvas((Rect) null);
            c.drawColor(0, PorterDuff.Mode.CLEAR);

            Paint shadow = new Paint(Paint.ANTI_ALIAS_FLAG);
            shadow.setStyle(Paint.Style.STROKE);
            shadow.setColor(0x44000000);
            shadow.setStrokeWidth(2.5f);

            Paint fill = new Paint(Paint.ANTI_ALIAS_FLAG);
            fill.setStyle(Paint.Style.FILL);
            fill.setColor(eraser ? 0x3CFF5252 : 0x34FFFFFF);

            Paint ring = new Paint(Paint.ANTI_ALIAS_FLAG);
            ring.setStyle(Paint.Style.STROKE);
            ring.setColor(eraser ? 0xE8FF6E6E : 0xD8FFFFFF);
            ring.setStrokeWidth(eraser ? 2.2f : 2.0f);

            Paint dot = new Paint(Paint.ANTI_ALIAS_FLAG);
            dot.setStyle(Paint.Style.FILL);
            dot.setColor(eraser ? 0xEEFF8A80 : 0xEEFFFFFF);

            float rOuter = eraser ? 15.5f : 12.5f;
            float rRing = eraser ? 14.5f : 11.5f;
            c.drawCircle(HALF, HALF, rOuter, shadow);
            c.drawCircle(HALF, HALF, rRing, fill);
            c.drawCircle(HALF, HALF, rRing, ring);
            c.drawCircle(HALF, HALF, 2.2f, dot);

            surf.unlockCanvasAndPost(c);
        } finally {
            surf.release();
        }
        SurfaceControl.Transaction tx = new SurfaceControl.Transaction();
        try {
            tx.setLayer(sc, Z_LAYER);
            if (applyTrustedOverlay(tx, sc)) {
                sTrustedOk = true;
            }
            tx.setVisibility(sc, false);
            tx.apply();
        } finally {
            tx.close();
        }
        return sc;
    }

    private static float clamp01(float v) {
        if (Float.isNaN(v) || v < 0.0f) return 0.0f;
        if (v > 1.0f) return 1.0f;
        return v;
    }

    private static boolean readExact(InputStream in, byte[] buf, int len) throws Exception {
        int off = 0;
        while (off < len) {
            int n = in.read(buf, off, len - off);
            if (n < 0) {
                if (off == 0) return false;
                throw new EOFException();
            }
            off += n;
        }
        return true;
    }

    private static void applyPos(SurfaceControl.Transaction tx, SurfaceControl sc, DispInfo di, float nx, float ny) {
        float x;
        float y;
        switch (di.rotation) {
            case 1:
                x = ny * di.width;
                y = (1.0f - nx) * di.height;
                break;
            case 2:
                x = (1.0f - nx) * di.width;
                y = (1.0f - ny) * di.height;
                break;
            case 3:
                x = (1.0f - ny) * di.width;
                y = nx * di.height;
                break;
            default:
                x = nx * di.width;
                y = ny * di.height;
                break;
        }
        tx.setPosition(sc, x - HALF, y - HALF);
    }

    public static void main(String[] args) throws Exception {
        SurfaceControl penLayer = createRingLayer("W737HoverPen", false);
        SurfaceControl eraserLayer = createRingLayer("W737HoverEraser", true);
        try {
            if (args.length > 0 && "--selftest".equals(args[0])) {
                DispInfo di = readDisplayInfo();
                SurfaceControl.Transaction tx = new SurfaceControl.Transaction();
                try {
                    tx.setLayer(penLayer, Z_LAYER);
                    applyPos(tx, penLayer, di, 0.5f, 0.5f);
                    tx.setVisibility(penLayer, true);
                    tx.setVisibility(eraserLayer, false);
                    tx.apply();
                } finally {
                    tx.close();
                }
                Thread.sleep(180);
                SurfaceControl.Transaction hideTx = new SurfaceControl.Transaction();
                try {
                    hideTx.setVisibility(penLayer, false);
                    hideTx.setVisibility(eraserLayer, false);
                    hideTx.apply();
                } finally {
                    hideTx.close();
                }
                System.out.println("W737_HOVER_OK trusted=" + sTrustedOk);
                return;
            }

            DispInfo di = readDisplayInfo();
            boolean prevVisible = false;
            byte[] raw = new byte[9];
            ByteBuffer bb = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN);
            InputStream in = System.in;

            while (readExact(in, raw, 9)) {
                bb.rewind();
                int flags = bb.get() & 0xFF;
                float nx = clamp01(bb.getFloat());
                float ny = clamp01(bb.getFloat());
                boolean visible = (flags & 1) != 0;
                boolean eraser = (flags & 2) != 0;

                if (visible && !prevVisible) {
                    di = readDisplayInfo();
                }
                prevVisible = visible;

                SurfaceControl.Transaction tx = new SurfaceControl.Transaction();
                try {
                    if (visible) {
                        SurfaceControl active = eraser ? eraserLayer : penLayer;
                        SurfaceControl inactive = eraser ? penLayer : eraserLayer;
                        tx.setLayer(active, Z_LAYER);
                        applyPos(tx, active, di, nx, ny);
                        tx.setVisibility(active, true);
                        tx.setVisibility(inactive, false);
                    } else {
                        tx.setVisibility(penLayer, false);
                        tx.setVisibility(eraserLayer, false);
                    }
                    tx.apply();
                } finally {
                    tx.close();
                }
            }
        } finally {
            SurfaceControl.Transaction cleanup = new SurfaceControl.Transaction();
            try {
                cleanup.setVisibility(penLayer, false);
                cleanup.setVisibility(eraserLayer, false);
                cleanup.apply();
            } finally {
                cleanup.close();
            }
            penLayer.release();
            eraserLayer.release();
        }
    }
}
JAVA

curl -fsSL --retry 3 "https://dl.google.com/dl/android/maven2/com/android/tools/r8/8.7.18/r8-8.7.18.jar" -o "${BUILD}/r8.jar"
javac --release 11 -d "${BUILD}/stubs_out" \
  $(find "${BUILD}/stubs" -name '*.java' | sort)
javac --release 11 -cp "${BUILD}/stubs_out" -d "${BUILD}/app_out" \
  "${BUILD}/src/W737HoverOverlay.java"

java -cp "${BUILD}/r8.jar" com.android.tools.r8.D8 --min-api 29 --output "${BUILD}/dex_out" "${BUILD}/app_out"/*.class
mkdir -p /usr/local/lib
install -m 0644 "${BUILD}/dex_out/classes.dex" /usr/local/lib/w737-hover.dex
ls -lh /usr/local/lib/w737-hover.dex

echo "=== [3/3] Testing hover overlay in Waydroid & restarting w737-spen-bridge ==="
if waydroid status 2>/dev/null | grep -qi RUNNING; then
  waydroid shell -- sh -c 'cat > /data/local/tmp/w737-hover.dex && chmod 0644 /data/local/tmp/w737-hover.dex' < /usr/local/lib/w737-hover.dex
  waydroid shell -- sh -c 'CLASSPATH=/data/local/tmp/w737-hover.dex app_process64 /system/bin W737HoverOverlay --selftest'
fi

systemctl restart w737-spen-bridge.service 2>/dev/null || true
echo "W737 S-Pen hover ring installed!"

package com.w737.control;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Binder;
import android.os.Bundle;
import android.os.Process;
import android.os.SystemClock;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.List;

/**
 * Exposes live WCN3990 Bluetooth power switch & summary directly inside
 * Android 16 Settings -> Connected devices via SettingsLib TileUtils URIs.
 */
public class BluetoothSettingsProvider extends ContentProvider {
    public static final String AUTHORITY = "com.w737.control.settings";
    public static final String KEY_HINT = "w737_bluetooth_settings";

    private static final String METHOD_GET_DYNAMIC_SUMMARY = "getDynamicSummary";
    private static final String METHOD_IS_CHECKED = "isChecked";
    private static final String METHOD_ON_CHECKED_CHANGED = "onCheckedChanged";

    private static final String EXTRA_SUMMARY = "com.android.settings.summary";
    private static final String EXTRA_CHECKED = "checked_state";
    private static final String EXTRA_ERROR = "set_checked_error";
    private static final String EXTRA_ERROR_MSG = "set_checked_error_message";

    private static final long CACHE_TTL_MS = 1500L;
    private static final Object LOCK = new Object();
    private static JSONObject cachedStatus = null;
    private static long cachedAtMs = 0L;

    public static void invalidateCache() {
        synchronized (LOCK) {
            cachedStatus = null;
            cachedAtMs = 0L;
        }
    }

    public static void notifySettingsChanged(Context ctx) {
        invalidateCache();
        if (ctx == null) {
            return;
        }
        try {
            ctx.getContentResolver().notifyChange(
                Uri.parse("content://" + AUTHORITY + "/" + METHOD_GET_DYNAMIC_SUMMARY + "/" + KEY_HINT),
                null
            );
            ctx.getContentResolver().notifyChange(
                Uri.parse("content://" + AUTHORITY + "/" + METHOD_IS_CHECKED + "/" + KEY_HINT),
                null
            );
        } catch (Exception ignored) {
        }
    }

    private static JSONObject fetchStatusCached() {
        synchronized (LOCK) {
            long now = SystemClock.uptimeMillis();
            if (cachedStatus != null && (now - cachedAtMs) < CACHE_TTL_MS) {
                return cachedStatus;
            }
        }
        try {
            JSONObject st = HostApi.getStatus();
            if (st != null) {
                synchronized (LOCK) {
                    cachedStatus = st;
                    cachedAtMs = SystemClock.uptimeMillis();
                }
                return st;
            }
        } catch (Exception ignored) {
        }
        return null;
    }

    private static void enforceTrustedCaller() {
        int uid = Binder.getCallingUid();
        int appId = uid % 100000;
        if (uid != Process.myUid() && appId != Process.SYSTEM_UID && appId != 0) {
            throw new SecurityException("Unauthorized SettingsProvider caller uid=" + uid);
        }
    }

    @Override
    public boolean onCreate() {
        HostApi.init(getContext());
        return true;
    }

    @Override
    public Bundle call(String method, String arg, Bundle extras) {
        enforceTrustedCaller();
        HostApi.init(getContext());

        Bundle out = new Bundle();
        if (METHOD_GET_DYNAMIC_SUMMARY.equals(method)) {
            JSONObject st = fetchStatusCached();
            if (st == null) {
                out.putString(EXTRA_SUMMARY, "Unavailable");
                return out;
            }
            JSONObject bt = st.optJSONObject("bluetooth");
            boolean powered = bt != null && bt.optBoolean("powered", false);
            if (!powered) {
                out.putString(EXTRA_SUMMARY, "Off");
                return out;
            }
            List<String> names = new ArrayList<>();
            JSONArray devs = bt.optJSONArray("devices");
            if (devs != null) {
                for (int i = 0; i < devs.length(); i++) {
                    JSONObject d = devs.optJSONObject(i);
                    if (d != null && d.optBoolean("connected", false)) {
                        String n = d.optString("name", "").trim();
                        if (n.isEmpty()) {
                            n = d.optString("mac", "").trim();
                        }
                        int bat = d.optInt("battery", -1);
                        if (!n.isEmpty()) {
                            names.add(bat >= 0 ? (n + " (" + bat + "%)") : n);
                        }
                    }
                }
            }
            out.putString(EXTRA_SUMMARY, names.isEmpty() ? "On" : ("Connected to " + String.join(", ", names)));
            return out;
        }

        if (METHOD_IS_CHECKED.equals(method)) {
            JSONObject st = fetchStatusCached();
            JSONObject bt = st != null ? st.optJSONObject("bluetooth") : null;
            out.putBoolean(EXTRA_CHECKED, bt != null && bt.optBoolean("powered", false));
            return out;
        }

        if (METHOD_ON_CHECKED_CHANGED.equals(method)) {
            boolean checked = extras != null && extras.getBoolean(EXTRA_CHECKED, false);
            boolean ok = false;
            String errMsg = "Failed to toggle Bluetooth";
            try {
                JSONObject res = HostApi.btPower(checked);
                ok = res != null && res.optBoolean("ok", true);
                if (!ok && res != null) {
                    String e = res.optString("error", "").trim();
                    if (!e.isEmpty()) {
                        errMsg = e;
                    }
                }
            } catch (Exception e) {
                if (e.getMessage() != null && !e.getMessage().trim().isEmpty()) {
                    errMsg = e.getMessage().trim();
                }
            }
            notifySettingsChanged(getContext());
            out.putBoolean(EXTRA_ERROR, !ok);
            if (!ok) {
                out.putString(EXTRA_ERROR_MSG, errMsg);
            }
            return out;
        }

        return null;
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder) {
        throw new UnsupportedOperationException();
    }

    @Override
    public String getType(Uri uri) {
        throw new UnsupportedOperationException();
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        throw new UnsupportedOperationException();
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException();
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException();
    }
}

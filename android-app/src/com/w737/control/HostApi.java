package com.w737.control;

import android.content.Context;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;

import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;

public final class HostApi {
    public static final String BASE_URL = "http://192.168.240.1:8737";
    public static final String TOKEN_HEADER = "X-W737-Token";
    public static final String UNIX_SOCK_PATH = "/dev/w737_hw/control.sock";

    private static volatile File appFilesDir = null;
    private static volatile String cachedToken = null;

    private HostApi() {}

    public static void init(Context context) {
        if (context == null) {
            return;
        }
        Context appCtx = context.getApplicationContext();
        appFilesDir = (appCtx != null ? appCtx : context).getFilesDir();
    }

    public static boolean hasUnixSocket() {
        return new File(UNIX_SOCK_PATH).exists();
    }

    public static String getToken() {
        String existing = cachedToken;
        if (existing != null && !existing.isEmpty()) {
            return existing;
        }
        File dir = appFilesDir;
        File[] candidates = new File[] {
            dir != null ? new File(dir, "host_token") : null,
            new File("/data/user/0/com.w737.control/files/host_token"),
            new File("/data/data/com.w737.control/files/host_token")
        };
        for (File f : candidates) {
            if (f == null || !f.isFile()) {
                continue;
            }
            try (BufferedReader br = new BufferedReader(
                    new InputStreamReader(new FileInputStream(f), StandardCharsets.UTF_8))) {
                StringBuilder sb = new StringBuilder();
                String line;
                while ((line = br.readLine()) != null) {
                    sb.append(line);
                }
                String tok = sb.toString().trim();
                if (!tok.isEmpty()) {
                    cachedToken = tok;
                    return tok;
                }
            } catch (Exception ignored) {
            }
        }
        return "";
    }

    public static LocalSocket openSubscribeSocket(int readTimeoutMs) throws Exception {
        LocalSocket sock = new LocalSocket();
        sock.connect(new LocalSocketAddress(UNIX_SOCK_PATH, LocalSocketAddress.Namespace.FILESYSTEM));
        sock.setSoTimeout(readTimeoutMs);
        JSONObject req = new JSONObject();
        req.put("cmd", "subscribe");
        String tok = getToken();
        if (!tok.isEmpty()) {
            req.put("token", tok);
        }
        OutputStream os = sock.getOutputStream();
        os.write((req.toString() + "\n").getBytes(StandardCharsets.UTF_8));
        os.flush();
        return sock;
    }

    public static JSONObject sendCmd(String cmd, JSONObject params, int timeoutMs) throws Exception {
        JSONObject req = params != null ? new JSONObject(params.toString()) : new JSONObject();
        req.put("cmd", cmd);
        String tok = getToken();
        if (!tok.isEmpty()) {
            req.put("token", tok);
        }
        LocalSocket sock = new LocalSocket();
        try {
            sock.connect(new LocalSocketAddress(UNIX_SOCK_PATH, LocalSocketAddress.Namespace.FILESYSTEM));
            sock.setSoTimeout(Math.max(1000, timeoutMs));
            OutputStream os = sock.getOutputStream();
            os.write((req.toString() + "\n").getBytes(StandardCharsets.UTF_8));
            os.flush();
            BufferedReader br = new BufferedReader(
                new InputStreamReader(sock.getInputStream(), StandardCharsets.UTF_8)
            );
            String line = br.readLine();
            if (line == null || line.trim().isEmpty()) {
                return new JSONObject();
            }
            return new JSONObject(line);
        } finally {
            try {
                sock.close();
            } catch (Exception ignored) {
            }
        }
    }

    public static JSONObject getJson(String path) throws Exception {
        if (hasUnixSocket()) {
            if ("/api/status".equals(path)) {
                return sendCmd("status", null, 5000);
            }
            if ("/api/wifi/scan".equals(path)) {
                return sendCmd("wifi_scan", null, 15000);
            }
            if ("/api/bt/devices".equals(path)) {
                return sendCmd("bt_devices", null, 6000);
            }
            if ("/api/autobrightness".equals(path)) {
                return sendCmd("autobrightness", null, 4000);
            }
            if ("/api/orientation/apps".equals(path)) {
                return sendCmd("orientation_apps", null, 5000);
            }
            if ("/api/ssh".equals(path)) {
                return sendCmd("ssh_status", null, 4000);
            }
        }
        return httpRequest("GET", path, null);
    }

    public static JSONObject postJson(String path, JSONObject payload) throws Exception {
        JSONObject body = payload == null ? new JSONObject() : payload;
        if (hasUnixSocket()) {
            if ("/api/brightness".equals(path)) {
                return sendCmd("set_brightness", body, 4000);
            }
            if ("/api/volume".equals(path)) {
                return sendCmd("set_volume", body, 4000);
            }
            if ("/api/wifi/connect".equals(path)) {
                return sendCmd("wifi_connect", body, 26000);
            }
            if ("/api/wifi/disconnect".equals(path)) {
                return sendCmd("wifi_disconnect", body, 10000);
            }
            if ("/api/wifi/toggle".equals(path)) {
                return sendCmd("wifi_toggle", body, 8000);
            }
            if ("/api/bt/power".equals(path)) {
                return sendCmd("bt_power", body, 8000);
            }
            if ("/api/bt/scan".equals(path)) {
                return sendCmd("bt_scan", body, 14000);
            }
            if ("/api/bt/connect".equals(path)) {
                return sendCmd("bt_connect", body, 20000);
            }
            if ("/api/bt/disconnect".equals(path)) {
                return sendCmd("bt_disconnect", body, 10000);
            }
            if ("/api/bt/remove".equals(path)) {
                return sendCmd("bt_remove", body, 8000);
            }
            if ("/api/camera".equals(path)) {
                return sendCmd("camera_mode", body, 8000);
            }
            if ("/api/camera/focus".equals(path)) {
                return sendCmd("camera_focus", body, 5000);
            }
            if ("/api/camera/autofocus".equals(path)) {
                return sendCmd("camera_autofocus", body, 12000);
            }
            if ("/api/autobrightness".equals(path)) {
                return sendCmd("autobrightness", body, 5000);
            }
            if ("/api/orientation/app".equals(path)) {
                return sendCmd("orientation_set", body, 8000);
            }
            if ("/api/ssh".equals(path)) {
                return sendCmd("ssh_set", body, 6000);
            }
            if ("/api/power".equals(path)) {
                return sendCmd("power", body, 8000);
            }
        }
        return httpRequest("POST", path, body);
    }

    public static JSONObject getStatus() throws Exception {
        return getJson("/api/status");
    }

    public static JSONObject btPower(boolean on) throws Exception {
        JSONObject body = new JSONObject();
        body.put("on", on);
        return postJson("/api/bt/power", body);
    }

    public static JSONObject btScan() throws Exception {
        return postJson("/api/bt/scan", new JSONObject());
    }

    public static JSONObject btAction(String action, String mac) throws Exception {
        JSONObject body = new JSONObject();
        body.put("mac", mac);
        return postJson("/api/bt/" + action, body);
    }

    private static JSONObject httpRequest(String method, String path, JSONObject payload) throws Exception {
        HttpURLConnection conn = (HttpURLConnection) new URL(BASE_URL + path).openConnection();
        conn.setRequestMethod(method);
        conn.setConnectTimeout(4000);
        conn.setReadTimeout(8000);
        conn.setUseCaches(false);
        String token = getToken();
        if (!token.isEmpty()) {
            conn.setRequestProperty(TOKEN_HEADER, token);
        }
        if (payload != null) {
            byte[] body = payload.toString().getBytes(StandardCharsets.UTF_8);
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            conn.setFixedLengthStreamingMode(body.length);
            try (OutputStream os = conn.getOutputStream()) {
                os.write(body);
            }
        }
        int code = conn.getResponseCode();
        InputStream stream = code >= 400 ? conn.getErrorStream() : conn.getInputStream();
        StringBuilder sb = new StringBuilder();
        if (stream != null) {
            try (BufferedReader br = new BufferedReader(new InputStreamReader(stream, StandardCharsets.UTF_8))) {
                String line;
                while ((line = br.readLine()) != null) {
                    sb.append(line);
                }
            }
        }
        conn.disconnect();
        if (sb.length() == 0) {
            return new JSONObject();
        }
        return new JSONObject(sb.toString());
    }
}

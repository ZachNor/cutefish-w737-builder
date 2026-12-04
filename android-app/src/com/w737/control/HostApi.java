package com.w737.control;

import android.content.Context;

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

    public static JSONObject getJson(String path) throws Exception {
        return request("GET", path, null);
    }

    public static JSONObject postJson(String path, JSONObject payload) throws Exception {
        return request("POST", path, payload == null ? new JSONObject() : payload);
    }

    private static JSONObject request(String method, String path, JSONObject payload) throws Exception {
        HttpURLConnection conn = (HttpURLConnection) new URL(BASE_URL + path).openConnection();
        conn.setRequestMethod(method);
        conn.setConnectTimeout(4000);
        conn.setReadTimeout(4000);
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

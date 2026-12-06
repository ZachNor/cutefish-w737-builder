package com.w737.control;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CompoundButton;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.SeekBar;
import android.widget.Switch;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MainActivity extends Activity {
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    private TextView transportBadge;
    private TextView nativeHalNote;
    private TextView wifiBadge;
    private Switch wifiSwitch;
    private LinearLayout wifiContainer;

    private TextView btBadge;
    private Switch btSwitch;
    private LinearLayout btContainer;

    private TextView camBadge;
    private SeekBar focusSeek;
    private TextView focusValTv;

    private TextView abBadge;
    private TextView abDetailTv;

    private EditText orientPkgInput;
    private TextView orientListTv;

    private TextView sshBadge;
    private TextView sysTelemetryTv;

    private JSONObject lastWifiStatus = new JSONObject();
    private JSONArray lastWifiNetworks = new JSONArray();
    private JSONObject lastBtState = new JSONObject();
    private boolean userAdjustingFocus = false;

    private final CompoundButton.OnCheckedChangeListener wifiSwitchListener = (b, checked) -> {
        executor.execute(() -> {
            try {
                JSONObject req = new JSONObject();
                req.put("on", checked);
                HostApi.postJson("/api/wifi/toggle", req);
            } catch (Exception ignored) {
            }
            refreshStatus(checked);
        });
    };

    private final CompoundButton.OnCheckedChangeListener btSwitchListener = (b, checked) -> {
        executor.execute(() -> {
            try {
                JSONObject req = new JSONObject();
                req.put("on", checked);
                HostApi.postJson("/api/bt/power", req);
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        HostApi.init(getApplicationContext());
        Intent syncSvc = new Intent(this, BrightnessSyncService.class);
        try {
            startForegroundService(syncSvc);
        } catch (Throwable t) {
            try {
                startService(syncSvc);
            } catch (Throwable ignored) {
            }
        }

        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(NativeUiHelper.C_BG);
        scroll.setOnApplyWindowInsetsListener((v, insets) -> {
            v.setPadding(
                insets.getSystemWindowInsetLeft(),
                insets.getSystemWindowInsetTop(),
                insets.getSystemWindowInsetRight(),
                insets.getSystemWindowInsetBottom()
            );
            return insets.consumeSystemWindowInsets();
        });

        FrameLayout centerWrap = new FrameLayout(this);
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        int p = NativeUiHelper.dp(this, 16);
        content.setPadding(p, p, p, NativeUiHelper.dp(this, 28));

        FrameLayout.LayoutParams clp = new FrameLayout.LayoutParams(
            Math.min(getResources().getDisplayMetrics().widthPixels, NativeUiHelper.dp(this, 720)),
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        clp.gravity = Gravity.CENTER_HORIZONTAL;
        centerWrap.addView(content, clp);
        scroll.addView(centerWrap);
        setContentView(scroll);

        buildHeaderCard(content);
        buildWifiCard(content);
        buildBluetoothCard(content);
        buildCameraAndAutoBrightCards(content);
        buildOrientationCard(content);
        buildSystemCard(content);

        refreshStatus(true);
    }

    private void buildHeaderCard(LinearLayout parent) {
        transportBadge = NativeUiHelper.makeChip(
            this,
            HostApi.hasUnixSocket() ? "Unix Socket Direct" : "HTTP Fallback",
            NativeUiHelper.C_CARD2,
            NativeUiHelper.C_ACCENT
        );
        LinearLayout card = NativeUiHelper.makeCard(this, "W737 Native Control", transportBadge);

        boolean hasLightHal = new File("/dev/w737_backlight/brightness").exists();
        String note = "Độ sáng màn hình (" + (hasLightHal ? "Native C ILight@2.0" : "Sysfs Sync")
            + ") & 1 Thanh Âm Lượng duy nhất (đồng bộ CMF Buds Pro 2 Smart Dial qua AVRCP) đã gắn thẳng vào thanh hệ thống Android.";
        nativeHalNote = NativeUiHelper.makeText(this, note, 13f, NativeUiHelper.C_MUTED, false);
        card.addView(nativeHalNote, NativeUiHelper.rowMargin(this, 10));

        LinearLayout btnRow = new LinearLayout(this);
        btnRow.setOrientation(LinearLayout.HORIZONTAL);
        Button openWifiSheet = NativeUiHelper.makeButton(this, "Panel Wi-Fi", NativeUiHelper.C_ACCENT, NativeUiHelper.C_ACCENT_FG, v -> openQuickSheet(QuickPanelActivity.MODE_WIFI));
        Button openBtSheet = NativeUiHelper.makeButton(this, "Panel Bluetooth", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> openQuickSheet(QuickPanelActivity.MODE_BT));
        Button refreshBtn = NativeUiHelper.makeButton(this, "Làm mới", NativeUiHelper.C_CARD2, NativeUiHelper.C_ACCENT, v -> refreshStatus(false));

        LinearLayout.LayoutParams lp1 = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        lp1.rightMargin = NativeUiHelper.dp(this, 6);
        openWifiSheet.setLayoutParams(lp1);
        openBtSheet.setLayoutParams(lp1);
        refreshBtn.setLayoutParams(new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        btnRow.addView(openWifiSheet);
        btnRow.addView(openBtSheet);
        btnRow.addView(refreshBtn);
        card.addView(btnRow);
        parent.addView(card);
    }

    private void buildWifiCard(LinearLayout parent) {
        wifiBadge = NativeUiHelper.makeChip(this, "...", NativeUiHelper.C_CARD2, NativeUiHelper.C_MUTED);
        LinearLayout card = NativeUiHelper.makeCard(this, "Wi-Fi (WCN3990 Native)", wifiBadge);

        LinearLayout topCtrl = new LinearLayout(this);
        topCtrl.setOrientation(LinearLayout.HORIZONTAL);
        topCtrl.setGravity(Gravity.CENTER_VERTICAL);
        TextView lbl = NativeUiHelper.makeText(this, "Bật / Tắt Wi-Fi", 14f, NativeUiHelper.C_TEXT, false);
        lbl.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        wifiSwitch = new Switch(this);
        Button scanBtn = NativeUiHelper.makeButton(this, "Quét Wi-Fi", NativeUiHelper.C_CARD2, NativeUiHelper.C_ACCENT, v -> scanWifiNow());
        LinearLayout.LayoutParams slp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        slp.leftMargin = NativeUiHelper.dp(this, 10);
        scanBtn.setLayoutParams(slp);
        topCtrl.addView(lbl);
        topCtrl.addView(wifiSwitch);
        topCtrl.addView(scanBtn);
        card.addView(topCtrl, NativeUiHelper.rowMargin(this, 10));

        wifiContainer = new LinearLayout(this);
        wifiContainer.setOrientation(LinearLayout.VERTICAL);
        card.addView(wifiContainer);
        parent.addView(card);
    }

    private void buildBluetoothCard(LinearLayout parent) {
        btBadge = NativeUiHelper.makeChip(this, "...", NativeUiHelper.C_CARD2, NativeUiHelper.C_MUTED);
        LinearLayout card = NativeUiHelper.makeCard(this, "Bluetooth (A2DP + BLE + Gamepad)", btBadge);

        LinearLayout topCtrl = new LinearLayout(this);
        topCtrl.setOrientation(LinearLayout.HORIZONTAL);
        topCtrl.setGravity(Gravity.CENTER_VERTICAL);
        TextView lbl = NativeUiHelper.makeText(this, "Bật / Tắt Bluetooth", 14f, NativeUiHelper.C_TEXT, false);
        lbl.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        btSwitch = new Switch(this);
        Button scanBtn = NativeUiHelper.makeButton(this, "Quét BT (6s)", NativeUiHelper.C_CARD2, NativeUiHelper.C_ACCENT, v -> scanBtNow());
        LinearLayout.LayoutParams slp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        slp.leftMargin = NativeUiHelper.dp(this, 10);
        scanBtn.setLayoutParams(slp);
        topCtrl.addView(lbl);
        topCtrl.addView(btSwitch);
        topCtrl.addView(scanBtn);
        card.addView(topCtrl, NativeUiHelper.rowMargin(this, 10));

        btContainer = new LinearLayout(this);
        btContainer.setOrientation(LinearLayout.VERTICAL);
        card.addView(btContainer);
        parent.addView(card);
    }

    private void buildCameraAndAutoBrightCards(LinearLayout parent) {
        camBadge = NativeUiHelper.makeChip(this, "Tự động", NativeUiHelper.C_CARD2, NativeUiHelper.C_MUTED);
        LinearLayout camCard = NativeUiHelper.makeCard(this, "Camera & Lấy nét dw9807", camBadge);

        LinearLayout camBtns = new LinearLayout(this);
        camBtns.setOrientation(LinearLayout.HORIZONTAL);
        Button fBtn = NativeUiHelper.makeButton(this, "Trước", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> setCameraMode("front"));
        Button bBtn = NativeUiHelper.makeButton(this, "Sau", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> setCameraMode("back"));
        Button afBtn = NativeUiHelper.makeButton(this, "AF Ngay", NativeUiHelper.C_ACCENT, NativeUiHelper.C_ACCENT_FG, v -> runAutoFocus());
        Button offBtn = NativeUiHelper.makeButton(this, "Tắt", NativeUiHelper.C_DANGER_BG, NativeUiHelper.C_DANGER, v -> setCameraMode("off"));
        LinearLayout.LayoutParams bp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        bp.rightMargin = NativeUiHelper.dp(this, 6);
        fBtn.setLayoutParams(bp);
        bBtn.setLayoutParams(bp);
        afBtn.setLayoutParams(bp);
        offBtn.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        camBtns.addView(fBtn);
        camBtns.addView(bBtn);
        camBtns.addView(afBtn);
        camBtns.addView(offBtn);
        camCard.addView(camBtns, NativeUiHelper.rowMargin(this, 10));

        LinearLayout focusRow = new LinearLayout(this);
        focusRow.setOrientation(LinearLayout.HORIZONTAL);
        focusRow.setGravity(Gravity.CENTER_VERTICAL);
        focusValTv = NativeUiHelper.makeText(this, "Nét tay: 280", 12f, NativeUiHelper.C_MUTED, false);
        focusSeek = new SeekBar(this);
        focusSeek.setMax(1023);
        focusSeek.setProgress(280);
        focusSeek.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        focusSeek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            @Override
            public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                if (fromUser) {
                    focusValTv.setText("Nét tay: " + progress);
                }
            }

            @Override
            public void onStartTrackingTouch(SeekBar seekBar) {
                userAdjustingFocus = true;
            }

            @Override
            public void onStopTrackingTouch(SeekBar seekBar) {
                userAdjustingFocus = false;
                int val = seekBar.getProgress();
                executor.execute(() -> {
                    try {
                        JSONObject req = new JSONObject();
                        req.put("focus", val);
                        HostApi.postJson("/api/camera/focus", req);
                    } catch (Exception ignored) {
                    }
                });
            }
        });
        focusRow.addView(focusSeek);
        focusRow.addView(focusValTv);
        camCard.addView(focusRow);
        parent.addView(camCard);

        abBadge = NativeUiHelper.makeChip(this, "...", NativeUiHelper.C_CARD2, NativeUiHelper.C_MUTED);
        LinearLayout abCard = NativeUiHelper.makeCard(this, "Độ sáng tự động (Adaptive / ALS)", abBadge);
        abDetailTv = NativeUiHelper.makeText(this, "Đang đọc cấu hình Auto-Brightness...", 12f, NativeUiHelper.C_MUTED, false);
        abCard.addView(abDetailTv, NativeUiHelper.rowMargin(this, 10));

        LinearLayout abBtns = new LinearLayout(this);
        abBtns.setOrientation(LinearLayout.HORIZONTAL);
        Button abOn = NativeUiHelper.makeButton(this, "Bật tự động", NativeUiHelper.C_ACCENT, NativeUiHelper.C_ACCENT_FG, v -> setAutoBrightness("enable"));
        Button abOff = NativeUiHelper.makeButton(this, "Tắt tự động", NativeUiHelper.C_DANGER_BG, NativeUiHelper.C_DANGER, v -> setAutoBrightness("disable"));
        abOn.setLayoutParams(bp);
        abOff.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        abBtns.addView(abOn);
        abBtns.addView(abOff);
        abCard.addView(abBtns);
        parent.addView(abCard);
    }

    private void buildOrientationCard(LinearLayout parent) {
        LinearLayout card = NativeUiHelper.makeCard(this, "Xoay tự do App (Android 16 Tablet)", null);
        orientPkgInput = new EditText(this);
        orientPkgInput.setHint("Nhập package app (vd: com.facebook.orca)");
        orientPkgInput.setTextColor(NativeUiHelper.C_TEXT);
        orientPkgInput.setHintTextColor(NativeUiHelper.C_MUTED);
        orientPkgInput.setBackground(NativeUiHelper.roundBg(NativeUiHelper.C_CARD2, 12, NativeUiHelper.C_BORDER, this));
        int ep = NativeUiHelper.dp(this, 10);
        orientPkgInput.setPadding(ep, ep, ep, ep);
        card.addView(orientPkgInput, NativeUiHelper.rowMargin(this, 8));

        LinearLayout quickApps = new LinearLayout(this);
        quickApps.setOrientation(LinearLayout.HORIZONTAL);
        String[][] presets = new String[][] {
            {"Facebook", "com.facebook.katana"},
            {"Messenger", "com.facebook.orca"},
            {"Instagram", "com.instagram.android"},
            {"TikTok", "com.ss.android.ugc.trill"}
        };
        LinearLayout.LayoutParams qp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        qp.rightMargin = NativeUiHelper.dp(this, 4);
        for (int i = 0; i < presets.length; i++) {
            final String pkg = presets[i][1];
            Button pb = NativeUiHelper.makeButton(this, presets[i][0], NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> orientPkgInput.setText(pkg));
            pb.setTextSize(11f);
            pb.setLayoutParams(i + 1 < presets.length ? qp : new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
            quickApps.addView(pb);
        }
        card.addView(quickApps, NativeUiHelper.rowMargin(this, 8));

        LinearLayout actionRow = new LinearLayout(this);
        actionRow.setOrientation(LinearLayout.HORIZONTAL);
        Button enBtn = NativeUiHelper.makeButton(this, "Bật xoay tự do", NativeUiHelper.C_ACCENT, NativeUiHelper.C_ACCENT_FG, v -> setOrientApp(true));
        Button disBtn = NativeUiHelper.makeButton(this, "Tắt (mặc định)", NativeUiHelper.C_DANGER_BG, NativeUiHelper.C_DANGER, v -> setOrientApp(false));
        LinearLayout.LayoutParams ap = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        ap.rightMargin = NativeUiHelper.dp(this, 6);
        enBtn.setLayoutParams(ap);
        disBtn.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        actionRow.addView(enBtn);
        actionRow.addView(disBtn);
        card.addView(actionRow, NativeUiHelper.rowMargin(this, 8));

        orientListTv = NativeUiHelper.makeText(this, "App đang bật: ...", 12f, NativeUiHelper.C_MUTED, false);
        card.addView(orientListTv);
        parent.addView(card);
    }

    private void buildSystemCard(LinearLayout parent) {
        sshBadge = NativeUiHelper.makeChip(this, "...", NativeUiHelper.C_CARD2, NativeUiHelper.C_MUTED);
        LinearLayout card = NativeUiHelper.makeCard(this, "Hệ thống, Pin, SSH & Nguồn", sshBadge);

        sysTelemetryTv = NativeUiHelper.makeText(this, "Đang đọc thông số phần cứng...", 13f, NativeUiHelper.C_MUTED, false);
        card.addView(sysTelemetryTv, NativeUiHelper.rowMargin(this, 10));

        LinearLayout sshRow = new LinearLayout(this);
        sshRow.setOrientation(LinearLayout.HORIZONTAL);
        Button sshOn = NativeUiHelper.makeButton(this, "Bật SSH", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> setSsh(true));
        Button sshOff = NativeUiHelper.makeButton(this, "Tắt SSH", NativeUiHelper.C_DANGER_BG, NativeUiHelper.C_DANGER, v -> setSsh(false));
        LinearLayout.LayoutParams sp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        sp.rightMargin = NativeUiHelper.dp(this, 6);
        sshOn.setLayoutParams(sp);
        sshOff.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        sshRow.addView(sshOn);
        sshRow.addView(sshOff);
        card.addView(sshRow, NativeUiHelper.rowMargin(this, 8));

        LinearLayout pwrRow = new LinearLayout(this);
        pwrRow.setOrientation(LinearLayout.HORIZONTAL);
        Button winBtn = NativeUiHelper.makeButton(this, "Windows 11", NativeUiHelper.C_ACCENT, NativeUiHelper.C_ACCENT_FG, v -> confirmPower("reboot_windows", "Chuyển sang Windows 11 ARM?"));
        Button rebBtn = NativeUiHelper.makeButton(this, "Reboot", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> confirmPower("reboot", "Khởi động lại Galaxy Book2?"));
        Button scrBtn = NativeUiHelper.makeButton(this, "Tắt màn", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> sendPower("screen_off"));
        Button offBtn = NativeUiHelper.makeButton(this, "Tắt nguồn", NativeUiHelper.C_DANGER_BG, NativeUiHelper.C_DANGER, v -> confirmPower("shutdown", "Tắt nguồn Galaxy Book2 ngay?"));
        LinearLayout.LayoutParams pp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        pp.rightMargin = NativeUiHelper.dp(this, 4);
        winBtn.setLayoutParams(pp);
        rebBtn.setLayoutParams(pp);
        scrBtn.setLayoutParams(pp);
        offBtn.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        pwrRow.addView(winBtn);
        pwrRow.addView(rebBtn);
        pwrRow.addView(scrBtn);
        pwrRow.addView(offBtn);
        card.addView(pwrRow);
        parent.addView(card);
    }

    private void openQuickSheet(String mode) {
        Intent i = new Intent(this, QuickPanelActivity.class);
        i.putExtra(QuickPanelActivity.EXTRA_MODE, mode);
        startActivity(i);
    }

    private void scanWifiNow() {
        wifiBadge.setText("Đang quét...");
        executor.execute(() -> {
            try {
                JSONObject res = HostApi.getJson("/api/wifi/scan");
                JSONArray arr = res.optJSONArray("networks");
                if (arr != null) {
                    lastWifiNetworks = arr;
                }
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    }

    private void scanBtNow() {
        btBadge.setText("Đang quét 6s...");
        executor.execute(() -> {
            try {
                JSONObject res = HostApi.postJson("/api/bt/scan", new JSONObject());
                if (res.has("devices")) {
                    lastBtState = res;
                }
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    }

    private void setCameraMode(String mode) {
        camBadge.setText(mode.equals("off") ? "Đang tắt..." : "Đang bật...");
        executor.execute(() -> {
            try {
                JSONObject req = new JSONObject();
                req.put("mode", mode);
                HostApi.postJson("/api/camera", req);
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    }

    private void runAutoFocus() {
        camBadge.setText("Đang AF...");
        executor.execute(() -> {
            String msg = "AF xong";
            try {
                JSONObject res = HostApi.postJson("/api/camera/autofocus", new JSONObject());
                msg = res.optBoolean("ok", false) ? ("AF nét " + res.optInt("focus", 0)) : res.optString("error", "AF lỗi");
            } catch (Exception e) {
                msg = "AF lỗi";
            }
            final String fMsg = msg;
            mainHandler.post(() -> camBadge.setText(fMsg));
        });
    }

    private void setAutoBrightness(String action) {
        executor.execute(() -> {
            try {
                JSONObject req = new JSONObject();
                req.put("action", action);
                HostApi.postJson("/api/autobrightness", req);
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    }

    private void setOrientApp(boolean enabled) {
        String pkg = orientPkgInput.getText() != null ? orientPkgInput.getText().toString().trim() : "";
        if (pkg.isEmpty()) {
            return;
        }
        executor.execute(() -> {
            try {
                JSONObject req = new JSONObject();
                req.put("package", pkg);
                req.put("enabled", enabled);
                HostApi.postJson("/api/orientation/app", req);
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    }

    private void setSsh(boolean enabled) {
        executor.execute(() -> {
            try {
                JSONObject req = new JSONObject();
                req.put("enabled", enabled);
                HostApi.postJson("/api/ssh", req);
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    }

    private void confirmPower(String action, String title) {
        new AlertDialog.Builder(this)
            .setTitle(title)
            .setPositiveButton("Xác nhận", (d, w) -> sendPower(action))
            .setNegativeButton("Hủy", null)
            .show();
    }

    private void sendPower(String action) {
        executor.execute(() -> {
            try {
                JSONObject req = new JSONObject();
                req.put("action", action);
                HostApi.postJson("/api/power", req);
            } catch (Exception ignored) {
            }
        });
    }

    private void refreshStatus(boolean alsoScanWifi) {
        executor.execute(() -> {
            try {
                JSONObject st = HostApi.getJson("/api/status");
                JSONObject orientApps = null;
                try {
                    orientApps = HostApi.getJson("/api/orientation/apps");
                } catch (Exception ignored) {
                }
                if (alsoScanWifi) {
                    try {
                        JSONObject wr = HostApi.getJson("/api/wifi/scan");
                        JSONArray arr = wr.optJSONArray("networks");
                        if (arr != null) {
                            lastWifiNetworks = arr;
                        }
                    } catch (Exception ignored) {
                    }
                }
                final JSONObject finalOrient = orientApps;
                mainHandler.post(() -> applyStatus(st, finalOrient));
            } catch (Exception e) {
                mainHandler.post(() -> transportBadge.setText("Lỗi Host: " + e.getMessage()));
            }
        });
    }

    private void applyStatus(JSONObject st, JSONObject orientApps) {
        if (st == null) {
            return;
        }
        transportBadge.setText(HostApi.hasUnixSocket() ? "Unix Socket Direct" : "HTTP Fallback");

        JSONObject wifi = st.optJSONObject("wifi");
        if (wifi != null) {
            lastWifiStatus = wifi;
            boolean enabled = wifi.optBoolean("enabled", true);
            String ssid = wifi.optString("ssid", "").trim();
            int freq = wifi.optInt("freq_mhz", 0);
            String band = freq >= 4900 ? " • 5 GHz" : (freq >= 2400 ? " • 2.4 GHz" : "");
            wifiBadge.setText(!ssid.isEmpty() ? (ssid + band) : (enabled ? "Chưa kết nối" : "Đang tắt"));
            NativeUiHelper.setSwitchCheckedSilent(wifiSwitch, enabled, wifiSwitchListener);
            NativeUiHelper.populateWifiList(this, wifiContainer, lastWifiStatus, lastWifiNetworks, new NativeUiHelper.WifiActionListener() {
                @Override
                public void onConnectWifi(String targetSsid, String password) {
                    wifiBadge.setText("Đang kết nối...");
                    executor.execute(() -> {
                        try {
                            JSONObject req = new JSONObject();
                            req.put("ssid", targetSsid);
                            if (password != null && !password.isEmpty()) {
                                req.put("password", password);
                            }
                            HostApi.postJson("/api/wifi/connect", req);
                        } catch (Exception ignored) {
                        }
                        refreshStatus(false);
                    });
                }

                @Override
                public void onDisconnectWifi() {
                    wifiBadge.setText("Đang ngắt...");
                    executor.execute(() -> {
                        try {
                            HostApi.postJson("/api/wifi/disconnect", new JSONObject());
                        } catch (Exception ignored) {
                        }
                        refreshStatus(false);
                    });
                }
            });
        }

        JSONObject bt = st.optJSONObject("bluetooth");
        if (bt != null) {
            lastBtState = bt;
            boolean powered = bt.optBoolean("powered", false);
            btBadge.setText(powered ? "Đang bật" : "Đang tắt");
            NativeUiHelper.setSwitchCheckedSilent(btSwitch, powered, btSwitchListener);
            NativeUiHelper.populateBtList(this, btContainer, lastBtState, new NativeUiHelper.BtActionListener() {
                @Override
                public void onConnectBt(String mac) {
                    btBadge.setText("Đang kết nối...");
                    executor.execute(() -> {
                        try {
                            JSONObject req = new JSONObject();
                            req.put("mac", mac);
                            HostApi.postJson("/api/bt/connect", req);
                        } catch (Exception ignored) {
                        }
                        refreshStatus(false);
                    });
                }

                @Override
                public void onDisconnectBt(String mac) {
                    btBadge.setText("Đang ngắt...");
                    executor.execute(() -> {
                        try {
                            JSONObject req = new JSONObject();
                            req.put("mac", mac);
                            HostApi.postJson("/api/bt/disconnect", req);
                        } catch (Exception ignored) {
                        }
                        refreshStatus(false);
                    });
                }

                @Override
                public void onRemoveBt(String mac) {
                    btBadge.setText("Đang quên...");
                    executor.execute(() -> {
                        try {
                            JSONObject req = new JSONObject();
                            req.put("mac", mac);
                            HostApi.postJson("/api/bt/remove", req);
                        } catch (Exception ignored) {
                        }
                        refreshStatus(false);
                    });
                }
            });
        }

        JSONObject cam = st.optJSONObject("camera");
        if (cam != null) {
            String cm = cam.optString("mode", "");
            String pref = cam.optString("preferred", "front");
            if ("front".equals(cm)) {
                camBadge.setText("Cam Trước");
            } else if ("back".equals(cm)) {
                camBadge.setText("Cam Sau");
            } else {
                camBadge.setText("Chờ (" + ("back".equals(pref) ? "Sau" : "Trước") + ")");
            }
            if (!userAdjustingFocus && cam.has("focus")) {
                int f = cam.optInt("focus", 280);
                focusSeek.setProgress(Math.max(0, Math.min(1023, f)));
                focusValTv.setText("Nét tay: " + f);
            }
        }

        JSONObject ab = st.optJSONObject("autobrightness");
        if (ab != null) {
            boolean inst = ab.optBoolean("installed", false);
            boolean en = ab.optBoolean("enabled", false);
            int target = ab.optInt("target_pct", 0);
            int cur = ab.optInt("current_pct", 0);
            int paused = ab.optInt("paused_remaining", 0);
            if (!inst) {
                abBadge.setText("Chưa cài");
            } else if (!en) {
                abBadge.setText("Đã tắt");
            } else if (paused > 0) {
                abBadge.setText("Tạm dừng (" + Math.max(1, paused / 60) + "p)");
            } else {
                abBadge.setText("Đang bật (" + target + "%)");
            }
            String modeTxt = "iio_als".equals(ab.optString("sensor", "")) ? "Cảm biến ALS" : "Adaptive theo giờ & pin";
            abDetailTv.setText(modeTxt + " • Mục tiêu: " + target + "% • Hiện tại: " + cur + "%");
        }

        if (orientApps != null) {
            JSONArray pkgs = orientApps.optJSONArray("enabled");
            if (pkgs != null && pkgs.length() > 0) {
                StringBuilder sb = new StringBuilder("Đang bật xoay tự do: ");
                for (int i = 0; i < pkgs.length(); i++) {
                    if (i > 0) sb.append(", ");
                    sb.append(pkgs.optString(i));
                }
                orientListTv.setText(sb.toString());
            } else {
                orientListTv.setText("Chưa bật xoay tự do riêng cho app nào.");
            }
        }

        JSONObject ssh = st.optJSONObject("ssh");
        if (ssh != null) {
            boolean active = ssh.optBoolean("active", false);
            sshBadge.setText(active ? "SSH Bật" : "SSH Tắt");
        }

        JSONObject bat = st.optJSONObject("battery");
        JSONObject batEx = st.optJSONObject("battery_extra");
        JSONObject sys = st.optJSONObject("system");
        StringBuilder sb = new StringBuilder();
        if (bat != null && bat.has("capacity")) {
            sb.append("Pin: ").append(bat.optInt("capacity")).append("% (").append(bat.optString("status", "")).append(")");
        }
        if (batEx != null && !batEx.isNull("current_ma")) {
            sb.append(" • ").append(batEx.optInt("current_ma")).append(" mA");
        }
        if (sys != null) {
            sb.append(" • RAM trống: ").append(sys.optInt("mem_avail_mb")).append("/").append(sys.optInt("mem_total_mb")).append(" MiB");
            sb.append(" • ZRAM: ").append(sys.optInt("zram_used_mb")).append("/").append(sys.optInt("zram_total_mb")).append(" MiB");
            if (!sys.isNull("temp_c")) {
                sb.append(" • SoC: ").append(sys.optDouble("temp_c")).append("°C");
            }
        }
        if (sb.length() > 0) {
            sysTelemetryTv.setText(sb.toString());
        }
    }

    @Override
    protected void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}

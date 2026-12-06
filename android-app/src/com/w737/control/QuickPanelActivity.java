package com.w737.control;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CompoundButton;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class QuickPanelActivity extends Activity {
    public static final String EXTRA_MODE = "mode";
    public static final String MODE_WIFI = "wifi";
    public static final String MODE_BT = "bt";

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    private String currentMode = MODE_WIFI;
    private Button wifiTabBtn;
    private Button btTabBtn;
    private TextView sheetTitle;
    private TextView statusNote;
    private Switch masterSwitch;
    private Button scanBtn;
    private Button allBtSettingsBtn;
    private LinearLayout listContainer;

    private JSONObject lastWifiStatus = new JSONObject();
    private JSONArray lastWifiNetworks = new JSONArray();
    private JSONObject lastBtState = new JSONObject();
    private boolean busyAction = false;

    private final CompoundButton.OnCheckedChangeListener switchListener = (btn, isChecked) -> {
        if (busyAction) {
            return;
        }
        busyAction = true;
        if (MODE_WIFI.equals(currentMode)) {
            setStatusText(isChecked ? "Đang bật Wi-Fi..." : "Đang tắt Wi-Fi...");
            executor.execute(() -> {
                try {
                    JSONObject b = new JSONObject();
                    b.put("on", isChecked);
                    HostApi.postJson("/api/wifi/toggle", b);
                } catch (Exception ignored) {
                }
                refreshState(isChecked);
            });
        } else {
            setStatusText(isChecked ? "Đang bật Bluetooth..." : "Đang tắt Bluetooth...");
            executor.execute(() -> {
                try {
                    HostApi.btPower(isChecked);
                } catch (Exception ignored) {
                }
                BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
                refreshState(false);
            });
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        HostApi.init(getApplicationContext());
        String reqMode = getIntent() != null ? getIntent().getStringExtra(EXTRA_MODE) : null;
        if (MODE_BT.equals(reqMode)) {
            currentMode = MODE_BT;
        } else {
            currentMode = MODE_WIFI;
        }

        FrameLayout backdrop = new FrameLayout(this);
        backdrop.setBackgroundColor(Color.TRANSPARENT);
        backdrop.setOnClickListener(v -> finish());

        LinearLayout sheet = new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setClickable(true);
        sheet.setBackground(NativeUiHelper.roundBg(NativeUiHelper.C_CARD, 26, NativeUiHelper.C_BORDER, this));
        int pad = NativeUiHelper.dp(this, 18);
        sheet.setPadding(pad, NativeUiHelper.dp(this, 12), pad, pad);

        View handle = new View(this);
        handle.setBackground(NativeUiHelper.roundBg(NativeUiHelper.C_BORDER, 4, 0, this));
        LinearLayout.LayoutParams hlp = new LinearLayout.LayoutParams(
            NativeUiHelper.dp(this, 42),
            NativeUiHelper.dp(this, 4)
        );
        hlp.gravity = Gravity.CENTER_HORIZONTAL;
        hlp.bottomMargin = NativeUiHelper.dp(this, 12);
        sheet.addView(handle, hlp);

        LinearLayout topRow = new LinearLayout(this);
        topRow.setOrientation(LinearLayout.HORIZONTAL);
        topRow.setGravity(Gravity.CENTER_VERTICAL);
        sheetTitle = NativeUiHelper.makeText(this, "Internet & Wi-Fi", 18f, NativeUiHelper.C_TEXT, true);
        sheetTitle.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        topRow.addView(sheetTitle);

        masterSwitch = new Switch(this);
        topRow.addView(masterSwitch);
        sheet.addView(topRow, NativeUiHelper.rowMargin(this, 10));

        LinearLayout tabsRow = new LinearLayout(this);
        tabsRow.setOrientation(LinearLayout.HORIZONTAL);
        tabsRow.setGravity(Gravity.CENTER_VERTICAL);
        wifiTabBtn = NativeUiHelper.makeButton(this, "Wi-Fi", NativeUiHelper.C_ACCENT, NativeUiHelper.C_ACCENT_FG, v -> switchMode(MODE_WIFI));
        btTabBtn = NativeUiHelper.makeButton(this, "Bluetooth", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> switchMode(MODE_BT));
        scanBtn = NativeUiHelper.makeButton(this, "Quét", NativeUiHelper.C_CARD2, NativeUiHelper.C_ACCENT, v -> triggerScan());
        Button fullBtn = NativeUiHelper.makeButton(this, "Đầy đủ", NativeUiHelper.C_CARD2, NativeUiHelper.C_MUTED, v -> {
            startActivity(new Intent(this, MainActivity.class));
            finish();
        });

        LinearLayout.LayoutParams tabLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        tabLp.rightMargin = NativeUiHelper.dp(this, 6);
        wifiTabBtn.setLayoutParams(tabLp);
        btTabBtn.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        sLp.leftMargin = NativeUiHelper.dp(this, 6);
        scanBtn.setLayoutParams(sLp);
        fullBtn.setLayoutParams(sLp);
        tabsRow.addView(wifiTabBtn);
        tabsRow.addView(btTabBtn);
        tabsRow.addView(scanBtn);
        tabsRow.addView(fullBtn);
        sheet.addView(tabsRow, NativeUiHelper.rowMargin(this, 10));

        statusNote = NativeUiHelper.makeText(this, "Đang tải trạng thái host...", 12f, NativeUiHelper.C_MUTED, false);
        sheet.addView(statusNote, NativeUiHelper.rowMargin(this, 10));

        allBtSettingsBtn = NativeUiHelper.makeButton(
            this,
            "All Bluetooth settings",
            NativeUiHelper.C_CARD2,
            NativeUiHelper.C_ACCENT,
            v -> {
                startActivity(new Intent(this, BluetoothSettingsActivity.class));
                finish();
            }
        );
        sheet.addView(allBtSettingsBtn, NativeUiHelper.rowMargin(this, 10));

        ScrollView sv = new ScrollView(this);
        listContainer = new LinearLayout(this);
        listContainer.setOrientation(LinearLayout.VERTICAL);
        sv.addView(listContainer, new ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));
        LinearLayout.LayoutParams svLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            NativeUiHelper.dp(this, 320)
        );
        sheet.addView(sv, svLp);

        FrameLayout.LayoutParams slp = new FrameLayout.LayoutParams(
            Math.min(getResources().getDisplayMetrics().widthPixels - NativeUiHelper.dp(this, 24), NativeUiHelper.dp(this, 560)),
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        slp.gravity = Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL;
        slp.bottomMargin = NativeUiHelper.dp(this, 18);
        backdrop.addView(sheet, slp);
        setContentView(backdrop);

        updateTabVisuals();
        refreshState(true);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        String reqMode = intent != null ? intent.getStringExtra(EXTRA_MODE) : null;
        if (MODE_BT.equals(reqMode) || MODE_WIFI.equals(reqMode)) {
            currentMode = reqMode;
            updateTabVisuals();
            refreshState(true);
        }
    }

    private void switchMode(String mode) {
        currentMode = mode;
        updateTabVisuals();
        renderCurrentList();
        refreshState(MODE_WIFI.equals(mode) && lastWifiNetworks.length() == 0);
    }

    private void updateTabVisuals() {
        boolean isWifi = MODE_WIFI.equals(currentMode);
        sheetTitle.setText(isWifi ? "Internet & Wi-Fi Native" : "Bluetooth Native (WCN3990)");
        wifiTabBtn.setBackground(NativeUiHelper.roundBg(isWifi ? NativeUiHelper.C_ACCENT : NativeUiHelper.C_CARD2, 14, 0, this));
        wifiTabBtn.setTextColor(isWifi ? NativeUiHelper.C_ACCENT_FG : NativeUiHelper.C_TEXT);
        btTabBtn.setBackground(NativeUiHelper.roundBg(!isWifi ? NativeUiHelper.C_ACCENT : NativeUiHelper.C_CARD2, 14, 0, this));
        btTabBtn.setTextColor(!isWifi ? NativeUiHelper.C_ACCENT_FG : NativeUiHelper.C_TEXT);
        if (allBtSettingsBtn != null) {
            allBtSettingsBtn.setVisibility(isWifi ? View.GONE : View.VISIBLE);
        }
    }

    private void setStatusText(String msg) {
        mainHandler.post(() -> statusNote.setText(msg));
    }

    private void triggerScan() {
        if (busyAction) {
            return;
        }
        busyAction = true;
        if (MODE_WIFI.equals(currentMode)) {
            setStatusText("Đang quét mạng Wi-Fi...");
            executor.execute(() -> {
                try {
                    JSONObject res = HostApi.getJson("/api/wifi/scan");
                    JSONArray arr = res.optJSONArray("networks");
                    if (arr != null) {
                        lastWifiNetworks = arr;
                    }
                } catch (Exception ignored) {
                }
                refreshState(false);
            });
        } else {
            setStatusText("Đang quét thiết bị Bluetooth (6s)...");
            executor.execute(() -> {
                try {
                    JSONObject res = HostApi.postJson("/api/bt/scan", new JSONObject());
                    if (res.has("devices")) {
                        lastBtState = res;
                    }
                } catch (Exception ignored) {
                }
                refreshState(false);
            });
        }
    }

    private void refreshState(boolean scanWifiToo) {
        executor.execute(() -> {
            try {
                JSONObject st = HostApi.getJson("/api/status");
                JSONObject w = st.optJSONObject("wifi");
                if (w != null) {
                    lastWifiStatus = w;
                }
                JSONObject b = st.optJSONObject("bluetooth");
                if (b != null) {
                    lastBtState = b;
                }
                if (scanWifiToo && MODE_WIFI.equals(currentMode)) {
                    try {
                        JSONObject wr = HostApi.getJson("/api/wifi/scan");
                        JSONArray arr = wr.optJSONArray("networks");
                        if (arr != null) {
                            lastWifiNetworks = arr;
                        }
                    } catch (Exception ignored) {
                    }
                }
                mainHandler.post(() -> {
                    busyAction = false;
                    renderCurrentList();
                });
            } catch (Exception e) {
                mainHandler.post(() -> {
                    busyAction = false;
                    statusNote.setText("Lỗi kết nối w737-hw-daemon: " + e.getMessage());
                });
            }
        });
    }

    private void renderCurrentList() {
        String transport = HostApi.hasUnixSocket() ? "Unix Socket Direct" : "HTTP Fallback";
        if (MODE_WIFI.equals(currentMode)) {
            boolean enabled = lastWifiStatus.optBoolean("enabled", true);
            String ssid = lastWifiStatus.optString("ssid", "").trim();
            String ip = lastWifiStatus.optString("ip", "").trim();
            int freq = lastWifiStatus.optInt("freq_mhz", 0);
            String band = freq >= 4900 ? "5 GHz" : (freq >= 2400 ? "2.4 GHz" : "");
            NativeUiHelper.setSwitchCheckedSilent(masterSwitch, enabled, switchListener);
            if (!ssid.isEmpty()) {
                statusNote.setText(transport + " • Đã kết nối " + ssid + (band.isEmpty() ? "" : " (" + band + ")") + (ip.isEmpty() ? "" : " • " + ip));
            } else {
                statusNote.setText(transport + " • " + (enabled ? "Chưa kết nối mạng Wi-Fi" : "Wi-Fi đang tắt"));
            }
            NativeUiHelper.populateWifiList(
                this,
                listContainer,
                lastWifiStatus,
                lastWifiNetworks,
                new NativeUiHelper.WifiActionListener() {
                    @Override
                    public void onConnectWifi(String targetSsid, String password) {
                        busyAction = true;
                        setStatusText("Đang kết nối " + targetSsid + "...");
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
                            refreshState(false);
                        });
                    }

                    @Override
                    public void onDisconnectWifi() {
                        busyAction = true;
                        setStatusText("Đang ngắt Wi-Fi...");
                        executor.execute(() -> {
                            try {
                                HostApi.postJson("/api/wifi/disconnect", new JSONObject());
                            } catch (Exception ignored) {
                            }
                            refreshState(false);
                        });
                    }
                }
            );
        } else {
            boolean powered = lastBtState.optBoolean("powered", false);
            NativeUiHelper.setSwitchCheckedSilent(masterSwitch, powered, switchListener);
            statusNote.setText(transport + " • A2DP Audio & AVRCP Smart Dial Sync đang hoạt động");
            NativeUiHelper.populateBtList(
                this,
                listContainer,
                lastBtState,
                new NativeUiHelper.BtActionListener() {
                    @Override
                    public void onConnectBt(String mac) {
                        busyAction = true;
                        setStatusText("Đang ghép đôi & kết nối " + mac + "...");
                        executor.execute(() -> {
                            try {
                                JSONObject res = HostApi.btAction("connect", mac);
                                if (!res.optBoolean("ok", false)) {
                                    setStatusText("Kết nối " + mac + " thất bại: " + res.optString("error", ""));
                                }
                            } catch (Exception ignored) {
                            }
                            BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
                            refreshState(false);
                        });
                    }

                    @Override
                    public void onDisconnectBt(String mac) {
                        busyAction = true;
                        setStatusText("Đang ngắt " + mac + "...");
                        executor.execute(() -> {
                            try {
                                HostApi.btAction("disconnect", mac);
                            } catch (Exception ignored) {
                            }
                            BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
                            refreshState(false);
                        });
                    }

                    @Override
                    public void onRemoveBt(String mac) {
                        busyAction = true;
                        setStatusText("Đang quên thiết bị " + mac + "...");
                        executor.execute(() -> {
                            try {
                                HostApi.btAction("remove", mac);
                            } catch (Exception ignored) {
                            }
                            BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
                            refreshState(false);
                        });
                    }
                }
            );
        }
    }

    @Override
    protected void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}

package com.w737.control;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.PorterDuff;
import android.graphics.Typeface;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CompoundButton;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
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

    private BluetoothSettingsActivity.ThemeColors theme;
    private String currentMode = MODE_WIFI;
    private LinearLayout tabsRow;
    private LinearLayout btFooterRow;
    private Button wifiTabBtn;
    private Button btTabBtn;
    private TextView sheetTitle;
    private TextView statusNote;
    private ProgressBar scanSpinner;
    private Switch masterSwitch;
    private LinearLayout listContainer;

    private JSONObject lastWifiStatus = new JSONObject();
    private JSONArray lastWifiNetworks = new JSONArray();
    private JSONObject lastBtState = new JSONObject();
    private JSONArray btAvailable = new JSONArray();
    private boolean btPairMode = false;
    private boolean busyAction = false;

    private final CompoundButton.OnCheckedChangeListener switchListener = (btn, isChecked) -> {
        if (busyAction) {
            return;
        }
        busyAction = true;
        if (MODE_WIFI.equals(currentMode)) {
            setStatusText(isChecked ? "Turning on Wi-Fi..." : "Turning off Wi-Fi...");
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
            if (!isChecked) {
                btPairMode = false;
                btAvailable = new JSONArray();
                try {
                    lastBtState.put("powered", false);
                    lastBtState.put("devices", new JSONArray());
                } catch (Exception ignored) {
                }
                renderCurrentList();
                setBusySpinner(false);
            } else {
                setStatusText("Turning on Bluetooth...");
                setBusySpinner(true);
            }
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
        theme = BluetoothSettingsActivity.createThemeColors(this);
        String reqMode = getIntent() != null ? getIntent().getStringExtra(EXTRA_MODE) : null;
        currentMode = MODE_BT.equals(reqMode) ? MODE_BT : MODE_WIFI;

        FrameLayout backdrop = new FrameLayout(this);
        backdrop.setBackgroundColor(Color.TRANSPARENT);
        backdrop.setOnClickListener(v -> finish());

        LinearLayout sheet = new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setClickable(true);
        sheet.setBackground(BluetoothSettingsActivity.roundBg(this, theme.bg, 28));
        int pad = BluetoothSettingsActivity.dp(this, 20);
        sheet.setPadding(pad, BluetoothSettingsActivity.dp(this, 18), pad, BluetoothSettingsActivity.dp(this, 16));

        LinearLayout topRow = new LinearLayout(this);
        topRow.setOrientation(LinearLayout.HORIZONTAL);
        topRow.setGravity(Gravity.CENTER_VERTICAL);
        sheetTitle = makeText("Bluetooth", 20f, theme.textPrimary, true);
        sheetTitle.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        topRow.addView(sheetTitle);

        scanSpinner = new ProgressBar(this, null, android.R.attr.progressBarStyleSmall);
        scanSpinner.setVisibility(View.GONE);
        LinearLayout.LayoutParams spLp = new LinearLayout.LayoutParams(
            BluetoothSettingsActivity.dp(this, 18),
            BluetoothSettingsActivity.dp(this, 18)
        );
        spLp.rightMargin = BluetoothSettingsActivity.dp(this, 10);
        topRow.addView(scanSpinner, spLp);

        masterSwitch = new Switch(this);
        BluetoothSettingsActivity.styleSwitch(masterSwitch, theme, false);
        topRow.addView(masterSwitch);
        LinearLayout.LayoutParams topLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        topLp.bottomMargin = BluetoothSettingsActivity.dp(this, 6);
        sheet.addView(topRow, topLp);

        statusNote = makeText("Loading...", 13f, theme.textSecondary, false);
        LinearLayout.LayoutParams noteLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        noteLp.bottomMargin = BluetoothSettingsActivity.dp(this, 12);
        sheet.addView(statusNote, noteLp);

        tabsRow = new LinearLayout(this);
        tabsRow.setOrientation(LinearLayout.HORIZONTAL);
        tabsRow.setGravity(Gravity.CENTER_VERTICAL);
        wifiTabBtn = NativeUiHelper.makeButton(this, "Wi-Fi", NativeUiHelper.C_ACCENT, NativeUiHelper.C_ACCENT_FG, v -> switchMode(MODE_WIFI));
        btTabBtn = NativeUiHelper.makeButton(this, "Bluetooth", NativeUiHelper.C_CARD2, NativeUiHelper.C_TEXT, v -> switchMode(MODE_BT));
        Button scanBtn = NativeUiHelper.makeButton(this, "Scan", NativeUiHelper.C_CARD2, NativeUiHelper.C_ACCENT, v -> triggerScan());
        LinearLayout.LayoutParams tabLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        tabLp.rightMargin = BluetoothSettingsActivity.dp(this, 6);
        wifiTabBtn.setLayoutParams(tabLp);
        btTabBtn.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        sLp.leftMargin = BluetoothSettingsActivity.dp(this, 6);
        scanBtn.setLayoutParams(sLp);
        tabsRow.addView(wifiTabBtn);
        tabsRow.addView(btTabBtn);
        tabsRow.addView(scanBtn);
        sheet.addView(tabsRow, NativeUiHelper.rowMargin(this, 10));

        ScrollView sv = new ScrollView(this);
        sv.setVerticalScrollBarEnabled(false);
        listContainer = new LinearLayout(this);
        listContainer.setOrientation(LinearLayout.VERTICAL);
        sv.addView(listContainer, new ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));
        LinearLayout.LayoutParams svLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            BluetoothSettingsActivity.dp(this, 290)
        );
        sheet.addView(sv, svLp);

        btFooterRow = new LinearLayout(this);
        btFooterRow.setOrientation(LinearLayout.HORIZONTAL);
        btFooterRow.setGravity(Gravity.CENTER_VERTICAL);
        btFooterRow.setPadding(0, BluetoothSettingsActivity.dp(this, 10), 0, 0);

        Button seeMoreBtn = new Button(this);
        seeMoreBtn.setText("See more");
        seeMoreBtn.setAllCaps(false);
        seeMoreBtn.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f);
        seeMoreBtn.setTypeface(Typeface.DEFAULT_BOLD);
        seeMoreBtn.setTextColor(theme.accent);
        seeMoreBtn.setBackgroundColor(Color.TRANSPARENT);
        seeMoreBtn.setOnClickListener(v -> {
            startActivity(new Intent(this, BluetoothSettingsActivity.class));
            finish();
        });
        btFooterRow.addView(seeMoreBtn);

        View spacer = new View(this);
        spacer.setLayoutParams(new LinearLayout.LayoutParams(0, 1, 1f));
        btFooterRow.addView(spacer);

        Button doneBtn = new Button(this);
        doneBtn.setText("Done");
        doneBtn.setAllCaps(false);
        doneBtn.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f);
        doneBtn.setTypeface(Typeface.DEFAULT_BOLD);
        doneBtn.setTextColor(theme.onAccent);
        doneBtn.setBackground(BluetoothSettingsActivity.roundBg(this, theme.accent, 20));
        doneBtn.setPadding(BluetoothSettingsActivity.dp(this, 20), BluetoothSettingsActivity.dp(this, 8),
            BluetoothSettingsActivity.dp(this, 20), BluetoothSettingsActivity.dp(this, 8));
        doneBtn.setMinHeight(BluetoothSettingsActivity.dp(this, 38));
        doneBtn.setMinimumHeight(BluetoothSettingsActivity.dp(this, 38));
        doneBtn.setOnClickListener(v -> finish());
        btFooterRow.addView(doneBtn);
        sheet.addView(btFooterRow);

        FrameLayout.LayoutParams slp = new FrameLayout.LayoutParams(
            Math.min(getResources().getDisplayMetrics().widthPixels - BluetoothSettingsActivity.dp(this, 32), BluetoothSettingsActivity.dp(this, 460)),
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        slp.gravity = Gravity.CENTER;
        backdrop.addView(sheet, slp);
        setContentView(backdrop);

        updateTabVisuals();
        refreshState(MODE_WIFI.equals(currentMode));
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        String reqMode = intent != null ? intent.getStringExtra(EXTRA_MODE) : null;
        if (MODE_BT.equals(reqMode) || MODE_WIFI.equals(reqMode)) {
            currentMode = reqMode;
            updateTabVisuals();
            refreshState(MODE_WIFI.equals(currentMode));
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
        sheetTitle.setText(isWifi ? "Internet" : "Bluetooth");
        tabsRow.setVisibility(isWifi ? View.VISIBLE : View.GONE);
        btFooterRow.setVisibility(isWifi ? View.GONE : View.VISIBLE);
        wifiTabBtn.setBackground(NativeUiHelper.roundBg(isWifi ? NativeUiHelper.C_ACCENT : NativeUiHelper.C_CARD2, 14, 0, this));
        wifiTabBtn.setTextColor(isWifi ? NativeUiHelper.C_ACCENT_FG : NativeUiHelper.C_TEXT);
        btTabBtn.setBackground(NativeUiHelper.roundBg(!isWifi ? NativeUiHelper.C_ACCENT : NativeUiHelper.C_CARD2, 14, 0, this));
        btTabBtn.setTextColor(!isWifi ? NativeUiHelper.C_ACCENT_FG : NativeUiHelper.C_TEXT);
    }

    private void setStatusText(String msg) {
        mainHandler.post(() -> statusNote.setText(msg));
    }

    private void setBusySpinner(boolean show) {
        mainHandler.post(() -> scanSpinner.setVisibility(show ? View.VISIBLE : View.GONE));
    }

    private void triggerScan() {
        if (busyAction) {
            return;
        }
        busyAction = true;
        setBusySpinner(true);
        if (MODE_WIFI.equals(currentMode)) {
            setStatusText("Scanning Wi-Fi networks...");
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
            btPairMode = true;
            setStatusText("Searching for nearby devices...");
            executor.execute(() -> {
                try {
                    JSONObject res = HostApi.btScan();
                    if (res.has("devices")) {
                        lastBtState = res;
                        JSONArray all = res.optJSONArray("devices");
                        JSONArray av = new JSONArray();
                        if (all != null) {
                            for (int i = 0; i < all.length(); i++) {
                                JSONObject d = all.optJSONObject(i);
                                if (d != null && !d.optBoolean("connected", false)
                                        && !d.optBoolean("paired", false)
                                        && !d.optBoolean("bonded", false)) {
                                    av.put(d);
                                }
                            }
                        }
                        btAvailable = av;
                    }
                } catch (Exception ignored) {
                }
                refreshState(false);
            });
        }
    }

    private void refreshState(boolean scanNow) {
        setBusySpinner(true);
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
                if (scanNow && MODE_WIFI.equals(currentMode)) {
                    try {
                        JSONObject wr = HostApi.getJson("/api/wifi/scan");
                        JSONArray arr = wr.optJSONArray("networks");
                        if (arr != null) {
                            lastWifiNetworks = arr;
                        }
                    } catch (Exception ignored) {
                    }
                } else if (scanNow && MODE_BT.equals(currentMode)) {
                    try {
                        JSONObject br = HostApi.btScan();
                        if (br.has("devices")) {
                            lastBtState = br;
                        }
                    } catch (Exception ignored) {
                    }
                }
                mainHandler.post(() -> {
                    busyAction = false;
                    scanSpinner.setVisibility(View.GONE);
                    renderCurrentList();
                });
            } catch (Exception e) {
                mainHandler.post(() -> {
                    busyAction = false;
                    scanSpinner.setVisibility(View.GONE);
                    statusNote.setText("Error: " + e.getMessage());
                });
            }
        });
    }

    private void renderCurrentList() {
        if (MODE_WIFI.equals(currentMode)) {
            boolean enabled = lastWifiStatus.optBoolean("enabled", true);
            String ssid = lastWifiStatus.optString("ssid", "").trim();
            String ip = lastWifiStatus.optString("ip", "").trim();
            masterSwitch.setOnCheckedChangeListener(null);
            masterSwitch.setChecked(enabled);
            masterSwitch.setOnCheckedChangeListener(switchListener);
            BluetoothSettingsActivity.styleSwitch(masterSwitch, theme, false);
            if (!ssid.isEmpty()) {
                statusNote.setText("Connected to " + ssid + (ip.isEmpty() ? "" : " \u2022 " + ip));
            } else {
                statusNote.setText(enabled ? "Not connected" : "Wi-Fi is off");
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
                        setStatusText("Connecting to " + targetSsid + "...");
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
                        setStatusText("Disconnecting...");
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
            return;
        }

        boolean powered = lastBtState.optBoolean("powered", false);
        masterSwitch.setOnCheckedChangeListener(null);
        masterSwitch.setChecked(powered);
        masterSwitch.setOnCheckedChangeListener(switchListener);
        BluetoothSettingsActivity.styleSwitch(masterSwitch, theme, false);
        listContainer.removeAllViews();

        if (!powered) {
            statusNote.setText("Bluetooth is off");
            return;
        }

        statusNote.setText(btPairMode ? "Select a device to pair or connect" : "Tap a saved device to connect or disconnect");
        JSONArray devs = lastBtState.optJSONArray("devices");
        if (devs != null) {
            for (int i = 0; i < devs.length(); i++) {
                JSONObject d = devs.optJSONObject(i);
                if (d != null && (d.optBoolean("connected", false) || d.optBoolean("paired", false) || d.optBoolean("bonded", false))) {
                    listContainer.addView(buildBtDialogRow(d));
                }
            }
        }
        if (btPairMode && btAvailable.length() > 0) {
            TextView avHdr = makeText("Available devices", 12f, theme.accent, true);
            avHdr.setPadding(BluetoothSettingsActivity.dp(this, 8), BluetoothSettingsActivity.dp(this, 4),
                BluetoothSettingsActivity.dp(this, 8), BluetoothSettingsActivity.dp(this, 6));
            listContainer.addView(avHdr);
            for (int i = 0; i < btAvailable.length(); i++) {
                JSONObject d = btAvailable.optJSONObject(i);
                if (d != null) {
                    listContainer.addView(buildBtDialogRow(d));
                }
            }
        }
        listContainer.addView(buildPairRow());
    }

    private LinearLayout buildBtDialogRow(JSONObject d) {
        String name = d.optString("name", "").trim();
        String mac = d.optString("mac", "").trim();
        String icon = d.optString("icon", "").trim();
        int battery = d.optInt("battery", -1);
        boolean connected = d.optBoolean("connected", false);
        boolean paired = d.optBoolean("paired", false) || d.optBoolean("bonded", false);
        if (name.isEmpty()) {
            name = mac;
        }

        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setBackground(BluetoothSettingsActivity.roundBg(
            this,
            connected ? theme.accentContainer : theme.surface,
            24
        ));
        row.setPadding(BluetoothSettingsActivity.dp(this, 16), BluetoothSettingsActivity.dp(this, 12),
            BluetoothSettingsActivity.dp(this, 16), BluetoothSettingsActivity.dp(this, 12));
        LinearLayout.LayoutParams rlp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        rlp.bottomMargin = BluetoothSettingsActivity.dp(this, 8);
        row.setLayoutParams(rlp);

        ImageView iv = new ImageView(this);
        iv.setImageResource(BluetoothSettingsActivity.chooseBtIconRes(icon, name));
        iv.setColorFilter(connected ? theme.onAccentContainer : theme.textPrimary, PorterDuff.Mode.SRC_IN);
        LinearLayout.LayoutParams ilp = new LinearLayout.LayoutParams(
            BluetoothSettingsActivity.dp(this, 22),
            BluetoothSettingsActivity.dp(this, 22)
        );
        ilp.rightMargin = BluetoothSettingsActivity.dp(this, 14);
        row.addView(iv, ilp);

        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        TextView tvName = makeText(name, 15f, connected ? theme.onAccentContainer : theme.textPrimary, true);
        tvName.setSingleLine(true);
        tvName.setEllipsize(TextUtils.TruncateAt.END);
        col.addView(tvName);

        String sub = connected
            ? (battery >= 0 ? ("Active \u2022 " + battery + "% battery") : "Active")
            : (paired ? "Saved" : mac);
        col.addView(makeText(sub, 12f, connected ? theme.onAccentContainer : theme.textSecondary, false));
        row.addView(col);

        final String action = connected ? "disconnect" : "connect";
        final String label = connected ? "Disconnecting..." : "Connecting...";
        row.setOnClickListener(v -> {
            if (busyAction) {
                return;
            }
            busyAction = true;
            if ("connect".equals(action)) {
                btPairMode = false;
                btAvailable = new JSONArray();
            }
            setStatusText(label);
            setBusySpinner(true);
            executor.execute(() -> {
                try {
                    HostApi.btAction(action, mac);
                } catch (Exception ignored) {
                }
                BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
                refreshState(false);
            });
        });

        return row;
    }

    private LinearLayout buildPairRow() {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setBackground(BluetoothSettingsActivity.roundBg(this, theme.surface, 24));
        row.setPadding(BluetoothSettingsActivity.dp(this, 16), BluetoothSettingsActivity.dp(this, 12),
            BluetoothSettingsActivity.dp(this, 16), BluetoothSettingsActivity.dp(this, 12));
        ImageView iv = new ImageView(this);
        iv.setImageResource(R.drawable.ic_bt_add);
        iv.setColorFilter(theme.textPrimary, PorterDuff.Mode.SRC_IN);
        LinearLayout.LayoutParams ilp = new LinearLayout.LayoutParams(
            BluetoothSettingsActivity.dp(this, 22),
            BluetoothSettingsActivity.dp(this, 22)
        );
        ilp.rightMargin = BluetoothSettingsActivity.dp(this, 14);
        row.addView(iv, ilp);
        row.addView(makeText("Pair new device", 15f, theme.textPrimary, true));
        row.setOnClickListener(v -> triggerScan());
        return row;
    }

    private TextView makeText(String text, float sp, int color, boolean bold) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        tv.setTextColor(color);
        if (bold) {
            tv.setTypeface(Typeface.DEFAULT_BOLD);
        }
        return tv;
    }

    @Override
    protected void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}

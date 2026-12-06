package com.w737.control;

import android.app.Activity;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CompoundButton;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Full-screen Android Settings sub-page for Settings -> Connected devices -> Bluetooth
 * and android.settings.BLUETOOTH_SETTINGS intents.
 */
public class BluetoothSettingsActivity extends Activity {
    private static final long POLL_INTERVAL_MS = 4000L;

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    private Switch useBtSwitch;
    private ProgressBar scanSpinner;
    private TextView statusNote;
    private Button scanBtn;
    private LinearLayout contentContainer;

    private JSONObject lastBtState = new JSONObject();
    private boolean visible = false;
    private boolean busyAction = false;
    private boolean autoScannedThisVisit = false;

    private final Runnable pollRunnable = new Runnable() {
        @Override
        public void run() {
            if (!visible) {
                return;
            }
            if (!busyAction) {
                refreshStatus(false);
            }
            mainHandler.postDelayed(this, POLL_INTERVAL_MS);
        }
    };

    private final CompoundButton.OnCheckedChangeListener switchListener = (btn, isChecked) -> {
        if (busyAction) {
            return;
        }
        busyAction = true;
        setBusyUi(true, isChecked ? "Turning on WCN3990 Bluetooth..." : "Powering down Bluetooth radio...");
        executor.execute(() -> {
            try {
                HostApi.btPower(isChecked);
            } catch (Exception ignored) {
            }
            BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
            if (isChecked) {
                autoScannedThisVisit = false;
            }
            refreshStatus(isChecked);
        });
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        HostApi.init(getApplicationContext());

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(NativeUiHelper.C_BG);
        int pad = NativeUiHelper.dp(this, 18);
        root.setPadding(pad, NativeUiHelper.dp(this, 16), pad, pad);

        LinearLayout topBar = new LinearLayout(this);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);

        Button backBtn = NativeUiHelper.makeButton(this, "\u2190", NativeUiHelper.C_CARD, NativeUiHelper.C_TEXT, v -> finish());
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        blp.rightMargin = NativeUiHelper.dp(this, 10);
        backBtn.setLayoutParams(blp);
        topBar.addView(backBtn);

        TextView titleTv = NativeUiHelper.makeText(this, getString(R.string.bt_settings_title), 22f, NativeUiHelper.C_TEXT, true);
        titleTv.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        topBar.addView(titleTv);

        scanSpinner = new ProgressBar(this, null, android.R.attr.progressBarStyleSmall);
        scanSpinner.setVisibility(View.GONE);
        LinearLayout.LayoutParams spLp = new LinearLayout.LayoutParams(
            NativeUiHelper.dp(this, 20),
            NativeUiHelper.dp(this, 20)
        );
        spLp.rightMargin = NativeUiHelper.dp(this, 10);
        scanSpinner.setLayoutParams(spLp);
        topBar.addView(scanSpinner);

        scanBtn = NativeUiHelper.makeButton(
            this,
            "Pair new device",
            NativeUiHelper.C_CARD2,
            NativeUiHelper.C_ACCENT,
            v -> triggerScan()
        );
        topBar.addView(scanBtn);
        root.addView(topBar, NativeUiHelper.rowMargin(this, 14));

        LinearLayout toggleCard = new LinearLayout(this);
        toggleCard.setOrientation(LinearLayout.HORIZONTAL);
        toggleCard.setGravity(Gravity.CENTER_VERTICAL);
        toggleCard.setBackground(NativeUiHelper.roundBg(NativeUiHelper.C_CARD2, 24, NativeUiHelper.C_BORDER, this));
        int cp = NativeUiHelper.dp(this, 18);
        toggleCard.setPadding(cp, NativeUiHelper.dp(this, 14), cp, NativeUiHelper.dp(this, 14));

        TextView useLabel = NativeUiHelper.makeText(this, "Use Bluetooth", 17f, NativeUiHelper.C_TEXT, true);
        useLabel.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        toggleCard.addView(useLabel);

        useBtSwitch = new Switch(this);
        toggleCard.addView(useBtSwitch);
        toggleCard.setOnClickListener(v -> useBtSwitch.performClick());
        root.addView(toggleCard, NativeUiHelper.rowMargin(this, 10));

        statusNote = NativeUiHelper.makeText(this, "Checking WCN3990 Bluetooth state...", 13f, NativeUiHelper.C_MUTED, false);
        root.addView(statusNote, NativeUiHelper.rowMargin(this, 14));

        ScrollView sv = new ScrollView(this);
        sv.setLayoutParams(new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        contentContainer = new LinearLayout(this);
        contentContainer.setOrientation(LinearLayout.VERTICAL);
        sv.addView(contentContainer, new ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));
        root.addView(sv);

        setContentView(root);
    }

    @Override
    protected void onStart() {
        super.onStart();
        visible = true;
        autoScannedThisVisit = false;
        refreshStatus(false);
        mainHandler.removeCallbacks(pollRunnable);
        mainHandler.postDelayed(pollRunnable, POLL_INTERVAL_MS);
    }

    @Override
    protected void onStop() {
        visible = false;
        mainHandler.removeCallbacks(pollRunnable);
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }

    private void setBusyUi(boolean busy, String message) {
        mainHandler.post(() -> {
            scanSpinner.setVisibility(busy ? View.VISIBLE : View.GONE);
            scanBtn.setEnabled(!busy);
            if (message != null) {
                statusNote.setText(message);
            }
        });
    }

    private void triggerScan() {
        if (busyAction) {
            return;
        }
        busyAction = true;
        setBusyUi(true, "Scanning nearby Bluetooth devices (6s)...");
        executor.execute(() -> {
            try {
                JSONObject res = HostApi.btScan();
                if (res != null && res.has("devices")) {
                    lastBtState = res;
                }
            } catch (Exception ignored) {
            }
            refreshStatus(false);
        });
    }

    private void refreshStatus(boolean forceScanIfPowered) {
        executor.execute(() -> {
            try {
                JSONObject st = HostApi.getStatus();
                JSONObject bt = st.optJSONObject("bluetooth");
                if (bt != null) {
                    lastBtState = bt;
                }
                boolean powered = bt != null && bt.optBoolean("powered", false);
                if (powered && (forceScanIfPowered || !autoScannedThisVisit) && visible) {
                    autoScannedThisVisit = true;
                    setBusyUi(true, "Scanning nearby Bluetooth devices...");
                    try {
                        JSONObject scanRes = HostApi.btScan();
                        if (scanRes != null && scanRes.has("devices")) {
                            lastBtState = scanRes;
                        }
                    } catch (Exception ignored) {
                    }
                }
                mainHandler.post(() -> {
                    busyAction = false;
                    scanSpinner.setVisibility(View.GONE);
                    scanBtn.setEnabled(true);
                    renderDevices();
                });
            } catch (Exception e) {
                mainHandler.post(() -> {
                    busyAction = false;
                    scanSpinner.setVisibility(View.GONE);
                    scanBtn.setEnabled(true);
                    statusNote.setText("Error talking to w737-hw-daemon: " + e.getMessage());
                });
            }
        });
    }

    private void performBtAction(String action, String mac, String msg) {
        if (busyAction) {
            return;
        }
        busyAction = true;
        setBusyUi(true, msg);
        executor.execute(() -> {
            String err = "";
            try {
                JSONObject res = HostApi.btAction(action, mac);
                if (res != null && !res.optBoolean("ok", true)) {
                    err = res.optString("error", "action failed");
                }
            } catch (Exception e) {
                err = e.getMessage() != null ? e.getMessage() : "exception";
            }
            BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
            final String finalErr = err;
            refreshStatus(false);
            if (!finalErr.isEmpty()) {
                mainHandler.post(() -> statusNote.setText("Bluetooth " + action + " failed: " + finalErr));
            }
        });
    }

    private void renderDevices() {
        boolean powered = lastBtState.optBoolean("powered", false);
        NativeUiHelper.setSwitchCheckedSilent(useBtSwitch, powered, switchListener);
        scanBtn.setVisibility(powered ? View.VISIBLE : View.GONE);
        contentContainer.removeAllViews();

        if (!powered) {
            statusNote.setText("Bluetooth off");
            LinearLayout infoCard = NativeUiHelper.makeCard(this, "Radio Power Saving Active", null);
            infoCard.addView(NativeUiHelper.makeText(
                this,
                "When Bluetooth is turned off, your WCN3990 Bluetooth radio is powered down to save battery.",
                14f,
                NativeUiHelper.C_MUTED,
                false
            ));
            contentContainer.addView(infoCard);
            return;
        }

        statusNote.setText("WCN3990 Bluetooth on \u00b7 A2DP + AVRCP Smart Dial synced with Android volume");
        JSONArray devs = lastBtState.optJSONArray("devices");
        List<JSONObject> saved = new ArrayList<>();
        List<JSONObject> available = new ArrayList<>();
        if (devs != null) {
            for (int i = 0; i < devs.length(); i++) {
                JSONObject d = devs.optJSONObject(i);
                if (d == null) {
                    continue;
                }
                if (d.optBoolean("connected", false) || d.optBoolean("paired", false) || d.optBoolean("bonded", false)) {
                    saved.add(d);
                } else {
                    available.add(d);
                }
            }
        }

        NativeUiHelper.BtActionListener listener = new NativeUiHelper.BtActionListener() {
            @Override
            public void onConnectBt(String mac) {
                performBtAction("connect", mac, "Connecting " + mac + "...");
            }

            @Override
            public void onDisconnectBt(String mac) {
                performBtAction("disconnect", mac, "Disconnecting " + mac + "...");
            }

            @Override
            public void onRemoveBt(String mac) {
                performBtAction("remove", mac, "Forgetting " + mac + "...");
            }
        };

        LinearLayout savedCard = NativeUiHelper.makeCard(this, "Saved & Connected Devices", null);
        if (saved.isEmpty()) {
            savedCard.addView(NativeUiHelper.makeText(this, "No paired devices yet.", 13f, NativeUiHelper.C_MUTED, false));
        } else {
            for (JSONObject d : saved) {
                savedCard.addView(NativeUiHelper.buildBtDeviceRow(this, d, listener));
            }
        }
        contentContainer.addView(savedCard);

        LinearLayout availCard = NativeUiHelper.makeCard(this, "Available Devices", null);
        if (available.isEmpty()) {
            availCard.addView(NativeUiHelper.makeText(
                this,
                "No nearby unpaired devices found. Tap \"Pair new device\" to scan again.",
                13f,
                NativeUiHelper.C_MUTED,
                false
            ));
        } else {
            for (JSONObject d : available) {
                availCard.addView(NativeUiHelper.buildBtDeviceRow(this, d, listener));
            }
        }
        contentContainer.addView(availCard);
    }
}

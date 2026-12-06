package com.w737.control;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.PorterDuff;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.widget.CompoundButton;
import android.widget.ImageButton;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Native Material You Bluetooth Settings sub-page embedded inside Android 16
 * Settings -> Connected devices via ActivityEmbedding (no W737 branding or task jump).
 */
public class BluetoothSettingsActivity extends Activity {
    private static final long POLL_INTERVAL_MS = 4000L;

    public static final class ThemeColors {
        public final boolean night;
        public final int bg;
        public final int surface;
        public final int surfaceVariant;
        public final int divider;
        public final int textPrimary;
        public final int textSecondary;
        public final int accent;
        public final int onAccent;
        public final int accentContainer;
        public final int onAccentContainer;
        public final int switchTrackOff;

        ThemeColors(Context ctx) {
            int uiMode = ctx.getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
            this.night = (uiMode == Configuration.UI_MODE_NIGHT_YES);
            if (night) {
                this.bg = resolveSysColor(ctx, android.R.color.system_neutral1_900, "#1F1F1F");
                this.surface = resolveSysColor(ctx, android.R.color.system_neutral1_800, "#2B2B2D");
                this.surfaceVariant = resolveSysColor(ctx, android.R.color.system_neutral1_700, "#38393D");
                this.divider = Color.argb(38, 255, 255, 255);
                this.textPrimary = resolveSysColor(ctx, android.R.color.system_neutral1_50, "#E3E3E3");
                this.textSecondary = resolveSysColor(ctx, android.R.color.system_neutral2_200, "#C4C7C5");
                this.accent = resolveSysColor(ctx, android.R.color.system_accent1_200, "#A8C7FA");
                this.onAccent = resolveSysColor(ctx, android.R.color.system_accent1_900, "#062E6F");
                this.accentContainer = resolveSysColor(ctx, android.R.color.system_accent1_200, "#A8C7FA");
                this.onAccentContainer = resolveSysColor(ctx, android.R.color.system_accent1_900, "#062E6F");
                this.switchTrackOff = Color.parseColor("#444746");
            } else {
                this.bg = resolveSysColor(ctx, android.R.color.system_neutral1_50, "#F7F9FC");
                this.surface = resolveSysColor(ctx, android.R.color.system_neutral1_0, "#FFFFFF");
                this.surfaceVariant = resolveSysColor(ctx, android.R.color.system_neutral1_100, "#E8EDF5");
                this.divider = Color.argb(26, 0, 0, 0);
                this.textPrimary = resolveSysColor(ctx, android.R.color.system_neutral1_900, "#1F1F1F");
                this.textSecondary = resolveSysColor(ctx, android.R.color.system_neutral2_600, "#444746");
                this.accent = resolveSysColor(ctx, android.R.color.system_accent1_600, "#0B57D0");
                this.onAccent = resolveSysColor(ctx, android.R.color.system_neutral1_0, "#FFFFFF");
                this.accentContainer = resolveSysColor(ctx, android.R.color.system_accent1_100, "#D3E3FD");
                this.onAccentContainer = resolveSysColor(ctx, android.R.color.system_accent1_900, "#041E49");
                this.switchTrackOff = Color.parseColor("#747775");
            }
        }

        private static int resolveSysColor(Context ctx, int resId, String fallbackHex) {
            try {
                return ctx.getColor(resId);
            } catch (Exception ignored) {
                return Color.parseColor(fallbackHex);
            }
        }
    }

    public static ThemeColors createThemeColors(Context ctx) {
        return new ThemeColors(ctx);
    }

    public static int dp(Context ctx, int value) {
        return Math.round(TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value,
            ctx.getResources().getDisplayMetrics()
        ));
    }

    public static GradientDrawable roundBg(Context ctx, int color, int radiusDp) {
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(color);
        gd.setCornerRadius(dp(ctx, radiusDp));
        return gd;
    }

    public static GradientDrawable circleBg(int color) {
        GradientDrawable gd = new GradientDrawable();
        gd.setShape(GradientDrawable.OVAL);
        gd.setColor(color);
        return gd;
    }

    public static int chooseBtIconRes(String icon, String name) {
        String combined = ((icon != null ? icon : "") + " " + (name != null ? name : "")).toLowerCase(Locale.US);
        if (combined.contains("audio") || combined.contains("headset") || combined.contains("headphone")
                || combined.contains("buds") || combined.contains("earbud") || combined.contains("speaker")) {
            return R.drawable.ic_bt_audio;
        }
        if (combined.contains("mouse")) {
            return R.drawable.ic_bt_mouse;
        }
        if (combined.contains("keyboard")) {
            return R.drawable.ic_bt_keyboard;
        }
        if (combined.contains("gaming") || combined.contains("gamepad") || combined.contains("joystick")
                || combined.contains("controller") || combined.contains("xbox") || combined.contains("dualsense")) {
            return R.drawable.ic_bt_gamepad;
        }
        return R.drawable.ic_tile_bt;
    }

    public static void styleSwitch(Switch sw, ThemeColors colors, boolean onAccentBar) {
        int[][] states = new int[][] {
            new int[] { android.R.attr.state_checked },
            new int[] {}
        };
        int thumbOn = onAccentBar ? colors.bg : colors.onAccent;
        int thumbOff = colors.night ? Color.parseColor("#8E918F") : Color.parseColor("#747775");
        int trackOn = onAccentBar ? colors.onAccentContainer : colors.accent;
        int trackOff = onAccentBar
            ? (colors.night ? Color.parseColor("#5C5F61") : Color.parseColor("#C4C7C5"))
            : colors.switchTrackOff;
        sw.setThumbTintList(new ColorStateList(states, new int[] { thumbOn, thumbOff }));
        sw.setTrackTintList(new ColorStateList(states, new int[] { trackOn, trackOff }));
    }

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    private ThemeColors theme;
    private LinearLayout switchCard;
    private TextView switchLabel;
    private Switch useBtSwitch;
    private ProgressBar scanSpinner;
    private LinearLayout contentContainer;

    private JSONObject lastBtState = new JSONObject();
    private JSONArray scannedAvailable = new JSONArray();
    private boolean visible = false;
    private boolean busyAction = false;
    private boolean isScanning = false;
    private boolean pairModeActive = false;

    private final Runnable pollRunnable = new Runnable() {
        @Override
        public void run() {
            if (!visible) {
                return;
            }
            if (!busyAction) {
                refreshStatus();
            }
            mainHandler.postDelayed(this, POLL_INTERVAL_MS);
        }
    };

    private final CompoundButton.OnCheckedChangeListener switchListener = (btn, isChecked) -> {
        if (busyAction) {
            return;
        }
        busyAction = true;
        if (!isChecked) {
            pairModeActive = false;
            scannedAvailable = new JSONArray();
            isScanning = false;
            try {
                lastBtState.put("powered", false);
                lastBtState.put("devices", new JSONArray());
            } catch (Exception ignored) {
            }
            renderDevices();
            setBusyUi(false);
        } else {
            isScanning = false;
            setBusyUi(true);
        }
        executor.execute(() -> {
            try {
                HostApi.btPower(isChecked);
            } catch (Exception ignored) {
            }
            BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
            refreshStatus();
        });
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        HostApi.init(getApplicationContext());
        theme = createThemeColors(this);

        Window win = getWindow();
        if (win != null) {
            win.setStatusBarColor(theme.bg);
            win.setNavigationBarColor(theme.bg);
        }

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(theme.bg);
        int hPad = dp(this, 20);
        root.setPadding(hPad, dp(this, 18), hPad, dp(this, 16));

        LinearLayout topBar = new LinearLayout(this);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);
        topBar.setPadding(dp(this, 4), dp(this, 4), dp(this, 4), dp(this, 14));

        boolean showBack = !isTaskRoot() || getResources().getConfiguration().screenWidthDp < 600;
        if (showBack) {
            TextView backArrow = makeText("\u2190", 22f, theme.textPrimary, false);
            backArrow.setPadding(0, dp(this, 4), dp(this, 16), dp(this, 4));
            backArrow.setOnClickListener(v -> finish());
            topBar.addView(backArrow);
        }

        TextView titleTv = makeText(getString(R.string.bt_settings_title), 24f, theme.textPrimary, false);
        titleTv.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        topBar.addView(titleTv);

        scanSpinner = new ProgressBar(this, null, android.R.attr.progressBarStyleSmall);
        scanSpinner.setVisibility(View.GONE);
        topBar.addView(scanSpinner, new LinearLayout.LayoutParams(dp(this, 20), dp(this, 20)));
        root.addView(topBar);

        switchCard = new LinearLayout(this);
        switchCard.setOrientation(LinearLayout.HORIZONTAL);
        switchCard.setGravity(Gravity.CENTER_VERTICAL);
        switchCard.setBackground(roundBg(this, theme.surface, 28));
        switchCard.setPadding(dp(this, 20), dp(this, 16), dp(this, 18), dp(this, 16));

        switchLabel = makeText("Use Bluetooth", 19f, theme.textPrimary, false);
        switchLabel.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        switchCard.addView(switchLabel);

        useBtSwitch = new Switch(this);
        styleSwitch(useBtSwitch, theme, false);
        switchCard.addView(useBtSwitch);
        switchCard.setOnClickListener(v -> useBtSwitch.performClick());
        LinearLayout.LayoutParams swLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        swLp.bottomMargin = dp(this, 16);
        root.addView(switchCard, swLp);

        ScrollView sv = new ScrollView(this);
        sv.setVerticalScrollBarEnabled(false);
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
        refreshStatus();
        mainHandler.removeCallbacks(pollRunnable);
        mainHandler.postDelayed(pollRunnable, POLL_INTERVAL_MS);
    }

    @Override
    protected void onStop() {
        visible = false;
        pairModeActive = false;
        scannedAvailable = new JSONArray();
        mainHandler.removeCallbacks(pollRunnable);
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }

    private void setBusyUi(boolean busy) {
        mainHandler.post(() -> scanSpinner.setVisibility((busy || isScanning) ? View.VISIBLE : View.GONE));
    }

    private void triggerScan() {
        if (busyAction) {
            return;
        }
        busyAction = true;
        pairModeActive = true;
        isScanning = true;
        renderDevices();
        setBusyUi(true);
        executor.execute(() -> {
            try {
                JSONObject res = HostApi.btScan();
                if (res != null && res.has("devices")) {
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
                    scannedAvailable = av;
                }
            } catch (Exception ignored) {
            }
            isScanning = false;
            refreshStatus();
        });
    }

    private void refreshStatus() {
        executor.execute(() -> {
            try {
                JSONObject st = HostApi.getStatus();
                JSONObject bt = st.optJSONObject("bluetooth");
                if (bt != null) {
                    lastBtState = bt;
                }
                mainHandler.post(() -> {
                    busyAction = false;
                    isScanning = false;
                    scanSpinner.setVisibility(View.GONE);
                    renderDevices();
                });
            } catch (Exception e) {
                mainHandler.post(() -> {
                    busyAction = false;
                    isScanning = false;
                    scanSpinner.setVisibility(View.GONE);
                    renderUnavailable(e.getMessage());
                });
            }
        });
    }

    private void performBtAction(String action, String mac) {
        if (busyAction) {
            return;
        }
        busyAction = true;
        if ("connect".equals(action)) {
            pairModeActive = false;
            scannedAvailable = new JSONArray();
        }
        setBusyUi(true);
        executor.execute(() -> {
            try {
                HostApi.btAction(action, mac);
            } catch (Exception ignored) {
            }
            BluetoothSettingsProvider.notifySettingsChanged(getApplicationContext());
            refreshStatus();
        });
    }

    private void updateSwitchCardStyle(boolean powered) {
        switchCard.setBackground(roundBg(this, powered ? theme.accentContainer : theme.surface, 28));
        switchLabel.setTextColor(powered ? theme.onAccentContainer : theme.textPrimary);
        styleSwitch(useBtSwitch, theme, powered);
    }

    private void renderUnavailable(String msg) {
        contentContainer.removeAllViews();
        TextView note = makeText(
            "Bluetooth service unavailable" + (msg != null && !msg.isEmpty() ? ": " + msg : ""),
            14f,
            theme.textSecondary,
            false
        );
        note.setPadding(dp(this, 8), dp(this, 12), dp(this, 8), dp(this, 12));
        contentContainer.addView(note);
    }

    private void renderDevices() {
        boolean powered = lastBtState.optBoolean("powered", false);
        useBtSwitch.setOnCheckedChangeListener(null);
        useBtSwitch.setChecked(powered);
        useBtSwitch.setOnCheckedChangeListener(switchListener);
        updateSwitchCardStyle(powered);
        contentContainer.removeAllViews();

        if (!powered) {
            TextView offNote = makeText(
                "When Bluetooth is turned on, your device can communicate with other nearby Bluetooth devices.",
                14f,
                theme.textSecondary,
                false
            );
            offNote.setPadding(dp(this, 8), dp(this, 8), dp(this, 8), dp(this, 8));
            contentContainer.addView(offNote);
            return;
        }

        // Pair new device action card (Material You Android 16 style)
        LinearLayout pairCard = createGroupContainer();
        pairCard.addView(buildActionRow(
            R.drawable.ic_bt_add,
            "Pair new device",
            isScanning ? "Searching for nearby devices\u2026" : "Search for nearby devices",
            v -> triggerScan()
        ));
        contentContainer.addView(pairCard);

        JSONArray devs = lastBtState.optJSONArray("devices");
        List<JSONObject> saved = new ArrayList<>();
        if (devs != null) {
            for (int i = 0; i < devs.length(); i++) {
                JSONObject d = devs.optJSONObject(i);
                if (d == null) {
                    continue;
                }
                if (d.optBoolean("connected", false) || d.optBoolean("paired", false) || d.optBoolean("bonded", false)) {
                    saved.add(d);
                }
            }
        }

        if (!saved.isEmpty()) {
            addSectionHeader("Saved devices");
            LinearLayout savedGroup = createGroupContainer();
            for (int i = 0; i < saved.size(); i++) {
                if (i > 0) {
                    savedGroup.addView(makeDivider());
                }
                savedGroup.addView(buildDeviceRow(saved.get(i), true));
            }
            contentContainer.addView(savedGroup);
        }

        if (pairModeActive) {
            addSectionHeader("Available devices");
            LinearLayout availGroup = createGroupContainer();
            if (isScanning) {
                TextView empty = makeText("Searching for nearby devices\u2026", 14f, theme.textSecondary, false);
                empty.setPadding(dp(this, 20), dp(this, 18), dp(this, 20), dp(this, 18));
                availGroup.addView(empty);
            } else if (scannedAvailable.length() == 0) {
                TextView empty = makeText("No nearby devices found. Tap \"Pair new device\" to search again.", 14f, theme.textSecondary, false);
                empty.setPadding(dp(this, 20), dp(this, 18), dp(this, 20), dp(this, 18));
                availGroup.addView(empty);
            } else {
                for (int i = 0; i < scannedAvailable.length(); i++) {
                    JSONObject avDev = scannedAvailable.optJSONObject(i);
                    if (avDev == null) {
                        continue;
                    }
                    if (availGroup.getChildCount() > 0) {
                        availGroup.addView(makeDivider());
                    }
                    availGroup.addView(buildDeviceRow(avDev, false));
                }
            }
            contentContainer.addView(availGroup);
        }
    }

    private LinearLayout createGroupContainer() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setBackground(roundBg(this, theme.surface, 24));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        lp.bottomMargin = dp(this, 14);
        box.setLayoutParams(lp);
        return box;
    }

    private void addSectionHeader(String title) {
        TextView hdr = makeText(title, 14f, theme.accent, true);
        hdr.setPadding(dp(this, 12), dp(this, 4), dp(this, 12), dp(this, 8));
        contentContainer.addView(hdr);
    }

    private View makeDivider() {
        View d = new View(this);
        d.setBackgroundColor(theme.divider);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            dp(this, 1)
        );
        lp.leftMargin = dp(this, 68);
        lp.rightMargin = dp(this, 16);
        d.setLayoutParams(lp);
        return d;
    }

    private LinearLayout buildActionRow(int iconRes, String title, String subtitle, View.OnClickListener onClick) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(this, 18), dp(this, 15), dp(this, 18), dp(this, 15));
        row.setOnClickListener(onClick);

        LinearLayout badge = new LinearLayout(this);
        badge.setGravity(Gravity.CENTER);
        badge.setBackground(circleBg(theme.accentContainer));
        ImageView iv = new ImageView(this);
        iv.setImageResource(iconRes);
        iv.setColorFilter(theme.onAccentContainer, PorterDuff.Mode.SRC_IN);
        badge.addView(iv, new LinearLayout.LayoutParams(dp(this, 20), dp(this, 20)));
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(dp(this, 40), dp(this, 40));
        blp.rightMargin = dp(this, 14);
        row.addView(badge, blp);

        LinearLayout textCol = new LinearLayout(this);
        textCol.setOrientation(LinearLayout.VERTICAL);
        textCol.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        textCol.addView(makeText(title, 16f, theme.textPrimary, false));
        if (subtitle != null && !subtitle.isEmpty()) {
            TextView sub = makeText(subtitle, 13f, theme.textSecondary, false);
            textCol.addView(sub);
        }
        row.addView(textCol);
        return row;
    }

    private LinearLayout buildDeviceRow(JSONObject d, boolean isSaved) {
        String name = d.optString("name", "Unknown device").trim();
        String mac = d.optString("mac", "").trim();
        String icon = d.optString("icon", "").trim();
        int battery = d.optInt("battery", -1);
        boolean connected = d.optBoolean("connected", false);

        if (name.isEmpty()) {
            name = mac;
        }

        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(this, 18), dp(this, 14), dp(this, 12), dp(this, 14));

        LinearLayout badge = new LinearLayout(this);
        badge.setGravity(Gravity.CENTER);
        badge.setBackground(circleBg(connected ? theme.accentContainer : theme.surfaceVariant));
        ImageView iv = new ImageView(this);
        iv.setImageResource(chooseBtIconRes(icon, name));
        iv.setColorFilter(connected ? theme.onAccentContainer : theme.textPrimary, PorterDuff.Mode.SRC_IN);
        badge.addView(iv, new LinearLayout.LayoutParams(dp(this, 20), dp(this, 20)));
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(dp(this, 40), dp(this, 40));
        blp.rightMargin = dp(this, 14);
        row.addView(badge, blp);

        LinearLayout textCol = new LinearLayout(this);
        textCol.setOrientation(LinearLayout.VERTICAL);
        textCol.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        TextView nameTv = makeText(name, 16f, theme.textPrimary, connected);
        nameTv.setSingleLine(true);
        nameTv.setEllipsize(TextUtils.TruncateAt.END);
        textCol.addView(nameTv);

        String summary;
        if (connected) {
            summary = battery >= 0 ? ("Connected \u2022 " + battery + "% battery") : "Connected";
        } else if (isSaved) {
            summary = "Saved";
        } else {
            summary = mac;
        }
        TextView subTv = makeText(summary, 13f, connected ? theme.accent : theme.textSecondary, false);
        textCol.addView(subTv);
        row.addView(textCol);

        final String finalName = name;
        row.setOnClickListener(v -> {
            if (connected) {
                performBtAction("disconnect", mac);
            } else {
                performBtAction("connect", mac);
            }
        });

        if (isSaved) {
            ImageButton gearBtn = new ImageButton(this);
            gearBtn.setImageResource(R.drawable.ic_settings_gear);
            gearBtn.setColorFilter(theme.textSecondary, PorterDuff.Mode.SRC_IN);
            gearBtn.setBackgroundColor(Color.TRANSPARENT);
            gearBtn.setContentDescription("Device details");
            gearBtn.setPadding(dp(this, 10), dp(this, 10), dp(this, 10), dp(this, 10));
            gearBtn.setOnClickListener(v -> showDeviceDetailsDialog(finalName, mac, connected, battery));
            row.addView(gearBtn, new LinearLayout.LayoutParams(dp(this, 42), dp(this, 42)));
        }

        return row;
    }

    private void showDeviceDetailsDialog(String name, String mac, boolean connected, int battery) {
        StringBuilder msg = new StringBuilder();
        msg.append(connected ? "Status: Connected" : "Status: Saved");
        if (battery >= 0) {
            msg.append("\nBattery: ").append(battery).append("%");
        }
        msg.append("\nMAC address: ").append(mac);

        new AlertDialog.Builder(this)
            .setTitle(name)
            .setMessage(msg.toString())
            .setPositiveButton(connected ? "Disconnect" : "Connect",
                (dlg, w) -> performBtAction(connected ? "disconnect" : "connect", mac))
            .setNegativeButton("Forget", (dlg, w) -> performBtAction("remove", mac))
            .setNeutralButton("Close", null)
            .show();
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
}

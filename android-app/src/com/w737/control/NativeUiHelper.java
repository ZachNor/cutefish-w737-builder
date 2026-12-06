package com.w737.control;

import android.app.AlertDialog;
import android.content.Context;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.text.InputType;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Switch;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

public final class NativeUiHelper {
    public static final int C_BG = Color.parseColor("#121318");
    public static final int C_CARD = Color.parseColor("#1D1F27");
    public static final int C_CARD2 = Color.parseColor("#262934");
    public static final int C_TEXT = Color.parseColor("#E6E8F0");
    public static final int C_MUTED = Color.parseColor("#A1A7B8");
    public static final int C_ACCENT = Color.parseColor("#A8C7FA");
    public static final int C_ACCENT_FG = Color.parseColor("#0B2347");
    public static final int C_OK = Color.parseColor("#8CD8A8");
    public static final int C_DANGER = Color.parseColor("#F2B8B5");
    public static final int C_DANGER_BG = Color.parseColor("#3B2024");
    public static final int C_BORDER = Color.parseColor("#313646");

    public interface WifiActionListener {
        void onConnectWifi(String ssid, String password);
        void onDisconnectWifi();
    }

    public interface BtActionListener {
        void onConnectBt(String mac);
        void onDisconnectBt(String mac);
        void onRemoveBt(String mac);
    }

    public interface StringConsumer {
        void accept(String value);
    }

    private NativeUiHelper() {}

    public static int dp(Context ctx, int value) {
        return Math.round(TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value,
            ctx.getResources().getDisplayMetrics()
        ));
    }

    public static GradientDrawable roundBg(int fillColor, int radiusDp, int strokeColor, Context ctx) {
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(fillColor);
        gd.setCornerRadius(dp(ctx, radiusDp));
        if (strokeColor != 0) {
            gd.setStroke(dp(ctx, 1), strokeColor);
        }
        return gd;
    }

    public static TextView makeText(Context ctx, String text, float sp, int color, boolean bold) {
        TextView tv = new TextView(ctx);
        tv.setText(text);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        tv.setTextColor(color);
        if (bold) {
            tv.setTypeface(Typeface.DEFAULT_BOLD);
        }
        return tv;
    }

    public static TextView makeChip(Context ctx, String text, int bgColor, int fgColor) {
        TextView tv = makeText(ctx, text, 11f, fgColor, true);
        tv.setBackground(roundBg(bgColor, 10, 0, ctx));
        int hPad = dp(ctx, 8);
        int vPad = dp(ctx, 3);
        tv.setPadding(hPad, vPad, hPad, vPad);
        return tv;
    }

    public static Button makeButton(Context ctx, String label, int bgColor, int fgColor, View.OnClickListener onClick) {
        Button b = new Button(ctx);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f);
        b.setTextColor(fgColor);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setBackground(roundBg(bgColor, 14, 0, ctx));
        int h = dp(ctx, 14);
        int v = dp(ctx, 8);
        b.setPadding(h, v, h, v);
        b.setMinHeight(dp(ctx, 38));
        b.setMinimumHeight(dp(ctx, 38));
        if (onClick != null) {
            b.setOnClickListener(onClick);
        }
        return b;
    }

    public static LinearLayout makeCard(Context ctx, String title, TextView rightBadge) {
        LinearLayout card = new LinearLayout(ctx);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(roundBg(C_CARD, 20, C_BORDER, ctx));
        int p = dp(ctx, 16);
        card.setPadding(p, p, p, p);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        lp.bottomMargin = dp(ctx, 12);
        card.setLayoutParams(lp);

        LinearLayout hdr = new LinearLayout(ctx);
        hdr.setOrientation(LinearLayout.HORIZONTAL);
        hdr.setGravity(Gravity.CENTER_VERTICAL);
        TextView t = makeText(ctx, title, 16f, C_TEXT, true);
        LinearLayout.LayoutParams tlp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        t.setLayoutParams(tlp);
        hdr.addView(t);
        if (rightBadge != null) {
            hdr.addView(rightBadge);
        }
        LinearLayout.LayoutParams hlp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        hlp.bottomMargin = dp(ctx, 10);
        hdr.setLayoutParams(hlp);
        card.addView(hdr);
        return card;
    }

    public static LinearLayout.LayoutParams rowMargin(Context ctx, int bottomDp) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        lp.bottomMargin = dp(ctx, bottomDp);
        return lp;
    }

    public static void setSwitchCheckedSilent(Switch sw, boolean checked, android.widget.CompoundButton.OnCheckedChangeListener listener) {
        sw.setOnCheckedChangeListener(null);
        sw.setChecked(checked);
        sw.setOnCheckedChangeListener(listener);
    }

    public static void showWifiPasswordDialog(Context ctx, String ssid, StringConsumer onSubmit) {
        EditText input = new EditText(ctx);
        input.setHint("Nhập mật khẩu Wi-Fi (8+ ký tự)");
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        input.setTextColor(C_TEXT);
        input.setHintTextColor(C_MUTED);
        LinearLayout wrap = new LinearLayout(ctx);
        int p = dp(ctx, 18);
        wrap.setPadding(p, dp(ctx, 8), p, 0);
        wrap.addView(input, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));
        new AlertDialog.Builder(ctx)
            .setTitle("Kết nối " + ssid)
            .setView(wrap)
            .setPositiveButton("Kết nối", (d, w) -> {
                String pw = input.getText() != null ? input.getText().toString() : "";
                if (onSubmit != null) {
                    onSubmit.accept(pw);
                }
            })
            .setNegativeButton("Hủy", null)
            .show();
    }

    public static void populateWifiList(
            Context ctx,
            LinearLayout container,
            JSONObject wifiStatus,
            JSONArray networks,
            WifiActionListener listener) {
        container.removeAllViews();
        String curSsid = wifiStatus != null ? wifiStatus.optString("ssid", "").trim() : "";
        boolean enabled = wifiStatus == null || wifiStatus.optBoolean("enabled", true);

        if (!enabled) {
            TextView tv = makeText(ctx, "Wi-Fi đang tắt. Gạt công tắc ở trên để bật lại.", 13f, C_MUTED, false);
            container.addView(tv);
            return;
        }

        if (networks == null || networks.length() == 0) {
            if (!curSsid.isEmpty()) {
                LinearLayout row = buildWifiRow(ctx, curSsid, -1, "", true, 0, listener);
                container.addView(row);
            } else {
                TextView tv = makeText(ctx, "Chưa thấy mạng Wi-Fi nào. Nhấn Quét để tìm.", 13f, C_MUTED, false);
                container.addView(tv);
            }
            return;
        }

        for (int i = 0; i < networks.length(); i++) {
            JSONObject net = networks.optJSONObject(i);
            if (net == null) {
                continue;
            }
            String ssid = net.optString("ssid", "").trim();
            if (ssid.isEmpty()) {
                continue;
            }
            boolean active = net.optBoolean("active", false) || ssid.equals(curSsid);
            int signal = net.optInt("signal", 0);
            String sec = net.optString("security", "").trim();
            int freq = net.optInt("freq_mhz", 0);
            if (freq <= 0 && active && wifiStatus != null) {
                freq = wifiStatus.optInt("freq_mhz", 0);
            }
            container.addView(buildWifiRow(ctx, ssid, signal, sec, active, freq, listener));
        }
    }

    private static LinearLayout buildWifiRow(
            Context ctx,
            String ssid,
            int signal,
            String sec,
            boolean active,
            int freqMhz,
            WifiActionListener listener) {
        LinearLayout row = new LinearLayout(ctx);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setBackground(roundBg(C_CARD2, 14, active ? C_ACCENT : 0, ctx));
        int p = dp(ctx, 12);
        row.setPadding(p, p, p, p);
        row.setLayoutParams(rowMargin(ctx, 8));

        LinearLayout infoCol = new LinearLayout(ctx);
        infoCol.setOrientation(LinearLayout.VERTICAL);
        infoCol.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView title = makeText(ctx, ssid, 14f, C_TEXT, true);
        title.setMaxLines(1);
        title.setEllipsize(TextUtils.TruncateAt.END);
        infoCol.addView(title);

        StringBuilder sub = new StringBuilder();
        if (active) {
            sub.append("Đã kết nối");
        } else {
            sub.append(sec.isEmpty() || "--".equals(sec) ? "Mở (không mật khẩu)" : sec);
        }
        if (signal >= 0) {
            sub.append(" • ").append(signal).append("%");
        }
        if (freqMhz >= 4900) {
            sub.append(" • 5 GHz (Khuyên dùng cho BT)");
        } else if (freqMhz >= 2400) {
            sub.append(" • 2.4 GHz");
        }
        infoCol.addView(makeText(ctx, sub.toString(), 12f, active ? C_OK : C_MUTED, false));
        row.addView(infoCol);

        Button actBtn = makeButton(
            ctx,
            active ? "Ngắt" : "Kết nối",
            active ? C_DANGER_BG : C_ACCENT,
            active ? C_DANGER : C_ACCENT_FG,
            v -> {
                if (listener == null) {
                    return;
                }
                if (active) {
                    listener.onDisconnectWifi();
                } else {
                    boolean open = sec.isEmpty() || "--".equals(sec) || "OPEN".equalsIgnoreCase(sec);
                    if (open) {
                        listener.onConnectWifi(ssid, "");
                    } else {
                        showWifiPasswordDialog(ctx, ssid, pw -> listener.onConnectWifi(ssid, pw));
                    }
                }
            }
        );
        LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        blp.leftMargin = dp(ctx, 10);
        actBtn.setLayoutParams(blp);
        row.addView(actBtn);
        return row;
    }

    public static void populateBtList(
            Context ctx,
            LinearLayout container,
            JSONObject btState,
            BtActionListener listener) {
        container.removeAllViews();
        boolean powered = btState != null && btState.optBoolean("powered", false);
        JSONArray devs = btState != null ? btState.optJSONArray("devices") : null;
        if (!powered) {
            container.addView(makeText(ctx, "Bluetooth đang tắt. Gạt công tắc ở trên để bật.", 13f, C_MUTED, false));
            return;
        }
        if (devs == null || devs.length() == 0) {
            container.addView(makeText(ctx, "Chưa thấy thiết bị Bluetooth. Bấm Quét để tìm tai nghe/chuột/tay cầm.", 13f, C_MUTED, false));
            return;
        }
        for (int i = 0; i < devs.length(); i++) {
            JSONObject d = devs.optJSONObject(i);
            if (d == null) {
                continue;
            }
            String mac = d.optString("mac", "").trim();
            String name = d.optString("name", mac).trim();
            boolean conn = d.optBoolean("connected", false);
            boolean paired = d.optBoolean("paired", false);
            boolean bonded = d.optBoolean("bonded", false);

            LinearLayout row = new LinearLayout(ctx);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setBackground(roundBg(C_CARD2, 14, conn ? C_ACCENT : 0, ctx));
            int p = dp(ctx, 12);
            row.setPadding(p, p, p, p);
            row.setLayoutParams(rowMargin(ctx, 8));

            LinearLayout col = new LinearLayout(ctx);
            col.setOrientation(LinearLayout.VERTICAL);
            col.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

            TextView nameTv = makeText(ctx, name.isEmpty() ? mac : name, 14f, C_TEXT, true);
            nameTv.setMaxLines(1);
            nameTv.setEllipsize(TextUtils.TruncateAt.END);
            col.addView(nameTv);

            String sub;
            int subColor = C_MUTED;
            if (conn) {
                sub = "Đang kết nối • " + mac;
                subColor = C_OK;
            } else if (paired && !bonded) {
                sub = "Chưa bond mã hóa (bấm Kết nối để tự sửa) • " + mac;
                subColor = C_DANGER;
            } else if (paired || bonded) {
                sub = "Đã ghép đôi • " + mac;
            } else {
                sub = "Khả dụng • " + mac;
            }
            col.addView(makeText(ctx, sub, 12f, subColor, false));
            row.addView(col);

            Button connBtn = makeButton(
                ctx,
                conn ? "Ngắt" : "Kết nối",
                conn ? C_DANGER_BG : C_ACCENT,
                conn ? C_DANGER : C_ACCENT_FG,
                v -> {
                    if (listener == null) {
                        return;
                    }
                    if (conn) {
                        listener.onDisconnectBt(mac);
                    } else {
                        listener.onConnectBt(mac);
                    }
                }
            );
            LinearLayout.LayoutParams clp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            );
            clp.leftMargin = dp(ctx, 8);
            connBtn.setLayoutParams(clp);
            row.addView(connBtn);

            if (paired || bonded) {
                Button rmBtn = makeButton(
                    ctx,
                    "Quên",
                    C_CARD,
                    C_MUTED,
                    v -> {
                        if (listener != null) {
                            listener.onRemoveBt(mac);
                        }
                    }
                );
                LinearLayout.LayoutParams rlp = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT
                );
                rlp.leftMargin = dp(ctx, 6);
                rmBtn.setLayoutParams(rlp);
                row.addView(rmBtn);
            }
            container.addView(row);
        }
    }
}

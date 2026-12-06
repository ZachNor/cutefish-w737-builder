package com.w737.control;

import android.content.Intent;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

import org.json.JSONObject;

import java.io.File;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class WifiTileService extends TileService {
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    @Override
    public void onStartListening() {
        super.onStartListening();
        HostApi.init(getApplicationContext());
        executor.execute(() -> {
            String ssid = "";
            String band = "";
            boolean enabled = false;
            boolean ok = false;
            try {
                JSONObject st = HostApi.getJson("/api/status");
                JSONObject wifi = st.optJSONObject("wifi");
                if (wifi != null) {
                    ssid = wifi.optString("ssid", "").trim();
                    int freq = wifi.optInt("freq_mhz", 0);
                    if (freq >= 4900) {
                        band = "5 GHz";
                    } else if (freq >= 2400) {
                        band = "2.4 GHz";
                    }
                    enabled = wifi.optBoolean("enabled", true);
                    ok = true;
                }
            } catch (Exception ignored) {
            }
            final String finalSsid = ssid;
            final String finalBand = band;
            final boolean isEnabled = enabled;
            final boolean reachable = ok;
            mainHandler.post(() -> {
                Tile tile = getQsTile();
                if (tile == null) {
                    return;
                }
                tile.setLabel(getString(R.string.tile_wifi_label));
                if (!reachable) {
                    tile.setState(Tile.STATE_UNAVAILABLE);
                    tile.setSubtitle("Mất kết nối host");
                } else if (!finalSsid.isEmpty()) {
                    tile.setState(Tile.STATE_ACTIVE);
                    tile.setSubtitle(finalBand.isEmpty() ? finalSsid : (finalSsid + " • " + finalBand));
                } else if (isEnabled) {
                    tile.setState(Tile.STATE_INACTIVE);
                    tile.setSubtitle("Chưa kết nối");
                } else {
                    tile.setState(Tile.STATE_INACTIVE);
                    tile.setSubtitle("Đang tắt");
                }
                tile.updateTile();
            });
        });
    }

    @Override
    public void onClick() {
        HostApi.init(getApplicationContext());
        unlockAndRun(() -> {
            if (new File("/sys/class/net/wlan0").exists()) {
                Intent panel = new Intent("android.settings.panel.action.INTERNET_CONNECTIVITY");
                if (panel.resolveActivity(getPackageManager()) != null) {
                    TileLaunchHelper.launchIntent(this, panel, 2001);
                    return;
                }
                Intent wifiSettings = new Intent(Settings.ACTION_WIFI_SETTINGS);
                if (wifiSettings.resolveActivity(getPackageManager()) != null) {
                    TileLaunchHelper.launchIntent(this, wifiSettings, 2002);
                    return;
                }
            }
            TileLaunchHelper.launchSheet(this, QuickPanelActivity.MODE_WIFI);
        });
    }

    @Override
    public void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}

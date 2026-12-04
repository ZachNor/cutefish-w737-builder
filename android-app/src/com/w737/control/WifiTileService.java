package com.w737.control;

import android.content.Intent;
import android.os.Handler;
import android.os.Looper;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

import org.json.JSONObject;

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
            boolean ok = false;
            try {
                JSONObject st = HostApi.getJson("/api/status");
                JSONObject wifi = st.optJSONObject("wifi");
                if (wifi != null) {
                    ssid = wifi.optString("ssid", "").trim();
                    ok = true;
                }
            } catch (Exception ignored) {
            }
            final String finalSsid = ssid;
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
                    tile.setSubtitle(finalSsid);
                } else {
                    tile.setState(Tile.STATE_INACTIVE);
                    tile.setSubtitle("Chưa kết nối");
                }
                tile.updateTile();
            });
        });
    }

    @Override
    public void onClick() {
        unlockAndRun(() -> {
            Intent intent = new Intent(this, MainActivity.class);
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivityAndCollapse(intent);
        });
    }

    @Override
    public void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}

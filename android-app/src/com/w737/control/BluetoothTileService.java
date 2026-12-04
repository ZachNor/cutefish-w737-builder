package com.w737.control;

import android.os.Handler;
import android.os.Looper;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class BluetoothTileService extends TileService {
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private volatile boolean currentPowered = false;

    private void refreshTile() {
        executor.execute(() -> {
            boolean ok = false;
            boolean powered = false;
            String connectedName = "";
            try {
                JSONObject st = HostApi.getJson("/api/status");
                JSONObject bt = st.optJSONObject("bluetooth");
                if (bt != null) {
                    ok = true;
                    powered = bt.optBoolean("powered", false);
                    JSONArray devs = bt.optJSONArray("devices");
                    if (devs != null) {
                        for (int i = 0; i < devs.length(); i++) {
                            JSONObject d = devs.optJSONObject(i);
                            if (d != null && d.optBoolean("connected", false)) {
                                connectedName = d.optString("name", "").trim();
                                break;
                            }
                        }
                    }
                }
            } catch (Exception ignored) {
            }
            currentPowered = powered;
            final boolean reachable = ok;
            final boolean isPowered = powered;
            final String devName = connectedName;
            mainHandler.post(() -> {
                Tile tile = getQsTile();
                if (tile == null) {
                    return;
                }
                tile.setLabel(getString(R.string.tile_bt_label));
                if (!reachable) {
                    tile.setState(Tile.STATE_UNAVAILABLE);
                    tile.setSubtitle("Mất kết nối host");
                } else if (isPowered) {
                    tile.setState(Tile.STATE_ACTIVE);
                    tile.setSubtitle(devName.isEmpty() ? "Đang bật" : devName);
                } else {
                    tile.setState(Tile.STATE_INACTIVE);
                    tile.setSubtitle("Đang tắt");
                }
                tile.updateTile();
            });
        });
    }

    @Override
    public void onStartListening() {
        super.onStartListening();
        HostApi.init(getApplicationContext());
        refreshTile();
    }

    @Override
    public void onClick() {
        HostApi.init(getApplicationContext());
        final boolean target = !currentPowered;
        executor.execute(() -> {
            try {
                JSONObject body = new JSONObject();
                body.put("on", target);
                HostApi.postJson("/api/bt/power", body);
            } catch (Exception ignored) {
            }
            refreshTile();
        });
    }

    @Override
    public void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}

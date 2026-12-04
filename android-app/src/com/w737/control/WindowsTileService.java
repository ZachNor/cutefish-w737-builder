package com.w737.control;

import android.app.AlertDialog;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

import org.json.JSONObject;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class WindowsTileService extends TileService {
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    @Override
    public void onStartListening() {
        super.onStartListening();
        HostApi.init(getApplicationContext());
        Tile tile = getQsTile();
        if (tile != null) {
            tile.setLabel(getString(R.string.tile_win_label));
            tile.setSubtitle("Khởi động lại");
            tile.setState(Tile.STATE_INACTIVE);
            tile.updateTile();
        }
    }

    @Override
    public void onClick() {
        HostApi.init(getApplicationContext());
        unlockAndRun(() -> {
            AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("Chuyển sang Windows 11 ARM?")
                .setMessage("Máy sẽ khởi động lại ngay vào Windows 11 ARM.")
                .setPositiveButton("Chuyển ngay", (d, w) -> executor.execute(() -> {
                    try {
                        JSONObject body = new JSONObject();
                        body.put("action", "reboot_windows");
                        HostApi.postJson("/api/power", body);
                    } catch (Exception ignored) {
                    }
                }))
                .setNegativeButton("Hủy", null)
                .create();
            showDialog(dialog);
        });
    }

    @Override
    public void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}

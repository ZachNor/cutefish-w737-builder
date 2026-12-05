package com.w737.control;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.database.ContentObserver;
import android.net.Uri;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.provider.Settings;

import org.json.JSONObject;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class BrightnessSyncService extends Service {
    private static final String CHANNEL_ID = "w737_sync";
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private ContentObserver observer;
    private int lastSentPct = -1;
    private boolean isForeground = false;
    private Notification syncNotif;

    private final Runnable syncRunnable = () -> {
        int raw = Settings.System.getInt(getContentResolver(), Settings.System.SCREEN_BRIGHTNESS, 128);
        int pct = Math.max(2, Math.min(100, Math.round(raw * 100f / 255f)));
        if (pct == lastSentPct) {
            return;
        }
        lastSentPct = pct;
        executor.execute(() -> {
            try {
                JSONObject body = new JSONObject();
                body.put("percent", pct);
                HostApi.postJson("/api/brightness", body);
            } catch (Exception ignored) {
                lastSentPct = -1;
            }
        });
    };

    @Override
    public void onCreate() {
        super.onCreate();
        HostApi.init(getApplicationContext());
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null) {
            NotificationChannel ch = new NotificationChannel(
                CHANNEL_ID,
                "W737 Display Sync",
                NotificationManager.IMPORTANCE_MIN
            );
            ch.setShowBadge(false);
            nm.createNotificationChannel(ch);
        }

        syncNotif = new Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_w737)
            .setContentTitle("W737 Control")
            .setContentText("Đồng bộ độ sáng Super AMOLED")
            .setOngoing(true)
            .build();
        tryStartForeground();

        Uri uri = Settings.System.getUriFor(Settings.System.SCREEN_BRIGHTNESS);
        observer = new ContentObserver(mainHandler) {
            @Override
            public void onChange(boolean selfChange) {
                mainHandler.removeCallbacks(syncRunnable);
                mainHandler.postDelayed(syncRunnable, 60);
            }
        };
        getContentResolver().registerContentObserver(uri, false, observer);
    }

    private void tryStartForeground() {
        if (isForeground || syncNotif == null) {
            return;
        }
        try {
            startForeground(1, syncNotif);
            isForeground = true;
        } catch (Throwable ignored) {
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        tryStartForeground();
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        mainHandler.removeCallbacks(syncRunnable);
        if (observer != null) {
            getContentResolver().unregisterContentObserver(observer);
        }
        executor.shutdownNow();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}

package com.w737.control;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.database.ContentObserver;
import android.media.AudioManager;
import android.net.LocalSocket;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;

import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class BrightnessSyncService extends Service {
    private static final String CHANNEL_ID = "w737_sync";
    private static final String ACTION_VOLUME_CHANGED = "android.media.VOLUME_CHANGED_ACTION";
    private static final String ACTION_MUTE_CHANGED = "android.media.STREAM_MUTE_CHANGED_ACTION";
    private static final String EXTRA_STREAM_TYPE = "android.media.EXTRA_VOLUME_STREAM_TYPE";

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private ContentObserver brightnessObserver;
    private BroadcastReceiver volumeReceiver;
    private AudioManager audioManager;

    private volatile boolean running = false;
    private volatile LocalSocket activeSubSock = null;
    private Thread subscribeThread;

    private int lastSentPct = -1;
    private volatile int lastHostIdx = -1;
    private volatile boolean lastHostMuted = false;
    private volatile long suppressVolPushUntilMs = 0L;
    private int pendingVolPct = -1;
    private boolean pendingVolMuted = false;
    private boolean isForeground = false;
    private Notification syncNotif;

    private final Runnable syncBrightnessRunnable = () -> {
        if (new File("/dev/w737_backlight/brightness").exists()) {
            return;
        }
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

    private final Runnable pushVolumeRunnable = () -> {
        final int pct = pendingVolPct;
        final boolean muted = pendingVolMuted;
        if (pct < 0) {
            return;
        }
        executor.execute(() -> {
            try {
                JSONObject body = new JSONObject();
                body.put("percent", pct);
                body.put("muted", muted);
                HostApi.postJson("/api/volume", body);
            } catch (Exception ignored) {
            }
        });
    };

    private void onAndroidVolumeChanged() {
        if (audioManager == null) {
            return;
        }
        int maxIdx = Math.max(1, audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC));
        int idx = Math.max(0, Math.min(maxIdx, audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)));
        boolean muted = audioManager.isStreamMute(AudioManager.STREAM_MUSIC) || idx == 0;
        long now = SystemClock.uptimeMillis();
        if (now < suppressVolPushUntilMs && idx == lastHostIdx && muted == lastHostMuted) {
            return;
        }
        int pct = Math.max(0, Math.min(100, Math.round(idx * 100f / maxIdx)));
        pendingVolPct = pct;
        pendingVolMuted = muted;
        mainHandler.removeCallbacks(pushVolumeRunnable);
        mainHandler.postDelayed(pushVolumeRunnable, 45);
    }

    private void applyHostSinkVolume(int percent, boolean muted, String reason) {
        if (audioManager == null) {
            return;
        }
        int maxIdx = Math.max(1, audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC));
        int clampedPct = Math.max(0, Math.min(100, percent));
        int targetIdx = muted ? 0 : Math.max(1, Math.min(maxIdx, Math.round(clampedPct * maxIdx / 100f)));
        if (clampedPct == 0) {
            targetIdx = 0;
        }
        lastHostIdx = targetIdx;
        lastHostMuted = muted || targetIdx == 0;
        suppressVolPushUntilMs = SystemClock.uptimeMillis() + 550L;

        final int finalIdx = targetIdx;
        final boolean showUi = "change".equals(reason);
        mainHandler.post(() -> {
            try {
                int cur = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC);
                if (cur != finalIdx) {
                    audioManager.setStreamVolume(
                        AudioManager.STREAM_MUSIC,
                        finalIdx,
                        showUi ? AudioManager.FLAG_SHOW_UI : 0
                    );
                }
            } catch (Exception ignored) {
            }
        });
    }

    private void subscribeLoop() {
        while (running) {
            if (!HostApi.hasUnixSocket()) {
                try {
                    Thread.sleep(2500);
                } catch (InterruptedException ignored) {
                    return;
                }
                continue;
            }
            LocalSocket sock = null;
            try {
                sock = HostApi.openSubscribeSocket(0);
                activeSubSock = sock;
                BufferedReader br = new BufferedReader(
                    new InputStreamReader(sock.getInputStream(), StandardCharsets.UTF_8)
                );
                String line;
                while (running && (line = br.readLine()) != null) {
                    String trimmed = line.trim();
                    if (trimmed.isEmpty()) {
                        continue;
                    }
                    try {
                        JSONObject ev = new JSONObject(trimmed);
                        if ("sink_volume".equals(ev.optString("event"))) {
                            int pct = ev.optInt("percent", -1);
                            boolean muted = ev.optBoolean("muted", false);
                            String reason = ev.optString("reason", "sync");
                            if (pct >= 0) {
                                applyHostSinkVolume(pct, muted, reason);
                            }
                        }
                    } catch (Exception ignored) {
                    }
                }
            } catch (Exception ignored) {
            } finally {
                activeSubSock = null;
                if (sock != null) {
                    try {
                        sock.close();
                    } catch (Exception ignored) {
                    }
                }
            }
            if (running) {
                try {
                    Thread.sleep(2000);
                } catch (InterruptedException ignored) {
                    return;
                }
            }
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        HostApi.init(getApplicationContext());
        audioManager = (AudioManager) getSystemService(Context.AUDIO_SERVICE);

        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null) {
            NotificationChannel ch = new NotificationChannel(
                CHANNEL_ID,
                "W737 Hardware Sync",
                NotificationManager.IMPORTANCE_MIN
            );
            ch.setShowBadge(false);
            nm.createNotificationChannel(ch);
        }

        boolean nativeBacklight = new File("/dev/w737_backlight/brightness").exists();
        syncNotif = new Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_w737)
            .setContentTitle("W737 Native Sync")
            .setContentText(nativeBacklight
                ? "Đồng bộ âm lượng hợp nhất & CMF Smart Dial"
                : "Đồng bộ độ sáng Super AMOLED & âm lượng")
            .setOngoing(true)
            .build();
        tryStartForeground();

        if (!nativeBacklight) {
            Uri uri = Settings.System.getUriFor(Settings.System.SCREEN_BRIGHTNESS);
            brightnessObserver = new ContentObserver(mainHandler) {
                @Override
                public void onChange(boolean selfChange) {
                    mainHandler.removeCallbacks(syncBrightnessRunnable);
                    mainHandler.postDelayed(syncBrightnessRunnable, 60);
                }
            };
            getContentResolver().registerContentObserver(uri, false, brightnessObserver);
        }

        volumeReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null) {
                    return;
                }
                int stream = intent.getIntExtra(EXTRA_STREAM_TYPE, AudioManager.STREAM_MUSIC);
                if (stream == AudioManager.STREAM_MUSIC) {
                    onAndroidVolumeChanged();
                }
            }
        };
        IntentFilter filter = new IntentFilter();
        filter.addAction(ACTION_VOLUME_CHANGED);
        filter.addAction(ACTION_MUTE_CHANGED);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(volumeReceiver, filter, Context.RECEIVER_EXPORTED);
        } else {
            registerReceiver(volumeReceiver, filter);
        }

        running = true;
        subscribeThread = new Thread(this::subscribeLoop, "W737SinkSub");
        subscribeThread.setDaemon(true);
        subscribeThread.start();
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
        running = false;
        mainHandler.removeCallbacks(syncBrightnessRunnable);
        mainHandler.removeCallbacks(pushVolumeRunnable);
        if (brightnessObserver != null) {
            getContentResolver().unregisterContentObserver(brightnessObserver);
        }
        if (volumeReceiver != null) {
            try {
                unregisterReceiver(volumeReceiver);
            } catch (Exception ignored) {
            }
        }
        LocalSocket sock = activeSubSock;
        if (sock != null) {
            try {
                sock.close();
            } catch (Exception ignored) {
            }
        }
        if (subscribeThread != null) {
            subscribeThread.interrupt();
        }
        executor.shutdownNow();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}

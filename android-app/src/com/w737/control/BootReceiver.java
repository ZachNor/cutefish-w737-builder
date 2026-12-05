package com.w737.control;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        HostApi.init(context);
        if (Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())) {
            Intent svc = new Intent(context, BrightnessSyncService.class);
            try {
                context.startForegroundService(svc);
            } catch (Throwable t) {
                try {
                    context.startService(svc);
                } catch (Throwable ignored) {
                }
            }
        }
    }
}

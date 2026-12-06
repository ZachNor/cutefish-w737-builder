package com.w737.control;

import android.app.PendingIntent;
import android.content.Intent;
import android.os.Build;
import android.service.quicksettings.TileService;

public final class TileLaunchHelper {
    private TileLaunchHelper() {}

    @SuppressWarnings("deprecation")
    public static void launchIntent(TileService service, Intent intent, int requestCode) {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        if (Build.VERSION.SDK_INT >= 34) {
            PendingIntent pi = PendingIntent.getActivity(
                service,
                requestCode,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
            );
            service.startActivityAndCollapse(pi);
        } else {
            service.startActivityAndCollapse(intent);
        }
    }

    public static void launchSheet(TileService service, String mode) {
        Intent intent = new Intent(service, QuickPanelActivity.class);
        intent.putExtra(QuickPanelActivity.EXTRA_MODE, mode);
        launchIntent(service, intent, mode.hashCode());
    }
}

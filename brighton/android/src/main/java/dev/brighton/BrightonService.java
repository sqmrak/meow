package dev.brighton;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;
import android.util.Log;

public final class BrightonService extends Service implements BrightonSession.Listener {
    private static final String CHANNEL = "ios";
    private static final int NOTIFICATION = 1;
    static final String STOP = "dev.brighton.STOP";
    static final String PREPARE = "dev.brighton.PREPARE";
    static final String REPLACE = "dev.brighton.REPLACE";
    private BrightonSession session;
    private PowerManager.WakeLock wake;
    private String lastMessage;

    private Notification notification(String message) {
        PendingIntent stop = PendingIntent.getService(this, 1,
            new Intent(this, BrightonService.class).setAction(STOP), PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        return new Notification.Builder(this, CHANNEL).setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle("brighton · " + session.guest().name).setContentText(message)
            .setOngoing(true).setOnlyAlertOnce(true).setCategory(Notification.CATEGORY_SERVICE)
            .addAction(new Notification.Action.Builder(null, getString(R.string.brighton_notification_stop), stop).build()).build();
    }
    @Override public void onCreate() {
        super.onCreate();
        session = BrightonSession.get(this);
        NotificationManager notifications = getSystemService(NotificationManager.class);
        notifications.deleteNotificationChannel(BrightonLegacyNames.OLD_CHANNEL);
        notifications.createNotificationChannel(new NotificationChannel(CHANNEL, getString(R.string.brighton_notification_channel), NotificationManager.IMPORTANCE_LOW));
        try {
            Notification notification = notification(getString(R.string.brighton_notification_starting));
            if (Build.VERSION.SDK_INT >= 34) startForeground(NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
            else startForeground(NOTIFICATION, notification);
            wake = getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "brighton:ios");
            wake.acquire();
            session.attachService(this);
        } catch (RuntimeException failure) {
            Log.e("Brighton", "foreground service failed", failure);
            session.serviceFailed(failure);
            stopSelf();
        }
    }
    @Override public int onStartCommand(Intent intent, int flags, int id) {
        if (wake == null || !wake.isHeld()) { stopSelf(); return START_NOT_STICKY; }
        if (intent != null && STOP.equals(intent.getAction())) session.stop();
        else if (intent != null && (PREPARE.equals(intent.getAction()) || REPLACE.equals(intent.getAction()))) {
            try { session.prepare(REPLACE.equals(intent.getAction()), new BrightonPreparationOptions(
                intent.getLongExtra("disk_bytes", BrightonPreparationOptions.DEFAULT_BYTES),
                intent.getIntExtra("flags", BrightonPreparationOptions.ALL), BrightonGuest.at(intent.getIntExtra("guest", 0))),
                intent.getStringExtra("profile")); }
            catch (IllegalArgumentException failure) { session.serviceFailed(failure); }
        }
        else session.start(intent == null ? null : intent.getStringExtra("profile"));
        return START_NOT_STICKY;
    }
    @Override public void changed(BrightonSession.Status status) {
        if (!status.hasSession && !status.busy) { stopSelf(); return; }
        String message = status.running ? getString(R.string.brighton_background_running) : status.message;
        if (!message.equals(lastMessage)) {
            getSystemService(NotificationManager.class).notify(NOTIFICATION, notification(message));
            lastMessage = message;
        }
    }
    @Override public void onDestroy() {
        if (session != null) {
            session.detachService(this);
            session.stop();
        }
        if (wake != null && wake.isHeld()) wake.release();
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }
    @Override public IBinder onBind(Intent intent) { return null; }
}

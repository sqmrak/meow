package dev.brighton;

import android.content.Context;
import android.os.Build;
import android.os.PowerManager;
import android.util.Log;

final class BrightonThermal {
    private Api29 listener;
    private volatile int status;
    int status() { return status; }
    void start(Context context) {
        if (Build.VERSION.SDK_INT < 29 || listener != null) return;
        PowerManager manager = context.getSystemService(PowerManager.class);
        if (manager == null) return;
        Api29 candidate = new Api29(manager);
        try {
            candidate.start();
            listener = candidate;
        } catch (RuntimeException failure) {
            candidate.active = false;
            Log.w("Brighton", "thermal monitoring unavailable", failure);
        }
    }
    void stop() {
        if (listener != null) {
            try { listener.stop(); }
            catch (RuntimeException failure) { Log.w("Brighton", "thermal listener cleanup failed", failure); }
            listener = null;
        }
        status = 0;
    }
    // android 9 has no thermal status listener or its callback class
    private final class Api29 implements PowerManager.OnThermalStatusChangedListener {
        private final PowerManager manager;
        private volatile boolean active;
        Api29(PowerManager manager) { this.manager = manager; }
        void start() {
            status = manager.getCurrentThermalStatus();
            active = true;
            manager.addThermalStatusListener(this);
        }
        void stop() { active = false; manager.removeThermalStatusListener(this); }
        @Override public void onThermalStatusChanged(int value) {
            if (!active) return;
            status = value;
            Log.i("Brighton", "thermal status: " + value);
        }
    }
}

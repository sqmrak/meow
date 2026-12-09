package dev.brighton;

import android.content.Context;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;

/* feeds the phone's accelerometer to the ios while the screen is visible */
public final class BrightonMotion implements SensorEventListener {
    private final SensorManager manager;
    private final Sensor sensor;
    private final BrightonSession session;

    public BrightonMotion(Context context, BrightonSession session) {
        this.session = session;
        manager = context.getSystemService(SensorManager.class);
        sensor = manager == null ? null : manager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER);
    }

    /* false on a phone without an accelerometer, the activity then sends fixed quarter turns */
    public boolean start() {
        return sensor != null && manager.registerListener(this, sensor, SensorManager.SENSOR_DELAY_GAME);
    }

    public void stop() {
        if (manager != null) manager.unregisterListener(this);
    }

    @Override public void onSensorChanged(SensorEvent event) {
        if (event.values.length < 3) return;
        session.acceleration(BrightonRotation.iosMilliG(event.values[0]),
            BrightonRotation.iosMilliG(event.values[1]), BrightonRotation.iosMilliG(event.values[2]));
    }

    @Override public void onAccuracyChanged(Sensor sensor, int accuracy) {}
}

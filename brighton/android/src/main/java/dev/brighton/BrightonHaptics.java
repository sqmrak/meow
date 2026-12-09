package dev.brighton;

import android.content.Context;
import android.media.AudioAttributes;
import android.os.VibrationEffect;
import android.os.Vibrator;
import java.util.Arrays;

final class BrightonHaptics {
    private final Vibrator vibrator;
    private final AudioAttributes buttons = new AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION).build();
    private final AudioAttributes ios = new AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_NOTIFICATION).build();

    BrightonHaptics(Context context) {
        vibrator = context.getSystemService(Vibrator.class);
    }

    private boolean available() { return vibrator != null && vibrator.hasVibrator(); }

    void button() {
        if (!available()) return;
        vibrator.vibrate(VibrationEffect.createOneShot(18, 160), buttons);
    }

    void play(long[] durations, int[] amplitudes, int count) {
        if (!available()) return;
        if (count == 0) { vibrator.cancel(); return; }
        vibrator.vibrate(VibrationEffect.createWaveform(Arrays.copyOf(durations, count),
            Arrays.copyOf(amplitudes, count), -1), ios);
    }

    void cancel() { if (available()) vibrator.cancel(); }
}

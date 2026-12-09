package dev.brighton;

/* the ios audio is produced on the ios clock, which falls behind the phone clock whenever a game frame
   takes longer than it should: a fixed rate track then runs dry and the sound breaks up with the picture.
   this picks a playback rate from the queued frames so a slow ios plays low instead of with gaps */
final class BrightonAudioPacer {
    static final double TARGET_SECONDS = 0.08;
    static final double SLOWEST = 0.85;
    static final double FASTEST = 1.03;
    private static final double SMOOTHING = 0.1;
    private double factor = 1;

    static int targetFrames(int rate) { return (int)(rate * TARGET_SECONDS); }

    /* 80 ms queued plays at full speed; less slows down to 85 percent at empty, more speeds up to 103 percent at 160 ms */
    static double wanted(long queued, int rate) {
        double fill = (double)Math.max(queued, 0) / targetFrames(rate);
        if (fill < 1) return SLOWEST + (1 - SLOWEST) * fill;
        return Math.min(FASTEST, 1 + (FASTEST - 1) * (fill - 1));
    }

    void reset() { factor = 1; }

    /* the rate to set on the track, moved gradually so a short stall does not bend the pitch audibly */
    int next(long queued, int rate) {
        factor += (wanted(queued, rate) - factor) * SMOOTHING;
        return Math.max(1, (int)Math.round(rate * factor));
    }
}

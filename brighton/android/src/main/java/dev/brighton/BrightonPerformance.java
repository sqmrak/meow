package dev.brighton;

final class BrightonPerformance {
    private BrightonPerformance() {}
    /** ios instructions per 24 MHz timer tick, fixed by S5L8930XPlatform.instructionsPerTimebaseTick: a 384 MIPS cpu */
    static final int INSTRUCTIONS_PER_TICK = 16;
    /** the ios panel runs at 60 Hz, a hot phone lowers it */
    static int frameRate(int thermal) {
        if (thermal >= 4) return 15;
        if (thermal >= 2) return 30;
        return 60;
    }
    static long period(boolean foreground, int thermal) {
        int rate = frameRate(thermal);
        return foreground ? (1_000_000_000L + rate - 1) / rate : 250_000_000L;
    }
}

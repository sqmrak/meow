package dev.brighton;

final class BrightonFrameClock {
    private BrightonFrameClock() {}
    static long delayNanos(boolean foreground, long elapsed) {
        return delayNanos(foreground, 0, elapsed);
    }
    static long delayNanos(boolean foreground, int thermal, long elapsed) {
        long period = BrightonPerformance.period(foreground, thermal);
        // drawing and egl presentation already consume part of the frame period
        return Math.max(0, period - Math.max(0, elapsed));
    }
}

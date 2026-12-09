package dev.brighton;

public final class BrightonAudioPacerTest {
    private static void check(boolean condition, String what) { if (!condition) throw new AssertionError(what); }

    public static void main(String[] arguments) {
        for (int rate : new int[] {8000, 44100, 48000}) {
            int target = BrightonAudioPacer.targetFrames(rate);
            check(BrightonAudioPacer.wanted(target, rate) == 1, "target fill plays at full speed " + rate);
            check(BrightonAudioPacer.wanted(0, rate) == BrightonAudioPacer.SLOWEST, "empty queue plays slowest " + rate);
            check(BrightonAudioPacer.wanted(-5, rate) == BrightonAudioPacer.SLOWEST, "a head ahead of the writes is empty " + rate);
            check(BrightonAudioPacer.wanted(target * 10L, rate) == BrightonAudioPacer.FASTEST, "a full queue plays fastest " + rate);
            double previous = 0;
            for (long queued = 0; queued <= target * 3L; queued += Math.max(1, target / 50)) {
                double now = BrightonAudioPacer.wanted(queued, rate);
                check(now >= previous, "rate never falls as the queue grows " + rate + " " + queued);
                previous = now;
            }
        }
        BrightonAudioPacer pacer = new BrightonAudioPacer();
        check(pacer.next(BrightonAudioPacer.targetFrames(44100), 44100) == 44100, "steady state keeps the rate");
        int first = pacer.next(0, 44100);
        check(first < 44100 && first > 44100 * BrightonAudioPacer.SLOWEST, "one empty reading moves only part of the way " + first);
        int last = first;
        for (int index = 0; index < 200; index++) last = pacer.next(0, 44100);
        check(Math.abs(last - Math.round(44100 * BrightonAudioPacer.SLOWEST)) <= 1, "a long stall settles at the slowest rate " + last);
        pacer.reset();
        check(pacer.next(BrightonAudioPacer.targetFrames(48000), 48000) == 48000, "reset returns to full speed");
    }
}

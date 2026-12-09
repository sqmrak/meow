package dev.brighton;

import android.view.Surface;
import java.nio.ByteBuffer;

final class BrightonNative {
    static { System.loadLibrary("BrightonAndroid"); }
    private BrightonNative() {}
    static native int prepare(byte[] directory, byte[] error);
    /* timeZone is an olson id such as Europe/Moscow and utcOffset the device's offset from UTC in seconds now, empty keeps the zone of the firmware */
    static native int prepareOptions(byte[] directory, long diskBytes, int flags, byte[] timeZone, int utcOffset, byte[] error);
    static native int prepareDevice(byte[] directory, int guest, long diskBytes, int flags, byte[] timeZone, int utcOffset, byte[] error);
    static native int displaySize(long token, int[] size);
    /* stopped ios only: apps.json and icon files of the disk go into the report directory, a json job edits the disk */
    static native int diskApps(byte[] disk, byte[] reportDirectory, byte[] error);
    static native int diskApply(byte[] disk, byte[] job, byte[] error);
    static native int resize(byte[] directory, long diskBytes, byte[] error);
    static native long create(byte[] kernel, byte[] tree, byte[] disk, int memoryMiB, byte[] error);
    static native int bootScreen(long token);
    static native int start(long token);
    static native int frameRate(long token, int rate);
    static native int orientation(long token, int turns);
    static native int acceleration(long token, int x, int y, int z);
    /* opens a host port that reaches a ios tcp port: flags 1 listens on every interface, bound[0] gets the port */
    static native int forward(long token, int flags, int hostPort, int iosPort, int[] bound, byte[] error);
    static native int destroy(long token);
    static native int snapshot(long token, long[] values);
    static native int render(long token, Surface surface, ByteBuffer frame, int turns);
    static native int input(long token, int kind, int id, double x, double y, int pressed);
    static native int releaseDisplay();
    static native void setDumpDirectory(String directory);
    static native String renderer();
    static native int messages(long token, byte[] message);
    static native int cydiaInstall(byte[] disk, byte[] stage, byte[] error);
    static native int wifiInstall(byte[] disk, byte[] daemon, byte[] driver, byte[] error);
    static native int wifiRequest(long token, byte[] bytes);
    static native int wifiReply(long token, byte[] bytes);
    static native int vibration(long token, long[] durations, int[] amplitudes);
    static native int audio(long token, ByteBuffer samples, long[] values);
    static native int waitAudio(long token, int milliseconds);
    static native int error(long token, byte[] message);
    /* the developer option "collect data", before the session is created: the engine and the gl driver count and time more */
    static native int setDiagnostics(boolean enabled);
    /* the counters of the engine and its gl hooks into a 256 long array, the result is how many exist. the names come
       from engineStatisticNames as "name<TAB>1 for a level" lines in the same order */
    static native int engineStatistics(long token, long[] values);
    static native String engineStatisticNames(long token);
    /* "## title" and one row per line, for each text table of the engine, null before the first */
    static native String engineTables(long token);
    /* tab separated rows of the first calls the gl driver failed, with their arguments, null when none failed */
    static native String glFailureTable();
    /* process launches in nul terminated chunks, `ios seconds<TAB>kind<TAB>path` lines */
    static native int launches(long token, byte[] lines);
    /* the same for the gl driver and the display */
    static native int glStatistics(long[] values);
    static native String glStatisticNames();
    /* per dispatch slot, each BrightonReport.SLOTS long: calls, host nanoseconds, failures and the last failing result */
    static native int glSlots(long[] calls, long[] nanoseconds, long[] failed, int[] results);
    static native String glSlotName(int slot);
    /* vendor, renderer, version, shading language and largest texture of the display context, one per line, null before the first frame */
    static native String gpuInfo();
}

package dev.brighton;

import android.content.Context;
import android.os.Build;
import android.os.PerformanceHintManager;
import android.util.Log;

/* all session methods are called on the native emulation thread */
final class BrightonThreadPerformance {
    private static volatile Context context;
    private final Api31 hints;

    static void initialize(Context application) { context = application.getApplicationContext(); }

    private BrightonThreadPerformance(Api31 hints) { this.hints = hints; }

    static BrightonThreadPerformance begin(int tid, long targetNanos) {
        Context application = context;
        if (Build.VERSION.SDK_INT < 31 || application == null) {
            Log.i("Brighton", "ADPF unavailable on this Android runtime");
            return new BrightonThreadPerformance(null);
        }
        return new BrightonThreadPerformance(new Api31(application, tid, targetNanos));
    }

    void work(long actualNanos, long targetNanos) {
        if (hints != null) hints.work(actualNanos, targetNanos);
    }
    void pause() { if (hints != null) hints.close(); }
    void finish() { pause(); }

    /* android 12 has the SDK API, while its NDK counterpart first appeared in android 13 */
    private static final class Api31 {
        private final PerformanceHintManager manager;
        private final int tid;
        private PerformanceHintManager.Session session;
        private long target;
        private boolean failed;

        Api31(Context application, int tid, long target) {
            this.manager = application.getSystemService(PerformanceHintManager.class);
            this.tid = tid;
            this.target = target;
            open();
        }

        private void open() {
            if (failed || session != null) return;
            try {
                session = manager == null ? null : manager.createHintSession(new int[] {tid}, target);
                if (session == null) {
                    failed = true;
                    Log.w("Brighton", "ADPF session unavailable; Android scheduler remains active");
                } else Log.i("Brighton", "ADPF emulation thread " + tid + ", target " + target + " ns");
            } catch (RuntimeException failure) { fail(failure); }
        }

        void work(long actualNanos, long targetNanos) {
            if (failed || actualNanos <= 0 || targetNanos <= 0) return;
            try {
                if (target != targetNanos) {
                    target = targetNanos;
                    if (session != null) session.updateTargetWorkDuration(target);
                }
                open();
                if (session != null) session.reportActualWorkDuration(actualNanos);
            } catch (RuntimeException failure) { fail(failure); }
        }

        void close() {
            if (session == null) return;
            PerformanceHintManager.Session previous = session;
            session = null;
            try { previous.close(); }
            catch (RuntimeException failure) {
                failed = true;
                Log.w("Brighton", "ADPF close failed", failure);
            }
        }

        private void fail(RuntimeException failure) {
            failed = true;
            Log.w("Brighton", "ADPF disabled for this run", failure);
            close();
        }
    }
}

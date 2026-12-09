package dev.brighton;

import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;
import io.flutter.plugin.common.MethodChannel;
import java.io.BufferedReader;
import java.io.FileReader;
import java.io.IOException;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

final class BrightonHostMetrics {
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private boolean cpuReadable = true;
    private long[] lastCpu;
    private long lastTime;
    private long lastProcessCpu;

    void sample(MethodChannel.Result result) {
        worker.execute(() -> {
            Map<String, Object> values = new HashMap<>();
            long now = SystemClock.elapsedRealtime();
            long processCpu = Process.getElapsedCpuTime();
            if (lastTime != 0 && now > lastTime) {
                double capacity = (now - lastTime) * (double) Runtime.getRuntime().availableProcessors();
                values.put("appCpu", Math.max(0, Math.min(100, 100 * (processCpu - lastProcessCpu) / capacity)));
            }
            lastTime = now;
            lastProcessCpu = processCpu;
            if (cpuReadable) {
                try {
                    String[] fields = fields("/proc/stat");
                    long[] current = cpuTicks(fields);
                    if (lastCpu != null && current[0] > lastCpu[0]) {
                        double usage = percent(current[1] - lastCpu[1], current[0] - lastCpu[0]);
                        if (usage >= 0) values.put("cpu", usage);
                    }
                    lastCpu = current;
                } catch (IOException | NumberFormatException unavailable) {
                    cpuReadable = false;
                }
            }
            main.post(() -> result.success(values));
        });
    }

    private static String[] fields(String path) throws IOException {
        try (BufferedReader input = new BufferedReader(new FileReader(path))) {
            String line = input.readLine();
            if (line == null) throw new IOException("missing counter");
            return line.trim().split("\\s+");
        }
    }

    private static long[] cpuTicks(String[] fields) throws IOException {
        if (fields.length < 9 || !"cpu".equals(fields[0])) throw new IOException("invalid cpu counters");
        long total = 0;
        long idle = 0;
        for (int index = 1; index <= 8; index++) {
            long ticks = Long.parseLong(fields[index]);
            total += ticks;
            if (index == 4 || index == 5) idle += ticks;
        }
        return new long[] {total, total - idle};
    }

    private static double percent(long used, long total) {
        return total > 0 && used >= 0 && used <= total ? 100.0 * used / total : -1;
    }

    void close() {
        worker.shutdownNow();
    }
}

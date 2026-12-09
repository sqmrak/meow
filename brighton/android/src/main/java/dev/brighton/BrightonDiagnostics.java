package dev.brighton;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Debug;
import android.os.PowerManager;
import android.provider.MediaStore;
import android.system.Os;
import android.system.OsConstants;
import android.util.Log;
import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.text.SimpleDateFormat;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Date;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.LongSupplier;

/* the developer option "collect data": from the start of the ios to its stop, once a second, the engine, the gl driver,
   the display and the phone are read into a BrightonReport and its csv. everything here runs on the session worker
   except event(), count() and peak(), which any thread may call. nothing it does may stop the ios: a failed reading
   becomes a note in the report. the files are rewritten every 10 seconds, so a crash leaves a complete report of
   everything before it, and the next start of the app adds how the process ended
   to add a number to the report: a native counter is one line in brighton_stats.h or EmulationSession.statisticList,
   a java one is a count(), peak() or source() call. it shows up by name in "все счётчики" and in the csv */
final class BrightonDiagnostics {
    static final String PREFERENCE = "collect_data";
    private static final long SAMPLE_NANOS = 1_000_000_000L, WRITE_NANOS = 10_000_000_000L;
    private static final int SAMPLE_LIMIT = 4 * 3600, KERNEL_LIMIT = 3000, REPORT_LIMIT = 20, LOG_LINES = 300;
    private static final String DIRECTORY = "diagnostics", PREFIX = "brighton-";

    static boolean enabled(Context context) { return context.getSharedPreferences("emulator", 0).getBoolean(PREFERENCE, false); }

    /* a java side counter: a total that grows, a peak, or a value read from a supplier at every sample */
    private static final class Source {
        final boolean level;
        final LongSupplier supplier;
        final AtomicLong cell = new AtomicLong();
        Source(boolean level, LongSupplier supplier) { this.level = level; this.supplier = supplier; }
    }

    private final Context context;
    private final BrightonReport.Data data = new BrightonReport.Data();
    private final long[] engine = new long[256], gl = new long[256];
    private final byte[] launchBytes = new byte[4096];
    private final Set<String> noted = new HashSet<>();
    private final Map<String, Source> sources = new LinkedHashMap<>();
    /* events come from the main thread and the session worker, the worker moves them into the report */
    private final ConcurrentLinkedQueue<BrightonReport.Line> pending = new ConcurrentLinkedQueue<>();
    private final File file, table, open;
    private final long startedNanos = System.nanoTime();
    private long token, lastSample, lastWrite, tickNanos;
    private int ticks, rate;
    private String launchCarry = "";
    /* where each engine and gl counter sits in the report's registry, filled when its names arrive */
    private int[] engineIndex = new int[0], glIndex = new int[0];
    /* the native slot table counts from when collection was turned on, which may be several runs back: the report shows
       this run's share */
    private long[] slotBaseCalls, slotBaseNanos, slotBaseFailed;

    BrightonDiagnostics(Context context, long token, long diskBytes) {
        this.context = context.getApplicationContext();
        this.token = token;
        data.startedAt = System.currentTimeMillis();
        data.clockPerSecond = 24_000_000d * BrightonPerformance.INSTRUCTIONS_PER_TICK;
        File directory = directory(this.context);
        if (!directory.isDirectory() && !directory.mkdirs()) note("каталог отчётов не создан: " + directory);
        String base = PREFIX + new SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(new Date(data.startedAt));
        file = new File(directory, base + ".txt");
        table = new File(directory, base + ".csv");
        open = new File(directory, base + ".open");
        prune(directory);
        try { Files.write(open.toPath(), new byte[0]); }
        catch (IOException failure) { note("метка незавершённого отчёта не создана: " + failure.getMessage()); }
        try { describe(diskBytes); }
        catch (RuntimeException failure) { note("описание устройства: " + failure); }
        registerSources();
        slotBaseline();
        lastSample = lastWrite = System.nanoTime();
        write();
    }

    private void slotBaseline() {
        try {
            long[] calls = new long[BrightonReport.SLOTS], nanos = new long[BrightonReport.SLOTS], failed = new long[BrightonReport.SLOTS];
            if (BrightonNative.glSlots(calls, nanos, failed, new int[BrightonReport.SLOTS]) != 0) { note("начальные счётчики вызовов GL не прочитаны"); return; }
            slotBaseCalls = calls; slotBaseNanos = nanos; slotBaseFailed = failed;
        } catch (RuntimeException | LinkageError failure) { note("начальная таблица вызовов GL: " + failure); }
    }

    private static File directory(Context context) {
        File directory = context.getExternalFilesDir(DIRECTORY);
        return directory != null ? directory : new File(context.getFilesDir(), DIRECTORY);
    }

    File file() { return file; }

    private void note(String message) {
        if (noted.add(message)) {
            data.notes.add(message);
            Log.w("Brighton", "data collection: " + message);
        }
    }

    /* old reports are dropped so that forgetting the option on does not fill the phone */
    private void prune(File directory) {
        File[] reports = directory.listFiles((dir, name) -> name.startsWith(PREFIX) && name.endsWith(".txt"));
        if (reports == null || reports.length < REPORT_LIMIT) return;
        Arrays.sort(reports, (a, b) -> a.getName().compareTo(b.getName()));
        for (int index = 0; index <= reports.length - REPORT_LIMIT; index++) {
            String base = reports[index].getPath().substring(0, reports[index].getPath().length() - 4);
            for (String extension : new String[] {".txt", ".csv", ".open"}) {
                File old = new File(base + extension);
                if (old.exists() && !old.delete()) note("старый отчёт не удалён: " + old.getName());
            }
        }
    }

    private void describe(long diskBytes) {
        android.content.SharedPreferences preferences = context.getSharedPreferences("emulator", 0);
        try {
            data.version = context.getPackageManager().getPackageInfo(context.getPackageName(), 0).versionName;
        } catch (PackageManager.NameNotFoundException failure) { data.version = "?"; }
        data.device.put("телефон", Build.MANUFACTURER + " " + Build.MODEL + " (" + Build.DEVICE + ")");
        data.device.put("Android", Build.VERSION.RELEASE + " · API " + Build.VERSION.SDK_INT + " · патч " + Build.VERSION.SECURITY_PATCH);
        if (Build.VERSION.SDK_INT >= 31) data.device.put("процессор", Build.SOC_MANUFACTURER + " " + Build.SOC_MODEL);
        data.device.put("ядер / ABI", Runtime.getRuntime().availableProcessors() + " · " + Build.SUPPORTED_ABIS[0]);
        ActivityManager manager = context.getSystemService(ActivityManager.class);
        if (manager != null) {
            ActivityManager.MemoryInfo memory = new ActivityManager.MemoryInfo();
            manager.getMemoryInfo(memory);
            data.device.put("память телефона", "всего " + BrightonReport.bytes(memory.totalMem) + ", свободно " + BrightonReport.bytes(memory.availMem));
        }
        android.hardware.display.DisplayManager displays = context.getSystemService(android.hardware.display.DisplayManager.class);
        android.view.Display display = displays == null ? null : displays.getDisplay(android.view.Display.DEFAULT_DISPLAY);
        if (display != null) data.device.put("экран", f("%.0f Гц", display.getRefreshRate()));
        data.settings.put("диск", diskBytes > 0 ? BrightonPreparationOptions.capacity(diskBytes) : "?");
        data.settings.put("SSH", preferences.getBoolean("ssh_enabled", true) ? "порт " + preferences.getInt("ssh_port", BrightonSession.SSH_DEFAULT_PORT) : "выключен");
        data.settings.put("полный экран", preferences.getBoolean("fullscreen", false) ? "включён" : "выключен");
        data.settings.put("замеры", "время трансляции и интерпретатора и счётчики GL замедляют эмуляцию на несколько процентов");
    }

    private static String f(String format, Object... arguments) { return String.format(Locale.ROOT, format, arguments); }

    // MARK: Java side counters

    /* a counter read by `supplier` at every sample, a level when it is a value at the moment and not a growing total */
    void source(String name, boolean level, LongSupplier supplier) {
        synchronized (sources) { sources.put(name, new Source(level, supplier)); }
    }

    private Source cell(String name, boolean level) {
        synchronized (sources) { return sources.computeIfAbsent(name, key -> new Source(level, null)); }
    }

    /* adds to a total */
    void count(String name, long amount) { cell(name, false).cell.addAndGet(amount); }

    /* keeps the largest value seen of a level */
    void peak(String name, long value) { cell(name, true).cell.accumulateAndGet(value, Math::max); }

    private void registerSources() {
        source("app.java_heap_kb", true, () -> (Runtime.getRuntime().totalMemory() - Runtime.getRuntime().freeMemory()) / 1024);
        source("app.native_heap_kb", true, () -> Debug.getNativeHeapAllocatedSize() / 1024);
    }

    /* the session ticks run about sixty times a second, each reports its own duration */
    void tickTime(long nanoseconds, int iosRate) {
        tickNanos += nanoseconds;
        ticks++;
        rate = iosRate;
        count("app.ticks", 1);
        count("app.tick_ns", nanoseconds);
        peak("app.tick_max_ns", nanoseconds);
    }

    /* something that happened on the android side or on a button, with the time it happened */
    void event(String text) {
        pending.add(new BrightonReport.Line((System.nanoTime() - startedNanos) / 1e9, text));
    }

    private void drainEvents() {
        for (BrightonReport.Line line; (line = pending.poll()) != null; ) data.events.add(line);
    }

    void kernel(String text) {
        if (text == null || text.isEmpty()) return;
        double seconds = (System.nanoTime() - startedNanos) / 1e9;
        for (String line : text.split("\n")) {
            if (line.isEmpty()) continue;
            count("app.kernel_lines", 1);
            if (data.kernel.size() >= KERNEL_LIMIT) data.kernelDropped++;
            else data.kernel.add(new BrightonReport.Line(seconds, line));
        }
    }

    // MARK: Sampling

    /* called by every session tick, takes a reading once a second */
    void sample(int thermalStatus) {
        long now = System.nanoTime();
        if (now - lastSample < SAMPLE_NANOS) return;
        lastSample = now;
        try { take(now, thermalStatus); }
        catch (RuntimeException | LinkageError failure) {
            note("сбой чтения: " + failure);
            Log.w("Brighton", "data collection reading failed", failure);
        }
        if (now - lastWrite >= WRITE_NANOS) { lastWrite = now; write(); }
    }

    /* the names of one native source, registered the first time they are readable; the index of each stays what it was */
    private int[] names(String text, int[] known) {
        if (text == null || text.isEmpty()) return known;
        String[] lines = text.split("\n");
        if (lines.length == known.length) return known;
        int[] indices = new int[lines.length];
        for (int index = 0; index < lines.length; index++) {
            String[] parts = lines[index].split("\t");
            indices[index] = data.register(parts[0], parts.length > 1 && parts[1].equals("1"));
        }
        return indices;
    }

    private void take(long now, int thermalStatus) {
        if (data.samples.size() >= SAMPLE_LIMIT) { note("хронология остановлена после " + SAMPLE_LIMIT + " отсчётов, счётчики продолжают расти"); return; }
        BrightonReport.Sample sample = new BrightonReport.Sample();
        sample.seconds = (now - startedNanos) / 1e9;
        long[] values = new long[Math.max(16, data.names.size() + 64)];
        int engineCount = token != 0 ? BrightonNative.engineStatistics(token, engine) : -1;
        if (engineCount > 0) {
            engineIndex = names(BrightonNative.engineStatisticNames(token), engineIndex);
            values = fill(values, engineIndex, engine, Math.min(engineCount, engineIndex.length));
        } else if (engineCount < -1) note("счётчики движка не прочитаны: " + engineCount);
        int glCount = BrightonNative.glStatistics(gl);
        if (glCount > 0) {
            glIndex = names(BrightonNative.glStatisticNames(), glIndex);
            values = fill(values, glIndex, gl, Math.min(glCount, glIndex.length));
        }
        synchronized (sources) {
            for (Map.Entry<String, Source> entry : sources.entrySet()) {
                int index = data.register(entry.getKey(), entry.getValue().level);
                if (index >= values.length) values = Arrays.copyOf(values, index + 32);
                values[index] = entry.getValue().supplier != null ? entry.getValue().supplier.getAsLong() : entry.getValue().cell.get();
            }
        }
        sample.values = Arrays.copyOf(values, data.names.size());
        sample.thermal = thermalStatus;
        sample.headroom = headroom();
        sample.tickNanos = tickNanos;
        sample.ticks = ticks;
        sample.rate = rate;
        tickNanos = 0;
        ticks = 0;
        readProcess(sample);
        readBattery(sample);
        if (data.gpu.length == 0) {
            String info = BrightonNative.gpuInfo();
            if (info != null && !info.startsWith("?")) data.gpu = info.split("\n");
        }
        readLaunches();
        data.samples.add(sample);
    }

    private static long[] fill(long[] values, int[] indices, long[] source, int count) {
        for (int index = 0; index < count; index++) {
            if (indices[index] >= values.length) values = Arrays.copyOf(values, indices[index] + 32);
            values[indices[index]] = source[index];
        }
        return values;
    }

    private float headroom() {
        if (Build.VERSION.SDK_INT < 30) return -1;
        PowerManager manager = context.getSystemService(PowerManager.class);
        float value = manager == null ? Float.NaN : manager.getThermalHeadroom(10);
        return Float.isNaN(value) ? -1 : value;
    }

    private void readBattery(BrightonReport.Sample sample) {
        Intent battery = context.registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        if (battery == null) return;
        if (battery.hasExtra(BatteryManager.EXTRA_TEMPERATURE)) sample.batteryTenths = battery.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Integer.MIN_VALUE);
        int level = battery.getIntExtra(BatteryManager.EXTRA_LEVEL, -1), scale = battery.getIntExtra(BatteryManager.EXTRA_SCALE, -1);
        if (level >= 0 && scale > 0) sample.batteryPercent = level * 100 / scale;
    }

    /* the cpu time of the process and of each of its threads from /proc, in milliseconds; a thread that ends keeps its row */
    private void readProcess(BrightonReport.Sample sample) {
        long ticksPerSecond = Os.sysconf(OsConstants._SC_CLK_TCK);
        long millisPerTick = ticksPerSecond > 0 ? 1000 / ticksPerSecond : 10;
        try {
            long[] total = stat(new File("/proc/self/stat"), null);
            sample.cpuMillis = total[0] * millisPerTick;
            sample.residentKb = residentKb();
            File[] tasks = new File("/proc/self/task").listFiles();
            if (tasks == null) return;
            Arrays.sort(tasks, (a, b) -> a.getName().compareTo(b.getName()));
            List<String> names = new ArrayList<>(Arrays.asList(data.threadNames));
            long[] values = new long[names.size() + tasks.length];
            for (File task : tasks) {
                String[] name = new String[1];
                long[] cpu = stat(new File(task, "stat"), name);
                String key = name[0] + "/" + task.getName();
                int index = names.indexOf(key);
                if (index < 0) { names.add(key); index = names.size() - 1; }
                values[index] = cpu[0] * millisPerTick;
            }
            data.threadNames = names.toArray(new String[0]);
            long[] millis = Arrays.copyOf(values, names.size());
            /* a thread that ended keeps the total it had */
            if (!data.samples.isEmpty()) {
                long[] previous = data.samples.get(data.samples.size() - 1).threadMillis;
                for (int index = 0; index < millis.length && index < previous.length; index++) if (millis[index] == 0) millis[index] = previous[index];
            }
            sample.threadMillis = millis;
        } catch (IOException failure) {
            note("процессор процесса не прочитан: " + failure.getMessage());
        }
    }

    /* user plus system time in ticks, and the thread's name when asked; the name sits in parentheses and may hold spaces */
    private static long[] stat(File file, String[] name) throws IOException {
        String text = new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8);
        int open = text.indexOf('('), close = text.lastIndexOf(')');
        if (open < 0 || close < open) throw new IOException("stat of " + file);
        if (name != null) name[0] = text.substring(open + 1, close);
        String[] fields = text.substring(close + 2).split(" ");
        /* fields after the name start at the state (3rd of the file), utime and stime are the 14th and 15th */
        return new long[] {Long.parseLong(fields[11]) + Long.parseLong(fields[12])};
    }

    private static long residentKb() throws IOException {
        for (String line : new String(Files.readAllBytes(new File("/proc/self/status").toPath()), StandardCharsets.UTF_8).split("\n")) {
            if (line.startsWith("VmRSS:")) return Long.parseLong(line.replaceAll("[^0-9]", ""));
        }
        return 0;
    }

    /* process launches the engine saw, `ios seconds<TAB>kind<TAB>path` */
    private void readLaunches() {
        for (int chunk = 0; chunk < 16; chunk++) {
            int result = BrightonNative.launches(token, launchBytes);
            if (result != 0) { note("запуски процессов не прочитаны: " + result); return; }
            int length = 0;
            while (length < launchBytes.length && launchBytes[length] != 0) length++;
            if (length == 0) return;
            launchCarry += new String(launchBytes, 0, length, StandardCharsets.UTF_8);
            int end;
            while ((end = launchCarry.indexOf('\n')) >= 0) {
                parseLaunch(launchCarry.substring(0, end));
                launchCarry = launchCarry.substring(end + 1);
            }
        }
    }

    private void parseLaunch(String line) {
        String[] parts = line.split("\t", 3);
        if (parts.length < 3) return;
        if (parts[1].isEmpty()) {
            try { data.launchesDropped += Integer.parseInt(parts[2].replaceAll("[^0-9]", "")); }
            catch (NumberFormatException ignored) { note("строка о потерянных запусках не разобрана: " + line); }
            return;
        }
        try { data.launches.add(new BrightonReport.Launch(Double.parseDouble(parts[0]), parts[1], parts[2])); }
        catch (NumberFormatException failure) { note("строка запуска не разобрана: " + line); }
    }

    // MARK: End of the run

    /* the last reading, before the session is destroyed and its counters go with it */
    void last(int thermalStatus) {
        lastSample = 0;
        sample(thermalStatus);
        readTables();
        token = 0;
    }

    /* the ios has stopped and its disk is saved: the installed apps are read, the report is written for the last time
       and copied where the person can find it */
    void finish(String reason, File disk) {
        data.finished = true;
        data.endReason = reason;
        data.durationSeconds = (System.nanoTime() - startedNanos) / 1e9;
        readSlots();
        try {
            BrightonDisk.Report report = BrightonDisk.load(disk, context.getCacheDir());
            List<BrightonReport.App> apps = new ArrayList<>();
            for (BrightonDisk.App app : report.apps) apps.add(new BrightonReport.App(app.folder, app.name, app.id, app.version));
            data.apps = apps;
            data.crashNames.addAll(report.crashNames);
            data.crashLogs.addAll(report.crashLogs);
        } catch (IOException | RuntimeException failure) { note("список приложений не прочитан: " + failure.getMessage()); }
        data.appLog.addAll(appLog(LOG_LINES));
        write();
        if (!open.delete() && open.exists()) note("метка незавершённого отчёта не удалена");
        export(file);
        export(table);
    }

    private void readSlots() {
        try {
            long[] calls = new long[BrightonReport.SLOTS], nanos = new long[BrightonReport.SLOTS], failed = new long[BrightonReport.SLOTS];
            int[] results = new int[BrightonReport.SLOTS];
            if (BrightonNative.glSlots(calls, nanos, failed, results) != 0) { note("счётчики вызовов GL не прочитаны"); return; }
            /* a restart of collection zeroes the native table, then nothing is subtracted */
            if (slotBaseCalls != null) for (int slot = 0; slot < BrightonReport.SLOTS; slot++) {
                if (calls[slot] < slotBaseCalls[slot]) { slotBaseCalls = slotBaseNanos = slotBaseFailed = null; break; }
            }
            if (slotBaseCalls != null) for (int slot = 0; slot < BrightonReport.SLOTS; slot++) {
                calls[slot] -= slotBaseCalls[slot];
                nanos[slot] -= slotBaseNanos[slot];
                failed[slot] -= slotBaseFailed[slot];
            }
            data.slotCalls = calls; data.slotNanos = nanos; data.slotFailed = failed; data.slotResult = results;
            for (int slot = 0; slot < BrightonReport.SLOTS; slot++) if (data.slotNames[slot] == null) data.slotNames[slot] = BrightonNative.glSlotName(slot);
        } catch (RuntimeException | LinkageError failure) { note("таблица вызовов GL: " + failure); }
    }

    /* the text tables of the engine and the first failing gl calls, each kept as the source last made it: the engine makes
       its own rarely and a session that is gone has none, which must not erase the last one */
    private void readTables() {
        try {
            String engineTables = token != 0 ? BrightonNative.engineTables(token) : null;
            if (engineTables != null) parseTables(engineTables);
            String failures = BrightonNative.glFailureTable();
            if (failures != null) data.tables.put("первые сбои вызовов GL (по одному на вызов и причину): номер вызова, вызов, причина, аргументы", rows(failures));
        } catch (RuntimeException | LinkageError failure) { note("таблицы: " + failure); }
    }

    private void parseTables(String text) {
        String title = null;
        List<String> rows = new ArrayList<>();
        for (String line : text.split("\n")) {
            if (line.startsWith("## ")) {
                if (title != null) data.tables.put(title, rows);
                title = line.substring(3);
                rows = new ArrayList<>();
            } else if (title != null && !line.isEmpty()) rows.add(line);
        }
        if (title != null) data.tables.put(title, rows);
    }

    private static List<String> rows(String text) {
        List<String> rows = new ArrayList<>();
        for (String line : text.split("\n")) if (!line.isEmpty()) rows.add(line);
        return rows;
    }

    /* every ten seconds while the ios runs the slot tables are read too, so a crash keeps them */
    private void write() {
        drainEvents();
        if (!data.finished) { readSlots(); readTables(); }
        try {
            data.durationSeconds = (System.nanoTime() - startedNanos) / 1e9;
            replace(file, BrightonReport.render(data));
            replace(table, BrightonReport.csv(data));
        } catch (IOException | RuntimeException | LinkageError failure) {
            note("отчёт не записан: " + failure);
            Log.e("Brighton", "data collection write failed", failure);
        }
    }

    private static void replace(File target, String text) throws IOException {
        File temporary = new File(target.getPath() + ".tmp");
        Files.write(temporary.toPath(), text.getBytes(StandardCharsets.UTF_8));
        Files.move(temporary.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
    }

    /* the warnings and errors of the app's own log, and its own lines other than the periodic totals, newest last. the
       logcat of an app shows only that app */
    private static List<String> appLog(int limit) {
        ArrayDeque<String> lines = new ArrayDeque<>();
        Process process = null;
        try {
            process = new ProcessBuilder("logcat", "-d", "-v", "time", "-t", "6000").redirectErrorStream(true).start();
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(process.getInputStream(), StandardCharsets.UTF_8))) {
                for (String line; (line = reader.readLine()) != null; ) {
                    /* the level letter follows the 18 characters of the time and a space */
                    boolean important = line.length() > 19 && "WEF".indexOf(line.charAt(19)) >= 0;
                    boolean own = line.contains(" Brighton(") && !line.contains("jit totals") && !line.contains("ios gl:");
                    if (!important && !own) continue;
                    lines.addLast(line);
                    if (lines.size() > limit) lines.removeFirst();
                }
            }
            if (!process.waitFor(5, TimeUnit.SECONDS)) process.destroyForcibly();
        } catch (IOException | InterruptedException failure) {
            lines.addLast("журнал приложения не прочитан: " + failure.getMessage());
            if (failure instanceof InterruptedException) Thread.currentThread().interrupt();
        } finally {
            if (process != null) process.destroy();
        }
        return new ArrayList<>(lines);
    }

    /* a copy in Downloads/Brighton, where a file manager and a pc can reach it; the original stays in the app's folder */
    private void export(File source) {
        if (Build.VERSION.SDK_INT < 29) {
            Log.i("Brighton", "data collection report: " + source);
            return;
        }
        try {
            ContentValues values = new ContentValues();
            values.put(MediaStore.MediaColumns.DISPLAY_NAME, source.getName());
            values.put(MediaStore.MediaColumns.MIME_TYPE, source.getName().endsWith(".csv") ? "text/csv" : "text/plain");
            values.put(MediaStore.MediaColumns.RELATIVE_PATH, "Download/Brighton");
            Uri uri = context.getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
            if (uri == null) throw new IOException("MediaStore не создал файл");
            try (InputStream in = Files.newInputStream(source.toPath()); OutputStream out = context.getContentResolver().openOutputStream(uri)) {
                if (out == null) throw new IOException("MediaStore не открыл файл");
                byte[] buffer = new byte[64 * 1024];
                for (int count; (count = in.read(buffer)) > 0; ) out.write(buffer, 0, count);
            }
            Log.i("Brighton", "data collection report: Download/Brighton/" + source.getName());
        } catch (IOException | RuntimeException failure) {
            note("копия в Загрузки не создана (" + source.getName() + "): " + failure.getMessage());
            Log.e("Brighton", "data collection export failed", failure);
            write();
        }
    }

    // MARK: A run that did not finish

    /* at the start of the app: a report whose run never finished is the one of a process that died, a crash, a kill or a
       reboot. the reason Android gives for it and the app's last warnings are added to the end of that report */
    static void annotatePrevious(Context context) {
        File[] marks = directory(context).listFiles((dir, name) -> name.startsWith(PREFIX) && name.endsWith(".open"));
        if (marks == null) return;
        for (File mark : marks) {
            String base = mark.getPath().substring(0, mark.getPath().length() - 5);
            File report = new File(base + ".txt");
            try {
                StringBuilder text = new StringBuilder("\n── что стало с процессом ");
                for (int index = 0; index < 60; index++) text.append('─');
                text.append('\n');
                text.append("  запуск приложения не дошёл до «Стоп»: процесс погиб или был убит, диск iOS мог не сохраниться\n");
                text.append("  причина по данным Android: ").append(exitReason(context, report.lastModified())).append('\n');
                for (String line : appLog(LOG_LINES)) text.append("  ").append(line).append('\n');
                if (report.exists()) Files.write(report.toPath(), text.toString().getBytes(StandardCharsets.UTF_8), StandardOpenOption.APPEND);
                if (!mark.delete()) Log.w("Brighton", "data collection mark not removed: " + mark);
            } catch (IOException | RuntimeException failure) {
                Log.w("Brighton", "data collection could not annotate " + report, failure);
            }
        }
    }

    private static String exitReason(Context context, long reportModified) {
        if (Build.VERSION.SDK_INT < 30) return "неизвестна (нужен Android 11 или новее)";
        ActivityManager manager = context.getSystemService(ActivityManager.class);
        if (manager == null) return "неизвестна";
        List<ApplicationExitInfo> exits = manager.getHistoricalProcessExitReasons(context.getPackageName(), 0, 10);
        ApplicationExitInfo best = null;
        for (ApplicationExitInfo exit : exits) {
            /* the first exit after the report was last written is the end of that process */
            if (exit.getTimestamp() >= reportModified - 15_000L && (best == null || exit.getTimestamp() < best.getTimestamp())) best = exit;
        }
        if (best == null) return "Android не сохранил запись о завершении";
        return f("%s (код %d, статус %d) в %s · %s · RSS %s", reasonName(best.getReason()), best.getReason(), best.getStatus(),
            new SimpleDateFormat("HH:mm:ss", Locale.ROOT).format(new Date(best.getTimestamp())), best.getDescription() == null ? "без описания" : best.getDescription(),
            BrightonReport.bytes(best.getRss() * 1024));
    }

    private static String reasonName(int reason) {
        switch (reason) {
            case ApplicationExitInfo.REASON_EXIT_SELF: return "приложение завершилось само";
            case ApplicationExitInfo.REASON_SIGNALED: return "убито сигналом";
            case ApplicationExitInfo.REASON_LOW_MEMORY: return "убито из-за нехватки памяти";
            case ApplicationExitInfo.REASON_CRASH: return "исключение Java";
            case ApplicationExitInfo.REASON_CRASH_NATIVE: return "падение в нативном коде";
            case ApplicationExitInfo.REASON_ANR: return "приложение не отвечало";
            case ApplicationExitInfo.REASON_INITIALIZATION_FAILURE: return "ошибка запуска";
            case ApplicationExitInfo.REASON_PERMISSION_CHANGE: return "изменено разрешение";
            case ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE: return "слишком много ресурсов";
            case ApplicationExitInfo.REASON_USER_REQUESTED: return "остановлено пользователем";
            case ApplicationExitInfo.REASON_USER_STOPPED: return "остановлено пользователем (остановка пользователя)";
            case ApplicationExitInfo.REASON_DEPENDENCY_DIED: return "умерла зависимость";
            case ApplicationExitInfo.REASON_OTHER: return "другая причина";
            case ApplicationExitInfo.REASON_FREEZER: return "заморожено системой";
            case ApplicationExitInfo.REASON_PACKAGE_STATE_CHANGE: return "изменён пакет";
            case ApplicationExitInfo.REASON_PACKAGE_UPDATED: return "обновлено приложение";
            default: return "причина " + reason;
        }
    }
}

package dev.brighton;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/* the text of the developer report: what BrightonDiagnostics gathered between the start of the ios and its stop,
   laid out for a person to read and for a log reader to grep. nothing here touches android, the host tests run it */
final class BrightonReport {
    private BrightonReport() {}

    /* the counters the curated sections read, by name; every other counter still shows in "все счётчики" */
    static final String E_RETIRED = "engine.retired", E_VIRTUAL = "engine.virtual_time", E_IDLE = "engine.idle_ns", E_BLOCKS = "engine.blocks",
        E_PACING = "engine.pacing_ns", E_AWAITING = "engine.wfi_wait_ns", E_BUSY = "engine.busy_ns",
        E_TRANSLATED = "engine.instructions_translated", E_CODE_BYTES = "engine.code_bytes", E_TRANSLATE_NS = "engine.translate_ns",
        E_RETRANSLATED = "engine.retranslated", E_RETRANSLATED_BYTES = "engine.retranslated_bytes", E_FLUSHES = "engine.flushes",
        E_ENTRIES = "engine.entries", E_DEOPTS = "engine.deopts", E_INTERPRETED = "engine.interpreted", E_INTERPRETED_NS = "engine.interpreted_ns",
        E_INTERPRETED_EXITS = "engine.interpreted_exits", E_EXIT_INTERPRETED = "engine.exit.interpreted", E_EXIT_LIMIT = "engine.exit.limit",
        E_EXIT_TLB = "engine.exit.tlb", E_EXIT_TABLE = "engine.exit.table", E_EXIT_LINK = "engine.exit.link", E_LINKS = "engine.links",
        E_SNIPPETS = "engine.snippets", E_INVALIDATED = "engine.pages_invalidated", E_NOT_ARM = "engine.not_translated_arm",
        E_NOT_THUMB = "engine.not_translated_thumb", E_PANEL = "engine.panel_lit";
    static final String G_CALLS = "gl.calls", G_NS = "gl.ns", G_LOCK_NS = "gl.lock_wait_ns", G_FAILED = "gl.failed", G_UNSUPPORTED = "gl.unsupported",
        G_CONTEXTS_CREATED = "gl.contexts_created", G_CONTEXTS_LIVE = "gl.contexts_live", G_CONTEXTS_PEAK = "gl.contexts_peak",
        G_SURFACE_PRESENTS = "gl.surface_presents", G_SURFACE_PRESENT_NS = "gl.surface_present_ns", G_DRAWABLE_ATTACHES = "gl.drawable_attaches",
        G_DRAWABLE_PRESENTS = "gl.drawable_presents", G_DRAWABLE_PRESENT_NS = "gl.drawable_present_ns", G_IMAGE_BINDS = "gl.image_binds",
        G_IMAGES_CREATED = "gl.images_created", G_UPLOADS = "gl.image_uploads", G_UPLOAD_BYTES = "gl.image_upload_bytes", G_UPLOAD_NS = "gl.image_upload_ns",
        G_IMAGE_PRESENTS = "gl.image_presents", G_IMAGE_PRESENT_NS = "gl.image_present_ns", G_ACQUIRED = "gl.acquired", G_ACQUIRE_BUSY = "gl.acquire_busy",
        G_ACQUIRE_STALE = "gl.acquire_stale", G_DRAWS = "display.draws", G_DRAW_NS = "display.draw_ns", G_SWAPS = "display.swaps",
        G_SWAP_NS = "display.swap_ns", G_SWAP_MAX_NS = "display.swap_max_ns", G_CPU_FRAMES = "display.cpu_frames", G_IDENTICAL = "display.identical",
        G_DISPLAY_FAILED = "display.failed";
    static final String H_GAME = "hook.game_presents", H_COMPOSITOR = "hook.compositor_presents", H_SHOWN = "hook.compositor_shown",
        H_WINDOW_FAILURES = "hook.window_failures", H_FAILURES = "hook.failures";
    static final String[] GL_ERROR_COUNTERS = {"gl.ios_error.invalid_enum", "gl.ios_error.invalid_value", "gl.ios_error.invalid_operation",
        "gl.ios_error.stack_overflow", "gl.ios_error.stack_underflow", "gl.ios_error.out_of_memory", "gl.ios_error.invalid_framebuffer_operation",
        "gl.ios_error.other"};
    static final int SLOTS = 914;
    private static final String[] GL_ERRORS = {"GL_INVALID_ENUM", "GL_INVALID_VALUE", "GL_INVALID_OPERATION", "GL_STACK_OVERFLOW",
        "GL_STACK_UNDERFLOW", "GL_OUT_OF_MEMORY", "GL_INVALID_FRAMEBUFFER_OPERATION", "другая"};
    private static final String[] THERMAL = {"нет", "лёгкий", "умеренный", "сильный", "критический", "аварийный", "отключение"};
    private static final int WIDTH = 100;

    /* one reading, taken about once a second; every counter is cumulative since the start */
    static final class Sample {
        double seconds;
        /* every registered counter by its index in Data.names, an index past the end reads as zero */
        long[] values = new long[0];
        /* cpu time of the whole process and of each thread (Data.threadNames), in milliseconds */
        long cpuMillis;
        long[] threadMillis = new long[0];
        int thermal;
        /* PowerManager headroom for ten seconds ahead, 1.0 means throttling starts, negative when unknown */
        float headroom = -1;
        int batteryTenths = Integer.MIN_VALUE, batteryPercent = -1;
        long residentKb;
        /* host time of the session ticks since the last sample, and how many there were */
        long tickNanos;
        int ticks;
        int rate;
    }

    static final class Launch {
        final double iosSeconds;
        final String kind, path;
        Launch(double iosSeconds, String kind, String path) { this.iosSeconds = iosSeconds; this.kind = kind; this.path = path; }
    }

    static final class Line {
        final double seconds;
        final String text;
        Line(double seconds, String text) { this.seconds = seconds; this.text = text; }
    }

    static final class App {
        final String folder, name, id, version;
        App(String folder, String name, String id, String version) { this.folder = folder; this.name = name; this.id = id; this.version = version; }
    }

    static final class Data {
        String version = "";
        /* the counters of the run: dotted names (engine., gl., display., hook., app.), whether each is a level (a value at
           the moment) and not a total. append-only, so the index of a name never changes and a source that appears later
           just adds names */
        final List<String> names = new ArrayList<>();
        final List<Boolean> levels = new ArrayList<>();
        private final Map<String, Integer> indices = new java.util.HashMap<>();
        long startedAt;
        double durationSeconds;
        String endReason = "";
        /* ios clock units per ios second, 24 MHz times the instructions per tick */
        double clockPerSecond = 24_000_000d * 8;
        final Map<String, String> device = new LinkedHashMap<>();
        final Map<String, String> settings = new LinkedHashMap<>();
        /* vendor, renderer, version, shading language, largest texture; empty before the first frame */
        String[] gpu = new String[0];
        final List<Sample> samples = new ArrayList<>();
        String[] threadNames = new String[0];
        long[] slotCalls = new long[SLOTS], slotNanos = new long[SLOTS], slotFailed = new long[SLOTS];
        int[] slotResult = new int[SLOTS];
        String[] slotNames = new String[SLOTS];
        final List<Launch> launches = new ArrayList<>();
        int launchesDropped;
        final List<Line> kernel = new ArrayList<>();
        int kernelDropped;
        /* what happened on the android side and on the buttons, in time order: seconds since the start of the run */
        final List<Line> events = new ArrayList<>();
        /* warnings and errors of the app's own log, newest last, and how the previous run of the app ended (null when it did not need a note) */
        final List<String> appLog = new ArrayList<>();
        String previousRun;
        /* text tables that sources hand over whole, by title: rows of tab separated columns. a source that appears later
           just adds a title */
        final Map<String, List<String>> tables = new LinkedHashMap<>();
        /* what the crash reporter of the ios left on the disk: every file name, and name, size and text of the newest */
        final List<String> crashNames = new ArrayList<>();
        final List<String[]> crashLogs = new ArrayList<>();
        /* null when the disk could not be read */
        List<App> apps;
        final List<String> notes = new ArrayList<>();
        boolean finished;

        int register(String name, boolean level) {
            Integer known = indices.get(name);
            if (known != null) return known;
            names.add(name);
            levels.add(level);
            indices.put(name, names.size() - 1);
            return names.size() - 1;
        }

        int index(String name) { Integer found = indices.get(name); return found == null ? -1 : found; }

        long v(Sample sample, String name) {
            int index = index(name);
            return index >= 0 && index < sample.values.length ? sample.values[index] : 0;
        }

        double delta(Sample before, Sample after, String name) { return (double)(v(after, name) - v(before, name)); }

        /* the change per second between two neighbouring samples */
        double rate(Sample before, Sample after, String name) { return delta(before, after, name) / Math.max(1e-3, after.seconds - before.seconds); }

        boolean has(String name) { return index(name) >= 0; }
    }

    // MARK: Formatting helpers

    private static String f(String format, Object... arguments) { return String.format(Locale.ROOT, format, arguments); }

    static String number(long value) {
        String digits = Long.toString(Math.abs(value));
        StringBuilder out = new StringBuilder();
        for (int index = 0; index < digits.length(); index++) {
            if (index > 0 && (digits.length() - index) % 3 == 0) out.append(' ');
            out.append(digits.charAt(index));
        }
        return (value < 0 ? "-" : "") + out;
    }

    static String clock(double seconds) {
        long total = Math.max(0, Math.round(seconds));
        return total >= 3600 ? f("%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : f("%02d:%02d", total / 60, total % 60);
    }

    static String bytes(long value) {
        if (value < 1024) return value + " Б";
        if (value < 1 << 20) return f("%.1f КБ", value / 1024d);
        if (value < 1L << 30) return f("%.1f МБ", value / 1048576d);
        return f("%.2f ГБ", value / 1073741824d);
    }

    static String millis(double nanoseconds) { return f("%.2f мс", nanoseconds / 1e6); }

    private static String pad(String text, int width) {
        if (text.length() >= width) return text;
        StringBuilder out = new StringBuilder(text);
        while (out.length() < width) out.append(' ');
        return out.toString();
    }

    private static String left(String text, int width) { return text.length() <= width ? pad(text, width) : text.substring(0, Math.max(0, width - 1)) + "…"; }

    private static String right(String text, int width) {
        StringBuilder out = new StringBuilder();
        for (int index = text.length(); index < width; index++) out.append(' ');
        return out.append(text).toString();
    }

    private static String repeat(char c, int count) {
        StringBuilder out = new StringBuilder();
        for (int index = 0; index < count; index++) out.append(c);
        return out.toString();
    }

    private static String percent(double value) { return f("%.1f%%", value); }

    /* a row of block characters for values over time, about `width` buckets wide */
    static String spark(double[] values, int width) {
        if (values.length == 0) return "";
        int buckets = Math.min(width, values.length);
        double[] means = new double[buckets];
        double low = Double.MAX_VALUE, high = -Double.MAX_VALUE;
        for (int bucket = 0; bucket < buckets; bucket++) {
            int from = (int)((long)bucket * values.length / buckets), to = Math.max(from + 1, (int)((long)(bucket + 1) * values.length / buckets));
            double sum = 0;
            for (int index = from; index < to; index++) sum += values[index];
            means[bucket] = sum / (to - from);
            low = Math.min(low, means[bucket]);
            high = Math.max(high, means[bucket]);
        }
        String levels = "▁▂▃▄▅▆▇█";
        StringBuilder out = new StringBuilder();
        for (double mean : means) {
            int level = high - low < 1e-9 ? 0 : (int)Math.min(7, Math.floor((mean - low) / (high - low) * 8));
            out.append(levels.charAt(level));
        }
        return out.toString();
    }

    private static void title(StringBuilder out, String text) {
        out.append('\n').append("┌").append(repeat('─', WIDTH - 2)).append("┐\n");
        out.append("│ ").append(pad(text, WIDTH - 4)).append(" │\n");
        out.append("└").append(repeat('─', WIDTH - 2)).append("┘\n");
    }

    private static void rule(StringBuilder out, String text) { out.append('\n').append("── ").append(text).append(' ').append(repeat('─', Math.max(3, WIDTH - 4 - text.length()))).append('\n'); }

    private static void pair(StringBuilder out, String label, String value) { out.append("  ").append(pad(label, 38)).append(value).append('\n'); }

    // MARK: Derived figures

    /* a per-second series from two neighbouring samples: values[index] is the change of counter `of` over the interval ending at sample index+1 */
    private interface Reading { double at(Sample before, Sample after, double seconds); }

    private static double[] series(List<Sample> samples, Reading reading) {
        double[] values = new double[Math.max(0, samples.size() - 1)];
        for (int index = 0; index + 1 < samples.size(); index++) {
            Sample before = samples.get(index), after = samples.get(index + 1);
            double seconds = Math.max(1e-3, after.seconds - before.seconds);
            values[index] = reading.at(before, after, seconds);
        }
        return values;
    }

    private static double average(double[] values) {
        if (values.length == 0) return 0;
        double sum = 0;
        for (double value : values) sum += value;
        return sum / values.length;
    }

    private static double maximum(double[] values) {
        double best = 0;
        for (double value : values) best = Math.max(best, value);
        return best;
    }

    private static double minimum(double[] values) {
        if (values.length == 0) return 0;
        double best = Double.MAX_VALUE;
        for (double value : values) best = Math.min(best, value);
        return best;
    }

    private static String slotName(Data data, int slot) {
        String name = slot < data.slotNames.length ? data.slotNames[slot] : null;
        return name != null ? name : "слот " + slot;
    }

    private static String app(Data data, String path) {
        if (data.apps == null) return null;
        for (App app : data.apps) if (!app.folder.isEmpty() && path.contains("/" + app.folder + "/")) return app.name;
        return null;
    }

    private static boolean userApp(String path) {
        return path.contains("/var/mobile/Applications/") || path.startsWith("/Applications/");
    }

    // MARK: The report

    static String render(Data data) {
        StringBuilder out = new StringBuilder(64 * 1024);
        List<Sample> samples = data.samples;
        Sample first = samples.isEmpty() ? null : samples.get(0), last = samples.isEmpty() ? null : samples.get(samples.size() - 1);
        double span = last == null || first == null ? 0 : last.seconds - first.seconds;

        out.append("┏").append(repeat('━', WIDTH - 2)).append("┓\n");
        out.append("┃ ").append(pad("brighton · отчёт о работе iOS", WIDTH - 4)).append(" ┃\n");
        out.append("┃ ").append(pad(f("начало %s · длительность %s · %s", new java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.ROOT).format(new java.util.Date(data.startedAt)),
            clock(Math.max(span, data.durationSeconds)), data.finished ? "сеанс завершён: " + data.endReason : "сеанс идёт или оборван (отчёт записан по ходу работы)"), WIDTH - 4)).append(" ┃\n");
        out.append("┗").append(repeat('━', WIDTH - 2)).append("┛\n");

        title(out, "Устройство и настройки");
        pair(out, "приложение", data.version);
        for (Map.Entry<String, String> entry : data.device.entrySet()) pair(out, entry.getKey(), entry.getValue());
        for (Map.Entry<String, String> entry : data.settings.entrySet()) pair(out, entry.getKey(), entry.getValue());
        if (data.gpu.length >= 5) {
            pair(out, "GPU", data.gpu[1] + " · " + data.gpu[0]);
            pair(out, "OpenGL ES", data.gpu[2]);
            pair(out, "язык шейдеров", data.gpu[3]);
            pair(out, "наибольшая текстура", data.gpu[4] + " px");
        } else pair(out, "GPU", "не определён: ios не успела показать кадр");

        summary(out, data);
        speed(out, data);
        graphics(out, data);
        rhythm(out, data);
        apps(out, data);
        crashes(out, data);
        tables(out, data);
        timeline(out, data);
        kernel(out, data);
        appLog(out, data);
        counters(out, data);

        if (!data.notes.isEmpty()) {
            title(out, "Замечания сборщика");
            for (String note : data.notes) out.append("  • ").append(note).append('\n');
        }
        out.append('\n').append(repeat('─', WIDTH)).append("\nконец отчёта\n");
        return out.toString();
    }

    private static void summary(StringBuilder out, Data data) {
        List<Sample> samples = data.samples;
        title(out, "Итоги");
        if (samples.size() < 2) {
            out.append("  мало данных: сеанс шёл меньше двух отсчётов\n");
            return;
        }
        Sample first = samples.get(0), last = samples.get(samples.size() - 1);
        double wall = Math.max(1e-3, last.seconds - first.seconds);
        double retired = data.delta(first, last, E_RETIRED), idle = data.delta(first, last, E_IDLE) / 1e9, busy = Math.max(1e-3, wall - idle);
        if (data.index(E_BUSY) >= 0) busy = Math.max(1e-3, data.delta(first, last, E_BUSY) / 1e9);
        double iosSeconds = data.delta(first, last, E_VIRTUAL) / data.clockPerSecond;
        pair(out, "время iOS / время телефона", f("%.2f с / %.2f с  (×%.2f)", iosSeconds, wall, iosSeconds / wall));
        pair(out, "инструкции iOS", f("%s всего · в среднем %.1f млн/с · при нагрузке %.1f млн/с", number((long)retired), retired / wall / 1e6, retired / busy / 1e6));
        pair(out, "эмуляция простаивала", f("%s времени (ждала события или часы iOS)", percent(idle / wall * 100)));
        if (data.index(E_PACING) >= 0 && data.index(E_AWAITING) >= 0)
            pair(out, "причины ожидания", f("часы до события устройства %.2f с · WFI без события %.2f с",
                data.delta(first, last, E_PACING) / 1e9, data.delta(first, last, E_AWAITING) / 1e9));

        double[] mips = series(samples, (x, y, s) -> data.delta(x, y, E_RETIRED) / s / 1e6);
        double[] idleSeries = series(samples, (x, y, s) -> data.delta(x, y, E_IDLE) / 1e9 / s * 100);
        double[] cpu = series(samples, (x, y, s) -> (y.cpuMillis - x.cpuMillis) / 10d / s);
        double[] frames = series(samples, (x, y, s) -> (data.delta(x, y, G_DRAWS) + data.delta(x, y, G_CPU_FRAMES)) / s);
        double[] swaps = series(samples, (x, y, s) -> {
            double count = data.delta(x, y, G_SWAPS);
            return count > 0 ? data.delta(x, y, G_SWAP_NS) / count / 1e6 : 0;
        });
        pair(out, "процессор телефона", f("в среднем %.0f%% одного ядра, пик %.0f%%", average(cpu), maximum(cpu)));
        long frameTotal = data.v(last, G_DRAWS) + data.v(last, G_CPU_FRAMES);
        pair(out, "кадров iOS на экран", f("%s · %.1f кадр/с в среднем, пик %.0f", number(frameTotal), frameTotal / wall, maximum(frames)));
        double heat = 0, heatLow = Double.MAX_VALUE, heatHigh = -Double.MAX_VALUE;
        int heatCount = 0, hottest = 0;
        for (Sample sample : samples) {
            hottest = Math.max(hottest, sample.thermal);
            if (sample.batteryTenths != Integer.MIN_VALUE) { heat += sample.batteryTenths / 10d; heatLow = Math.min(heatLow, sample.batteryTenths / 10d); heatHigh = Math.max(heatHigh, sample.batteryTenths / 10d); heatCount++; }
        }
        pair(out, "нагрев", (heatCount > 0 ? f("батарея %.1f…%.1f °C · ", heatLow, heatHigh) : "") + "наивысший статус: " + THERMAL[Math.min(hottest, THERMAL.length - 1)]);
        long peakRss = 0;
        for (Sample sample : samples) peakRss = Math.max(peakRss, sample.residentKb);
        pair(out, "память процесса", "пик " + bytes(peakRss * 1024));

        out.append('\n');
        out.append("  инструкции/с   ").append(spark(mips, 60)).append("  пик ").append(f("%.0f млн", maximum(mips))).append('\n');
        out.append("  простой        ").append(spark(idleSeries, 60)).append("  ").append(f("%.0f…%.0f%%", minimum(idleSeries), maximum(idleSeries))).append('\n');
        out.append("  CPU телефона   ").append(spark(cpu, 60)).append("  ").append(f("пик %.0f%%", maximum(cpu))).append('\n');
        out.append("  кадры/с        ").append(spark(frames, 60)).append("  ").append(f("пик %.0f", maximum(frames))).append('\n');
        out.append("  показ кадра    ").append(spark(swaps, 60)).append("  ").append(f("среднее %.2f мс", average(swaps))).append('\n');

        rule(out, "на что обратить внимание");
        List<String> remarks = remarks(data, wall, busy, hottest);
        if (remarks.isEmpty()) out.append("  явных проблем в этом сеансе не видно\n");
        for (String remark : remarks) out.append("  • ").append(remark).append('\n');
    }

    private static List<String> remarks(Data data, double wall, double busy, int hottest) {
        List<String> remarks = new ArrayList<>();
        Sample first = data.samples.get(0), last = data.samples.get(data.samples.size() - 1);
        double iosSeconds = data.delta(first, last, E_VIRTUAL) / data.clockPerSecond, idleShare = data.delta(first, last, E_IDLE) / 1e9 / wall;
        if (iosSeconds / wall < 0.9 && idleShare < 0.1) remarks.add(f("эмуляция не успевает за часами iOS: ×%.2f при простое %.0f%%, процессор или трансляция в пределе", iosSeconds / wall, idleShare * 100));
        double translate = data.delta(first, last, E_TRANSLATE_NS) / 1e9, interpreted = data.delta(first, last, E_INTERPRETED_NS) / 1e9;
        if (busy > 1 && translate / busy > 0.1) remarks.add(f("трансляция блоков съела %.0f%% рабочего времени (%.1f с)", translate / busy * 100, translate));
        if (busy > 1 && interpreted / busy > 0.15) remarks.add(f("интерпретатор «на месте» занимает %.0f%% рабочего времени (%.1f с, %s вызовов, из них %s у Rust; время с замером часов на каждый вызов, см. таблицу видов инструкций)",
            interpreted / busy * 100, interpreted, number((long)data.delta(first, last, E_INTERPRETED)), number((long)data.delta(first, last, "engine.rust_interpreted"))));
        double compositor = data.delta(first, last, G_IMAGE_PRESENTS), onScreen = data.delta(first, last, G_DRAWS) + data.delta(first, last, G_CPU_FRAMES);
        if (compositor > 300 && onScreen / compositor < 0.75) remarks.add(f("экран показал %.0f%% кадров композитора iOS (%s из %s), остальные заменены до показа, см. «Ритм кадров»",
            onScreen / compositor * 100, number((long)onScreen), number((long)compositor)));
        double translatedBlocks = data.delta(first, last, E_BLOCKS), retranslated = data.delta(first, last, E_RETRANSLATED);
        if (translatedBlocks > 1000 && retranslated / translatedBlocks > 0.25) remarks.add(f("кэш транслятора сбрасывался %d раз(а): %.0f%% блоков переведены заново", (long)data.delta(first, last, E_FLUSHES), retranslated / translatedBlocks * 100));
        long unsupported = (long)data.delta(first, last, G_UNSUPPORTED);
        if (unsupported > 0) {
            StringBuilder names = new StringBuilder();
            int shown = 0;
            for (int slot = 0; slot < SLOTS && shown < 6; slot++) if (data.slotResult[slot] == -8 && data.slotFailed[slot] > 0) { names.append(shown++ > 0 ? ", " : "").append(slotName(data, slot)); }
            remarks.add(number(unsupported) + " вызовов GL драйвер не реализовал" + (names.length() > 0 ? ": " + names : ""));
        }
        long failed = (long)data.delta(first, last, G_FAILED) - unsupported;
        if (failed > 0) remarks.add(number(failed) + " вызовов GL вернули ошибку (не «нет реализации»), см. таблицу сбоев");
        long errors = 0;
        for (String name : GL_ERROR_COUNTERS) errors += data.delta(first, last, name);
        if (errors > 0) remarks.add(number(errors) + " ошибок GL увидела iOS через glGetError");
        long windowFailures = (long)data.delta(first, last, H_WINDOW_FAILURES);
        if (windowFailures > 0) remarks.add(number(windowFailures) + " раз окно EAGL в iOS не приняло кадр игры (swap или следующий буфер), игра остаётся без показа");
        double swapMax = data.v(last, G_SWAP_MAX_NS) / 1e6;
        if (swapMax > 40) remarks.add(f("показ кадра (eglSwapBuffers) задерживался до %.0f мс: хост ждёт экран или GPU", swapMax));
        if (data.v(last, G_DISPLAY_FAILED) > 0) remarks.add(number(data.v(last, G_DISPLAY_FAILED)) + " кадров не удалось нарисовать на экран Android");
        double glNs = data.delta(first, last, G_NS), lockNs = data.delta(first, last, G_LOCK_NS);
        if (glNs > 0 && lockNs / glNs > 0.1) remarks.add(f("поток эмуляции ждал замок GL %.0f%% времени своих вызовов: экран и драйвер мешают друг другу", lockNs / glNs * 100));
        double drawn = data.delta(first, last, G_DRAWS), busyAcquire = data.delta(first, last, G_ACQUIRE_BUSY);
        if (busyAcquire > 0 && busyAcquire > drawn * 0.2) remarks.add(f("экран %s раз не получил готовый кадр (занят): iOS рисует медленнее показа", number((long)busyAcquire)));
        remarks.addAll(stalls(data));
        if (hottest >= 2) remarks.add("телефон грелся до статуса «" + THERMAL[Math.min(hottest, THERMAL.length - 1)] + "»: частота дисплея снижалась автоматически");
        if (data.launchesDropped > 0 || data.kernelDropped > 0) remarks.add("часть событий не поместилась в отчёт, см. конец разделов");
        return remarks;
    }

    /* whether the app was on the screen at `seconds`, from its lifecycle events: on screen until the first "свёрнуто", or
       until the first "на экране" when that comes first. the phone does not draw while the app is away, which is not a stall */
    private static boolean onScreen(Data data, double seconds) {
        Boolean state = null;
        for (Line event : data.events) {
            boolean away = event.text.equals("приложение свёрнуто"), back = event.text.equals("приложение на экране");
            if (!away && !back) continue;
            /* the first event shows what the run started from */
            if (state == null) state = away;
            if (event.seconds > seconds) break;
            state = back;
        }
        return state == null || state;
    }

    /* seconds in a row where one side of the frame path works and the next does not: the game presents and the
       compositor of the ios shows nothing, or the compositor presents and the phone draws nothing. the panel being
       off explains a silent compositor and the app being away explains a silent phone, so those seconds do not count */
    private static List<String> stalls(Data data) {
        List<String> found = new ArrayList<>();
        List<Sample> samples = data.samples;
        int[] kinds = {0, 1};
        String[] names = {"композитор iOS не отдавал кадры, а игра их выводила", "iOS отдавала кадры, а экран телефона их не рисовал"};
        for (int kind : kinds) {
            int start = -1, frames = 0;
            for (int index = 0; index <= samples.size() - 1; index++) {
                boolean hit = false;
                if (index + 1 < samples.size()) {
                    Sample x = samples.get(index), y = samples.get(index + 1);
                    double game = data.delta(x, y, G_DRAWABLE_PRESENTS), compositor = data.delta(x, y, G_IMAGE_PRESENTS);
                    double shown = data.delta(x, y, G_DRAWS) + data.delta(x, y, G_CPU_FRAMES);
                    boolean lit = data.v(y, E_PANEL) != 0;
                    hit = lit && (kind == 0 ? game >= 2 && compositor == 0 : compositor >= 2 && shown == 0 && onScreen(data, (x.seconds + y.seconds) / 2));
                    if (hit) frames += (int)(kind == 0 ? game : compositor);
                }
                if (hit && start < 0) start = index;
                if (!hit && start >= 0) {
                    if (index - start >= 3) found.add(f("%s: %s…%s (%d с, %d кадров)", names[kind], clock(samples.get(start).seconds), clock(samples.get(index).seconds), index - start, frames));
                    start = -1;
                    frames = 0;
                }
            }
        }
        StringBuilder off = new StringBuilder();
        int count = 0;
        for (int index = 1; index < samples.size(); index++) {
            if (data.v(samples.get(index - 1), E_PANEL) != 0 && data.v(samples.get(index), E_PANEL) == 0) off.append(count++ > 0 ? ", " : "").append(clock(samples.get(index).seconds));
        }
        if (count > 0) found.add("панель iOS выключалась " + count + " раз(а): " + off + " (блокировка экрана или кнопка сна)");
        return found;
    }

    private static void speed(StringBuilder out, Data data) {
        List<Sample> samples = data.samples;
        title(out, "Скорость: эмуляция процессора");
        if (samples.size() < 2) { out.append("  нет данных\n"); return; }
        Sample first = samples.get(0), last = samples.get(samples.size() - 1);
        double wall = Math.max(1e-3, last.seconds - first.seconds), idle = data.delta(first, last, E_IDLE) / 1e9, busy = Math.max(1e-3, wall - idle);
        if (data.index(E_BUSY) >= 0) busy = Math.max(1e-3, data.delta(first, last, E_BUSY) / 1e9);
        pair(out, "рабочее время / простой", f("%.1f с / %.1f с", busy, idle));
        pair(out, "блоков переведено", f("%s блоков · %s инструкций iOS · %s кода", number((long)data.delta(first, last, E_BLOCKS)), number((long)data.delta(first, last, E_TRANSLATED)), bytes((long)data.delta(first, last, E_CODE_BYTES))));
        pair(out, "трансляция", f("%.2f с (%s рабочего времени)", data.delta(first, last, E_TRANSLATE_NS) / 1e9, percent(data.delta(first, last, E_TRANSLATE_NS) / 1e9 / busy * 100)));
        pair(out, "сброс кэша / перевод заново", f("сбросов %d · заново переведено %s блоков (%s)", (long)data.delta(first, last, E_FLUSHES), number((long)data.delta(first, last, E_RETRANSLATED)), bytes((long)data.delta(first, last, E_RETRANSLATED_BYTES))));
        pair(out, "входов в оттранслированный код", number((long)data.delta(first, last, E_ENTRIES)));
        pair(out, "интерпретатор на месте", f("%s вызовов · %.2f с (%s рабочего времени)", number((long)data.delta(first, last, E_INTERPRETED)), data.delta(first, last, E_INTERPRETED_NS) / 1e9, percent(data.delta(first, last, E_INTERPRETED_NS) / 1e9 / busy * 100)));
        pair(out, "из них с выходом из блока", number((long)data.delta(first, last, E_INTERPRETED_EXITS)));
        pair(out, "выходы из кода по причине", f("после интерпретации %s · лимит %s · TLB команд %s · таблица блоков %s · связывание %s",
            number((long)data.delta(first, last, E_EXIT_INTERPRETED)), number((long)data.delta(first, last, E_EXIT_LIMIT)), number((long)data.delta(first, last, E_EXIT_TLB)), number((long)data.delta(first, last, E_EXIT_TABLE)), number((long)data.delta(first, last, E_EXIT_LINK))));
        pair(out, "возвраты на интерпретатор", f("%s deopt · не переведено ARM %s, Thumb %s", number((long)data.delta(first, last, E_DEOPTS)), number((long)data.delta(first, last, E_NOT_ARM)), number((long)data.delta(first, last, E_NOT_THUMB))));
        pair(out, "связи блоков / сниппеты / страницы", f("%s связей · %s сниппетов · %s страниц кода сброшено", number((long)data.delta(first, last, E_LINKS)), number((long)data.delta(first, last, E_SNIPPETS)), number((long)data.delta(first, last, E_INVALIDATED))));

        rule(out, "процессор телефона по потокам");
        if (data.threadNames.length == 0 || last.threadMillis.length != data.threadNames.length) out.append("  данные по потокам недоступны\n");
        else {
            Integer[] order = new Integer[data.threadNames.length];
            for (int index = 0; index < order.length; index++) order[index] = index;
            java.util.Arrays.sort(order, (x, y) -> Long.compare(last.threadMillis[y], last.threadMillis[x]));
            out.append("  ").append(pad("поток", 28)).append(right("процессор, с", 14)).append(right("% одного ядра", 16)).append('\n');
            for (int rank = 0; rank < Math.min(8, order.length); rank++) {
                int index = order[rank];
                if (last.threadMillis[index] <= 0) break;
                out.append("  ").append(left(data.threadNames[index], 28)).append(right(f("%.1f", last.threadMillis[index] / 1000d), 14))
                    .append(right(f("%.1f", last.threadMillis[index] / 10d / wall), 16)).append('\n');
            }
            out.append("  всего процесс: ").append(f("%.1f с процессора за %.1f с (%.0f%% одного ядра)", last.cpuMillis / 1000d, wall, last.cpuMillis / 10d / wall)).append('\n');
        }
    }

    private static void graphics(StringBuilder out, Data data) {
        List<Sample> samples = data.samples;
        title(out, "Графика и отрисовка");
        if (samples.size() < 2) { out.append("  нет данных\n"); return; }
        Sample first = samples.get(0), last = samples.get(samples.size() - 1);
        double wall = Math.max(1e-3, last.seconds - first.seconds);
        double calls = data.delta(first, last, G_CALLS);
        pair(out, "вызовов GL из iOS", f("%s · %.0f/с · в драйвере %.2f с (%s времени сеанса)", number((long)calls), calls / wall, data.delta(first, last, G_NS) / 1e9, percent(data.delta(first, last, G_NS) / 1e9 / wall * 100)));
        pair(out, "ожидание замка GL", f("%.3f с у вызовов iOS", data.delta(first, last, G_LOCK_NS) / 1e9));
        pair(out, "сбои вызовов", f("%s всего, из них без реализации %s", number((long)data.delta(first, last, G_FAILED)), number((long)data.delta(first, last, G_UNSUPPORTED))));
        pair(out, "контексты EAGL", f("создано %s · сейчас %s · одновременно до %s", number(data.v(last, G_CONTEXTS_CREATED)), number(data.v(last, G_CONTEXTS_LIVE)), number(data.v(last, G_CONTEXTS_PEAK))));
        pair(out, "кадры от iOS", f("поверхности %s · drawable %s (%s на кадр) · образы IOSurface %s", number((long)data.delta(first, last, G_SURFACE_PRESENTS)), number((long)data.delta(first, last, G_DRAWABLE_PRESENTS)),
            data.delta(first, last, G_DRAWABLE_PRESENTS) > 0 ? millis(data.delta(first, last, G_DRAWABLE_PRESENT_NS) / data.delta(first, last, G_DRAWABLE_PRESENTS)) : "—", number((long)data.delta(first, last, G_IMAGE_PRESENTS))));
        pair(out, "образы и загрузки", f("привязок %s · создано %s · загрузок CPU→GPU %s (%s, %s)", number((long)data.delta(first, last, G_IMAGE_BINDS)), number((long)data.delta(first, last, G_IMAGES_CREATED)),
            number((long)data.delta(first, last, G_UPLOADS)), bytes((long)data.delta(first, last, G_UPLOAD_BYTES)), millis(data.delta(first, last, G_UPLOAD_NS))));
        double draws = data.delta(first, last, G_DRAWS), cpuFrames = data.delta(first, last, G_CPU_FRAMES);
        pair(out, "экран Android: кадры", f("%s от GPU iOS · %s от CPU · %s без изменений пропущено · сбоев %s", number((long)draws), number((long)cpuFrames), number((long)data.delta(first, last, G_IDENTICAL)), number((long)data.delta(first, last, G_DISPLAY_FAILED))));
        double swaps = data.delta(first, last, G_SWAPS);
        pair(out, "отрисовка кадра", swaps > 0 ? f("среднее %s · показ (swap) в среднем %s, наибольший %s", millis(data.delta(first, last, G_DRAW_NS) / swaps), millis(data.delta(first, last, G_SWAP_NS) / swaps), millis(data.v(last, G_SWAP_MAX_NS))) : "кадров не было");
        if (data.has(H_GAME)) pair(out, "хуки GL в iOS", f("игра показала %s кадров · композитор показал %s · окно не приняло кадр %s раз · сбоев хука %s",
            number((long)data.delta(first, last, H_GAME)), number((long)data.delta(first, last, H_SHOWN)), number((long)data.delta(first, last, H_WINDOW_FAILURES)), number((long)data.delta(first, last, H_FAILURES))));
        pair(out, "забор кадра у драйвера", f("получено %s · занято %s · устарело %s", number((long)data.delta(first, last, G_ACQUIRED)), number((long)data.delta(first, last, G_ACQUIRE_BUSY)), number((long)data.delta(first, last, G_ACQUIRE_STALE))));
        StringBuilder errors = new StringBuilder();
        for (int index = 0; index < 8; index++) {
            long count = (long)data.delta(first, last, GL_ERROR_COUNTERS[index]);
            if (count > 0) errors.append(errors.length() > 0 ? " · " : "").append(GL_ERRORS[index]).append(' ').append(number(count));
        }
        pair(out, "ошибки GL для iOS", errors.length() > 0 ? errors.toString() : "нет");

        slotTable(out, data, "вызовы GL по времени в драйвере", true, 18);
        slotTable(out, data, "вызовы GL по числу", false, 12);

        rule(out, "вызовы, которые не удались");
        boolean any = false;
        for (int slot = 0; slot < SLOTS; slot++) {
            if (data.slotFailed[slot] <= 0) continue;
            if (!any) out.append("  ").append(pad("вызов", 34)).append(right("слот", 6)).append(right("сбоев", 12)).append(right("из", 12)).append("  причина\n");
            any = true;
            int result = data.slotResult[slot];
            String reason = result == -8 ? "нет реализации в драйвере" : result == -1 ? "неверные аргументы" : result == -9 ? "память iOS недоступна" : result == -2 ? "контекст устарел" : "код " + result;
            out.append("  ").append(left(slotName(data, slot), 34)).append(right(Integer.toString(slot), 6)).append(right(number(data.slotFailed[slot]), 12))
                .append(right(number(data.slotCalls[slot]), 12)).append("  ").append(reason).append('\n');
        }
        if (!any) out.append("  таких вызовов не было\n");
    }

    private static void slotTable(StringBuilder out, Data data, String heading, boolean byTime, int limit) {
        rule(out, heading);
        Integer[] order = new Integer[SLOTS];
        for (int index = 0; index < SLOTS; index++) order[index] = index;
        long[] key = byTime ? data.slotNanos : data.slotCalls;
        java.util.Arrays.sort(order, (x, y) -> Long.compare(key[y], key[x]));
        long totalNanos = 0;
        for (long value : data.slotNanos) totalNanos += value;
        out.append("  ").append(pad("вызов", 34)).append(right("слот", 6)).append(right("вызовов", 14)).append(right("время", 12)).append(right("среднее", 12)).append(right("доля", 8)).append('\n');
        int shown = 0;
        for (int rank = 0; rank < SLOTS && shown < limit; rank++) {
            int slot = order[rank];
            if (data.slotCalls[slot] <= 0) break;
            shown++;
            out.append("  ").append(left(slotName(data, slot), 34)).append(right(Integer.toString(slot), 6)).append(right(number(data.slotCalls[slot]), 14))
                .append(right(f("%.1f мс", data.slotNanos[slot] / 1e6), 12)).append(right(f("%.1f мкс", data.slotNanos[slot] / 1e3 / data.slotCalls[slot]), 12))
                .append(right(totalNanos > 0 ? f("%.1f%%", data.slotNanos[slot] * 100d / totalNanos) : "—", 8)).append('\n');
        }
        if (shown == 0) out.append("  вызовов GL не было\n");
    }

    private static final String[][] RHYTHM = {{"display.swap_gap", "кадры на экране Android"}, {"gl.compositor_gap", "кадры композитора iOS (backboardd)"},
        {"gl.game_gap", "кадры приложения iOS (presentRenderbuffer)"}};
    private static final String[] BUCKETS = {"_lt12ms", "_12_20ms", "_20_40ms", "_40_100ms", "_gt100ms"};

    /* how evenly frames come: the share of the gaps between neighbouring frames in each range. 60 even frames a second sit
       in the second range, a burst of two frames is one gap under 12 ms and one over 20, a stall is a long one */
    private static void rhythm(StringBuilder out, Data data) {
        if (data.samples.isEmpty()) return;
        Sample last = data.samples.get(data.samples.size() - 1);
        title(out, "Ритм кадров");
        out.append("  ").append(pad("доля промежутков между кадрами", 48)).append(right("<12 мс", 9)).append(right("12-20", 9)).append(right("20-40", 9))
            .append(right("40-100", 9)).append(right(">100 мс", 9)).append(right("кадров", 10)).append('\n');
        boolean any = false;
        for (String[] series : RHYTHM) {
            long[] counts = new long[BUCKETS.length];
            long total = 0;
            for (int index = 0; index < BUCKETS.length; index++) {
                counts[index] = data.v(last, series[0] + BUCKETS[index]);
                total += counts[index];
            }
            if (total == 0) continue;
            any = true;
            out.append("  ").append(pad(series[1], 48));
            for (long count : counts) out.append(right(f("%.0f%%", count * 100d / total), 9));
            out.append(right(number(total + 1), 10)).append('\n');
        }
        if (!any) out.append("  кадров не было\n");
    }

    private static void tables(StringBuilder out, Data data) {
        for (Map.Entry<String, List<String>> table : data.tables.entrySet()) {
            title(out, table.getKey());
            if (table.getValue().isEmpty()) out.append("  пусто\n");
            for (String row : table.getValue()) {
                String[] columns = row.split("\t");
                out.append("  ").append(pad(columns[0], 16));
                for (int index = 1; index < columns.length; index++) out.append(index > 1 ? "  " : "").append(columns[index]);
                out.append('\n');
            }
        }
    }

    private static void crashes(StringBuilder out, Data data) {
        title(out, "Журналы падений iOS (CrashReporter на диске)");
        if (data.apps == null) { out.append("  диск не прочитан\n"); return; }
        if (data.crashNames.isEmpty()) { out.append("  файлов нет: за сеанс (и до него) ничего не упало и не было убито за память\n"); return; }
        out.append("  файлов: ").append(data.crashNames.size()).append(", новые первыми\n");
        for (String name : data.crashNames) out.append("    ").append(name).append('\n');
        for (String[] log : data.crashLogs) {
            rule(out, log[0] + " · " + log[1] + " байт");
            for (String line : log[2].split("\n", -1)) out.append("  ").append(line.replace("\r", "")).append('\n');
        }
    }

    private static void apps(StringBuilder out, Data data) {
        title(out, "Приложения и процессы iOS");
        rule(out, "установлено на диске (после остановки)");
        if (data.apps == null) out.append("  список недоступен: диск не удалось прочитать\n");
        else if (data.apps.isEmpty()) out.append("  своих приложений нет\n");
        else {
            out.append("  ").append(pad("название", 30)).append(pad("идентификатор", 40)).append("версия\n");
            for (App app : data.apps) out.append("  ").append(left(app.name, 30)).append(left(app.id, 40)).append(app.version).append('\n');
        }

        rule(out, "запуски приложений (не системных)");
        int shown = 0;
        for (Launch launch : data.launches) {
            if (!userApp(launch.path)) continue;
            String name = app(data, launch.path);
            out.append("  ").append(right(f("%.1f", launch.iosSeconds), 8)).append(" с iOS  ").append(pad(launch.kind, 6)).append(name != null ? name + "  " : "").append(launch.path).append('\n');
            shown++;
        }
        if (shown == 0) out.append("  за сеанс не запускалось ни одного приложения из /Applications и /var/mobile/Applications\n");

        rule(out, "все запущенные программы по числу запусков");
        Map<String, int[]> counts = new LinkedHashMap<>();
        for (Launch launch : data.launches) counts.computeIfAbsent(launch.path, key -> new int[1])[0]++;
        List<Map.Entry<String, int[]>> ordered = new ArrayList<>(counts.entrySet());
        ordered.sort((x, y) -> Integer.compare(y.getValue()[0], x.getValue()[0]));
        out.append("  ").append(right("запусков", 8)).append("  программа\n");
        for (int index = 0; index < Math.min(25, ordered.size()); index++) out.append("  ").append(right(Integer.toString(ordered.get(index).getValue()[0]), 8)).append("  ").append(ordered.get(index).getKey()).append('\n');
        if (ordered.isEmpty()) out.append("  запусков не зафиксировано (хук ядра не сработал или сеанс короткий)\n");
        out.append("  всего запусков: ").append(data.launches.size()).append(", разных программ: ").append(ordered.size()).append('\n');
        if (data.launchesDropped > 0) out.append("  не поместилось в отчёт: ").append(data.launchesDropped).append('\n');
        out.append("  «exec» и «spawn» — вызовы ядра execve и posix_spawn; каждая попытка запуска по PATH (например /usr/bin/fsck, /bin/fsck) тоже считается\n");

        rule(out, "порядок запуска");
        int limit = 400;
        for (int index = 0; index < Math.min(limit, data.launches.size()); index++) {
            Launch launch = data.launches.get(index);
            out.append("  ").append(right(f("%.3f", launch.iosSeconds), 9)).append("  ").append(pad(launch.kind, 6)).append(launch.path).append('\n');
        }
        if (data.launches.size() > limit) out.append("  … и ещё ").append(data.launches.size() - limit).append(" запусков\n");
    }

    private static void timeline(StringBuilder out, Data data) {
        List<Sample> samples = data.samples;
        title(out, "Хронология по секундам");
        if (samples.size() < 2) { out.append("  нет данных\n"); return; }
        out.append("  ").append(pad("время", 9)).append(right("iOS×", 6)).append(right("млн инстр", 10)).append(right("простой", 8)).append(right("CPU", 6)).append(right("эмул.", 7))
            .append(right("панель", 8)).append(right("игра/с", 8)).append(right("CA/с", 6)).append(right("экран/с", 9)).append(right("устар./с", 10)).append(right("GL/с", 8)).append(right("GL мс/с", 9))
            .append(right("swap мс", 9)).append(right("°C", 6)).append(right("терм.", 7)).append(right("ОЗУ МБ", 8)).append(right("Гц", 4)).append("  события\n");
        int hottest = -1;
        long best = -1;
        Sample finish = samples.get(samples.size() - 1);
        for (int index = 0; index < finish.threadMillis.length; index++) if (finish.threadMillis[index] > best) { best = finish.threadMillis[index]; hottest = index; }
        int event = 0;
        for (int index = 0; index + 1 < samples.size(); index++) {
            Sample x = samples.get(index), y = samples.get(index + 1);
            double s = Math.max(1e-3, y.seconds - x.seconds);
            double ios = data.delta(x, y, E_VIRTUAL) / data.clockPerSecond / s;
            double mips = data.delta(x, y, E_RETIRED) / s / 1e6, idle = data.delta(x, y, E_IDLE) / 1e9 / s * 100;
            double cpu = (y.cpuMillis - x.cpuMillis) / 10d / s;
            double emulator = hottest >= 0 && hottest < x.threadMillis.length && hottest < y.threadMillis.length ? (y.threadMillis[hottest] - x.threadMillis[hottest]) / 10d / s : Double.NaN;
            double shown = (data.delta(x, y, G_DRAWS) + data.delta(x, y, G_CPU_FRAMES)) / s;
            double swaps = data.delta(x, y, G_SWAPS), swap = swaps > 0 ? data.delta(x, y, G_SWAP_NS) / swaps / 1e6 : 0;
            StringBuilder notes = new StringBuilder();
            while (event < data.events.size() && data.events.get(event).seconds <= y.seconds) {
                if (data.events.get(event).seconds > x.seconds || index == 0) notes.append(notes.length() > 0 ? "; " : "").append(data.events.get(event).text);
                event++;
            }
            if (index > 0 && data.v(x, E_PANEL) != data.v(y, E_PANEL)) notes.append(notes.length() > 0 ? "; " : "").append(data.v(y, E_PANEL) != 0 ? "панель iOS включилась" : "панель iOS погасла");
            out.append("  ").append(pad(clock(y.seconds), 9)).append(right(f("%.2f", ios), 6)).append(right(f("%.0f", mips), 10)).append(right(f("%.0f%%", idle), 8))
                .append(right(f("%.0f%%", cpu), 6)).append(right(Double.isNaN(emulator) ? "—" : f("%.0f%%", emulator), 7)).append(right(data.v(y, E_PANEL) != 0 ? "вкл" : "выкл", 8))
                .append(right(f("%.0f", data.delta(x, y, G_DRAWABLE_PRESENTS) / s), 8)).append(right(f("%.0f", data.delta(x, y, G_IMAGE_PRESENTS) / s), 6))
                .append(right(f("%.0f", shown), 9)).append(right(f("%.0f", data.delta(x, y, G_ACQUIRE_STALE) / s), 10))
                .append(right(f("%.0f", data.delta(x, y, G_CALLS) / s), 8)).append(right(f("%.1f", data.delta(x, y, G_NS) / 1e6 / s), 9)).append(right(f("%.2f", swap), 9))
                .append(right(y.batteryTenths == Integer.MIN_VALUE ? "—" : f("%.1f", y.batteryTenths / 10d), 6)).append(right(Integer.toString(y.thermal), 7))
                .append(right(f("%d", y.residentKb / 1024), 8)).append(right(Integer.toString(y.rate), 4)).append("  ").append(notes).append('\n');
        }
        out.append("  iOS× — секунд iOS за секунду телефона · простой — ожидание события или часов iOS · CPU — % одного ядра у всего процесса, эмул. — у самого нагруженного потока\n");
        out.append("  панель — включён ли экран iOS · игра/с — кадры, которые приложение iOS отдало через presentRenderbuffer · CA/с — кадры композитора iOS (backboardd) · экран/с — кадры, нарисованные на экране Android\n");
        out.append("  устар./с — сколько раз экран спросил новый кадр и не получил · терм. — статус PowerManager 0…6 · swap — среднее время eglSwapBuffers за секунду · события — Android, кнопки, панель iOS\n");
        if (!data.events.isEmpty()) {
            rule(out, "события по порядку");
            for (Line line : data.events) out.append("  ").append(pad(f("%s.%d", clock(line.seconds), (int)((line.seconds % 1) * 10)), 9)).append(line.text).append('\n');
        }
    }

    private static void appLog(StringBuilder out, Data data) {
        if (data.appLog.isEmpty() && data.previousRun == null) return;
        title(out, "Журнал приложения");
        if (data.previousRun != null) out.append("  прошлый запуск приложения: ").append(data.previousRun).append('\n');
        for (String line : data.appLog) out.append("  ").append(line).append('\n');
    }

    /* every counter of the run, whether a section reads it or not: a new counter shows up here by itself */
    private static void counters(StringBuilder out, Data data) {
        List<Sample> samples = data.samples;
        title(out, "Все счётчики");
        if (samples.size() < 2) { out.append("  нет данных\n"); return; }
        Sample first = samples.get(0), last = samples.get(samples.size() - 1);
        double span = Math.max(1e-3, last.seconds - first.seconds);
        out.append("  ").append(pad("счётчик", 40)).append(pad("вид", 9)).append(right("итого или последнее", 22)).append(right("в секунду · мин / среднее / макс", 38)).append('\n');
        for (int index = 0; index < data.names.size(); index++) {
            String name = data.names.get(index);
            boolean level = data.levels.get(index);
            out.append("  ").append(left(name, 40)).append(pad(level ? "уровень" : "сумма", 9));
            if (!level) {
                out.append(right(number(data.v(last, name)), 22)).append(right(f("%.1f/с", (data.v(last, name) - data.v(first, name)) / span), 38)).append('\n');
                continue;
            }
            long low = Long.MAX_VALUE, high = Long.MIN_VALUE;
            double sum = 0;
            for (Sample sample : samples) { long value = data.v(sample, name); low = Math.min(low, value); high = Math.max(high, value); sum += value; }
            out.append(right(number(data.v(last, name)), 22)).append(right(f("%s / %.1f / %s", number(low), sum / samples.size(), number(high)), 38)).append('\n');
        }
    }

    /* the same readings for a spreadsheet or a script: a header of the counter names and one row per sample, totals
       cumulative as they were read */
    static String csv(Data data) {
        StringBuilder out = new StringBuilder(64 * 1024);
        out.append("seconds,cpu_ms,resident_kb,thermal,headroom,battery_tenths,battery_percent,tick_ns,ticks,ios_rate,ios_clock_hz");
        for (String name : data.names) out.append(',').append(name);
        out.append('\n');
        for (Sample sample : data.samples) {
            out.append(f("%.3f,%d,%d,%d,%.3f,%d,%d,%d,%d,%d,%.0f", sample.seconds, sample.cpuMillis, sample.residentKb, sample.thermal, sample.headroom,
                sample.batteryTenths == Integer.MIN_VALUE ? -1 : sample.batteryTenths, sample.batteryPercent, sample.tickNanos, sample.ticks, sample.rate, data.clockPerSecond));
            for (int index = 0; index < data.names.size(); index++) out.append(',').append(index < sample.values.length ? sample.values[index] : 0);
            out.append('\n');
        }
        return out.toString();
    }

    private static void kernel(StringBuilder out, Data data) {
        title(out, "Журнал ядра iOS");
        if (data.kernel.isEmpty()) { out.append("  сообщений не было\n"); return; }
        for (Line line : data.kernel) out.append("  ").append(pad(clock(line.seconds), 8)).append(line.text).append('\n');
        if (data.kernelDropped > 0) out.append("  … ещё ").append(data.kernelDropped).append(" строк не поместилось\n");
    }
}

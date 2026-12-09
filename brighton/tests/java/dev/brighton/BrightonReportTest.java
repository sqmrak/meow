package dev.brighton;

import java.util.ArrayList;
import java.util.Arrays;

public final class BrightonReportTest {
    private static void check(boolean condition, String what) { if (!condition) throw new AssertionError(what); }

    private static void put(BrightonReport.Data data, BrightonReport.Sample sample, String name, boolean level, long value) {
        int index = data.register(name, level);
        if (sample.values.length <= index) sample.values = java.util.Arrays.copyOf(sample.values, index + 1);
        sample.values[index] = value;
    }

    /* a run of `seconds` readings: the ios retires 300 million instructions a second, idles a third of the time and draws 30 frames */
    static BrightonReport.Data data(int seconds) {
        BrightonReport.Data data = new BrightonReport.Data();
        data.version = "0.1";
        data.startedAt = 1_760_000_000_000L;
        data.finished = true;
        data.endReason = "Устройство остановлено";
        data.clockPerSecond = 24_000_000d * 8;
        data.device.put("модель", "samsung SM-S938B");
        data.settings.put("память iOS", "1024 МиБ");
        data.gpu = new String[] {"Qualcomm", "Adreno (TM) 830", "OpenGL ES 3.2", "OpenGL ES GLSL ES 3.20", "16384"};
        data.threadNames = new String[] {"Thread-5", "RenderThread", "AudioTrack"};
        for (int second = 0; second <= seconds; second++) {
            BrightonReport.Sample sample = new BrightonReport.Sample();
            sample.seconds = second;
            put(data, sample, BrightonReport.E_RETIRED, false, 300_000_000L * second);
            put(data, sample, BrightonReport.E_VIRTUAL, false, (long)(192_000_000L * second * 0.9));
            put(data, sample, BrightonReport.E_IDLE, false, 330_000_000L * second);
            put(data, sample, BrightonReport.E_BLOCKS, false, 1000L * second);
            put(data, sample, BrightonReport.E_TRANSLATED, false, 9000L * second);
            put(data, sample, BrightonReport.E_TRANSLATE_NS, false, 20_000_000L * second);
            put(data, sample, BrightonReport.E_INTERPRETED, false, 100_000L * second);
            put(data, sample, BrightonReport.E_INTERPRETED_NS, false, 30_000_000L * second);
            put(data, sample, BrightonReport.E_FLUSHES, false, second / 10);
            put(data, sample, BrightonReport.E_RETRANSLATED, false, 400L * second);
            put(data, sample, BrightonReport.E_PANEL, true, second >= 30 && second < 33 ? 0 : 1);
            put(data, sample, BrightonReport.G_CALLS, false, 5000L * second);
            put(data, sample, BrightonReport.G_NS, false, 8_000_000L * second);
            put(data, sample, BrightonReport.G_DRAWS, false, 30L * second);
            put(data, sample, BrightonReport.G_SWAPS, false, 30L * second);
            put(data, sample, BrightonReport.G_SWAP_NS, false, 60_000_000L * second);
            put(data, sample, BrightonReport.G_SWAP_MAX_NS, true, second > 5 ? 60_000_000L : 8_000_000L);
            put(data, sample, BrightonReport.G_UNSUPPORTED, false, second);
            put(data, sample, BrightonReport.G_FAILED, false, second);
            put(data, sample, BrightonReport.GL_ERROR_COUNTERS[2], false, second);
            put(data, sample, BrightonReport.G_DRAWABLE_PRESENTS, false, 30L * second);
            put(data, sample, BrightonReport.G_IMAGE_PRESENTS, false, second > 20 && second <= 26 ? 30L * 20 : 30L * second);
            put(data, sample, BrightonReport.H_GAME, false, 30L * second);
            put(data, sample, BrightonReport.H_SHOWN, false, 30L * second);
            put(data, sample, BrightonReport.H_WINDOW_FAILURES, false, second > 10 ? 2 : 0);
            /* a counter nothing in the report knows by name */
            put(data, sample, "app.touches", false, 3L * second);
            sample.cpuMillis = 900L * second;
            sample.threadMillis = new long[] {600L * second, 200L * second, 10L * second};
            sample.thermal = second > 10 ? 2 : 0;
            sample.batteryTenths = 310 + second;
            sample.batteryPercent = 80;
            sample.residentKb = 400_000 + second * 100L;
            sample.rate = 60;
            data.samples.add(sample);
        }
        data.slotNames[10] = "glClear";
        data.slotNames[65] = "glDrawArrays";
        data.slotCalls[10] = 1200; data.slotNanos[10] = 4_000_000;
        data.slotCalls[65] = 90_000; data.slotNanos[65] = 600_000_000;
        data.slotCalls[500] = 7; data.slotFailed[500] = 7; data.slotResult[500] = -8;
        data.launches.add(new BrightonReport.Launch(1.431, "spawn", "/bin/launchctl"));
        data.launches.add(new BrightonReport.Launch(9.5, "spawn", "/var/mobile/Applications/AAAA-BBBB/Game.app/Game"));
        data.launches.add(new BrightonReport.Launch(9.6, "exec", "/usr/bin/fsck"));
        data.launches.add(new BrightonReport.Launch(9.7, "exec", "/usr/bin/fsck"));
        data.events.add(new BrightonReport.Line(3.2, "приложение свёрнуто"));
        data.events.add(new BrightonReport.Line(3.9, "приложение на экране"));
        data.kernel.add(new BrightonReport.Line(2.5, "launchd[86] Builtin profile: MobileMail (sandbox)"));
        data.apps = new ArrayList<>();
        data.apps.add(new BrightonReport.App("AAAA-BBBB", "Game", "com.example.game", "1.2"));
        data.notes.add("прим.");
        return data;
    }

    public static void main(String[] args) {
        check(BrightonReport.number(0).equals("0") && BrightonReport.number(999).equals("999") && BrightonReport.number(1000).equals("1 000")
            && BrightonReport.number(-1234567).equals("-1 234 567"), "number grouping");
        check(BrightonReport.clock(0).equals("00:00") && BrightonReport.clock(75.4).equals("01:15") && BrightonReport.clock(3725).equals("1:02:05")
            && BrightonReport.clock(-3).equals("00:00"), "clock");
        check(BrightonReport.bytes(1023).equals("1023 Б") && BrightonReport.bytes(1536).equals("1.5 КБ") && BrightonReport.bytes(5L << 30).equals("5.00 ГБ"), "bytes");
        check(BrightonReport.spark(new double[0], 10).isEmpty(), "empty spark");
        check(BrightonReport.spark(new double[] {5, 5, 5}, 10).equals("▁▁▁"), "flat spark");
        check(BrightonReport.spark(new double[] {0, 1, 2, 3, 4, 5, 6, 7}, 8).equals("▁▂▃▄▅▆▇█"), "rising spark " + BrightonReport.spark(new double[] {0, 1, 2, 3, 4, 5, 6, 7}, 8));
        check(BrightonReport.spark(new double[100], 20).length() == 20, "spark width");
        check(BrightonReport.spark(new double[] {1, 9}, 60).length() == 2, "spark never wider than the data");

        String text = BrightonReport.render(data(40));
        BrightonReport.Data waits = data(2);
        for (BrightonReport.Sample sample : waits.samples) {
            put(waits, sample, BrightonReport.E_PACING, false, 100_000_000L * (long)sample.seconds);
            put(waits, sample, BrightonReport.E_AWAITING, false, 230_000_000L * (long)sample.seconds);
            put(waits, sample, BrightonReport.E_BUSY, false, 500_000_000L * (long)sample.seconds);
        }
        String separateWaits = BrightonReport.render(waits);
        check(separateWaits.contains("часы до события устройства 0.20 с · WFI без события 0.46 с"), "wait reasons are separate");
        check(separateWaits.contains("1.0 с / 0.7 с"), "busy time comes from measured work");
        for (String part : new String[] {"отчёт о работе iOS", "Итоги", "Скорость: эмуляция процессора", "Графика и отрисовка", "Приложения и процессы iOS",
            "Хронология по секундам", "Журнал ядра iOS", "Замечания сборщика", "конец отчёта", "Adreno (TM) 830", "glDrawArrays", "нет реализации в драйвере",
            "Game  /var/mobile/Applications/AAAA-BBBB/Game.app/Game", "GL_INVALID_OPERATION 40", "samsung SM-S938B", "MobileMail", "на что обратить внимание"}) {
            check(text.contains(part), "missing " + part);
        }
        /* the compositor stayed silent for six seconds with the panel lit, and the panel went dark once */
        check(text.contains("композитор iOS не отдавал кадры, а игра их выводила: 00:20…00:26 (6 с"), "compositor stall " + text.lines().filter(l -> l.contains("композитор")).findFirst().orElse("none"));
        check(text.contains("панель iOS выключалась 1 раз(а): 00:30"), "panel off");
        check(text.contains("панель iOS погасла") && text.contains("панель iOS включилась") && text.contains("приложение свёрнуто"), "timeline events");
        check(text.contains("события по порядку"), "event section");
        /* two fsck launches count as one program with two runs */
        check(text.contains("         2  /usr/bin/fsck"), "launch counts");
        /* the throttling and the swap stalls the data shows are called out */
        check(text.contains("eglSwapBuffers) задерживался до 60 мс") && text.contains("статуса «умеренный»"), "remarks");
        /* 40 intervals of one second */
        int rows = 0;
        for (String line : text.split("\n")) if (line.matches("  \\d\\d:\\d\\d {2,}\\d\\.\\d\\d .*")) rows++;
        check(rows == 40, "timeline rows " + rows);
        for (String line : text.split("\n")) check(line.length() <= 200, "line length " + line.length());

        /* every counter shows in the full table, also the one no section knows, totals with a rate and levels with a range */
        check(text.contains("app.touches") && text.contains("сумма") && text.contains("уровень") && text.contains("engine.panel_lit"), "all counters table");
        check(text.contains("окно EAGL в iOS не приняло кадр игры"), "window failures remark");
        /* the csv has the names in registration order and a row per sample */
        String[] csvRows = BrightonReport.csv(data(3)).split("\n");
        check(csvRows.length == 5 && csvRows[0].startsWith("seconds,cpu_ms,") && csvRows[0].contains(",ios_clock_hz,") && csvRows[0].contains(",engine.retired,") && csvRows[0].endsWith(",app.touches"), "csv header " + csvRows[0]);
        check(csvRows[4].startsWith("3.000,2700,") && csvRows[4].endsWith(",9"), "csv row " + csvRows[4]);
        /* a name registered late reads as zero in the samples before it */
        BrightonReport.Data late = data(2);
        late.register("app.late", false);
        check(BrightonReport.csv(late).split("\n")[1].endsWith(",0"), "late counter");
        check(late.v(late.samples.get(1), "app.unknown") == 0 && late.index("app.unknown") == -1, "unknown counter");
        check(late.register("app.touches", false) == late.index("app.touches"), "register is idempotent");

        /* the phone not drawing is a stall only while the app is on the screen. the compositor is silent from 21 to 26 s
           in the synthetic run, so the phone stalls from 10 to 20 s and again from 26 s */
        BrightonReport.Data silent = data(30);
        for (BrightonReport.Sample sample : silent.samples) put(silent, sample, BrightonReport.G_DRAWS, false, sample.seconds > 10 ? 300 : 30L * (long)sample.seconds);
        silent.events.clear();
        String onScreen = BrightonReport.render(silent);
        check(onScreen.contains("экран телефона их не рисовал: 00:10…00:20 (10 с") && onScreen.contains("экран телефона их не рисовал: 00:26…00:29"), "phone stall while on screen");
        silent.events.add(new BrightonReport.Line(8, "приложение свёрнуто"));
        silent.events.add(new BrightonReport.Line(40, "приложение на экране"));
        check(!BrightonReport.render(silent).contains("экран телефона их не рисовал"), "no stall while the app is away");
        silent.events.clear();
        silent.events.add(new BrightonReport.Line(5, "приложение на экране"));
        check(BrightonReport.render(silent).contains("экран телефона их не рисовал: 00:10…00:20"), "away until 5 s, then on screen");
        silent.events.add(new BrightonReport.Line(12, "приложение свёрнуто"));
        silent.events.add(new BrightonReport.Line(20, "приложение на экране"));
        String partial = BrightonReport.render(silent);
        check(!partial.contains("00:10…00:20") && partial.contains("экран телефона их не рисовал: 00:26…00:29"), "stall outside the away part");

        /* short or empty runs still render every section */
        for (int seconds : new int[] {0, 1}) {
            BrightonReport.Data small = data(seconds);
            check(BrightonReport.render(small).contains("конец отчёта"), "short run " + seconds);
        }
        BrightonReport.Data none = new BrightonReport.Data();
        none.apps = null;
        String empty = BrightonReport.render(none);
        check(empty.contains("мало данных") && empty.contains("список недоступен") && empty.contains("запусков не зафиксировано"), "empty run");
        BrightonReport.Data unfinished = data(5);
        unfinished.finished = false;
        check(BrightonReport.render(unfinished).contains("оборван"), "unfinished marker");

        /* the rhythm of frames, the tables a source hands over and the crash logs of the disk */
        BrightonReport.Data rich = data(10);
        for (BrightonReport.Sample sample : rich.samples) {
            put(rich, sample, "display.swap_gap_20_40ms", false, 30L * (long)sample.seconds);
            put(rich, sample, "gl.game_gap_lt12ms", false, 10L * (long)sample.seconds);
            put(rich, sample, "gl.game_gap_12_20ms", false, 30L * (long)sample.seconds);
        }
        rich.tables.put("инструкции, которые выполнял интерпретатор", new ArrayList<>(Arrays.asList("500\tT loadMultiple", "20\tA coprocessor")));
        rich.tables.put("пустая таблица", new ArrayList<>());
        rich.crashNames.add("Horn_2026-10-07-184310_iPod.plist");
        rich.crashLogs.add(new String[] {"Horn_2026-10-07-184310_iPod.plist", "300", "Exception Type: EXC_BAD_ACCESS\nThread 0 crashed"});
        String richText = BrightonReport.render(rich);
        check(richText.contains("Ритм кадров") && richText.matches("(?s).*кадры на экране Android\\s+0%\\s+0%\\s+100%.*"), "all screen gaps in the 20 to 40 range");
        check(richText.matches("(?s).*кадры приложения iOS \\(presentRenderbuffer\\)\\s+25%\\s+75%.*"), "a quarter of the game gaps under 12 ms");
        check(!richText.contains("кадры композитора iOS (backboardd)  "), "a series without frames is left out");
        check(richText.contains("500             T loadMultiple") && richText.contains("пусто"), "tables are columns, an empty one says so");
        check(richText.contains("файлов: 1, новые первыми") && richText.contains("Exception Type: EXC_BAD_ACCESS") && richText.contains("300 байт"), "crash logs");
        check(BrightonReport.render(data(5)).contains("файлов нет"), "no crash files");
        BrightonReport.Data skipping = data(20);
        for (BrightonReport.Sample sample : skipping.samples) {
            put(skipping, sample, BrightonReport.G_DRAWS, false, 10L * (long)sample.seconds);
            put(skipping, sample, BrightonReport.G_IMAGE_PRESENTS, false, 30L * (long)sample.seconds);
        }
        check(BrightonReport.render(skipping).contains("экран показал 33% кадров композитора iOS (200 из 600)"), "the screen drops frames");

        /* a quiet healthy run has nothing to remark on */
        BrightonReport.Data calm = data(20);
        for (BrightonReport.Sample sample : calm.samples) {
            sample.thermal = 0;
            put(calm, sample, BrightonReport.G_UNSUPPORTED, false, 0);
            put(calm, sample, BrightonReport.G_FAILED, false, 0);
            put(calm, sample, BrightonReport.GL_ERROR_COUNTERS[2], false, 0);
            put(calm, sample, BrightonReport.G_SWAP_MAX_NS, true, 5_000_000L);
            put(calm, sample, BrightonReport.H_WINDOW_FAILURES, false, 0);
            put(calm, sample, BrightonReport.E_FLUSHES, false, 0);
            put(calm, sample, BrightonReport.E_RETRANSLATED, false, 0);
            put(calm, sample, BrightonReport.E_INTERPRETED_NS, false, 0);
            put(calm, sample, BrightonReport.E_TRANSLATE_NS, false, 0);
            put(calm, sample, BrightonReport.E_IDLE, false, 600_000_000L * (long)sample.seconds);
            put(calm, sample, BrightonReport.E_VIRTUAL, false, 192_000_000L * (long)sample.seconds);
            put(calm, sample, BrightonReport.E_PANEL, true, 1);
            put(calm, sample, BrightonReport.G_IMAGE_PRESENTS, false, 30L * (long)sample.seconds);
        }
        calm.slotFailed = new long[BrightonReport.SLOTS];
        check(BrightonReport.render(calm).contains("явных проблем в этом сеансе не видно"), "calm run");
        System.out.println("report checks passed");
        if (args.length > 0) System.out.println(BrightonReport.render(data(Integer.parseInt(args[0]))));
    }
}

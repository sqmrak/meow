package dev.brighton;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Comparator;

public final class BrightonJournalTest {
    private static void check(boolean value) {
        if (!value) throw new AssertionError();
    }

    public static void main(String[] args) throws IOException {
        Path directory = Files.createTempDirectory("brighton-journal");
        try {
            BrightonJournal first = new BrightonJournal(directory);
            check(first.previous.isEmpty());
            first.save("first checkpoint\n");
            first.save("last checkpoint · 日志\n");
            Files.writeString(directory.resolve("brighton-current.log.part"), "partial write");

            BrightonJournal second = new BrightonJournal(directory);
            check(second.previous.equals("last checkpoint · 日志\n"));
            BrightonJournal third = new BrightonJournal(directory);
            check(third.previous.equals(second.previous));

            BrightonLog log = new BrightonLog();
            for (int line = 0; line < BrightonLog.CAPACITY; line++) log.append("日志");
            log.append("newest");
            check(log.toString().length() <= BrightonLog.CAPACITY);
            check(log.toString().endsWith("newest\n"));
            third.save(log.toString());
            try {
                third.save("日".repeat(BrightonLog.CAPACITY + 1));
                throw new AssertionError("oversized journal was accepted");
            } catch (IOException expected) {
                check(new BrightonJournal(directory).previous.equals(log.toString()));
            }
        } finally {
            try (var files = Files.walk(directory)) {
                for (Path file : files.sorted(Comparator.reverseOrder()).toList()) Files.delete(file);
            }
        }
        System.out.println("journal rotation, interrupted replacement, UTF-8 and bounds passed");
    }
}

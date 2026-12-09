package dev.brighton;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;

final class BrightonJournal {
    private static final int MAX_BYTES = BrightonLog.CAPACITY * 3;
    private final Path current, staging;
    final String previous;

    BrightonJournal(Path directory) throws IOException {
        current = directory.resolve("brighton-current.log");
        staging = directory.resolve("brighton-current.log.part");
        Path prior = directory.resolve("brighton-previous.log");
        try {
            Files.move(current, prior, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
        } catch (NoSuchFileException absent) {
            // keep the previous run when brighton was reopened without starting an operation
        }
        previous = read(prior);
    }

    private static String read(Path file) throws IOException {
        try (InputStream input = Files.newInputStream(file)) {
            byte[] bytes = new byte[MAX_BYTES];
            int length = 0;
            while (length < bytes.length) {
                int count = input.read(bytes, length, bytes.length - length);
                if (count < 0) break;
                length += count;
            }
            if (input.read() != -1) throw new IOException("Brighton journal exceeds its size limit");
            return new String(bytes, 0, length, StandardCharsets.UTF_8);
        } catch (NoSuchFileException absent) {
            return "";
        }
    }

    void save(String text) throws IOException {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        if (bytes.length > MAX_BYTES) throw new IOException("Brighton journal exceeds its size limit");
        Files.write(staging, bytes);
        // a process exit during writing leaves the last complete snapshot readable
        Files.move(staging, current, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
    }
}

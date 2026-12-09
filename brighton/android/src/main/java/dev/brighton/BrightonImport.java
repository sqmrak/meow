package dev.brighton;

import java.io.File;
import java.io.FileOutputStream;
import java.io.FilterInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;

final class BrightonImport {
    private BrightonImport() {}
    interface Progress { void changed(long transferred, long length, int percent); }

    static InputStream track(InputStream source, long length, Progress progress) {
        return new FilterInputStream(source) {
            private long transferred, reported;
            private int previousPercent = -1;

            private void advance(int count) {
                if (count <= 0) return;
                transferred += count;
                boolean known = length > 0 && transferred <= length;
                // keep 100% reserved for a successful disk commit
                int percent = known ? Math.min(99, (int) (100.0 * transferred / length)) : -1;
                if (known ? percent == previousPercent : previousPercent < 0 && transferred - reported < (1L << 20))
                    return;
                previousPercent = percent;
                reported = transferred;
                progress.changed(transferred, known ? length : -1, percent);
            }

            @Override public int read() throws IOException {
                int value = in.read();
                if (value >= 0) advance(1);
                return value;
            }

            @Override public int read(byte[] buffer, int offset, int length) throws IOException {
                int count = in.read(buffer, offset, length);
                advance(count);
                return count;
            }
        };
    }

    static void copy(InputStream source, File target, long limit) throws IOException {
        if (source == null || limit <= 0) throw new IOException("Файл недоступен");
        File directory = target.getParentFile();
        if (directory == null || (!directory.isDirectory() && !directory.mkdirs()))
            throw new IOException("Не удалось создать каталог устройства");
        File temporary = File.createTempFile("import-", ".part", directory);
        boolean committed = false;
        Throwable failure = null;
        try {
            try (FileOutputStream destination = new FileOutputStream(temporary)) {
                byte[] buffer = new byte[65536];
                long total = 0;
                int count;
                while ((count = source.read(buffer)) != -1) {
                    if (count == 0) throw new IOException("Источник не возвращает данные");
                    if (count > limit - total) throw new IOException("Файл превышает допустимый размер");
                    total += count;
                    destination.write(buffer, 0, count);
                }
                if (total == 0) throw new IOException("Файл пуст");
                destination.getFD().sync();
            }
            // a failed or interrupted copy must leave the previous ios disk intact
            Files.move(temporary.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            committed = true;
        } catch (IOException | RuntimeException error) {
            failure = error;
            // FileOutputStream reports a full device only in the text of the exception
            if (error instanceof IOException && String.valueOf(error.getMessage()).contains("ENOSPC"))
                throw new IOException("Недостаточно места на устройстве", error);
            throw error;
        } finally {
            if (!committed) {
                try { Files.deleteIfExists(temporary.toPath()); }
                catch (IOException cleanup) {
                    if (failure != null) failure.addSuppressed(cleanup);
                    else throw cleanup;
                }
            }
        }
    }
}

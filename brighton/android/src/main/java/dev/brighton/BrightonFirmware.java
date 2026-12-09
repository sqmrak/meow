package dev.brighton;

import java.io.EOFException;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.net.URL;
import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLProtocolException;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HashSet;
import java.util.Set;
import java.util.function.BooleanSupplier;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

final class BrightonFirmware {
    static final String URL = BrightonGuest.IPOD.url;
    static final long SIZE = BrightonGuest.IPOD.size;
    static final String SHA256 = BrightonGuest.IPOD.sha256;
    private static final String[] NAMES = {"kernel.img3", "tree.img3", "root-encrypted.dmg", "applelogo.img3"};
    private static final long[] LIMITS = {64L << 20, 4L << 20, 2L << 30, 1L << 20};
    /* preparation stages shown on the main screen; percent is -1 while unknown */
    static final int STEP_DOWNLOAD = 1, STEP_VERIFY = 2, STEP_EXTRACT = 3, STEP_DISK = 4;
    enum DownloadEvent { VERIFY_CACHED, VERIFY_DOWNLOADED, RESUME, START, TRANSFER }
    interface Progress { void changed(DownloadEvent event, int percent, long downloaded, double speed); }
    private BrightonFirmware() {}

    static void cancelled(BooleanSupplier cancel) throws IOException {
        if (cancel.getAsBoolean()) throw new java.io.InterruptedIOException("Подготовка отменена");
    }
    private static MessageDigest sha256() throws IOException {
        try { return MessageDigest.getInstance("SHA-256"); }
        catch (NoSuchAlgorithmException failure) { throw new IOException("SHA-256 недоступен", failure); }
    }

    private static void hashFile(File file, MessageDigest hash, BooleanSupplier cancel) throws IOException {
        try (InputStream input = Files.newInputStream(file.toPath())) {
            byte[] buffer = new byte[65536];
            for (int count; (count = input.read(buffer)) != -1;) {
                cancelled(cancel);
                if (count == 0) throw new IOException("Пустое чтение архива");
                hash.update(buffer, 0, count);
            }
        }
    }

    private static String hex(byte[] digest) {
        StringBuilder result = new StringBuilder(64);
        for (byte value : digest) result.append(String.format(java.util.Locale.ROOT, "%02x", value & 255));
        return result.toString();
    }

    static String digest(File file, BooleanSupplier cancel) throws IOException {
        MessageDigest hash = sha256();
        hashFile(file, hash, cancel);
        return hex(hash.digest());
    }

    static void verify(File file, BooleanSupplier cancel) throws IOException {
        verify(file, BrightonGuest.IPOD, cancel);
    }

    static void verify(File file, BrightonGuest guest, BooleanSupplier cancel) throws IOException {
        if (!matches(file, guest, cancel)) throw new IOException("Контрольная сумма IPSW не совпадает");
    }

    private static boolean matches(File file, BrightonGuest guest, BooleanSupplier cancel) throws IOException {
        return file.length() == guest.size && guest.sha256.equals(digest(file, cancel));
    }

    static File download(File cache, BrightonGuest guest, BooleanSupplier cancel, Progress progress) throws IOException {
        if (!cache.isDirectory() && !cache.mkdirs()) throw new IOException("Не удалось создать кеш загрузки");
        File archive = new File(cache, guest.build + ".ipsw");
        File partial = new File(cache, guest.build + ".ipsw.part");
        cancelled(cancel);
        if (archive.exists()) {
            progress.changed(DownloadEvent.VERIFY_CACHED, -1, 0, 0);
            if (matches(archive, guest, cancel)) return archive;
            Files.delete(archive.toPath());
        }
        for (int attempt = 1; ; attempt++) {
            cancelled(cancel);
            long offset = partial.length();
            if (offset >= guest.size) {
                progress.changed(DownloadEvent.VERIFY_DOWNLOADED, -1, 0, 0);
                if (matches(partial, guest, cancel)) return commitDownload(partial, archive, cancel);
                Files.delete(partial.toPath());
                offset = 0;
            }

            try {
                downloadAttempt(partial, guest, offset, cancel, progress);
                return commitDownload(partial, archive, cancel);
            } catch (DownloadInterrupted failure) {
                if (attempt == 4) throw failure;
            }
        }
    }

    private static void downloadAttempt(File partial, BrightonGuest guest, long offset,
        BooleanSupplier cancel, Progress progress) throws IOException {
        MessageDigest hash = sha256();
        HttpsURLConnection connection = openDownload(new URL(guest.url), offset, cancel);
        try {
            int status = connection.getResponseCode();
            if (status == 200) offset = 0;
            if (!validDownloadResponse(status, connection.getContentLengthLong(),
                connection.getHeaderField("Content-Range"), offset, guest.size))
                throw new IOException("Сервер вернул неверный диапазон IPSW");
            if (offset > 0) {
                progress.changed(DownloadEvent.RESUME, percent(offset, guest.size), offset, 0);
                hashFile(partial, hash, cancel);
            }
            final long initial = offset;
            final long started = System.nanoTime();
            progress.changed(DownloadEvent.START, percent(offset, guest.size), offset, 0);
            try (InputStream input = connection.getInputStream()) {
                transfer(input, partial, initial, guest.size, hash, cancel, total -> {
                    double elapsed = (System.nanoTime() - started) / 1e9;
                    double speed = elapsed >= 1 ? (total - initial) / elapsed / (1 << 20) : 0;
                    progress.changed(DownloadEvent.TRANSFER, percent(total, guest.size), total, speed);
                });
            }
        } finally {
            connection.disconnect();
        }
        if (!guest.sha256.equals(hex(hash.digest()))) {
            Files.delete(partial.toPath());
            throw new IOException("Контрольная сумма IPSW не совпадает");
        }
    }

    private static File commitDownload(File partial, File archive, BooleanSupplier cancel) throws IOException {
        cancelled(cancel);
        Files.move(partial.toPath(), archive.toPath(), StandardCopyOption.ATOMIC_MOVE);
        return archive;
    }

    private static int percent(long total, long size) {
        return (int) (total * 100 / size);
    }

    static boolean validDownloadResponse(int status, long length, String range, long offset, long size) {
        if (status == 200) return offset == 0 && length == size && range == null;
        return status == 206 && offset > 0 && offset < size && length == size - offset
            && ("bytes " + offset + "-" + (size - 1) + "/" + size).equals(range);
    }

    static void transfer(InputStream input, File partial, long offset, long size, MessageDigest hash,
        BooleanSupplier cancel, java.util.function.LongConsumer progress) throws IOException {
        cancelled(cancel);
        try (FileOutputStream output = new FileOutputStream(partial, offset > 0)) {
            byte[] buffer = new byte[65536];
            long total = offset, last = 0;
            long deadline = System.nanoTime() + java.util.concurrent.TimeUnit.HOURS.toNanos(2);
            while (true) {
                cancelled(cancel);
                final int count;
                try {
                    count = input.read(buffer);
                } catch (SSLProtocolException | SocketTimeoutException | SocketException | EOFException failure) {
                    // conscrypt can reject a record mid-download; resume only on a fresh tls connection
                    throw new DownloadInterrupted(failure);
                }
                if (count == -1) break;
                cancelled(cancel);
                if (count == 0 || count > size - total) throw new IOException("Неверный размер загрузки");
                long now = System.nanoTime();
                if (now - deadline >= 0) throw new IOException("Время загрузки истекло");
                output.write(buffer, 0, count);
                hash.update(buffer, 0, count);
                total += count;
                if (total == size || now - last >= 250000000L) {
                    progress.accept(total);
                    last = now;
                }
            }
            if (total != size) throw new DownloadInterrupted(new EOFException("IPSW загружен не полностью"));
            output.getFD().sync();
        }
    }

    static final class DownloadInterrupted extends IOException {
        DownloadInterrupted(IOException cause) { super(cause.getMessage(), cause); }
    }

    private static HttpsURLConnection openDownload(URL address, long offset, BooleanSupplier cancel) throws IOException {
        for (int redirect = 0; redirect <= 4; redirect++) {
            cancelled(cancel);
            HttpsURLConnection connection = (HttpsURLConnection) address.openConnection();
            boolean accepted = false;
            try {
                connection.setConnectTimeout(15000);
                connection.setReadTimeout(30000);
                connection.setInstanceFollowRedirects(false);
                connection.setRequestProperty("Accept-Encoding", "identity");
                if (offset > 0) connection.setRequestProperty("Range", "bytes=" + offset + "-");
                int status = connection.getResponseCode();
                if (status == 200 || status == 206) {
                    accepted = true;
                    return connection;
                }
                if (status < 300 || status > 399 || redirect == 4) throw new IOException("Загрузка IPSW: HTTP " + status);
                String location = connection.getHeaderField("Location");
                if (location == null) throw new IOException("Перенаправление без адреса");
                URL next = new URL(address, location);
                if (!next.getProtocol().equals("https") || (!next.getHost().equals("secure-appldnld.apple.com")
                    && !next.getHost().equals("appldnld.apple.com")))
                    throw new IOException("Неожиданный адрес прошивки");
                address = next;
            } finally {
                if (!accepted) connection.disconnect();
            }
        }
        throw new IOException("Слишком много перенаправлений IPSW");
    }

    static void components(File archive, File destination, BooleanSupplier cancel) throws IOException {
        components(archive, destination, BrightonGuest.IPOD, cancel);
    }
    static void components(File archive, File destination, BrightonGuest guest, BooleanSupplier cancel) throws IOException {
        if (!destination.mkdir()) throw new IOException("Каталог компонентов уже существует");
        try (ZipFile zip = new ZipFile(archive)) {
            Set<String> seen = new HashSet<>();
            java.util.Enumeration<? extends ZipEntry> all = zip.entries();
            while (all.hasMoreElements()) if (!seen.add(all.nextElement().getName())) throw new IOException("Повторяющийся файл IPSW");
            for (int index = 0; index < guest.paths.length; index++) {
                cancelled(cancel);
                ZipEntry entry = zip.getEntry(guest.paths[index]);
                if (entry == null || entry.isDirectory() || entry.getSize() <= 0 || entry.getSize() > LIMITS[index]) throw new IOException("Компонент IPSW отсутствует или слишком большой");
                copy(zip.getInputStream(entry), new File(destination, NAMES[index]), entry.getSize(), cancel);
            }
        }
    }
    static void tools(File archive, File directory, BooleanSupplier cancel) throws IOException {
        try (ZipFile zip = new ZipFile(archive)) {
            Set<String> seen = new HashSet<>();
            java.util.Enumeration<? extends ZipEntry> entries = zip.entries();
            long total = 0;
            while (entries.hasMoreElements()) {
                cancelled(cancel);
                ZipEntry entry = entries.nextElement();
                String name = entry.getName();
                if ((!name.startsWith("resources/") && !name.startsWith("cydia/")) || name.contains("\\") || name.indexOf('\0') >= 0 || name.length() > 256)
                    throw new IOException("Неверный путь встроенного файла");
                String[] parts = name.split("/", -1);
                if (parts.length != 2 || parts[1].isEmpty() || parts[1].equals(".") || parts[1].equals("..") || !seen.add(name) || seen.size() > 20000)
                    throw new IOException("Неверный файл ресурсов");
                long size = entry.getSize();
                if (size < 0 || size > (32L << 20) || size > (128L << 20) - total) throw new IOException("Ресурсы превышают допустимый размер");
                total += size;
                File target = new File(directory, name);
                if (!target.getParentFile().isDirectory() && !target.getParentFile().mkdir()) throw new IOException("Не удалось создать каталог ресурсов");
                copy(zip.getInputStream(entry), target, size, cancel);
            }
            if (!seen.contains("cydia/manifest.json") || !seen.contains("resources/brighton_netd.bin")) throw new IOException("Встроенные ресурсы неполны");
        }
    }
    private static void copy(InputStream input, File target, long size, BooleanSupplier cancel) throws IOException {
        try (InputStream source = input; FileOutputStream output = new FileOutputStream(target)) {
            byte[] buffer = new byte[65536]; long total = 0;
            for (int count; (count = source.read(buffer)) != -1;) {
                cancelled(cancel);
                if (count == 0 || count > size - total) throw new IOException("Неверный размер компонента");
                output.write(buffer, 0, count); total += count;
            }
            if (total != size) throw new IOException("Компонент обрезан");
            output.getFD().sync();
        }
    }
}

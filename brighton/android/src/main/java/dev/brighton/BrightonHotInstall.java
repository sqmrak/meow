package dev.brighton;

import com.jcraft.jsch.ChannelExec;
import com.jcraft.jsch.JSchException;
import com.jcraft.jsch.Session;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;

/* installs an ipa or a deb in the running ios, no stop needed. the file goes over ssh to the user's inbox
   in the ios and brighton_ctl, which Cydia's preparation puts there, does the rest: dpkg for a deb, and for an
   ipa the copy into /Applications and the springboard refresh */
final class BrightonHotInstall {
    private BrightonHotInstall() {}

    private static final String CTL = BrightonInstallNames.CTL, INBOX = BrightonInstallNames.INBOX;
    private static final String HOST_ID = "brighton-ios";
    private static final int OUTPUT_LIMIT = 64 << 10;
    private static final long UPLOAD_WAIT_MS = 30 * 60_000L, INSTALL_WAIT_MS = 15 * 60_000L, QUICK_WAIT_MS = 60_000L;

    /* the text brighton_ctl printed. the file in the ios inbox is removed whatever happens */
    static String install(Session ssh, File file, String name, boolean ipa) throws IOException {
        String remote = BrightonInstallNames.remoteName(name, ipa);
        String path = INBOX + "/" + remote;
        try {
            Result check = exec(ssh, "test -x " + CTL, null, QUICK_WAIT_MS);
            if (check.status != 0)
                throw new IOException("В этом iOS нет brighton_ctl. Подготовьте диск с Cydia (iPod: и с сетью), чтобы ставить без остановки.");
            Result upload = exec(ssh, "mkdir -p " + INBOX + " && cat > " + path + ".part && mv " + path + ".part " + path, file, UPLOAD_WAIT_MS);
            if (upload.status != 0) throw new IOException("Не удалось передать файл в iOS: " + upload.text());
            Result run = exec(ssh, BrightonInstallNames.command(ipa, remote), null, INSTALL_WAIT_MS);
            if (run.status != 0) throw new IOException(run.text().isEmpty() ? "Установка завершилась с кодом " + run.status : run.text());
            return run.text();
        } finally {
            try { exec(ssh, "rm -f " + path + " " + path + ".part", null, QUICK_WAIT_MS); }
            catch (IOException cleanup) { BrightonShell.trace.accept("hot install cleanup failed: " + cleanup); }
        }
    }

    static String apps(Session ssh) throws IOException {
        Result result = exec(ssh, CTL + " apps", null, QUICK_WAIT_MS, 8 << 20);
        if (result.truncated) throw new IOException("Список приложений слишком большой");
        if (result.status != 0)
            throw new IOException(result.text().isEmpty() ? "Не удалось получить список приложений iOS" : result.text());
        return result.text();
    }

    private static final class Result {
        final int status;
        final byte[] output;
        final boolean truncated;
        Result(int status, byte[] output, boolean truncated) {
            this.status = status; this.output = output; this.truncated = truncated;
        }
        String text() { return new String(output, StandardCharsets.UTF_8).trim(); }
    }

    /* runs one command, feeds `input` to its stdin, and waits for it to end for at most `waitMs` */
    private static Result exec(Session ssh, String command, File input, long waitMs) throws IOException {
        return exec(ssh, command, input, waitMs, OUTPUT_LIMIT);
    }

    private static Result exec(Session ssh, String command, File input, long waitMs, int limit) throws IOException {
        ChannelExec channel = null;
        try {
            channel = (ChannelExec)ssh.openChannel("exec");
            channel.setCommand(command);
            // stdout and stderr share one buffer, brighton_ctl reports its error on stderr
            ByteArrayOutputStream collected = new ByteArrayOutputStream();
            Limited output = new Limited(collected, limit);
            channel.setOutputStream(output, true);
            channel.setExtOutputStream(output, true);
            OutputStream remote = channel.getOutputStream();
            channel.connect(20_000);
            if (input != null) {
                try (InputStream source = new FileInputStream(input)) {
                    byte[] block = new byte[32768];
                    for (int count; (count = source.read(block)) != -1;) remote.write(block, 0, count);
                }
            }
            remote.close();
            long deadline = System.currentTimeMillis() + waitMs;
            while (!channel.isClosed()) {
                if (System.currentTimeMillis() > deadline) throw new IOException("iOS не ответила вовремя");
                try { Thread.sleep(50); }
                catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); throw new IOException("Установка прервана"); }
            }
            return new Result(channel.getExitStatus(), collected.toByteArray(), output.truncated);
        } catch (JSchException failure) {
            throw new IOException("SSH: " + failure.getMessage(), failure);
        } finally {
            if (channel != null) channel.disconnect();
        }
    }

    private static final class Limited extends OutputStream {
        private final ByteArrayOutputStream target;
        private final int limit;
        private volatile boolean truncated;
        Limited(ByteArrayOutputStream target, int limit) { this.target = target; this.limit = limit; }
        @Override public void write(int value) {
            synchronized (target) {
                if (target.size() < limit) target.write(value);
                else truncated = true;
            }
        }
        @Override public void write(byte[] bytes, int offset, int length) {
            synchronized (target) {
                int available = Math.min(length, limit - target.size());
                target.write(bytes, offset, available);
                if (available < length) truncated = true;
            }
        }
    }

    /* connects the way the terminal does, with the same trusted key */
    static Session connect(int port, BrightonHostKeyStore keys, String password) throws IOException {
        try { return BrightonShell.login("127.0.0.1", port, "root", password, keys, HOST_ID); }
        catch (JSchException failure) {
            String message = String.valueOf(failure.getMessage());
            if (message.contains("HostKey has been changed")) throw new IOException("Ключ SSH iOS изменился. Сбросьте ключ в терминале и повторите.", failure);
            if (message.contains("Auth")) throw new IOException("iOS не приняла пароль root (по умолчанию alpine).", failure);
            throw new IOException("SSH: " + message, failure);
        }
    }
}

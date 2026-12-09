package dev.brighton;

import com.jcraft.jsch.Channel;
import com.jcraft.jsch.ChannelShell;
import com.jcraft.jsch.HostKey;
import com.jcraft.jsch.HostKeyRepository;
import com.jcraft.jsch.JSch;
import com.jcraft.jsch.JSchException;
import com.jcraft.jsch.Session;
import com.jcraft.jsch.UserInfo;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;

/* a root shell in the ios over ssh, through the forwarded loopback port of the
   core. the ios key is trusted on first use and a different key later is a
   failure the caller shows, never a silent accept */
final class BrightonShell {
    interface Listener {
        /* on the reader thread */
        void output(byte[] data, int length);
        /* once, after the shell ended for any reason */
        void closed(String reason);
    }

    static final class Failure extends IOException {
        final boolean authentication, hostKeyChanged;
        Failure(String message, boolean authentication, boolean hostKeyChanged, Throwable cause) {
            super(message, cause);
            this.authentication = authentication;
            this.hostKeyChanged = hostKeyChanged;
        }
    }

    /* diagnostic lines, the app sends them to logcat */
    static volatile java.util.function.Consumer<String> trace = message -> {};

    private static final int CONNECT_TIMEOUT_MS = 20000, KEEPALIVE_MS = 15000, READ_BLOCK = 8192;
    private final Listener listener;
    private final ExecutorService writer = Executors.newSingleThreadExecutor();
    private volatile Session session;
    private volatile ChannelShell channel;
    private volatile OutputStream output;
    private boolean closed;

    BrightonShell(Listener listener) { this.listener = listener; }

    /* an authenticated ssh session to the ios, blocking, so never on the main thread. the terminal and the
       installs share the host key rules above */
    static Session login(String host, int port, String user, String password, BrightonHostKeyStore keys, String hostId)
        throws JSchException {
        JSch.setLogger(new com.jcraft.jsch.Logger() {
            @Override public boolean isEnabled(int level) { return level >= com.jcraft.jsch.Logger.INFO; }
            @Override public void log(int level, String message) { trace.accept("jsch " + level + " " + message); }
        });
        JSch jsch = new JSch();
        jsch.setHostKeyRepository(new TrustOnFirstUse(keys, hostId));
        Session opened = jsch.getSession(user, host, port);
        opened.setPassword(password);
        opened.setUserInfo(new Quiet());
        opened.setConfig("StrictHostKeyChecking", "yes");
        opened.setConfig("PreferredAuthentications", "password,keyboard-interactive");
        opened.setServerAliveInterval(KEEPALIVE_MS);
        opened.connect(CONNECT_TIMEOUT_MS);
        return opened;
    }

    /* blocking, so never on the main thread */
    void connect(String host, int port, String user, String password, BrightonHostKeyStore keys, String hostId,
        int columns, int rows) throws Failure {
        try {
            session = login(host, port, user, password, keys, hostId);
            channel = (ChannelShell)session.openChannel("shell");
            channel.setPtyType("xterm-256color", columns, rows, 0, 0);
            InputStream input = channel.getInputStream();
            output = channel.getOutputStream();
            channel.connect(CONNECT_TIMEOUT_MS);
            Thread reader = new Thread(() -> read(input), "brighton-shell");
            reader.setDaemon(true);
            reader.start();
        } catch (JSchException | IOException failure) {
            close();
            String message = String.valueOf(failure.getMessage());
            throw new Failure(message, message.contains("Auth"), message.contains("HostKey has been changed"), failure);
        }
    }

    private void read(InputStream input) {
        byte[] block = new byte[READ_BLOCK];
        String reason = "Соединение закрыто";
        try {
            for (;;) {
                int count = input.read(block);
                if (count < 0) { trace.accept("shell input ended, channel closed=" + channel.isClosed() + " eof=" + channel.isEOF()
                    + " exit=" + channel.getExitStatus()); break; }
                listener.output(block, count);
            }
        } catch (IOException failure) {
            trace.accept("shell read failed: " + failure);
            reason = "Соединение прервано: " + failure.getMessage();
        }
        boolean already;
        synchronized (this) { already = closed; }
        close();
        if (!already) listener.closed(reason);
    }

    void write(byte[] data) {
        /* typing after the shell ended or before it connected is dropped, close() shuts the writer down */
        synchronized (this) { if (closed || channel == null) return; }
        try {
            writer.execute(() -> send(data));
        } catch (RejectedExecutionException ended) {
            /* close() won the race */
        }
    }

    private void send(byte[] data) {
        try {
            OutputStream stream;
            synchronized (this) { stream = closed ? null : output; }
            if (stream == null) return;
            stream.write(data);
            stream.flush();
        } catch (IOException failure) {
            trace.accept("send failed: " + failure);
            close();
        }
    }

    /* on the writer thread with the typed bytes, so the window change never races a data packet */
    void resize(int columns, int rows) {
        synchronized (this) { if (closed || channel == null) return; }
        try {
            writer.execute(() -> {
                ChannelShell current;
                synchronized (this) { current = closed ? null : channel; }
                if (current == null || !current.isConnected()) return;
                current.setPtySize(columns, rows, 0, 0);
            });
        } catch (RejectedExecutionException ended) {
            /* close() won the race */
        }
    }

    synchronized boolean open() { return !closed && channel != null && channel.isConnected(); }

    void close() {
        Channel channelToClose;
        Session sessionToClose;
        synchronized (this) {
            if (closed) return;
            closed = true;
            channelToClose = channel;
            sessionToClose = session;
        }
        if (channelToClose != null) channelToClose.disconnect();
        if (sessionToClose != null) sessionToClose.disconnect();
        writer.shutdown();
    }

    /* a first key is remembered, a known key must match */
    private static final class TrustOnFirstUse implements HostKeyRepository {
        private final BrightonHostKeyStore keys;
        private final String hostId;
        TrustOnFirstUse(BrightonHostKeyStore keys, String hostId) { this.keys = keys; this.hostId = hostId; }
        @Override public int check(String host, byte[] key) {
            synchronized (keys) {
                switch (keys.check(hostId, key)) {
                    case SAME: return OK;
                    case NEW: return keys.remember(hostId, key) ? OK : CHANGED;
                    default: return CHANGED;
                }
            }
        }
        @Override public void add(HostKey hostkey, UserInfo userInfo) {}
        @Override public void remove(String host, String type) {}
        @Override public void remove(String host, String type, byte[] key) {}
        @Override public String getKnownHostsRepositoryID() { return "brighton"; }
        @Override public HostKey[] getHostKey() { return new HostKey[0]; }
        @Override public HostKey[] getHostKey(String host, String type) { return new HostKey[0]; }
    }

    /* the password is set on the session, so nothing here may prompt */
    private static final class Quiet implements UserInfo {
        @Override public String getPassphrase() { return null; }
        @Override public String getPassword() { return null; }
        @Override public boolean promptPassword(String message) { return false; }
        @Override public boolean promptPassphrase(String message) { return false; }
        @Override public boolean promptYesNo(String message) { return false; }
        @Override public void showMessage(String message) {}
    }
}

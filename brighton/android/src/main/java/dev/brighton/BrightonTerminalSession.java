package dev.brighton;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

/* the shell belongs to the guest session, so replacing a listener does not close it */
public final class BrightonTerminalSession {
    public enum State { IDLE, CONNECTING, CONNECTED, CLOSED, FAILED }

    public interface Listener {
        /* on the main thread */
        void changed(State state, String message, boolean authentication, boolean hostKeyChanged);
        void output();
    }

    private static final int RETRIES = 5, RETRY_MS = 3000;
    private static final String HOST_ID = "brighton-ios";
    /* iOS ships root with this password; the user is asked again when the ios has another */
    private String password = "alpine";

    private final Context context;
    private final BrightonSession session;
    private final Handler main = new Handler(Looper.getMainLooper());
    final BrightonTerminalBuffer buffer;
    private BrightonShell shell;
    private Listener listener;
    private State state = State.IDLE;
    private String message = "";
    private boolean authentication, hostKeyChanged;
    private int attempts, columns = 80, rows = 24;
    private volatile long generation;

    BrightonTerminalSession(Context context, BrightonSession session) {
        this.context = context.getApplicationContext();
        this.session = session;
        buffer = new BrightonTerminalBuffer(columns, rows, this::write);
        BrightonShell.trace = line -> Log.i("BrightonShell", line);
    }

    public void attach(Listener listener) {
        this.listener = listener;
        listener.changed(state, message, authentication, hostKeyChanged);
    }

    public void detach(Listener listener) { if (this.listener == listener) this.listener = null; }

    public State state() { return state; }

    public String text() { return buffer.text(0, buffer.lineCount()); }

    /* state changes are applied at once on the main thread, so a second tap cannot start a second connection */
    private void set(State next, String text, boolean auth, boolean changed) {
        Runnable apply = () -> {
            state = next;
            message = text;
            authentication = auth;
            hostKeyChanged = changed;
            if (listener != null) listener.changed(next, text, auth, changed);
        };
        if (Looper.myLooper() == Looper.getMainLooper()) apply.run();
        else main.post(apply);
    }

    String password() { return password; }

    public void setPassword(String value) { password = value; }

    public void forgetHostKey() {
        var stored = context.getSharedPreferences("terminal", 0);
        String key = session.profiles.terminalKey();
        synchronized (stored) {
            var keys = new BrightonHostKeyStore(stored.getString(key, ""));
            keys.forget(HOST_ID);
            stored.edit().putString(key, keys.serialize()).apply();
        }
    }

    /* the screen size is the one the view has now; a connection that is up or coming up is left alone */
    public void connect(int newColumns, int newRows) {
        if (state == State.CONNECTING || state == State.CONNECTED) return;
        columns = newColumns;
        rows = newRows;
        attempts = 0;
        start();
    }

    private void start() {
        BrightonShell old = shell;
        if (old != null) old.close();
        int port = session.currentStatus().terminalPort;
        if (port == 0) {
            shell = null;
            set(State.FAILED, context.getString(R.string.brighton_ssh_device_stopped), false, false);
            return;
        }
        long mine = ++generation;
        var stored = context.getSharedPreferences("terminal", 0);
        String key = session.profiles.terminalKey();
        var keys = new BrightonHostKeyStore(stored.getString(key, ""));
        String credential = password;
        set(State.CONNECTING, context.getString(R.string.brighton_ssh_connecting), false, false);
        BrightonShell next = new BrightonShell(new BrightonShell.Listener() {
            @Override public void output(byte[] data, int length) {
                synchronized (buffer) {
                    if (mine != generation) return;
                    buffer.feed(data, 0, length);
                }
                main.post(() -> { if (mine == generation && listener != null) listener.output(); });
            }
            @Override public void closed(String reason) {
                main.post(() -> {
                    if (mine != generation) return;
                    shell = null;
                    set(State.CLOSED, reason, false, false);
                });
            }
        });
        shell = next;
        Thread thread = new Thread(() -> {
            try {
                next.connect("127.0.0.1", port, "root", credential, keys, HOST_ID, columns, rows);
                synchronized (stored) {
                    if (mine == generation) stored.edit().putString(key, keys.serialize()).apply();
                }
                main.post(() -> {
                    if (mine != generation) return;
                    attempts = 0;
                    set(State.CONNECTED, context.getString(R.string.brighton_ssh_connected), false, false);
                });
            } catch (BrightonShell.Failure failure) {
                main.post(() -> failed(next, mine, failure));
            }
        }, "brighton-terminal-connect");
        thread.setDaemon(true);
        thread.start();
    }

    private void failed(BrightonShell attempt, long mine, BrightonShell.Failure failure) {
        if (mine != generation) return;
        shell = null;
        if (failure.hostKeyChanged) {
            set(State.FAILED, context.getString(R.string.brighton_ssh_key_changed), false, true);
        } else if (failure.authentication) {
            set(State.FAILED, context.getString(R.string.brighton_ssh_bad_password), true, false);
        } else if (attempts < RETRIES) {
            /* the ios starts dropbear a little after the lock screen, a refused or reset connection is expected then */
            attempts++;
            set(State.CONNECTING, context.getString(R.string.brighton_ssh_retry, attempts, RETRIES, failure.getMessage()), false, false);
            main.postDelayed(() -> { if (mine == generation && state == State.CONNECTING) start(); }, RETRY_MS);
        } else {
            set(State.FAILED, context.getString(R.string.brighton_ssh_failed, failure.getMessage()), false, false);
        }
    }

    public void disconnect() {
        generation++;
        BrightonShell current = shell;
        shell = null;
        if (current != null) current.close();
        set(State.CLOSED, context.getString(R.string.brighton_ssh_closed), false, false);
    }

    void profileChanged() {
        disconnect();
        password = "alpine";
        buffer.clear();
        if (listener != null) listener.output();
    }

    public void write(byte[] bytes) {
        BrightonShell current = shell;
        if (current != null) current.write(bytes);
    }

    public void resize(int newColumns, int newRows) {
        columns = newColumns;
        rows = newRows;
        BrightonShell current = shell;
        if (current != null) current.resize(newColumns, newRows);
    }
}

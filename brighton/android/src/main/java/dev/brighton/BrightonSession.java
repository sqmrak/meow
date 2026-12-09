package dev.brighton;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.AssetFileDescriptor;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import java.io.FileDescriptor;
import android.view.Surface;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

public final class BrightonSession {
    public interface Listener { void changed(Status status); }
    public static final class Status {
        public final String message, log, console, deviceTitle;
        public final boolean running, hasSession, busy, ready, bootScreen;
        public final int fileMask;
        /* BrightonFirmware.STEP_* while preparing, otherwise 0; percent is -1 when unknown */
        public final int step, percent;
        /* guest instructions per second in millions over the last status interval, 0 when idle or stopped */
        public final double mips;
        /* host ports that reach the ios ssh, 0 while closed: the private one of the terminal and the one for other clients */
        public final int terminalPort, sshPort;
        Status(String message, String log, boolean running, boolean hasSession, boolean busy, int fileMask, boolean bootScreen, String console,
            int step, int percent, int terminalPort, int sshPort, String deviceTitle, double mips) {
            this.mips = mips;
            this.deviceTitle = deviceTitle;
            this.terminalPort = terminalPort;
            this.sshPort = sshPort;
            this.step = step;
            this.percent = percent;
            this.bootScreen = bootScreen;
            this.console = console;
            this.message = message;
            this.log = log;
            this.running = running;
            this.hasSession = hasSession;
            this.busy = busy;
            this.fileMask = fileMask;
            this.ready = fileMask == 7;
        }
    }
    private static final class Input {
        final int kind, id, pressed;
        final double x, y;
        Input(int kind, int id, double x, double y, int pressed) {
            this.kind = kind; this.id = id; this.x = x; this.y = y; this.pressed = pressed;
        }
    }
    private final Context context;
    private final BrightonHaptics haptics;
    private final BrightonAudio audio;
    private final BrightonThermal thermal = new BrightonThermal();
    private final long[] vibrationDurations = new long[32];
    private final int[] vibrationAmplitudes = new int[32];
    final BrightonProfiles profiles;
    private final Handler main = new Handler(Looper.getMainLooper());
    /* named for the report's per-thread cpu table, pool-N numbers depend on creation order */
    private final ScheduledExecutorService worker = Executors.newSingleThreadScheduledExecutor(task -> new Thread(task, "brighton-session"));
    private ByteBuffer frame = ByteBuffer.allocateDirect(BrightonGuest.IPOD.width * BrightonGuest.IPOD.height * 4);
    private volatile BrightonGuest guest = BrightonGuest.IPOD;
    public BrightonGuest guest() { return guest; }
    /* the device the current disk is for, null without a disk or with an unreadable device tree */
    public BrightonGuest diskGuest() {
        if (!ready()) return null;
        try { return BrightonGuest.fromTree(file(1)); }
        catch (IOException failure) { return null; }
    }
    private String deviceTitle;
    private final ArrayDeque<Input> inputs = new ArrayDeque<>();
    private final int[] buttonTaps = new int[4];
    private long buttonTapGeneration;
    private final AtomicBoolean commandPending = new AtomicBoolean();
    private final long[] snapshot = new long[4];
    private volatile Listener listener;
    private volatile Listener serviceListener;
    private volatile Surface surface;
    private volatile boolean foreground;
    private volatile Status status;
    private boolean inputOverflow, inputDispatchPending;
    private long token;
    private final BrightonLog log = new BrightonLog();
    private final BrightonJournal journal;
    private String savedJournal = "";
    private long lastJournalAttempt;
    private boolean journalWriteFailed;
    private final BrightonConsole console = new BrightonConsole(80);
    private boolean bootScreen;
    private final byte[] messages = new byte[4096];
    private boolean surfaceFailed;
    private boolean gpuActive;
    private int iosFrameRate;
    /** the ram of the ios, the largest the guest address map holds */
    private Surface frameRateSurface;
    private int hostFrameRate;
    private long lastMessages, lastStatus, lastRetired, lastRetiredTime;
    private double mips;
    private ScheduledFuture<?> pulse;
    private volatile boolean cancelPreparation;
    private volatile boolean preparing;
    private volatile int step, percent = -1;
    private volatile int orientation;
    private volatile boolean liveMotion;
    private volatile int accelerationX, accelerationY, accelerationZ;
    private final AtomicBoolean accelerationPending = new AtomicBoolean();
    private boolean accelerationFailed;
    private volatile int terminalPort, sshPort;
    /* the developer option "collect data", only while the ios runs with it on */
    private volatile BrightonDiagnostics diagnostics;
    private void event(String text) {
        BrightonDiagnostics current = diagnostics;
        if (current != null) current.event(text);
    }

    private static BrightonSession instance;
    private BrightonTerminalSession terminal;

    public static synchronized BrightonSession get(Context context) {
        if (instance == null) {
            Context application = context.getApplicationContext();
            BrightonThreadPerformance.initialize(application);
            migrate(application);
            BrightonDiagnostics.annotatePrevious(application);
            instance = new BrightonSession(application);
        }
        return instance;
    }

    /* before the session opens the disk: see BrightonLegacyNames */
    public synchronized BrightonTerminalSession terminal() {
        if (terminal == null) terminal = new BrightonTerminalSession(context, this);
        return terminal;
    }

    private static void migrate(Context context) {
        int[] folders = BrightonLegacyNames.moveFolders(context.getFilesDir());
        if (folders[1] > 0) Log.e("Brighton", folders[1] + " ios folders kept their old names, the old and the new one both exist or the move failed");
        SharedPreferences emulator = context.getSharedPreferences("emulator", 0);
        SharedPreferences.Editor stale = emulator.edit();
        boolean hadSpeed = false;
        for (String key : BrightonLegacyNames.SPEED_KEYS) if (emulator.contains(key)) { stale.remove(key); hadSpeed = true; }
        if (hadSpeed) stale.apply();
        SharedPreferences terminal = context.getSharedPreferences("terminal", 0);
        String stored = terminal.getString("host_keys", "");
        String renamed = BrightonLegacyNames.hostKeys(stored);
        if (!renamed.equals(stored)) terminal.edit().putString("host_keys", renamed).apply();
    }

    private BrightonSession(Context context) {
        this.context = context.getApplicationContext();
        haptics = new BrightonHaptics(this.context);
        audio = new BrightonAudio(worker, failure -> reportOutputFailure("Звук", failure));
        profiles = new BrightonProfiles(this.context);
        BrightonJournal store = null;
        try {
            store = new BrightonJournal(context.getFilesDir().toPath());
        } catch (IOException failure) {
            Log.e("Brighton", "could not open persistent journal", failure);
        }
        journal = store;
        String recoveryError = null;
        try { BrightonIOSFiles.recover(directory()); }
        catch (IOException failure) { recoveryError = "Не удалось восстановить диск: " + failure.getMessage(); Log.e("Brighton", recoveryError, failure); }
        String message = ready() ? context.getString(R.string.brighton_files_ready)
            : context.getString(R.string.brighton_setup_prompt);
        if (recoveryError != null) message = recoveryError;
        refreshDeviceTitle();
        log.append(message);
        status = new Status(message, log.toString(), false, false, false, inventory(), false, "", 0, -1, 0, 0, deviceTitle, 0);
    }

    public void attach(Listener listener) {
        this.listener = listener;
        listener.changed(status);
    }
    public void detach(Listener listener) {
        if (this.listener == listener) this.listener = null;
    }
    public void foreground(boolean value) {
        if (foreground != value) event(value ? "приложение на экране" : "приложение свёрнуто");
        foreground = value;
    }
    void attachService(Listener listener) { serviceListener = listener; }
    void detachService(Listener listener) { if (serviceListener == listener) serviceListener = null; }
    void serviceFailed(RuntimeException failure) {
        worker.execute(() -> publish(context.getString(R.string.brighton_service_error, failure.getMessage()), false, false));
    }
    public void requestStart() {
        try { context.startForegroundService(new Intent(context, BrightonService.class).putExtra("profile", profiles.selected())); }
        catch (RuntimeException failure) { serviceFailed(failure); }
    }
    public void requestPreparation(boolean replace) {
        requestPreparation(replace, new BrightonPreparationOptions(BrightonPreparationOptions.DEFAULT_BYTES, BrightonPreparationOptions.ALL));
    }
    public void requestPreparation(boolean replace, BrightonPreparationOptions options) {
        try { context.startForegroundService(new Intent(context, BrightonService.class).setAction(
            replace ? BrightonService.REPLACE : BrightonService.PREPARE).putExtra("disk_bytes", options.bytes).putExtra("flags", options.flags)
            .putExtra("guest", options.guest.ordinal()).putExtra("profile", profiles.selected())); }
        catch (RuntimeException failure) { serviceFailed(failure); }
    }
    public Status currentStatus() { return status; }
    public void collectDiagnostics(boolean enabled) {
        context.getSharedPreferences("emulator", 0).edit()
            .putBoolean(BrightonDiagnostics.PREFERENCE, enabled).apply();
    }
    public void buttonFeedback() {
        try { haptics.button(); }
        catch (RuntimeException failure) { reportOutputFailure("Вибрация", failure); }
    }
    private void reportOutputFailure(String output, RuntimeException failure) {
        Log.e("Brighton", output + " failed", failure);
        worker.execute(() -> publish(output + ": " + failure.getMessage(), status.running, status.busy));
    }
    void prepare(boolean replace, BrightonPreparationOptions options, String profile) {
        if (!commandPending.compareAndSet(false, true)) return;
        cancelPreparation = false;
        preparing = true;
        worker.execute(() -> {
            File work = new File(context.getFilesDir(), "preparation");
            try {
                requireProfile(profile);
                if (token != 0 || (!replace && inventory() != 0)) throw new IOException(context.getString(R.string.brighton_stop_and_replace));
                stage(BrightonFirmware.STEP_DOWNLOAD, -1);
                publish(context.getString(R.string.brighton_preparing_ios, options.guest.name, options.guest.version), false, true);
                if (context.getFilesDir().getUsableSpace() < (4L << 30)) throw new IOException(context.getString(R.string.brighton_space_required));
                BrightonIOSFiles.remove(work);
                if (!work.mkdir()) throw new IOException(context.getString(R.string.brighton_workspace_error));
                File archive = BrightonFirmware.download(new File(context.getFilesDir(), "firmware-cache"), options.guest,
                    () -> cancelPreparation, (event, percent, downloaded, speed) -> firmwareProgress(options.guest, event, percent, downloaded, speed));
                stage(BrightonFirmware.STEP_EXTRACT, -1);
                update(context.getString(R.string.brighton_extract_firmware), false, true);
                BrightonFirmware.components(archive, new File(work, "components"), options.guest, () -> cancelPreparation);
                File tools = new File(work, "ios-tools.zip");
                try (InputStream input = context.getAssets().open("ios-tools.zip")) { BrightonImport.copy(input, tools, 128L << 20); }
                BrightonFirmware.tools(tools, work, () -> cancelPreparation);
                stage(BrightonFirmware.STEP_DISK, -1);
                update(context.getString(R.string.brighton_preparing_disk, displayCapacity(options.bytes)), false, true);
                byte[] error = new byte[4096];
                int result = BrightonNative.prepareDevice(work.getAbsolutePath().getBytes(StandardCharsets.UTF_8), options.guest.ordinal(), options.bytes, options.flags,
                    java.util.TimeZone.getDefault().getID().getBytes(StandardCharsets.UTF_8),
                    java.util.TimeZone.getDefault().getOffset(System.currentTimeMillis()) / 1000, error);
                if (result != 0) throw new IOException(decode(error));
                BrightonFirmware.cancelled(() -> cancelPreparation);
                BrightonIOSFiles.commit(new File(work, "output"), directory());
                guest = options.guest;
                syncDirectory();
                publish(context.getString(R.string.brighton_ios_ready), false, true);
            } catch (IOException | RuntimeException | LinkageError failure) {
                stage(0, -1);
                Log.e("Brighton", "ios preparation failed", failure);
                publish(context.getString(R.string.brighton_setup_failed, failure.getMessage()), false, true);
            } finally {
                try { BrightonIOSFiles.remove(work); }
                catch (IOException failure) { Log.e("Brighton", "preparation cleanup failed", failure); publish(context.getString(R.string.brighton_cleanup_error, failure.getMessage()), false, true); }
                stage(0, -1);
                preparing = false;
                commandPending.set(false);
                update(status.message, false, false);
            }
        });
    }
    static final int DISK_SWAP = 1, DISK_DELETE_PREVIOUS = 2, DISK_DELETE_CURRENT = 3;
    /* size of the disk kept from before the last replacement, 0 if there is none */
    public long previousDiskBytes() { return new File(BrightonIOSFiles.previous(directory()), "disk.hfs").length(); }
    public void diskAction(int action) {
        if (!commandPending.compareAndSet(false, true)) return;
        worker.execute(() -> {
            try {
                if (token != 0) throw new IOException(context.getString(R.string.brighton_stop_and_save));
                String done;
                if (action == DISK_SWAP) { BrightonIOSFiles.swap(directory()); done = context.getString(R.string.brighton_disks_swapped); }
                else if (action == DISK_DELETE_PREVIOUS) { BrightonIOSFiles.deletePrevious(directory()); done = context.getString(R.string.brighton_previous_deleted); }
                else if (action == DISK_DELETE_CURRENT) {
                    boolean other = previousDiskBytes() > 0;
                    BrightonIOSFiles.deleteCurrent(directory());
                    done = other ? context.getString(R.string.brighton_current_deleted_restored) : context.getString(R.string.brighton_current_deleted);
                } else throw new IllegalArgumentException("disk action " + action);
                syncDirectory();
                publish(done, false, false);
            } catch (IOException | RuntimeException failure) {
                Log.e("Brighton", "disk action " + action + " failed", failure);
                publish(context.getString(R.string.brighton_disk_change_error, failure.getMessage()), false, false);
            } finally { commandPending.set(false); }
        });
    }
    static final int SSH_DEFAULT_PORT = 2222;
    /* the terminal always has its own loopback port. the user's port is opened as set in Settings and
       applies at the next start; a failure there is logged and leaves the terminal working */
    private void openForwards() {
        terminalPort = sshPort = 0;
        int[] bound = new int[1];
        byte[] error = new byte[512];
        int result = BrightonNative.forward(token, 0, 0, 22, bound, error);
        if (result == 0) terminalPort = bound[0];
        else { Log.e("Brighton", "terminal forward failed: " + result); log.append("Порт терминала: " + decode(error)); }
        android.content.SharedPreferences preferences = context.getSharedPreferences("emulator", 0);
        if (!preferences.getBoolean("ssh_enabled", true)) return;
        int port = preferences.getInt("ssh_port", SSH_DEFAULT_PORT);
        boolean lan = preferences.getBoolean("ssh_lan", false);
        error = new byte[512];
        result = BrightonNative.forward(token, lan ? 1 : 0, port, 22, bound, error);
        if (result == 0) {
            sshPort = bound[0];
            log.append("SSH: порт " + sshPort + (lan ? " во всех сетях" : " только на этом телефоне"));
        } else {
            Log.e("Brighton", "ssh forward failed: " + result);
            log.append("SSH: " + decode(error));
        }
    }

    public synchronized void surface(Surface surface) {
        if (this.surface != surface) event("поверхность экрана создана");
        this.surface = surface;
    }
    /* the ipod is turned with the phone: quarter turns counterclockwise, see BrightonRotation */
    public void orientation(int turns) {
        if (orientation != turns) event("поворот экрана: " + turns);
        orientation = BrightonRotation.turns(turns);
        worker.execute(this::applyOrientation);
    }
    /* the phone's accelerometer drives the ios, so a fixed quarter turn must not overwrite its readings */
    public void liveMotion(boolean live) { liveMotion = live; }
    /* milli-g along the phone's own axes, see BrightonRotation.iosMilliG. a reading replaces any older one still waiting */
    public void acceleration(int x, int y, int z) {
        accelerationX = x;
        accelerationY = y;
        accelerationZ = z;
        if (accelerationPending.compareAndSet(false, true)) worker.execute(this::applyAcceleration);
    }
    private void applyAcceleration() {
        accelerationPending.set(false);
        if (token == 0) return;
        int result = BrightonNative.acceleration(token, accelerationX, accelerationY, accelerationZ);
        if (result == 0) { accelerationFailed = false; return; }
        if (accelerationFailed) return;
        accelerationFailed = true;
        Log.e("Brighton", "ios acceleration failed: " + result);
        log.append("Акселерометр iOS: " + result);
    }
    private void applyOrientation() {
        if (token == 0 || liveMotion) return;
        int result = BrightonNative.orientation(token, orientation);
        if (result != 0) {
            Log.e("Brighton", "ios orientation failed: " + result);
            log.append("Поворот iOS: " + result);
        }
    }
    public long diskBytes() { return file(2).length(); }

    interface ProfileTask { void run() throws IOException; }

    boolean editProfile(ProfileTask task, java.util.function.Consumer<String> done) {
        if (!commandPending.compareAndSet(false, true)) return false;
        worker.execute(() -> {
            String error = null;
            try {
                if (token != 0) throw new IOException(context.getString(R.string.brighton_stop_and_save));
                String previous = profiles.selected();
                task.run();
                if (!previous.equals(profiles.selected())) {
                    console.clear();
                    main.post(() -> {
                        if (terminal != null) terminal.profileChanged();
                    });
                    publish(context.getString(ready() ? R.string.brighton_files_ready : R.string.brighton_setup_prompt), false, false);
                }
            } catch (IOException | RuntimeException failure) {
                Log.e("Brighton", "device profile edit failed", failure);
                error = failure.getMessage();
                if (error == null) error = context.getString(R.string.brighton_profile_write_failed);
            } finally {
                commandPending.set(false);
                String result = error;
                main.post(() -> done.accept(result));
            }
        });
        return true;
    }

    void listProfiles(java.util.function.Consumer<java.util.List<java.util.Map<String, Object>>> done) {
        worker.execute(() -> {
            var rows = profiles.rows();
            main.post(() -> done.accept(rows));
        });
    }

    private void requireProfile(String profile) throws IOException {
        if (profile != null && !profiles.selected().equals(profile))
            throw new IOException(context.getString(R.string.brighton_profile_changed));
    }
    public void resizeDisk(long bytes) {
        if (!commandPending.compareAndSet(false, true)) return;
        worker.execute(() -> {
            try {
                new BrightonPreparationOptions(bytes, 0, BrightonGuest.fromTree(file(1)));
                if (token != 0) throw new IOException(context.getString(R.string.brighton_stop_and_save));
                publish(context.getString(R.string.brighton_resizing_disk), false, true);
                byte[] error = new byte[4096];
                int result = BrightonNative.resize(directory().getAbsolutePath().getBytes(StandardCharsets.UTF_8), bytes, error);
                if (result != 0) throw new IOException(decode(error));
                syncDirectory();
                publish(context.getString(R.string.brighton_resize_done, displayCapacity(file(2).length())), false, false);
            } catch (IOException | RuntimeException | LinkageError failure) {
                Log.e("Brighton", "ios disk resize failed", failure);
                publish(context.getString(R.string.brighton_resize_failed, failure.getMessage()), false, false);
            } finally { commandPending.set(false); }
        });
    }
    interface DiskTask { String run(File disk, File cache) throws IOException; }
    File diskFile() { return file(2); }
    boolean iosRunning() { return token != 0; }
    /* runs `task` on the session worker, which owns every disk command, so nothing starts the ios or
       replaces the disk meanwhile. the ios must be stopped. a quiet task leaves no trace in the log */
    boolean diskEdit(String progress, boolean quiet, DiskTask task, java.util.function.Consumer<String> done) {
        if (!commandPending.compareAndSet(false, true)) return false;
        worker.execute(() -> {
            String error = null;
            try {
                if (token != 0) throw new IOException(context.getString(R.string.brighton_stop_and_save));
                if (quiet) update(status.message, false, true); else publish(progress, false, true);
                String result = task.run(file(2), context.getCacheDir());
                syncDirectory();
                if (quiet) update(status.message, false, false); else publish(result, false, false);
            } catch (IOException | RuntimeException | LinkageError failure) {
                Log.e("Brighton", "ios disk edit failed", failure);
                error = context.getString(R.string.brighton_disk_error, failure.getMessage());
                publish(error, false, false);
            } finally {
                commandPending.set(false);
                String resultError = error;
                if (done != null) main.post(() -> done.accept(resultError));
            }
        });
        return true;
    }
    /* whether an ipa or a deb can go into the running ios: it needs the forwarded ssh port, which is open only while it runs */
    public boolean hotInstallReady() { return token != 0 && terminalPort != 0 && status.running; }
    private final java.util.concurrent.ExecutorService hotInstaller = Executors.newSingleThreadExecutor(task -> {
        Thread thread = new Thread(task, "brighton-hot-install");
        thread.setDaemon(true);
        return thread;
    });
    private final java.util.concurrent.atomic.AtomicBoolean hotPending = new java.util.concurrent.atomic.AtomicBoolean();
    boolean readRunningApps(java.util.function.BiConsumer<java.util.List<BrightonDisk.App>, String> done) {
        if (!hotInstallReady() || !hotPending.compareAndSet(false, true)) return false;
        int port = terminalPort;
        String terminalKey = profiles.terminalKey();
        String password = terminal().password();
        hotInstaller.execute(() -> {
            java.util.List<BrightonDisk.App> apps = null;
            String error = null;
            com.jcraft.jsch.Session ssh = null;
            try {
                var terminal = context.getSharedPreferences("terminal", 0);
                BrightonHostKeyStore keys;
                synchronized (terminal) { keys = new BrightonHostKeyStore(terminal.getString(terminalKey, "")); }
                ssh = BrightonHotInstall.connect(port, keys, password);
                if (port != terminalPort || !terminalKey.equals(profiles.terminalKey()) || !hotInstallReady())
                    throw new IOException(context.getString(R.string.brighton_profile_changed));
                synchronized (terminal) { terminal.edit().putString(terminalKey, keys.serialize()).apply(); }
                apps = BrightonDisk.runningApps(BrightonHotInstall.apps(ssh));
            } catch (IOException | RuntimeException failure) {
                Log.e("Brighton", "reading running iOS apps failed", failure);
                error = failure.getMessage();
                if (error == null) error = context.getString(R.string.brighton_disk_busy);
            } finally {
                if (ssh != null) ssh.disconnect();
                hotPending.set(false);
            }
            var result = apps;
            String failure = error;
            main.post(() -> {
                if (port != terminalPort || !terminalKey.equals(profiles.terminalKey()) || !hotInstallReady())
                    done.accept(null, context.getString(R.string.brighton_profile_changed));
                else done.accept(result, failure);
            });
        });
        return true;
    }

    /* installs the picked files in the running ios over ssh, see BrightonHotInstall. each file is one step, a failed one
       is reported and the others still go in */
    public boolean hotInstall(java.util.List<android.net.Uri> uris, boolean ipa, java.util.function.Consumer<File> stagedFile,
        java.util.function.BiConsumer<String, Boolean> done) {
        int port = terminalPort;
        String terminalKey = profiles.terminalKey();
        String password = terminal().password();
        if (!hotInstallReady()) { worker.execute(() -> publish(context.getString(R.string.brighton_install_requires_running), status.running, false)); return false; }
        if (!hotPending.compareAndSet(false, true)) return false;
        worker.execute(() -> publish(context.getString(R.string.brighton_installing_running), status.running, false));
        hotInstaller.execute(() -> {
            int installed = 0;
            String failure = null;
            boolean hostKeyChanged = false;
            BrightonHostKeyStore keys;
            android.content.SharedPreferences terminal = context.getSharedPreferences("terminal", 0);
            synchronized (terminal) { keys = new BrightonHostKeyStore(terminal.getString(terminalKey, "")); }
            com.jcraft.jsch.Session ssh = null;
            try {
                ssh = BrightonHotInstall.connect(port, keys, password);
                synchronized (terminal) { terminal.edit().putString(terminalKey, keys.serialize()).apply(); }
                for (android.net.Uri uri : uris) {
                    String name = BrightonDisk.displayName(context, uri);
                    try (BrightonDisk.Job job = new BrightonDisk.Job(context.getCacheDir())) {
                        java.io.File staged = job.stage(context, uri, name, ipa ? BrightonDisk.IPA_LIMIT : BrightonDisk.FILE_LIMIT);
                        if (ipa && stagedFile != null) stagedFile.accept(staged);
                        BrightonHotInstall.install(ssh, staged, name, ipa);
                        installed++;
                        final String message = context.getString(ipa ? R.string.brighton_app_installed : R.string.brighton_package_installed, name);
                        worker.execute(() -> publish(message, status.running, false));
                    } catch (IOException one) {
                        Log.e("Brighton", "hot install failed for " + name, one);
                        failure = name + ": " + one.getMessage();
                    }
                }
            } catch (IOException | RuntimeException | LinkageError connection) {
                Log.e("Brighton", "hot install connection failed", connection);
                failure = connection.getMessage();
                hostKeyChanged = connection.getCause() instanceof com.jcraft.jsch.JSchChangedHostKeyException;
            } finally {
                if (ssh != null) ssh.disconnect();
                hotPending.set(false);
            }
            final String summary = failure == null ? context.getString(ipa ? R.string.brighton_apps_installed : R.string.brighton_packages_installed, installed)
                : installed > 0 ? context.getString(R.string.brighton_install_partial, failure, installed)
                : context.getString(R.string.brighton_install_failed, failure);
            worker.execute(() -> publish(summary, status.running, false));
            boolean changedKey = hostKeyChanged;
            String error = failure == null ? null : summary;
            if (done != null) main.post(() -> done.accept(error, changedKey));
        });
        return true;
    }
    /* the disk selects compatible helpers, dpkg installs the packages on the next boot */
    public void installCydia(Runnable done) {
        diskEdit(context.getString(R.string.brighton_preparing_cydia), false, (disk, cache) -> {
            File stage = new File(cache, "cydia-stage");
            deleteTree(stage);
            if (!stage.mkdir()) throw new IOException("Не удалось создать каталог Cydia");
            try {
                extractCydiaStage(stage);
                byte[] error = new byte[4096];
                int result = BrightonNative.cydiaInstall(disk.getAbsolutePath().getBytes(StandardCharsets.UTF_8),
                    stage.getAbsolutePath().getBytes(StandardCharsets.UTF_8), error);
                if (result != 0) throw new IOException(decode(error));
            } finally { deleteTree(stage); }
            return context.getString(R.string.brighton_cydia_on_start);
        }, done == null ? null : error -> done.run());
    }
    private void extractCydiaStage(File stage) throws IOException {
        long total = 0;
        int count = 0;
        boolean manifest = false;
        try (java.util.zip.ZipInputStream archive = new java.util.zip.ZipInputStream(context.getAssets().open("ios-tools.zip"))) {
            java.util.zip.ZipEntry entry;
            while ((entry = archive.getNextEntry()) != null) {
                String name = entry.getName();
                if (!name.startsWith("cydia/")) { archive.closeEntry(); continue; }
                String leaf = name.substring(6);
                if (entry.isDirectory() || leaf.isEmpty() || leaf.indexOf('/') >= 0 || leaf.indexOf('\\') >= 0 || leaf.indexOf('\0') >= 0
                    || leaf.equals(".") || leaf.equals("..") || ++count > 20000) throw new IOException("Неверный файл Cydia в приложении");
                try (java.io.FileOutputStream output = new java.io.FileOutputStream(new File(stage, leaf))) {
                    byte[] chunk = new byte[65536];
                    long size = 0;
                    for (int read; (read = archive.read(chunk)) != -1;) {
                        size += read;
                        total += read;
                        if (size > (32L << 20) || total > (128L << 20)) throw new IOException("Cydia в приложении слишком большая");
                        output.write(chunk, 0, read);
                    }
                    output.getFD().sync();
                }
                manifest |= leaf.equals("manifest.json");
                archive.closeEntry();
            }
        }
        if (!manifest) throw new IOException("В приложении нет файлов Cydia");
    }
    private static void deleteTree(File folder) {
        File[] children = folder.listFiles();
        if (children != null) for (File child : children) deleteTree(child);
        folder.delete();
    }
    public synchronized void clearSurface(Surface previous) {
        if (previous != null && surface == previous) { surface = null; event("поверхность экрана уничтожена"); }
    }
    private File directory() { return profiles.directory(profiles.selected()); }

    private File file(int kind) {
        return new File(directory(), kind == 0 ? "kernel.macho" : kind == 1 ? "tree.bin" : "disk.hfs");
    }
    private int inventory() {
        int mask = 0;
        for (int kind = 0; kind < 3; kind++) if (file(kind).length() > 0) mask |= 1 << kind;
        return mask;
    }
    private String displayCapacity(long bytes) {
        return bytes % (1L << 30) == 0
            ? context.getString(R.string.brighton_gibibytes, bytes >> 30)
            : context.getString(R.string.brighton_mebibytes, bytes >> 20);
    }
    private boolean ready() { return inventory() == 7; }
    private void refreshDeviceTitle() {
        deviceTitle = context.getString(R.string.brighton_not_loaded);
        guest = profiles.configuredGuest(profiles.selected());
        if (!ready()) return;
        try {
            guest = BrightonGuest.fromTree(file(1));
            deviceTitle = guest.title();
        }
        catch (IOException failure) {
            deviceTitle = context.getString(R.string.brighton_unknown_guest);
            Log.e("Brighton", "device title unavailable", failure);
        }
    }
    String journalText() {
        String current = status.log;
        if (journal == null || journal.previous.isEmpty()) return current;
        return current + "\n===== " + context.getString(R.string.brighton_previous_run) + " =====\n" + journal.previous;
    }

    private void checkpointJournal(String text, boolean transition) {
        if (journal == null || text.equals(savedJournal)) return;
        long now = System.nanoTime();
        if (!transition && now - lastJournalAttempt < TimeUnit.SECONDS.toNanos(1)) return;
        lastJournalAttempt = now;
        try {
            journal.save(text);
            savedJournal = text;
            journalWriteFailed = false;
        } catch (IOException failure) {
            if (!journalWriteFailed) Log.e("Brighton", "could not save persistent journal", failure);
            journalWriteFailed = true;
        }
    }

    private void publish(String message, boolean running, boolean busy) {
        log.append(message);
        update(message, running, busy, true);
    }
    private void firmwareProgress(BrightonGuest guest, BrightonFirmware.DownloadEvent event,
        int percent, long downloaded, double speed) {
        stage(percent < 0 ? BrightonFirmware.STEP_VERIFY : BrightonFirmware.STEP_DOWNLOAD, percent);
        String message = switch (event) {
            case VERIFY_CACHED -> context.getString(R.string.brighton_verify_cached_ipsw);
            case VERIFY_DOWNLOADED -> context.getString(R.string.brighton_verify_downloaded_ipsw);
            case RESUME -> context.getString(R.string.brighton_resume_download, guest.version);
            case START -> context.getString(R.string.brighton_download_ios, guest.version);
            case TRANSFER -> {
                long totalMiB = (guest.size + (1 << 20) - 1) >> 20;
                String size = context.getString(R.string.brighton_download_size, downloaded >> 20, totalMiB);
                yield speed > 0 ? context.getString(R.string.brighton_download_speed, size, speed) : size;
            }
        };
        update(message, false, true);
    }
    private void stage(int step, int percent) {
        this.step = step;
        this.percent = percent;
    }
    private void update(String message, boolean running, boolean busy) {
        update(message, running, busy, false);
    }
    private void update(String message, boolean running, boolean busy, boolean transition) {
        if (token == 0 && !busy && step == 0) refreshDeviceTitle();
        if (running) deviceTitle = guest.title();
        String journalText = log.toString();
        if (transition || running) checkpointJournal(journalText, transition);
        status = new Status(message, journalText, running, token != 0, busy, inventory(), running && bootScreen, console.toString(),
            step, percent, terminalPort, sshPort, deviceTitle, running ? mips : 0);
        Status value = status;
        main.post(() -> {
            // a queued idle snapshot must not stop a foreground service for a newer session
            if (status != value) return;
            Listener current = listener;
            if (current != null) current.changed(value);
            Listener service = serviceListener;
            if (service != null) service.changed(value);
        });
    }
    private static String decode(byte[] bytes) {
        int length = 0;
        while (length < bytes.length && bytes[length] != 0) length++;
        return new String(bytes, 0, length, StandardCharsets.UTF_8);
    }
    private String iosError() {
        byte[] bytes = new byte[4096];
        int result = BrightonNative.error(token, bytes);
        return result == 0 || result == -4 ? decode(bytes) : "Ошибка сессии: " + result;
    }
    private void clearInput() {
        synchronized (inputs) { inputs.clear(); inputOverflow = false; }
        buttonTapGeneration++;
        java.util.Arrays.fill(buttonTaps, 0);
    }

    private void installIPadWiFi(byte[] error) throws IOException {
        if (BrightonGuest.fromTree(file(1)) != BrightonGuest.IPAD) return;
        byte[] daemon = null, driver = null;
        try (java.util.zip.ZipInputStream archive = new java.util.zip.ZipInputStream(context.getAssets().open("ios-tools.zip"))) {
            java.util.zip.ZipEntry entry;
            while ((entry = archive.getNextEntry()) != null) {
                boolean netd = entry.getName().equals("resources/brighton_netd_ios5.bin");
                boolean wifi = entry.getName().equals("resources/brighton_wifi_ios5.dylib");
                if (netd || wifi) {
                    java.io.ByteArrayOutputStream output = new java.io.ByteArrayOutputStream();
                    byte[] chunk = new byte[8192];
                    int count;
                    while ((count = archive.read(chunk)) != -1) {
                        if (output.size() + count > 1048576) throw new IOException("Слишком большой драйвер Wi-Fi");
                        output.write(chunk, 0, count);
                    }
                    if (netd) { if (daemon != null) throw new IOException("Повтор драйвера сети"); daemon = output.toByteArray(); }
                    else { if (driver != null) throw new IOException("Повтор драйвера Wi-Fi"); driver = output.toByteArray(); }
                }
                archive.closeEntry();
                if (daemon != null && driver != null) break;
            }
        }
        if (daemon == null || driver == null) throw new IOException("В APK нет драйверов сети iPad");
        publish(context.getString(R.string.brighton_updating_wifi), false, true);
        int result = BrightonNative.wifiInstall(file(2).getAbsolutePath().getBytes(StandardCharsets.UTF_8), daemon, driver, error);
        if (result != 0) throw new IOException("Драйвер Wi-Fi: " + decode(error));
    }

    void start(String profile) {
        if (!commandPending.compareAndSet(false, true)) return;
        worker.execute(() -> {
            try {
                requireProfile(profile);
                if (token != 0) return;
                if (!ready()) throw new IOException(context.getString(R.string.brighton_all_files_required));
                clearInput();
                console.clear();
                bootScreen = false;
                publish("Загрузка native core, kernel " + file(0).length() + " B, tree " + file(1).length()
                    + " B, disk " + file(2).length() + " B", false, true);
                byte[] error = new byte[4096];
                installIPadWiFi(error);
                boolean collect = BrightonDiagnostics.enabled(context);
                int collecting = BrightonNative.setDiagnostics(collect);
                if (collecting != 0) throw new IOException("Сбор данных не включился: " + collecting);
                token = BrightonNative.create(file(0).getAbsolutePath().getBytes(StandardCharsets.UTF_8),
                    file(1).getAbsolutePath().getBytes(StandardCharsets.UTF_8),
                    file(2).getAbsolutePath().getBytes(StandardCharsets.UTF_8),
                    BrightonGuest.fromTree(file(1)).memoryMiB(), error);
                if (token == 0) throw new IOException(decode(error));
                int[] size = new int[2];
                int dimensions = BrightonNative.displaySize(token, size);
                if (dimensions != 0) { release("Не удалось прочитать размер экрана: " + dimensions); return; }
                guest = BrightonGuest.panel(size[0], size[1]);
                if (frame.capacity() != guest.width * guest.height * 4) frame = ByteBuffer.allocateDirect(guest.width * guest.height * 4);
                int result = BrightonNative.start(token);
                if (result != 0) {
                    release("Не удалось запустить устройство: " + result);
                    return;
                }
                int showing = BrightonNative.bootScreen(token);
                if (showing < 0) throw new IOException("Ошибка загрузочного экрана: " + showing);
                bootScreen = showing == 1;
                applyOrientation();
                openForwards();
                iosFrameRate = 0;
                lastMessages = lastStatus = lastRetired = lastRetiredTime = 0;
                mips = 0;
                surfaceFailed = false;
                thermal.start(context);
                if (collect) {
                    try {
                        diagnostics = new BrightonDiagnostics(context, token, file(2).length());
                        diagnostics.source("app.audio_dropped_samples", false, audio::dropped);
                        diagnostics.source("app.audio_underruns", false, audio::underruns);
                        log.append("Сбор данных: " + diagnostics.file());
                    } catch (RuntimeException | LinkageError failure) {
                        Log.e("Brighton", "data collection start failed", failure);
                        log.append("Сбор данных не начат: " + failure.getMessage());
                        diagnostics = null;
                    }
                }
                try { audio.start(token); }
                catch (RuntimeException failure) { reportOutputFailure("Звук", failure); }
                publish(context.getString(R.string.brighton_device_started), true, false);
                pulse = worker.schedule(this::tick, 0, TimeUnit.MILLISECONDS);
            } catch (IOException | RuntimeException | LinkageError failure) {
                Log.e("Brighton", "ios start failed", failure);
                String message = context.getString(R.string.brighton_start_failed, failure.getMessage());
                if (token != 0) release(message);
                else publish(message, false, false);
            } finally { commandPending.set(false); }
        });
    }

    public void stop() {
        if (preparing) { cancelPreparation = true; return; }
        worker.execute(() -> {
            clearInput();
            if (token != 0) release(context.getString(R.string.brighton_device_stopped));
        });
    }

    private void release(String message) {
        int thermalNow = thermal.status();
        thermal.stop();
        try { haptics.cancel(); }
        catch (RuntimeException failure) { Log.e("Brighton", "vibrator cleanup failed", failure); log.append("Остановка вибрации: " + failure.getMessage()); }
        try { audio.stop(); }
        catch (RuntimeException failure) { Log.e("Brighton", "audio cleanup failed", failure); log.append("Остановка звука: " + failure.getMessage()); }
        publish(context.getString(R.string.brighton_saving_disk), false, true);
        if (pulse != null) { pulse.cancel(false); pulse = null; }
        clearInput();
        try {
            {
                int released = BrightonNative.releaseDisplay();
                gpuActive = false;
                if (released != 0) {
                    Log.w("Brighton", "gpu release failed: " + released);
                    log.append("Освобождение GPU: " + released);
                }
            }
            if (diagnostics != null) diagnostics.last(thermalNow);
            int result = BrightonNative.destroy(token);
            if (result == 0) {
                token = 0;
                terminalPort = sshPort = 0;
                finishDiagnostics(message);
                publish(message, false, false);
            } else {
                String error = iosError();
                Log.e("Brighton", "ios destroy failed: " + result + ": " + error);
                publish(context.getString(R.string.brighton_save_failed, error), false, false);
            }
        } catch (RuntimeException | LinkageError failure) {
            Log.e("Brighton", "ios release failed", failure);
            publish(context.getString(R.string.brighton_stop_failed, failure.getMessage()), false, false);
        }
    }

    /* the ios is stopped and its disk saved, the report can list the apps on it */
    private void finishDiagnostics(String reason) {
        BrightonDiagnostics finished = diagnostics;
        if (finished == null) return;
        diagnostics = null;
        try {
            finished.finish(reason, file(2));
            log.append("Отчёт о работе: Загрузки/Brighton/" + finished.file().getName());
        } catch (RuntimeException | LinkageError failure) {
            Log.e("Brighton", "data collection finish failed", failure);
            log.append("Отчёт о работе не завершён: " + failure.getMessage());
        }
    }

    void tapButton(int kind) {
        worker.execute(() -> {
            if (token == 0 || !status.running) return;
            int index = kind - 3;
            if (buttonTaps[index] >= 8) {
                Log.w("Brighton", "button tap queue full: " + kind);
                return;
            }
            if (++buttonTaps[index] == 1) playButtonTap(kind, buttonTapGeneration);
        });
    }

    private void playButtonTap(int kind, long generation) {
        if (generation != buttonTapGeneration || !status.running) return;
        buttonFeedback();
        send(kind, 0, 0, 0, 1);
        // ios debounces gpio keys in guest time and can miss both edges from an immediate click
        worker.schedule(() -> {
            if (generation != buttonTapGeneration || !status.running) return;
            send(kind, 0, 0, 0, 0);
            worker.schedule(() -> {
                if (generation != buttonTapGeneration || !status.running) return;
                if (--buttonTaps[kind - 3] != 0) playButtonTap(kind, generation);
            }, 35, TimeUnit.MILLISECONDS);
        }, 80, TimeUnit.MILLISECONDS);
    }

    public void send(int kind, int id, double x, double y, int pressed) {
        if (!status.running) return;
        BrightonDiagnostics collecting = diagnostics;
        if (collecting != null) collecting.count(kind >= 3 ? "app.button_events" : "app.touch_events", 1);
        if (kind >= 3 && kind <= 6) event(new String[] {"Home", "Sleep", "громкость +", "громкость −"}[kind - 3] + (pressed != 0 ? " нажата" : " отпущена"));
        synchronized (inputs) {
            Input last = inputs.peekLast();
            if (kind == 1 && last != null && last.kind == 1 && last.id == id) inputs.removeLast();
            if (inputs.size() >= 256) inputOverflow = true;
            else inputs.addLast(new Input(kind, id, x, y, pressed));
            if (collecting != null) collecting.peak("app.input_queue_peak", inputs.size());
            if (inputDispatchPending) return;
            inputDispatchPending = true;
        }
        worker.execute(() -> {
            try { drainInputs(); }
            catch (RuntimeException | LinkageError failure) {
                Log.e("Brighton", "ios input failed", failure);
                release("Устройство остановлено: " + failure.getMessage());
            }
        });
    }

    private boolean drainInputs() {
        boolean overflow;
        Input[] pending;
        synchronized (inputs) {
            overflow = inputOverflow;
            pending = inputs.toArray(new Input[0]);
            inputs.clear();
            inputOverflow = inputDispatchPending = false;
        }
        if (token == 0 || !status.running) return false;
        if (overflow) { release("Устройство остановлено: очередь ввода переполнена"); return false; }
        for (Input input : pending) {
            int result = BrightonNative.input(token, input.kind, input.id, input.x, input.y, input.pressed);
            if (result != 0 && result != -5) throw new IllegalStateException("Ошибка ввода: " + result);
        }
        return true;
    }

    private void tick() {
        long started = System.nanoTime();
        try {
            if (token == 0 || !status.running) return;
            int rate = BrightonPerformance.frameRate(thermal.status());
            if (rate != iosFrameRate) {
                int changed = BrightonNative.frameRate(token, rate);
                if (changed != 0) throw new IllegalStateException("Частота дисплея гостя: " + changed);
                iosFrameRate = rate;
                log.append("Частота дисплея iOS: " + rate + " Гц");
                event("частота дисплея iOS: " + rate + " Гц");
            }
            if (!drainInputs()) return;
            int result = BrightonNative.snapshot(token, snapshot);
            if (result != 0) throw new IllegalStateException("Ошибка состояния: " + result);
            boolean previousBootScreen = bootScreen;
            int showing = BrightonNative.bootScreen(token);
            if (showing < 0) throw new IllegalStateException("Ошибка загрузочного экрана: " + showing);
            bootScreen = showing == 1;
            if (started - lastMessages >= (bootScreen ? 100_000_000L : 1_000_000_000L) || snapshot[0] != 0) {
                lastMessages = started;
                result = BrightonNative.messages(token, messages);
                if (result != 0) throw new IllegalStateException("Ошибка лога ядра: " + result);
                String received = decode(messages);
                if (!received.isEmpty()) {
                    Log.i("Brighton", received);
                    log.append(received);
                    console.append(received);
                    if (diagnostics != null) diagnostics.kernel(received);
                }
            }
            if (snapshot[0] != 0) {
                String[] states = {"Работает", "Остановлен", "Выключен", "Запрос перезагрузки", "Паника ядра", "Остановка ядра"};
                String reason = iosError();
                int state = (int)snapshot[0];
                release((state >= 0 && state < states.length ? states[state] : "Неизвестное состояние")
                    + (reason.isEmpty() ? "" : ": " + reason));
                return;
            }
            for (int event = 0; event < 16; event++) {
                int count = BrightonNative.vibration(token, vibrationDurations, vibrationAmplitudes);
                if (count == -1) break;
                if (count < -1) throw new IllegalStateException("Ошибка запроса вибрации: " + count);
                try { haptics.play(vibrationDurations, vibrationAmplitudes, count); }
                catch (RuntimeException failure) { reportOutputFailure("Вибрация гостя", failure); }
            }
            Surface current = surface;
            if (foreground && current != null && current.isValid()) {
                setSurfaceFrameRate(current, rate);
                result = BrightonNative.render(token, current, frame, orientation);
                if (result == -6) {
                    event("экран Android недоступен для рисования");
                    if (diagnostics != null) diagnostics.count("app.render_surface_unavailable", 1);
                    if (!surfaceFailed) Log.w("Brighton", "surface unavailable during drawing");
                    surfaceFailed = true;
                } else if (result != 0) throw new IllegalStateException("Ошибка кадра: " + result);
                else {
                    surfaceFailed = false;
                    if (!gpuActive) {
                        gpuActive = true;
                        event("GPU экрана создан");
                        String renderer = BrightonNative.renderer();
                        log.append("OpenGL ES: " + renderer);
                        Log.i("Brighton", "OpenGL ES: " + renderer);
                    }
                }
            }
            else if (gpuActive) {
                int released = BrightonNative.releaseDisplay();
                gpuActive = false;
                event("GPU экрана освобождён: приложение свёрнуто или поверхности нет");
                if (released != 0) Log.w("Brighton", "background gpu release failed: " + released);
            }
            if (started - lastStatus >= 500_000_000L || previousBootScreen != bootScreen) {
                lastStatus = started;
                if (lastRetiredTime != 0 && started > lastRetiredTime && snapshot[1] >= lastRetired)
                    mips = (snapshot[1] - lastRetired) * 1000.0 / (started - lastRetiredTime);
                lastRetired = snapshot[1];
                lastRetiredTime = started;
                update(context.getString(R.string.brighton_device_running), true, false);
            }
            if (diagnostics != null) diagnostics.sample(thermal.status());
        } catch (RuntimeException | LinkageError failure) {
            Log.e("Brighton", "ios update failed", failure);
            if (token != 0) release("Устройство остановлено: " + failure.getMessage());
            else publish(failure.getMessage(), false, false);
        } finally {
            if (diagnostics != null) diagnostics.tickTime(System.nanoTime() - started, iosFrameRate);
            if (token != 0 && status.running) pulse = worker.schedule(this::tick,
                BrightonFrameClock.delayNanos(foreground, thermal.status(), System.nanoTime() - started), TimeUnit.NANOSECONDS);
        }
    }

    private void setSurfaceFrameRate(Surface current, int rate) {
        if (frameRateSurface == current && hostFrameRate == rate) return;
        frameRateSurface = current;
        hostFrameRate = rate;
        try {
            // game content keeps Android's adaptive refresh policy and avoids a black-screen mode switch
            if (android.os.Build.VERSION.SDK_INT >= 31)
                current.setFrameRate(rate, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT, Surface.CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS);
            else if (android.os.Build.VERSION.SDK_INT >= 30)
                current.setFrameRate(rate, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT);
        } catch (RuntimeException failure) {
            Log.w("Brighton", "surface frame-rate hint unavailable", failure);
            event("Android не принял частоту поверхности: " + rate + " Гц");
        }
    }

    private void syncDirectory() throws IOException {
        try {
            FileDescriptor descriptor = Os.open(directory().getAbsolutePath(), OsConstants.O_RDONLY, 0);
            try { Os.fsync(descriptor); }
            finally { Os.close(descriptor); }
        } catch (ErrnoException failure) { throw new IOException("Не удалось сохранить каталог устройства", failure); }
    }

    public void importFile(int kind, Uri uri) {
        if (kind < 0 || kind > 3 || !commandPending.compareAndSet(false, true)) return;
        worker.execute(() -> {
            try {
                if (token != 0) throw new IOException(context.getString(R.string.brighton_stop_and_save));
                publish(context.getString(R.string.brighton_copying_file), false, true);
                if (kind == 2 && new File(directory(), "disk.hfs.nor").exists())
                    throw new IOException(context.getString(R.string.brighton_import_zip));
                long limit = kind == 0 ? 64L << 20 : kind == 1 ? 4L << 20 : BrightonPreparationOptions.MAX_BYTES;
                try (AssetFileDescriptor asset = context.getContentResolver().openAssetFileDescriptor(uri, "r")) {
                    if (asset == null) throw new IOException(context.getString(R.string.brighton_import_unavailable));
                    BrightonImport.Progress progress = new BrightonImport.Progress() {
                        private long lastUpdate;

                        @Override public void changed(long transferred, long length, int percent) {
                            long now = System.nanoTime();
                            if (lastUpdate != 0 && now - lastUpdate < TimeUnit.MILLISECONDS.toNanos(250)) return;
                            lastUpdate = now;
                            BrightonSession.this.percent = percent;
                            long copiedMiB = transferred >> 20;
                            String size = length < 0
                                ? context.getString(R.string.brighton_mebibytes, copiedMiB)
                                : context.getString(R.string.brighton_download_size, copiedMiB, ((length - 1) >> 20) + 1);
                            update(context.getString(R.string.brighton_import_progress, size), false, true);
                        }
                    };
                    try (InputStream source = BrightonImport.track(asset.createInputStream(), asset.getLength(), progress)) {
                        if (kind == 3) BrightonIOSFiles.importArchive(source, directory());
                        else BrightonImport.copy(source, file(kind), limit);
                    }
                }
                percent = -1;
                syncDirectory();
                publish(context.getString(ready() ? R.string.brighton_import_ready : R.string.brighton_import_more), false, false);
            } catch (IOException | SecurityException failure) {
                percent = -1;
                Log.e("Brighton", "ios import failed", failure);
                publish(context.getString(R.string.brighton_import_failed, failure.getMessage()), false, false);
            } finally { commandPending.set(false); }
        });
    }
}

package dev.brighton;

import android.app.Activity;
import android.content.ClipData;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Bitmap;
import android.net.Uri;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

final class BrightonToolsBridge {
    private static final int PICK_DOCUMENT = 7401;
    private static final List<String> DOCUMENTS = Arrays.asList("kernel", "tree", "disk", "archive", "ipa", "deb", "photo", "file");
    private final BrightonActivity activity;
    private final BrightonSession session;
    private final SharedPreferences preferences;
    private final EventChannel terminalEvents;
    private final Runnable changed;
    private BrightonTerminalSession.Listener terminalListener;
    private String document;
    private boolean installingFiles;
    private byte[] installIcon;
    private String installError;
    private Runnable retryInstall;

    boolean installingFiles() { return installingFiles; }
    byte[] installIcon() { return installIcon; }
    String installError() { return installError; }
    boolean installKeyChanged() { return retryInstall != null; }

    private void startInstallProgress() {
        installingFiles = true;
        installIcon = null;
        installError = null;
        retryInstall = null;
        changed.run();
    }

    private void finishInstall(String error) {
        installingFiles = false;
        installError = error;
        changed.run();
    }

    private void showInstallIcon(File file) {
        try {
            byte[] icon = BrightonIPAIcon.read(file);
            activity.runOnUiThread(() -> {
                if (!installingFiles) return;
                installIcon = icon;
                changed.run();
            });
        } catch (IOException | RuntimeException failure) {
            android.util.Log.w("Brighton", "could not read IPA icon", failure);
        }
    }

    private void hotInstall(List<Uri> uris, boolean ipa) {
        int port = session.currentStatus().terminalPort;
        String profile = session.profiles.selected();
        if (session.hotInstall(uris, ipa, this::showInstallIcon, (error, keyChanged) -> {
            if (keyChanged) retryInstall = () -> {
                if (port != session.currentStatus().terminalPort || !profile.equals(session.profiles.selected())
                        || !session.hotInstallReady())
                    throw new IllegalStateException(activity.getString(R.string.brighton_install_requires_running));
                session.terminal().forgetHostKey();
                hotInstall(uris, ipa);
            };
            finishInstall(error);
        })) startInstallProgress();
    }

    BrightonToolsBridge(BrightonActivity activity, BrightonSession session, BinaryMessenger messenger, Runnable changed) {
        this.activity = activity;
        this.session = session;
        this.changed = changed;
        preferences = activity.getSharedPreferences("emulator", 0);
        terminalEvents = new EventChannel(messenger, "dev.brighton.app/terminal");
        terminalEvents.setStreamHandler(new EventChannel.StreamHandler() {
            @Override public void onListen(Object arguments, EventChannel.EventSink sink) {
                detachTerminal();
                BrightonTerminalSession terminal = session.terminal();
                terminalListener = new BrightonTerminalSession.Listener() {
                    private final Map<String, Object> values = new HashMap<>();

                    @Override public void changed(BrightonTerminalSession.State state, String message,
                        boolean authentication, boolean hostKeyChanged) {
                        values.put("state", state.name());
                        values.put("message", message);
                        values.put("authentication", authentication);
                        values.put("hostKeyChanged", hostKeyChanged);
                        output();
                    }

                    @Override public void output() {
                        values.put("text", terminal.text());
                        sink.success(values);
                    }
                };
                terminal.attach(terminalListener);
            }

            @Override public void onCancel(Object arguments) { detachTerminal(); }
        });
    }

    private void detachTerminal() {
        if (terminalListener == null) return;
        session.terminal().detach(terminalListener);
        terminalListener = null;
    }

    void dispose() {
        detachTerminal();
        terminalEvents.setStreamHandler(null);
    }

    private Map<String, Object> settings() {
        BrightonSession.Status status = session.currentStatus();
        Map<String, Object> values = new HashMap<>();
        values.put("message", activity.visibleStatusMessage(status.message));
        values.put("busy", status.busy);
        values.put("hasSession", status.hasSession);
        values.put("running", status.running);
        values.put("files", status.fileMask);
        values.put("terminal", status.terminalPort > 0);
        values.put("diskSize", session.diskBytes());
        values.put("previousSize", session.previousDiskBytes());
        values.put("ssh_enabled", preferences.getBoolean("ssh_enabled", true));
        values.put("ssh_lan", preferences.getBoolean("ssh_lan", false));
        values.put("ssh_port", preferences.getInt("ssh_port", BrightonSession.SSH_DEFAULT_PORT));
        values.put("supportsFullscreen", activity.supportsFullscreen());
        values.put("fullscreen", preferences.getBoolean("fullscreen", false));
        values.put("light", activity.getSharedPreferences("appearance", 0).getBoolean("light", false));
        values.put("reduceMotion", activity.getSharedPreferences("appearance", 0).getBoolean("reduceMotion", false));
        values.put("deviceScale", preferences.getInt("deviceScale", 100));
        values.put("terminalFont", preferences.getInt("terminalFont", 14));
        values.put("diagnostics", preferences.getBoolean(BrightonDiagnostics.PREFERENCE, false));
        String profileId = session.profiles.selected();
        values.put("profileName", session.profiles.name(profileId));
        var stored = session.profiles.preparation(profileId);
        values.put("guest", stored.getInt("guest", 0));
        values.put("capacity", (int) (stored.getLong("disk_bytes", BrightonPreparationOptions.DEFAULT_BYTES) >> 30));
        values.put("flags", stored.getInt("flags", BrightonPreparationOptions.ALL) & BrightonPreparationOptions.ALL);
        List<Map<String, Object>> profiles = new ArrayList<>();
        for (BrightonGuest guest : BrightonGuest.values()) {
            Map<String, Object> profile = new HashMap<>();
            profile.put("label", guest.release());
            profile.put("device", guest.name);
            profile.put("build", guest.build);
            profile.put("flags", guest.supportedOptions());
            profiles.add(profile);
        }
        values.put("profiles", profiles);
        return values;
    }

    void call(MethodCall call, MethodChannel.Result result) {
        switch (call.method) {
            case "settings": result.success(settings()); return;
            case "deviceProfiles": session.listProfiles(result::success); return;
            case "createProfile":
                BrightonGuest profileGuest = BrightonGuest.at(call.<Integer>argument("guest"));
                var profileOptions = new BrightonPreparationOptions(bytes(call.<Integer>argument("capacity")),
                    BrightonPreparationOptions.ALL, profileGuest);
                editProfile(() -> session.profiles.create(call.argument("name"), profileOptions), result);
                return;
            case "selectProfile":
                editProfile(() -> session.profiles.select((String) call.arguments), result);
                return;
            case "renameProfile":
                editProfile(() -> session.profiles.rename(call.argument("id"), call.argument("name")), result);
                return;
            case "preference":
                String key = call.argument("key");
                if ("ssh_port".equals(key)) {
                    Integer port = call.argument("value");
                    if (port == null || port < 1 || port > 65535) throw new IllegalArgumentException(activity.getString(R.string.brighton_port_range));
                    preferences.edit().putInt(key, port).apply();
                } else if ("light".equals(key) || "reduceMotion".equals(key)) {
                    activity.getSharedPreferences("appearance", 0).edit().putBoolean(key, Boolean.TRUE.equals(call.argument("value"))).apply();
                } else if ("deviceScale".equals(key) || "terminalFont".equals(key)) {
                    Integer value = call.argument("value");
                    boolean scale = "deviceScale".equals(key);
                    if (value == null || value < (scale ? 60 : 10) || value > (scale ? 100 : 24))
                        throw new IllegalArgumentException(activity.getString(R.string.brighton_value_range));
                    preferences.edit().putInt(key, value).apply();
                } else if ("diagnostics".equals(key)) {
                    session.collectDiagnostics(Boolean.TRUE.equals(call.argument("value")));
                } else if (Arrays.asList("fullscreen", "ssh_enabled", "ssh_lan").contains(key)) {
                    preferences.edit().putBoolean(key, Boolean.TRUE.equals(call.argument("value"))).apply();
                } else {
                    throw new IllegalArgumentException(activity.getString(R.string.brighton_unknown_setting));
                }
                changed.run();
                break;
            case "prepareOptions":
                BrightonGuest guest = BrightonGuest.at(call.<Integer>argument("guest"));
                int flags = call.argument("flags");
                long bytes = bytes(call.arguments instanceof Map ? call.<Integer>argument("capacity") : 0);
                if (session.currentStatus().busy || session.currentStatus().hasSession)
                    throw new IllegalStateException(activity.getString(R.string.brighton_stop_ios_first));
                if (flags < 0 || (flags & ~BrightonPreparationOptions.ALL) != 0)
                    throw new IllegalArgumentException(activity.getString(R.string.brighton_invalid_addons));
                var options = new BrightonPreparationOptions(bytes, flags & guest.supportedOptions(), guest);
                var saved = session.profiles.preparation(session.profiles.selected()).edit().putInt("guest", guest.ordinal())
                    .putInt("flags", flags).putLong("disk_bytes", bytes);
                saved.remove("status_name").apply();
                session.requestPreparation(Boolean.TRUE.equals(call.argument("replace")), options);
                break;
            case "resizeDisk": session.resizeDisk(bytes((Integer) call.arguments)); break;
            case "swapDisk": session.diskAction(BrightonSession.DISK_SWAP); break;
            case "deletePrevious": session.diskAction(BrightonSession.DISK_DELETE_PREVIOUS); break;
            case "deleteDisk": session.diskAction(BrightonSession.DISK_DELETE_CURRENT); break;
            case "retryInstallWithNewKey":
                Runnable retry = retryInstall;
                if (retry != null) retry.run();
                break;
            case "document": pick((String) call.arguments); break;
            case "terminalConnect":
                if (call.arguments instanceof String) session.terminal().setPassword((String) call.arguments);
                session.terminal().connect(80, 24);
                break;
            case "terminalResize":
                List<Integer> size = call.arguments();
                if (size.size() != 2 || size.get(0) < 16 || size.get(0) > 200
                    || size.get(1) < 4 || size.get(1) > 100)
                    throw new IllegalArgumentException(activity.getString(R.string.brighton_invalid_terminal_size));
                session.terminal().resize(size.get(0), size.get(1));
                break;
            case "terminalDisconnect": session.terminal().disconnect(); break;
            case "terminalForget": session.terminal().forgetHostKey(); break;
            case "terminalWrite": session.terminal().write(((String) call.arguments).getBytes(StandardCharsets.UTF_8)); break;
            case "diskReport": diskReport(result); return;
            case "removeApp": removeApp((String) call.arguments); break;
            default: result.notImplemented(); return;
        }
        result.success(null);
    }

    private long bytes(int capacity) {
        if (capacity < 1 || capacity > 16) throw new IllegalArgumentException(activity.getString(R.string.brighton_disk_capacity_range));
        return (long) capacity << 30;
    }

    private void editProfile(BrightonSession.ProfileTask task, MethodChannel.Result result) {
        if (document != null || !session.editProfile(task, error -> {
            if (error == null) result.success(null);
            else result.error("profile", error, null);
        })) result.error("busy", activity.getString(R.string.brighton_disk_busy), null);
    }

    private void pick(String kind) {
        if (!DOCUMENTS.contains(kind) || document != null) throw new IllegalStateException(activity.getString(R.string.brighton_picker_open));
        Intent picker = new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
            .setType("photo".equals(kind) ? "image/*" : "*/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, DOCUMENTS.indexOf(kind) >= 4);
        activity.startActivityForResult(picker, PICK_DOCUMENT);
        document = kind;
    }

    void activityResult(int request, int code, Intent data) {
        if (request != PICK_DOCUMENT || document == null) return;
        String kind = document;
        document = null;
        if (code != Activity.RESULT_OK || data == null) return;
        int index = DOCUMENTS.indexOf(kind);
        if (index < 4) {
            if (data.getData() != null) session.importFile(index, data.getData());
            return;
        }
        List<Uri> uris = new ArrayList<>();
        ClipData clips = data.getClipData();
        if (clips != null) {
            for (int i = 0; i < clips.getItemCount(); i++) uris.add(clips.getItemAt(i).getUri());
        } else if (data.getData() != null) uris.add(data.getData());
        if (uris.isEmpty()) return;
        boolean installing = "ipa".equals(kind) || "deb".equals(kind);
        if (installing && session.hotInstallReady()) {
            hotInstall(uris, "ipa".equals(kind));
            return;
        }
        boolean accepted = session.diskEdit(activity.getString(R.string.brighton_copying_to_disk), false, (disk, cache) -> {
            try (BrightonDisk.Job job = new BrightonDisk.Job(cache)) {
                for (Uri uri : uris) {
                    String name = BrightonDisk.displayName(activity, uri);
                    if ("ipa".equals(kind)) {
                        File staged = job.stage(activity, uri, name, BrightonDisk.IPA_LIMIT);
                        showInstallIcon(staged);
                        job.installIpa(staged);
                    }
                    else {
                        String fallback = "photo".equals(kind) ? "photo.jpg" : "deb".equals(kind) ? "package.deb" : "file";
                        job.put("deb".equals(kind) ? "inbox" : kind,
                            job.stage(activity, uri, name, BrightonDisk.FILE_LIMIT),
                            BrightonDisk.safeName(name, fallback));
                    }
                }
                job.run(disk);
            }
            return activity.getString(R.string.brighton_files_added, uris.size());
        }, installing ? this::finishInstall : null);
        if (accepted && installing) startInstallProgress();
    }

    private void diskReport(MethodChannel.Result result) {
        if (session.currentStatus().running) {
            boolean accepted = session.readRunningApps((apps, error) -> {
                if (error != null) result.error("disk", error, null);
                else {
                    try { result.success(appRows(apps, false)); }
                    catch (IOException failure) { result.error("disk", failure.getMessage(), null); }
                }
            });
            if (!accepted) result.error("busy", activity.getString(R.string.brighton_disk_busy), null);
            return;
        }
        List<Map<String, Object>> rows = new ArrayList<>();
        boolean accepted = session.diskEdit(activity.getString(R.string.brighton_reading_disk), true, (disk, cache) -> {
            rows.addAll(appRows(BrightonDisk.load(disk, cache).apps, true));
            return "";
        }, error -> {
            if (error != null) result.error("disk", error, null);
            else result.success(rows);
        });
        if (!accepted) result.error("busy", activity.getString(R.string.brighton_disk_busy), null);
    }

    private static List<Map<String, Object>> appRows(List<BrightonDisk.App> apps, boolean canRemove) throws IOException {
        List<Map<String, Object>> rows = new ArrayList<>();
        for (BrightonDisk.App app : apps) {
            Map<String, Object> row = new HashMap<>();
            row.put("name", app.name);
            row.put("id", app.id);
            row.put("version", app.version);
            row.put("folder", app.folder);
            row.put("protected", app.isProtected);
            row.put("canRemove", canRemove);
            if (app.icon != null) row.put("icon", encodeAppIcon(app.icon));
            rows.add(row);
        }
        return rows;
    }

    static byte[] encodeAppIcon(Bitmap icon) throws IOException {
        int longest = Math.max(icon.getWidth(), icon.getHeight());
        Bitmap thumbnail = longest <= 144 ? icon : Bitmap.createScaledBitmap(icon,
            Math.max(1, Math.round(icon.getWidth() * (144f / longest))),
            Math.max(1, Math.round(icon.getHeight() * (144f / longest))), true);
        try {
            var bytes = new ByteArrayOutputStream();
            if (!thumbnail.compress(Bitmap.CompressFormat.PNG, 100, bytes)) {
                throw new IOException("Не удалось прочитать иконку приложения");
            }
            return bytes.toByteArray();
        } finally {
            if (thumbnail != icon) thumbnail.recycle();
        }
    }

    private void removeApp(String folder) {
        session.diskEdit(activity.getString(R.string.brighton_editing_disk), false, (disk, cache) -> {
            try (BrightonDisk.Job job = new BrightonDisk.Job(cache)) {
                job.removeApp(folder);
                job.run(disk);
            }
            return activity.getString(R.string.brighton_changes_saved);
        }, null);
    }
}

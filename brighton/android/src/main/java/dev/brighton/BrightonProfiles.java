package dev.brighton;

import android.content.Context;
import android.content.SharedPreferences;
import android.util.Log;
import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.regex.Pattern;

final class BrightonProfiles {
    static final String DEFAULT = "default";
    private static final String NAME = "name.";
    private static final Pattern ID = Pattern.compile("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}");
    private final Context context;
    private final SharedPreferences metadata;
    private volatile String selected;

    BrightonProfiles(Context context) {
        this.context = context;
        metadata = context.getSharedPreferences("device-profiles", 0);
        String saved = metadata.getString("selected", DEFAULT);
        selected = exists(saved) ? saved : DEFAULT;
    }

    String selected() { return selected; }

    String name(String id) { return metadata.getString(NAME + id, ""); }

    File directory(String id) {
        File parent = DEFAULT.equals(id) ? context.getFilesDir() : new File(context.getFilesDir(), "devices/" + id);
        return new File(parent, "ios");
    }

    SharedPreferences preparation(String id) {
        return context.getSharedPreferences(DEFAULT.equals(id) ? "preparation" : "preparation-" + id, 0);
    }

    String terminalKey() {
        String id = selected;
        return DEFAULT.equals(id) ? "host_keys" : "host_keys." + id;
    }

    private boolean exists(String id) {
        return DEFAULT.equals(id) || id != null && ID.matcher(id).matches() && metadata.contains(NAME + id);
    }

    private void require(String id) {
        if (!exists(id)) throw new IllegalArgumentException(context.getString(R.string.brighton_unknown_profile));
    }

    private String checkedName(String name) {
        if (name == null || name.trim().isEmpty() || name.codePointCount(0, name.length()) > 80 ||
            name.codePoints().anyMatch(Character::isISOControl)) {
            throw new IllegalArgumentException(context.getString(R.string.brighton_invalid_profile_name));
        }
        return name.trim();
    }

    private void save(SharedPreferences.Editor editor) throws IOException {
        if (!editor.commit()) throw new IOException(context.getString(R.string.brighton_profile_write_failed));
    }

    void create(String name, BrightonPreparationOptions options) throws IOException {
        String title = checkedName(name);
        String id = UUID.randomUUID().toString();
        Files.createDirectories(directory(id).getParentFile().toPath());
        save(preparation(id).edit().putInt("guest", options.guest.ordinal())
            .putLong("disk_bytes", options.bytes).putInt("flags", options.flags));
        save(metadata.edit().putString(NAME + id, title).putString("selected", id));
        selected = id;
    }

    void select(String id) throws IOException {
        require(id);
        if (selected.equals(id)) return;
        BrightonIOSFiles.recover(directory(id));
        save(metadata.edit().putString("selected", id));
        selected = id;
    }

    void rename(String id, String name) throws IOException {
        require(id);
        save(metadata.edit().putString(NAME + id, checkedName(name)));
    }

    BrightonGuest configuredGuest(String id) {
        int index = preparation(id).getInt("guest", 0);
        return index >= 0 && index < BrightonGuest.values().length ? BrightonGuest.at(index) : BrightonGuest.IPOD;
    }

    List<Map<String, Object>> rows() {
        List<String> ids = new ArrayList<>();
        for (String key : metadata.getAll().keySet()) {
            if (!key.startsWith(NAME)) continue;
            String id = key.substring(NAME.length());
            if (ID.matcher(id).matches()) ids.add(id);
        }
        ids.sort(Comparator.comparing(this::name, String.CASE_INSENSITIVE_ORDER).thenComparing(id -> id));
        ids.add(0, DEFAULT);
        List<Map<String, Object>> rows = new ArrayList<>(ids.size());
        for (String id : ids) {
            File dir = directory(id);
            long disk = new File(dir, "disk.hfs").length();
            File tree = new File(dir, "tree.bin");
            BrightonGuest guest = configuredGuest(id);
            if (tree.isFile()) {
                try { guest = BrightonGuest.fromTree(tree); }
                catch (IOException failure) { Log.w("Brighton", "device profile tree is unreadable", failure); }
            }
            Map<String, Object> row = new HashMap<>();
            row.put("id", id);
            row.put("name", name(id));
            row.put("selected", selected.equals(id));
            row.put("ready", disk > 0 && tree.length() > 0 && new File(dir, "kernel.macho").length() > 0);
            row.put("release", guest.release());
            row.put("bytes", disk > 0 ? disk : preparation(id).getLong("disk_bytes", BrightonPreparationOptions.DEFAULT_BYTES));
            rows.add(row);
        }
        return rows;
    }
}

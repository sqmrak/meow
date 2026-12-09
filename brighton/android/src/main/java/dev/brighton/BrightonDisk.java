package dev.brighton;

import android.content.Context;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.provider.OpenableColumns;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/* what the disk of the stopped ios holds and the edits that change it. the native side keeps the
   edits all-or-nothing: a job either lands in the disk whole or leaves it as it was */
final class BrightonDisk {
    private BrightonDisk() {}

    // ZIP64 is not read, an archive stops at the 32-bit offsets of a plain one
    static final long IPA_LIMIT = 0xFFFF_FFFFL, FILE_LIMIT = 1L << 30;

    static final class App {
        final String folder, name, id, version;
        final boolean isProtected;
        final Bitmap icon;
        App(String folder, String name, String id, String version, boolean isProtected, Bitmap icon) {
            this.folder = folder; this.name = name; this.id = id; this.version = version; this.isProtected = isProtected; this.icon = icon;
        }
    }

    static final class Report {
        final List<App> apps = new ArrayList<>();
        long free;
        boolean statusBarName;
        boolean statusBarNameAvailable, statusBarTextAvailable;
        String statusBarText = "";
        /* every file name of the crash reporter's folder, and the text of the newest ones */
        final List<String> crashNames = new ArrayList<>();
        final List<String[]> crashLogs = new ArrayList<>();
    }

    private static String decode(byte[] bytes) {
        int length = 0;
        while (length < bytes.length && bytes[length] != 0) length++;
        return new String(bytes, 0, length, StandardCharsets.UTF_8);
    }

    private static byte[] path(File file) { return file.getAbsolutePath().getBytes(StandardCharsets.UTF_8); }

    /* icons ios ships are crushed pngs that android cannot read, see BrightonPng */
    static Bitmap icon(byte[] png) {
        BrightonPng.Image image = BrightonPng.decode(png);
        if (image != null) return Bitmap.createBitmap(image.argb, image.width, image.height, Bitmap.Config.ARGB_8888);
        return BitmapFactory.decodeByteArray(png, 0, png.length);
    }

    static Report load(File disk, File cache) throws IOException {
        File report = new File(cache, "disk-report");
        BrightonIOSFiles.remove(report);
        if (!report.mkdirs()) throw new IOException("Не удалось создать каталог отчёта");
        try {
            byte[] error = new byte[4096];
            int result = BrightonNative.diskApps(path(disk), path(report), error);
            if (result != 0) throw new IOException(decode(error));
            JSONObject json = new JSONObject(new String(Files.readAllBytes(new File(report, "apps.json").toPath()), StandardCharsets.UTF_8));
            Report value = new Report();
            value.free = json.optLong("free");
            value.statusBarName = json.optBoolean("status_bar_name");
            value.statusBarNameAvailable = json.optBoolean("status_bar_name_available");
            value.statusBarTextAvailable = json.optBoolean("status_bar_text_available");
            value.statusBarText = json.optString("status_bar_text", "");
            JSONArray names = json.optJSONArray("crash_names");
            for (int index = 0; names != null && index < names.length(); index++) value.crashNames.add(names.getString(index));
            JSONArray logs = json.optJSONArray("crash_logs");
            for (int index = 0; logs != null && index < logs.length(); index++) {
                JSONObject log = logs.getJSONObject(index);
                value.crashLogs.add(new String[] {log.optString("name"), log.optString("bytes"), log.optString("text")});
            }
            JSONArray apps = json.getJSONArray("apps");
            for (int index = 0; index < apps.length(); index++) {
                JSONObject app = apps.getJSONObject(index);
                Bitmap icon = null;
                String file = app.optString("icon", "");
                if (file.matches("icon-[0-9]+\\.png")) {
                    byte[] bytes = Files.readAllBytes(new File(report, file).toPath());
                    icon = icon(bytes);
                }
                value.apps.add(readApp(app, icon));
            }
            return value;
        } catch (JSONException invalid) {
            throw new IOException("Список приложений повреждён", invalid);
        } finally {
            BrightonIOSFiles.remove(report);
        }
    }

    static List<App> runningApps(String json) throws IOException {
        try {
            JSONArray entries = new JSONObject(json).getJSONArray("apps");
            if (entries.length() > 2048) throw new IOException("Список приложений слишком большой");
            List<App> apps = new ArrayList<>();
            int iconPixels = 2 << 20;
            for (int index = 0; index < entries.length(); index++) {
                JSONObject entry = entries.getJSONObject(index);
                String encoded = entry.optString("icon");
                Bitmap bitmap = null;
                if (iconPixels > 0 && !encoded.isEmpty() && encoded.length() <= 700_000) {
                    bitmap = appThumbnail(java.util.Base64.getDecoder().decode(encoded));
                    if (bitmap != null) iconPixels -= bitmap.getWidth() * bitmap.getHeight();
                }
                apps.add(readApp(entry, bitmap));
            }
            return apps;
        } catch (JSONException | IllegalArgumentException invalid) {
            throw new IOException("Список приложений повреждён", invalid);
        }
    }

    private static Bitmap appThumbnail(byte[] png) {
        final int side = 144;
        Bitmap image;
        if (BrightonPng.isCrushed(png)) {
            var decoded = BrightonPng.decode(png);
            if (decoded == null) return null;
            image = Bitmap.createBitmap(decoded.argb, decoded.width, decoded.height, Bitmap.Config.ARGB_8888);
        } else {
            var options = new BitmapFactory.Options();
            options.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(png, 0, png.length, options);
            int extent = Math.max(options.outWidth, options.outHeight);
            if (extent <= 0 || extent > BrightonPng.MAX_SIDE) return null;
            options.inJustDecodeBounds = false;
            options.inSampleSize = 1;
            while (extent / (options.inSampleSize * 2) >= side) options.inSampleSize *= 2;
            image = BitmapFactory.decodeByteArray(png, 0, png.length, options);
        }
        if (image == null) return null;
        int longest = Math.max(image.getWidth(), image.getHeight());
        if (longest <= side) return image;
        Bitmap resized = Bitmap.createScaledBitmap(image,
            Math.max(1, Math.round(image.getWidth() * (float) side / longest)),
            Math.max(1, Math.round(image.getHeight() * (float) side / longest)), true);
        image.recycle();
        return resized;
    }

    private static App readApp(JSONObject app, Bitmap icon) throws JSONException {
        return new App(app.getString("folder"), app.getString("name"), app.getString("id"),
            app.optString("version"), app.optBoolean("protected"), icon);
    }

    /* a file name that the ios accepts: no path parts, no leading dot, no control characters */
    static String safeName(String name, String fallback) {
        String value = name == null ? "" : name.replaceAll("[\\\\/:\\p{Cntrl}]", "_").trim();
        while (value.startsWith(".")) value = value.substring(1);
        if (value.length() > 100) value = value.substring(value.length() - 100);
        return value.isEmpty() ? fallback : value;
    }

    static String displayName(Context context, Uri uri) {
        try (Cursor cursor = context.getContentResolver().query(uri, new String[] {OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (cursor != null && cursor.moveToFirst() && !cursor.isNull(0)) return cursor.getString(0);
        } catch (RuntimeException unavailable) {
            /* the picker may not offer a name, the last path segment is enough then */
        }
        String last = uri.getLastPathSegment();
        return last == null ? "" : last.substring(last.lastIndexOf('/') + 1);
    }

    /* a job collects edits and their staged files, which `close` removes */
    static final class Job implements AutoCloseable {
        private final JSONArray operations = new JSONArray();
        private final File staging;
        private int count;

        Job(File cache) throws IOException {
            staging = new File(cache, "disk-job");
            BrightonIOSFiles.remove(staging);
            if (!staging.mkdirs()) throw new IOException("Не удалось создать рабочий каталог");
        }

        boolean empty() { return operations.length() == 0; }

        /* copies a picked document next to the job, bounded and synced like every import */
        File stage(Context context, Uri uri, String name, long limit) throws IOException {
            File target = new File(staging, (count++) + "-" + safeName(name, "file"));
            try (InputStream source = context.getContentResolver().openInputStream(uri)) {
                BrightonImport.copy(source, target, limit);
            } catch (SecurityException denied) {
                throw new IOException("Нет доступа к файлу", denied);
            }
            return target;
        }

        private JSONObject add(String operation) throws IOException {
            try {
                JSONObject value = new JSONObject().put("operation", operation);
                operations.put(value);
                return value;
            } catch (JSONException invalid) { throw new IOException(invalid); }
        }

        Job installIpa(File file) throws IOException {
            try { add("install_ipa").put("path", file.getAbsolutePath()); } catch (JSONException invalid) { throw new IOException(invalid); }
            return this;
        }
        Job removeApp(String folder) throws IOException {
            try { add("remove_app").put("folder", folder); } catch (JSONException invalid) { throw new IOException(invalid); }
            return this;
        }
        /* kind is photo, inbox or file */
        Job put(String kind, File file, String name) throws IOException {
            try { add("put").put("kind", kind).put("path", file.getAbsolutePath()).put("name", name); }
            catch (JSONException invalid) { throw new IOException(invalid); }
            return this;
        }
        Job option(String option, boolean enabled) throws IOException {
            try { add("set_option").put("option", option).put("enabled", enabled); } catch (JSONException invalid) { throw new IOException(invalid); }
            return this;
        }
        void run(File disk) throws IOException {
            byte[] error = new byte[4096];
            byte[] job;
            try { job = new JSONObject().put("operations", operations).toString().getBytes(StandardCharsets.UTF_8); }
            catch (JSONException invalid) { throw new IOException(invalid); }
            int result = BrightonNative.diskApply(path(disk), job, error);
            if (result != 0) throw new IOException(decode(error));
        }

        @Override public void close() {
            try { BrightonIOSFiles.remove(staging); }
            catch (IOException failure) { android.util.Log.e("Brighton", "disk job cleanup failed", failure); }
        }
    }
}

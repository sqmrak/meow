package dev.brighton;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.Locale;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

final class BrightonIPAIcon {
    private static final int LIMIT = 2 << 20;
    private static final int CANDIDATES = 16;

    private BrightonIPAIcon() {}

    static byte[] read(File file) throws IOException {
        try (ZipFile zip = new ZipFile(file)) {
            var icons = new ArrayList<ZipEntry>();
            var entries = zip.entries();
            while (entries.hasMoreElements()) {
                ZipEntry entry = entries.nextElement();
                String[] path = entry.getName().split("/");
                if (path.length != 3 || !path[0].equals("Payload") || !path[1].endsWith(".app")) continue;
                String name = path[2].toLowerCase(Locale.ROOT);
                if (!name.endsWith(".png") || !(name.startsWith("icon") || name.startsWith("appicon"))
                        || entry.getSize() < 24 || entry.getSize() > LIMIT) continue;
                icons.add(entry);
                if (icons.size() == CANDIDATES) break;
            }
            icons.sort(Comparator.comparingLong(ZipEntry::getSize).reversed());
            for (ZipEntry entry : icons) {
                try (InputStream input = zip.getInputStream(entry)) {
                    byte[] data = bounded(input);
                    if (data == null) continue;
                    Bitmap bitmap = null;
                    try {
                        if (BrightonPng.isCrushed(data)) bitmap = BrightonDisk.icon(data);
                        else {
                            var bounds = new BitmapFactory.Options();
                            bounds.inJustDecodeBounds = true;
                            BitmapFactory.decodeByteArray(data, 0, data.length, bounds);
                            if (bounds.outWidth > 0 && bounds.outWidth == bounds.outHeight
                                    && bounds.outWidth <= BrightonPng.MAX_SIDE)
                                bitmap = BrightonDisk.icon(data);
                        }
                        if (bitmap != null && bitmap.getWidth() == bitmap.getHeight())
                            return BrightonToolsBridge.encodeAppIcon(bitmap);
                    } finally {
                        if (bitmap != null) bitmap.recycle();
                    }
                }
            }
        }
        return null;
    }

    private static byte[] bounded(InputStream input) throws IOException {
        var output = new ByteArrayOutputStream();
        byte[] buffer = new byte[8192];
        for (int count; (count = input.read(buffer)) != -1;) {
            if (count > LIMIT - output.size()) return null;
            output.write(buffer, 0, count);
        }
        return output.toByteArray();
    }
}

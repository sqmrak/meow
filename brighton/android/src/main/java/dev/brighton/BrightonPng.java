package dev.brighton;

import java.io.ByteArrayOutputStream;
import java.util.zip.DataFormatException;
import java.util.zip.Inflater;

/* ios stores app icons in a crushed png form: a CgBI chunk first, raw deflate data without the zlib
   wrapper, pixels as premultiplied blue-green-red-alpha. android decoders reject it, so this turns
   such a file into argb pixels. a file without the CgBI chunk is not touched, see `isCrushed` */
final class BrightonPng {
    private BrightonPng() {}

    static final int MAX_SIDE = 1024;
    private static final byte[] SIGNATURE = {(byte)0x89, 'P', 'N', 'G', 13, 10, 26, 10};

    static final class Image {
        final int width, height;
        final int[] argb;
        Image(int width, int height, int[] argb) { this.width = width; this.height = height; this.argb = argb; }
    }

    private static int be32(byte[] bytes, int offset) {
        return (bytes[offset] & 255) << 24 | (bytes[offset + 1] & 255) << 16 | (bytes[offset + 2] & 255) << 8 | (bytes[offset + 3] & 255);
    }

    static boolean isCrushed(byte[] png) {
        if (png == null || png.length < 20) return false;
        for (int index = 0; index < SIGNATURE.length; index++) if (png[index] != SIGNATURE[index]) return false;
        return png[12] == 'C' && png[13] == 'g' && png[14] == 'B' && png[15] == 'I';
    }

    /* null when the bytes are not a crushed 8-bit rgb or rgba png of a sane size */
    static Image decode(byte[] png) {
        if (!isCrushed(png)) return null;
        int width = 0, height = 0, channels = 0;
        ByteArrayOutputStream data = new ByteArrayOutputStream();
        int offset = 8;
        while (offset + 12 <= png.length) {
            int length = be32(png, offset);
            if (length < 0 || length > png.length - offset - 12) return null;
            String type = new String(png, offset + 4, 4, java.nio.charset.StandardCharsets.ISO_8859_1);
            if (type.equals("IHDR")) {
                if (length != 13) return null;
                width = be32(png, offset + 8);
                height = be32(png, offset + 12);
                int depth = png[offset + 16], color = png[offset + 17], interlace = png[offset + 20];
                if (depth != 8 || interlace != 0 || (color != 6 && color != 2)) return null;
                channels = color == 6 ? 4 : 3;
            } else if (type.equals("IDAT")) {
                data.write(png, offset + 8, length);
            } else if (type.equals("IEND")) {
                break;
            }
            offset += 12 + length;
        }
        if (width < 1 || height < 1 || width > MAX_SIDE || height > MAX_SIDE || channels == 0) return null;
        int stride = width * channels;
        byte[] raw = new byte[(stride + 1) * height];
        Inflater inflater = new Inflater(true);
        try {
            inflater.setInput(data.toByteArray());
            int done = 0;
            while (done < raw.length && !inflater.finished()) {
                int got = inflater.inflate(raw, done, raw.length - done);
                if (got == 0 && (inflater.needsInput() || inflater.needsDictionary())) break;
                done += got;
            }
            if (done != raw.length) return null;
        } catch (DataFormatException invalid) {
            return null;
        } finally {
            inflater.end();
        }
        byte[] rows = new byte[stride * height];
        for (int y = 0; y < height; y++) {
            int filter = raw[y * (stride + 1)];
            int source = y * (stride + 1) + 1, target = y * stride, above = target - stride;
            for (int x = 0; x < stride; x++) {
                int left = x >= channels ? rows[target + x - channels] & 255 : 0;
                int up = y > 0 ? rows[above + x] & 255 : 0;
                int corner = x >= channels && y > 0 ? rows[above + x - channels] & 255 : 0;
                int value = raw[source + x] & 255;
                switch (filter) {
                    case 0: break;
                    case 1: value += left; break;
                    case 2: value += up; break;
                    case 3: value += (left + up) / 2; break;
                    case 4: value += paeth(left, up, corner); break;
                    default: return null;
                }
                rows[target + x] = (byte)value;
            }
        }
        int[] argb = new int[width * height];
        for (int pixel = 0; pixel < argb.length; pixel++) {
            int base = pixel * channels;
            int blue = rows[base] & 255, green = rows[base + 1] & 255, red = rows[base + 2] & 255;
            int alpha = channels == 4 ? rows[base + 3] & 255 : 255;
            if (alpha != 255) {
                red = alpha == 0 ? 0 : Math.min(255, (red * 255 + alpha / 2) / alpha);
                green = alpha == 0 ? 0 : Math.min(255, (green * 255 + alpha / 2) / alpha);
                blue = alpha == 0 ? 0 : Math.min(255, (blue * 255 + alpha / 2) / alpha);
            }
            argb[pixel] = alpha << 24 | red << 16 | green << 8 | blue;
        }
        return new Image(width, height, argb);
    }

    private static int paeth(int left, int up, int corner) {
        int estimate = left + up - corner;
        int distanceLeft = Math.abs(estimate - left), distanceUp = Math.abs(estimate - up), distanceCorner = Math.abs(estimate - corner);
        if (distanceLeft <= distanceUp && distanceLeft <= distanceCorner) return left;
        return distanceUp <= distanceCorner ? up : corner;
    }
}

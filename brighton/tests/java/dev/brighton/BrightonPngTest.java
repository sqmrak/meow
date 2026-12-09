package dev.brighton;

import java.io.ByteArrayOutputStream;
import java.util.zip.CRC32;
import java.util.zip.Deflater;

public final class BrightonPngTest {
    private static void check(boolean condition) { if (!condition) throw new AssertionError(); }

    private static byte[] chunk(String type, byte[] payload) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        int length = payload.length;
        out.write(new byte[] {(byte)(length >> 24), (byte)(length >> 16), (byte)(length >> 8), (byte)length});
        byte[] name = type.getBytes("ISO-8859-1");
        out.write(name);
        out.write(payload);
        CRC32 crc = new CRC32();
        crc.update(name);
        crc.update(payload);
        long value = crc.getValue();
        out.write(new byte[] {(byte)(value >> 24), (byte)(value >> 16), (byte)(value >> 8), (byte)value});
        return out.toByteArray();
    }

    /* the form ios writes: raw deflate, rows with a filter byte, premultiplied bgra */
    private static byte[] crushed(int width, int height, int[] rgba, int[] filters, boolean withCgBI) throws Exception {
        ByteArrayOutputStream rows = new ByteArrayOutputStream();
        byte[] previous = new byte[width * 4];
        for (int y = 0; y < height; y++) {
            byte[] row = new byte[width * 4];
            for (int x = 0; x < width; x++) {
                int pixel = rgba[y * width + x], alpha = pixel & 255, red = pixel >>> 24, green = pixel >> 16 & 255, blue = pixel >> 8 & 255;
                row[x * 4] = (byte)(blue * alpha / 255);
                row[x * 4 + 1] = (byte)(green * alpha / 255);
                row[x * 4 + 2] = (byte)(red * alpha / 255);
                row[x * 4 + 3] = (byte)alpha;
            }
            int filter = filters[y % filters.length];
            rows.write(filter);
            for (int x = 0; x < row.length; x++) {
                int left = x >= 4 ? row[x - 4] & 255 : 0, up = y > 0 ? previous[x] & 255 : 0, corner = x >= 4 && y > 0 ? previous[x - 4] & 255 : 0;
                int predicted;
                switch (filter) {
                    case 1: predicted = left; break;
                    case 2: predicted = up; break;
                    case 3: predicted = (left + up) / 2; break;
                    case 4: {
                        int estimate = left + up - corner, dl = Math.abs(estimate - left), du = Math.abs(estimate - up), dc = Math.abs(estimate - corner);
                        predicted = dl <= du && dl <= dc ? left : du <= dc ? up : corner;
                        break;
                    }
                    default: predicted = 0;
                }
                rows.write((row[x] & 255) - predicted);
            }
            previous = row;
        }
        Deflater deflater = new Deflater(9, true);
        deflater.setInput(rows.toByteArray());
        deflater.finish();
        byte[] buffer = new byte[rows.size() + 64];
        int size = deflater.deflate(buffer);
        deflater.end();
        ByteArrayOutputStream png = new ByteArrayOutputStream();
        png.write(new byte[] {(byte)0x89, 'P', 'N', 'G', 13, 10, 26, 10});
        if (withCgBI) png.write(chunk("CgBI", new byte[] {0x50, 0, 0x20, 6}));
        png.write(chunk("IHDR", new byte[] {0, 0, (byte)(width >> 8), (byte)width, 0, 0, (byte)(height >> 8), (byte)height, 8, 6, 0, 0, 0}));
        png.write(chunk("IDAT", java.util.Arrays.copyOf(buffer, size)));
        png.write(chunk("IEND", new byte[0]));
        return png.toByteArray();
    }

    public static void main(String[] arguments) throws Exception {
        int[] rgba = new int[6 * 5];
        for (int index = 0; index < rgba.length; index++) {
            int alpha = index % 7 == 0 ? 0 : index % 5 == 0 ? 128 : 255;
            rgba[index] = (index * 37 & 255) << 24 | (index * 91 & 255) << 16 | (index * 17 & 255) << 8 | alpha;
        }
        // every png filter appears in the rows
        byte[] png = crushed(6, 5, rgba, new int[] {0, 1, 2, 3, 4}, true);
        check(BrightonPng.isCrushed(png));
        BrightonPng.Image image = BrightonPng.decode(png);
        check(image != null && image.width == 6 && image.height == 5);
        for (int index = 0; index < rgba.length; index++) {
            int alpha = rgba[index] & 255;
            int expected = alpha << 24;
            if (alpha != 0) {
                // premultiplying and undoing it loses at most one level at half alpha
                for (int shift = 0; shift < 3; shift++) {
                    int channel = rgba[index] >>> (24 - shift * 8) & 255;
                    int got = image.argb[index] >>> (16 - shift * 8) & 255;
                    check(Math.abs(got - channel) <= (alpha == 255 ? 0 : 2));
                }
                expected = alpha << 24;
            }
            check((image.argb[index] >>> 24) == (expected >>> 24));
            if (alpha == 0) check((image.argb[index] & 0xFFFFFF) == 0);
        }
        // not crushed, truncated and oversized files are refused rather than guessed
        check(!BrightonPng.isCrushed(crushed(6, 5, rgba, new int[] {0}, false)));
        check(BrightonPng.decode(crushed(6, 5, rgba, new int[] {0}, false)) == null);
        check(BrightonPng.decode(java.util.Arrays.copyOf(png, png.length / 2)) == null);
        check(BrightonPng.decode(new byte[0]) == null && BrightonPng.decode(null) == null);
        byte[] big = png.clone();
        big[32] = 0x7F;
        check(BrightonPng.decode(big) == null);
        System.out.println("png checks passed");
    }
}

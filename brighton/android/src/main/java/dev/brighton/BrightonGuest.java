package dev.brighton;

import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;

public enum BrightonGuest {
    IPOD("iPod4,1", "iPod touch 4", "6.1.6", "10B500", 640, 960,
        "https://secure-appldnld.apple.com/iOS6.1/031-3211.20140221.Placef/iPod4,1_6.1.6_10B500_Restore.ipsw",
        888894104L, "1f6096c3298c87172f431e4924a4cf3c53298e5920f4b6c817929aa32d90c5ff",
        "n81ap", "kernelcache.release.n81", "058-2543-001.dmg", "applelogo@2x.s5l8930x.img3"),
    IPAD("iPad1,1", "iPad", "5.1.1", "9B206", 768, 1024,
        "https://secure-appldnld.apple.com/iOS5.1.1/041-4292.02120427.Tkk0d/iPad1,1_5.1.1_9B206_Restore.ipsw",
        761323675L, "3ced89736d6149c92d59484648e1fffcc61debeeb88e0e528dca9b288707fa18",
        "k48ap", "kernelcache.release.k48", "038-4291-006.dmg", "applelogo.s5l8930x.img3"),
    IPOD3("iPod3,1", "iPod touch 3", "3.1.1", "7C145", 320, 480,
        "https://secure-appldnld.apple.com/iPod/SBML/osx/bundles/061-7163.20090909.NtstR/iPod3,1_3.1.1_7C145_Restore.ipsw",
        311702789L, "c94a100f5100e152679f946beea644224a5c7083d6e5aba78ed095082f6d0273",
        "n18ap", "kernelcache.release.s5l8922x", "018-6030-001.dmg", "applelogo.s5l8922x.img3");

    public final String identifier, name, version, build;
    final String url, sha256;
    public final int width, height;
    final long size;
    final String[] paths;

    BrightonGuest(String identifier, String name, String version, String build, int width, int height,
        String url, long size, String sha256, String board, String kernel, String root, String logo) {
        this.identifier = identifier; this.name = name; this.version = version; this.build = build;
        this.width = width; this.height = height; this.url = url; this.size = size; this.sha256 = sha256;
        String directory = "Firmware/all_flash/all_flash." + board + ".production/";
        paths = new String[] {kernel, directory + "DeviceTree." + board + ".img3", root, directory + logo};
    }

    static BrightonGuest at(int index) {
        if (index < 0 || index >= values().length) throw new IllegalArgumentException("Неизвестное устройство iOS");
        return values()[index];
    }

    static BrightonGuest panel(int width, int height) {
        for (BrightonGuest guest : values()) if (guest.width == width && guest.height == height) return guest;
        throw new IllegalArgumentException("Неизвестный размер экрана iOS: " + width + "x" + height);
    }

    public int supportedOptions() { return BrightonPreparationOptions.ALL; }
    public long maximumDiskBytes() { return 16L << 30; }
    int memoryMiB() { return this == IPOD3 ? 256 : 1024; }

    String release() { return (this == IPOD3 ? "iPhone OS " : "iOS ") + version; }
    String title() { return name + " · " + release(); }

    /* read the stored root model before boot, preparation preferences can describe another disk */
    static BrightonGuest fromTree(File tree) throws IOException {
        try (RandomAccessFile input = new RandomAccessFile(tree, "r")) {
            long size = input.length();
            if (size < 8 || size > (4L << 20)) throw new IOException("Неверный размер дерева устройства");
            long count = Integer.reverseBytes(input.readInt()) & 0xFFFFFFFFL;
            if (count > 1024 || count > (size - 8) / 36) throw new IOException("Неверное число свойств устройства");
            input.seek(8);
            byte[] name = new byte[32];
            String model = null;
            for (long index = 0; index < count; index++) {
                if (size - input.getFilePointer() < 36) throw new IOException("Неполное дерево устройства");
                input.readFully(name);
                long length = Integer.reverseBytes(input.readInt()) & 0x7FFFFFFFL;
                long next = input.getFilePointer() + ((length + 3) & ~3L);
                if (next > size) throw new IOException("Неполное свойство устройства");
                if (string(name).equals("model")) {
                    if (model != null || length == 0 || length > 64) throw new IOException("Неверная модель устройства");
                    byte[] value = new byte[(int)length];
                    input.readFully(value);
                    model = string(value);
                }
                input.seek(next);
            }
            for (BrightonGuest guest : values()) if (guest.identifier.equals(model)) return guest;
            throw new IOException("Неизвестная модель устройства: " + (model == null ? "не указана" : model));
        }
    }

    private static String string(byte[] bytes) {
        int length = 0;
        while (length < bytes.length && bytes[length] != 0) length++;
        return new String(bytes, 0, length, StandardCharsets.US_ASCII);
    }
}

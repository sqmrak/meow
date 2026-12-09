package dev.brighton;

import java.io.File;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

public final class BrightonGuestTest {
    private static void check(boolean value) { if (!value) throw new AssertionError(); }

    private static byte[] tree(String model) {
        byte[] value = (model + "\0").getBytes(StandardCharsets.US_ASCII);
        ByteBuffer bytes = ByteBuffer.allocate(44 + ((value.length + 3) & ~3)).order(ByteOrder.LITTLE_ENDIAN);
        bytes.putInt(1).putInt(0);
        bytes.put("model".getBytes(StandardCharsets.US_ASCII));
        bytes.position(40);
        bytes.putInt(value.length | 0x80000000).put(value);
        return bytes.array();
    }

    private static void invalidTree(Path file, byte[] bytes) throws IOException {
        Files.write(file, bytes);
        try { BrightonGuest.fromTree(file.toFile()); throw new AssertionError("accepted invalid model metadata"); }
        catch (IOException expected) { check(expected.getMessage() != null); }
    }

    public static void main(String[] args) throws IOException {
        Path root = Files.createTempDirectory("brighton-guest-test");
        try {
            check(BrightonGuest.IPOD.title().equals("iPod touch 4 · iOS 6.1.6"));
            check(BrightonGuest.IPAD.title().equals("iPad · iOS 5.1.1"));
            Path metadata = root.resolve("tree.bin");
            for (BrightonGuest guest : BrightonGuest.values()) {
                Files.write(metadata, tree(guest.identifier));
                check(BrightonGuest.fromTree(metadata.toFile()) == guest);
                check(BrightonGuest.at(guest.ordinal()) == guest);
                check(BrightonGuest.panel(guest.width, guest.height) == guest);
                check(guest.url.startsWith("https://secure-appldnld.apple.com/"));
                Path archive = root.resolve(guest.build + ".zip");
                try (ZipOutputStream zip = new ZipOutputStream(Files.newOutputStream(archive))) {
                    for (int index = 0; index < guest.paths.length; index++) {
                        zip.putNextEntry(new ZipEntry(guest.paths[index]));
                        zip.write(index + 1); zip.closeEntry();
                    }
                }
                File components = root.resolve(guest.build).toFile();
                BrightonFirmware.components(archive.toFile(), components, guest, () -> false);
                String[] names = {"kernel.img3", "tree.img3", "root-encrypted.dmg", "applelogo.img3"};
                for (int index = 0; index < names.length; index++)
                    check(Arrays.equals(Files.readAllBytes(new File(components, names[index]).toPath()), new byte[] {(byte)(index + 1)}));
                try {
                    BrightonFirmware.components(archive.toFile(), root.resolve("wrong-" + guest.build).toFile(),
                        guest == BrightonGuest.IPAD ? BrightonGuest.IPOD : BrightonGuest.IPAD, () -> false);
                    throw new AssertionError("accepted components of another model");
                } catch (IOException expected) { check(expected.getMessage() != null); }
            }
            byte[] model = tree(BrightonGuest.IPAD.identifier);
            for (int length = 0; length < model.length; length++) invalidTree(metadata, Arrays.copyOf(model, length));
            invalidTree(metadata, tree("iPad2,1"));
            invalidTree(metadata, tree(""));
            byte[] missing = model.clone();
            missing[8] = 'x';
            invalidTree(metadata, missing);
            byte[] nested = new byte[8 + model.length];
            nested[4] = 1;
            System.arraycopy(model, 0, nested, 8, model.length);
            invalidTree(metadata, nested);
            byte[] duplicate = Arrays.copyOf(model, model.length * 2 - 8);
            duplicate[0] = 2;
            System.arraycopy(model, 8, duplicate, model.length, model.length - 8);
            invalidTree(metadata, duplicate);
            byte[] oversized = model.clone();
            Arrays.fill(oversized, 40, 44, (byte)0xFF);
            invalidTree(metadata, oversized);
            byte[] excessive = model.clone();
            Arrays.fill(excessive, 0, 4, (byte)0xFF);
            invalidTree(metadata, excessive);
            invalidTree(metadata, new byte[(4 << 20) + 1]);
            for (int index : new int[] {-1, BrightonGuest.values().length, Integer.MAX_VALUE}) {
                try { BrightonGuest.at(index); throw new AssertionError(); }
                catch (IllegalArgumentException expected) { check(expected.getMessage() != null); }
            }
            // the ipad disk is a file like the ipod's, so every size the preparation offers is valid
            for (long bytes : new long[] {1L << 30, 2L << 30, 16L << 30}) check(new BrightonPreparationOptions(bytes, 1, BrightonGuest.IPAD).bytes == bytes);
            for (long bytes : new long[] {(1L << 30) - (1L << 20), (16L << 30) + (1L << 20)}) {
                try { new BrightonPreparationOptions(bytes, 0, BrightonGuest.IPAD); throw new AssertionError(); }
                catch (IllegalArgumentException expected) { check(expected.getMessage().contains("ГБ")); }
            }
            // firmware options keep retired bits readable from old preferences
            check(new BrightonPreparationOptions(1L << 30, 1, BrightonGuest.IPAD).flags == 1);
            check(new BrightonPreparationOptions(1L << 30, 1 | 32 | 64 | 128, BrightonGuest.IPAD).flags == 1);
            for (int flags = 0; flags <= BrightonPreparationOptions.ALL; flags++) check(new BrightonPreparationOptions(1L << 30, flags, BrightonGuest.IPAD).flags == flags);
        } finally { BrightonIOSFiles.remove(root.toFile()); }
        System.out.println("guest selection and firmware preparation passed");
    }
}

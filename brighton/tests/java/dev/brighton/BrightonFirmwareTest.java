package dev.brighton;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

public final class BrightonFirmwareTest {
    private static void check(boolean value) { if (!value) throw new AssertionError(); }
    private static void zip(Path file, String[] names) throws IOException {
        zip(file, names, 3);
    }
    private static void zip(Path file, String[] names, int norBytes) throws IOException {
        try (ZipOutputStream output = new ZipOutputStream(Files.newOutputStream(file))) {
            for (String name : names) {
                output.putNextEntry(new ZipEntry(name));
                output.write(name.equals("disk.hfs.nor") ? new byte[norBytes] : new byte[] {1,2,3});
                output.closeEntry();
            }
        }
    }
    private static void downloadResume(Path root) throws IOException {
        check(BrightonFirmware.validDownloadResponse(200, 6, null, 0, 6));
        check(BrightonFirmware.validDownloadResponse(206, 3, "bytes 3-5/6", 3, 6));
        check(!BrightonFirmware.validDownloadResponse(206, 3, "bytes 2-4/6", 3, 6));
        check(!BrightonFirmware.validDownloadResponse(206, 4, "bytes 3-5/6", 3, 6));
        check(!BrightonFirmware.validDownloadResponse(206, 3, "bytes 3-5/8", 3, 6));
        check(!BrightonFirmware.validDownloadResponse(206, 6, "bytes 0-5/6", 0, 6));

        File partial = root.resolve("firmware.part").toFile();
        var digest = sha256();
        try {
            BrightonFirmware.transfer(new java.io.ByteArrayInputStream(new byte[] {1, 2, 3}),
                partial, 0, 6, digest, () -> false, ignored -> {});
            throw new AssertionError("short body accepted");
        } catch (BrightonFirmware.DownloadInterrupted expected) {
            check(partial.length() == 3);
        }

        var tls = new javax.net.ssl.SSLProtocolException("bad record");
        var broken = new java.io.InputStream() {
            @Override public int read() throws IOException { throw tls; }
        };
        try {
            BrightonFirmware.transfer(broken, partial, 3, 6, digest, () -> false, ignored -> {});
            throw new AssertionError("interrupted TLS read accepted");
        } catch (BrightonFirmware.DownloadInterrupted expected) {
            check(expected.getCause() == tls);
            check(partial.length() == 3);
        }

        try {
            BrightonFirmware.transfer(new java.io.ByteArrayInputStream(new byte[] {4, 5, 6}),
                partial, 3, 6, digest, () -> true, ignored -> {});
            throw new AssertionError("cancelled resume accepted");
        } catch (java.io.InterruptedIOException expected) {
            check(partial.length() == 3);
        }

        BrightonFirmware.transfer(new java.io.ByteArrayInputStream(new byte[] {4, 5, 6}),
            partial, 3, 6, digest, () -> false, ignored -> {});
        byte[] expected = {1, 2, 3, 4, 5, 6};
        check(java.util.Arrays.equals(expected, Files.readAllBytes(partial.toPath())));
        check(java.util.Arrays.equals(sha256().digest(expected), digest.digest()));
    }

    private static java.security.MessageDigest sha256() {
        try { return java.security.MessageDigest.getInstance("SHA-256"); }
        catch (java.security.NoSuchAlgorithmException failure) { throw new AssertionError(failure); }
    }

    public static void main(String[] args) throws IOException {
        Path root = Files.createTempDirectory("brighton-firmware-test");
        try {
            downloadResume(root);
            File tools = root.resolve("tools.zip").toFile();
            zip(tools.toPath(), new String[] {"cydia/manifest.json", "resources/brighton_netd.bin", "cydia/blob-1"});
            File extracted = root.resolve("extracted").toFile(); check(extracted.mkdir());
            BrightonFirmware.tools(tools, extracted, () -> false);
            check(Files.readAllBytes(new File(extracted, "cydia/blob-1").toPath()).length == 3);
            for (String invalid : new String[] {"cydia/../escape", "cydia/..", "cydia/", "resources/./x", "/cydia/blob", "other/file", "cydia/a\\b"}) {
                zip(tools.toPath(), new String[] {invalid});
                File directory = Files.createTempDirectory(root, "invalid-").toFile();
                try { BrightonFirmware.tools(tools, directory, () -> false); throw new AssertionError(invalid); }
                catch (IOException expected) { check(expected.getMessage() != null); }
                check(directory.list().length == 0);
            }
            try { BrightonFirmware.cancelled(() -> true); throw new AssertionError(); }
            catch (java.io.InterruptedIOException expected) { check(expected.getMessage() != null); }
            try { BrightonFirmware.verify(tools, () -> false); throw new AssertionError(); }
            catch (IOException expected) { check(expected.getMessage().contains("сумма")); }
            File target = root.resolve("ios").toFile(); check(target.mkdir());
            Files.writeString(new File(target, "disk.hfs").toPath(), "precious ios state");
            File incomplete = root.resolve("incomplete").toFile(); check(incomplete.mkdir());
            try { BrightonIOSFiles.commit(incomplete, target); throw new AssertionError(); }
            catch (IOException expected) { check(Files.readString(new File(target, "disk.hfs").toPath()).equals("precious ios state")); }
            File prepared = root.resolve("prepared").toFile(); check(prepared.mkdir());
            for (String name : new String[] {"kernel.macho", "tree.bin", "disk.hfs"}) Files.writeString(new File(prepared, name).toPath(), "new data");
            BrightonIOSFiles.commit(prepared, target);
            check(Files.readString(new File(target, "disk.hfs").toPath()).equals("new data"));
            File backup = root.resolve("ios.previous").toFile();
            check(Files.readString(new File(backup, "disk.hfs").toPath()).equals("precious ios state"));
            BrightonIOSFiles.remove(target);
            BrightonIOSFiles.recover(target);
            check(Files.readString(new File(target, "disk.hfs").toPath()).equals("precious ios state"));
            File disks = root.resolve("disks").toFile(); check(disks.mkdir());
            File current = new File(disks, "ios"), spare = BrightonIOSFiles.previous(current);
            for (File dir : new File[] {current, spare}) { check(dir.mkdir()); Files.writeString(new File(dir, "disk.hfs").toPath(), dir.getName()); }
            BrightonIOSFiles.swap(current);
            check(Files.readString(new File(current, "disk.hfs").toPath()).equals("ios.previous"));
            check(Files.readString(new File(spare, "disk.hfs").toPath()).equals("ios"));
            // a swap cut after its first move and after its second move comes back as a consistent pair
            File parked = new File(disks, "ios.swap");
            Files.move(current.toPath(), parked.toPath());
            BrightonIOSFiles.recover(current);
            check(current.isDirectory() && spare.isDirectory() && !parked.exists());
            check(Files.readString(new File(current, "disk.hfs").toPath()).equals("ios.previous"));
            Files.move(current.toPath(), parked.toPath());
            Files.move(spare.toPath(), current.toPath());
            BrightonIOSFiles.recover(current);
            check(current.isDirectory() && spare.isDirectory() && !parked.exists());
            check(Files.readString(new File(current, "disk.hfs").toPath()).equals("ios"));
            BrightonIOSFiles.deletePrevious(current);
            check(current.isDirectory() && !spare.exists());
            try { BrightonIOSFiles.deletePrevious(current); throw new AssertionError(); }
            catch (IOException expected) { check(expected.getMessage() != null); }
            try { BrightonIOSFiles.swap(current); throw new AssertionError(); }
            catch (IOException expected) { check(expected.getMessage() != null); }
            check(spare.mkdir()); Files.writeString(new File(spare, "disk.hfs").toPath(), "kept");
            BrightonIOSFiles.deleteCurrent(current);
            check(Files.readString(new File(current, "disk.hfs").toPath()).equals("kept") && !spare.exists());
            // a deletion cut before the previous disk moved up: the trash goes, the previous disk comes back
            File trash = new File(disks, "ios.trash");
            check(spare.mkdir()); Files.writeString(new File(spare, "disk.hfs").toPath(), "next");
            Files.move(current.toPath(), trash.toPath());
            BrightonIOSFiles.recover(current);
            check(!trash.exists() && Files.readString(new File(current, "disk.hfs").toPath()).equals("next"));
            BrightonIOSFiles.deleteCurrent(current);
            check(!current.exists() && !spare.exists());
            try { BrightonIOSFiles.deleteCurrent(current); throw new AssertionError(); }
            catch (IOException expected) { check(expected.getMessage() != null); }
            File archiveTarget = root.resolve("archive-ios").toFile();
            zip(tools.toPath(), new String[] {"kernel.macho", "tree.bin", "disk.hfs", "disk.hfs.nor"}, 1 << 20);
            try (var source = Files.newInputStream(tools.toPath())) { BrightonIOSFiles.importArchive(source, archiveTarget); }
            check(new File(archiveTarget, "disk.hfs.nor").length() == 1 << 20);
            Files.writeString(new File(archiveTarget, "disk.hfs").toPath(), "paired disk");
            for (String invalid : new String[] {"../disk.hfs", "folder/disk.hfs", "disk.hfs/", "unknown"}) {
                zip(tools.toPath(), new String[] {"kernel.macho", "tree.bin", "disk.hfs", invalid});
                try (var source = Files.newInputStream(tools.toPath())) {
                    try { BrightonIOSFiles.importArchive(source, archiveTarget); throw new AssertionError(invalid); }
                    catch (IOException expected) { check(expected.getMessage() != null); }
                }
                check(Files.readString(new File(archiveTarget, "disk.hfs").toPath()).equals("paired disk"));
                check(new File(archiveTarget, "disk.hfs.nor").length() == 1 << 20);
            }
            for (int norBytes : new int[] {0, 1, (1 << 20) - 1, (1 << 20) + 1}) {
                zip(tools.toPath(), new String[] {"kernel.macho", "tree.bin", "disk.hfs", "disk.hfs.nor"}, norBytes);
                try (var source = Files.newInputStream(tools.toPath())) {
                    try { BrightonIOSFiles.importArchive(source, archiveTarget); throw new AssertionError(); }
                    catch (IOException expected) { check(expected.getMessage() != null); }
                }
                check(Files.readString(new File(archiveTarget, "disk.hfs").toPath()).equals("paired disk"));
            }
            zip(tools.toPath(), new String[] {"kernel.macho", "disk.hfs"});
            try (var source = Files.newInputStream(tools.toPath())) {
                try { BrightonIOSFiles.importArchive(source, archiveTarget); throw new AssertionError(); }
                catch (IOException expected) { check(expected.getMessage() != null); }
            }
            zip(tools.toPath(), new String[] {"kernel.macho", "tree.bin", "disk.hfs"});
            byte[] originalArchive = Files.readAllBytes(tools.toPath());
            byte[] duplicate = originalArchive.clone();
            byte[] treeName = "tree.bin".getBytes(java.nio.charset.StandardCharsets.US_ASCII);
            for (int offset = 0; offset <= duplicate.length - treeName.length; offset++) {
                if (java.util.Arrays.equals(duplicate, offset, offset + treeName.length, treeName, 0, treeName.length))
                    System.arraycopy("disk.hfs".getBytes(java.nio.charset.StandardCharsets.US_ASCII), 0, duplicate, offset, treeName.length);
            }
            byte[] corrupt = originalArchive.clone();
            corrupt[30 + "kernel.macho".length() + 2] ^= 0x40;
            for (byte[] invalid : new byte[][] {duplicate, corrupt, java.util.Arrays.copyOf(originalArchive, 40)}) {
                try {
                    BrightonIOSFiles.importArchive(new java.io.ByteArrayInputStream(invalid), archiveTarget);
                    throw new AssertionError("accepted damaged archive");
                } catch (IOException expected) { check(expected.getMessage() != null); }
                check(Files.readString(new File(archiveTarget, "disk.hfs").toPath()).equals("paired disk"));
            }
            try {
                BrightonIOSFiles.importArchive(new java.io.ByteArrayInputStream(originalArchive) {
                    @Override public void close() throws IOException { throw new IOException("source close failed"); }
                }, archiveTarget);
                throw new AssertionError("committed before source close");
            } catch (IOException expected) { check(expected.getMessage().contains("source close failed")); }
            check(Files.readString(new File(archiveTarget, "disk.hfs").toPath()).equals("paired disk"));
            zip(tools.toPath(), new String[] {"kernel.macho", "tree.bin", "disk.hfs"});
            BrightonIOSFiles.importArchive(Files.newInputStream(tools.toPath()), archiveTarget);
            check(!new File(archiveTarget, "disk.hfs.nor").exists());
            check(Files.readString(new File(BrightonIOSFiles.previous(archiveTarget), "disk.hfs").toPath()).equals("paired disk"));
            check(new File(BrightonIOSFiles.previous(archiveTarget), "disk.hfs.nor").length() == 1 << 20);
            BrightonIOSFiles.swap(archiveTarget);
            check(new File(archiveTarget, "disk.hfs.nor").length() == 1 << 20);
            check(Files.readString(new File(archiveTarget, "disk.hfs").toPath()).equals("paired disk"));
            if (args.length == 1) {
                File reference = new File(args[0]); BrightonFirmware.verify(reference, () -> false);
                File components = root.resolve("components").toFile();
                BrightonFirmware.components(reference, components, () -> false);
                check(components.list().length == 4);
            }
        } finally { BrightonIOSFiles.remove(root.toFile()); }
        System.out.println("firmware bounds, paths, cancellation and ios disk recovery passed");
    }
}

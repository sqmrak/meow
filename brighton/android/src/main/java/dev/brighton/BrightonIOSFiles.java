package dev.brighton;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.HashSet;
import java.util.Set;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

final class BrightonIOSFiles {
    private BrightonIOSFiles() {}
    static void remove(File file) throws IOException {
        if (!file.exists()) return;
        if (Files.isSymbolicLink(file.toPath())) throw new IOException("Ссылка в рабочем каталоге");
        if (file.isDirectory()) {
            File[] children = file.listFiles();
            if (children == null) throw new IOException("Не удалось прочитать рабочий каталог");
            for (File child : children) remove(child);
        }
        Files.delete(file.toPath());
    }
    static File previous(File target) { return new File(target.getParentFile(), "ios.previous"); }
    static void importArchive(InputStream source, File target) throws IOException {
        if (source == null) throw new IOException("Файл недоступен");
        File parent = target.getParentFile();
        if (parent == null || (!parent.isDirectory() && !parent.mkdirs())) throw new IOException("Не удалось создать каталог устройства");
        File prepared = Files.createTempDirectory(parent.toPath(), "ios-import-").toFile();
        Throwable failure = null;
        try {
            try (ZipInputStream archive = new ZipInputStream(source)) {
                Set<String> names = new HashSet<>();
                ZipEntry entry;
                while ((entry = archive.getNextEntry()) != null) {
                    String name = entry.getName();
                    long limit;
                    switch (name) {
                        case "kernel.macho": limit = 64L << 20; break;
                        case "tree.bin": limit = 4L << 20; break;
                        case "disk.hfs": limit = BrightonPreparationOptions.MAX_BYTES; break;
                        case "disk.hfs.nor": limit = 1L << 20; break;
                        default: throw new IOException("Неизвестный файл в архиве: " + name);
                    }
                    if (entry.isDirectory() || !names.add(name)) throw new IOException("Повторный файл в архиве: " + name);
                    File file = new File(prepared, name);
                    BrightonImport.copy(archive, file, limit);
                    if (name.equals("disk.hfs.nor") && file.length() != (1L << 20)) throw new IOException("NOR должен иметь размер 1 МиБ");
                    archive.closeEntry();
                }
            }
            // ipad keybag keys and its disk must change together, including after an interrupted import
            commit(prepared, target);
        } catch (IOException | RuntimeException error) {
            failure = error;
            String reason = error.getMessage();
            throw new IOException("Ошибка импорта ZIP: " + (reason == null ? "повреждённый или неполный архив" : reason), error);
        } finally {
            try { remove(prepared); }
            catch (IOException cleanup) {
                if (failure != null) failure.addSuppressed(cleanup);
                else throw cleanup;
            }
        }
    }
    private static File sibling(File target, String name) { return new File(target.getParentFile(), name); }
    /* finishes what a crash cut short: a half deleted disk goes, a half swapped pair is put back
       in one of its two consistent states */
    static void recover(File target) throws IOException {
        File backup = previous(target), parked = sibling(target, "ios.swap");
        remove(sibling(target, "ios.trash"));
        if (!target.exists()) {
            // ios.swap holds the current disk once the first move of a swap is done
            if (parked.exists()) Files.move(parked.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE);
            else if (backup.exists()) Files.move(backup.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE);
        }
        // after the second move ios.swap holds the old current disk, which becomes the backup
        if (parked.exists() && !backup.exists()) Files.move(parked.toPath(), backup.toPath(), StandardCopyOption.ATOMIC_MOVE);
    }
    /* the current and the previous disk trade places, each move atomic */
    static void swap(File target) throws IOException {
        recover(target);
        File backup = previous(target), parked = sibling(target, "ios.swap");
        if (!target.isDirectory() || !backup.isDirectory()) throw new IOException("Второго диска нет");
        Files.move(target.toPath(), parked.toPath(), StandardCopyOption.ATOMIC_MOVE);
        Files.move(backup.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE);
        Files.move(parked.toPath(), backup.toPath(), StandardCopyOption.ATOMIC_MOVE);
    }
    static void deletePrevious(File target) throws IOException {
        recover(target);
        File backup = previous(target), trash = sibling(target, "ios.trash");
        if (!backup.isDirectory()) throw new IOException("Предыдущего диска нет");
        Files.move(backup.toPath(), trash.toPath(), StandardCopyOption.ATOMIC_MOVE);
        remove(trash);
    }
    /* the previous disk, if there is one, becomes the current one, so the device always has a disk to start */
    static void deleteCurrent(File target) throws IOException {
        recover(target);
        File backup = previous(target), trash = sibling(target, "ios.trash");
        if (!target.isDirectory()) throw new IOException("Диска нет");
        Files.move(target.toPath(), trash.toPath(), StandardCopyOption.ATOMIC_MOVE);
        if (backup.isDirectory()) Files.move(backup.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE);
        remove(trash);
    }
    static void commit(File prepared, File target) throws IOException {
        for (String name : new String[] {"kernel.macho", "tree.bin", "disk.hfs"}) {
            File file = new File(prepared, name);
            if (!file.isFile() || file.length() <= 0 || Files.isSymbolicLink(file.toPath())) throw new IOException("Подготовленные файлы неполны");
        }
        File backup = previous(target);
        recover(target);
        remove(backup);
        boolean previous = target.exists();
        if (previous) Files.move(target.toPath(), backup.toPath(), StandardCopyOption.ATOMIC_MOVE);
        try { Files.move(prepared.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE); }
        catch (IOException failure) {
            if (previous) {
                try { Files.move(backup.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE); }
                catch (IOException rollback) { failure.addSuppressed(rollback); }
            }
            throw failure;
        }
        // retain the prior disk until the next explicit replacement
    }
}

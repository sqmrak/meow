package dev.brighton;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;

public final class BrightonLegacyNamesTest {
    private static void check(boolean condition, String what) {
        if (!condition) throw new AssertionError(what);
    }

    public static void main(String[] args) throws IOException {
        File directory = Files.createTempDirectory("brighton-legacy").toFile();
        for (String name : new String[] {"guest", "guest.previous", "guest.swap"}) {
            File folder = new File(directory, name);
            check(folder.mkdir(), name);
            Files.write(new File(folder, "disk.hfs").toPath(), name.getBytes());
        }
        int[] first = BrightonLegacyNames.moveFolders(directory);
        check(first[0] == 3 && first[1] == 0, "three folders move");
        check(!new File(directory, "guest").exists() && new File(directory, "ios/disk.hfs").exists(), "disk follows its folder");
        check(new String(Files.readAllBytes(new File(directory, "ios.previous/disk.hfs").toPath())).equals("guest.previous"), "previous keeps its own disk");
        check(!new File(directory, "ios.trash").exists(), "a missing folder is not created");
        int[] again = BrightonLegacyNames.moveFolders(directory);
        check(again[0] == 0 && again[1] == 0, "nothing left to move");

        /* a disk is never replaced: an old folder next to an ios one stays and is counted */
        check(new File(directory, "guest").mkdir(), "second guest");
        int[] both = BrightonLegacyNames.moveFolders(directory);
        check(both[0] == 0 && both[1] == 1 && new File(directory, "guest").exists() && new File(directory, "ios/disk.hfs").exists(), "no overwrite");

        check(BrightonLegacyNames.hostKeys("").equals(""), "empty store");
        String stored = "brighton-guest ssh-ed25519 AAAA\nother ssh-rsa BBBB\nbrighton-guest-extra ssh-rsa CCCC\n";
        String expected = "brighton-ios ssh-ed25519 AAAA\nother ssh-rsa BBBB\nbrighton-guest-extra ssh-rsa CCCC\n";
        check(BrightonLegacyNames.hostKeys(stored).equals(expected), "only the exact host id is renamed, the final newline stays");
        check(BrightonLegacyNames.hostKeys(expected).equals(expected), "renaming twice changes nothing");
        System.out.println("legacy name migration passed");
    }
}

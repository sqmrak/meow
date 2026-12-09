package dev.brighton;

import java.io.File;

/* names earlier builds stored under the word "guest": the disk folders, the ssh host id and the notification
   channel. phones that ran such a build keep their disk and trusted host key */
final class BrightonLegacyNames {
    private BrightonLegacyNames() {}

    /* the processor speed preference of earlier builds, the speed is fixed now */
    static final String[] SPEED_KEYS = {"guest_speed", "ios_speed"};
    static final String OLD_HOST = "brighton-guest", NEW_HOST = "brighton-ios";
    static final String OLD_CHANNEL = "guest";
    private static final String[] SUFFIXES = {"", ".previous", ".swap", ".trash"};

    /* moves guest, guest.previous, guest.swap and guest.trash to their ios names, each one only when its target
       is free so that no disk is ever replaced. a folder that could not move is returned in the second slot of
       the result, as a count, for the caller to report */
    static int[] moveFolders(File directory) {
        int moved = 0, stuck = 0;
        for (String suffix : SUFFIXES) {
            File old = new File(directory, "guest" + suffix), target = new File(directory, "ios" + suffix);
            if (!old.exists()) continue;
            if (!target.exists() && old.renameTo(target)) moved++;
            else stuck++;
        }
        return new int[] {moved, stuck};
    }

    /* the stored ssh host keys, one "host type base64" line each, with the old host id renamed */
    static String hostKeys(String stored) {
        String[] lines = stored.split("\n", -1);
        for (int index = 0; index < lines.length; index++)
            if (lines[index].startsWith(OLD_HOST + " ")) lines[index] = NEW_HOST + lines[index].substring(OLD_HOST.length());
        return String.join("\n", lines);
    }
}

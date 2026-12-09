package dev.brighton;

/* the names and the command line of an install in the running ios, kept apart from the ssh code so the host tests
   can check them */
final class BrightonInstallNames {
    private BrightonInstallNames() {}

    static final String CTL = "/usr/libexec/brighton_ctl";
    static final String INBOX = "/private/var/mobile/Media/Brighton/Inbox";

    /* a name that is one plain path component the ios shell reads as one word */
    static String remoteName(String requested, boolean ipa) {
        String extension = ipa ? ".ipa" : ".deb";
        String base = requested == null ? "" : requested.replaceAll("[^A-Za-z0-9._-]", "_");
        while (base.startsWith(".") || base.startsWith("-")) base = base.substring(1);
        if (base.toLowerCase(java.util.Locale.ROOT).endsWith(extension)) base = base.substring(0, base.length() - extension.length());
        if (base.length() > 80) base = base.substring(base.length() - 80);
        if (base.isEmpty()) base = ipa ? "app" : "package";
        return "hot-" + base + extension;
    }

    static String command(boolean ipa, String remote) {
        return CTL + (ipa ? " install-ipa " : " install-deb ") + INBOX + "/" + remote;
    }
}

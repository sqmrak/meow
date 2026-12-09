package dev.brighton;

public final class BrightonInstallNamesTest {
    private static void check(boolean condition) { if (!condition) throw new AssertionError(); }
    private static void equal(String actual, String expected) {
        if (!expected.equals(actual)) throw new AssertionError("expected " + expected + " but got " + actual);
    }

    public static void main(String[] arguments) {
        equal(BrightonInstallNames.remoteName("LegacyHub-1.0.0-stable.ipa", true), "hot-LegacyHub-1.0.0-stable.ipa");
        equal(BrightonInstallNames.remoteName("my app (1).IPA", true), "hot-my_app__1_.ipa");
        equal(BrightonInstallNames.remoteName("tool.deb", false), "hot-tool.deb");
        equal(BrightonInstallNames.remoteName("a.ipa", false), "hot-a.ipa.deb");
        equal(BrightonInstallNames.remoteName(null, true), "hot-app.ipa");
        equal(BrightonInstallNames.remoteName("", false), "hot-package.deb");
        equal(BrightonInstallNames.remoteName("...-.", false), "hot-package.deb");
        // nothing the ios shell reads as more than one word, a path part or an option survives
        for (String hostile : new String[] {"x; rm -rf /", "$(reboot).ipa", "`id`", "../../etc/passwd", "a b\nc", "-rf", "a'b\"c", "é.ipa"}) {
            String name = BrightonInstallNames.remoteName(hostile, true);
            check(name.matches("hot-[A-Za-z0-9._-]+\\.ipa"));
            check(!name.contains("/"));
        }
        StringBuilder long_ = new StringBuilder();
        for (int index = 0; index < 400; index++) long_.append('x');
        check(BrightonInstallNames.remoteName(long_.toString(), true).length() <= 4 + 80 + 4);
        equal(BrightonInstallNames.command(true, "hot-a.ipa"), "/usr/libexec/brighton_ctl install-ipa /private/var/mobile/Media/Brighton/Inbox/hot-a.ipa");
        equal(BrightonInstallNames.command(false, "hot-a.deb"), "/usr/libexec/brighton_ctl install-deb /private/var/mobile/Media/Brighton/Inbox/hot-a.deb");
        System.out.println("hot install names and commands passed");
    }
}

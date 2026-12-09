package dev.brighton;

import java.nio.charset.StandardCharsets;

public final class BrightonHostKeyStoreTest {
    private static int failures;

    private static void check(boolean condition, String what) {
        if (!condition) { System.err.println("check failed: " + what); failures++; }
    }

    private static byte[] key(String type, int fill) {
        byte[] name = type.getBytes(StandardCharsets.US_ASCII);
        byte[] blob = new byte[4 + name.length + 8];
        blob[3] = (byte)name.length;
        System.arraycopy(name, 0, blob, 4, name.length);
        for (int i = 4 + name.length; i < blob.length; i++) blob[i] = (byte)fill;
        return blob;
    }

    public static void main(String[] args) {
        BrightonHostKeyStore store = new BrightonHostKeyStore("");
        byte[] ed = key("ssh-ed25519", 1), ecdsa = key("ecdsa-sha2-nistp256", 2);
        check(store.check("[127.0.0.1]:1", ed) == BrightonHostKeyStore.Result.NEW, "first sight");
        check(store.remember("[127.0.0.1]:1", ed), "remember");
        check(store.check("[127.0.0.1]:1", ed) == BrightonHostKeyStore.Result.SAME, "same key");
        check(store.check("[127.0.0.1]:1", key("ssh-ed25519", 9)) == BrightonHostKeyStore.Result.CHANGED, "changed key");
        check(store.check("[127.0.0.1]:1", ecdsa) == BrightonHostKeyStore.Result.NEW, "another key type is new, not changed");
        check(store.check("[127.0.0.1]:2", ed) == BrightonHostKeyStore.Result.NEW, "another host");
        check(store.remember("[127.0.0.1]:1", ecdsa), "second type");
        BrightonHostKeyStore loaded = new BrightonHostKeyStore(store.serialize());
        check(loaded.check("[127.0.0.1]:1", ed) == BrightonHostKeyStore.Result.SAME
            && loaded.check("[127.0.0.1]:1", ecdsa) == BrightonHostKeyStore.Result.SAME, "round trip");
        loaded.forget("[127.0.0.1]:1");
        check(loaded.check("[127.0.0.1]:1", ed) == BrightonHostKeyStore.Result.NEW && loaded.serialize().isEmpty(), "forget");
        BrightonHostKeyStore damaged = new BrightonHostKeyStore("junk\nh ssh-ed25519 !!!\nh ssh-rsa " + java.util.Base64.getEncoder().encodeToString(ed) + "\n\n");
        check(damaged.serialize().isEmpty(), "damaged and mistyped lines are dropped");
        check(store.check("h", new byte[] {0, 0, 0, 99, 1}) == BrightonHostKeyStore.Result.CHANGED, "a malformed blob is never trusted");
        check(!store.remember("h", new byte[3]) && !store.remember("a b", ed) && !store.remember("a\nb", ed), "bad input is refused");
        BrightonHostKeyStore full = new BrightonHostKeyStore("");
        for (int i = 0; i < 16; i++) check(full.remember("h" + i, ed), "entry " + i);
        check(!full.remember("extra", ed) && full.remember("h3", ecdsa) == false, "the store is bounded");
        if (failures != 0) { System.err.println(failures + " host key checks failed"); System.exit(1); }
        System.out.println("host key checks passed");
    }
}

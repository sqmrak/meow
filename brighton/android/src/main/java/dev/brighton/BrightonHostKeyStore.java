package dev.brighton;

import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.Map;

/* the ios ssh host keys, trusted on first use. the key is kept per host
   and key type, so a client that offers another type is not told the key
   changed. the stored text is one "host type base64" line per key */
final class BrightonHostKeyStore {
    enum Result { SAME, NEW, CHANGED }
    private static final int KEY_LIMIT = 8192, ENTRIES = 16;

    private final Map<String, byte[]> keys = new LinkedHashMap<>();

    BrightonHostKeyStore(String stored) {
        for (String line : stored.split("\n")) {
            String[] parts = line.trim().split(" ");
            if (parts.length != 3 || keys.size() >= ENTRIES) continue;
            try {
                byte[] blob = Base64.getDecoder().decode(parts[2]);
                if (blob.length > 0 && blob.length <= KEY_LIMIT && parts[1].equals(type(blob))) keys.put(parts[0] + " " + parts[1], blob);
            } catch (IllegalArgumentException malformed) {
                /* a damaged line is dropped, the key is trusted again on first use */
            }
        }
    }

    /* the key type string at the start of an ssh public key blob, null when malformed */
    static String type(byte[] blob) {
        if (blob.length < 4) return null;
        long length = (blob[0] & 0xFFL) << 24 | (blob[1] & 0xFFL) << 16 | (blob[2] & 0xFFL) << 8 | (blob[3] & 0xFFL);
        if (length < 1 || length > 64 || length > blob.length - 4) return null;
        return new String(blob, 4, (int)length, StandardCharsets.US_ASCII);
    }

    Result check(String host, byte[] blob) {
        String type = type(blob);
        if (type == null) return Result.CHANGED;
        byte[] known = keys.get(host + " " + type);
        if (known == null) return Result.NEW;
        return java.util.Arrays.equals(known, blob) ? Result.SAME : Result.CHANGED;
    }

    /* false when the key is malformed or the store is full */
    boolean remember(String host, byte[] blob) {
        String type = type(blob);
        if (type == null || blob.length > KEY_LIMIT || host.indexOf(' ') >= 0 || host.indexOf('\n') >= 0) return false;
        String name = host + " " + type;
        if (!keys.containsKey(name) && keys.size() >= ENTRIES) return false;
        keys.put(name, blob.clone());
        return true;
    }

    void forget(String host) {
        keys.keySet().removeIf(name -> name.startsWith(host + " "));
    }

    String serialize() {
        StringBuilder out = new StringBuilder();
        for (Map.Entry<String, byte[]> entry : keys.entrySet())
            out.append(entry.getKey()).append(' ').append(Base64.getEncoder().encodeToString(entry.getValue())).append('\n');
        return out.toString();
    }
}

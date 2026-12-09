package dev.brighton;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

final class BrightonWiFiProtocol {
    static final int SIZE = 2272, MAX_NETWORKS = 32, NETWORK_SIZE = 68;
    static final int STATE = 1, SCAN = 2, ASSOCIATE = 3, POLL = 4, CANCEL = 5, POWER = 6;
    static final int OPEN = 0, WPA2 = 1, WPA3 = 2, UNSUPPORTED = 3;
    static final int DENIED = -13, FAILED = -5, TIMEOUT = -60, BUSY = -16, CANCELED = -125, NOT_SUPPORTED = -95;

    static final class Message {
        final byte[] bytes;
        final ByteBuffer buffer;
        Message(byte[] bytes) {
            if (bytes.length != SIZE) throw new IllegalArgumentException("Wi-Fi message size");
            this.bytes = bytes.clone();
            buffer = ByteBuffer.wrap(this.bytes).order(ByteOrder.LITTLE_ENDIAN);
            if (buffer.getInt(0) != 1 || operation() < STATE || operation() > POWER ||
                (flags() & ~3) != 0 || count() < 0 || count() > MAX_NETWORKS ||
                buffer.getInt(24) < 0 || buffer.getInt(24) > 64 || buffer.getInt(28) != 0)
                throw new IllegalArgumentException("Wi-Fi message header");
            for (int i = 0; i < count(); i++) {
                int base = 96 + i * NETWORK_SIZE;
                int length = buffer.getInt(base + 12);
                if (buffer.getInt(base) < OPEN || buffer.getInt(base) > UNSUPPORTED || length < 0 || length > 32)
                    throw new IllegalArgumentException("Wi-Fi network record");
                boolean terminated = false;
                for (int k = base + 48; k < base + 68; k++) if (this.bytes[k] == 0) terminated = true;
                if (!terminated) throw new IllegalArgumentException("Wi-Fi BSSID length");
            }
        }
        int operation() { return buffer.getInt(4); }
        int identity() { return buffer.getInt(8); }
        int flags() { return buffer.getInt(16); }
        int count() { return buffer.getInt(20); }
        int security() { return buffer.getInt(96); }
        String ssid() { return decode(bytes, 112, buffer.getInt(108)); }
        String password() { return decode(bytes, 32, buffer.getInt(24)); }
        void clearPassword() { Arrays.fill(bytes, 32, 96, (byte)0); buffer.putInt(24, 0); }
        byte[] result(int status) {
            clearPassword();
            buffer.putInt(12, status);
            return bytes.clone();
        }
        void network(int index, String ssid, String bssid, int security, int rssi, int frequency) {
            byte[] name = ssid.getBytes(StandardCharsets.UTF_8);
            if (index < 0 || index >= MAX_NETWORKS || name.length < 1 || name.length > 32 ||
                security < OPEN || security > UNSUPPORTED || !bssid.matches("(?i)[0-9a-f]{2}(:[0-9a-f]{2}){5}"))
                throw new IllegalArgumentException("Wi-Fi network values");
            int base = 96 + index * NETWORK_SIZE;
            Arrays.fill(bytes, base, base + NETWORK_SIZE, (byte)0);
            buffer.putInt(base, security).putInt(base + 4, rssi).putInt(base + 8, frequency).putInt(base + 12, name.length);
            System.arraycopy(name, 0, bytes, base + 16, name.length);
            byte[] mac = bssid.getBytes(StandardCharsets.US_ASCII);
            System.arraycopy(mac, 0, bytes, base + 48, mac.length);
            buffer.putInt(20, Math.max(count(), index + 1));
        }
    }
    static Message create(int operation, int identity) {
        byte[] bytes = new byte[SIZE];
        ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).putInt(0, 1).putInt(4, operation).putInt(8, identity);
        return new Message(bytes);
    }
    private static String decode(byte[] bytes, int offset, int length) {
        try {
            return StandardCharsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes, offset, length)).toString();
        } catch (CharacterCodingException failure) { throw new IllegalArgumentException("Wi-Fi UTF-8", failure); }
    }
}

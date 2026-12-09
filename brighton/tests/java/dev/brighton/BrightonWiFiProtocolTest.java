package dev.brighton;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Arrays;

public final class BrightonWiFiProtocolTest {
    private static void check(boolean result) { if (!result) throw new AssertionError(); }
    private static void invalid(byte[] bytes) {
        try { new BrightonWiFiProtocol.Message(bytes); throw new AssertionError("accepted malformed message"); }
        catch (IllegalArgumentException expected) { }
    }
    public static void main(String[] arguments) {
        BrightonWiFiProtocol.Message message = BrightonWiFiProtocol.create(BrightonWiFiProtocol.ASSOCIATE, 0x12345678);
        message.network(0, "Сеть", "12:34:56:78:9a:bc", BrightonWiFiProtocol.WPA2, -42, 2412);
        check(message.identity() == 0x12345678 && message.count() == 1 && message.ssid().equals("Сеть"));
        message.buffer.putInt(24, 64);
        Arrays.fill(message.bytes, 32, 96, (byte)'a');
        check(message.password().length() == 64);
        byte[] result = message.result(BrightonWiFiProtocol.CANCELED);
        check(ByteBuffer.wrap(result).order(ByteOrder.LITTLE_ENDIAN).getInt(12) == BrightonWiFiProtocol.CANCELED);
        check(new BrightonWiFiProtocol.Message(result).password().isEmpty());
        for (int i = 32; i < 96; i++) check(result[i] == 0);
        for (int[] field : new int[][] {{0, 2}, {4, 0}, {16, 4}, {20, 33}, {24, 65}, {28, 1}, {108, 33}, {96, 4}}) {
            byte[] malformed = result.clone();
            ByteBuffer.wrap(malformed).order(ByteOrder.LITTLE_ENDIAN).putInt(field[0], field[1]);
            invalid(malformed);
        }
        invalid(Arrays.copyOf(result, result.length - 1));
        byte[] malformed = result.clone(); Arrays.fill(malformed, 144, 164, (byte)'a'); invalid(malformed);
        byte[] badUTF8 = result.clone(); badUTF8[112] = (byte)0xff;
        try { new BrightonWiFiProtocol.Message(badUTF8).ssid(); throw new AssertionError("accepted bad utf8"); }
        catch (IllegalArgumentException expected) { }
        System.out.println("Wi-Fi protocol: bounds, UTF-8, identity and password cleanup passed");
    }
}

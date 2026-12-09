package dev.brighton;

public final class BrightonPreparationOptionsTest {
    public static void main(String[] args) {
        for (int size : BrightonPreparationOptions.SIZES) {
            BrightonPreparationOptions value = new BrightonPreparationOptions((long)size << 30, 127);
            if (!BrightonPreparationOptions.capacity(value.bytes).equals(size + " ГБ")) throw new AssertionError();
            if (value.flags != 31) throw new AssertionError("saved language removal must be ignored");
        }
        for (long bytes : new long[] {0, -1, (1L << 30) - 1, (16L << 30) + 1, Long.MAX_VALUE}) {
            try { new BrightonPreparationOptions(bytes, 0); throw new AssertionError(); }
            catch (IllegalArgumentException expected) {
                if (expected.getMessage() == null || expected.getMessage().isEmpty()) throw new AssertionError();
            }
        }
        for (int flags : new int[] {-1, 256, Integer.MAX_VALUE}) {
            try { new BrightonPreparationOptions(1L << 30, flags); throw new AssertionError(); }
            catch (IllegalArgumentException expected) {
                if (expected.getMessage() == null || expected.getMessage().isEmpty()) throw new AssertionError();
            }
        }
        if (new BrightonPreparationOptions(1L << 30, 0).flags != 0) throw new AssertionError();
        if (new BrightonPreparationOptions(1L << 30, 64).flags != 0) throw new AssertionError();
        if (new BrightonPreparationOptions(1L << 30, 255).flags != 31) throw new AssertionError();
        if (new BrightonPreparationOptions(1L << 30, 128).flags != 0) throw new AssertionError();
        if (BrightonPreparationOptions.ALL != 31) throw new AssertionError();
        if (new BrightonPreparationOptions(2L << 30, 5, BrightonGuest.IPAD).flags != 5) throw new AssertionError();
        for (BrightonGuest guest : BrightonGuest.values()) {
            for (int flags = 0; flags < 64; flags++) {
                if (new BrightonPreparationOptions(1L << 30, flags, guest).flags != (flags & BrightonPreparationOptions.ALL))
                    throw new AssertionError(guest + " dropped preparation flags " + flags);
            }
        }
        if (new BrightonPreparationOptions(2L << 30, 0, BrightonGuest.IPOD3).flags != 0) throw new AssertionError();
        if (BrightonGuest.IPOD3.memoryMiB() != 256) throw new AssertionError();
        for (BrightonGuest guest : BrightonGuest.values()) {
            if (new BrightonPreparationOptions(2L << 30, 32, guest).flags != 0)
                throw new AssertionError("saved status name must be ignored");
        }
        System.out.println("disk capacities and preparation option bounds passed");
    }
}

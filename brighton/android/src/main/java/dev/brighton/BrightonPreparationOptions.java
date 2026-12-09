package dev.brighton;

public final class BrightonPreparationOptions {
    public static final long MIN_BYTES = 1L << 30, MAX_BYTES = 16L << 30, DEFAULT_BYTES = 2L << 30;
    /* old preferences can still contain the status name, language removal and gl driver flags */
    public static final int ALL = 31;
    static final int PERMITTED = 255, RETIRED = 32 | 64 | 128, CYDIA = 1;
    static final int[] SIZES = {1, 2, 4, 8, 16};
    public final long bytes;
    public final int flags;
    public final BrightonGuest guest;
    public BrightonPreparationOptions(long bytes, int flags) {
        this(bytes, flags, BrightonGuest.IPOD);
    }
    public BrightonPreparationOptions(long bytes, int flags, BrightonGuest guest) {
        if (bytes < MIN_BYTES || bytes > MAX_BYTES || bytes % (1L << 20) != 0 || flags < 0 || (flags & ~PERMITTED) != 0)
            throw new IllegalArgumentException("Размер диска должен быть от 1 до 16 ГБ");
        if (guest == null) throw new IllegalArgumentException("Неизвестное устройство iOS");
        if (bytes > guest.maximumDiskBytes())
            throw new IllegalArgumentException("Эта прошивка поддерживает диск до " + capacity(guest.maximumDiskBytes()));
        if ((flags & ~RETIRED & ~guest.supportedOptions()) != 0)
            throw new IllegalArgumentException("Эта прошивка не поддерживает выбранные дополнения");
        this.bytes = bytes; this.flags = flags & ~RETIRED; this.guest = guest;
    }
    static String capacity(long bytes) {
        return bytes % MIN_BYTES == 0 ? (bytes / MIN_BYTES) + " ГБ" : (bytes / (1L << 20)) + " МБ";
    }
}

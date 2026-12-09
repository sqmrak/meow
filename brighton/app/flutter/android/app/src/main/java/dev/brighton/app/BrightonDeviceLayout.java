package dev.brighton.app;

import dev.brighton.BrightonGuest;

/* the front of an ipod touch 4 in millimetres, scaled into the space the
   activity gives it. the screen keeps the panel's 2:3, so ios touches map
   to whole ios pixels */
public final class BrightonDeviceLayout {
    static final double BODY_WIDTH = 58.9, BODY_HEIGHT = 111.0, CORNER = 8.6;
    static final double SCREEN_WIDTH = 49.4, SCREEN_HEIGHT = 74.1, SCREEN_TOP = 18.4;
    static final double HOME_DIAMETER = 10.6;
    /* the sleep button stands proud of the top edge, right of centre */
    static final double SLEEP_LEFT = 37.0, SLEEP_WIDTH = 10.0, SLEEP_HEIGHT = 1.4;
    /* two separate round buttons, each VOLUME_HEIGHT across */
    static final double VOLUME_UP_TOP = 29, VOLUME_DOWN_TOP = 40, VOLUME_HEIGHT = 6, SIDE_REACH = 4;

    /* the 3rd generation is 61.8 by 110.0 mm with the same 3.5 inch panel, its sleep button stands
       on the top edge left of centre and it has no volume buttons */
    static final double IPOD3_WIDTH = 61.8, IPOD3_HEIGHT = 110.0, IPOD3_CORNER = 9.6, IPOD3_SCREEN_TOP = 16.4;
    static final double IPOD3_SLEEP_LEFT = 11.5;

    final float scale, left, top;
    final boolean ipad, ipod3;
    final double bodyWidth, bodyHeight, screenWidth, screenHeight, screenTop;

    private BrightonDeviceLayout(int width, int height, BrightonGuest guest) {
        ipad = guest == BrightonGuest.IPAD;
        ipod3 = guest == BrightonGuest.IPOD3;
        bodyWidth = ipad ? 189.7 : ipod3 ? IPOD3_WIDTH : BODY_WIDTH;
        bodyHeight = ipad ? 242.8 : ipod3 ? IPOD3_HEIGHT : BODY_HEIGHT;
        screenWidth = ipad ? 147.8 : SCREEN_WIDTH;
        screenHeight = ipad ? 147.8 * 4 / 3 : SCREEN_HEIGHT;
        screenTop = ipad ? (bodyHeight - screenHeight) / 2 : ipod3 ? IPOD3_SCREEN_TOP : SCREEN_TOP;
        scale = (float) Math.min(Math.max(0, width) / (bodyWidth + SIDE_REACH * 2),
            Math.max(0, height) / (bodyHeight + SLEEP_HEIGHT));
        left = (float) ((width - bodyWidth * scale) / 2);
        top = (float) ((height - (bodyHeight + SLEEP_HEIGHT) * scale) / 2 + SLEEP_HEIGHT * scale);
    }

    static BrightonDeviceLayout fit(int width, int height, BrightonGuest guest) {
        return new BrightonDeviceLayout(width, height, guest);
    }

    public static double frameAspect(BrightonGuest guest) {
        BrightonDeviceLayout device = fit(0, 0, guest);
        return (device.bodyWidth + SIDE_REACH * 2) / (device.bodyHeight + SLEEP_HEIGHT);
    }

    float x(double millimetres) { return left + (float)(millimetres * scale); }
    float y(double millimetres) { return top + (float)(millimetres * scale); }

    /* left, top, width, height in whole pixels, 2:3 like the panel */
    int[] screen() {
        int width = Math.round((float)(screenWidth * scale));
        width -= width % (ipad ? 3 : 2);
        int height = ipad ? width * 4 / 3 : width * 3 / 2;
        int left = Math.round(x(bodyWidth / 2)) - width / 2;
        int top = Math.round(y(screenTop + screenHeight / 2)) - height / 2;
        return new int[] {left, top, width, height};
    }

    static int[] fullscreenScreen(int width, int height, BrightonGuest guest, int turns) {
        int across = guest == BrightonGuest.IPAD ? 3 : 2;
        int down = guest == BrightonGuest.IPAD ? 4 : 3;
        if ((turns & 1) != 0) {
            int shorter = across;
            across = down;
            down = shorter;
        }
        int scale = Math.min(width / across, height / down);
        int panelWidth = scale * across, panelHeight = scale * down;
        return new int[] {(width - panelWidth) / 2, (height - panelHeight) / 2, panelWidth, panelHeight};
    }

    float homeX() { return x(bodyWidth / 2); }
    float homeY() { return y((screenTop + screenHeight + bodyHeight) / 2); }
    float homeRadius() { return (float)(HOME_DIAMETER / 2 * scale); }

    boolean onHome(float px, float py) {
        if (scale <= 0) return false;
        float dx = px - homeX(), dy = py - homeY(), reach = homeRadius() * 1.3f;
        return dx * dx + dy * dy <= reach * reach;
    }

    /* the button is thin; the touch target reaches into the bezel below it */
    boolean onSleep(float px, float py) {
        double left = ipad ? bodyWidth - 26 : ipod3 ? IPOD3_SLEEP_LEFT : SLEEP_LEFT;
        return scale > 0 && px >= x(left - 2) && px <= x(left + SLEEP_WIDTH + 2)
            && py >= y(-SLEEP_HEIGHT - 3) && py <= y(6);
    }

    int volumeButton(float px, float py) {
        if (scale <= 0 || ipod3) return 0;
        if (ipad) {
            if (px < x(bodyWidth - 3.8) || px > x(bodyWidth + SIDE_REACH)) return 0;
            if (py >= y(37) && py <= y(50)) return 5;
            if (py >= y(50) && py <= y(63)) return 6;
            return 0;
        }
        if (px < x(-SIDE_REACH) || px > x(3.8)) return 0;
        if (py >= y(VOLUME_UP_TOP - 1.5) && py <= y(VOLUME_UP_TOP + VOLUME_HEIGHT + 1.5)) return 5;
        if (py >= y(VOLUME_DOWN_TOP - 1.5) && py <= y(VOLUME_DOWN_TOP + VOLUME_HEIGHT + 1.5)) return 6;
        return 0;
    }
}

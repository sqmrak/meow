package dev.brighton.app;

import dev.brighton.BrightonGuest;

public final class BrightonDeviceLayoutTest {
    public static void main(String[] args) {
        for (BrightonGuest guest : BrightonGuest.values()) {
            checkScreen(guest, 320, 570);
            checkScreen(guest, 800, 360);
            for (int turns = 0; turns < 4; turns++) {
                checkFullscreen(guest, 320, 570, turns);
                checkFullscreen(guest, 800, 360, turns);
            }

            BrightonDeviceLayout layout = BrightonDeviceLayout.fit(320, 570, guest);
            check(layout.onHome(layout.homeX(), layout.homeY()), "home target");
            check(!layout.onHome(layout.homeX(), layout.y(layout.screenTop)), "panel is not home");
            double sleep = guest == BrightonGuest.IPAD ? layout.bodyWidth - 26
                : guest == BrightonGuest.IPOD3 ? BrightonDeviceLayout.IPOD3_SLEEP_LEFT : BrightonDeviceLayout.SLEEP_LEFT;
            check(layout.onSleep(layout.x(sleep + 5), layout.y(0)), "sleep target");

            if (guest == BrightonGuest.IPAD) {
                check(layout.volumeButton(layout.x(layout.bodyWidth), layout.y(40)) == 5, "tablet volume up");
                check(layout.volumeButton(layout.x(layout.bodyWidth), layout.y(55)) == 6, "tablet volume down");
            } else {
                int up = guest == BrightonGuest.IPOD3 ? 0 : 5;
                int down = guest == BrightonGuest.IPOD3 ? 0 : 6;
                check(layout.volumeButton(layout.x(0), layout.y(31)) == up, "handheld volume up");
                check(layout.volumeButton(layout.x(0), layout.y(42)) == down, "handheld volume down");
            }
        }

        BrightonDeviceLayout empty = BrightonDeviceLayout.fit(0, 0, BrightonGuest.IPOD);
        check(empty.screen()[2] == 0 && !empty.onHome(0, 0) && !empty.onSleep(0, 0), "empty layout");
        System.out.println("device frame geometry and button targets passed");
    }

    private static void checkFullscreen(BrightonGuest guest, int width, int height, int turns) {
        int[] panel = BrightonDeviceLayout.fullscreenScreen(width, height, guest, turns);
        int across = (turns & 1) == 0 ? guest.width : guest.height;
        int down = (turns & 1) == 0 ? guest.height : guest.width;
        check(panel[2] * down == panel[3] * across, "fullscreen panel keeps aspect in old layout bounds");
        check(Math.abs(2 * panel[0] + panel[2] - width) <= 1, "fullscreen panel centered horizontally");
        check(Math.abs(2 * panel[1] + panel[3] - height) <= 1, "fullscreen panel centered vertically");
    }

    private static void checkScreen(BrightonGuest guest, int width, int height) {
        BrightonDeviceLayout layout = BrightonDeviceLayout.fit(width, height, guest);
        int[] screen = layout.screen();
        check(screen[2] > 0 && screen[3] > 0, "panel has area");
        check(screen[2] * guest.height == screen[3] * guest.width, "panel keeps guest aspect");
        check(screen[0] >= 0 && screen[0] + screen[2] <= width, "panel fits width");
        check(screen[1] >= 0 && screen[1] + screen[3] <= height, "panel fits height");
        check(screen[1] + screen[3] < layout.homeY(), "home lies below panel");
        check(!layout.onSleep(screen[0], screen[1]), "panel is not sleep");
    }

    private static void check(boolean condition, String reason) {
        if (!condition) throw new AssertionError(reason);
    }
}

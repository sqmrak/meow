package dev.brighton;

public final class BrightonRotationTest {
    private static int failures;

    private static void check(boolean condition, String what) {
        if (!condition) { System.err.println("check failed: " + what); failures++; }
    }

    private static boolean same(double[] point, double x, double y) {
        return Math.abs(point[0] - x) < 1e-9 && Math.abs(point[1] - y) < 1e-9;
    }

    public static void main(String[] args) {
        /* an ipod 60 wide and 100 tall, in a 100 wide and 60 tall landscape view */
        double[] top = {30, 0}, home = {30, 100}, right = {60, 50};
        check(same(BrightonRotation.toView(0, 60, 100, 30, 0), 30, 0), "upright top");
        check(same(BrightonRotation.toView(1, 60, 100, top[0], top[1]), 0, 30), "top at the left");
        check(same(BrightonRotation.toView(1, 60, 100, home[0], home[1]), 100, 30), "home at the right");
        check(same(BrightonRotation.toView(3, 60, 100, top[0], top[1]), 100, 30), "top at the right");
        check(same(BrightonRotation.toView(3, 60, 100, home[0], home[1]), 0, 30), "home at the left");
        check(same(BrightonRotation.toView(2, 60, 100, top[0], top[1]), 30, 100), "upside down top");
        check(same(BrightonRotation.toView(1, 60, 100, right[0], right[1]), 50, 0), "right edge goes to the top when the top turns left");
        check(BrightonRotation.iosMilliG(9.80665f) == -1000, "upright phone reads -1 g on y in iOS terms");
        check(BrightonRotation.iosMilliG(-9.80665f) == 1000, "sign flips");
        check(BrightonRotation.iosMilliG(0f) == 0, "no force");
        check(BrightonRotation.iosMilliG(1000f) == -8000 && BrightonRotation.iosMilliG(-1000f) == 8000, "chip range");
        check(BrightonRotation.iosMilliG(Float.NaN) == 0, "not a number");
        for (int turns = 0; turns < 4; turns++) {
            int[] box = BrightonRotation.portraitBox(turns, 100, 60);
            check((turns & 1) == 0 ? box[0] == 100 && box[1] == 60 : box[0] == 60 && box[1] == 100, "portrait box " + turns);
            for (double x = 0; x <= box[0]; x += 7) {
                for (double y = 0; y <= box[1]; y += 11) {
                    double[] view = BrightonRotation.toView(turns, box[0], box[1], x, y);
                    check(view[0] >= 0 && view[0] <= 100 && view[1] >= 0 && view[1] <= 60, "inside the view " + turns);
                    check(same(BrightonRotation.toPortrait(turns, box[0], box[1], view[0], view[1]), x, y), "round trip " + turns);
                }
            }
        }
        check(BrightonRotation.viewDegrees(1) == -90 && BrightonRotation.viewDegrees(3) == 90 && BrightonRotation.viewDegrees(2) == 180, "degrees");
        try { BrightonRotation.turns(4); check(false, "rotation 4"); } catch (IllegalArgumentException expected) { }
        if (failures != 0) { System.err.println(failures + " rotation checks failed"); System.exit(1); }
        System.out.println("rotation checks passed");
    }
}

package dev.brighton;

/* the ipod is turned with the phone. turns counts quarter turns of the
   ipod counterclockwise, the same numbers as android's Surface.ROTATION_*:
   1 puts its top at the left with Home on the right, 3 puts its top at the
   right. the portrait box is the ipod upright, the view box is what the
   activity gives it */
final class BrightonRotation {
    private BrightonRotation() {}

    static int turns(int androidRotation) {
        if (androidRotation < 0 || androidRotation > 3) throw new IllegalArgumentException("rotation " + androidRotation);
        return androidRotation;
    }

    /* size of the portrait box inside a view box */
    static int[] portraitBox(int turns, int width, int height) {
        return (turns & 1) == 0 ? new int[] {width, height} : new int[] {height, width};
    }

    /* a point of the upright ipod, as it appears in the view */
    static double[] toView(int turns, double boxWidth, double boxHeight, double x, double y) {
        switch (turns & 3) {
            case 1: return new double[] {y, boxWidth - x};
            case 2: return new double[] {boxWidth - x, boxHeight - y};
            case 3: return new double[] {boxHeight - y, x};
            default: return new double[] {x, y};
        }
    }

    /* a point of the view, as it lies on the upright ipod */
    static double[] toPortrait(int turns, double boxWidth, double boxHeight, double x, double y) {
        switch (turns & 3) {
            case 1: return new double[] {boxWidth - y, x};
            case 2: return new double[] {boxWidth - x, boxHeight - y};
            case 3: return new double[] {y, boxHeight - x};
            default: return new double[] {x, y};
        }
    }

    /* android reports the force that holds the phone up, +9.8 on y when it stands upright and still, while
       iOS reports gravity, -1 on y. both name the phone's own axes, which are the ipod's, so the turn
       only changes how the picture is drawn. milli-g, within the 8 g the ios chip can measure */
    static int iosMilliG(float metersPerSecondSquared) {
        float milli = -metersPerSecondSquared / 9.80665f * 1000f;
        if (Float.isNaN(milli)) return 0;
        return Math.round(Math.max(-8000f, Math.min(8000f, milli)));
    }

    /* View.setRotation takes degrees clockwise */
    static float viewDegrees(int turns) {
        switch (turns & 3) {
            case 1: return -90;
            case 2: return 180;
            case 3: return 90;
            default: return 0;
        }
    }
}

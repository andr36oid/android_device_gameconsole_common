package org.andr36oid.gamecomfort;

/** When the first start after an installation or update says that the console is still busy, the plain part. */
final class FirstStartRules {

    static final int WAIT = 0;
    static final int SHOW = 1;
    static final int DONE = 2;

    static final long LOOK_EVERY_MS = 5000;
    /** As much waiting work as the console has cores: everything the player does has to queue. */
    private static final float BUSY_LOAD = 4f;
    private static final int BUSY_LOOKS = 2;
    private static final int CALM_LOOKS = 12;
    private static final long TOO_LATE_MS = 60 * 60 * 1000L;

    private int mBusy;
    private int mCalm;

    /** One look every LOOK_EVERY_MS. The home screen has to be in front: before that the setup shows its own progress. */
    int look(boolean homeInFront, float load, long sinceBootMs) {
        if (sinceBootMs > TOO_LATE_MS) return DONE;
        if (!homeInFront) {
            mBusy = mCalm = 0;
            return WAIT;
        }
        if (load >= BUSY_LOAD) {
            mCalm = 0;
            return ++mBusy >= BUSY_LOOKS ? SHOW : WAIT;
        }
        mBusy = 0;
        return ++mCalm >= CALM_LOOKS ? DONE : WAIT;
    }

    /** The last minute's load from /proc/loadavg. */
    static float load(String line) {
        try {
            return line == null ? 0f : Float.parseFloat(line.split(" ")[0]);
        } catch (NumberFormatException e) {
            return 0f;
        }
    }
}

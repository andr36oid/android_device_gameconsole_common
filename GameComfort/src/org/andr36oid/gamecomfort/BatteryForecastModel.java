package org.andr36oid.gamecomfort;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/** Learns time per percentage point from uninterrupted battery level changes. */
final class BatteryForecastModel {
    static final String SCREEN = "screen";
    static final String IDLE = "idle";
    private static final long MINUTE_MS = 60_000;
    private static final int MAX_PROFILES = 64;
    private static final int[] BANDS = {0, 60, 85, 95, 100};
    /** A charging profile can use its own observed plateau to estimate unseen taper bands. */
    private static final double[] CHARGE_TAPER = {1, 1, 1.5, 2.5};

    private static final class Rate {
        double minutes;
        int count;

        Rate(double minutes, int count) {
            this.minutes = minutes;
            this.count = count;
        }
    }

    private final Map<String, Rate> mRates = new LinkedHashMap<>();
    private long mAt;
    private int mLevel = -1;
    private String mProfile;
    private boolean mCharging;

    /** Returns true when an observation was learned and may be saved. */
    boolean observe(long now, int level, String profile, boolean charging) {
        final boolean continuous = profile != null && Objects.equals(profile, mProfile)
                && charging == mCharging && mLevel >= 0;
        final int oldLevel = mLevel;
        final long elapsed = now - mAt;
        if (continuous && oldLevel == level && elapsed >= 0) return false;
        mAt = now;
        mLevel = level >= 0 && level <= 100 ? level : -1;
        mProfile = profile;
        mCharging = charging;

        if (!continuous || mLevel < 0 || elapsed < 45_000 || elapsed > 60 * MINUTE_MS) {
            return false;
        }
        final int points = charging ? level - oldLevel : oldLevel - level;
        if (points <= 0 || points > 5) return false;
        final double pace = (double) elapsed / MINUTE_MS / points;
        if (pace < 0.4 || pace > 45) return false;
        if (charging) {
            final int band = band(oldLevel);
            if (band != band(level - 1)) return false;
            learn(chargeKey(profile, band), pace);
        } else {
            learn(drainKey(profile), pace);
            if (!SCREEN.equals(profile) && !IDLE.equals(profile)) learn(drainKey(SCREEN), pace);
        }
        return true;
    }

    int minutes(int level, String profile, boolean charging) {
        if (profile == null || level < 0 || level > 100) return 0;
        double result = 0;
        if (charging) {
            final double[] paces = new double[CHARGE_TAPER.length];
            double base = 0;
            int bands = 0;
            for (int i = 0; i < paces.length; i++) {
                paces[i] = pace(chargeKey(profile, i));
                if (paces[i] > 0) {
                    base += paces[i] / CHARGE_TAPER[i];
                    bands++;
                }
            }
            if (bands == 0) return 0;
            base /= bands;
            for (int i = band(level); i < paces.length; i++) {
                int points = BANDS[i + 1] - Math.max(level, BANDS[i]);
                result += points * (paces[i] > 0 ? paces[i] : base * CHARGE_TAPER[i]);
            }
        } else {
            double pace = pace(drainKey(profile));
            if (pace == 0 && !IDLE.equals(profile)) pace = pace(drainKey(SCREEN));
            result = level * pace;
        }
        if (result <= 0 || result > 24 * 60) return 0;
        return Math.max(5, (int) Math.round(result / 5) * 5);
    }

    private void learn(String key, double minutes) {
        Rate old = mRates.remove(key);
        if (old == null) {
            put(key, new Rate(minutes, 1));
        } else {
            // Give established profiles a moving window so they adapt to wear and settings.
            old.minutes += (minutes - old.minutes) / Math.min(8, old.count + 1);
            old.count = Math.min(8, old.count + 1);
            put(key, old);
        }
    }

    private void put(String key, Rate rate) {
        if (!mRates.containsKey(key) && mRates.size() == MAX_PROFILES) {
            mRates.remove(mRates.keySet().iterator().next());
        }
        mRates.put(key, rate);
    }

    private double pace(String key) {
        final Rate rate = mRates.get(key);
        return rate != null && rate.count >= 2 ? rate.minutes : 0;
    }

    private static int band(int percent) {
        for (int i = 0; i < CHARGE_TAPER.length - 1; i++) {
            if (percent < BANDS[i + 1]) return i;
        }
        return CHARGE_TAPER.length - 1;
    }

    private static String chargeKey(String profile, int band) {
        return "charge:" + band + ":" + profile;
    }

    private static String drainKey(String profile) {
        return "drain:" + profile;
    }

    Map<String, String> saved() {
        final Map<String, String> values = new LinkedHashMap<>();
        mRates.forEach((key, rate) -> values.put(key, rate.minutes + "," + rate.count));
        return values;
    }

    void restore(String key, String value) {
        final String[] parts = value.split(",", -1);
        if (parts.length != 2 || !(key.startsWith("drain:") || key.startsWith("charge:"))) return;
        try {
            final double minutes = Double.parseDouble(parts[0]);
            final int count = Integer.parseInt(parts[1]);
            if (minutes >= 0.4 && minutes <= 45 && count >= 1 && count <= 8) {
                put(key, new Rate(minutes, count));
            }
        } catch (NumberFormatException ignored) {
            // Ignore records from an older format or an incomplete write.
        }
    }
}

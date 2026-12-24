package org.andr36oid.cpuoverclock;

import java.io.IOException;
import java.util.Arrays;

/** Clocks-only transaction, independent of Android for host fixtures. Never
 * writes boost frequencies, voltages, thermal settings or OPP controls.
 * Without an overclock it pins each clock at its stock top. With an overclock
 * chosen (maximum above stock, owner 2026-12-19) the stock top becomes a floor
 * and the overclocked maximum stays, so the governor can still rise to it. */
final class StockClockSession {
    static final String CPU = "/sys/devices/system/cpu/cpufreq/policy0/";
    static final String GPU = "/sys/class/devfreq/ff400000.gpu/";
    static final String DMC = "/sys/class/devfreq/dmc/";
    static final String[] DEVICES = {CPU, GPU, DMC};
    static final long[] LIMITS = {1296000, 520000000, 786000000};
    interface Io {
        String read(String path) throws IOException;
        void write(String path, String value) throws IOException;
        /** The CPU minimum from before a running power HAL boost (sys.andr36oid.boost_min), or -1 when none runs. */
        default long minBeforeBoost() { return -1; }
        /** Leaving a game: the power HAL must no longer put the stock top back when a boost ends. */
        default void releaseFloor() {}
        default void warn(String message) {}
        /** True only where the normal profile asks for the lowest available minimum. */
        default boolean usesLowestMinimum(int device) { return false; }
        /** Maximum chosen by the profile, before thermal constraints. */
        default long profileMax(int device) throws IOException { return 0; }
    }
    interface Journal {
        Snapshot load();
        boolean save(Snapshot snapshot);
    }
    static final class Snapshot {
        final String boot;
        final long[] min, max, target;
        final String[] governor;
        Snapshot(String boot, long[] min, long[] max, long[] target, String[] governor) {
            this.boot = boot; this.min = min; this.max = max;
            this.target = target; this.governor = governor;
        }
        boolean valid() {
            if (boot == null || min.length != 3 || max.length != 3 || target.length != 3
                    || governor.length != 3) return false;
            for (int i = 0; i < 3; i++) {
                if (min[i] < 0 || (i == 0 && min[i] == 0) || min[i] > max[i]
                        || (max[i] <= LIMITS[i] && target[i] < max[i])
                        || target[i] > Math.max(LIMITS[i], max[i])
                        || governor[i] == null || !governor[i].matches("[a-zA-Z0-9_-]+")) return false;
            }
            return true;
        }
    }
    private final Io io;
    private final Journal journal;
    private final String boot;
    private Snapshot saved;
    /** Game mode Max: GPU and memory held at their maximum, a chosen overclock included. */
    private final boolean holdTop;
    StockClockSession(Io io, Journal journal, String boot) { this(io, journal, boot, false); }
    StockClockSession(Io io, Journal journal, String boot, boolean max) {
        this.io = io; this.journal = journal; this.boot = boot; this.holdTop = max;
        saved = journal.load();
        if (saved != null && (!saved.valid() || !boot.equals(saved.boot))) {
            // Kernel state does not survive a reboot; never replay an old journal.
            if (journal.save(null)) saved = null;
        }
    }
    boolean active() { return saved != null && saved.valid() && boot.equals(saved.boot); }

    boolean start() {
        try {
            if (saved != null) return active() && (pinned() || repinAfterBoost());
            long[] min = new long[3], max = new long[3], targets = new long[3];
            String[] governors = new String[3];
            for (int i = 0; i < 3; i++) {
                String dev = DEVICES[i];
                long[] available = frequencies(io.read(dev + (i == 0
                        ? "scaling_available_frequencies" : "available_frequencies")));
                long target = 0;
                for (long hz : available) if (hz <= LIMITS[i]) target = Math.max(target, hz);
                // CPU/GPU admission requires the known stock top, not an OC table maximum.
                if (target == 0 || (i < 2 && target != LIMITS[i])) return false;
                min[i] = number(io.read(dev + minName(i)));
                max[i] = number(io.read(dev + maxName(i)));
                // Effective maxima include cooling constraints. Never journal one
                // as the user's limit or turn it into a persistent cap on exit.
                if (max[i] < io.profileMax(i)) return false;
                // A game starts inside the HAL's launch boost (minimum raised to the top). The HAL keeps this session's
                // floor when the boost ends, so the real minimum is the one the HAL saved, not the boosted one.
                if (i == 0 && min[0] >= max[0]) {
                    long before = io.minBeforeBoost();
                    if (before > 0 && before < min[0]) min[0] = before;
                } else if (i == 0 && min[0] < target && max[0] >= target) {
                    // A launch boost can still hold the previous thermal ceiling after the
                    // cap lifts. Only trust a lower HAL value matching the profile's floor.
                    long before = io.minBeforeBoost();
                    if (before > 0 && before < min[0] && io.usesLowestMinimum(0)
                            && before == Arrays.stream(available).min().getAsLong()) {
                        min[0] = before;
                    }
                }
                // An older session could lose its journal while a cooling cap hid its
                // pin. Never promote that pin to the new baseline. Performance and
                // explicit memory holds can legitimately request the top.
                if ((min[i] == target || min[i] == max[i]) && io.usesLowestMinimum(i)) {
                    min[i] = Arrays.stream(available).min().getAsLong();
                }
                governors[i] = io.read(dev + governorName(i)).trim();
                // Max holds GPU and memory at the top the player chose, not just at stock
                targets[i] = holdTop && i > 0 ? Math.max(target, max[i]) : target;
            }
            Snapshot intent = new Snapshot(boot, min, max, targets, governors);
            if (!intent.valid() || !journal.save(intent)) return false;
            saved = intent; // durable before the first write; also recovers partial admission
            for (int i = 0; i < 3; i++) {
                if (!floor(i)) io.write(DEVICES[i] + maxName(i), Long.toString(targets[i]));
                io.write(DEVICES[i] + minName(i), Long.toString(targets[i]));
            }
            if (!pinned() && !repinAfterBoost()) throw new IOException("stock clock readback mismatch");
            return true;
        } catch (IOException | RuntimeException e) {
            stop();
            return false;
        }
    }
    boolean pinned() {
        if (!active()) return false;
        try {
            for (int i = 0; i < 3; i++) {
                if (number(io.read(DEVICES[i] + minName(i))) != saved.target[i]
                        || number(io.read(DEVICES[i] + maxName(i))) != top(i)) return false;
            }
            return true;
        } catch (IOException | RuntimeException e) { return false; }
    }
    /** An overclocked maximum is kept: the stock top is only a floor for that clock. */
    private boolean floor(int i) { return saved.max[i] > LIMITS[i]; }
    /** The maximum the session holds: the stock top, or the kept overclock. */
    private long top(int i) { return floor(i) ? saved.max[i] : saved.target[i]; }
    boolean stop() {
        if (saved == null) return true;
        if (!saved.valid() || !boot.equals(saved.boot)) {
            if (!journal.save(null)) return false;
            saved = null; return true;
        }
        // Saving an adopted minimum publishes the floor again. Do it before release.
        try { adoptBoostEnd(); } catch (IOException | RuntimeException e) { /* the loop decides */ }
        // The game is gone: the HAL's boosts stop raising their restore to the floor from here on
        try { io.releaseFloor(); } catch (RuntimeException e) { /* the journal still holds the restore */ }
        boolean ok = true;
        for (int i = 0; i < 3; i++) {
            try {
                String dev = DEVICES[i];
                long min = number(io.read(dev + minName(i)));
                long max = number(io.read(dev + maxName(i)));
                // sysfs shows effective limits. Cooling can hide a live min request
                // behind a lower max. Dropping the journal here would bring the pin
                // back as soon as the cap lifts. Never write over a changed maximum.
                boolean capped = max < top(i) && min >= max;
                // Buttons pressed while leaving: a boost of the power HAL over our floor (only below an overclocked
                // maximum the two differ). It recorded the floor, and leaves a minimum alone that somebody wrote meanwhile.
                boolean boostOverFloor = i == 0 && min == max && io.minBeforeBoost() == saved.target[0];
                if (min != saved.min[i] && min != saved.target[i] && !capped && !boostOverFloor) {
                    // A foreign minimum or two reads straddling a cap change.
                    io.warn("Restore deferred on " + dev + ": min " + min + " max " + max);
                    ok = false;
                    continue;
                }
                io.write(dev + minName(i), Long.toString(saved.min[i]));
                // Older journals can contain a thermal cap. Leave the maximum
                // alone in that case, including any overclock the user chose.
                boolean changedMax = !floor(i) && saved.max[i] != saved.target[i]
                        && saved.max[i] >= io.profileMax(i);
                if (changedMax) {
                    if (max != saved.max[i] && max != saved.target[i]) {
                        // Our raised maximum may still be hidden. Retry with this snapshot.
                        io.warn("Maximum restore deferred on " + dev + ": max " + max);
                        ok = false;
                        continue;
                    }
                    io.write(dev + maxName(i), Long.toString(saved.max[i]));
                }
                long readMin = number(io.read(dev + minName(i)));
                long readMax = number(io.read(dev + maxName(i)));
                // A launch boost that started right after the write (the launcher coming back on a game's exit,
                // 2026-12-20) shows as the minimum at the top; the HAL recorded ours and puts it back when the
                // boost ends, so this is restored, not a failure.
                boolean boostOverOurs = i == 0 && readMin == readMax && io.minBeforeBoost() == saved.min[i];
                if ((readMin != Math.min(saved.min[i], readMax) && !boostOverOurs)
                        || (changedMax && readMax != saved.max[i])) {
                    ok = false;
                    io.warn("Restore not confirmed on " + dev + ": min " + readMin + "/" + saved.min[i]
                            + " max " + readMax + "/" + saved.max[i] + " boost_min " + io.minBeforeBoost());
                }
                // Governors are deliberately never changed: their exact original
                // values remain in place unless the user changes one deliberately.
            } catch (IOException | RuntimeException e) { ok = false; }
        }
        if (ok && journal.save(null)) saved = null;
        else ok = false;
        return ok;
    }

    /**
     * The power HAL (device/gameconsole/common/power/Power.cpp) raises the CPU minimum to the
     * top on app starts and button presses, and writes its own earlier minimum back when the
     * boost ends. A game start puts Turbo's pin inside the launch boost, so that write lands
     * on the pin: CPU minimum below target, CPU maximum, GPU and memory still pinned. Only that
     * HAL and this app write scaling_min_freq, so this exact pattern is the boost ending, not
     * a user or thermal change, and the value is the real minimum from before the boost (the
     * snapshot may hold the boosted one). Returns it, or -1 for any other state.
     */
    private long boostEndMin() throws IOException {
        long min = number(io.read(CPU + "scaling_min_freq"));
        // The thermal cap can lift between min and max reads. A higher
        // minimum than the one we saved is never evidence of a boost ending.
        if (min > saved.min[0] || min >= saved.target[0]
                || number(io.read(CPU + "scaling_max_freq")) != top(0)) return -1;
        for (int i = 1; i < 3; i++) {
            if (number(io.read(DEVICES[i] + minName(i))) != saved.target[i]
                    || number(io.read(DEVICES[i] + maxName(i))) != top(i)) return -1;
        }
        return min;
    }

    /** Keeps the minimum the boost put back as the one to restore. False for any other state. */
    private boolean adoptBoostEnd() throws IOException {
        long min = boostEndMin();
        if (min < 0) return false;
        if (min == saved.min[0]) return true;
        long[] mins = saved.min.clone();
        mins[0] = min;
        Snapshot next = new Snapshot(saved.boot, mins, saved.max, saved.target, saved.governor);
        if (!next.valid() || !journal.save(next)) return false;
        saved = next;
        return true;
    }

    /** Puts the CPU minimum back after the boost ended on top of the pin; nothing else. */
    private boolean repinAfterBoost() {
        try {
            if (!active() || !adoptBoostEnd()) return false;
            io.write(CPU + "scaling_min_freq", Long.toString(saved.target[0]));
            return pinned();
        } catch (IOException | RuntimeException e) { return false; }
    }
    private static long number(String text) { return Long.parseLong(text.trim()); }
    private static long[] frequencies(String text) {
        return Arrays.stream(text.trim().split("\\s+")).mapToLong(Long::parseLong).toArray();
    }
    private static String minName(int device) { return device == 0 ? "scaling_min_freq" : "min_freq"; }
    private static String maxName(int device) { return device == 0 ? "scaling_max_freq" : "max_freq"; }
    private static String governorName(int device) { return device == 0 ? "scaling_governor" : "governor"; }
}

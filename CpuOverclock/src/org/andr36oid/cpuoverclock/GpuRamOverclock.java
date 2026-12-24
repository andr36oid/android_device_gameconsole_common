package org.andr36oid.cpuoverclock;

import android.content.ComponentName;
import android.content.Context;
import android.content.SharedPreferences;
import android.provider.Settings;
import android.service.quicksettings.TileService;
import android.text.TextUtils;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Arrays;

/**
 * The GPU and memory overclock (after R36 Tuner Next by zenmode-adri): extra GPU and memory
 * speeds the kernel lists in overclock_frequencies and keeps above max_freq at every start.
 * The profiles then let the chosen one in. Like the CPU overclock, a restart turns them off:
 * the choice is kept with the boot count and counts for that boot only.
 */
final class GpuRamOverclock {

    static final String GPU = "/sys/class/devfreq/ff400000.gpu/";
    static final String DMC = "/sys/class/devfreq/dmc/";

    private static final String PREFS = "gpu_ram_overclock";
    private static final String PREF_BOOT = "boot_count";
    /** The last speed picked, kept across restarts, for the tiles to switch back on to */
    private static final String LAST_PREFS = "gpu_ram_last";
    /**
     * Speeds the player chose for every boot (owner 2026-12-19: asked when one is set, "every boot" or "until restart").
     * A start that puts them back marks "trying" first; the mark goes once the console ran for SETTLE_MS. A start that
     * finds the mark left (the console restarted or froze before) puts nothing back and forgets the choice.
     */
    static final String KEEP_PREFS = "gpu_ram_keep";
    /**
     * The start (boot_id) that put kept speeds back and has not settled yet. init.rk30board.rc
     * empties it at a clean shutdown, so only a crash or a hang leaves it for the next start.
     */
    private static final String KEEP_TRYING = "persist.sys.andr36oid.oc_keep_trying";
    static final String KEEP_DROPPED = "dropped";
    static final long SETTLE_MS = 5 * 60 * 1000;

    /** What the memory speeds really run at: the DDR firmware rounds them to its PLL. */
    private static final int[][] REAL_MHZ = { { 928, 924 }, { 1040, 1032 } };
    /** Memory speeds at the power rail's ceiling, marked experimental. */
    private static final int EXPERIMENTAL_HZ = 1000000000;

    private final Context mContext;

    GpuRamOverclock(Context context) {
        mContext = context;
    }

    /** The overclock speeds of a devfreq device in Hz, lowest first. */
    static int[] getSpeeds(String dev) {
        return read(dev + "overclock_frequencies");
    }

    static boolean isExperimental(int hz) {
        return hz >= EXPERIMENTAL_HZ;
    }

    /** The speed a memory or GPU OPP really runs at, in MHz. */
    static int realMhz(int hz) {
        final int mhz = hz / 1000000;
        for (int[] pair : REAL_MHZ) {
            if (pair[0] == mhz) {
                return pair[1];
            }
        }
        return mhz;
    }

    String ramLabel(int hz) {
        final String mhz = mContext.getString(R.string.speed_mhz, realMhz(hz));
        return isExperimental(hz) ? mContext.getString(R.string.ram_oc_experimental, mhz) : mhz;
    }

    String ramStockMhz() {
        final int hz = getStockMax(DMC, PerformanceProfiles.readAvailable(DMC));
        return mContext.getString(R.string.speed_mhz, hz / 1000000);
    }

    /**
     * Keeps the choice and writes it to the kernel. Like a profile picked by hand it ends Game
     * Turbo's hold first: Turbo keeps the stock clocks during a game, and after it skips profile
     * writes until a profile changes, so the choice would be kept but never reach the kernel.
     */
    boolean applyChoice(String dev, int hz, PerformanceProfiles profiles) {
        return applyChoice(dev, hz, profiles, false);
    }

    /** As above; everyBoot keeps the speed for every boot, else it lasts until the next restart. */
    boolean applyChoice(String dev, int hz, PerformanceProfiles profiles, boolean everyBoot) {
        if (hz != 0 && Arrays.stream(getSpeeds(dev)).noneMatch(speed -> speed == hz)) {
            return false;
        }
        final SharedPreferences.Editor keep = keep(mContext).edit();
        if (everyBoot && hz != 0) keep.putInt(dev, hz).remove(KEEP_DROPPED);
        else keep.remove(dev);
        if (DMC.equals(dev)) {
            // Game mode must not reclaim the limits between the write and publishing the choice.
            synchronized (GameTurbo.class) {
                if (!GameTurbo.userChange(mContext)) return false;
                PerformanceProfiles active = PerformanceProfiles.inEffect(mContext);
                if (!active.applyRam(hz, getChosen(DMC), keep)) return false;
                setChosen(DMC, hz);
                active.updateBootStart(active.get());
                return true;
            }
        }
        keep.commit();
        if (!GameTurbo.userChange(mContext)) {
            return false;
        }
        setChosen(dev, hz);
        return profiles.apply();
    }

    /** The overclock speed chosen for this boot in Hz, 0 for none. */
    int getChosen(String dev) {
        final SharedPreferences prefs = prefs();
        if (prefs.getInt(PREF_BOOT, -1) != bootCount()) {
            return 0;
        }
        final int hz = prefs.getInt(dev, 0);
        return Arrays.stream(getSpeeds(dev)).anyMatch(s -> s == hz) ? hz : 0;
    }

    private void setChosen(String dev, int hz) {
        final SharedPreferences prefs = prefs();
        final SharedPreferences.Editor edit = prefs.edit();
        if (prefs.getInt(PREF_BOOT, -1) != bootCount()) {
            edit.clear().putInt(PREF_BOOT, bootCount());
        }
        edit.putInt(dev, hz).apply();
        android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.cpuoverclock.launcher"), null);
        final Class<?> tile = GPU.equals(dev) ? GpuTileService.class : RamTileService.class;
        if (hz > 0) {
            mContext.getSharedPreferences(LAST_PREFS, Context.MODE_PRIVATE).edit()
                    .putInt(dev, hz).apply();
            android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.cpuoverclock.launcher"), null);
            Overclock.showTile(mContext, tile, GPU.equals(dev)
                    ? R.string.tile_added_gpu : R.string.tile_added_ram);
        }
        TileService.requestListeningState(mContext, new ComponentName(mContext, tile));
    }

    static SharedPreferences keep(Context context) {
        return context.getSharedPreferences(KEEP_PREFS, Context.MODE_PRIVATE);
    }

    /** The speed kept for every boot, 0 for none. */
    static int kept(Context context, String dev) {
        return keep(context).getInt(dev, 0);
    }

    static boolean hasKept(Context context) {
        return kept(context, GPU) != 0 || kept(context, DMC) != 0;
    }

    /**
     * At boot: puts the kept speeds back, unless the start before that did so and did not settle. Then the choice is
     * forgotten (KEEP_DROPPED tells the app to say so) and the console runs at stock. Returns whether it put any back.
     * Android also starts again after a game system session; that is still the same start of the console.
     */
    static boolean restoreAtBoot(Context context) {
        final SharedPreferences keep = keep(context);
        if (!hasKept(context)) return false;
        final String boot = GameTurbo.boot();
        if (failedStart(android.os.SystemProperties.get(KEEP_TRYING), boot)) {
            keep.edit().clear().putBoolean(KEEP_DROPPED, true).commit();
            settled(context);
            return false;
        }
        try {
            android.os.SystemProperties.set(KEEP_TRYING, boot);
        } catch (RuntimeException e) {
            return false; // no guard, no overclock
        }
        final GpuRamOverclock oc = new GpuRamOverclock(context);
        for (String dev : new String[] {GPU, DMC}) {
            final int hz = kept(context, dev);
            if (hz != 0 && Arrays.stream(getSpeeds(dev)).anyMatch(s -> s == hz)) oc.setChosen(dev, hz);
        }
        final android.app.AlarmManager alarms = context.getSystemService(android.app.AlarmManager.class);
        alarms.set(android.app.AlarmManager.ELAPSED_REALTIME, android.os.SystemClock.elapsedRealtime() + SETTLE_MS,
                android.app.PendingIntent.getBroadcast(context, 0, new android.content.Intent(context, KeepSettledReceiver.class),
                        android.app.PendingIntent.FLAG_IMMUTABLE));
        return true;
    }

    /** Whether the mark is from an earlier start of the console that neither settled nor shut down. */
    static boolean failedStart(String mark, String boot) {
        return !mark.isEmpty() && !mark.equals(boot);
    }

    /** The console ran long enough with the kept speeds: they may come back at the next start. */
    static void settled(Context context) {
        try {
            android.os.SystemProperties.set(KEEP_TRYING, "");
        } catch (RuntimeException e) {
            // the next start drops the choice, which is the safe side
        }
    }

    /** The speed the tile switches on to: the last one picked if still there, else the lowest. */
    int getLastOrLowest(String dev) {
        final int[] speeds = getSpeeds(dev);
        if (speeds.length == 0) {
            return 0;
        }
        final int last = mContext.getSharedPreferences(LAST_PREFS, Context.MODE_PRIVATE)
                .getInt(dev, 0);
        return Arrays.stream(speeds).anyMatch(s -> s == last) ? last : speeds[0];
    }

    /** The highest speed without the overclock, in Hz, from the sorted available speeds. */
    static int getStockMax(String dev, int[] available) {
        return getStockMax(getSpeeds(dev), available);
    }

    static int getStockMax(int[] oc, int[] available) {
        int max = 0;
        for (int hz : available) {
            if (Arrays.stream(oc).noneMatch(s -> s == hz)) {
                max = Math.max(max, hz);
            }
        }
        return max;
    }

    /** The available speeds the profiles may use right now: the stock ones and the chosen one. */
    int[] allowed(String dev, int[] available) {
        final int top = Math.max(getStockMax(dev, available), getChosen(dev));
        return Arrays.stream(available).filter(hz -> hz <= top).toArray();
    }

    private int bootCount() {
        return Settings.Global.getInt(mContext.getContentResolver(),
                Settings.Global.BOOT_COUNT, 0);
    }

    private SharedPreferences prefs() {
        return mContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    private static int[] read(String path) {
        try {
            final String text = new String(Files.readAllBytes(Paths.get(path)),
                    StandardCharsets.UTF_8).trim();
            if (TextUtils.isEmpty(text)) {
                return new int[0];
            }
            final int[] speeds = Arrays.stream(text.split("\\s+"))
                    .mapToInt(Integer::parseInt).toArray();
            Arrays.sort(speeds);
            return speeds;
        } catch (IOException | NumberFormatException e) {
            return new int[0];
        }
    }
}

package org.andr36oid.gamecomfort;

import android.app.NotificationManager;
import android.content.ComponentName;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.provider.Settings;
import android.service.quicksettings.TileService;
import android.text.TextUtils;

import java.util.Arrays;

/**
 * Game mode: Do Not Disturb (priority only) and no pop-up notifications. What was set before
 * is remembered and put back when it goes off. Runs as the system user, which may change Do
 * Not Disturb and global settings without asking.
 */
final class GameMode {

    private static String sTuningStamp;
    static final String TURBO = "andr36oid_game_turbo";
    static final String AFFINITY = "andr36oid_game_affinity";

    /** Independent of notification game mode: only the actual foreground game owns clocks. */
    static void foreground(Context context, String pkg, boolean game) {
        String target = game && pkg != null ? pkg : "";
        int turbo = Settings.Global.getInt(context.getContentResolver(), TURBO, 1);
        String stamp = target + ":" + turbo + ":" + Settings.Global.getInt(context.getContentResolver(), AFFINITY, 0);
        if (stamp.equals(sTuningStamp)) return;
        sTuningStamp = stamp;
        // No game asked for clocks in this start: there is nothing to put back, and the restore
        // would only start the CPU app (at every start, with the home screen in front).
        if (target.isEmpty() && !tuningAsked(context)) return;
        context.sendBroadcast(new Intent(target.isEmpty() ? ACTION_RESTORE_PROFILE : ACTION_SET_PROFILE)
                .setPackage(PROFILES_PACKAGE).putExtra("foreground_game", true)
                .putExtra("game_package", target));
        if (!target.isEmpty()) prefs(context).edit().putString(KEY_TUNING_BOOT, bootId()).apply();
    }

    /** The start in which a game last asked for clocks (boot_id); clocks are not held after a restart. */
    private static final String KEY_TUNING_BOOT = "tuning_asked_boot";

    /** A game asked for clocks in this start, or the start can't be told apart. */
    private static boolean tuningAsked(Context context) {
        final String boot = bootId();
        return boot.isEmpty() || boot.equals(prefs(context).getString(KEY_TUNING_BOOT, ""));
    }

    private static String bootId() {
        try {
            return new String(java.nio.file.Files.readAllBytes(
                    java.nio.file.Paths.get("/proc/sys/kernel/random/boot_id")),
                    java.nio.charset.StandardCharsets.US_ASCII).trim();
        } catch (java.io.IOException | RuntimeException e) {
            return "";
        }
    }

    /*
     * The levels of Game mode (owner 2026-12-19), one setting for what Game mode and Game Turbo did:
     *   Off     nothing changes in games: no clock hold, and Auto starts nothing
     *   Quiet   no notifications while Game mode is on; no clock hold
     *   Steady  Quiet, and in every game the clocks are held at least at stock (a chosen overclock may rise above)
     *   Max     Steady, with the GPU and memory held at their top, a chosen overclock included
     * The clock part applies in every game, as Game Turbo did; the quiet part when Game mode is on (by hand, or by Auto
     * with each game). The clock part lives in Settings.Global andr36oid_game_turbo (0 none, 1 Steady, 2 Max), which the
     * performance profiles (CpuOverclock) read; Off and Quiet differ only here.
     */
    static final String OFF = "off", QUIET = "quiet", STEADY = "steady", MAX = "max";
    static final String[] LEVELS = {OFF, QUIET, STEADY, MAX};
    static final String KEY_OFF = "game_mode_off";
    /** Game mode's profile setting before the levels: Performance becomes Max once. */
    private static final String KEY_LEVEL_MIGRATED = "game_mode_level_migrated";

    static String level(Context context) {
        migrate(context);
        int turbo = Settings.Global.getInt(context.getContentResolver(), TURBO, 1);
        if (turbo >= 2) return MAX;
        if (turbo == 1) return STEADY;
        return prefs(context).getBoolean(KEY_OFF, false) ? OFF : QUIET;
    }

    static boolean setLevel(Context context, String level) {
        int turbo = MAX.equals(level) ? 2 : STEADY.equals(level) ? 1 : 0;
        if (!java.util.Arrays.asList(LEVELS).contains(level)) throw new IllegalArgumentException("Unknown level");
        if (!prefs(context).edit().putBoolean(KEY_OFF, OFF.equals(level)).commit()) return false;
        if (!Settings.Global.putInt(context.getContentResolver(), TURBO, turbo)) return false;
        // Off: Auto starts nothing, so a Game mode Auto started ends now
        if (OFF.equals(level) && isOnByAutomatic(context)) setActive(context, false, true);
        android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.gamecomfort.launcher"), null);
        updateTile(context);
        return true;
    }

    private static void migrate(Context context) {
        SharedPreferences p = prefs(context);
        if (p.getBoolean(KEY_LEVEL_MIGRATED, false)) return;
        // "Performance while Game mode is on" was the nearest thing to Max
        if ("2".equals(p.getString(KEY_PROFILE, "-1"))
                && Settings.Global.getInt(context.getContentResolver(), TURBO, 1) == 1) {
            Settings.Global.putInt(context.getContentResolver(), TURBO, 2);
        }
        p.edit().putBoolean(KEY_LEVEL_MIGRATED, true).remove(KEY_PROFILE).remove(KEY_STEADY_MEMORY).apply();
    }

    static final String KEY_AUTOMATIC = "game_mode_automatic";
    /** Performance profile while game mode is on, -1 leaves it alone. */
    static final String KEY_PROFILE = "game_mode_profile";
    /** Hold the memory clock at its top speed while game mode is on. */
    static final String KEY_STEADY_MEMORY = "game_mode_steady_memory";

    // The performance profiles (CpuOverclock) take these and remember what to go back to
    static final String PROFILES_PACKAGE = "org.andr36oid.cpuoverclock";
    static final ComponentName PROFILES_TILE = new ComponentName(PROFILES_PACKAGE,
            PROFILES_PACKAGE + ".ProfileTileService");
    private static final String ACTION_SET_PROFILE = PROFILES_PACKAGE + ".action.SET_PROFILE";
    private static final String ACTION_RESTORE_PROFILE =
            PROFILES_PACKAGE + ".action.RESTORE_PROFILE";

    private static final String KEY_ACTIVE = "game_mode_active";
    /** Turned on by automatic mode rather than by hand, so leaving the game turns it off. */
    private static final String KEY_BY_AUTOMATIC = "game_mode_by_automatic";
    /** Do Not Disturb before, or 0 if game mode didn't change it. */
    private static final String KEY_SAVED_FILTER = "game_mode_saved_filter";
    /** Heads-up setting before, or -1 if game mode didn't change it. */
    private static final String KEY_SAVED_HEADS_UP = "game_mode_saved_heads_up";
    static final String KEY_TILE_ADDED = "game_mode_tile_added";

    private static final int FILTER = NotificationManager.INTERRUPTION_FILTER_PRIORITY;

    private GameMode() {
    }

    private static SharedPreferences prefs(Context context) {
        return Comfort.prefs(context);
    }

    static boolean isActive(Context context) {
        return prefs(context).getBoolean(KEY_ACTIVE, false);
    }

    static boolean isAutomatic(Context context) {
        return prefs(context).getBoolean(KEY_AUTOMATIC, false);
    }

    static boolean isOnByAutomatic(Context context) {
        return isActive(context) && prefs(context).getBoolean(KEY_BY_AUTOMATIC, false);
    }

    /**
     * Turns game mode on or off. {@code automatic} tells whether automatic mode does it; by
     * hand wins, so switching it on by hand in a game keeps it on after the game.
     */
    static void setActive(Context context, boolean on, boolean automatic) {
        final SharedPreferences prefs = prefs(context);
        // Off: nothing changes in games, Auto included
        if (on && automatic && OFF.equals(level(context))) return;
        if (on == isActive(context)) {
            if (on && !automatic) {
                prefs.edit().putBoolean(KEY_BY_AUTOMATIC, false).apply();
                android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.gamecomfort.launcher"), null);
            }
            return;
        }
        final NotificationManager nm = context.getSystemService(NotificationManager.class);
        final ContentResolver resolver = context.getContentResolver();
        final SharedPreferences.Editor edit = prefs.edit();
        if (on) {
            // A stricter Do Not Disturb the user already has stays as it is.
            final int filter = nm.getCurrentInterruptionFilter();
            if (filter == NotificationManager.INTERRUPTION_FILTER_ALL
                    || filter == NotificationManager.INTERRUPTION_FILTER_UNKNOWN) {
                nm.setInterruptionFilter(FILTER);
                edit.putInt(KEY_SAVED_FILTER, NotificationManager.INTERRUPTION_FILTER_ALL);
            } else {
                edit.putInt(KEY_SAVED_FILTER, 0);
            }
            final int headsUp = Settings.Global.getInt(resolver,
                    Settings.Global.HEADS_UP_NOTIFICATIONS_ENABLED, Settings.Global.HEADS_UP_ON);
            if (headsUp != Settings.Global.HEADS_UP_OFF) {
                Settings.Global.putInt(resolver, Settings.Global.HEADS_UP_NOTIFICATIONS_ENABLED,
                        Settings.Global.HEADS_UP_OFF);
                android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.gamecomfort.launcher"), null);
                edit.putInt(KEY_SAVED_HEADS_UP, headsUp);
            } else {
                edit.putInt(KEY_SAVED_HEADS_UP, -1);
            }
            edit.putBoolean(KEY_BY_AUTOMATIC, automatic);
            // The clocks are the level's, held in every game by the performance profiles; Game mode on by hand no
            // longer asks for a profile, which ended that hold for the game (FINDINGS X6).
        } else {
            // Put things back, unless the user changed them in the meantime.
            final int savedFilter = prefs.getInt(KEY_SAVED_FILTER, 0);
            if (savedFilter != 0 && nm.getCurrentInterruptionFilter() == FILTER) {
                nm.setInterruptionFilter(savedFilter);
            }
            final int savedHeadsUp = prefs.getInt(KEY_SAVED_HEADS_UP, -1);
            if (savedHeadsUp >= 0 && Settings.Global.getInt(resolver,
                    Settings.Global.HEADS_UP_NOTIFICATIONS_ENABLED, -1)
                    == Settings.Global.HEADS_UP_OFF) {
                Settings.Global.putInt(resolver, Settings.Global.HEADS_UP_NOTIFICATIONS_ENABLED,
                        savedHeadsUp);
                android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.gamecomfort.launcher"), null);
            }
            // Ends a profile or memory hold an older Game mode asked for; does nothing otherwise
            context.sendBroadcast(new Intent(ACTION_RESTORE_PROFILE).setPackage(PROFILES_PACKAGE));
            edit.remove(KEY_SAVED_FILTER).remove(KEY_SAVED_HEADS_UP)
                    .putBoolean(KEY_BY_AUTOMATIC, false);
        }
        edit.putBoolean(KEY_ACTIVE, on).apply();
        android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.gamecomfort.launcher"), null);
        updateTile(context);
    }

    /**
     * Tells SystemUI to ask the tile for its state. It is an active tile, so SystemUI doesn't
     * ask by itself.
     */
    static void updateTile(Context context) {
        TileService.requestListeningState(context,
                new ComponentName(context, GameModeTileService.class));
    }

    /** Puts the tile into Quick Settings once, the user may remove it afterwards. */
    static void addTileOnce(Context context) {
        final SharedPreferences prefs = prefs(context);
        if (prefs.getBoolean(KEY_TILE_ADDED, false)) {
            return;
        }
        addTile(context, new ComponentName(context, GameModeTileService.class));
        prefs.edit().putBoolean(KEY_TILE_ADDED, true).apply();
    }

    /** Adds a tile at the end of Quick Settings, unless it is there already. */
    static void addTile(Context context, ComponentName tile) {
        final ContentResolver resolver = context.getContentResolver();
        final String spec = "custom(" + tile.flattenToShortString() + ")";
        String tiles = Settings.Secure.getString(resolver, Settings.Secure.QS_TILES);
        if (TextUtils.isEmpty(tiles)) {
            // Unset means the default tiles, which SystemUI expands "default" to.
            tiles = "default";
        }
        if (!Arrays.asList(tiles.split(",")).contains(spec)) {
            Settings.Secure.putString(resolver, Settings.Secure.QS_TILES, tiles + "," + spec);
        }
    }
}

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
    private static boolean sTurboEnabled;
    static final String TURBO = "andr36oid_game_turbo";
    static final String AFFINITY = "andr36oid_game_affinity";

    /** Independent of notification game mode: only the actual foreground game owns clocks. */
    static void foreground(Context context, String pkg, boolean game) {
        String target = game && pkg != null ? pkg : "";
        boolean turbo = Settings.Global.getInt(context.getContentResolver(), TURBO, 1) != 0;
        String stamp = target + ":" + turbo + ":" + Settings.Global.getInt(context.getContentResolver(), AFFINITY, 0);
        if (stamp.equals(sTuningStamp)) return;
        boolean migrate = sTuningStamp != null && turbo != sTurboEnabled
                && !target.isEmpty() && isOnByAutomatic(context);
        if (migrate && turbo) {
            // Stop the old temporary owner before restoring legacy automatic
            // game-mode clocks; Turbo then snapshots the actual prior state.
            context.sendBroadcast(new Intent(ACTION_RESTORE_PROFILE).setPackage(PROFILES_PACKAGE)
                    .putExtra("foreground_game", true));
            context.sendBroadcast(new Intent(ACTION_RESTORE_PROFILE).setPackage(PROFILES_PACKAGE));
        }
        sTuningStamp = stamp;
        sTurboEnabled = turbo;
        context.sendBroadcast(new Intent(target.isEmpty() ? ACTION_RESTORE_PROFILE : ACTION_SET_PROFILE)
                .setPackage(PROFILES_PACKAGE).putExtra("foreground_game", true)
                .putExtra("game_package", target));
        if (migrate && !turbo) requestLegacyClocks(context);
    }

    private static void requestLegacyClocks(Context context) {
        final SharedPreferences preferences = prefs(context);
        final int profile = Integer.parseInt(preferences.getString(KEY_PROFILE, "-1"));
        final boolean memory = preferences.getBoolean(KEY_STEADY_MEMORY, true);
        if (profile >= 0 || memory) context.sendBroadcast(new Intent(ACTION_SET_PROFILE)
                .setPackage(PROFILES_PACKAGE).putExtra("profile", profile).putExtra("hold_memory", memory));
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
            final int profile = Integer.parseInt(prefs.getString(KEY_PROFILE, "-1"));
            final boolean steadyMemory = prefs.getBoolean(KEY_STEADY_MEMORY, true);
            if ((profile >= 0 || steadyMemory) && !(automatic
                    && Settings.Global.getInt(resolver, TURBO, 1) != 0)) {
                // -1 leaves the profile alone, the memory hold still applies
                context.sendBroadcast(new Intent(ACTION_SET_PROFILE)
                        .setPackage(PROFILES_PACKAGE).putExtra("profile", profile)
                        .putExtra("hold_memory", steadyMemory));
            }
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
            // Does nothing if game mode didn't change the profile or hold the memory clock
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

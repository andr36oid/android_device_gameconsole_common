package org.andr36oid.gamecomfort;

/**
 * Save on sleep and at 5 % battery (owner pick 2026-12-13), the plain part. The RetroArch on the console has
 * no network commands, so the save is RetroArch's own save state buttons, pressed for the player: the hotkey
 * button held, then the save button. Values are Android key codes from retroarch.cfg.
 */
final class SleepSaveRules {
    private SleepSaveRules() {
    }

    /** {hotkey, save} or {save} when no hotkey button is set; null when no key saves. */
    static int[] saveKeys(String cfg) {
        final int save = key(cfg, "input_save_state_btn");
        if (save < 0) return null;
        final int hotkey = key(cfg, "input_enable_hotkey_btn");
        return hotkey < 0 ? new int[] {save} : new int[] {hotkey, save};
    }

    /** How long Quick Switch waits for the game to be in front again after the switcher stepped aside. */
    static final long GAME_BACK_WAIT_MS = 2000;

    /** Quick Switch: the game that was playing is the focused top task again, so the save buttons reach it. */
    static boolean gameBack(int topTask, String topPackage, String topClass, int gameTask, String gamePackage) {
        return topTask == gameTask && gamePackage != null && gamePackage.equals(topPackage)
                && "com.retroarch.browser.retroactivity.RetroActivityFuture".equals(topClass);
    }

    /** At 5 % or less on battery, once per discharge. */
    static boolean batterySave(int level, boolean charging, boolean done) {
        return level >= 0 && level <= 5 && !charging && !done;
    }

    /**
     * The Android key code of RetroArch's keyboard save key (input_save_state, "f2" by default), -1 for none or a
     * name we do not map. Injected pad presses never reach RetroArch's hotkeys, its keyboard keys do (R36XX,
     * 2026-12-13), so this one is pressed first.
     */
    static int keyboardSaveKey(String cfg) {
        final String v = value(cfg, "input_save_state");
        if (v == null) return -1;
        final String n = v.toLowerCase(java.util.Locale.ROOT);
        if (n.matches("f([1-9]|1[0-2])")) return 131 + Integer.parseInt(n.substring(1)) - 1; // KEYCODE_F1 = 131
        if (n.matches("[a-z]")) return 29 + (n.charAt(0) - 'a'); // KEYCODE_A = 29
        if (n.matches("num[0-9]")) return 7 + (n.charAt(3) - '0'); // KEYCODE_0 = 7
        return -1;
    }

    /** A setting's text, null when it is missing. The last line wins, like in RetroArch. */
    private static String value(String cfg, String name) {
        String found = null;
        if (cfg == null) return null;
        for (String line : cfg.split("\n")) {
            final String s = line.trim();
            if (!s.startsWith(name)) continue;
            final String rest = s.substring(name.length()).trim();
            if (!rest.startsWith("=")) continue;
            found = rest.substring(1).trim().replace("\"", "").trim();
        }
        return found;
    }

    /** The key code a setting holds, -1 for none, a hat or an axis. The last line wins, like in RetroArch. */
    private static int key(String cfg, String name) {
        int found = -1;
        if (cfg == null) return found;
        for (String line : cfg.split("\n")) {
            final String s = line.trim();
            if (!s.startsWith(name)) continue;
            final String rest = s.substring(name.length()).trim();
            if (!rest.startsWith("=")) continue;
            final String v = rest.substring(1).trim().replace("\"", "").trim();
            try {
                final int k = Integer.parseInt(v);
                found = k > 0 ? k : -1;
            } catch (NumberFormatException e) {
                found = -1;
            }
        }
        return found;
    }
}

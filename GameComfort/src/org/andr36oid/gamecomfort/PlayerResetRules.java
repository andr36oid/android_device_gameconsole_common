package org.andr36oid.gamecomfort;

/** Reset one player's settings to ours, saves kept (owner pick 2026-12-13): the requests Yasaburo may make. */
final class PlayerResetRules {
    private PlayerResetRules() {
    }

    /** "retroarch-core:&lt;core file&gt;" (as Yasaburo's players name it, e.g. snes9x) or "ppsspp". */
    static boolean valid(String player) {
        return player != null && (player.equals("ppsspp") || player.matches("retroarch-core:[a-z0-9_]{1,60}"));
    }

    /** The apps to stop first, so none writes its old settings back on the way out. */
    static String[] packages(String player) {
        return "ppsspp".equals(player) ? new String[] {"org.ppsspp.ppsspp", "org.ppsspp.ppsspp.v2"}
                : new String[] {"com.retroarch"};
    }
}

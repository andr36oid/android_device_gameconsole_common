package org.andr36oid.gamecomfort;

/**
 * Wi-Fi off in games (optional, Settings > Game mode). Turns Wi-Fi off while a game is in front and
 * back on when it leaves, but only Wi-Fi it turned off itself: Wi-Fi the player switched off stays
 * off, and Wi-Fi the player switches on during a game is left alone. Never while Remote Control,
 * Cast or the console's hotspot need it. Plain Java, tested on the build host.
 */
final class GameWifi {

    enum Action { NONE, TURN_OFF, TURN_ON, FORGET }

    private GameWifi() {
    }

    static Action decide(boolean settingOn, boolean gameInFront, boolean wifiOn, boolean turnedOffByUs,
            boolean keepOn) {
        if (turnedOffByUs) {
            if (wifiOn) return Action.FORGET;               // the player turned it on again
            if (!gameInFront || !settingOn || keepOn) return Action.TURN_ON;
            return Action.NONE;
        }
        if (settingOn && gameInFront && wifiOn && !keepOn) return Action.TURN_OFF;
        return Action.NONE;
    }
}

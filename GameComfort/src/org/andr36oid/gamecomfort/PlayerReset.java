package org.andr36oid.gamecomfort;

import android.app.ActivityManager;
import android.content.Context;
import android.os.SystemClock;
import android.os.SystemProperties;
import android.util.Log;

/** Stops the player, then has the root setup job (gameconsole-player-reset) put our settings back. */
final class PlayerReset {
    private static final String TAG = "GameComfort";
    private static final long WAIT_MS = 30000;

    private PlayerReset() {
    }

    /** "done", "error" or "timeout". Blocks up to 30 s: call it off the main thread. */
    static synchronized String run(Context context, String player) {
        if (!PlayerResetRules.valid(player)) return "error";
        final ActivityManager am = context.getSystemService(ActivityManager.class);
        for (String pkg : PlayerResetRules.packages(player)) am.forceStopPackage(pkg);
        final String token = Long.toString(SystemClock.elapsedRealtimeNanos());
        SystemProperties.set("sys.andr36oid.player_reset_request", token + ":" + player);
        SystemProperties.set("ctl.start", "gameconsole-player-reset");
        final long end = SystemClock.elapsedRealtime() + WAIT_MS;
        while (SystemClock.elapsedRealtime() < end) {
            final String reply = SystemProperties.get("sys.andr36oid.player_reset_result", "");
            if (reply.startsWith(token + ":")) {
                final String result = reply.substring(token.length() + 1);
                Log.i(TAG, "Player reset " + player + ": " + result);
                return result;
            }
            SystemClock.sleep(100);
        }
        Log.w(TAG, "Player reset " + player + ": no answer");
        return "timeout";
    }
}

package org.andr36oid.gamecomfort;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.Looper;

/** RetroArch couldn't load a game and was closed (NativeMainWatch in the system server): says so over the launcher. */
public final class GameNotLoadedReceiver extends BroadcastReceiver {

    private static final long SHOW_MS = 12000;
    private static final long AGAIN_MS = 2000;

    private static Banner sBanner;

    @Override
    public void onReceive(Context context, Intent intent) {
        final String name = GameText.name(intent.getStringExtra("file"));
        if (name == null) return;
        final String set = GameText.set(intent.getStringExtra("core"));
        final Context app = context.getApplicationContext();
        show(app, set == null ? app.getString(R.string.game_not_loaded, name)
                : app.getString(R.string.game_not_loaded_arcade, name, set), 5);
    }

    private static void show(Context app, String text, int tries) {
        if (sBanner == null) sBanner = new Banner(app);
        if (!sBanner.showHint(app.getDrawable(R.drawable.ic_game_not_loaded), text, SHOW_MS)
                && tries > 1) {
            // the line about the game before is still up
            new Handler(Looper.getMainLooper()).postDelayed(
                    () -> show(app, text, tries - 1), AGAIN_MS);
        }
    }
}

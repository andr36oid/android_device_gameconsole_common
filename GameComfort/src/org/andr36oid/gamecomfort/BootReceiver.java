package org.andr36oid.gamecomfort;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/**
 * Starts the background service after a restart. The first time, also puts the game mode and
 * Continue tiles into Quick Settings.
 */
public class BootReceiver extends BroadcastReceiver {

    @Override
    public void onReceive(Context context, Intent intent) {
        final String action = intent.getAction();
        if ("org.andr36oid.gamecomfort.REFRESH_ENTRIES".equals(action)) {
            BootChecks.refreshEntries(context);
            return;
        }
        if (Intent.ACTION_LOCKED_BOOT_COMPLETED.equals(action)) {
            BootChecks.runEntries(context);
            return;
        }
        if (Intent.ACTION_BOOT_COMPLETED.equals(action)) {
            BootChecks.run(context);
            BootChecks.step("comfort", () -> {
                // Capture before Comfort starts watching foreground transitions.
                final boolean gameOpen = Continue.wasGameOpen(context);
                Comfort.update(context, new Intent(context, ComfortService.class)
                        .putExtra(ComfortService.EXTRA_AFTER_BOOT, true)
                        .putExtra(ComfortService.EXTRA_GAME_WAS_OPEN, gameOpen));
            });
            BootChecks.step("game tile", () -> GameMode.addTileOnce(context));
            BootChecks.step("continue tile", () -> Continue.addTileOnce(context));
        }
    }
}

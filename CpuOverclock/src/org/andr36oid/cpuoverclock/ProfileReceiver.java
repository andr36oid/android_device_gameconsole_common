package org.andr36oid.cpuoverclock;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/**
 * Applies the saved profile after boot and puts its tile into Quick Settings the first time.
 * Switched off while the profile is Balanced without a speed cap (see BootStart).
 */
public class ProfileReceiver extends BroadcastReceiver {

    @Override
    public void onReceive(Context context, Intent intent) {
        if (!Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())) {
            return;
        }
        final PerformanceProfiles profiles = new PerformanceProfiles(context);
        ProfileCommandReceiver.clearMemoryHold(context);
        // GPU and memory speeds the player kept for every boot, with their guard
        GpuRamOverclock.restoreAtBoot(context);
        profiles.apply();
        profiles.addTileOnce();
        if (profiles.getCpuCap() > 0) {
            // The console starts without the overclock, so the tile may have to show the cap
            PerformanceProfiles.updateTile(context);
        }
    }
}

package org.andr36oid.statuslight;

import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;

/** Shows the Settings entry only on consoles whose DTB has the status LED. */
public class BootReceiver extends BroadcastReceiver {

    @Override
    public void onReceive(Context context, Intent intent) {
        if (!Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())
                && !Intent.ACTION_LOCKED_BOOT_COMPLETED.equals(intent.getAction())) return;
        final ComponentName entry = new ComponentName(context, StatusLightActivity.class);
        final int state = (Led.present() || shownByUser(context, entry)) ? PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                : PackageManager.COMPONENT_ENABLED_STATE_DISABLED;
        final PackageManager pm = context.getPackageManager();
        if (pm.getComponentEnabledSetting(entry) != state) {
            pm.setComponentEnabledSetting(entry, state, PackageManager.DONT_KILL_APP);
        }
    }

    // The recovery list is authoritative even when this app's legacy checker runs.
    private static boolean shownByUser(Context context, ComponentName entry) {
        try {
            final String raw = android.provider.Settings.Global.getString(
                    context.getContentResolver(), "andr36oid_shown_entries");
            if (raw == null) return false;
            for (String value : raw.split(",")) {
                final String name = value.trim();
                if (name.equals(entry.flattenToString())
                        || name.equals(entry.flattenToShortString())) return true;
            }
            return false;
        } catch (RuntimeException e) {
            android.util.Log.w("ShownSettingsEntries", "Cannot read entry override", e);
            return true; // Never undo an override while the store is unavailable.
        }
    }
}

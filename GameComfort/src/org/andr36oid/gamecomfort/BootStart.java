package org.andr36oid.gamecomfort;

import android.content.ComponentName;
import android.content.Context;
import android.content.pm.PackageManager;

/** The receiver also owns hardware entry checks and must always remain available. */
final class BootStart {

    private BootStart() {
    }

    static void set(Context context, boolean needed) {
        final PackageManager pm = context.getPackageManager();
        final ComponentName receiver = new ComponentName(context, BootReceiver.class);
        final int state = PackageManager.COMPONENT_ENABLED_STATE_DEFAULT;
        if (pm.getComponentEnabledSetting(receiver) != state) {
            pm.setComponentEnabledSetting(receiver, state, PackageManager.DONT_KILL_APP);
        }
    }
}

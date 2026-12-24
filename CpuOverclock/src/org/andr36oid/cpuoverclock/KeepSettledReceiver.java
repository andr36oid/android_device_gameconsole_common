package org.andr36oid.cpuoverclock;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Five minutes after a start that put kept GPU or memory speeds back (GpuRamOverclock.restoreAtBoot). */
public class KeepSettledReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        GpuRamOverclock.settled(context);
    }
}

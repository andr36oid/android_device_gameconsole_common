package org.andr36oid.subsystemsetup;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Entry-only refresh, independent of optional or self-disabled boot receivers. */
public final class EntryRefreshReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        if (!"org.andr36oid.gamecomfort.REFRESH_ENTRIES".equals(intent.getAction())) return;
        BootReceiver.refreshEntry(context);
    }
}

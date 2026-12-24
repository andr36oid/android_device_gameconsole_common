package org.andr36oid.gamecomfort;

import android.app.job.JobScheduler;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;

/**
 * Save backup keeps its two jobs with Android across restarts, so its start receiver is off
 * while both exist (Schedule.update in that app). This start check, in a process that runs at
 * every start anyway, switches the receiver on again and runs it when a job went missing.
 * Job IDs are per UID; every android.uid.system app shares one, so this sees that app's jobs.
 */
final class HelperJobs {
    private static final String SAVE_BACKUP = "org.andr36oid.savebackup";
    private static final int[] SAVE_BACKUP_JOBS = {3621, 3622};

    private HelperJobs() {}

    static void run(Context context) {
        final Context app;
        try {
            app = context.createPackageContext(SAVE_BACKUP, 0);
        } catch (PackageManager.NameNotFoundException e) {
            return; // not in this build
        }
        if (!app.getSharedPreferences(SAVE_BACKUP + "_preferences", Context.MODE_PRIVATE)
                .getBoolean("auto", true)) return;
        final JobScheduler jobs = context.getSystemService(JobScheduler.class);
        for (int id : SAVE_BACKUP_JOBS) {
            if (jobs.getPendingJob(id) == null) {
                restart(context, new ComponentName(SAVE_BACKUP, SAVE_BACKUP + ".BootReceiver"));
                return;
            }
        }
    }

    /** An enabled receiver gets this start's broadcast anyway; a disabled one is switched on and run. */
    private static void restart(Context context, ComponentName receiver) {
        final PackageManager pm = context.getPackageManager();
        if (pm.getComponentEnabledSetting(receiver)
                != PackageManager.COMPONENT_ENABLED_STATE_DISABLED) return;
        pm.setComponentEnabledSetting(receiver, PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
                PackageManager.DONT_KILL_APP);
        context.sendBroadcast(new Intent(Intent.ACTION_BOOT_COMPLETED).setComponent(receiver));
    }
}

package org.andr36oid.savebackup;

import android.app.job.JobInfo;
import android.app.job.JobScheduler;
import android.content.ComponentName;
import android.content.Context;

/**
 * The two automatic jobs:
 * <ul>
 * <li>daily: while charging, once a day (24 hours after the last full backup or check). If the
 *     console isn't charging then, it runs as soon as it's plugged in.</li>
 * <li>session: about every 30 minutes while the console is awake, looks whether an emulator
 *     was closed since the last look and backs up if so. Looking costs nothing but a query
 *     of the app usage events. It is a one-shot job scheduled again after each run: a
 *     periodic job has a deadline, and JobScheduler wakes a sleeping console for every
 *     deadline. Games are only closed while the screen is on, so nothing is missed.</li>
 * </ul>
 * Both skip the backup when nothing changed (the engine checks sizes and times). The
 * session run leaves save states over 16 MB out (Engine.SESSION_STATE_MAX); the daily run
 * takes them, and so does a session run when the last whole backup is over a day old.
 */
final class Schedule {

    // Job IDs are per UID, and every android.uid.system app shares one (the other andr36oid apps, LineageParts), so each app keeps to its own range
    static final int JOB_DAILY = 3621;
    static final int JOB_SESSION = 3622;
    static final long DAY_MS = 24 * 60 * 60 * 1000L;
    private static final long SESSION_PERIOD_MS = 30 * 60 * 1000L;
    /** When a daily run failed or couldn't start, try again after this. */
    static final long RETRY_MS = 30 * 60 * 1000L;

    private Schedule() {
    }

    /** Schedules or cancels the jobs to match the switch. */
    static void update(Context c) {
        final JobScheduler js = c.getSystemService(JobScheduler.class);
        if (!Prefs.auto(c)) {
            BootStart.set(c, false);
            js.cancel(JOB_DAILY);
            js.cancel(JOB_SESSION);
            return;
        }
        daily(c, 0);
        final JobInfo pending = js.getPendingJob(JOB_SESSION);
        // also replaces the periodic job of older versions
        if (pending == null || pending.isPeriodic()) session(c);
        // Android keeps both jobs across restarts (persisted), and each run schedules the next
        // and checks the other (BackupJobService). The start receiver is only needed until
        // they are there; GameComfort's start check switches it on again if one goes missing.
        BootStart.set(c, !scheduled(js));
    }

    /** Both jobs are waiting with Android. */
    static boolean scheduled(JobScheduler js) {
        return js.getPendingJob(JOB_DAILY) != null && js.getPendingJob(JOB_SESSION) != null;
    }

    /** Called from each run: puts the other job back if it went missing. */
    static void other(Context c, int running) {
        if (!Prefs.auto(c)) return;
        final JobScheduler js = c.getSystemService(JobScheduler.class);
        if (running == JOB_DAILY && js.getPendingJob(JOB_SESSION) == null) session(c);
        if (running == JOB_SESSION && js.getPendingJob(JOB_DAILY) == null) daily(c, 0);
    }

    /** The next look for a closed game, in about 30 minutes of awake time. */
    static void session(Context c) {
        if (!Prefs.auto(c)) return;
        c.getSystemService(JobScheduler.class).schedule(
                new JobInfo.Builder(JOB_SESSION, component(c))
                        .setMinimumLatency(SESSION_PERIOD_MS)
                        .setRequiresBatteryNotLow(true)
                        .setPersisted(true)
                        .build());
    }

    /**
     * The next daily run: 24 hours after the last check, whenever charging, but not sooner
     * than {@code atLeast} (a retry after a failed or busy run).
     */
    static void daily(Context c, long atLeast) {
        if (!Prefs.auto(c)) return;
        // everything backed up, big save states too (after-game runs leave those out)
        final long last = Helper.last().full;
        long wait = last > 0
                ? Math.max(0, Math.min(DAY_MS, last + DAY_MS - System.currentTimeMillis())) : 0;
        wait = Math.max(wait, atLeast);
        c.getSystemService(JobScheduler.class).schedule(
                new JobInfo.Builder(JOB_DAILY, component(c))
                        .setRequiresCharging(true)
                        .setMinimumLatency(wait)
                        .setPersisted(true)
                        .build());
    }

    private static ComponentName component(Context c) {
        return new ComponentName(c, BackupJobService.class);
    }
}

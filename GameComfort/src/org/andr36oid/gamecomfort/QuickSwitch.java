package org.andr36oid.gamecomfort;

import android.app.ActivityManager;
import android.content.Context;
import android.os.Bundle;
import android.os.SystemClock;

import org.andr36oid.gamecomfort.resume.RetroArch;

import java.util.List;
import java.util.UUID;

final class QuickSwitch {
    static final String LAUNCHER = "org.andr36oid.yasaburo";
    private static final long SESSION_MS = 5 * 60_000;
    // RetroArch takes a few frames to run again once it is in front
    private static final long RESUME_GRACE_MS = 300;

    private static Session sSession;
    private static String sRecordedPackage;
    private static String sRecordedPlayer;
    private static long sRecordedAt;

    private static final class Session {
        final int taskId;
        final int userId;
        final String pkg;
        final String token = UUID.randomUUID().toString();
        final long expires = SystemClock.elapsedRealtime() + SESSION_MS;

        Session(ActivityManager.RunningTaskInfo task) {
            taskId = task.taskId;
            userId = task.userId;
            pkg = task.topActivity.getPackageName();
        }
    }

    private QuickSwitch() { }

    static synchronized void recordPlayer(String pkg, String player) {
        if (pkg != null && !pkg.isEmpty() && pkg.length() <= 255
                && player != null && !player.isEmpty() && player.length() <= 255) {
            sRecordedPackage = pkg;
            sRecordedPlayer = player;
            sRecordedAt = SystemClock.elapsedRealtime();
        }
    }

    static synchronized String playerId(String pkg) {
        return pkg.equals(sRecordedPackage) ? sRecordedPlayer : pkg;
    }

    static synchronized String playerIdSince(String pkg, long since) {
        return sRecordedAt >= since ? playerId(pkg) : pkg;
    }

    static synchronized Bundle active(Context context) {
        final List<ActivityManager.RunningTaskInfo> tasks = tasks(context, 1);
        if (tasks.isEmpty()) return null;
        final ActivityManager.RunningTaskInfo task = tasks.get(0);
        if (task.topActivity == null || task.userId != context.getUserId()) return null;
        final String pkg = task.topActivity.getPackageName();
        if (!new Games(context).isGame(pkg) || LAUNCHER.equals(pkg)) return null;

        sSession = new Session(task);

        final Bundle result = new Bundle();
        result.putString("active_package", pkg);
        result.putString("player_id", playerId(pkg));
        result.putString("save_token", sSession.token);
        return result;
    }

    static String save(Context context, String token) {
        final Session session;
        synchronized (QuickSwitch.class) {
            if (sSession == null || !sSession.token.equals(token)) return "expired";
            session = sSession;
            sSession = null;
        }
        if (SystemClock.elapsedRealtime() >= session.expires) return "expired";
        if (!RetroArch.PACKAGE.equals(session.pkg)) return "unsupported";
        // The bundled RetroArch has no network commands: the save is its save buttons, which reach it only as the
        // focused window. The switcher has stepped aside; wait for the game to be on top again (2026-12-13).
        final long until = SystemClock.elapsedRealtime() + SleepSaveRules.GAME_BACK_WAIT_MS;
        while (!gameBack(context, session)) {
            if (SystemClock.elapsedRealtime() >= until) return "expired";
            SystemClock.sleep(50);
        }
        SystemClock.sleep(RESUME_GRACE_MS);
        if (!SleepSave.save(context, "quick switch")) return "unavailable";
        SystemClock.sleep(SleepSave.WRITE_MS);
        return "sent";
    }

    private static boolean gameBack(Context context, Session session) {
        final List<ActivityManager.RunningTaskInfo> tasks = tasks(context, 1);
        if (tasks.isEmpty() || tasks.get(0).topActivity == null) return false;
        final ActivityManager.RunningTaskInfo top = tasks.get(0);
        return top.userId == session.userId && SleepSaveRules.gameBack(top.taskId,
                top.topActivity.getPackageName(), top.topActivity.getClassName(), session.taskId, session.pkg);
    }

    private static List<ActivityManager.RunningTaskInfo> tasks(Context context, int limit) {
        return context.getSystemService(ActivityManager.class).getRunningTasks(limit);
    }
}

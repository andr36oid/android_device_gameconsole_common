package org.andr36oid.gamecomfort;

import android.app.ActivityManager;
import android.app.ActivityTaskManager;
import android.app.TaskStackListener;
import android.content.ComponentName;
import android.content.Context;
import android.database.ContentObserver;
import android.provider.Settings;
import android.os.Handler;
import android.os.Looper;
import android.os.RemoteException;
import android.util.Log;

import java.util.List;

/**
 * Watches the app in front. Continue playing: remembers the last game, and looks up which
 * game it ran when it leaves the front (the emulator has written its files by then) and a
 * little while after it came to the front. Automatic game mode: on while a game is in front,
 * off again when something else comes to the front. Only acts when the app in front changes,
 * so switching game mode by hand in the middle of a game sticks until the next app switch.
 */
final class GameWatcher {

    private static final String TAG = "GameComfort";
    /** Task changes come in bursts while an app starts, look once it has settled. */
    private static final long SETTLE_MS = 300;
    /** RetroArch writes its history once the game has loaded; big games take a while */
    private static final long LOOK_UP_AFTER_START_MS = 20000;

    private final Context mContext;
    private final Handler mHandler = new Handler(Looper.getMainLooper());
    private final Games mGames;
    private final BrightnessRules mBrightness;
    private final BatteryForecast mBatteryForecast;
    private String mForeground;
    private boolean mRunning;

    private final ContentObserver mTuningSettings = new ContentObserver(mHandler) {
        @Override public void onChange(boolean selfChange) { if (mRunning) mHandler.post(mCheck); }
    };

    private final Runnable mCheck = this::check;
    private final Runnable mLookUp = this::lookUp;
    private boolean mGameInFront;

    private final TaskStackListener mListener = new TaskStackListener() {
        @Override
        public void onTaskStackChanged() {
            // Restore immediately on the guest launch UI, before the normal settle delay.
            mHandler.post(() -> {
                if (mRunning) {
                    String pkg = foregroundPackage();
                    mBrightness.taskChanged(pkg);
                    GameMode.foreground(mContext, pkg, mGames.isGame(pkg));
                }
            });
            // On a binder thread
            mHandler.removeCallbacks(mCheck);
            mHandler.postDelayed(mCheck, SETTLE_MS);
        }

        // A game closed by force-stop (the HOME + START rescue, a crash) only removes its task: the launcher is
        // already under it, so no stack change follows (2026-12-13, Wi-Fi off in games stayed off)
        @Override
        public void onTaskRemoved(int taskId) {
            mHandler.removeCallbacks(mCheck);
            mHandler.postDelayed(mCheck, SETTLE_MS);
        }

        @Override
        public void onTaskMovedToFront(ActivityManager.RunningTaskInfo taskInfo) {
            mHandler.removeCallbacks(mCheck);
            mHandler.postDelayed(mCheck, SETTLE_MS);
        }
    };

    GameWatcher(Context context, BatteryForecast batteryForecast) {
        mContext = context;
        mBatteryForecast = batteryForecast;
        mGames = new Games(context);
        mBrightness = new BrightnessRules(context);
    }

    void start() {
        if (mRunning) {
            mHandler.removeCallbacks(mCheck);
            mHandler.post(mCheck);
            return;
        }
        try {
            ActivityTaskManager.getService().registerTaskStackListener(mListener);
            mRunning = true;
            mContext.getContentResolver().registerContentObserver(Settings.Global.getUriFor(GameMode.TURBO), false, mTuningSettings);
            mContext.getContentResolver().registerContentObserver(Settings.Global.getUriFor(GameMode.AFFINITY), false, mTuningSettings);
            mContext.getContentResolver().registerContentObserver(Settings.Global.getUriFor(GameWifiSwitch.SETTING), false, mTuningSettings);
            mForeground = null;
            mHandler.post(mCheck);
        } catch (RemoteException e) {
            Log.e(TAG, "Couldn't watch the apps in front", e);
        }
    }

    void stop() {
        mBrightness.stop();
        GameMode.foreground(mContext, null, false);
        if (!mRunning) {
            return;
        }
        mRunning = false;
        mContext.getContentResolver().unregisterContentObserver(mTuningSettings);
        mHandler.removeCallbacks(mCheck);
        mHandler.removeCallbacks(mLookUp);
        try {
            ActivityTaskManager.getService().unregisterTaskStackListener(mListener);
        } catch (RemoteException e) {
            // system_server is gone, nothing to unregister from
        }
    }

    private void check() {
        if (!mRunning) {
            return;
        }
        final String pkg = foregroundPackage();
        final boolean game = mGames.isGame(pkg);
        mBrightness.foreground(pkg);
        GameMode.foreground(mContext, pkg, game);
        mBatteryForecast.foreground(pkg, game);
        if (!mContext.getPackageName().equals(pkg)) GameWifiSwitch.update(mContext, game);
        // Our own screens (Continue, Game mode) come and go on top of the game; they don't
        // count as leaving it
        if (pkg == null || pkg.equals(mForeground) || pkg.equals(mContext.getPackageName())) {
            return;
        }
        final boolean first = mForeground == null;
        mForeground = pkg;
        Continue.onForeground(mContext, pkg, game);
        mHandler.removeCallbacks(mLookUp);
        if (game) {
            mHandler.postDelayed(mLookUp, LOOK_UP_AFTER_START_MS);
        } else if (mGameInFront) {
            mHandler.post(mLookUp);
        }
        final boolean fromGame = mGameInFront;
        mGameInFront = game;
        // A game opened from home or another app, not a switch between games
        if (game && !fromGame && !first && BackgroundApps.isOn(mContext)) {
            BackgroundApps.closeForGame(mContext, pkg);
        }

        if (!GameMode.isAutomatic(mContext)) {
            return;
        }
        if (game) {
            if (!GameMode.isActive(mContext)) {
                GameMode.setActive(mContext, true, true);
            }
        } else if (GameMode.isOnByAutomatic(mContext)) {
            GameMode.setActive(mContext, false, true);
        }
    }

    private void lookUp() {
        Continue.refreshSoon(mContext);
    }

    private String foregroundPackage() {
        // The system user sees every task, not just its own.
        final List<ActivityManager.RunningTaskInfo> tasks =
                mContext.getSystemService(ActivityManager.class).getRunningTasks(1);
        if (tasks == null || tasks.isEmpty()) {
            return null;
        }
        final ComponentName top = tasks.get(0).topActivity;
        return top != null ? top.getPackageName() : null;
    }
}

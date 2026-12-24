package org.andr36oid.gamecomfort;

import android.app.ActivityManager;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.BatteryManager;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;

/**
 * Runs in the background and does nothing but wait for broadcasts. Low battery warning:
 * watches the charge level the fuel gauge reports and shows the banner once per threshold
 * while on battery. Continue playing and automatic game mode: watch which app is in front.
 * After a restart, optionally opens the game that was open when the console went off.
 */
public class ComfortService extends Service {

    static final String EXTRA_AFTER_BOOT = "after_boot";
    static final String EXTRA_GAME_WAS_OPEN = "game_was_open";
    /** Lets the home screen come up and settle first */
    private static final long CONTINUE_AFTER_BOOT_MS = 10000;
    /**
     * A minute after every start Android has the permission controller look at all apps, and it
     * stays in memory afterwards (20 MB). By then it is done.
     */
    private static final long CLOSE_PERMISSIONS_MS = 120000;

    private final Handler mHandler = new Handler(Looper.getMainLooper());

    private Banner mBanner;
    private NoteBanner mNoteBanner;
    private FirstStartNote mFirstStartNote;
    private GameWatcher mGameWatcher;
    private BatteryForecast mBatteryForecast;
    private boolean mWatchingBattery;
    /** Level to warn about once the screen comes on, -1 for none. */
    private int mPendingPercent = -1;

    private final BroadcastReceiver mBatteryReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            onBattery(intent);
        }
    };

    private final BroadcastReceiver mScreenReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            final boolean interactive = Intent.ACTION_SCREEN_ON.equals(intent.getAction());
            mBatteryForecast.screen(interactive);
            if (interactive && mPendingPercent >= 0) {
                showWarning(mPendingPercent);
                mPendingPercent = -1;
            }
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        // START_STICKY can recreate this process without another boot receiver.
        BatteryBootCheck.start(this);
        mBanner = new Banner(this);
        mNoteBanner = new NoteBanner(this, mBanner);
        mNoteBanner.start();
        mFirstStartNote = new FirstStartNote(this, mBanner);
        mFirstStartNote.start();
        mBatteryForecast = new BatteryForecast(this);
        mGameWatcher = new GameWatcher(this, mBatteryForecast);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (!Comfort.isServiceNeeded(this)) {
            stopSelf();
            return START_NOT_STICKY;
        }
        watchBattery(true);
        if (!Comfort.isBatteryWarningOn(this)) {
            mPendingPercent = -1;
            mBanner.hide();
        }
        // Refresh brightness rules even when the watched task has not changed.
        mGameWatcher.start();
        if (intent != null && intent.getBooleanExtra(EXTRA_AFTER_BOOT, false)) {
            // Only when nothing uses it: this leaves alone what is open or has a service at work
            mHandler.postDelayed(() -> getSystemService(ActivityManager.class)
                    .killBackgroundProcesses("com.android.permissioncontroller"),
                    CLOSE_PERMISSIONS_MS);
            if (intent.getBooleanExtra(EXTRA_GAME_WAS_OPEN, false) && Continue.isOnBoot(this)) {
                mHandler.postDelayed(this::continueAfterBoot, CONTINUE_AFTER_BOOT_MS);
            } else {
                // For the tile and the power menu
                Continue.refreshSoon(this);
            }
        }
        // Brought back if the system has to kill it for memory during a game.
        return START_STICKY;
    }

    /** Opens the game again, unless the user started something else in the meantime. */
    private void continueAfterBoot() {
        if (!getSystemService(PowerManager.class).isInteractive()
                || !Continue.isHomeInFront(this)) {
            Continue.refreshSoon(this);
            return;
        }
        Continue.BACKGROUND.execute(() -> {
            final Continue.Result result = Continue.start(this);
            mHandler.post(() -> Continue.show(this, result));
        });
    }

    @Override
    public void onDestroy() {
        mHandler.removeCallbacksAndMessages(null);
        watchBattery(false);
        mGameWatcher.stop();
        mBatteryForecast.stop();
        mNoteBanner.stop();
        mFirstStartNote.stop();
        mBanner.hide();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private boolean mBatterySaved;

    private void watchBattery(boolean watch) {
        if (watch == mWatchingBattery) {
            return;
        }
        mWatchingBattery = watch;
        if (watch) {
            // Sticky, so this also delivers the current level right away.
            registerReceiver(mBatteryReceiver, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
            final IntentFilter screen = new IntentFilter(Intent.ACTION_SCREEN_ON);
            screen.addAction(Intent.ACTION_SCREEN_OFF);
            registerReceiver(mScreenReceiver, screen);
        } else {
            unregisterReceiver(mBatteryReceiver);
            unregisterReceiver(mScreenReceiver);
            mPendingPercent = -1;
        }
    }

    private void onBattery(Intent intent) {
        final int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
        final int scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
        final int percent = level < 0 || scale <= 0 ? -1 : level * 100 / scale;
        final boolean plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0;
        mBatteryForecast.battery(intent, percent);
        // save the RetroArch game at 5 % on battery, once per discharge (2026-12-13)
        if (plugged || percent > 5) mBatterySaved = false;
        if (SleepSaveRules.batterySave(percent, plugged, mBatterySaved)
                && getSystemService(PowerManager.class).isInteractive()) {
            mBatterySaved = true;
            Continue.BACKGROUND.execute(() -> SleepSave.save(this, "low battery"));
        }

        final int[] thresholds = Comfort.getThresholds(this);
        if (thresholds.length == 0) return;
        final int warned = Comfort.getWarned(this);
        final int warn = LowBattery.warnAbout(thresholds, warned, percent, plugged);
        final int next = LowBattery.nextWarned(thresholds, warned, percent, plugged);
        if (next != warned) {
            Comfort.setWarned(this, next);
        }

        if (plugged) {
            mPendingPercent = -1;
            mBanner.hide();
        } else if (warn != LowBattery.NONE) {
            Comfort.vibrate(this);
            if (getSystemService(PowerManager.class).isInteractive()) {
                showWarning(percent);
            } else {
                // Nobody would see it now.
                mPendingPercent = percent;
            }
        }
    }

    private void showWarning(int percent) {
        mBanner.show(Comfort.warningText(this, percent),
                LowBattery.isLast(percent) ? Banner.SHOW_LAST_MS : Banner.SHOW_MS);
    }
}

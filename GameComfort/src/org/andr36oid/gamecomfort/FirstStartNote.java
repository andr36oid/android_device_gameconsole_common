package org.andr36oid.gamecomfort;

import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.util.Log;

import java.io.BufferedReader;
import java.io.FileReader;
import java.io.IOException;

/**
 * The first start of a new system prepares every app, and the console feels slow meanwhile. Says so once per
 * installed system, when the home screen is there and the console really is busy.
 */
final class FirstStartNote {

    private static final String TAG = "FirstStartNote";
    private static final String KEY_BUILD = "first_start_note_build";
    private static final String SETUP_HOME = "org.andr36oid.firststart";
    private static final long SHOW_MS = 15000;

    private final Context mContext;
    private final Banner mBanner;
    private final Handler mMain = new Handler(Looper.getMainLooper());
    private final FirstStartRules mRules = new FirstStartRules();
    private HandlerThread mThread;
    private Handler mHandler;

    FirstStartNote(Context context, Banner banner) {
        mContext = context;
        mBanner = banner;
    }

    void start() {
        if (mThread != null || Build.VERSION.INCREMENTAL.equals(
                Comfort.prefs(mContext).getString(KEY_BUILD, null))) return;
        mThread = new HandlerThread(TAG);
        mThread.start();
        mHandler = new Handler(mThread.getLooper());
        mHandler.postDelayed(this::look, FirstStartRules.LOOK_EVERY_MS);
    }

    void stop() {
        mMain.removeCallbacksAndMessages(null);
        if (mThread != null) mThread.quitSafely();
        mThread = null;
    }

    private void look() {
        int next = FirstStartRules.WAIT;
        try {
            next = mRules.look(homeInFront(), load(), SystemClock.elapsedRealtime());
        } catch (RuntimeException e) {
            Log.w(TAG, "can't look", e);
        }
        if (next == FirstStartRules.WAIT) {
            mHandler.postDelayed(this::look, FirstStartRules.LOOK_EVERY_MS);
            return;
        }
        if (next == FirstStartRules.SHOW) {
            mMain.post(() -> {
                if (mBanner.showHint(mContext.getDrawable(R.drawable.ic_first_start),
                        mContext.getText(R.string.first_start_busy), SHOW_MS)) finish();
                // a battery warning is up: after it
                else if (mHandler != null) mHandler.postDelayed(this::look, FirstStartRules.LOOK_EVERY_MS);
            });
            return;
        }
        mMain.post(this::finish);
    }

    private void finish() {
        Comfort.prefs(mContext).edit().putString(KEY_BUILD, Build.VERSION.INCREMENTAL).apply();
        stop();
    }

    private boolean homeInFront() {
        return mContext.getSystemService(PowerManager.class).isInteractive()
                && !SETUP_HOME.equals(Continue.foregroundPackage(mContext))
                && Continue.isHomeInFront(mContext);
    }

    private static float load() {
        try (BufferedReader reader = new BufferedReader(new FileReader("/proc/loadavg"))) {
            return FirstStartRules.load(reader.readLine());
        } catch (IOException e) {
            return 0f;
        }
    }
}

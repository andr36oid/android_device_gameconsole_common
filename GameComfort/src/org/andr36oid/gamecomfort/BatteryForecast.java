package org.andr36oid.gamecomfort;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.database.ContentObserver;
import android.database.Cursor;
import android.icu.text.MeasureFormat;
import android.icu.util.Measure;
import android.icu.util.MeasureUnit;
import android.net.Uri;
import android.os.BatteryManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.PowerManager;
import android.os.SystemClock;
import android.os.SystemProperties;

import java.util.Locale;
import java.util.Map;
import java.util.Objects;

/** Learns from the existing battery broadcasts and foreground changes without periodic polling. */
final class BatteryForecast {
    static final Uri URI = Uri.parse("content://org.andr36oid.gamecomfort.launcher/battery-forecast");

    private static final Uri NOW_PLAYING = Uri.parse("content://org.andr36oid.yasaburo/now_playing");
    private static final long LAUNCH_LOOKBACK_MS = 15_000;
    private static final String UNAVAILABLE = "unavailable";
    private static volatile Estimate sEstimate = new Estimate(UNAVAILABLE, -1, 0);

    private final Context mContext;
    private final HandlerThread mThread = new HandlerThread("BatteryForecast");
    private final Handler mWorker;
    private final ContentObserver mLauncherObserver;
    private final BatteryForecastModel mModel = new BatteryForecastModel();
    private SharedPreferences mStore;
    private boolean mInteractive;
    private String mGamePackage;
    private String mLauncherPlayer;
    private long mGameArrivedAt;
    private long mGameArrivedElapsed;
    private int mLevel = -1;
    private int mPlug;
    private int mStatus;
    private volatile boolean mClosed;

    private static final class Estimate {
        final String kind;
        final int level;
        final int minutes;

        Estimate(String kind, int level, int minutes) {
            this.kind = kind;
            this.level = level;
            this.minutes = minutes;
        }

        boolean matches(String kind, int level, int minutes) {
            return this.kind.equals(kind) && this.level == level && this.minutes == minutes;
        }
    }

    BatteryForecast(Context context) {
        mContext = context.getApplicationContext();
        mInteractive = context.getSystemService(PowerManager.class).isInteractive();
        mThread.start();
        mWorker = new Handler(mThread.getLooper());
        mLauncherObserver = new ContentObserver(mWorker) {
            @Override
            public void onChange(boolean selfChange) {
                if (!mClosed && mGamePackage != null) {
                    readLauncherPlayer();
                    update(SystemClock.elapsedRealtime());
                }
            }
        };
        try {
            mContext.getContentResolver().registerContentObserver(
                    NOW_PLAYING, false, mLauncherObserver);
        } catch (SecurityException ignored) {
            // Games still have a battery forecast when Yasaburō is disabled.
        }
        mWorker.post(() -> {
            mStore = mContext.getSharedPreferences("battery_forecast", Context.MODE_PRIVATE);
            mStore.getAll().forEach((key, value) -> {
                if (value instanceof String) mModel.restore(key, (String) value);
            });
        });
    }

    void battery(Intent intent, int percent) {
        if (intent.getBooleanExtra("testmode", false)) return;
        final boolean present = intent.getBooleanExtra(BatteryManager.EXTRA_PRESENT, true);
        final int plug = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0);
        final int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS,
                BatteryManager.BATTERY_STATUS_UNKNOWN);
        final long now = SystemClock.elapsedRealtime();
        mWorker.post(() -> {
            mLevel = present && percent >= 0 && percent <= 100 ? percent : -1;
            mPlug = plug;
            mStatus = status;
            update(now);
        });
    }

    void screen(boolean interactive) {
        final long now = SystemClock.elapsedRealtime();
        mWorker.post(() -> {
            mInteractive = interactive;
            update(now);
        });
    }

    void foreground(String pkg, boolean game) {
        final String playerPackage = game ? pkg : null;
        final long now = SystemClock.elapsedRealtime();
        mWorker.post(() -> {
            if (!Objects.equals(mGamePackage, playerPackage)) {
                mGamePackage = playerPackage;
                mLauncherPlayer = null;
                mGameArrivedAt = java.lang.System.currentTimeMillis();
                mGameArrivedElapsed = now;
                if (mGamePackage != null) readLauncherPlayer();
            }
            update(now);
        });
    }

    void stop() {
        mClosed = true;
        mContext.getContentResolver().unregisterContentObserver(mLauncherObserver);
        mThread.quitSafely();
        sEstimate = new Estimate(UNAVAILABLE, -1, 0);
        mContext.getContentResolver().notifyChange(URI, null);
    }

    private void update(long now) {
        if (mClosed) return;
        final boolean charging = mPlug != 0 && mStatus == BatteryManager.BATTERY_STATUS_CHARGING;
        final String profile;
        if (mPlug != 0) {
            profile = charging ? mPlug + "/" + SystemProperties.getInt(
                    "persist.andr36oid.charge_current", 0) : null;
        } else if (!mInteractive) {
            profile = BatteryForecastModel.IDLE;
        } else if (mGamePackage != null) {
            final String player = mLauncherPlayer != null ? mLauncherPlayer
                    : QuickSwitch.playerIdSince(mGamePackage, mGameArrivedElapsed - LAUNCH_LOOKBACK_MS);
            profile = "player:" + mGamePackage + "/" + player;
        } else {
            profile = BatteryForecastModel.SCREEN;
        }
        if (mModel.observe(now, mLevel, profile, charging)) {
            final SharedPreferences.Editor edit = mStore.edit().clear();
            for (Map.Entry<String, String> entry : mModel.saved().entrySet()) {
                edit.putString(entry.getKey(), entry.getValue());
            }
            edit.apply();
        }
        final int minutes = mModel.minutes(mLevel, profile, charging);
        final String kind = minutes <= 0 ? UNAVAILABLE : charging ? "charging" : "remaining";
        if (!mClosed && !sEstimate.matches(kind, mLevel, minutes)) {
            sEstimate = new Estimate(kind, mLevel, minutes);
            mContext.getContentResolver().notifyChange(URI, null);
        }
    }

    private void readLauncherPlayer() {
        try (Cursor cursor = mContext.getContentResolver().query(NOW_PLAYING,
                new String[] {"player", "package", "started"}, null, null, null)) {
            if (cursor == null || !cursor.moveToFirst()) return;
            final int pkg = cursor.getColumnIndex("package");
            final int player = cursor.getColumnIndex("player");
            final int started = cursor.getColumnIndex("started");
            if (pkg < 0 || player < 0 || started < 0
                    || !mGamePackage.equals(cursor.getString(pkg))) return;
            final long launched = cursor.getLong(started);
            final String id = cursor.getString(player);
            // A direct app launch must not pick up a much older launcher history entry.
            if (id != null && !id.isEmpty() && id.length() <= 255
                    && launched >= mGameArrivedAt - LAUNCH_LOOKBACK_MS
                    && launched <= java.lang.System.currentTimeMillis()) {
                mLauncherPlayer = id;
            }
        } catch (RuntimeException ignored) {
            // External games and older launchers are learned by package.
        }
    }

    static Bundle snapshot(Context context) {
        final Estimate estimate = sEstimate;
        final Bundle result = new Bundle();
        result.putString("kind", estimate.kind);
        result.putInt("minutes", estimate.minutes);
        result.putInt("level", estimate.level);
        if (estimate.minutes != 0) {
            final Locale locale = context.getResources().getConfiguration().getLocales().get(0);
            final int message = "charging".equals(estimate.kind)
                    ? R.string.forecast_charging : R.string.forecast_remaining;
            result.putString("text", context.getString(message,
                    duration(locale, estimate.minutes, MeasureFormat.FormatWidth.SHORT)));
            result.putString("short_text",
                    duration(locale, estimate.minutes, MeasureFormat.FormatWidth.NARROW));
        }
        return result;
    }

    private static String duration(Locale locale, int minutes, MeasureFormat.FormatWidth width) {
        final MeasureFormat format = MeasureFormat.getInstance(locale, width);
        final int hours = minutes / 60;
        final int rest = minutes % 60;
        if (hours == 0) return format.formatMeasures(new Measure(rest, MeasureUnit.MINUTE));
        final Measure hour = new Measure(hours, MeasureUnit.HOUR);
        return rest == 0 ? format.formatMeasures(hour)
                : format.formatMeasures(hour, new Measure(rest, MeasureUnit.MINUTE));
    }
}

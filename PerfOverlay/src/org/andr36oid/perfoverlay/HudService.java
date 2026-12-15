package org.andr36oid.perfoverlay;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.res.Configuration;
import android.graphics.PixelFormat;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.WindowManager;
import android.widget.TextView;

/**
 * Draws the overlay: a small non-focusable, non-touchable system window in a screen corner,
 * so it never takes buttons away from the game. Updates once a second (or as set) while the
 * screen is on and stops completely while it is off. The readings are taken on a worker thread,
 * reading SurfaceFlinger's dumps can take a moment; only the text is set on the main thread.
 */
public class HudService extends Service
        implements SharedPreferences.OnSharedPreferenceChangeListener {

    static final String ACTION_STOP = "org.andr36oid.perfoverlay.action.STOP";

    private static final String CHANNEL = "overlay";
    private static final int NOTIFICATION_ID = 1;

    private final Handler mHandler = new Handler(Looper.getMainLooper());
    private HandlerThread mWorker;
    private Handler mWorkerHandler;
    private Stats mStats;

    private WindowManager mWindowManager;
    private TextView mView;
    private boolean mTicking;
    private CharSequence mShown;

    /** Replaced on every settings change, read on the worker thread. */
    private volatile HudFormat mFormat;
    private volatile long mIntervalMs;
    private volatile boolean mLogOn;

    /** The FPS log, on the worker thread only. */
    private java.io.Writer mLogWriter;
    private String mLogFile, mLogPackage;
    private String[] mLogGame = new String[2];
    private long mLogGameAt;

    private final Runnable mTick = new Runnable() {
        @Override
        public void run() {
            if (Hud.isBlocked()) {
                // Switched off in Kernel Tweaks while running
                mHandler.post(() -> stopSelf());
                return;
            }
            update();
            mWorkerHandler.postDelayed(this, mIntervalMs);
        }
    };

    private final BroadcastReceiver mScreenReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            setTicking(Intent.ACTION_SCREEN_ON.equals(intent.getAction()));
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        startForeground(NOTIFICATION_ID, buildNotification());
        mStats = new Stats(this);
        mWorker = new HandlerThread("PerfOverlay");
        mWorker.start();
        mWorkerHandler = new Handler(mWorker.getLooper());

        Hud.migrate(this);
        mWindowManager = getSystemService(WindowManager.class);
        mView = new TextView(this);
        loadSettings();
        mWindowManager.addView(mView, layoutParams());

        final IntentFilter filter = new IntentFilter(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_SCREEN_OFF);
        registerReceiver(mScreenReceiver, filter);
        Hud.prefs(this).registerOnSharedPreferenceChangeListener(this);

        setTicking(getSystemService(PowerManager.class).isInteractive());
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            // "Turn off" in the notification
            Hud.setEnabled(this, false);
            return START_NOT_STICKY;
        }
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        setTicking(false);
        Hud.prefs(this).unregisterOnSharedPreferenceChangeListener(this);
        unregisterReceiver(mScreenReceiver);
        mWindowManager.removeViewImmediate(mView);
        mWorkerHandler.post(this::closeLog);
        mWorker.quitSafely();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onSharedPreferenceChanged(SharedPreferences prefs, String key) {
        if (Hud.KEY_ENABLED.equals(key)) return;
        settingsChanged();
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        // A new accent colour comes as a configuration change
        settingsChanged();
    }

    private void settingsChanged() {
        loadSettings();
        mWindowManager.updateViewLayout(mView, layoutParams());
        if (mTicking) {
            // Show the change right away
            mShown = null;
            mWorkerHandler.removeCallbacks(mTick);
            mWorkerHandler.post(mTick);
        }
    }

    private void loadSettings() {
        final HudFormat format = new HudFormat(this);
        format.style(mView);
        mIntervalMs = Hud.intervalMs(Hud.prefs(this));
        mLogOn = Hud.prefs(this).getBoolean(Hud.KEY_FPS_LOG, false);
        mFormat = format;
    }

    private void setTicking(boolean ticking) {
        if (ticking == mTicking) {
            return;
        }
        mTicking = ticking;
        mWorkerHandler.removeCallbacks(mTick);
        if (ticking) {
            // A first sample now, so the second one a second later has something to compare to.
            mWorkerHandler.post(() -> mStats.reset());
            mWorkerHandler.post(mTick);
        }
    }

    /** On the worker thread: takes the readings and hands the text to the main thread. */
    private void update() {
        final HudFormat format = mFormat;
        final boolean log = mLogOn;
        mStats.sample(format.needsMoreThanFps() || log, format.showsFrameTimes());
        if (log) log(); else closeLog();
        final CharSequence text = format.format(mStats);
        mHandler.post(() -> {
            // Only redraw on changes, every redraw is a frame SurfaceFlinger has to put up.
            if (mTicking && !TextUtils.equals(text, mShown)) {
                mShown = text;
                mView.setText(text);
            }
        });
    }

    /** On the worker thread: one line into the file of the game in front, named by what Yasaburo started. */
    private void log() {
        final String pkg = mStats.appPackage;
        final java.time.LocalDateTime now = java.time.LocalDateTime.now();
        final String line = FpsLog.line(now.toLocalTime().withNano(0).toString(), mStats.fps, mStats.lowFps,
                mStats.droppedFps, mStats.cpuPercent, mStats.cpuMhz, mStats.gpuPercent, mStats.gpuMhz,
                mStats.tempC, mStats.batteryPercent, mStats.batteryWatts);
        if (pkg == null || line == null) return;
        final long at = android.os.SystemClock.elapsedRealtime();
        if (!pkg.equals(mLogPackage) || at - mLogGameAt > 30_000) {
            mLogGame = nowPlaying(pkg);
            mLogPackage = pkg;
            mLogGameAt = at;
        }
        final String file = FpsLog.fileName(now.toLocalDate().toString(), mLogGame[0], mLogGame[1], pkg);
        try {
            if (!file.equals(mLogFile)) {
                closeLog();
                final java.io.File dir = getExternalFilesDir("fps-log");
                if (dir == null) return;
                final java.io.File f = new java.io.File(dir, file);
                final boolean fresh = !f.exists();
                mLogWriter = new java.io.OutputStreamWriter(new java.io.FileOutputStream(f, true),
                        java.nio.charset.StandardCharsets.UTF_8);
                if (fresh) mLogWriter.write(FpsLog.HEADER + "\n");
                mLogFile = file;
            }
            mLogWriter.write(line + "\n");
            mLogWriter.flush();
        } catch (java.io.IOException e) {
            android.util.Log.w("PerfOverlay", "FPS log: " + e);
            closeLog();
        }
    }

    private void closeLog() {
        if (mLogWriter == null) return;
        try {
            mLogWriter.close();
        } catch (java.io.IOException ignored) {
        }
        mLogWriter = null;
        mLogFile = null;
    }

    /** {name, system} of the game Yasaburo started, when that game's player is the app in front. */
    private String[] nowPlaying(String pkg) {
        try (android.database.Cursor c = getContentResolver().query(
                android.net.Uri.parse("content://org.andr36oid.yasaburo/now_playing"), null, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                final int p = c.getColumnIndex("package"), n = c.getColumnIndex("name"), sy = c.getColumnIndex("system");
                if (p >= 0 && n >= 0 && pkg.equals(c.getString(p))) {
                    return new String[] {c.getString(n), sy >= 0 ? c.getString(sy) : null};
                }
            }
        } catch (RuntimeException e) {
            // Yasaburo not there or not ready: the file is named after the app
        }
        return new String[2];
    }

    private WindowManager.LayoutParams layoutParams() {
        final WindowManager.LayoutParams lp = new WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                // A system overlay, so it stays on top of the shade and of screens that hide
                // app overlays, and doesn't trigger the "displaying over other apps" notice.
                WindowManager.LayoutParams.TYPE_SECURE_SYSTEM_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT);
        lp.setTitle("PerfOverlay");
        lp.setFitInsetsTypes(0);
        lp.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        lp.gravity = mFormat.gravity();
        // x is an offset from the centre for centred positions
        lp.x = (lp.gravity & Gravity.HORIZONTAL_GRAVITY_MASK) == Gravity.CENTER_HORIZONTAL
                ? 0 : dp(4);
        lp.y = dp(4);
        return lp;
    }

    private Notification buildNotification() {
        final NotificationManager nm = getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel(CHANNEL,
                getString(R.string.channel_name), NotificationManager.IMPORTANCE_LOW));
        final PendingIntent open = PendingIntent.getActivity(this, 0,
                new Intent(this, OverlayActivity.class), PendingIntent.FLAG_IMMUTABLE);
        final PendingIntent stop = PendingIntent.getService(this, 0,
                new Intent(this, HudService.class).setAction(ACTION_STOP),
                PendingIntent.FLAG_IMMUTABLE);
        return new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_perf_overlay)
                .setContentTitle(getString(R.string.notification_title))
                .setContentText(getString(R.string.notification_text))
                .setContentIntent(open)
                .addAction(new Notification.Action.Builder(null,
                        getString(R.string.notification_turn_off), stop).build())
                .setOngoing(true)
                .setShowWhen(false)
                .build();
    }

    private int dp(int dp) {
        return Math.round(dp * getResources().getDisplayMetrics().density);
    }
}

package org.andr36oid.gamecomfort;

import android.app.Notification;
import android.app.NotificationManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.database.ContentObserver;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.Icon;
import android.os.Handler;
import android.os.Looper;
import android.os.UserHandle;
import android.provider.Settings;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.text.TextUtils;
import android.util.ArraySet;
import android.util.Log;

/**
 * Pop-up notifications the way the low battery warning shows: one plain strip across the
 * top for a few seconds that takes no button and no touch. Android's own pop-up (a tall
 * card that says "Tap to ...") is switched off; the notification itself stays in the panel.
 */
final class NoteBanner extends NotificationListenerService {

    private static final String TAG = "NoteBanner";

    private final Handler mHandler = new Handler(Looper.getMainLooper());
    /** Notifications that have had their strip; an update of one does not show again. */
    private final ArraySet<String> mShown = new ArraySet<>();
    private final Context mContext;
    private final Banner mBanner;
    private boolean mRegistered;

    private final ContentObserver mHeadsUpObserver = new ContentObserver(mHandler) {
        @Override
        public void onChange(boolean selfChange) {
            turnOffStockPopUp();
        }
    };

    NoteBanner(Context context, Banner banner) {
        mContext = context;
        mBanner = banner;
    }

    void start() {
        if (mRegistered) {
            return;
        }
        try {
            registerAsSystemService(mContext,
                    new ComponentName(mContext, NoteBanner.class), UserHandle.USER_ALL);
            mRegistered = true;
        } catch (Exception e) {
            // Without the listener Android's own pop-up must stay, or nothing would show.
            Log.w(TAG, "no notification listener, the stock pop-up stays", e);
            return;
        }
        turnOffStockPopUp();
        mContext.getContentResolver().registerContentObserver(
                Settings.Global.getUriFor(Settings.Global.HEADS_UP_NOTIFICATIONS_ENABLED),
                false, mHeadsUpObserver);
    }

    void stop() {
        if (!mRegistered) {
            return;
        }
        mContext.getContentResolver().unregisterContentObserver(mHeadsUpObserver);
        try {
            unregisterAsSystemService();
        } catch (Exception e) {
            Log.w(TAG, "unregister failed", e);
        }
        mRegistered = false;
    }

    private void turnOffStockPopUp() {
        try {
            if (Settings.Global.getInt(mContext.getContentResolver(),
                    Settings.Global.HEADS_UP_NOTIFICATIONS_ENABLED,
                    Settings.Global.HEADS_UP_ON) != Settings.Global.HEADS_UP_OFF) {
                Settings.Global.putInt(mContext.getContentResolver(),
                        Settings.Global.HEADS_UP_NOTIFICATIONS_ENABLED,
                        Settings.Global.HEADS_UP_OFF);
            }
        } catch (Exception e) {
            Log.w(TAG, "could not switch the stock pop-up off", e);
        }
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn, RankingMap rankingMap) {
        if (sbn == null) {
            return;
        }
        final String key = sbn.getKey();
        final Ranking ranking = new Ranking();
        if (rankingMap == null || !rankingMap.getRanking(key, ranking)) {
            return;
        }
        // Only what Android would have popped up: important, and not held back by
        // Do Not Disturb (which Game mode switches on).
        if (ranking.getImportance() < NotificationManager.IMPORTANCE_HIGH
                || !ranking.matchesInterruptionFilter()
                || (ranking.getSuppressedVisualEffects()
                        & NotificationManager.Policy.SUPPRESSED_EFFECT_PEEK) != 0) {
            return;
        }
        final Notification n = sbn.getNotification();
        if (n == null || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0) {
            return;
        }
        final CharSequence text = lineFor(sbn);
        if (TextUtils.isEmpty(text)) {
            return;
        }
        final Icon icon = n.getSmallIcon();
        mHandler.post(() -> {
            if (!mShown.add(key) || GameMode.isActive(mContext)) {
                return;
            }
            Drawable drawable = null;
            try {
                drawable = icon != null ? icon.loadDrawable(mContext) : null;
            } catch (Exception e) {
                // An icon that cannot be read is not a reason to drop the line.
            }
            mBanner.showNote(drawable, text);
        });
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn) {
        if (sbn != null) {
            final String key = sbn.getKey();
            mHandler.post(() -> mShown.remove(key));
        }
    }

    /** The title; the app's name in front when the title alone does not say whose it is. */
    private CharSequence lineFor(StatusBarNotification sbn) {
        final Notification n = sbn.getNotification();
        CharSequence title = n.extras != null
                ? n.extras.getCharSequence(Notification.EXTRA_TITLE) : null;
        if (TextUtils.isEmpty(title) && n.extras != null) {
            title = n.extras.getCharSequence(Notification.EXTRA_TEXT);
        }
        if (TextUtils.isEmpty(title)) {
            return null;
        }
        final String pkg = sbn.getPackageName();
        if ("android".equals(pkg) || "com.android.systemui".equals(pkg)) {
            return title;
        }
        try {
            final PackageManager pm = mContext.getPackageManager();
            final ApplicationInfo info = pm.getApplicationInfo(pkg, 0);
            final CharSequence label = pm.getApplicationLabel(info);
            if (!TextUtils.isEmpty(label) && !title.toString().contains(label)) {
                return label + " - " + title;
            }
        } catch (PackageManager.NameNotFoundException e) {
            // The title alone will do.
        }
        return title;
    }
}

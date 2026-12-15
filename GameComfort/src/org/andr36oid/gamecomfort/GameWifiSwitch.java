package org.andr36oid.gamecomfort;

import android.app.ActivityManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.net.wifi.WifiManager;
import android.provider.Settings;
import android.util.Log;

import java.util.List;

/** Carries out GameWifi's decision. Remembers in device storage that the Wi-Fi off is ours, so it comes back after a crash or restart. */
final class GameWifiSwitch {

    static final String SETTING = "andr36oid_wifi_off_in_games";
    private static final String TAG = "GameComfort";
    private static final String PREFS = "game_wifi", OFF_BY_US = "off_by_us";
    /** Apps that need Wi-Fi while a game runs. */
    private static final String[] NEEDS_WIFI = {"org.andr36oid.remotecontrol", "org.andr36oid.castreceiver"};

    private GameWifiSwitch() {
    }

    static boolean settingOn(Context context) {
        return Settings.Global.getInt(context.getContentResolver(), SETTING, 0) == 1;
    }

    static void update(Context context, boolean gameInFront) {
        final WifiManager wifi = context.getSystemService(WifiManager.class);
        if (wifi == null) return;
        final SharedPreferences prefs = context.createDeviceProtectedStorageContext()
                .getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        final boolean ours = prefs.getBoolean(OFF_BY_US, false);
        final boolean on = settingOn(context);
        if (!on && !ours) return;
        final GameWifi.Action action = GameWifi.decide(on, gameInFront, wifi.isWifiEnabled(), ours,
                keepOn(context, wifi));
        switch (action) {
            case TURN_OFF:
                if (wifi.setWifiEnabled(false)) {
                    prefs.edit().putBoolean(OFF_BY_US, true).apply();
                    Log.i(TAG, "Wi-Fi off for the game");
                }
                break;
            case TURN_ON:
                wifi.setWifiEnabled(true);
                prefs.edit().putBoolean(OFF_BY_US, false).apply();
                Log.i(TAG, "Wi-Fi back on");
                break;
            case FORGET:
                prefs.edit().putBoolean(OFF_BY_US, false).apply();
                break;
            default:
                break;
        }
    }

    private static boolean keepOn(Context context, WifiManager wifi) {
        if (wifi.isWifiApEnabled()) return true;
        final ActivityManager am = context.getSystemService(ActivityManager.class);
        final List<ActivityManager.RunningServiceInfo> running = am.getRunningServices(200);
        if (running == null) return false;
        for (ActivityManager.RunningServiceInfo info : running) {
            if (info.service == null || !info.started) continue;
            for (String pkg : NEEDS_WIFI) {
                if (pkg.equals(info.service.getPackageName())) return true;
            }
        }
        return false;
    }
}

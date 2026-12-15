package org.andr36oid.guide;

import android.app.role.RoleManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.Process;
import android.provider.Settings;
import android.text.TextUtils;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;
import java.util.function.Consumer;

/**
 * The home screen. The image ships one, Yasaburō; Android's Settings > Apps > Default apps >
 * Home app is there for people who install another one.
 *
 * <p>The home role goes to {@link #chosen} when the first start is over: by
 * {@link FirstStart#finish} after the tutorial, or by {@link #applyOnce} when there was no
 * first-start launcher.
 *
 * <p>Two rules keep the console from ever showing Android's "which home app?" question or
 * having no home app:
 * <ul>
 * <li>A home activity is only switched on after the preferred home entry already lists it
 * ({@link #enableHome}). Android drops the "always use" entry when a new home app shows up
 * that it doesn't list, and would ask until the role controller catches up.
 * <li>The home role only goes to an installed app with a home activity, and Yasaburō is the
 * fallback: a home that went away is never chosen.
 * </ul>
 */
final class HomeChoice {

    private static final String TAG = "HomeChoice";

    static final String YASABURO = "org.andr36oid.yasaburo";
    static final ComponentName YASABURO_HOME = new ComponentName(
            YASABURO, "org.andr36oid.yasaburo.HomeActivity");

    /**
     * The home app's package, written by the setup wizard of older images (Daijishou or
     * Simple UI). Only used while that app is still installed.
     */
    static final String SETTING_HOME = "andr36oid_home";

    private static final String PREFS = "guide";
    private static final String PREF_APPLIED = "home_choice_applied";

    private static final String SETTINGS_PACKAGE = "com.android.settings";
    private static final String SETUP_WIZARD_PACKAGE = "org.lineageos.setupwizard";

    private HomeChoice() {
    }

    /** Installed for this user. A removed one is still on /system, but not installed. */
    static boolean isInstalled(Context context, String packageName) {
        try {
            final ApplicationInfo info = context.getPackageManager().getApplicationInfo(
                    packageName, PackageManager.MATCH_UNINSTALLED_PACKAGES);
            return (info.flags & ApplicationInfo.FLAG_INSTALLED) != 0;
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        }
    }

    /**
     * The home activity of a package, also a switched-off one, or null if it has none.
     * Yasaburō's is its HOME alias, never its app-list entry.
     */
    static ComponentName homeOf(Context context, String packageName) {
        if (YASABURO.equals(packageName)) {
            return YASABURO_HOME;
        }
        final List<ResolveInfo> infos = context.getPackageManager().queryIntentActivities(
                new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
                        .setPackage(packageName),
                PackageManager.MATCH_DISABLED_COMPONENTS
                        | PackageManager.MATCH_DIRECT_BOOT_AWARE
                        | PackageManager.MATCH_DIRECT_BOOT_UNAWARE);
        if (infos.isEmpty()) {
            return null;
        }
        return new ComponentName(infos.get(0).activityInfo.packageName,
                infos.get(0).activityInfo.name);
    }

    /** The package holding the home role now, or null. */
    static String currentHome(Context context) {
        try {
            final List<String> holders = context.getSystemService(RoleManager.class)
                    .getRoleHoldersAsUser(RoleManager.ROLE_HOME, Process.myUserHandle());
            return holders.isEmpty() ? null : holders.get(0);
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't read the home role", e);
            return null;
        }
    }

    /**
     * The home app to use when the first start is over: one an older setup wizard stored, if
     * it's still installed with a home activity; else the home app the user has now (one
     * picked in Android's default-app settings, also a third-party one), if it's a real one;
     * else Yasaburō.
     */
    static String chosen(Context context) {
        final String stored = Settings.Global.getString(context.getContentResolver(),
                SETTING_HOME);
        if (!TextUtils.isEmpty(stored) && isInstalled(context, stored)
                && homeOf(context, stored) != null) {
            return stored;
        }
        final String now = currentHome(context);
        if (now != null && !FirstStart.LAUNCHER_PACKAGE.equals(now)
                && !SETUP_WIZARD_PACKAGE.equals(now) && !SETTINGS_PACKAGE.equals(now)
                && !"android".equals(now) && isInstalled(context, now)
                && homeOf(context, now) != null) {
            return now;
        }
        return YASABURO;
    }

    /**
     * Switches on the chosen home app's home activity, then Yasaburō's if it's another one.
     * Before Yasaburō's comes on next to it, the preferred home entry is written with it in
     * the list, so Android doesn't ask which home app to use (see the class comment).
     */
    static void showHomes(Context context, String chosen) {
        final ComponentName chosenHome = isInstalled(context, chosen)
                ? homeOf(context, chosen) : null;
        if (chosenHome != null) {
            enableHome(context, chosenHome, null);
        }
        if (!YASABURO_HOME.equals(chosenHome) && isInstalled(context, YASABURO)) {
            enableHome(context, YASABURO_HOME, chosenHome);
        }
    }

    /**
     * Switches a home activity on if it's off. With {@code preferred}, first writes the
     * preferred home entry for the list that will be there afterwards, so the new home
     * activity doesn't make Android ask.
     */
    static void enableHome(Context context, ComponentName home, ComponentName preferred) {
        final PackageManager pm = context.getPackageManager();
        try {
            final int state = pm.getComponentEnabledSetting(home);
            // Yasaburō's alias is switched on for good, so it also comes on with an APK
            // whose manifest has it off
            if (state != PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                    && !(home.equals(YASABURO_HOME)
                            && state == PackageManager.COMPONENT_ENABLED_STATE_DEFAULT)) {
                return;
            }
            if (preferred != null && !preferAhead(context, preferred, home)) {
                return;
            }
            pm.setComponentEnabledSetting(home, home.equals(YASABURO_HOME)
                            ? PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                            : PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
                    PackageManager.DONT_KILL_APP);
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't switch on " + home.flattenToShortString(), e);
        }
    }

    /**
     * Writes the "always use" home entry for {@code preferred}, listing today's home
     * activities plus {@code extra}, which is about to come (switched on).
     * What the role controller writes itself (PreferredActivity.configure), one step early.
     */
    static boolean preferAhead(Context context, ComponentName preferred, ComponentName extra) {
        final PackageManager pm = context.getPackageManager();
        final Intent intent = new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME);
        final List<ResolveInfo> infos = pm.queryIntentActivities(intent,
                PackageManager.MATCH_DIRECT_BOOT_AWARE | PackageManager.MATCH_DIRECT_BOOT_UNAWARE
                        | PackageManager.MATCH_DEFAULT_ONLY);
        final List<ComponentName> set = new ArrayList<>();
        for (ResolveInfo info : infos) {
            set.add(new ComponentName(info.activityInfo.packageName, info.activityInfo.name));
        }
        if (!set.contains(extra)) {
            set.add(extra);
        }
        if (!set.contains(preferred)) {
            set.add(preferred);
        }
        final IntentFilter filter = new IntentFilter(Intent.ACTION_MAIN);
        filter.addCategory(Intent.CATEGORY_HOME);
        filter.addCategory(Intent.CATEGORY_DEFAULT);
        try {
            pm.replacePreferredActivity(filter, IntentFilter.MATCH_CATEGORY_EMPTY,
                    set.toArray(new ComponentName[0]), preferred);
            return true;
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't set the preferred home app", e);
            return false;
        }
    }

    /** Gives the home role to a package; {@code then} gets whether that worked. */
    static void makeHome(Context context, String packageName, Consumer<Boolean> then) {
        try {
            Log.i(TAG, "Giving the home role to " + packageName);
            context.getSystemService(RoleManager.class).addRoleHolderAsUser(
                    RoleManager.ROLE_HOME, packageName, 0, Process.myUserHandle(),
                    context.getMainExecutor(), then);
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't give the home role to " + packageName, e);
            then.accept(false);
        }
    }

    /**
     * Without a first-start launcher (it couldn't be installed, or the console was set up
     * before this build): gives the home role to {@link #chosen} once. On an older console
     * this only gives the role to the home app it has now again.
     */
    static void applyOnce(Context context) {
        final SharedPreferences prefs = context.getSharedPreferences(PREFS,
                Context.MODE_PRIVATE);
        if (prefs.getBoolean(PREF_APPLIED, false)) {
            return;
        }
        final Context app = context.getApplicationContext();
        final String home = chosen(app);
        if (!isInstalled(app, home)) {
            Log.w(TAG, "No home app to give the home role to: " + home + " isn't installed");
            return;
        }
        showHomes(app, home);
        makeHome(app, home, ok -> {
            if (ok) {
                prefs.edit().putBoolean(PREF_APPLIED, true).apply();
            }
        });
    }

    /** Called after FirstStart gave the role to the chosen home: nothing more to apply. */
    static void markApplied(Context context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putBoolean(PREF_APPLIED, true).apply();
    }
}

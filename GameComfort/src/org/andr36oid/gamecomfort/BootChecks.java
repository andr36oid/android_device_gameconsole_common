package org.andr36oid.gamecomfort;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.provider.Settings;
import android.os.SystemProperties;
import android.util.Log;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.io.IOException;

/** Small boot checks sharing the already-running GameComfort process. */
final class BootChecks {

    private static final String TAG = "BootChecks";
    private static final String STATUS_LED =
            "sys/devices/platform/andr36oid-status-led/colors";
    // Same places RgbLights.isPresent() looks: the Ultra's ring chip, else the joypad engine.
    private static final String KEROS_LED = "sys/class/leds/keros::ambient/brightness";
    private static final String[] JOYPAD_LED = {
            "sys/devices/platform/odroidgo3-joypad/led_mode",
            "sys/devices/platform/odroidgo3_joypad/led_mode",
    };
    private static final String CARD_CHECK = "data/misc/andr36oid-cardcheck";

    private BootChecks() {}

    static void run(Context context) {
        run(context, new File("/"));
    }

    static void step(String name, Runnable action) {
        try {
            action.run();
        } catch (RuntimeException | LinkageError e) {
            Log.w(TAG, "Boot check failed: " + name, e);
        }
    }

    static void runEntries(Context context) {
        runEntries(context, new File("/"));
    }

    static void refreshEntries(Context context) {
        runEntries(context, new File("/"), true);
    }

    // No credential preferences or app services here: this also runs at locked boot.
    static void runEntries(Context context, File root) {
        runEntries(context, root, false);
    }

    private static void runEntries(Context context, File root, boolean force) {
        step("status light entry", () -> {
            if (force || managed(context, "statuslight", ".BootReceiver"))
                updateEntry(context, "org.andr36oid.statuslight", ".StatusLightActivity",
                        hasLine(new File(root, STATUS_LED)));
        });
        step("stick lights entry", () -> {
            if (force || managed(context, "rgblights", ".BootReceiver"))
                updateEntry(context, "org.andr36oid.rgblights", ".RgbLightsActivity",
                        hasStickLights(root));
        });
        step("black frame entry", () -> {
            if (force || managed(context, "bfi", ".BootReceiver"))
                updateEntry(context, "org.andr36oid.bfi", ".BfiActivity",
                        Settings.System.getFloat(context.getContentResolver(),
                                Settings.System.PEAK_REFRESH_RATE, 60f) >= 99.5f);
        });
        step("sync entry", () -> {
            if (force || managed(context, "syncsettings", ".BootStartReceiver"))
                updateEntry(context, "org.andr36oid.syncsettings", ".SyncSettingsActivity",
                        "1".equals(SystemProperties.get("persist.andr36oid.subsystem.booted", "")));
        });
    }

    // Entry updates precede every optional job. One failed job never skips another.
    static void run(Context context, File root) {
        runEntries(context, root);
        step("storage care boot path", () -> {
            if ("0".equals(SystemProperties.get("persist.andr36oid.ram.boot_storagecare", "1")))
                managed(context, "storagecare", ".BootReceiver");
        });
        step("card check reminder", () -> {
            if (managed(context, "cardcheck", ".BootStartReceiver")
                    && hasCardProgress(new File(root, CARD_CHECK))) {
                context.sendBroadcast(new Intent("org.andr36oid.cardcheck.RESTORE_PAUSED")
                        .setComponent(new ComponentName("org.andr36oid.cardcheck",
                                "org.andr36oid.cardcheck.BootReceiver")));
            }
        });
        step("app compilation", () -> AppCompileJob.schedule(context));
        step("battery check", () -> BatteryBootCheck.start(context));
        step("boot eligibility", () -> BootEligibility.run(context, root));
        step("helper jobs", () -> HelperJobs.run(context));
    }

    static boolean isShownByUser(Context context, ComponentName entry) {
        final String saved = Settings.Global.getString(context.getContentResolver(),
                "andr36oid_shown_entries");
        if (saved == null) return false;
        for (String value : saved.split(",")) {
            final String name = value.trim();
            if (name.equals(entry.flattenToString()) || name.equals(entry.flattenToShortString()))
                return true;
        }
        return false;
    }

    // Per helper opt-out. Keep the established Java path available; never kill
    // any app sharing the system UID while updating component state.
    private static boolean managed(Context c, String name, String receiver) {
        final boolean managed = !"0".equals(SystemProperties.get(
                "persist.andr36oid.ram.boot_" + name, "1"));
        final String pkg = "org.andr36oid." + name;
        final ComponentName component = new ComponentName(pkg, pkg + receiver);
        final PackageManager pm = c.getPackageManager();
        try {
            pm.getReceiverInfo(component, PackageManager.MATCH_DISABLED_COMPONENTS);
            final int state = managed ? PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                    : PackageManager.COMPONENT_ENABLED_STATE_ENABLED;
            if (pm.getComponentEnabledSetting(component) != state) {
                pm.setComponentEnabledSetting(component, state, PackageManager.DONT_KILL_APP);
                if (!managed) c.sendBroadcast(new Intent("android.intent.action.BOOT_COMPLETED")
                        .setComponent(component));
            }
        } catch (PackageManager.NameNotFoundException e) {
            // Optional helper absent: do not create an override for a future install.
        } catch (RuntimeException e) {
            Log.w(TAG, "Can't select boot path for " + pkg, e);
        }
        return managed;
    }

    static void updateEntry(Context context, String pkg, String activity, boolean show) {
        final ComponentName entry = new ComponentName(pkg, pkg + activity);
        final PackageManager pm = context.getPackageManager();
        try {
            if (!show && isShownByUser(context, entry)) return;
            // The app is optional. Do not create overrides for components absent from a build.
            pm.getActivityInfo(entry, PackageManager.MATCH_DISABLED_COMPONENTS);
            final int state = show ? PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                    : PackageManager.COMPONENT_ENABLED_STATE_DISABLED;
            if (pm.getComponentEnabledSetting(entry) != state) {
                pm.setComponentEnabledSetting(entry, state, PackageManager.DONT_KILL_APP);
            }
        } catch (PackageManager.NameNotFoundException e) {
            // Not installed in this build.
        } catch (RuntimeException e) {
            // A missing helper or package-manager failure must not stop Continue playing.
            Log.w(TAG, "Can't update " + entry.flattenToShortString(), e);
        }
    }

    static boolean hasStickLights(File root) {
        if (new File(root, KEROS_LED).exists()) return true;
        for (String path : JOYPAD_LED) {
            try (BufferedReader reader = new BufferedReader(new FileReader(new File(root, path)))) {
                final String mode = reader.readLine();
                if (mode != null && !"unsupported".equals(mode.trim())) return true;
            } catch (IOException e) {
                // Not this console.
            }
        }
        return false;
    }

    private static boolean hasLine(File file) {
        try (BufferedReader reader = new BufferedReader(new FileReader(file))) {
            return reader.readLine() != null;
        } catch (IOException e) {
            return false;
        }
    }

    static boolean hasCardProgress(File dir) {
        final File[] files = dir.listFiles((parent, name) -> name.startsWith("progress-"));
        if (files == null) return false;
        for (File file : files) {
            if (file.isFile() && file.length() > 0) return true;
        }
        return false;
    }
}

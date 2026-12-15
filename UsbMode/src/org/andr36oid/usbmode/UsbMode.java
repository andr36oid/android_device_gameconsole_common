package org.andr36oid.usbmode;

import android.content.ComponentName;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.hardware.usb.UsbManager;
import android.os.BatteryManager;
import android.preference.PreferenceManager;
import android.provider.Settings;
import android.text.TextUtils;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Arrays;

/**
 * The OTG port's role comes from the usb2 phy: the kernel starts it as a host, and writing
 * "peripheral" to otg_mode turns it into a device that a computer can talk to (adb, MTP).
 * Writing "host" switches it back. The kernel does not keep the choice across a restart.
 *
 * What the computer gets (file transfer, photos, or nothing but adb) is the USB function
 * Android sets for an unlocked screen. Android's own default is "no data transfer", which
 * leaves adb alone or MTP without any storage, and the USB notification to change it is hard
 * to reach on the console. So entering device mode also sets the function picked here,
 * file transfer unless changed, and leaving it goes back to Android's default.
 */
final class UsbMode {

    private static final String TAG = "UsbMode";

    private static final String OTG_MODE =
            "/sys/devices/platform/ff2c0000.syscon/ff2c0000.syscon:usb2-phy@100/otg_mode";

    private static final String HOST = "host";
    private static final String DEVICE = "peripheral";

    /** The controller behind the OTG port. Built-in Wi-Fi (R36XX and similar) hangs off it too. */
    private static final String OTG_CONTROLLER = "/ff300000.usb/";

    static final String KEY_FUNCTIONS = "functions";
    private static final String KEY_CONFIRMED_BOOT = "confirmed_boot";
    private static final String KEY_DEVICE_BOOT = "device_boot";

    private static final String POWER_SUPPLIES = "/sys/class/power_supply";
    private static final String DEVICE_TREE = "/proc/device-tree";
    private static final String OTG_PORT_NODE = "usb2-phy@100/otg-port";
    static final String FUNCTIONS_MTP = "mtp";
    static final String FUNCTIONS_PTP = "ptp";
    static final String FUNCTIONS_NONE = "none";

    private final Context mContext;

    UsbMode(Context context) {
        mContext = context;
    }

    boolean isSupported() {
        final String mode = read(OTG_MODE);
        return HOST.equals(mode) || DEVICE.equals(mode) || "otg".equals(mode);
    }

    /** True when the port is a device for a computer rather than a host for accessories. */
    boolean isDevice() {
        return DEVICE.equals(read(OTG_MODE));
    }

    /**
     * Callers check {@link #chargingBlocksDevice()} first to explain why. Device mode is refused
     * while charging: the OTG port's 5 V is always on, and a computer adds its own 5 V on the same
     * line while the charger feeds the other port. The kernel refuses it too.
     */
    boolean setDevice(boolean device) {
        if (UsbDriveControl.busy()) {
            if (!device) UsbDriveControl.stop();
            return !device;
        }
        if (!device) UsbDriveControl.stop();
        if (device && chargingBlocksDevice()) {
            Log.w(TAG, "Not switching to device mode while charging");
            return false;
        }
        // Pick the functions before the port turns into a device, so the computer sees the
        // right ones straight away instead of adb alone and then a reconnect.
        if (device) {
            applyFunctions(true);
        }
        try {
            write(OTG_MODE, device ? DEVICE : HOST);
        } catch (IOException e) {
            Log.e(TAG, "Couldn't switch the OTG port to " + (device ? DEVICE : HOST), e);
            if (device) {
                applyFunctions(false);
            }
            return false;
        }
        if (!device) {
            applyFunctions(false);
        }
        final boolean ok = isDevice() == device;
        setDeviceMarker(device && ok);
        if (device && ok) {
            // Watches for a charger while the port is a device.
            mContext.startForegroundService(new Intent(mContext, UsbModeService.class));
        } else if (!device) {
            mContext.stopService(new Intent(mContext, UsbModeService.class));
        }
        showTile();
        return ok;
    }

    /**
     * True when a charger is in and this console must not be a device for a computer then.
     * Consoles with one port for charging and OTG (Diium D-28S) are the exception: the computer
     * is the charger there. The device tree says which: the kernel refuses device mode while
     * charging only where the OTG port has rockchip,host-while-charging, so this follows it.
     */
    boolean chargingBlocksDevice() {
        return deviceTreeBlocksDevice() && isCharging();
    }

    private static boolean deviceTreeBlocksDevice() {
        final File[] nodes = new File(DEVICE_TREE).listFiles();
        if (nodes != null) {
            for (File node : nodes) {
                final File port = new File(node, OTG_PORT_NODE);
                if (port.isDirectory()) {
                    return new File(port, "rockchip,host-while-charging").exists();
                }
            }
        }
        // No OTG port found: keep the rule
        return true;
    }

    /**
     * True when a charger is plugged into the console. Android's battery status and the kernel's
     * power supplies are both checked. A computer on the OTG port never shows up as a charger:
     * the phy runs no charger detection on that port, only the DC port's detect pin counts.
     */
    boolean isCharging() {
        final Intent battery = mContext.registerReceiver(null,
                new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        if (battery != null && battery.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0) {
            return true;
        }
        final File[] supplies = new File(POWER_SUPPLIES).listFiles();
        if (supplies == null) {
            return false;
        }
        for (File supply : supplies) {
            final String path = supply.getPath();
            if (!"Battery".equals(read(path + "/type")) && "1".equals(read(path + "/online"))) {
                return true;
            }
        }
        return false;
    }

    /** True when this app put the port in device mode since the last restart. */
    boolean wasDeviceThisBoot() {
        return prefs().getInt(KEY_DEVICE_BOOT, -1) == bootCount();
    }

    void setDeviceMarker(boolean device) {
        prefs().edit().putInt(KEY_DEVICE_BOOT, device ? bootCount() : -1).commit();
        android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.usbmode.launcher"), null);
    }

    /**
     * The name of a Wi-Fi interface that sits on the OTG port right now, or null. It could be
     * an adapter the user plugged in, or Wi-Fi built into the console: both look the same.
     */
    String getWifiOnOtgPort() {
        final File[] ifaces = new File("/sys/class/net").listFiles();
        if (ifaces == null) {
            return null;
        }
        for (File iface : ifaces) {
            if (!new File(iface, "wireless").exists() && !new File(iface, "phy80211").exists()) {
                continue;
            }
            try {
                if (new File(iface, "device").getCanonicalPath().contains(OTG_CONTROLLER)) {
                    return iface.getName();
                }
            } catch (IOException e) {
                // Not a device we can follow, so not on the OTG port.
            }
        }
        return null;
    }

    /** True once the warning about built-in Wi-Fi was accepted since the last restart. */
    boolean isConfirmedThisBoot() {
        return prefs().getInt(KEY_CONFIRMED_BOOT, -1) == bootCount();
    }

    void setConfirmedThisBoot() {
        prefs().edit().putInt(KEY_CONFIRMED_BOOT, bootCount()).apply();
    }

    private int bootCount() {
        return Settings.Global.getInt(mContext.getContentResolver(), Settings.Global.BOOT_COUNT, 0);
    }

    /** What a computer gets in device mode: mtp, ptp or none. */
    String getFunctions() {
        return prefs().getString(KEY_FUNCTIONS, FUNCTIONS_MTP);
    }

    void setFunctions(String functions) {
        UsbDriveControl.stop();
        prefs().edit().putString(KEY_FUNCTIONS, functions).apply();
        android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.usbmode.launcher"), null);
        if (isDevice()) {
            applyFunctions(true);
        }
    }

    /**
     * Sets the USB functions Android uses while the screen is unlocked (the same setting as
     * Developer options > Default USB configuration). adb is added on top by Android when USB
     * debugging is on.
     */
    private void applyFunctions(boolean device) {
        long functions = UsbManager.FUNCTION_NONE;
        if (device) {
            final String choice = getFunctions();
            if (FUNCTIONS_MTP.equals(choice)) {
                functions = UsbManager.FUNCTION_MTP;
            } else if (FUNCTIONS_PTP.equals(choice)) {
                functions = UsbManager.FUNCTION_PTP;
            }
        }
        final UsbManager usb = mContext.getSystemService(UsbManager.class);
        if (usb == null) {
            return;
        }
        try {
            if (device || usb.getScreenUnlockedFunctions() != functions) {
                usb.setScreenUnlockedFunctions(functions);
            }
        } catch (RuntimeException e) {
            Log.e(TAG, "Couldn't set the USB functions", e);
        }
    }

    private SharedPreferences prefs() {
        return PreferenceManager.getDefaultSharedPreferences(mContext);
    }

    /** The first time the USB mode is changed, its tile appears in Quick Settings. */
    private void showTile() {
        final PackageManager pm = mContext.getPackageManager();
        final ComponentName tile = new ComponentName(mContext, UsbModeTileService.class);
        if (pm.getComponentEnabledSetting(tile)
                == PackageManager.COMPONENT_ENABLED_STATE_ENABLED) {
            return;
        }
        pm.setComponentEnabledSetting(tile, PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                PackageManager.DONT_KILL_APP);

        final ContentResolver resolver = mContext.getContentResolver();
        final String spec = "custom(" + tile.flattenToShortString() + ")";
        String tiles = Settings.Secure.getString(resolver, Settings.Secure.QS_TILES);
        if (TextUtils.isEmpty(tiles)) {
            // Unset means the default tiles, which SystemUI expands "default" to.
            tiles = "default";
        }
        if (!Arrays.asList(tiles.split(",")).contains(spec)) {
            Settings.Secure.putString(resolver, Settings.Secure.QS_TILES, tiles + "," + spec);
        }
    }

    private static String read(String path) {
        try {
            return new String(Files.readAllBytes(Paths.get(path)), StandardCharsets.UTF_8).trim();
        } catch (IOException e) {
            return null;
        }
    }

    private static void write(String path, String value) throws IOException {
        try (FileOutputStream out = new FileOutputStream(path)) {
            out.write(value.getBytes(StandardCharsets.UTF_8));
        }
    }
}

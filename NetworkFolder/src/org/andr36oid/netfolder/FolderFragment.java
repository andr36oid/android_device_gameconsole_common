package org.andr36oid.netfolder;

import android.content.SharedPreferences;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemProperties;
import android.preference.EditTextPreference;
import android.preference.Preference;
import android.preference.PreferenceFragment;
import android.preference.SwitchPreference;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Collections;

/** The share's address and login, and one button. The root helper does the rest. */
public class FolderFragment extends PreferenceFragment {
    private static final File DIR = new File("/data/misc/andr36oid-netfolder");
    private static final String SERVICE = "andr36oid-netfolder";
    private static final String AT_START = "persist.andr36oid.netfolder";
    private static final File DRIVE_DIR = new File("/data/misc/andr36oid-smbd");
    private static final String DRIVE = "persist.andr36oid.smbd";
    private static final String[] TEXTS = {"server", "share", "user", "pass"};

    private final Handler mHandler = new Handler(Looper.getMainLooper());
    private final Runnable mPoll = this::show;
    private Preference mConnect;

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        addPreferencesFromResource(R.xml.folder);
        mConnect = findPreference("connect");
        mConnect.setOnPreferenceClickListener(p -> {
            run("on".equals(status()) ? "off" : "on");
            return true;
        });
        for (String key : TEXTS) {
            findPreference(key).setOnPreferenceChangeListener((p, value) -> {
                // Saved after this returns
                mHandler.post(this::show);
                return true;
            });
        }
        findPreference("at_start").setOnPreferenceChangeListener((p, on) -> {
            save();
            SystemProperties.set(AT_START, (Boolean) on ? "1" : "0");
            return true;
        });
        findPreference("drive").setOnPreferenceChangeListener((p, on) -> {
            drive((Boolean) on, false);
            mHandler.post(this::show);
            return true;
        });
        // A tap on the address row only makes a new password after a yes: people press it to read it.
        findPreference("drive_login").setOnPreferenceClickListener(p -> {
            new android.app.AlertDialog.Builder(getActivity())
                    .setTitle(R.string.drive_new_title)
                    .setMessage(R.string.drive_new_message)
                    .setPositiveButton(R.string.drive_new_yes, (d, w) -> {
                        drive(true, true);
                        show();
                    })
                    .setNegativeButton(android.R.string.cancel, null)
                    .show()
                    // A second press of A must not make it either: the pad starts on Cancel.
                    .getButton(android.content.DialogInterface.BUTTON_NEGATIVE).requestFocus();
            return true;
        });
    }

    /** The console's own drive: a password is made the first time, and again on a tap on it. */
    private void drive(boolean on, boolean newPassword) {
        final SharedPreferences prefs = getPreferenceManager().getSharedPreferences();
        if (newPassword || prefs.getString("drive_pass", "").isEmpty()) {
            prefs.edit().putString("drive_pass", Drive.newPassword()).apply();
        }
        write(DRIVE_DIR, "passwd", Drive.passwdLine(prefs.getString("drive_pass", "")));
        SystemProperties.set(DRIVE, on ? "1" : "0");
    }

    /** The console's address on the network, or null. */
    private static String address() {
        try {
            for (NetworkInterface one : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!one.isUp() || one.isLoopback()) continue;
                for (InetAddress a : Collections.list(one.getInetAddresses())) {
                    if (a instanceof Inet4Address && a.isSiteLocalAddress()) return a.getHostAddress();
                }
            }
        } catch (SocketException e) {
            // Like no network
        }
        return null;
    }

    @Override
    public void onResume() {
        super.onResume();
        show();
    }

    @Override
    public void onPause() {
        mHandler.removeCallbacks(mPoll);
        super.onPause();
    }

    private void show() {
        mHandler.removeCallbacks(mPoll);
        if (!isAdded()) return;
        for (String key : TEXTS) {
            final EditTextPreference p = (EditTextPreference) findPreference(key);
            final String text = p.getText() == null ? "" : p.getText();
            p.setSummary(key.equals("pass") && !text.isEmpty() ? getString(R.string.password_set) : text);
        }
        ((SwitchPreference) findPreference("at_start"))
                .setChecked(SystemProperties.getBoolean(AT_START, false));
        final boolean drive = SystemProperties.getBoolean(DRIVE, false);
        ((SwitchPreference) findPreference("drive")).setChecked(drive);
        final Preference login = findPreference("drive_login");
        login.setEnabled(drive);
        final String address = address();
        login.setTitle(!drive ? getString(R.string.drive_login) : address == null
                ? getString(R.string.drive_no_network) : getString(R.string.drive_address, address));
        login.setSummary(!drive ? null : getString(R.string.drive_user,
                getPreferenceManager().getSharedPreferences().getString("drive_pass", "")));
        final String status = status();
        final boolean busy = "running".equals(SystemProperties.get("init.svc." + SERVICE));
        mConnect.setEnabled(!busy);
        mConnect.setTitle("on".equals(status) ? R.string.disconnect : R.string.connect);
        mConnect.setSummary(busy ? R.string.state_working : text(status));
        if (busy) mHandler.postDelayed(mPoll, 500);
    }

    private static int text(String status) {
        switch (status) {
            case "on": return R.string.state_on;
            case "error config": return R.string.error_config;
            case "error server": return R.string.error_server;
            case "error login": return R.string.error_login;
            case "error share": return R.string.error_share;
            case "error kernel": return R.string.error_kernel;
            default: return R.string.state_off;
        }
    }

    /** What the helper wrote last, "off" when its folder is not mounted any more. */
    private static String status() {
        try {
            final String said = new String(Files.readAllBytes(new File(DIR, "status").toPath()),
                    StandardCharsets.UTF_8).trim();
            return said.equals("on") && !new String(Files.readAllBytes(
                    new File("/proc/mounts").toPath()), StandardCharsets.UTF_8)
                    .contains("/emulated/0/Network ") ? "off" : said;
        } catch (IOException e) {
            return "off";
        }
    }

    private void save() {
        final SharedPreferences prefs = getPreferenceManager().getSharedPreferences();
        final StringBuilder config = new StringBuilder();
        for (String key : TEXTS) {
            config.append(key).append('=')
                    .append(prefs.getString(key, "").replaceAll("[\\r\\n]", "").trim()).append('\n');
        }
        write("config", config.toString());
    }

    private void run(String what) {
        save();
        write("request", what);
        SystemProperties.set("ctl.start", SERVICE);
        mConnect.setEnabled(false);
        mConnect.setSummary(R.string.state_working);
        mHandler.postDelayed(mPoll, 700);
    }

    private static void write(String name, String text) {
        write(DIR, name, text);
    }

    private static void write(File dir, String name, String text) {
        final File file = new File(dir, name);
        try (FileOutputStream out = new FileOutputStream(file)) {
            // The login is nobody else's business
            file.setReadable(false, false);
            file.setReadable(true, true);
            out.write(text.getBytes(StandardCharsets.UTF_8));
        } catch (IOException e) {
            android.util.Log.w("NetworkFolder", "not written: " + name, e);
        }
    }
}

package org.andr36oid.controllers;

import android.content.ComponentName;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.content.pm.PackageManager;
import android.hardware.input.InputManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemProperties;
import android.preference.ListPreference;
import android.preference.Preference;
import android.preference.PreferenceCategory;
import android.preference.PreferenceFragment;
import android.view.InputDevice;
import android.widget.Toast;

import java.util.ArrayList;
import java.util.List;

/**
 * Settings > Controls: everything about the buttons and sticks in one place. The console's
 * own entries open the button mapper, stick calibration, controller test, joystick mouse and
 * touch controls, which used to be entries of their own on the Settings start page.
 */
public class ControllersFragment extends PreferenceFragment
        implements Preference.OnPreferenceChangeListener, InputManager.InputDeviceListener {

    /** Read by gameconsole-emu (retroarch_players); builtin or external. */
    static final String PROP_PLAYER1 = "persist.andr36oid.ra_player1";
    static final String BUILTIN = "builtin";
    static final String EXTERNAL = "external";
    /** 0-100 % of what a game asks for; init writes it to the joypad driver */
    static final String PROP_RUMBLE = "persist.andr36oid.rumble_strength";
    static final String RUMBLE_DEFAULT = "100";
    static final long RUMBLE_TEST_MS = 500;

    private final Handler mHandler = new Handler(Looper.getMainLooper());
    private InputManager mInputManager;
    private Preference mExternal;
    private Preference mButtonCheck;
    private Preference mFnStandin;
    private PreferenceCategory mConsole;

    @Override
    public void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        addPreferencesFromResource(R.xml.controls_settings);
        mInputManager = getContext().getSystemService(InputManager.class);
        addApps((PreferenceCategory) findPreference("console"));
        mButtonCheck = findPreference("button_check");
        mButtonCheck.setIntent(new Intent(getContext(), ButtonCheckActivity.class));
        mFnStandin = findPreference("fn_standin");
        mConsole = (PreferenceCategory) findPreference("console");
        mFnStandin.setOnPreferenceClickListener(pref -> {
            FnChooser.show(getActivity(), this::refreshButtons);
            return true;
        });
        mExternal = findPreference("external");
        mExternal.setIntent(new Intent(getContext(), ExternalActivity.class));
        final ListPreference player1 = (ListPreference) findPreference("player1");
        player1.setValue(player1());
        player1.setOnPreferenceChangeListener(this);
        setUpRumble();
    }

    /** The built-in pad, if it has a motor: the kernel only offers rumble where there is one */
    static InputDevice rumblePad(android.content.Context context) {
        InputManager manager=context.getSystemService(InputManager.class);
        for (int id : manager.getInputDeviceIds()) {
            final InputDevice device = manager.getInputDevice(id);
            if (device != null && device.getVendorId() == Pads.BUILTIN_VENDOR
                    && !device.isExternal() && device.getVibrator().hasVibrator()) {
                return device;
            }
        }
        return null;
    }

    private void setUpRumble() {
        if (rumblePad(getContext()) == null) {
            getPreferenceScreen().removePreference(findPreference("rumble"));
            return;
        }
        final ListPreference strength = (ListPreference) findPreference("rumble_strength");
        final String saved = SystemProperties.get(PROP_RUMBLE, RUMBLE_DEFAULT);
        strength.setValue(strength.findIndexOfValue(saved) >= 0 ? saved : RUMBLE_DEFAULT);
        strength.setOnPreferenceChangeListener((pref, value) -> {
            chooseRumble(getContext(),(String)value);
            return true;
        });
        findPreference("rumble_test").setOnPreferenceClickListener(pref -> {
            testRumble();
            return true;
        });
    }

    private void testRumble() {
        final InputDevice pad = rumblePad(getContext());
        if (pad != null) pad.getVibrator().vibrate(RUMBLE_TEST_MS);
    }

    /**
     * The line under each app's title, from the app's own translated text (2026-12-15: the rows had only names like
     * "Joystick mouse", which says little to someone new). Null when the app has no such text.
     */
    private static final java.util.Map<String, String> SUMMARIES = new java.util.HashMap<>();
    static {
        SUMMARIES.put("org.andr36oid.buttonmapper", "button_mapping_summary");
        SUMMARIES.put("org.andr36oid.stickcalibration", "cal_summary");
        SUMMARIES.put("org.andr36oid.controllertest", "test_summary");
        SUMMARIES.put("com.gameconsole.joymouse", "active_summary");
        SUMMARIES.put("org.andr36oid.touchmapper", "settings_summary");
    }

    static CharSequence appSummary(PackageManager pm, ActivityInfo info, String pkg) {
        final String name = SUMMARIES.get(pkg);
        if (name == null) return null;
        try {
            final android.content.res.Resources res = pm.getResourcesForApplication(info.applicationInfo);
            final int id = res.getIdentifier(name, "string", pkg);
            return id == 0 ? null : res.getText(id);
        } catch (PackageManager.NameNotFoundException | RuntimeException e) {
            return null;
        }
    }

    /** Fills in each app's entry from its activity, or drops it when the build lacks it. */
    private void addApps(PreferenceCategory category) {
        final PackageManager pm = getContext().getPackageManager();
        final List<Preference> entries = new ArrayList<>();
        for (int i = 0; i < category.getPreferenceCount(); i++) {
            entries.add(category.getPreference(i));
        }
        for (Preference entry : entries) {
            final ComponentName component = ComponentName.unflattenFromString(entry.getKey());
            if (component == null) {
                // One of this page's own entries
                continue;
            }
            try {
                final ActivityInfo info = pm.getActivityInfo(component, 0);
                entry.setTitle(info.loadLabel(pm));
                entry.setSummary(appSummary(pm, info, component.getPackageName()));
                entry.setIntent(new Intent().setComponent(component));
            } catch (PackageManager.NameNotFoundException e) {
                category.removePreference(entry);
            }
        }
    }

    @Override
    public void onResume() {
        super.onResume();
        mInputManager.registerInputDeviceListener(this, mHandler);
        refreshExternal();
        refreshButtons();
    }

    @Override
    public void onPause() {
        mInputManager.unregisterInputDeviceListener(this);
        super.onPause();
    }

    @Override
    public void onInputDeviceAdded(int deviceId) {
        refreshExternal();
    }

    @Override
    public void onInputDeviceRemoved(int deviceId) {
        refreshExternal();
    }

    @Override
    public void onInputDeviceChanged(int deviceId) {
        refreshExternal();
    }

    /** "No Fn, no L3/R3" and "Fn shortcuts: Vol+ and Vol- together" */
    private void refreshButtons() {
        if (getActivity() == null) return;
        mButtonCheck.setSummary(ButtonSettings.summary(getContext()));
        mFnStandin.setSummary(ButtonSettings.describeStandin(getContext(),
                ButtonSettings.fnStandin(getContext())));
        // Keeps its place: the order from the XML stays when it's added back
        final boolean show = ButtonSettings.showFnRow(getContext());
        if (show && mConsole.findPreference("fn_standin") == null) {
            mConsole.addPreference(mFnStandin);
        } else if (!show) {
            mConsole.removePreference(mFnStandin);
        }
    }

    /** The names of the connected pads, or that there are none */
    private void refreshExternal() {
        if (getActivity() == null) return;
        final List<String> names = new ArrayList<>();
        for (Pads.Pad pad : Pads.list(getContext())) {
            if (!pad.isBuiltIn()) names.add(pad.name);
        }
        mExternal.setSummary(names.isEmpty() ? getString(R.string.external_none)
                : String.join(getString(R.string.summary_separator), names));
    }

    @Override
    public void onDestroy() {
        mHandler.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    @Override
    public boolean onPreferenceChange(Preference preference, Object newValue) {
        // gameconsole-ra-players writes it into retroarch.cfg once RetroArch is closed
        choosePlayer1(getContext(),(String)newValue);
        return true;
    }

    static void choosePlayer1(android.content.Context context,String value) {
        if(!BUILTIN.equals(value)&&!EXTERNAL.equals(value))throw new IllegalArgumentException("Unknown player");
        SystemProperties.set(PROP_PLAYER1,value);
        android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.controllers.launcher"), null);
        new Handler(Looper.getMainLooper()).post(()->Toast.makeText(context,R.string.player1_later,Toast.LENGTH_LONG).show());
    }
    static void chooseRumble(android.content.Context context,String value) {
        if(!java.util.Arrays.asList(context.getResources().getStringArray(R.array.rumble_strength_values)).contains(value))throw new IllegalArgumentException("Unknown strength");
        SystemProperties.set(PROP_RUMBLE,value);
        android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.controllers.launcher"), null);
        new Handler(Looper.getMainLooper()).postDelayed(()->{InputDevice pad=rumblePad(context);if(pad!=null)pad.getVibrator().vibrate(RUMBLE_TEST_MS);},300);
    }
    static String player1() {
        return EXTERNAL.equals(SystemProperties.get(PROP_PLAYER1)) ? EXTERNAL : BUILTIN;
    }
}

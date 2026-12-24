package org.andr36oid.cpuoverclock;

import android.app.AlertDialog;
import android.os.Bundle;
import android.preference.ListPreference;
import android.preference.Preference;
import android.preference.PreferenceFragment;
import android.preference.SwitchPreference;
import android.widget.Toast;

/**
 * The Advanced page of the Performance dashboard: expert clock controls only - the maximum CPU
 * speed, the CPU overclock, the GPU/memory overclock and the undervolt. The everyday controls
 * (the mode cards, in-game options, per-app profiles) live on the dashboard and its other pages.
 * Categories with nothing the kernel supports are removed.
 */
public class OverclockFragment extends PreferenceFragment
        implements Preference.OnPreferenceChangeListener {

    private static final String KEY_CPU_CAP = "cpu_cap";
    private static final String KEY_ENABLED = "enabled";
    private static final String KEY_SPEED = "speed";
    private static final String KEY_UNDERVOLT_CATEGORY = "undervolt_category";
    private static final String KEY_UNDERVOLT = "undervolt";
    private static final String KEY_GPU_RAM_CATEGORY = "gpu_ram_category";
    private static final String KEY_GPU_OC = "gpu_oc";
    private static final String KEY_RAM_OC = "ram_oc";

    private Overclock mOverclock;
    private PerformanceProfiles mProfiles;
    private ListPreference mCpuCap;
    private SwitchPreference mEnabled;
    private ListPreference mSpeed;
    private Undervolt mUndervolt;
    private ListPreference mUndervoltLevel;
    private GpuRamOverclock mGpuRam;
    private SwitchPreference mGpuOc;
    private ListPreference mRamOc;

    @Override
    public void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        mOverclock = new Overclock(getActivity());
        mProfiles = new PerformanceProfiles(getActivity());
        addPreferencesFromResource(R.xml.advanced_settings);
        mCpuCap = (ListPreference) findPreference(KEY_CPU_CAP);
        mEnabled = (SwitchPreference) findPreference(KEY_ENABLED);
        mSpeed = (ListPreference) findPreference(KEY_SPEED);
        setUpUndervolt();
        setUpGpuRam();

        // Stock first, then the standard speeds below the top, highest first.
        final int[] caps = mProfiles.getCpuCapChoices();
        final CharSequence[] capEntries = new CharSequence[caps.length + 1];
        final CharSequence[] capValues = new CharSequence[caps.length + 1];
        capEntries[0] = getString(R.string.cpu_cap_stock,
                mProfiles.formatMhz(mOverclock.getStandardSpeed()));
        capValues[0] = "0";
        for (int i = 0; i < caps.length; i++) {
            capEntries[i + 1] = mProfiles.formatMhz(caps[i]);
            capValues[i + 1] = String.valueOf(caps[i]);
        }
        mCpuCap.setEntries(capEntries);
        mCpuCap.setEntryValues(capValues);
        if (caps.length == 0) {
            mCpuCap.setEnabled(false);
        }
        mCpuCap.setOnPreferenceChangeListener(this);

        if (!mOverclock.isSupported()) {
            mEnabled.setEnabled(false);
            mEnabled.setSummary(R.string.overclock_unsupported);
            mSpeed.setEnabled(false);
            return;
        }
        final int[] speeds = mOverclock.getSpeeds();
        final CharSequence[] entries = new CharSequence[speeds.length];
        final CharSequence[] values = new CharSequence[speeds.length];
        for (int i = 0; i < speeds.length; i++) {
            entries[i] = mOverclock.formatSpeed(speeds[i]);
            values[i] = String.valueOf(speeds[i]);
        }
        mSpeed.setEntries(entries);
        mSpeed.setEntryValues(values);
        mEnabled.setOnPreferenceChangeListener(this);
        mSpeed.setOnPreferenceChangeListener(this);
    }

    @Override
    public void onResume() {
        super.onResume();
        // The tiles or FN + R1 may have switched things in the meantime.
        update();
        // ... or do so while this page is open
        PerformanceProfiles.unwatch(getActivity(), mProfileWatch);
        mProfileWatch = PerformanceProfiles.watch(getActivity(), this::update);
    }

    @Override
    public void onPause() {
        super.onPause();
        PerformanceProfiles.unwatch(getActivity(), mProfileWatch);
        mProfileWatch = null;
    }

    private android.content.SharedPreferences.OnSharedPreferenceChangeListener mProfileWatch;

    @Override
    public boolean onPreferenceChange(Preference preference, Object newValue) {
        final boolean done;
        if (preference == mGpuOc || preference == mRamOc) {
            final String dev = preference == mGpuOc ? GpuRamOverclock.GPU : GpuRamOverclock.DMC;
            final int hz = preference == mGpuOc
                    ? ((Boolean) newValue ? GpuRamOverclock.getSpeeds(dev)[0] : 0)
                    : Integer.parseInt((String) newValue);
            if (GpuRamOverclock.isExperimental(hz)) {
                // The experimental memory speed only after the warning
                new AlertDialog.Builder(getActivity())
                        .setTitle(R.string.ram_oc_warning_title)
                        .setMessage(R.string.ram_oc_warning)
                        .setPositiveButton(R.string.ram_oc_warning_ok,
                                (d, w) -> setGpuRam(dev, hz))
                        .setNegativeButton(android.R.string.cancel, null)
                        .show();
            } else {
                setGpuRam(dev, hz);
            }
            return false;
        }
        if (preference == mCpuCap) {
            done = mProfiles.setCpuCap(Integer.parseInt((String) newValue));
        } else if (preference == mUndervoltLevel) {
            done = mUndervolt.set(Integer.parseInt((String) newValue));
        } else if (preference == mEnabled) {
            done = mOverclock.setOn((Boolean) newValue);
        } else {
            done = mOverclock.setChosenSpeed(Integer.parseInt((String) newValue));
        }
        if (!done) {
            Toast.makeText(getActivity(), preference == mUndervoltLevel
                    ? R.string.undervolt_failed : R.string.overclock_failed,
                    Toast.LENGTH_SHORT).show();
        }
        // Shows what the kernel ended up with rather than what was asked for.
        update();
        return false;
    }

    private void update() {
        updateCpuCap();
        updateUndervolt();
        updateGpuRam();

        if (!mOverclock.isSupported()) {
            return;
        }
        final boolean on = mOverclock.isOn();
        mEnabled.setChecked(on);
        mEnabled.setSummary(on
                ? getString(R.string.overclock_switch_on,
                        mOverclock.formatSpeed(mOverclock.getMaxSpeed()))
                : getString(R.string.overclock_switch_off,
                        mOverclock.formatSpeed(mOverclock.getMaxSpeed())));
        final int chosen = mOverclock.getChosenSpeed();
        mSpeed.setValue(String.valueOf(chosen));
        mSpeed.setSummary(mOverclock.formatSpeed(chosen));
    }

    private void setUpGpuRam() {
        mGpuRam = new GpuRamOverclock(getActivity());
        final int[] gpu = GpuRamOverclock.getSpeeds(GpuRamOverclock.GPU);
        final int[] ram = GpuRamOverclock.getSpeeds(GpuRamOverclock.DMC);
        if (gpu.length == 0 && ram.length == 0) {
            getPreferenceScreen().removePreference(findPreference(KEY_GPU_RAM_CATEGORY));
            return;
        }
        mGpuOc = (SwitchPreference) findPreference(KEY_GPU_OC);
        mRamOc = (ListPreference) findPreference(KEY_RAM_OC);
        if (gpu.length == 0) {
            mGpuOc.setEnabled(false);
            mGpuOc.setSummary(R.string.gpu_ram_unsupported);
        } else {
            mGpuOc.setOnPreferenceChangeListener(this);
        }
        if (ram.length == 0) {
            mRamOc.setEnabled(false);
            mRamOc.setSummary(R.string.gpu_ram_unsupported);
            return;
        }
        // Off (the stock top), then the overclock speeds, lowest first
        final CharSequence[] entries = new CharSequence[ram.length + 1];
        final CharSequence[] values = new CharSequence[ram.length + 1];
        entries[0] = getString(R.string.ram_oc_off, mGpuRam.ramStockMhz());
        values[0] = "0";
        for (int i = 0; i < ram.length; i++) {
            entries[i + 1] = mGpuRam.ramLabel(ram[i]);
            values[i + 1] = String.valueOf(ram[i]);
        }
        mRamOc.setEntries(entries);
        mRamOc.setEntryValues(values);
        mRamOc.setOnPreferenceChangeListener(this);
    }

    private void setGpuRam(String dev, int hz) {
        if (hz == 0) {
            setGpuRam(dev, 0, false);
            return;
        }
        // owner 2026-12-19: asked each time a speed is set
        new android.app.AlertDialog.Builder(getActivity())
                .setMessage(R.string.keep_question)
                .setPositiveButton(R.string.keep_every_boot, (d, w) -> setGpuRam(dev, hz, true))
                .setNegativeButton(R.string.keep_until_restart, (d, w) -> setGpuRam(dev, hz, false))
                .setOnCancelListener(d -> update())
                .show();
    }

    private void setGpuRam(String dev, int hz, boolean everyBoot) {
        if (!mGpuRam.applyChoice(dev, hz, mProfiles, everyBoot)) {
            Toast.makeText(getActivity(), R.string.gpu_ram_failed, Toast.LENGTH_SHORT).show();
        }
        update();
    }

    private void updateGpuRam() {
        if (mGpuRam == null) {
            return;
        }
        if (mGpuOc != null && mGpuOc.isEnabled()) {
            final int[] gpu = GpuRamOverclock.getSpeeds(GpuRamOverclock.GPU);
            final int stock = GpuRamOverclock.getStockMax(GpuRamOverclock.GPU,
                    PerformanceProfiles.readAvailable(GpuRamOverclock.GPU));
            final boolean on = mGpuRam.getChosen(GpuRamOverclock.GPU) > 0;
            mGpuOc.setChecked(on);
            mGpuOc.setSummary(getString(on ? R.string.gpu_oc_on : R.string.gpu_oc_off,
                    getString(R.string.speed_mhz, gpu[gpu.length - 1] / 1000000),
                    getString(R.string.speed_mhz, stock / 1000000)));
        }
        if (mRamOc != null && mRamOc.isEnabled()) {
            final int hz = mGpuRam.getChosen(GpuRamOverclock.DMC);
            mRamOc.setValue(String.valueOf(hz));
            mRamOc.setSummary(hz == 0 ? getString(R.string.ram_oc_off, mGpuRam.ramStockMhz())
                    : mGpuRam.ramLabel(hz));
        }
    }

    private void setUpUndervolt() {
        mUndervolt = new Undervolt();
        if (!mUndervolt.isSupported()) {
            getPreferenceScreen().removePreference(findPreference(KEY_UNDERVOLT_CATEGORY));
            return;
        }
        mUndervoltLevel = (ListPreference) findPreference(KEY_UNDERVOLT);
        final int[] steps = Undervolt.STEPS_UV;
        final CharSequence[] entries = new CharSequence[steps.length];
        final CharSequence[] values = new CharSequence[steps.length];
        for (int i = 0; i < steps.length; i++) {
            entries[i] = steps[i] == 0 ? getString(R.string.undervolt_off)
                    : getString(R.string.undervolt_step, steps[i] / 1000);
            values[i] = String.valueOf(steps[i]);
        }
        mUndervoltLevel.setEntries(entries);
        mUndervoltLevel.setEntryValues(values);
        mUndervoltLevel.setOnPreferenceChangeListener(this);
    }

    private void updateUndervolt() {
        if (mUndervoltLevel == null) {
            return;
        }
        final int uv = mUndervolt.get();
        mUndervoltLevel.setValue(String.valueOf(uv));
        mUndervoltLevel.setSummary(uv <= 0 ? getString(R.string.undervolt_off)
                : getString(R.string.undervolt_step, uv / 1000));
    }

    private void updateCpuCap() {
        final int cap = mProfiles.getCpuCap();
        mCpuCap.setValue(String.valueOf(cap));
        final String state;
        if (cap == 0) {
            state = getString(R.string.cpu_cap_none);
        } else if (mOverclock.isOn()) {
            state = getString(R.string.cpu_cap_on_hold, mProfiles.formatMhz(cap));
        } else if (mProfiles.getActiveCpuCap() > 0) {
            state = getString(R.string.cpu_cap_active,
                    mProfiles.formatMhz(mProfiles.getActiveCpuCap()));
        } else {
            state = getString(R.string.cpu_cap_profile_lower, mProfiles.formatMhz(cap),
                    mProfiles.formatMhz(mProfiles.getProfileCpuMax()));
        }
        mCpuCap.setSummary(state + "\n" + getString(R.string.cpu_cap_note));
    }
}

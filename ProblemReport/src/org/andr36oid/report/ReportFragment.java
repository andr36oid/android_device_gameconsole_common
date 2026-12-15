package org.andr36oid.report;

import android.app.AlertDialog;
import android.app.NotificationManager;
import android.os.DropBoxManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.preference.EditTextPreference;
import android.preference.Preference;
import android.preference.PreferenceFragment;
import android.text.TextUtils;
import android.view.View;
import android.widget.Button;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.text.DateFormat;
import java.util.Date;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** One page: an optional description, a Save button with progress, and what gets kept. */
public class ReportFragment extends PreferenceFragment {

    private static final long POLL_MS = 500;
    /** How long the service may take to show up after ctl.start before we call it failed. */
    private static final long START_GRACE_MS = 5000;

    private final Handler mHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService mCrashReader = Executors.newSingleThreadExecutor();
    private final Runnable mPoll = new Runnable() {
        @Override
        public void run() {
            poll();
        }
    };

    private EditTextPreference mNote;
    private Preference mSave;
    private Preference mLastStart;
    private String mPocketQrSummary;
    /** When we started a report, 0 if this page didn't start one. */
    private long mStartedAt;

    @Override
    public void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        addPreferencesFromResource(R.xml.report);
        mNote = (EditTextPreference) findPreference("note");
        mSave = findPreference("save");
        mLastStart = findPreference("last_start");

        mNote.setOnPreferenceChangeListener((pref, value) -> {
            showNote((String) value);
            return true;
        });
        findPreference("recent_crashes").setOnPreferenceClickListener(pref -> {
            loadCrashes(false);
            return true;
        });
        findPreference("qr").setOnPreferenceClickListener(pref -> {
            if (mPocketQrSummary != null) {
                showCode(mPocketQrSummary);
            } else {
                loadCrashes(true);
            }
            return true;
        });
        mSave.setOnPreferenceClickListener(pref -> {
            confirm();
            return true;
        });
        // The launcher offers a hardware fact block for the owner to review. Add it to the editable note;
        // the existing Save confirmation still controls collection and export.
        if (savedInstanceState != null) {
            mPocketQrSummary = savedInstanceState.getString("pocket_qr_summary");
        }
        String facts = getActivity().getIntent().getStringExtra(android.content.Intent.EXTRA_TEXT);
        if (facts != null && !facts.isEmpty() && facts.length() <= 32768) {
            mPocketQrSummary = PocketReportText.summary(facts);
            String before = mNote.getText();
            mNote.setText((before == null || before.isEmpty() ? "" : before + "\n\n") + facts);
            getActivity().getIntent().removeExtra(android.content.Intent.EXTRA_TEXT);
        }
        showNote(mNote.getText());
    }

    @Override
    public void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        outState.putString("pocket_qr_summary", mPocketQrSummary);
    }

    @Override
    public void onResume() {
        super.onResume();
        if (Reporter.crashRecord() != null) {
            mLastStart.setSummary(R.string.last_start_crash);
        } else {
            mLastStart.setSummary(Reporter.hasPreviousLog()
                    ? R.string.last_start_kept : R.string.last_start_none);
        }
        // Opened from the crash notification, or back on the page: that's seen now.
        getActivity().getSystemService(NotificationManager.class)
                .cancel(CrashNoticeReceiver.NOTIFICATION_ID);
        showBootBudget();
        poll();
    }

    @Override
    public void onPause() {
        mHandler.removeCallbacks(mPoll);
        super.onPause();
    }

    @Override
    public void onDestroy() {
        mCrashReader.shutdownNow();
        super.onDestroy();
    }

    private void showBootBudget() {
        final Preference preference = findPreference("boot_budget");
        final String[] sample = Reporter.bootBudget();
        if (sample == null) {
            preference.setSummary(R.string.boot_budget_empty);
            return;
        }
        final String mode = getString("linux".equals(sample[1])
                ? R.string.boot_budget_linux : R.string.boot_budget_android);
        final double seconds = Long.parseLong(sample[2]) / 1000.0;
        final double median = Long.parseLong(sample[3]) / 1000.0;
        if (median == 0) {
            preference.setSummary(getString(R.string.boot_budget_first, mode, seconds));
        } else {
            preference.setSummary(getString("1".equals(sample[4])
                    ? R.string.boot_budget_slow : R.string.boot_budget_sample, mode, seconds, median));
        }
    }

    private void loadCrashes(boolean qr) {
        final DropBoxManager box = getActivity().getSystemService(DropBoxManager.class);
        final Preference button = findPreference(qr ? "qr" : "recent_crashes");
        button.setEnabled(false);
        mCrashReader.execute(() -> {
            final List<RecentCrashes.Crash> crashes = RecentCrashes.list(box);
            mHandler.post(() -> {
                button.setEnabled(true);
                if (!isResumed()) return;
                if (qr) {
                    showCode(crashes.isEmpty() ? "no app crash kept"
                            : ShortReport.crashDetail(crashes.get(0)));
                } else {
                    showCrashes(box, crashes);
                }
            });
        });
    }

    private void showCrashes(DropBoxManager box, List<RecentCrashes.Crash> crashes) {
        final AlertDialog.Builder list = new AlertDialog.Builder(getActivity())
                .setTitle(R.string.recent_crashes_title)
                .setNegativeButton(android.R.string.cancel, null);
        if (crashes.isEmpty()) {
            list.setMessage(R.string.recent_crashes_empty).show();
            return;
        }
        final DateFormat date = DateFormat.getDateTimeInstance();
        final String[] labels = new String[crashes.size()];
        for (int i = 0; i < labels.length; i++) {
            final RecentCrashes.Crash crash = crashes.get(i);
            labels[i] = date.format(new Date(crash.time)) + " · " + crash.tag
                    + (crash.summary.isEmpty() ? "" : "\n" + crash.summary);
        }
        list.setItems(labels, (dialog, index) -> {
            final RecentCrashes.Crash crash = crashes.get(index);
            mCrashReader.execute(() -> {
                final String excerpt = RecentCrashes.excerpt(box, crash);
                mHandler.post(() -> {
                    if (isResumed()) showCrash(crash, excerpt);
                });
            });
        }).show();
    }

    private void showCrash(RecentCrashes.Crash crash, String excerpt) {
        final ScrollView scroll = new ScrollView(getActivity());
        final TextView message = new TextView(getActivity());
        message.setTypeface(android.graphics.Typeface.MONOSPACE);
        final int pad = Math.round(getResources().getDisplayMetrics().density * 16);
        message.setPadding(pad, pad, pad, pad);
        if (excerpt == null) message.setText(R.string.recent_crash_expired);
        else message.setText(excerpt);
        scroll.addView(message);
        new AlertDialog.Builder(getActivity())
                .setTitle(crash.tag)
                .setView(scroll)
                .setPositiveButton(R.string.recent_crash_qr,
                        (dialog, which) -> showCode(ShortReport.crashDetail(crash)))
                .setNegativeButton(android.R.string.cancel, null)
                .show();
    }

    private void showNote(String note) {
        mNote.setSummary(TextUtils.isEmpty(note) ? getString(R.string.note_hint) : note);
    }

    /** Nothing but the code, as large as the screen lets it be. Any press closes it. */
    private void showCode(String detail) {
        final android.graphics.Point screen = new android.graphics.Point();
        getActivity().getWindowManager().getDefaultDisplay().getRealSize(screen);
        final android.widget.ImageView view = new android.widget.ImageView(getActivity());
        final String payload = ShortReport.text(getActivity(), detail);
        view.setImageBitmap(ShortReport.code(payload, Math.min(screen.x, screen.y) * 92 / 100));
        view.setScaleType(android.widget.ImageView.ScaleType.CENTER);
        view.setBackgroundColor(0xff000000);
        view.setContentDescription(payload);
        final android.app.Dialog dialog = new android.app.Dialog(getActivity(),
                android.R.style.Theme_Black_NoTitleBar_Fullscreen);
        dialog.setContentView(view);
        dialog.setOnKeyListener((d, key, event) -> {
            if (event.getAction() == android.view.KeyEvent.ACTION_UP) {
                d.dismiss();
            }
            return true;
        });
        view.setOnClickListener(v -> dialog.dismiss());
        dialog.show();
    }

    /** Says where the report goes and what is in it, then saves on a yes. */
    private void confirm() {
        if (Reporter.serviceRunning()) return;
        final AlertDialog d = new AlertDialog.Builder(getActivity())
                .setTitle(R.string.confirm_title)
                .setMessage(R.string.confirm_message)
                .setPositiveButton(R.string.confirm_save, (dialog, which) -> save())
                .setNegativeButton(android.R.string.cancel, null)
                .create();
        // A saves right away; up moves to the long text, which then scrolls with the d-pad
        d.setOnShowListener(dialog -> {
            final View message = d.findViewById(android.R.id.message);
            if (message != null) message.setFocusable(true);
            final Button b = d.getButton(AlertDialog.BUTTON_POSITIVE);
            if (b != null) b.requestFocus();
        });
        d.show();
    }

    private void save() {
        if (Reporter.serviceRunning()) return;
        if (!Reporter.start(mNote.getText())) {
            mSave.setSummary(getString(R.string.save_failed, getString(R.string.error_start)));
            return;
        }
        mStartedAt = SystemClock.elapsedRealtime();
        mSave.setEnabled(false);
        mSave.setSummary(getString(R.string.save_running, getString(R.string.step_system), 1, 8));
        mHandler.removeCallbacks(mPoll);
        mHandler.postDelayed(mPoll, POLL_MS);
    }

    private void poll() {
        mHandler.removeCallbacks(mPoll);
        final boolean running = Reporter.serviceRunning();
        final Reporter.Status s = Reporter.readStatus();

        if (running || (mStartedAt != 0 && s.state != Reporter.DONE
                && s.state != Reporter.FAILED
                && SystemClock.elapsedRealtime() - mStartedAt < START_GRACE_MS)) {
            mSave.setEnabled(false);
            if (s.state == Reporter.RUNNING) {
                mSave.setSummary(getString(R.string.save_running, stepName(s.text),
                        s.step, s.steps));
            } else if (mStartedAt == 0 && Reporter.bootReportRunning()) {
                // The start-up report (make-report.txt) is still looking or collecting
                mSave.setSummary(R.string.save_busy);
            }
            mHandler.postDelayed(mPoll, POLL_MS);
            return;
        }

        mSave.setEnabled(true);
        final boolean ours = mStartedAt != 0;
        mStartedAt = 0;
        switch (s.state) {
            case Reporter.DONE:
                mSave.setSummary(getString(R.string.save_done, s.text));
                if (ours) {
                    Toast.makeText(getActivity(), getString(R.string.save_done_toast, s.text),
                            Toast.LENGTH_LONG).show();
                    // the description belongs to this report, start fresh for the next one
                    mNote.setText(null);
                    showNote(null);
                }
                break;
            case Reporter.FAILED:
                mSave.setSummary(getString(R.string.save_failed, errorText(s.text)));
                break;
            case Reporter.RUNNING:
                // the service ended without its last line (killed, or a reboot)
                mSave.setSummary(getString(R.string.save_failed,
                        getString(R.string.error_stopped)));
                break;
            default:
                if (ours) {
                    mSave.setSummary(getString(R.string.save_failed,
                            getString(R.string.error_start)));
                } else {
                    mSave.setSummary(R.string.save_summary_file);
                }
                break;
        }
    }

    private String stepName(String step) {
        switch (step) {
            case "system": return getString(R.string.step_system);
            case "logcat": return getString(R.string.step_logcat);
            case "kernel": return getString(R.string.step_kernel);
            case "crashes": return getString(R.string.step_crashes);
            case "power": return getString(R.string.step_power);
            case "devices": return getString(R.string.step_devices);
            case "apps": return getString(R.string.step_apps);
            case "saving": return getString(R.string.step_saving);
            default: return step;
        }
    }

    private String errorText(String code) {
        switch (code) {
            case "no_storage": return getString(R.string.error_no_room);
            case "cant_write": return getString(R.string.error_cant_write);
            default: return getString(R.string.error_stopped);
        }
    }
}

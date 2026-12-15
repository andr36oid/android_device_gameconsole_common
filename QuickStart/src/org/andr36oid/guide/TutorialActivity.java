package org.andr36oid.guide;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ActivityNotFoundException;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.database.ContentObserver;
import android.media.MediaPlayer;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.os.StatFs;
import android.os.SystemProperties;
import android.os.storage.StorageManager;
import android.os.storage.StorageVolume;
import android.provider.Settings;
import android.text.TextUtils;
import android.text.format.Formatter;
import android.util.Log;
import android.util.SparseBooleanArray;
import android.util.TypedValue;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;

/**
 * A hands-on tutorial that runs once after the setup wizard, and from the guide (X). Each step
 * asks the user to press something and ticks it off when it sees it happen. Every step can be
 * skipped (Select or the Skip step button), B goes back a step, and Skip tutorial jumps to the
 * last page, so the user is never stuck.
 *
 * <p>FN never reaches apps: the window manager turns it into Home and runs the FN shortcuts
 * itself. So the FN steps watch the result instead: going home for FN alone, the brightness
 * setting for FN + Vol, the window focus for FN + Y (the shade takes it), and
 * sys.joymouse.active for the joystick mouse.
 *
 * <p>On the first start the first-start launcher is the home app (see FirstStart), so FN alone
 * is seen exactly: the launcher gets the home intent and tells us (onHome). The tutorial always
 * comes back then, since the launcher is no real home screen, and every way out goes through
 * FirstStart.finish, which gives home back to the home screen. Opened from the guide later,
 * going home shows up as onUserLeaveHint, and leaving on a step without FN counts as leaving.
 */
public class TutorialActivity extends Activity {

    private static final String TAG = "Tutorial";

    static final String ACTION_TUTORIAL = "org.andr36oid.guide.action.TUTORIAL";

    private static final String JOYMOUSE_PACKAGE = "com.gameconsole.joymouse";
    private static final String JOYMOUSE_ACTIVE_PROPERTY = "sys.joymouse.active";
    // Intent.ACTION_CLOSE_SYSTEM_DIALOGS reason when the power menu opens
    private static final String REASON_GLOBAL_ACTIONS = "globalactions";

    /** How long the home screen stays up before the tutorial comes back after FN. */
    private static final long RETURN_DELAY_MS = 2000;
    /** How often FN may take the user out of one FN step before it counts as leaving. */
    private static final int MAX_RETURNS = 2;
    private static final long MOUSE_POLL_MS = 300;
    private static final long FOCUS_CHECK_MS = 300;
    private static final float STICK_THRESHOLD = 0.6f;

    /** Settings > Controls > Buttons on this console, in the Controls app */
    private static final String CHECK_PACKAGE = "org.andr36oid.controllers";
    private static final String CHECK_ACTIVITY = CHECK_PACKAGE + ".ButtonCheckActivity";
    private static final int REQUEST_CHECK = 1;

    private static final int STEP_WELCOME = 0;
    private static final int STEP_FACE = 1;
    private static final int STEP_DPAD = 2;
    private static final int STEP_STICKS = 3;
    private static final int STEP_SOUND = 12;
    private static final int STEP_SHOULDERS = 4;
    private static final int STEP_HOME = 5;
    private static final int STEP_BRIGHTNESS = 6;
    private static final int STEP_SHADE = 7;
    private static final int STEP_MOUSE = 8;
    private static final int STEP_POWER = 9;
    private static final int STEP_GAMES = 10;
    private static final int STEP_DONE = 11;

    /** The tutorial on screen or in the background in this process, if any. */
    private static TutorialActivity sInstance;
    private static boolean sCrashHandlerSet;

    private static final class Step {
        final int id;
        final int title;
        final int body;
        final int[] tasks;
        // Keys that tick off tasks, in the same order; 0 for tasks that aren't key presses
        final int[] keys;
        boolean[] done;

        Step(int id, int title, int body, int[] tasks, int[] keys) {
            this.id = id;
            this.title = title;
            this.body = body;
            this.tasks = tasks;
            this.keys = keys;
            this.done = new boolean[tasks.length];
        }

        boolean allDone() {
            for (boolean d : done) {
                if (!d) return false;
            }
            return true;
        }

        /** FN is part of the step, so a trip to the home screen gets undone. */
        boolean usesFn() {
            return id == STEP_HOME || id == STEP_BRIGHTNESS || id == STEP_SHADE
                    || id == STEP_MOUSE;
        }
    }

    private final Handler mHandler = new Handler(Looper.getMainLooper());
    private final List<Step> mSteps = new ArrayList<>();
    // Keys whose down was used by a step: their up is swallowed too, so no fallback key
    // (A is center, B is Back) and no half click is left over
    private final SparseBooleanArray mSwallowUp = new SparseBooleanArray();

    private int mIndex;
    // Where Back goes from the last page after Skip tutorial
    private int mSkippedFrom = -1;
    // The stick check and the sound check are shown on a first start even when the rest is
    // skipped: they are where a wrong stick direction or silent speaker gets fixed.
    private boolean mSkipping;
    private boolean mSeenSticks;
    private boolean mSeenSound;
    /**
     * The console has no FN button (the user said so, or ButtonSettings knows): the FN steps
     * teach what stands in for it instead (FnChooser), see fnText.
     */
    private boolean mNoFn;
    // What the FN steps say instead of FN, while mNoFn
    private String mFnLabel;
    // Buttons on this console is open on top
    private boolean mCheckOpen;
    private boolean mResumed;
    private boolean mReturnPending;
    // The first start: the first-start launcher is home and tells us about FN
    private boolean mFirstStart;
    // A page of the setup wizard (SetupTutorialActivity): Home and the shade are off until
    // the setup is done, so those two steps only describe them
    private boolean mInSetup;
    private int mLeaves;
    private CharSequence mNote;

    private TextView mStepLabel;
    private ProgressBar mProgress;
    private ScrollView mTextScroll;
    private TextView mTitle;
    private TextView mBody;
    private View mSide;
    private LinearLayout mTasks;
    private FrameLayout mExtra;
    private TextView mNoteView;
    private Button mBack;
    private Button mSecondary;
    private Button mNoFnButton;
    private Button mCheckButton;
    private Button mNext;
    private StickView mStickView;

    // Detectors, only active on their step
    private ContentObserver mBrightnessObserver;
    private float mLastBrightness;
    private BroadcastReceiver mPowerReceiver;
    private boolean mScreenWentOff;
    private boolean mMousePolling;
    private final float[] mStickAxes = new float[4];

    // Sound check (issue #5): the looping tune, and the intended stick-fix values so a chip
    // shows its new state right away, before the helper reports back
    private MediaPlayer mSound;
    private boolean[] mStickFlags;
    private boolean mStickSwap;

    /** Whether a tutorial is open in this process, on screen or not. */
    static boolean isAlive() {
        return sInstance != null && !sInstance.isDestroyed();
    }

    /**
     * The first-start launcher came to the front. With no tutorial open, that's the end of the
     * setup wizard or a start of the console: open it. Otherwise it was FN.
     */
    static void onHome(Context context) {
        if (isAlive() && !sInstance.isFinishing()) {
            sInstance.onHomePressed();
        } else {
            open(context);
        }
    }

    /** Opens the tutorial, or brings it back to the front right away. */
    static void open(Context context) {
        if (isAlive() && !sInstance.isFinishing()) {
            sInstance.mHandler.removeCallbacks(sInstance.mReturnRunnable);
            sInstance.mReturnPending = false;
            sInstance.bringToFront();
            return;
        }
        try {
            // Runs as the system uid, so it may start activities from the background
            context.startActivity(new Intent(context, TutorialActivity.class)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        } catch (RuntimeException e) {
            // The launcher's page stays, and the watchdog hands home back
            Log.w(TAG, "Couldn't open the tutorial", e);
        }
    }

    /** Closes the tutorial if it's open, for when the first start ended from elsewhere. */
    static void close() {
        if (isAlive() && !sInstance.isFinishing()) {
            sInstance.finish();
        }
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        sInstance = this;
        mInSetup = SetupPages.isPage(this);
        mFirstStart = !mInSetup && FirstStart.isActive(this);
        if (mFirstStart) {
            setCrashHandler();
            mHandler.post(mHeartbeat);
        }
        buildSteps();

        setContentView(R.layout.tutorial_activity);
        mStepLabel = findViewById(R.id.step_label);
        mProgress = findViewById(R.id.progress);
        mTextScroll = findViewById(R.id.text_scroll);
        mTitle = findViewById(R.id.title);
        mBody = findViewById(R.id.body);
        mSide = findViewById(R.id.side);
        mTasks = findViewById(R.id.tasks);
        mExtra = findViewById(R.id.extra);
        mNoteView = findViewById(R.id.note);
        mBack = findViewById(R.id.back);
        mSecondary = findViewById(R.id.secondary);
        mNoFnButton = findViewById(R.id.no_fn);
        mCheckButton = findViewById(R.id.check_buttons);
        mNext = findViewById(R.id.next);

        mBack.setOnClickListener(v -> goBack());
        mSecondary.setOnClickListener(v -> {
            if (current().id == STEP_DONE) {
                openGuide();
            } else {
                skipTutorial();
            }
        });
        mNext.setOnClickListener(v -> goNext());
        mNoFnButton.setOnClickListener(v -> {
            final boolean firstSaid = !mNoFn;
            if (firstSaid) {
                // Saved for the whole system; Start + Vol- stands in unless the user picks
                // something else. Once said, the button changes the stand-in instead.
                ButtonSettings.addMissing(this, "fn");
                mNoFn = true;
                showStep(skipForward(mIndex));
            }
            FnChooser.show(this, () -> {
                // "The Fn button" there takes the answer back
                mNoFn = !ButtonSettings.hasFn(this);
                showStep(skipForward(mIndex));
            }, () -> {
                // Cancel right after saying "no Fn" takes that back too: nothing changes
                if (!firstSaid) return;
                ButtonSettings.removeMissing(this, "fn");
                mNoFn = !ButtonSettings.hasFn(this);
                showStep(skipForward(mIndex));
            });
        });
        mCheckButton.setOnClickListener(v -> openButtonCheck());
        mProgress.setMax(mSteps.size() - 1);

        int start = 0;
        if (savedInstanceState == null && mFirstStart) {
            // The first start after a restart or a crash: go on where it was
            start = restoreProgress();
        } else if (savedInstanceState != null) {
            start = savedInstanceState.getInt("step", 0);
            mSkippedFrom = savedInstanceState.getInt("skipped_from", -1);
            mSkipping = savedInstanceState.getBoolean("skipping", false);
            mSeenSticks = savedInstanceState.getBoolean("seen_sticks", false);
            mSeenSound = savedInstanceState.getBoolean("seen_sound", false);
            mNoFn = savedInstanceState.getBoolean("no_fn", false);
            for (int i = 0; i < mSteps.size(); i++) {
                final boolean[] done = savedInstanceState.getBooleanArray("done" + i);
                if (done != null && done.length == mSteps.get(i).done.length) {
                    mSteps.get(i).done = done;
                }
            }
        }
        if (!ButtonSettings.hasFn(this)) {
            mNoFn = true;
        }
        showStep(skipForward(Math.max(0, Math.min(start, mSteps.size() - 1))));
    }

    // ---- First start: progress kept across restarts and crashes

    private static final String PROGRESS_PREFS = "tutorial_progress";

    /**
     * Saves the step, where Skip tutorial came from, No FN and the ticks, on the first start
     * only.
     */
    private void saveProgress() {
        if (!mFirstStart) {
            return;
        }
        final SharedPreferences.Editor editor = getSharedPreferences(PROGRESS_PREFS,
                Context.MODE_PRIVATE).edit().clear()
                .putInt("steps", mSteps.size())
                .putInt("step", mIndex)
                .putInt("skipped_from", mSkippedFrom)
                .putBoolean("skipping", mSkipping)
                .putBoolean("seen_sticks", mSeenSticks)
                .putBoolean("seen_sound", mSeenSound)
                .putBoolean("no_fn", mNoFn);
        for (int i = 0; i < mSteps.size(); i++) {
            final StringBuilder done = new StringBuilder();
            for (boolean d : mSteps.get(i).done) {
                done.append(d ? '1' : '0');
            }
            editor.putString("done" + i, done.toString());
        }
        editor.apply();
    }

    /** The step to start on, from saveProgress. 0 if nothing (or another build's) was saved. */
    private int restoreProgress() {
        final SharedPreferences prefs = getSharedPreferences(PROGRESS_PREFS,
                Context.MODE_PRIVATE);
        if (prefs.getInt("steps", -1) != mSteps.size()) {
            return 0;
        }
        mSkippedFrom = prefs.getInt("skipped_from", -1);
        mSkipping = prefs.getBoolean("skipping", false);
        mSeenSticks = prefs.getBoolean("seen_sticks", false);
        mSeenSound = prefs.getBoolean("seen_sound", false);
        mNoFn = prefs.getBoolean("no_fn", false);
        for (int i = 0; i < mSteps.size(); i++) {
            final String done = prefs.getString("done" + i, null);
            final boolean[] ticks = mSteps.get(i).done;
            if (done == null || done.length() != ticks.length) {
                continue;
            }
            for (int t = 0; t < ticks.length; t++) {
                ticks[t] = done.charAt(t) == '1';
            }
        }
        return prefs.getInt("step", 0);
    }

    /** Forgets the saved progress, once the first start is over. */
    static void clearProgress(Context context) {
        context.getSharedPreferences(PROGRESS_PREFS, Context.MODE_PRIVATE).edit().clear()
                .apply();
    }

    // The built-in joypad's reported axes decide this, not a profile name or a DT path.
    static boolean hasStickAxes() {
        for (int id : InputDevice.getDeviceIds()) {
            final InputDevice device = InputDevice.getDevice(id);
            if (device == null || device.isVirtual() || device.isExternal()
                    || !device.supportsSource(InputDevice.SOURCE_JOYSTICK)) continue;
            final InputDevice.MotionRange x = device.getMotionRange(MotionEvent.AXIS_X,
                    InputDevice.SOURCE_JOYSTICK);
            final InputDevice.MotionRange z = device.getMotionRange(MotionEvent.AXIS_Z,
                    InputDevice.SOURCE_JOYSTICK);
            if ((x != null && x.getRange() > 0) || (z != null && z.getRange() > 0)) return true;
        }
        return false;
    }

    private void buildSteps() {
        final boolean fnShortcuts = SystemProperties.getBoolean("ro.andr36oid.fn_hotkeys", false);
        final boolean mouse = hasPackage(JOYMOUSE_PACKAGE);

        add(STEP_WELCOME, R.string.tutorial_welcome_title, R.string.tutorial_welcome_body);
        add(STEP_FACE, R.string.tutorial_face_title, R.string.tutorial_face_body,
                new int[] {R.string.tutorial_press_a, R.string.tutorial_press_b,
                        R.string.tutorial_press_x, R.string.tutorial_press_y},
                new int[] {KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_BUTTON_B,
                        KeyEvent.KEYCODE_BUTTON_X, KeyEvent.KEYCODE_BUTTON_Y});
        add(STEP_DPAD, R.string.tutorial_dpad_title, R.string.tutorial_dpad_body,
                new int[] {R.string.tutorial_dpad_up, R.string.tutorial_dpad_down,
                        R.string.tutorial_dpad_left, R.string.tutorial_dpad_right},
                new int[] {KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN,
                        KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT});
        if (hasStickAxes()) {
            add(STEP_STICKS, R.string.tutorial_sticks_title, R.string.tutorial_sticks_body,
                    new int[] {R.string.tutorial_stick_left, R.string.tutorial_stick_right,
                            R.string.tutorial_stick_click},
                    new int[] {0, 0, 0});
        }
        // A/V check (issue #5): the sound check sits right after the stick screen
        add(STEP_SOUND, R.string.av_sound_title, R.string.av_sound_body);
        add(STEP_SHOULDERS, R.string.tutorial_shoulder_title, R.string.tutorial_shoulder_body,
                new int[] {R.string.tutorial_press_l1, R.string.tutorial_press_r1,
                        R.string.tutorial_press_l2, R.string.tutorial_press_r2},
                new int[] {KeyEvent.KEYCODE_BUTTON_L1, KeyEvent.KEYCODE_BUTTON_R1,
                        KeyEvent.KEYCODE_BUTTON_L2, KeyEvent.KEYCODE_BUTTON_R2});
        if (mInSetup) {
            add(STEP_HOME, R.string.tutorial_home_title, R.string.tutorial_home_body_setup);
        } else {
            add(STEP_HOME, R.string.tutorial_home_title, R.string.tutorial_home_body,
                    new int[] {R.string.tutorial_home_task}, new int[] {0});
        }
        if (fnShortcuts) {
            add(STEP_BRIGHTNESS, R.string.tutorial_brightness_title,
                    R.string.tutorial_brightness_body,
                    new int[] {R.string.tutorial_brightness_up,
                            R.string.tutorial_brightness_down},
                    new int[] {0, 0});
            if (mInSetup) {
                add(STEP_SHADE, R.string.tutorial_shade_title,
                        R.string.tutorial_shade_body_setup);
            } else {
                add(STEP_SHADE, R.string.tutorial_shade_title, R.string.tutorial_shade_body,
                        new int[] {R.string.tutorial_shade_open},
                        new int[] {0});
            }
        }
        if (mouse) {
            add(STEP_MOUSE, R.string.tutorial_mouse_title, fnShortcuts
                            ? R.string.tutorial_mouse_body_fn : R.string.tutorial_mouse_body,
                    new int[] {R.string.tutorial_mouse_on, R.string.tutorial_mouse_off},
                    new int[] {0, 0});
        }
        add(STEP_POWER, R.string.tutorial_power_title, R.string.tutorial_power_body,
                new int[] {R.string.tutorial_power_sleep, R.string.tutorial_power_menu},
                new int[] {0, 0});
        add(STEP_GAMES, R.string.tutorial_games_title, R.string.tutorial_games_body_ready);
        final boolean fnHelp = fnShortcuts
                && SystemProperties.getBoolean("ro.andr36oid.fn_help", false);
        add(STEP_DONE, R.string.tutorial_done_title,
                fnHelp ? R.string.tutorial_done_body_fn_help : R.string.tutorial_done_body);
    }

    private void add(int id, int title, int body) {
        add(id, title, body, new int[0], new int[0]);
    }

    private void add(int id, int title, int body, int[] tasks, int[] keys) {
        mSteps.add(new Step(id, title, body, tasks, keys));
    }

    private Step current() {
        return mSteps.get(mIndex);
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        outState.putInt("step", mIndex);
        outState.putInt("skipped_from", mSkippedFrom);
        outState.putBoolean("skipping", mSkipping);
        outState.putBoolean("seen_sticks", mSeenSticks);
        outState.putBoolean("seen_sound", mSeenSound);
        outState.putBoolean("no_fn", mNoFn);
        for (int i = 0; i < mSteps.size(); i++) {
            outState.putBooleanArray("done" + i, mSteps.get(i).done);
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        mResumed = true;
        mHandler.removeCallbacks(mReturnRunnable);
        mReturnPending = false;
    }

    @Override
    protected void onPause() {
        mResumed = false;
        // Don't keep the sound-check clip looping when the wizard is backgrounded.
        stopSound();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        stopDetectors();
        mHandler.removeCallbacksAndMessages(null);
        if (sInstance == this) {
            sInstance = null;
        }
        super.onDestroy();
    }

    // ---- First start: signs of life for the watchdog

    /** Every HEARTBEAT_MS while open, on screen or not, so a slow reader is still alive. */
    private final Runnable mHeartbeat = new Runnable() {
        @Override
        public void run() {
            FirstStart.heartbeat(TutorialActivity.this);
            mHandler.postDelayed(this, FirstStart.HEARTBEAT_MS);
        }
    };

    /** Counts crashes during the first start, so a crashing tutorial gives home back. */
    private void setCrashHandler() {
        if (sCrashHandlerSet) {
            return;
        }
        sCrashHandlerSet = true;
        final Context app = getApplicationContext();
        final Thread.UncaughtExceptionHandler previous =
                Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((thread, error) -> {
            try {
                if (FirstStart.isActive(app)) {
                    FirstStart.noteCrash(app);
                }
            } catch (Throwable ignored) {
                // Crashing already
            }
            if (previous != null) {
                previous.uncaughtException(thread, error);
            }
        });
    }

    // ---- Navigation

    private void showStep(int index) {
        stopDetectors();
        mIndex = index;
        mLeaves = 0;
        mNote = null;
        final Step step = current();

        if (mFirstStart) {
            FirstStart.heartbeat(this);
        }
        mStepLabel.setText(getString(R.string.tutorial_step, index + 1, mSteps.size()));
        mProgress.setProgress(index);
        mFnLabel = mNoFn ? standinLabel() : null;
        mTitle.setText(fnText(getText(step.title)));
        CharSequence body = getText(step.body);
        if (step.id == STEP_GAMES) {
            final CharSequence space = describeEasyroms();
            if (space != null) {
                body = TextUtils.concat(body, "\n\n", space);
            }
        }
        body = fnText(body);
        if (mNoFn && step.id == STEP_HOME) {
            body = TextUtils.concat(getString(R.string.tutorial_standin_intro, mFnLabel),
                    "\n\n", body);
        }
        mBody.setText(body);
        mTextScroll.scrollTo(0, 0);

        mTasks.removeAllViews();
        for (int i = 0; i < step.tasks.length; i++) {
            final CheckBox box = new CheckBox(this);
            box.setText(fnText(getText(step.tasks[i])));
            box.setTextAppearance(android.R.style.TextAppearance_DeviceDefault_Medium);
            box.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
            // Only a tick mark: the buttons below are the only things to focus
            box.setFocusable(false);
            box.setClickable(false);
            box.setChecked(step.done[i]);
            mTasks.addView(box, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        }

        mExtra.removeAllViews();
        mStickView = null;
        if (step.id == STEP_STICKS) {
            buildStickControls();
        } else if (step.id == STEP_SOUND) {
            buildSoundCheck();
        } else if (step.id == STEP_BRIGHTNESS) {
            mNote = getText(R.string.tutorial_brightness_hint);
        }
        mSide.setVisibility(step.tasks.length > 0 || mExtra.getChildCount() > 0
                ? View.VISIBLE : View.GONE);

        mBack.setVisibility(index == 0 ? View.INVISIBLE : View.VISIBLE);
        mNoFnButton.setVisibility(isFnStep(step.id) ? View.VISIBLE : View.GONE);
        mNoFnButton.setText(mNoFn ? R.string.tutorial_change_fn : R.string.tutorial_no_fn);
        // Consoles without L2/R2 (or others) can say so here, once
        mCheckButton.setVisibility(step.id == STEP_SHOULDERS
                && ButtonSettings.saved(this) == null && hasButtonCheck()
                ? View.VISIBLE : View.GONE);
        mSecondary.setText(step.id == STEP_DONE
                ? R.string.tutorial_open_guide : R.string.tutorial_skip_all);
        if (step.id == STEP_STICKS) {
            mSeenSticks = true;
        } else if (step.id == STEP_SOUND) {
            mSeenSound = true;
        }
        // The sound check wants one of its three answers on a first start
        mSecondary.setVisibility(step.id == STEP_SOUND && mustAnswer()
                ? View.GONE : View.VISIBLE);
        startDetectors();
        updateState();
        final View soundFirst = step.id == STEP_SOUND ? mExtra.findViewById(R.id.sound_play)
                : null;
        if (soundFirst != null) {
            soundFirst.requestFocus();
        } else {
            mNext.requestFocus();
        }
        saveProgress();
    }

    /** Refreshes the ticks, the note and the Next button after something was done. */
    private void updateState() {
        final Step step = current();
        for (int i = 0; i < mTasks.getChildCount() && i < step.done.length; i++) {
            ((CheckBox) mTasks.getChildAt(i)).setChecked(step.done[i]);
        }
        final boolean complete = step.tasks.length > 0 && step.allDone();
        CharSequence note = mNote;
        if (complete && note == null) {
            note = getText(R.string.tutorial_well_done);
        }
        mNoteView.setText(note);
        mNoteView.setVisibility(note != null ? View.VISIBLE : View.GONE);

        final int next;
        if (step.id == STEP_WELCOME) {
            next = R.string.tutorial_start;
        } else if (step.id == STEP_DONE) {
            next = R.string.tutorial_done;
        } else if (step.id == STEP_SOUND) {
            // No forced answer: the primary button just moves on, changing nothing
            next = R.string.av_sound_skip;
        } else if (step.tasks.length == 0 || complete) {
            next = R.string.tutorial_next;
        } else {
            next = R.string.tutorial_skip_step;
        }
        mNext.setText(next);
        mNext.setVisibility(step.id == STEP_SOUND && mustAnswer() ? View.GONE : View.VISIBLE);
    }

    /** On a first start the two checks cannot be passed by: they are shown and answered. */
    private boolean mustAnswer() {
        return mInSetup || mFirstStart;
    }

    /**
     * Where skipping the tutorial goes from here: the next check not shown yet on a first
     * start, else the last page. Index into the steps.
     */
    static int skipTarget(boolean firstStart, boolean seenSticks, boolean seenSound,
            int sticksIndex, int soundIndex, int lastIndex) {
        if (firstStart && !seenSticks && sticksIndex >= 0) {
            return sticksIndex;
        }
        if (firstStart && !seenSound && soundIndex >= 0) {
            return soundIndex;
        }
        return lastIndex;
    }

    private int indexOf(int id) {
        for (int i = 0; i < mSteps.size(); i++) {
            if (mSteps.get(i).id == id) {
                return i;
            }
        }
        return -1;
    }

    private int skipTarget() {
        return skipTarget(mustAnswer(), mSeenSticks, mSeenSound, indexOf(STEP_STICKS),
                indexOf(STEP_SOUND), mSteps.size() - 1);
    }

    private void markDone(int task) {
        final Step step = current();
        if (task < 0 || task >= step.done.length || step.done[task]) {
            return;
        }
        final boolean wasComplete = step.allDone();
        step.done[task] = true;
        if (step.id == STEP_HOME || step.id == STEP_BRIGHTNESS) {
            // Keep "welcome back" or the brightness hint only until the step is done
            mNote = step.id == STEP_HOME ? getText(R.string.tutorial_home_back) : null;
        }
        if (step.allDone() && !wasComplete) {
            mNext.requestFocus();
        }
        updateState();
        saveProgress();
    }

    private void goNext() {
        if (current().id == STEP_DONE) {
            finishTutorial();
        } else if (mSkipping) {
            // The rest was skipped: only the checks still to show, then the last page
            showStep(skipTarget());
        } else if (mIndex < mSteps.size() - 1) {
            int next = mIndex + 1;
            showStep(skipForward(next));
        }
    }

    private void goBack() {
        if (current().id == STEP_DONE && mSkippedFrom >= 0) {
            final int from = mSkippedFrom;
            mSkippedFrom = -1;
            mSkipping = false;
            showStep(from);
        } else if (mIndex > 0) {
            int previous = mIndex - 1;
            while (previous > 0 && isSkipped(mSteps.get(previous).id)) {
                previous--;
            }
            showStep(previous);
        } else if (mInSetup) {
            // Back to the setup wizard's previous page
            finish();
        } else {
            skipTutorial();
        }
    }

    /** The steps that only work with an FN button. */
    private static boolean isFnStep(int id) {
        return id == STEP_HOME || id == STEP_BRIGHTNESS || id == STEP_SHADE;
    }

    /**
     * Steps left out: FN + Vol for the brightness when a button combo is the FN.
     */
    private boolean isSkipped(int id) {
        return mNoFn && id == STEP_BRIGHTNESS
                && ButtonSettings.comboScanCodes(ButtonSettings.fnStandin(this)) != null;
    }

    /** The step at index, or the first one after it that isn't left out. */
    private int skipForward(int index) {
        while (index < mSteps.size() - 1 && isSkipped(mSteps.get(index).id)) {
            index++;
        }
        return index;
    }

    /** "Start + Vol−" or the name of the button that stands in for FN */
    private String standinLabel() {
        final String standin = ButtonSettings.fnStandin(this);
        final int scanCode = ButtonSettings.standinScanCode(standin);
        if (scanCode >= 0) {
            return ButtonSettings.buttonName(this, scanCode);
        }
        int[] combo = ButtonSettings.comboScanCodes(standin);
        if (combo == null) combo = ButtonSettings.comboScanCodes(ButtonSettings.START_VOL_DOWN);
        return getString(R.string.fn_standin_combo, ButtonSettings.buttonName(this, combo[0]),
                ButtonSettings.buttonName(this, combo[1]));
    }

    /** The text with FN replaced by its stand-in, on consoles without FN. */
    private CharSequence fnText(CharSequence text) {
        if (mFnLabel == null || text == null) {
            return text;
        }
        return text.toString().replaceAll("\\bFN\\b", Matcher.quoteReplacement(mFnLabel));
    }

    // ---- Buttons on this console (Controls app)

    private Intent buttonCheckIntent() {
        // Not a user leaving: the tutorial stays where it is underneath
        return new Intent().setClassName(CHECK_PACKAGE, CHECK_ACTIVITY)
                .putExtra(com.google.android.setupcompat.util.WizardManagerHelper.EXTRA_IS_SETUP_FLOW,
                        SetupPages.isPage(this))
                .addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION);
    }

    private boolean hasButtonCheck() {
        return buttonCheckIntent().resolveActivityInfo(getPackageManager(), 0) != null;
    }

    private void openButtonCheck() {
        try {
            startActivityForResult(buttonCheckIntent(), REQUEST_CHECK);
            mCheckOpen = true;
        } catch (ActivityNotFoundException | SecurityException e) {
            Log.w(TAG, "Couldn't open the button check", e);
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != REQUEST_CHECK) {
            return;
        }
        mCheckOpen = false;
        if (!ButtonSettings.hasFn(this)) {
            mNoFn = true;
        }
        showStep(skipForward(mIndex));
    }

    /** Straight to the last page, which says where the guide is. */
    private void skipTutorial() {
        if (!mSkipping) {
            mSkippedFrom = mIndex;
        }
        mSkipping = true;
        showStep(skipTarget());
    }

    private void finishTutorial() {
        if (mInSetup) {
            FirstBootReceiver.markShown(this);
            SetupPages.next(this);
            return;
        }
        if (mFirstStart) {
            // Home goes back to the home screen, then the launcher is uninstalled
            FirstStart.finish(this, false);
        } else {
            FirstBootReceiver.markShown(this);
        }
        finish();
    }

    private void openGuide() {
        if (mInSetup) {
            // Opens once the setup is done and home is handed back (FirstStart.finish)
            FirstStart.openGuideAfterSetup(this);
            FirstBootReceiver.markShown(this);
            SetupPages.next(this);
            return;
        }
        if (mFirstStart) {
            // Opens the guide once the home screen is home again
            FirstStart.finish(this, true);
            finish();
            return;
        }
        FirstBootReceiver.markShown(this);
        finish();
        try {
            startActivity(new Intent(this, GuideActivity.class));
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't open the guide", e);
        }
    }

    // ---- Buttons the app sees

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        final int key = event.getKeyCode();
        final boolean down = event.getAction() == KeyEvent.ACTION_DOWN;
        final boolean first = down && event.getRepeatCount() == 0;

        if (mSwallowUp.get(key) && (!down || event.getRepeatCount() > 0)) {
            // Repeats and the up of a press that was already used
            if (!down) mSwallowUp.delete(key);
            return true;
        }

        if (key == KeyEvent.KEYCODE_BUTTON_SELECT) {
            // Select always skips the step (its fallback, Menu, is swallowed with it)
            if (first) {
                mSwallowUp.put(key, true);
                goNext();
            }
            return true;
        }

        if (first && handleStepKey(key)) {
            mSwallowUp.put(key, true);
            return true;
        }

        if (current().id == STEP_SOUND && key == KeyEvent.KEYCODE_BUTTON_Y) {
            // Y replays the tune; the up is swallowed so it isn't used again
            if (first) {
                mSwallowUp.put(key, true);
                replaySound();
            }
            return true;
        }

        if ((key == KeyEvent.KEYCODE_DPAD_UP || key == KeyEvent.KEYCODE_DPAD_DOWN)
                && !stepHasFocusControls()) {
            // The buttons are all in one row, so up and down scroll the text instead; on the
            // steps with their own focusable chips or answers they move the focus as usual
            if (down) {
                final int direction = key == KeyEvent.KEYCODE_DPAD_UP ? -1 : 1;
                mTextScroll.smoothScrollBy(0, direction * mTextScroll.getHeight() / 3);
            }
            return true;
        }

        if (key == KeyEvent.KEYCODE_BUTTON_B || key == KeyEvent.KEYCODE_BACK) {
            if (first) {
                mSwallowUp.put(key, true);
                goBack();
            }
            return true;
        }
        return super.dispatchKeyEvent(event);
    }

    /**
     * Whether the current step still waits for this key. Once its task is ticked the key does
     * its normal job again, so A can press Skip step and B can go back.
     */
    private boolean isStepKey(int key) {
        final Step step = current();
        for (int i = 0; i < step.keys.length; i++) {
            if (step.keys[i] == key && !step.done[i]) {
                return true;
            }
        }
        return step.id == STEP_STICKS && isStickClick(key) && !step.done[2];
    }

    /** Ticks off a key press the step waits for. Returns true if the key was used. */
    private boolean handleStepKey(int key) {
        final Step step = current();
        if (!isStepKey(key)) {
            return false;
        }
        if (step.id == STEP_STICKS) {
            markDone(2);
            return true;
        }
        for (int i = 0; i < step.keys.length; i++) {
            if (step.keys[i] == key && !step.done[i]) {
                markDone(i);
            }
        }
        return true;
    }

    private static boolean isStickClick(int key) {
        return key == KeyEvent.KEYCODE_BUTTON_THUMBL || key == KeyEvent.KEYCODE_BUTTON_THUMBR;
    }

    @Override
    public boolean dispatchGenericMotionEvent(MotionEvent event) {
        if (current().id == STEP_STICKS && event.isFromSource(InputDevice.SOURCE_JOYSTICK)
                && event.getAction() == MotionEvent.ACTION_MOVE) {
            mStickAxes[0] = event.getAxisValue(MotionEvent.AXIS_X);
            mStickAxes[1] = event.getAxisValue(MotionEvent.AXIS_Y);
            mStickAxes[2] = event.getAxisValue(MotionEvent.AXIS_Z);
            mStickAxes[3] = event.getAxisValue(MotionEvent.AXIS_RZ);
            if (mStickView != null) {
                mStickView.setAxes(mStickAxes[0], mStickAxes[1], mStickAxes[2], mStickAxes[3]);
            }
            if (Math.abs(mStickAxes[0]) > STICK_THRESHOLD
                    || Math.abs(mStickAxes[1]) > STICK_THRESHOLD) {
                markDone(0);
            }
            if (Math.abs(mStickAxes[2]) > STICK_THRESHOLD
                    || Math.abs(mStickAxes[3]) > STICK_THRESHOLD) {
                markDone(1);
            }
            // Used here, so the left stick doesn't also move the focus
            return true;
        }
        return super.dispatchGenericMotionEvent(event);
    }

    // ---- A/V check (issue #5)

    /** The steps that have their own focusable controls, so up and down move the focus. */
    private boolean stepHasFocusControls() {
        final int id = current().id;
        return id == STEP_SOUND
                || (id == STEP_STICKS
                        && (KtApply.available("stick_invert") || KtApply.available("stick_swap")));
    }

    /**
     * Stick step: the live dots on top, then a chip per stick fix. A chip writes the matching
     * Kernel Tweak through the same apply path Settings uses (KtApply), so the next stick move
     * comes in already fixed and the dots show it.
     */
    private void buildStickControls() {
        final View controls = getLayoutInflater().inflate(R.layout.tutorial_stick_controls,
                mExtra, false);
        mExtra.addView(controls);
        final FrameLayout holder = controls.findViewById(R.id.stick_holder);
        mStickView = new StickView(this);
        holder.addView(mStickView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        final boolean haveInvert = KtApply.available("stick_invert");
        final boolean haveSwap = KtApply.available("stick_swap");
        final Button chipX = controls.findViewById(R.id.chip_invert_x);
        final Button chipY = controls.findViewById(R.id.chip_invert_y);
        final Button chipSwap = controls.findViewById(R.id.chip_swap);
        if (!haveInvert && !haveSwap) {
            // This console has no stick knobs: just the dots, as before
            controls.findViewById(R.id.stick_fix_hint).setVisibility(View.GONE);
            controls.findViewById(R.id.stick_chips).setVisibility(View.GONE);
            return;
        }

        if (haveInvert) {
            mStickFlags = parseFlags(KtApply.current("stick_invert"));
            updateChip(chipX, R.string.av_chip_invert_x, invertedAxis(0, 2));
            updateChip(chipY, R.string.av_chip_invert_y, invertedAxis(1, 3));
            chipX.setOnClickListener(v -> toggleInvert(chipX, R.string.av_chip_invert_x, 0, 2));
            chipY.setOnClickListener(v -> toggleInvert(chipY, R.string.av_chip_invert_y, 1, 3));
        } else {
            chipX.setVisibility(View.GONE);
            chipY.setVisibility(View.GONE);
        }

        if (haveSwap) {
            mStickSwap = "1".equals(KtApply.current("stick_swap"));
            updateChip(chipSwap, R.string.av_chip_swap, mStickSwap);
            chipSwap.setOnClickListener(v -> {
                mStickSwap = !mStickSwap;
                KtApply.set("stick_swap", mStickSwap ? "1" : "0");
                updateChip(chipSwap, R.string.av_chip_swap, mStickSwap);
            });
        } else {
            chipSwap.setVisibility(View.GONE);
        }
    }

    /** Whether either of the two flags of an axis pair differs from the kernel's default. */
    private boolean invertedAxis(int a, int b) {
        final boolean[] def = parseFlags(KtApply.def("stick_invert"));
        return mStickFlags[a] != def[a] || mStickFlags[b] != def[b];
    }

    /** Flips an axis on both sticks against the default, writes it, and updates the chip. */
    private void toggleInvert(Button chip, int nameRes, int a, int b) {
        final boolean[] def = parseFlags(KtApply.def("stick_invert"));
        final boolean on = !invertedAxis(a, b);
        mStickFlags[a] = on ? !def[a] : def[a];
        mStickFlags[b] = on ? !def[b] : def[b];
        KtApply.set("stick_invert", flagsValue(mStickFlags));
        updateChip(chip, nameRes, on);
    }

    private void updateChip(Button chip, int nameRes, boolean on) {
        chip.setText(getString(on ? R.string.av_chip_on : R.string.av_chip_off,
                getString(nameRes)));
        chip.setActivated(on);
    }

    private static boolean[] parseFlags(String value) {
        final String[] f = value.trim().split("\\s+");
        final boolean[] out = new boolean[4];
        for (int i = 0; i < out.length && i < f.length; i++) {
            out[i] = "1".equals(f[i]);
        }
        return out;
    }

    private static String flagsValue(boolean[] flags) {
        final StringBuilder sb = new StringBuilder();
        for (int i = 0; i < flags.length; i++) {
            if (i > 0) sb.append(' ');
            sb.append(flags[i] ? '1' : '0');
        }
        return sb.toString();
    }

    /** Sound step: a button that starts the looping tune, and the three answers. */
    private void buildSoundCheck() {
        final View sound = getLayoutInflater().inflate(R.layout.tutorial_sound, mExtra, false);
        mExtra.addView(sound);
        sound.findViewById(R.id.option_speaker).setOnClickListener(v -> onHeardSpeaker());
        sound.findViewById(R.id.option_hp).setOnClickListener(v -> onHeardHeadphones());
        sound.findViewById(R.id.option_none).setOnClickListener(v -> onNoSound());
        // Nothing plays until the user asks for it: no tune out of the blue in a quiet room
        final Button play = sound.findViewById(R.id.sound_play);
        final TextView status = sound.findViewById(R.id.sound_status);
        final int[] answers = {R.id.option_speaker, R.id.option_hp, R.id.option_none};
        for (int id : answers) {
            sound.findViewById(id).setEnabled(false);
        }
        play.setOnClickListener(v -> {
            replaySound();
            status.setText(R.string.av_sound_playing);
            play.setText(R.string.av_sound_play_again);
            for (int id : answers) {
                sound.findViewById(id).setEnabled(true);
            }
            sound.findViewById(R.id.option_speaker).requestFocus();
        });
    }

    /** Heard from the speaker: nothing to change. */
    private void onHeardSpeaker() {
        toast(R.string.av_sound_speaker_ok);
        goNext();
    }

    /**
     * Headphones: plug them in and confirm. Still nothing means the jack's detection is likely
     * wired the other way on this clone, so flip it (hp_det_flip) and listen again.
     */
    private void onHeardHeadphones() {
        new AlertDialog.Builder(this)
                .setMessage(R.string.av_sound_hp_prompt)
                .setPositiveButton(R.string.av_sound_hp_hear, (d, w) -> goNext())
                .setNegativeButton(R.string.av_sound_hp_still, (d, w) -> {
                    final boolean applied = KtApply.available("hp_det_flip");
                    if (applied) {
                        KtApply.set("hp_det_flip", "Y");
                        replaySound();
                    }
                    confirmHearNow(applied ? R.string.av_sound_hp_fixed
                            : R.string.av_sound_hp_no_fix, applied ? "hp_det_flip" : null);
                })
                .show();
    }

    /**
     * No sound at all: drive the speaker and headphones together (spk_hp_force, the SPK_HP
     * fallback) and replay. If it's still silent, go back to the default and move on.
     */
    private void onNoSound() {
        final boolean applied = KtApply.available("spk_hp_force");
        if (applied) {
            KtApply.set("spk_hp_force", "1");
            replaySound();
        }
        confirmHearNow(applied ? R.string.av_sound_force_applied : R.string.av_sound_no_knob,
                applied ? "spk_hp_force" : null);
    }

    /**
     * After applying an audio fix: yes moves on and keeps it; no puts the knob back to the
     * default (so a wrong guess changes nothing) and moves on. B dismisses either way, so the
     * user is never stuck.
     */
    private void confirmHearNow(int message, String appliedKey) {
        // A speculative audio tweak was just applied; the user MUST confirm whether it
        // helped. Make the dialog non-cancelable (and revert on any stray dismiss) so a
        // Back press can't leave a wrong guess applied across reboots.
        new AlertDialog.Builder(this)
                .setMessage(message)
                .setCancelable(false)
                .setOnCancelListener(d -> {
                    if (appliedKey != null) {
                        KtApply.clear(appliedKey);
                    }
                    goNext();
                })
                .setPositiveButton(R.string.av_sound_hear_yes, (d, w) -> goNext())
                .setNegativeButton(R.string.av_sound_hear_no, (d, w) -> {
                    if (appliedKey != null) {
                        KtApply.clear(appliedKey);
                    }
                    toast(R.string.av_sound_left_default);
                    goNext();
                })
                .show();
    }

    private void toast(int message) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
    }

    private void startSound() {
        stopSound();
        try {
            mSound = MediaPlayer.create(this, R.raw.sound_check);
            if (mSound != null) {
                mSound.setLooping(true);
                mSound.start();
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't play the sound check", e);
        }
    }

    private void replaySound() {
        if (mSound == null) {
            startSound();
            return;
        }
        try {
            mSound.seekTo(0);
            if (!mSound.isPlaying()) {
                mSound.start();
            }
        } catch (RuntimeException e) {
            startSound();
        }
    }

    private void stopSound() {
        if (mSound != null) {
            try {
                mSound.release();
            } catch (RuntimeException e) {
                // already gone
            }
            mSound = null;
        }
    }

    // ---- FN, the shade and the power button: watched from the outside

    /**
     * First start: the launcher got a home intent while the tutorial was open, so FN was
     * pressed. On the FN step that's the task, on the FN shortcut steps it was FN on its own.
     * Either way the tutorial comes back after RETURN_DELAY_MS, since the launcher isn't a
     * real home screen.
     */
    private void onHomePressed() {
        // With the button check on top, Fn is part of that check: it comes back by itself
        if (mResumed || mReturnPending || mCheckOpen) {
            return;
        }
        final Step step = current();
        if (step.id == STEP_HOME) {
            markDone(0);
        } else if (step.usesFn()) {
            mNote = fnText(getText(R.string.tutorial_fn_alone));
            updateState();
        }
        mReturnPending = true;
        mHandler.postDelayed(mReturnRunnable, RETURN_DELAY_MS);
    }

    @Override
    protected void onUserLeaveHint() {
        super.onUserLeaveHint();
        // On the first start the launcher tells us about FN instead (onHome); in the setup
        // wizard only the wizard's own next page takes the tutorial's place
        if (!mFirstStart && !mInSetup) {
            onLeft();
        }
    }

    @Override
    protected void onStop() {
        super.onStop();
        // Not when the screen just went off: that's the power step
        if (mFirstStart || mInSetup || mCheckOpen || isFinishing() || !isInteractive()) {
            return;
        }
        if (current().id == STEP_HOME) {
            // Belt and braces for the FN step, in case the leave hint didn't come
            onLeft();
        }
    }

    private void bringToFront() {
        if (isFinishing() || isDestroyed() || mResumed) {
            return;
        }
        try {
            // Runs as the system uid, so it may come back to the front from the background
            startActivity(new Intent(this, TutorialActivity.class)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                            | Intent.FLAG_ACTIVITY_REORDER_TO_FRONT));
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't come back to the front", e);
        }
    }

    /**
     * Opened from the guide: the user went to the home screen, most likely with FN. On a step
     * about FN that's the point (or a slip), so the tutorial comes back, up to MAX_RETURNS times
     * per step. Anywhere else, or after that, the user left on purpose: stay in the background.
     */
    private void onLeft() {
        if (isFinishing() || mReturnPending || mCheckOpen) {
            return;
        }
        final Step step = current();
        if (step.usesFn() && mLeaves < MAX_RETURNS) {
            mLeaves++;
            if (step.id == STEP_HOME) {
                markDone(0);
            } else {
                mNote = fnText(getText(R.string.tutorial_fn_alone));
                updateState();
            }
            mReturnPending = true;
            mHandler.postDelayed(mReturnRunnable, RETURN_DELAY_MS);
        } else {
            FirstBootReceiver.markShown(this);
        }
    }

    private final Runnable mReturnRunnable = () -> {
        mReturnPending = false;
        bringToFront();
    };

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        mHandler.removeCallbacks(mFocusLost);
        if (hasFocus && getCurrentFocus() == null) {
            // Nothing focused yet (the window came up in touch mode, or the mouse was used):
            // put the focus on Next, so the d-pad and A work straight away
            mNext.requestFocus();
        }
        if (!hasFocus) {
            // Checked a moment later: going home with FN also takes the focus first, but
            // then pauses the activity
            mHandler.postDelayed(mFocusLost, FOCUS_CHECK_MS);
        }
    }

    /**
     * Still resumed but without focus: a system window is in front. On the shade step that's
     * the shade (the power menu too, but then FN + Y still did something). On the power step
     * it's the power menu, in case its broadcast didn't come.
     */
    private final Runnable mFocusLost = () -> {
        if (!mResumed || hasWindowFocus() || !isInteractive()) {
            return;
        }
        final int id = current().id;
        if (id == STEP_SHADE) {
            markDone(0);
        } else if (id == STEP_POWER) {
            markDone(1);
        }
    };

    private void startDetectors() {
        final int id = current().id;
        if (id == STEP_BRIGHTNESS) {
            mLastBrightness = readBrightness();
            mBrightnessObserver = new ContentObserver(mHandler) {
                @Override
                public void onChange(boolean selfChange) {
                    final float brightness = readBrightness();
                    if (brightness > mLastBrightness + 0.0001f) {
                        markDone(0);
                    } else if (brightness < mLastBrightness - 0.0001f) {
                        markDone(1);
                    }
                    mLastBrightness = brightness;
                }
            };
            getContentResolver().registerContentObserver(
                    Settings.System.getUriFor(Settings.System.SCREEN_BRIGHTNESS_FLOAT), false,
                    mBrightnessObserver);
            getContentResolver().registerContentObserver(
                    Settings.System.getUriFor(Settings.System.SCREEN_BRIGHTNESS), false,
                    mBrightnessObserver);
        } else if (id == STEP_POWER) {
            mScreenWentOff = false;
            mPowerReceiver = new BroadcastReceiver() {
                @Override
                public void onReceive(Context context, Intent intent) {
                    final String action = intent.getAction();
                    if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                        mScreenWentOff = true;
                    } else if (Intent.ACTION_SCREEN_ON.equals(action)) {
                        if (mScreenWentOff) {
                            markDone(0);
                        }
                    } else if (Intent.ACTION_CLOSE_SYSTEM_DIALOGS.equals(action)
                            && REASON_GLOBAL_ACTIONS.equals(intent.getStringExtra("reason"))) {
                        markDone(1);
                    }
                }
            };
            final IntentFilter filter = new IntentFilter(Intent.ACTION_SCREEN_OFF);
            filter.addAction(Intent.ACTION_SCREEN_ON);
            filter.addAction(Intent.ACTION_CLOSE_SYSTEM_DIALOGS);
            registerReceiver(mPowerReceiver, filter);
        } else if (id == STEP_MOUSE) {
            mMousePolling = true;
            mHandler.post(mMousePoll);
        }
    }

    private void stopDetectors() {
        if (mBrightnessObserver != null) {
            getContentResolver().unregisterContentObserver(mBrightnessObserver);
            mBrightnessObserver = null;
        }
        if (mPowerReceiver != null) {
            unregisterReceiver(mPowerReceiver);
            mPowerReceiver = null;
        }
        mMousePolling = false;
        mHandler.removeCallbacks(mMousePoll);
        stopSound();
    }

    private final Runnable mMousePoll = new Runnable() {
        @Override
        public void run() {
            if (!mMousePolling || current().id != STEP_MOUSE) {
                return;
            }
            // Set by joyMouse's toggle and by FN + X
            if (SystemProperties.getBoolean(JOYMOUSE_ACTIVE_PROPERTY, false)) {
                markDone(0);
            } else if (current().done[0]) {
                markDone(1);
            }
            mHandler.postDelayed(this, MOUSE_POLL_MS);
        }
    };

    private float readBrightness() {
        final float value = Settings.System.getFloat(getContentResolver(),
                Settings.System.SCREEN_BRIGHTNESS_FLOAT, Float.NaN);
        if (!Float.isNaN(value)) {
            return value;
        }
        return Settings.System.getInt(getContentResolver(), Settings.System.SCREEN_BRIGHTNESS, 0)
                / 255f;
    }

    // ---- Helpers

    /** "EASYROMS on this card: 52 GB free of 55 GB", or null if it isn't mounted. */
    private CharSequence describeEasyroms() {
        try {
            for (StorageVolume volume : getSystemService(StorageManager.class)
                    .getStorageVolumes()) {
                final String name = volume.getDescription(this);
                final File dir = volume.getDirectory();
                if (dir == null || name == null
                        || !name.toUpperCase(Locale.ROOT).contains("EASYROMS")) {
                    continue;
                }
                final StatFs stat = new StatFs(dir.getPath());
                return getString(R.string.tutorial_games_space,
                        Formatter.formatShortFileSize(this, stat.getAvailableBytes()),
                        Formatter.formatShortFileSize(this, stat.getTotalBytes()));
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't read EASYROMS", e);
        }
        return null;
    }

    private boolean isInteractive() {
        return getSystemService(PowerManager.class).isInteractive();
    }

    private boolean hasPackage(String packageName) {
        try {
            getPackageManager().getPackageInfo(packageName, 0);
            return true;
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        }
    }
}

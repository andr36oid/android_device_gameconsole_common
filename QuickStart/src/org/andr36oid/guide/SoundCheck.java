package org.andr36oid.guide;

import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.TextUtils;
import android.util.Log;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.text.NumberFormat;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * The tutorial's sound check (issue #5): plays a tune and helps fix what is wrong with the
 * sound, with every sound tweak Kernel Tweaks has. Pad only: the right side is a list of
 * buttons (up/down and A), B goes back a page, Y plays the tune again.
 *
 * <p>Pages: the check itself; "what is wrong?" (one problem per button); trying a change;
 * "nothing helped"; "all sound settings" with one page per tweak, for debugging.
 *
 * <p>Every change is a try, from a problem or from a tweak's page: it is applied, the tune
 * plays, and it stays only when the user keeps it. Before a try writes anything it leaves a
 * note (KtApply.TRIAL_PROP); keeping or undoing clears it. If the process dies or the console
 * goes off in the middle, the Kernel Tweaks helper's boot run, or the next sound check, puts
 * the saved choice back. B, leaving the step and the tutorial going out of sight undo a try.
 *
 * <p>Tweaks are saved and applied the same way as in Settings (KtApply), on one ordered worker
 * thread, as is the MediaPlayer. A tweak this console's kernel doesn't have is never tried and
 * shows as "Not on this console".
 */
final class SoundCheck {

    private static final String TAG = "SoundCheck";

    /** What the tutorial does for the sound check. */
    interface Host {
        /** Puts this text on the left, in place of the step's own. */
        void showSoundText(CharSequence title, CharSequence body);

        /** The user answered the check: on to the next step. */
        void soundAnswered();

        /** Only a resumed tutorial plays the tune. */
        boolean isSoundResumed();
    }

    private static final int PAGE_MAIN = 0;
    private static final int PAGE_PROBLEMS = 1;
    private static final int PAGE_TRY = 2;
    private static final int PAGE_NO_FIX = 3;
    private static final int PAGE_ALL = 4;
    private static final int PAGE_TWEAK = 5;

    /**
     * How long the helper may take to write a tweak before it counts as not taken. It takes
     * about 1.5 to 3 s on the R36 Ultra (2026-12-22); more on a busy console. An undo that
     * doesn't land in this time is asked for once more.
     */
    private static final long APPLY_TIMEOUT_MS = 10000;
    private static final long APPLY_POLL_MS = 150;
    /** The play button on the try page: the focus waits there while a change is applied. */
    private static final int TRY_PLAY_INDEX = 2;
    /** The silence before "play after a pause": long enough for the amplifier to go off. */
    private static final long PAUSE_MS = 6000;
    /** The media volume a "turn the volume up" fix sets, as a part of the maximum. */
    private static final float VOLUME_UP = 0.6f;

    /** The media volume before a kept lower maximum pulled it down, for when it goes up again. */
    private static final String PREFS = "sound_check";
    private static final String VOLUME_BEFORE_CAP = "volume_before_cap";

    /** Tweak writes, the note and the MediaPlayer, in order, off the UI thread. */
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor(r -> {
        final Thread t = new Thread(r, "SoundCheck");
        t.setDaemon(true);
        return t;
    });
    /** Undo waits and volume restores: never cleared, so leaving can't cut them short. */
    private static final Handler CLEANUP = new Handler(Looper.getMainLooper());

    private static final int[] PROBLEM_LABELS = {
        R.string.sf_sym_no_speaker, R.string.sf_sym_no_headphones,
        R.string.sf_sym_speaker_with_headphones, R.string.sf_sym_no_sound,
        R.string.sf_sym_cut_off, R.string.sf_sym_crackle, R.string.sf_sym_hiss,
    };
    private static final int[] PROBLEM_LISTEN = {
        R.string.sf_listen_speaker, R.string.sf_listen_headphones, R.string.sf_listen_both,
        R.string.sf_listen_any, R.string.sf_listen_cut_off, R.string.sf_listen_crackle,
        R.string.sf_listen_hiss,
    };

    /** One change being tried. */
    private static final class Trial {
        final String key;
        final String value;
        /** The problem it is tried for, or -1 from a tweak's page. */
        final int problem;
        /** The media volume to put back on undo, -1 for none. */
        final int volume;
        final boolean muted;
        /** The saved choice before (KtApply.saved), read on the worker in order. */
        volatile String before = "";
        volatile String note;
        boolean live;

        Trial(String key, String value, int problem, int volume, boolean muted) {
            this.key = key;
            this.value = value;
            this.problem = problem;
            this.volume = volume;
            this.muted = muted;
        }
    }

    private interface Done {
        void done(boolean ok);
    }

    private final Activity mActivity;
    private final Host mHost;
    /** UI callbacks only (apply polls, the pause before the tune): cleared when leaving. */
    private final Handler mHandler = new Handler(Looper.getMainLooper());
    private final AudioManager mAudio;
    private final SharedPreferences mPrefs;
    private final TextView mStatus;
    private final TextView mHint;
    private final ScrollView mScroll;
    private final LinearLayout mList;
    private final SoundFixes.Knobs mKnobs = new SoundFixes.Knobs() {
        @Override
        public boolean available(String key) {
            return KtApply.available(key);
        }

        @Override
        public String current(String key) {
            // From the saved choice, not the kernel's readback: right after an undo the helper
            // may not have written it yet
            return KtApply.expected(key, KtApply.saved(key));
        }
    };

    // The tune: only touched on the worker, a stop after a play cancels it
    private MediaPlayer mPlayer;
    private volatile int mPlaySerial;

    private int mPage = PAGE_MAIN;
    private boolean mPlayed;
    private CharSequence mMainStatus;
    private boolean mTextOverflows;

    // Trying fixes for one problem
    private int mProblem;
    private List<SoundFixes.Fix> mFixes = new ArrayList<>();
    private int mFixIndex;
    /** The media volume when the problem was picked: every try of it puts this one back. */
    private int mProblemVolume = -1;
    private boolean mProblemMuted;

    /** The change being tried (applying or waiting for an answer), or null. */
    private Trial mTrial;
    /** What the try page is about: a problem, or a tweak (mTryProblem -1). */
    private int mTryProblem = -1;
    private String mTryKey;
    private String mTryValue;
    private boolean mApplying;
    private boolean mUndoing;
    /**
     * Undos still waiting for the kernel, in this process (UI thread only): a new try waits
     * for them, and a new sound check doesn't roll back a note one of them is handling.
     */
    private static int sUndosInFlight;

    // All sound settings: the tweak shown on its own page
    private String mTweak;
    /** Bumped to drop the UI callbacks of something that no longer matters. */
    private int mGeneration;
    private int mLaterStatus;

    SoundCheck(Activity activity, ViewGroup parent, Host host) {
        mActivity = activity;
        mHost = host;
        mAudio = activity.getApplicationContext().getSystemService(AudioManager.class);
        mPrefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        final View view = LayoutInflater.from(activity).inflate(R.layout.tutorial_sound, parent,
                false);
        parent.addView(view);
        mStatus = view.findViewById(R.id.sound_status);
        mHint = view.findViewById(R.id.sound_replay_hint);
        mScroll = view.findViewById(R.id.sound_scroll);
        mList = view.findViewById(R.id.sound_list);
        mMainStatus = activity.getText(R.string.av_sound_ready);
        if (rollBackUnfinished()) {
            mMainStatus = activity.getText(R.string.sf_undone);
        }
        showMain();
    }

    // ---- Called by the tutorial

    /** Puts the focus on the page's first button. */
    void focusFirst() {
        for (int i = 0; i < mList.getChildCount(); i++) {
            final View v = mList.getChildAt(i);
            if (v.isEnabled() && v.requestFocus()) {
                return;
            }
        }
    }

    /** B or the Back button: one page back. False on the check itself: the step goes back. */
    boolean onBack() {
        switch (mPage) {
            case PAGE_PROBLEMS:
            case PAGE_ALL:
                showMain();
                return true;
            case PAGE_TRY:
                if (mUndoing) return true;
                undoThen(R.string.sf_undone, this::showTryOrigin);
                return true;
            case PAGE_NO_FIX:
                showProblems(mProblem);
                return true;
            case PAGE_TWEAK:
                showAll(mTweak);
                return true;
            default:
                return false;
        }
    }

    /** Y: the tune from the start. Counts as having listened. */
    void replay() {
        play();
        if (!mPlayed) {
            mPlayed = true;
            mMainStatus = text(R.string.av_sound_playing);
            if (mPage == PAGE_MAIN) showMain(0);
        }
    }

    /** The left text is longer than the screen: show that L1 and R1 scroll it. */
    void setTextOverflows(boolean overflows) {
        if (mTextOverflows == overflows) return;
        mTextOverflows = overflows;
        mHint.setText(overflows ? TextUtils.concat(text(R.string.av_sound_replay_hint), "\n",
                text(R.string.sf_scroll_hint)) : text(R.string.av_sound_replay_hint));
    }

    /** Paused (shade, screen going off): the tune stops. */
    void onPaused() {
        mHandler.removeCallbacks(mPlayAfterPause);
        stopTune();
    }

    /**
     * Out of sight (Home, sleep, another app): a change being tried is undone rather than left
     * saved, and the try page goes back to where it came from.
     */
    void onHidden() {
        final boolean onTry = mPage == PAGE_TRY;
        abandon();
        if (onTry) {
            mLaterStatus = R.string.sf_undone;
            showTryOrigin();
        }
    }

    /** Leaving the step or closing: no change being tried stays behind. */
    void leave() {
        abandon();
    }

    // ---- The check

    private void showMain() {
        showMain(-1);
    }

    private void showMain(int focusIndex) {
        mPage = PAGE_MAIN;
        mHost.showSoundText(text(R.string.av_sound_title), text(R.string.sf_main_body));
        setStatus(mMainStatus);
        mList.removeAllViews();
        addButton(mPlayed ? R.string.av_sound_play_again : R.string.av_sound_play, v -> {
            replay();
            // The focus stays on Play: two quick presses of A don't end the check unheard
        });
        // Only once the tune was played: no "sounds good" without listening
        addButton(R.string.sf_sounds_good, v -> {
            stopTune();
            Toast.makeText(mActivity, R.string.av_sound_speaker_ok, Toast.LENGTH_SHORT).show();
            mHost.soundAnswered();
        }).setEnabled(mPlayed);
        addButton(R.string.sf_something_wrong, v -> showProblems(-1));
        addButton(R.string.sf_all_settings, v -> showAll(null));
        focus(focusIndex >= 0 ? focusIndex : 0);
    }

    private void showProblems(int focusProblem) {
        mPage = PAGE_PROBLEMS;
        mHost.showSoundText(text(R.string.sf_symptoms_title), text(R.string.sf_symptoms_body));
        consumeLaterStatus();
        mList.removeAllViews();
        for (int p = 0; p < SoundFixes.PROBLEMS; p++) {
            final int problem = p;
            addButton(PROBLEM_LABELS[p], v -> startProblem(problem));
        }
        addButton(R.string.tutorial_back, v -> showMain());
        focus(focusProblem >= 0 ? focusProblem : 0);
    }

    private void startProblem(int problem) {
        if (KtApply.paused()) {
            setStatus(text(R.string.sf_paused));
            return;
        }
        // After an undo from leaving, the next try waits until the kernel has it back
        whenIdle(() -> {
            if (mPage != PAGE_PROBLEMS) return;
            mProblem = problem;
            mProblemVolume = mAudio.getStreamVolume(AudioManager.STREAM_MUSIC);
            mProblemMuted = mAudio.isStreamMute(AudioManager.STREAM_MUSIC);
            mFixes = SoundFixes.fixes(problem, mKnobs, volumeLow());
            mFixIndex = 0;
            if (mFixes.isEmpty()) {
                if (problem == SoundFixes.HISS && mKnobs.available(SoundFixes.KEEP_ON)) {
                    showNoFix(R.string.sf_hiss_no_fix);
                } else {
                    showNoFix(SoundFixes.anyAvailable(problem, mKnobs)
                            ? R.string.sf_already_set : R.string.sf_no_setting);
                }
                return;
            }
            tryFix();
        });
    }

    private void tryFix() {
        final SoundFixes.Fix fix = mFixes.get(mFixIndex);
        final boolean volume = SoundFixes.VOLUME.equals(fix.key)
                || SoundFixes.MAX_VOLUME.equals(fix.key);
        startTrial(new Trial(fix.key, fix.value, mProblem, volume ? mProblemVolume : -1,
                mProblemMuted));
    }

    private void nextFix() {
        mFixIndex++;
        if (mFixIndex < mFixes.size()) {
            tryFix();
        } else {
            showNoFix(R.string.sf_tried_all);
        }
    }

    private void showNoFix(int message) {
        mPage = PAGE_NO_FIX;
        mHost.showSoundText(text(PROBLEM_LABELS[mProblem]), text(message));
        setStatus(null);
        mList.removeAllViews();
        addButton(R.string.sf_pick_another, v -> showProblems(mProblem));
        addButton(R.string.sf_back_to_check, v -> showMain());
        addButton(R.string.sf_all_settings, v -> showAll(null));
        // Never stuck on a first start, where the check must be answered
        addButton(R.string.sf_move_on, v -> {
            stopTune();
            mHost.soundAnswered();
        });
        focus(0);
    }

    // ---- All sound settings

    private void showAll(String focusKey) {
        mPage = PAGE_ALL;
        mHost.showSoundText(text(R.string.sf_all_settings), text(R.string.sf_all_body));
        consumeLaterStatus();
        mList.removeAllViews();
        addButton(R.string.av_sound_play, v -> play());
        addButton(R.string.sf_stop, v -> stopTune());
        int focusIndex = 0;
        for (String key : SoundFixes.ALL) {
            final boolean have = KtApply.available(key);
            final String value = have ? label(key, KtApply.current(key))
                    : mActivity.getString(R.string.sf_not_on_console);
            final Button b = addButton(mActivity.getString(R.string.sf_name_value, name(key),
                    value), v -> showTweak(key));
            // Can't be picked: the kernel here has no such knob
            b.setEnabled(have);
            if (key.equals(focusKey)) focusIndex = mList.getChildCount() - 1;
        }
        addButton(R.string.tutorial_back, v -> showMain());
        focus(focusIndex);
    }

    private void showTweak(String key) {
        mPage = PAGE_TWEAK;
        mTweak = key;
        final CharSequence body = TextUtils.concat(text(what(key)), "\n\n", text(helps(key)),
                "\n\n", mActivity.getString(R.string.sf_default_line,
                        label(key, KtApply.def(key))));
        mHost.showSoundText(name(key), body);
        consumeLaterStatus();
        mList.removeAllViews();
        final String now = mKnobs.current(key);
        final String def = KtApply.def(key);
        final String[] values = SoundFixes.values(key);
        int current = 0;
        for (int i = 0; i < values.length; i++) {
            final String value = values[i];
            String text = label(key, value);
            if (value.equals(def)) {
                text = mActivity.getString(R.string.sf_default_mark, text);
            }
            if (value.equals(now)) {
                text = mActivity.getString(R.string.sf_current_mark, text);
                current = i;
            }
            addButton(text, v -> tryTweak(key, value));
        }
        addButton(R.string.tutorial_back, v -> showAll(key));
        focus(current);
    }

    /** A value picked on a tweak's page: tried like a fix, kept only on "keep it". */
    private void tryTweak(String key, String value) {
        if (KtApply.paused()) {
            setStatus(text(R.string.sf_paused));
            return;
        }
        if (value.equals(mKnobs.current(key))) {
            return;
        }
        whenIdle(() -> {
            if (mPage != PAGE_TWEAK || !key.equals(mTweak)) return;
            final boolean volume = SoundFixes.MAX_VOLUME.equals(key);
            startTrial(new Trial(key, value, -1,
                    volume ? mAudio.getStreamVolume(AudioManager.STREAM_MUSIC) : -1,
                    volume && mAudio.isStreamMute(AudioManager.STREAM_MUSIC)));
        });
    }

    // ---- A try: applying, the answer, keeping or undoing

    private void startTrial(Trial t) {
        mTrial = t;
        mTryProblem = t.problem;
        mTryKey = t.key;
        mTryValue = t.value;
        mApplying = true;
        mUndoing = false;
        mPage = PAGE_TRY;
        showTry(TRY_PLAY_INDEX);
        final int generation = ++mGeneration;
        if (SoundFixes.VOLUME.equals(t.key)) {
            t.note = SoundFixes.trialNote(t.key, "", t.volume, t.muted);
            WORKER.execute(() -> KtApply.noteTrial(t.note));
            mAudio.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_UNMUTE, 0);
            mAudio.setStreamVolume(AudioManager.STREAM_MUSIC, volumeUpIndex(), 0);
            mHandler.post(() -> {
                if (generation == mGeneration) onLive(t);
            });
            return;
        }
        final long until = SystemClock.uptimeMillis() + APPLY_TIMEOUT_MS;
        WORKER.execute(() -> {
            // The note first, so a try is never saved without a way back
            t.before = KtApply.saved(t.key);
            t.note = SoundFixes.trialNote(t.key, t.before, t.volume, t.muted);
            KtApply.noteTrial(t.note);
            KtApply.set(t.key, t.value);
            mHandler.post(new Runnable() {
                @Override
                public void run() {
                    if (generation != mGeneration) return;
                    if (t.value.equals(KtApply.current(t.key))) {
                        if (SoundFixes.MAX_VOLUME.equals(t.key)) applyVolumeLimit(t);
                        onLive(t);
                    } else if (SystemClock.uptimeMillis() > until) {
                        // The kernel didn't take it: back as it was, then the next one
                        Toast.makeText(mActivity, R.string.sf_not_taken, Toast.LENGTH_SHORT)
                                .show();
                        undoThen(0, () -> {
                            if (t.problem >= 0) {
                                nextFix();
                            } else {
                                mLaterStatus = R.string.sf_not_taken;
                                showTweak(t.key);
                            }
                        });
                    } else {
                        mHandler.postDelayed(this, APPLY_POLL_MS);
                    }
                }
            });
        });
    }

    private void onLive(Trial t) {
        t.live = true;
        mApplying = false;
        // The answers come on where they are; the focus stays where the user has it, so an A
        // pressed just as the change lands can't keep it by surprise
        showTry(-1);
        if (t.problem == SoundFixes.CUT_OFF) {
            playAfterPause();
        } else if (t.problem == SoundFixes.HISS) {
            // The hiss is heard in the quiet: no tune
            stopTune();
        } else if (!SoundFixes.CHIP_LOG.equals(t.key)) {
            play();
        }
    }

    /** focusIndex: the button to focus, or -1 for the one focused now (by its place). */
    private void showTry(int focusIndex) {
        if (focusIndex < 0) {
            final View focused = mList.findFocus();
            focusIndex = focused != null ? mList.indexOfChild(focused) : TRY_PLAY_INDEX;
        }
        final boolean live = mTrial != null && mTrial.live && !mUndoing;
        final String name = name(mTryKey);
        final String value = label(mTryKey, mTryValue);
        // "Changed" only once the kernel has it
        final CharSequence change = mApplying || mUndoing
                ? mActivity.getString(R.string.sf_try_changing, name, value)
                : mActivity.getString(R.string.sf_try_changed, name, value);
        final boolean fromProblem = mTryProblem >= 0;
        if (fromProblem) {
            mHost.showSoundText(text(PROBLEM_LABELS[mTryProblem]), TextUtils.concat(
                    text(PROBLEM_LISTEN[mTryProblem]), "\n\n", change, "\n\n",
                    text(R.string.sf_try_ask)));
        } else {
            mHost.showSoundText(name, TextUtils.concat(change, "\n\n",
                    text(R.string.sf_keep_ask)));
        }
        if (mUndoing) {
            setStatus(text(R.string.sf_undoing));
        } else if (mApplying) {
            setStatus(text(R.string.sf_applying));
        } else if (fromProblem) {
            setStatus(mActivity.getString(R.string.sf_try_count, mFixIndex + 1, mFixes.size()));
        } else {
            setStatus(null);
        }
        mList.removeAllViews();
        if (fromProblem) {
            addButton(R.string.sf_better, v -> keep()).setEnabled(live);
            addButton(mFixIndex + 1 < mFixes.size() ? R.string.sf_not_better_next
                    : R.string.sf_not_better_last, v -> undoThen(0, this::nextFix))
                    .setEnabled(live);
        } else {
            addButton(R.string.sf_keep, v -> keep()).setEnabled(live);
            addButton(R.string.sf_undo, v -> undoThen(R.string.sf_undone, this::showTryOrigin))
                    .setEnabled(live);
        }
        if (mTryProblem == SoundFixes.CUT_OFF) {
            addButton(R.string.sf_play_after_pause, v -> playAfterPause());
        } else {
            addButton(R.string.av_sound_play_again, v -> play());
        }
        addButton(R.string.sf_stop, v -> {
            stopTune();
            if (fromProblem && !mApplying && !mUndoing) setStatus(null);
        });
        // The list was rebuilt: keep the focus in it, or it falls onto the text on the left
        focus(focusIndex >= 0 ? focusIndex : TRY_PLAY_INDEX);
    }

    private void keep() {
        final Trial t = mTrial;
        if (t == null || !t.live) return;
        mTrial = null;
        ++mGeneration;
        if (SoundFixes.MAX_VOLUME.equals(t.key)) {
            rememberVolumeBeforeCap(t);
        }
        WORKER.execute(() -> KtApply.clearTrial(t.note));
        final String kept = mActivity.getString(t.problem >= 0 ? R.string.sf_kept
                : R.string.sf_kept_setting, name(t.key), label(t.key, t.value));
        if (t.problem >= 0) {
            mPlayed = true;
            mMainStatus = kept;
            showMain();
            play();
        } else {
            showTweak(t.key);
            setStatus(kept);
        }
    }

    /** Undoes the try, shows "undoing" until the kernel has it back, then goes on. */
    private void undoThen(int status, Runnable then) {
        final Trial t = mTrial;
        mTrial = null;
        if (t == null) {
            if (status != 0) mLaterStatus = status;
            then.run();
            return;
        }
        mUndoing = true;
        mApplying = false;
        showTry(-1);
        final int generation = ++mGeneration;
        undo(t, ok -> {
            if (generation != mGeneration) return;
            mUndoing = false;
            if (!ok) {
                mLaterStatus = R.string.sf_not_taken;
            } else if (status != 0) {
                mLaterStatus = status;
            }
            then.run();
        });
    }

    private void showTryOrigin() {
        if (mTryProblem >= 0) {
            showProblems(mTryProblem);
        } else if (mTryKey != null && !SoundFixes.VOLUME.equals(mTryKey)) {
            showTweak(mTryKey);
        } else {
            showMain();
        }
    }

    /** Leaving or out of sight: undo now, the waiting goes on in the background. */
    private void abandon() {
        final Trial t = mTrial;
        mTrial = null;
        mApplying = false;
        mUndoing = false;
        ++mGeneration;
        mHandler.removeCallbacksAndMessages(null);
        stopTune();
        if (t != null) {
            undo(t, null);
        }
    }

    /**
     * Puts a try's saved choice back (in order after its write, on the worker), waits for the
     * kernel to have it and asks once more if it doesn't, then puts the media volume back and
     * drops the note. The waiting runs on CLEANUP, which leaving never clears.
     */
    private void undo(Trial t, Done done) {
        sUndosInFlight++;
        final Done finish = ok -> {
            sUndosInFlight--;
            if (done != null) done.done(ok);
        };
        if (SoundFixes.VOLUME.equals(t.key)) {
            restoreVolume(t.volume, t.muted);
            WORKER.execute(() -> KtApply.clearTrial(t.note));
            CLEANUP.post(() -> finish.done(true));
            return;
        }
        WORKER.execute(() -> {
            KtApply.restore(t.key, t.before);
            final String expected = KtApply.expected(t.key, t.before);
            CLEANUP.post(new Settle(t.key, t.before, expected, () -> {
                if (t.volume >= 0) restoreVolume(t.volume, t.muted);
            }, t.note, finish));
        });
    }

    /** Waits until the kernel has the expected value, asking once more after a timeout. */
    private static final class Settle implements Runnable {
        private final String mKey;
        private final String mSaved;
        private final String mExpected;
        private final Runnable mAfter;
        private final String mNote;
        private final Done mDone;
        private long mUntil = SystemClock.uptimeMillis() + APPLY_TIMEOUT_MS;
        private boolean mAskedAgain;

        Settle(String key, String saved, String expected, Runnable after, String note,
                Done done) {
            mKey = key;
            mSaved = saved;
            mExpected = expected;
            mAfter = after;
            mNote = note;
            mDone = done;
        }

        @Override
        public void run() {
            final boolean there = mExpected.equals(KtApply.current(mKey));
            if (!there && SystemClock.uptimeMillis() <= mUntil) {
                CLEANUP.postDelayed(this, APPLY_POLL_MS);
                return;
            }
            if (!there && !mAskedAgain) {
                mAskedAgain = true;
                mUntil = SystemClock.uptimeMillis() + APPLY_TIMEOUT_MS;
                WORKER.execute(() -> KtApply.restore(mKey, mSaved));
                CLEANUP.postDelayed(this, APPLY_POLL_MS);
                return;
            }
            if (mAfter != null) mAfter.run();
            // The saved choice is back either way; the note only helps until then
            WORKER.execute(() -> KtApply.clearTrial(mNote));
            if (mDone != null) mDone.done(there);
        }
    }

    /** Runs once no undo waits for the kernel any more (or after APPLY_TIMEOUT_MS twice). */
    private void whenIdle(Runnable then) {
        final int generation = mGeneration;
        final long until = SystemClock.uptimeMillis() + 2 * APPLY_TIMEOUT_MS;
        mHandler.post(new Runnable() {
            @Override
            public void run() {
                if (generation != mGeneration) return;
                if (sUndosInFlight <= 0 || SystemClock.uptimeMillis() > until) {
                    then.run();
                } else {
                    mHandler.postDelayed(this, APPLY_POLL_MS);
                }
            }
        });
    }

    /**
     * A try that never ended in an earlier run (the process was killed): put it back now. The
     * helper does the same at the next start. True when something was put back.
     */
    private boolean rollBackUnfinished() {
        final String note = KtApply.trial();
        if (note.isEmpty() || sUndosInFlight > 0) return false;
        final SoundFixes.Trial old = SoundFixes.parseTrial(note);
        if (old == null) {
            WORKER.execute(() -> KtApply.clearTrial(note));
            return false;
        }
        Log.i(TAG, "Putting back an unfinished try of " + old.key);
        final Trial t = new Trial(old.key, "", -1, old.volume, old.muted);
        t.before = old.before;
        t.note = note;
        undo(t, null);
        return true;
    }

    // ---- The media volume

    /**
     * Puts the media volume back, muted or not as it was. Setting it to 0 also mutes it
     * (AudioService), but stepping down to 0 doesn't, like the volume button: so 0 without
     * mute is set as one step and one step down (seen on the R36 Ultra, 2026-12-22).
     */
    private void restoreVolume(int volume, boolean muted) {
        if (volume < 0) return;
        try {
            if (volume == 0 && !muted) {
                mAudio.setStreamVolume(AudioManager.STREAM_MUSIC, 1, 0);
                mAudio.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_LOWER,
                        0);
            } else {
                mAudio.setStreamVolume(AudioManager.STREAM_MUSIC, volume, 0);
            }
            if (muted && !mAudio.isStreamMute(AudioManager.STREAM_MUSIC)) {
                mAudio.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_MUTE,
                        0);
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't put the volume back", e);
        }
    }

    /**
     * Maximum volume counts from the next volume change (AudioService reads the limit then).
     * A lower limit: setting the volume to what it reads now, which the limit already caps.
     * A higher one: the volume a kept lower limit pulled down comes back.
     */
    private void applyVolumeLimit(Trial t) {
        try {
            final int before = mPrefs.getInt(VOLUME_BEFORE_CAP, -1);
            final boolean lower = SoundFixes.lowersVolume(
                    KtApply.expected(t.key, t.before), t.value);
            int volume = mAudio.getStreamVolume(AudioManager.STREAM_MUSIC);
            if (!lower && before > volume) {
                volume = Math.min(before,
                        mAudio.getStreamMaxVolume(AudioManager.STREAM_MUSIC));
            }
            mAudio.setStreamVolume(AudioManager.STREAM_MUSIC, volume, 0);
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't apply the volume limit", e);
        }
    }

    /** A kept lower maximum: remember the volume it pulled down; a higher one forgets it. */
    private void rememberVolumeBeforeCap(Trial t) {
        final boolean lower = SoundFixes.lowersVolume(KtApply.expected(t.key, t.before),
                t.value);
        final SharedPreferences.Editor e = mPrefs.edit();
        if (lower) {
            if (t.volume > mAudio.getStreamVolume(AudioManager.STREAM_MUSIC)
                    && !mPrefs.contains(VOLUME_BEFORE_CAP)) {
                e.putInt(VOLUME_BEFORE_CAP, t.volume);
            }
        } else {
            e.remove(VOLUME_BEFORE_CAP);
        }
        e.apply();
    }

    /** Muted, or at a quarter of the way up or less: as good as no sound on a speaker. */
    private boolean volumeLow() {
        final int max = mAudio.getStreamMaxVolume(AudioManager.STREAM_MUSIC);
        return mAudio.isStreamMute(AudioManager.STREAM_MUSIC)
                || mAudio.getStreamVolume(AudioManager.STREAM_MUSIC) * 4 <= max;
    }

    private int volumeUpIndex() {
        return Math.max(1, Math.round(
                mAudio.getStreamMaxVolume(AudioManager.STREAM_MUSIC) * VOLUME_UP));
    }

    // ---- The tune

    private void play() {
        mHandler.removeCallbacks(mPlayAfterPause);
        // Never from a late callback while the tutorial is paused or out of sight
        if (!mHost.isSoundResumed()) return;
        final int serial = ++mPlaySerial;
        final Context app = mActivity.getApplicationContext();
        WORKER.execute(() -> {
            if (serial != mPlaySerial) return;
            releasePlayer();
            try {
                // Always a new player: the codec picks the speaker path and the amplifier when
                // a sound starts, so a changed tweak counts from here
                mPlayer = MediaPlayer.create(app, R.raw.sound_check);
                if (mPlayer != null) {
                    mPlayer.setLooping(true);
                    mPlayer.start();
                }
            } catch (RuntimeException e) {
                Log.w(TAG, "Couldn't play the sound check", e);
            }
        });
    }

    private void stopTune() {
        mHandler.removeCallbacks(mPlayAfterPause);
        ++mPlaySerial;
        WORKER.execute(this::releasePlayer);
    }

    private void releasePlayer() {
        if (mPlayer != null) {
            try {
                mPlayer.release();
            } catch (RuntimeException e) {
                // already gone
            }
            mPlayer = null;
        }
    }

    private final Runnable mPlayAfterPause = () -> {
        play();
        if (mPage == PAGE_TRY && !mApplying && !mUndoing) {
            setStatus(text(R.string.av_sound_playing));
        }
    };

    private void playAfterPause() {
        stopTune();
        setStatus(text(R.string.sf_quiet));
        mHandler.postDelayed(mPlayAfterPause, PAUSE_MS);
    }

    // ---- Texts

    private CharSequence text(int res) {
        return mActivity.getText(res);
    }

    private String name(String key) {
        switch (key) {
            case SoundFixes.HP_DET:
                return mActivity.getString(R.string.sf_hp_det_flip);
            case SoundFixes.FORCE:
                return mActivity.getString(R.string.sf_spk_hp_force);
            case SoundFixes.AMP:
                return mActivity.getString(R.string.sf_spk_amp);
            case SoundFixes.KEEP_ON:
                return mActivity.getString(R.string.sf_spk_keep_on);
            case SoundFixes.MAX_VOLUME:
                return mActivity.getString(R.string.sf_max_volume);
            case SoundFixes.CHIP_LOG:
                return mActivity.getString(R.string.sf_power_chip_log);
            default:
                return mActivity.getString(R.string.sf_media_volume);
        }
    }

    private static int what(String key) {
        switch (key) {
            case SoundFixes.HP_DET:
                return R.string.sf_hp_det_flip_what;
            case SoundFixes.FORCE:
                return R.string.sf_spk_hp_force_what;
            case SoundFixes.AMP:
                return R.string.sf_spk_amp_what;
            case SoundFixes.KEEP_ON:
                return R.string.sf_spk_keep_on_what;
            case SoundFixes.MAX_VOLUME:
                return R.string.sf_max_volume_what;
            default:
                return R.string.sf_power_chip_log_what;
        }
    }

    private static int helps(String key) {
        switch (key) {
            case SoundFixes.HP_DET:
                return R.string.sf_hp_det_flip_helps;
            case SoundFixes.FORCE:
                return R.string.sf_spk_hp_force_helps;
            case SoundFixes.AMP:
                return R.string.sf_spk_amp_helps;
            case SoundFixes.KEEP_ON:
                return R.string.sf_spk_keep_on_helps;
            case SoundFixes.MAX_VOLUME:
                return R.string.sf_max_volume_helps;
            default:
                return R.string.sf_power_chip_log_helps;
        }
    }

    private static final int[] MAX_VOLUME_LABELS = {
        R.string.sf_max_volume_full, R.string.sf_max_volume_90, R.string.sf_max_volume_80,
        R.string.sf_max_volume_70, R.string.sf_max_volume_60, R.string.sf_max_volume_50,
        R.string.sf_max_volume_40, R.string.sf_max_volume_30, R.string.sf_max_volume_20,
        R.string.sf_max_volume_10,
    };

    /** A value in the words Kernel Tweaks uses for it. */
    private String label(String key, String value) {
        switch (key) {
            case SoundFixes.HP_DET:
                return mActivity.getString("Y".equals(value) ? R.string.sf_hp_det_flipped
                        : R.string.sf_hp_det_normal);
            case SoundFixes.FORCE:
            case SoundFixes.KEEP_ON:
                return mActivity.getString("Y".equals(value) ? R.string.sf_on : R.string.sf_off);
            case SoundFixes.CHIP_LOG:
                return mActivity.getString("0".equals(value) ? R.string.sf_off : R.string.sf_on);
            case SoundFixes.AMP:
                if ("0".equals(value)) return mActivity.getString(R.string.sf_spk_amp_builtin);
                if ("1".equals(value)) return mActivity.getString(R.string.sf_spk_amp_external);
                return mActivity.getString(R.string.sf_spk_amp_auto);
            case SoundFixes.MAX_VOLUME:
                for (int i = 0; i < SoundFixes.MAX_VOLUME_VALUES.length; i++) {
                    if (SoundFixes.MAX_VOLUME_VALUES[i].equals(value)) {
                        return mActivity.getString(MAX_VOLUME_LABELS[i]);
                    }
                }
                return value;
            default:
                return NumberFormat.getPercentInstance().format(VOLUME_UP);
        }
    }

    // ---- The list

    /** Shows a status left for this page (B from a try says "undone" on the page it goes to). */
    private void consumeLaterStatus() {
        setStatus(mLaterStatus != 0 ? text(mLaterStatus) : null);
        mLaterStatus = 0;
    }

    private void setStatus(CharSequence status) {
        mStatus.setText(status);
        mStatus.setVisibility(TextUtils.isEmpty(status) ? View.GONE : View.VISIBLE);
    }

    private Button addButton(int text, View.OnClickListener listener) {
        return addButton(mActivity.getText(text), listener);
    }

    private Button addButton(CharSequence text, View.OnClickListener listener) {
        final Button b = (Button) LayoutInflater.from(mActivity).inflate(
                R.layout.tutorial_sound_button, mList, false);
        b.setText(text);
        b.setOnClickListener(listener);
        mList.addView(b);
        return b;
    }

    private void focus(int index) {
        if (index >= 0 && index < mList.getChildCount()
                && mList.getChildAt(index).isEnabled()) {
            mList.getChildAt(index).requestFocus();
        } else {
            focusFirst();
        }
        if (index == 0) {
            mScroll.scrollTo(0, 0);
        }
    }
}

package org.andr36oid.guide;

import android.os.SystemClock;
import android.os.SystemProperties;

/**
 * The same way Settings &gt; System &gt; Kernel Tweaks (KernelTweaksFragment) and Buttons on
 * this console (Controllers' ButtonFinderActivity) save a kernel tweak: the choice goes in
 * persist.andr36oid.kt.&lt;key&gt; (empty follows the kernel's own default), then the root
 * helper andr36oid-ktweaks.sh is asked to write it. It reports the boot default in
 * sys.andr36oid.ktd.&lt;key&gt; and what the kernel took in sys.andr36oid.ktc.&lt;key&gt;, so
 * reading is all properties. No new plumbing: QuickStart runs as the system uid, like the
 * two apps above, so the same properties and service work here.
 */
final class KtApply {

    private static final String SERVICE = "andr36oid-ktweaks";
    private static final String REQUEST_PROP = "sys.andr36oid.kt.request";
    private static final String WANT_PREFIX = "persist.andr36oid.kt.";
    private static final String DEFAULT_PREFIX = "sys.andr36oid.ktd.";
    private static final String CURRENT_PREFIX = "sys.andr36oid.ktc.";

    private KtApply() {
    }

    /** What the kernel had at boot, "" when this console doesn't have the knob. */
    static String def(String key) {
        return SystemProperties.get(DEFAULT_PREFIX + key, "").trim();
    }

    /** What the kernel has now: the helper's last report, else the boot default. */
    static String current(String key) {
        final String v = SystemProperties.get(CURRENT_PREFIX + key, "").trim();
        return v.isEmpty() ? def(key) : v;
    }

    /** Whether this console has the knob (so there is a default to go back to). */
    static boolean available(String key) {
        return !def(key).isEmpty();
    }

    /**
     * Saves a tweak and asks the helper to write it, exactly as KernelTweaksFragment.save does:
     * the default is stored as "" so it keeps following the kernel.
     */
    static void set(String key, String value) {
        SystemProperties.set(WANT_PREFIX + key, value.equals(def(key)) ? "" : value);
        request();
    }

    /** The saved choice, "" when it follows the kernel's default (what set and clear store). */
    static String saved(String key) {
        return SystemProperties.get(WANT_PREFIX + key, "");
    }

    /**
     * Puts back a saved choice read with saved() earlier, exactly as it was ("" included), and
     * asks the helper to write it. For undoing a change: the kernel's value may still lag.
     */
    static void restore(String key, String savedValue) {
        SystemProperties.set(WANT_PREFIX + key, savedValue);
        request();
    }

    /**
     * The tutorial's sound check notes a change it is trying here, as
     * &lt;key&gt;|&lt;saved choice before&gt;|&lt;media volume before&gt;|&lt;muted&gt;, before it writes the change, and
     * clears it once the change is kept or undone. If the try never ends (power off, crash,
     * kill), the Kernel Tweaks helper's boot run (kt_trial_rollback) or the next sound check
     * puts the saved choice back.
     */
    static final String TRIAL_PROP = WANT_PREFIX + "trial";

    static String trial() {
        return SystemProperties.get(TRIAL_PROP, "");
    }

    static void noteTrial(String note) {
        SystemProperties.set(TRIAL_PROP, note);
    }

    /** Clears the note, if it is still this one (a newer try keeps its own). */
    static void clearTrial(String note) {
        if (note != null && note.equals(trial())) {
            SystemProperties.set(TRIAL_PROP, "");
        }
    }

    /** Kernel Tweaks are switched off, or paused after failed starts: the helper writes nothing. */
    static boolean paused() {
        final String p = SystemProperties.get(WANT_PREFIX + "paused", "");
        return "1".equals(p) || "crash".equals(p);
    }

    /** What the kernel should have once the helper wrote a saved choice. */
    static String expected(String key, String savedValue) {
        return savedValue.isEmpty() ? def(key) : savedValue;
    }

    /** Back to the console's own default for this knob. */
    static void clear(String key) {
        SystemProperties.set(WANT_PREFIX + key, "");
        request();
    }

    private static void request() {
        SystemProperties.set(REQUEST_PROP, Long.toString(SystemClock.elapsedRealtime()));
        SystemProperties.set("ctl.start", SERVICE);
    }
}

package org.andr36oid.guide;

import java.util.ArrayList;
import java.util.List;

/**
 * Which sound tweaks the tutorial's sound check tries for each problem, in order. Plain Java
 * (no Android types) so the choice can be tested on the host. The keys are the Kernel Tweaks
 * keys (KernelTweaks Tweaks.java, andr36oid-ktweaks.sh); the values are the ones Kernel Tweaks
 * offers for them.
 */
final class SoundFixes {

    /** Headphone detection: N normal, Y flipped (snd_soc_simple_card_utils hp_det_flip) */
    static final String HP_DET = "hp_det_flip";
    /** Speaker + headphones always on: N/Y (snd_soc_rk817 force_spk_hp) */
    static final String FORCE = "spk_hp_force";
    /** Speaker amplifier: -1 as the device tree says, 0 built-in, 1 external */
    static final String AMP = "spk_amp";
    /** Keep the speaker amplifier on: N/Y */
    static final String KEEP_ON = "spk_keep_on";
    /** Maximum volume: 0 for full, else 90 to 10 percent (sys.andr36oid.max_volume) */
    static final String MAX_VOLUME = "max_volume";
    /** Power chip log: 0/1, the RK817 charger, battery and codec dbg_level */
    static final String CHIP_LOG = "power_chip_log";
    /** Not a kernel tweak: the media volume, turned up first when it is very low. */
    static final String VOLUME = "media_volume";

    /** Every sound tweak, in the order of the "all sound settings" list. */
    static final String[] ALL = {HP_DET, FORCE, AMP, KEEP_ON, MAX_VOLUME, CHIP_LOG};

    static final String[] AMP_VALUES = {"-1", "0", "1"};
    static final String[] MAX_VOLUME_VALUES =
            {"0", "90", "80", "70", "60", "50", "40", "30", "20", "10"};
    static final String[] YES_NO = {"N", "Y"};
    static final String[] OFF_ON = {"0", "1"};

    // The problems, in the order of the list
    static final int NO_SPEAKER = 0;
    static final int NO_HEADPHONES = 1;
    static final int SPEAKER_WITH_HEADPHONES = 2;
    static final int NO_SOUND = 3;
    static final int CUT_OFF = 4;
    static final int CRACKLE = 5;
    static final int HISS = 6;
    static final int PROBLEMS = 7;

    /** The lower limits tried for crackling, loudest first. */
    private static final String[] QUIETER = {"80", "60", "40", "20"};
    private static final int MAX_QUIETER_TRIES = 3;

    /** What the console has now. KtApply on the console, a map in the host test. */
    interface Knobs {
        boolean available(String key);

        String current(String key);
    }

    static final class Fix {
        final String key;
        final String value;

        Fix(String key, String value) {
            this.key = key;
            this.value = value;
        }

        @Override
        public String toString() {
            return key + "=" + value;
        }
    }

    private SoundFixes() {
    }

    /** The values a tweak can take, as Kernel Tweaks offers them. */
    static String[] values(String key) {
        switch (key) {
            case AMP:
                return AMP_VALUES;
            case MAX_VOLUME:
                return MAX_VOLUME_VALUES;
            case CHIP_LOG:
                return OFF_ON;
            default:
                return YES_NO;
        }
    }

    /**
     * The fixes to try for a problem, in order: only knobs this console has, and only values
     * that differ from what it has now. volumeLow puts "turn the volume up" first for the
     * problems where a quiet console sounds the same as a broken one.
     */
    static List<Fix> fixes(int problem, Knobs k, boolean volumeLow) {
        final List<Fix> out = new ArrayList<>();
        switch (problem) {
            case NO_SPEAKER:
                if (volumeLow) out.add(new Fix(VOLUME, ""));
                add(out, k, HP_DET, flip(k.current(HP_DET)));
                add(out, k, FORCE, "Y");
                addAmps(out, k);
                break;
            case NO_HEADPHONES:
                if (volumeLow) out.add(new Fix(VOLUME, ""));
                add(out, k, HP_DET, flip(k.current(HP_DET)));
                add(out, k, FORCE, "Y");
                break;
            case SPEAKER_WITH_HEADPHONES:
                add(out, k, HP_DET, flip(k.current(HP_DET)));
                add(out, k, FORCE, "N");
                break;
            case NO_SOUND:
                if (volumeLow) out.add(new Fix(VOLUME, ""));
                add(out, k, FORCE, "Y");
                add(out, k, HP_DET, flip(k.current(HP_DET)));
                addAmps(out, k);
                break;
            case CUT_OFF:
                add(out, k, KEEP_ON, "Y");
                break;
            case CRACKLE:
                if (k.available(MAX_VOLUME)) {
                    final int now = percent(k.current(MAX_VOLUME));
                    int tries = 0;
                    for (String v : QUIETER) {
                        if (Integer.parseInt(v) < now && tries < MAX_QUIETER_TRIES) {
                            out.add(new Fix(MAX_VOLUME, v));
                            tries++;
                        }
                    }
                }
                break;
            case HISS:
                add(out, k, KEEP_ON, "N");
                break;
            default:
                break;
        }
        return out;
    }

    /** The knobs that could help with a problem, to tell "none here" from "all set already". */
    static String[] related(int problem) {
        switch (problem) {
            case NO_SPEAKER:
            case NO_SOUND:
                return new String[] {HP_DET, FORCE, AMP};
            case NO_HEADPHONES:
            case SPEAKER_WITH_HEADPHONES:
                return new String[] {HP_DET, FORCE};
            case CUT_OFF:
            case HISS:
                return new String[] {KEEP_ON};
            case CRACKLE:
                return new String[] {MAX_VOLUME};
            default:
                return new String[0];
        }
    }

    static boolean anyAvailable(int problem, Knobs k) {
        for (String key : related(problem)) {
            if (k.available(key)) return true;
        }
        return false;
    }

    /**
     * The note for a change being tried (KtApply.TRIAL_PROP): key|saved choice before|media
     * volume before (-1 for none)|1 when it was muted. The Kernel Tweaks helper reads only the
     * first two fields.
     */
    static String trialNote(String key, String before, int volume, boolean muted) {
        return key + "|" + before + "|" + volume + "|" + (muted ? "1" : "0");
    }

    /** A parsed note: what to put back. */
    static final class Trial {
        final String key;
        final String before;
        final int volume;
        final boolean muted;

        Trial(String key, String before, int volume, boolean muted) {
            this.key = key;
            this.before = before;
            this.volume = volume;
            this.muted = muted;
        }
    }

    /**
     * Reads a note back, or null when it isn't one of ours (then it is only dropped). The
     * saved choice must be empty or a value Kernel Tweaks offers for that key, like the
     * helper's own check.
     */
    static Trial parseTrial(String note) {
        if (note == null) return null;
        final String[] f = note.split("\\|", -1);
        if (f.length != 4) return null;
        final String key = f[0];
        final String before = f[1];
        boolean known = VOLUME.equals(key) && before.isEmpty();
        for (String k : ALL) {
            if (k.equals(key)) {
                known = before.isEmpty();
                for (String v : values(key)) {
                    if (v.equals(before)) known = true;
                }
            }
        }
        if (!known || !("0".equals(f[3]) || "1".equals(f[3]))) return null;
        final int volume;
        try {
            volume = Integer.parseInt(f[2]);
        } catch (NumberFormatException e) {
            return null;
        }
        if (volume < -1) return null;
        return new Trial(key, before, volume, "1".equals(f[3]));
    }

    /** Whether a new maximum volume is lower than the old one (both as saved values). */
    static boolean lowersVolume(String now, String next) {
        return percent(next) < percent(now);
    }

    /** Y for N and N for Y: the other way of reading the headphone switch. */
    static String flip(String value) {
        return "Y".equals(value) ? "N" : "Y";
    }

    /** The maximum volume as a percentage; "0" (no limit) and anything odd are 100. */
    static int percent(String value) {
        try {
            final int p = Integer.parseInt(value.trim());
            return p >= 10 && p < 100 ? p : 100;
        } catch (NumberFormatException | NullPointerException e) {
            return 100;
        }
    }

    private static void addAmps(List<Fix> out, Knobs k) {
        add(out, k, AMP, "0");
        add(out, k, AMP, "1");
    }

    private static void add(List<Fix> out, Knobs k, String key, String value) {
        if (k.available(key) && !value.equals(k.current(key))) {
            out.add(new Fix(key, value));
        }
    }
}

package org.andr36oid.subsystemsetup;

import java.io.File;

/** How a start this screen asked for ended, from its start record. No Android types: host-tested. */
final class LaunchResult {
    enum Verdict { WAIT, FAILED, DONE }
    /** The broker's and the app's clocks can differ by a moment. */
    static final long SKEW_MS = 3000;
    /** How long a finished session may take to write the end of its record. */
    static final long RECORD_WAIT_MS = 6000;

    private LaunchResult() {}

    /**
     * askedAt: wall clock of this screen's start request, 0 if none. started: the newest record's start (wall clock,
     * -1 if none). outcome: its outcome. waitedMs: time since the session ended.
     */
    static Verdict decide(long askedAt, long started, String outcome, long waitedMs) {
        if (askedAt <= 0) return Verdict.DONE;
        boolean ours = started >= 0 && started >= askedAt - SKEW_MS;
        if (ours && "failed".equals(outcome)) return Verdict.FAILED;
        if (ours && !"starting".equals(outcome) && !"running".equals(outcome)) return Verdict.DONE;
        return waitedMs < RECORD_WAIT_MS ? Verdict.WAIT : Verdict.DONE;
    }

    /** What the player started, in their words: the port, tool or game, else the system. */
    static String label(String spec, String rom, String system) {
        String s = spec == null ? "" : spec.trim();
        if ("PM".equalsIgnoreCase(s)) return "PortMaster";
        if ("RACORE".equals(s)) return rom == null || rom.isEmpty() ? system : stripExtension(new File(rom).getName());
        if (s.startsWith("TOOL:")) s = s.substring(5);
        if (s.isEmpty() || "ES".equals(s) || "OS".equals(s) || "SETUP".equals(s) || "INIT".equals(s) || "RA".equals(s)) return system;
        if (s.startsWith("/")) s = new File(s).getName();
        return s.toLowerCase(java.util.Locale.ROOT).endsWith(".sh") ? s.substring(0, s.length() - 3) : s;
    }

    private static String stripExtension(String name) {
        int dot = name.lastIndexOf('.');
        return dot > 0 ? name.substring(0, dot) : name;
    }
}

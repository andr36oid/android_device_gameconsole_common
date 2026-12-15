package org.andr36oid.perfoverlay;

import java.util.Arrays;

/** Actual presentation intervals, ordered oldest to newest for the HUD. */
final class FrameTimes {
    private static final long NS_PER_MS = 1_000_000;
    private static final long STALE_NS = 3_000 * NS_PER_MS;
    private static final int CAPACITY = 20;
    private static final String BARS = "▁▂▃▄▅▆▇█";

    private FrameTimes() { }

    static int[] sample(long[] presents, long now) {
        final long[] sorted = presents.clone();
        Arrays.sort(sorted);
        int start = sorted.length - 1;
        while (start >= 0 && sorted[start] > now) start--;
        if (start < 1 || now - sorted[start] > STALE_NS) return new int[0];
        final int[] intervals = new int[CAPACITY];
        int next = intervals.length;
        long newer = sorted[start];
        for (int i = start - 1; i >= 0 && next > 0 && sorted[i] > 0; i--) {
            final long older = sorted[i];
            if (older == newer) continue;
            final long interval = (newer - older + NS_PER_MS / 2) / NS_PER_MS;
            intervals[--next] = (int) Math.max(1, Math.min(Integer.MAX_VALUE, interval));
            newer = older;
        }
        return Arrays.copyOfRange(intervals, next, intervals.length);
    }

    static String bars(int[] intervals) {
        final StringBuilder result = new StringBuilder(intervals.length);
        for (int ms : intervals) {
            final long height = (ms + 4L) / 8;
            result.append(BARS.charAt((int) Math.max(0, Math.min(BARS.length() - 1, height - 1))));
        }
        return result.toString();
    }
}

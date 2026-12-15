package org.andr36oid.perfoverlay;

import java.util.ArrayDeque;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.Map;
import java.util.Set;

/**
 * The app frame rate from SurfaceFlinger's frame counters (transaction 1037, see
 * services/surfaceflinger/FrameCounters.h). Plain Java, so the host test can run it; the
 * binder call itself is in AppFrames.
 *
 * SurfaceFlinger counts, per layer of the app in front, every new frame it put into a
 * composition of the screen, and keeps the vsync time of the newest one. The overlay
 * keeps the previous reading of every layer and takes the differences. The layer with the
 * most new frames wins; a SurfaceView (where games draw) wins a tie.
 *
 * Frame rate = new frames / the time they cover. That time runs from the newest frame of
 * the last reading to the newest frame of this one, so a steady 60 fps reads exactly 60.
 * If the app has not shown a frame for longer than its slowest interval in the window,
 * it is stalling, and the time runs up to now instead.
 */
final class SfFrameCounters {

    /** Interval buckets in refresh periods: 1, 2, 3, 4, 5, 6-8, 9-16, more than 16. */
    static final int BUCKETS = 8;
    /** Refresh periods taken for a frame in each bucket, for the 1 % low. */
    private static final double[] BUCKET_PERIODS = {1, 2, 3, 4, 5, 7, 12, 24};
    /** How far back the 1 % low looks. */
    static final long LOW_WINDOW_NS = 10_000_000_000L;

    static final int KIND_SURFACE_VIEW = 1;

    /** One layer in a reply. */
    static final class Record {
        int layerId;
        int kind;
        long presented;
        long lastPresentNs;
        long dropped;
        long maxIntervalNs;
        long[] buckets = new long[BUCKETS];
        String name;
    }

    /** A whole reply. {@code records} is null when SurfaceFlinger was busy. */
    static final class Reply {
        long nowNs;
        long periodNs;
        Record[] records;
    }

    /** What the last update found. */
    static final class Result {
        /** Frames per second, -1 if unknown (first reading of an app, SurfaceFlinger busy). */
        int fps = -1;
        /** Queued frames per second that never reached the screen, -1 if unknown. */
        int droppedPerSecond = -1;
        /** Longest time between two frames in this window, in ms, -1 if unknown. */
        int worstFrameMs = -1;
        /** Frame rate the slowest 1 % of frames of the last ~10 s ran at, -1 if unknown. */
        int lowFps = -1;
        /** The layer measured, for the log. */
        String layer;
        /** How many new frames the chosen layer had. */
        long frames;
    }

    private static final class Base {
        long presented;
        /** Where the last window ended: the newest frame then, or the time of a stall. */
        long endNs;
        long dropped;
        long nowNs;
        long[] buckets;
        /** Bucket differences of the readings of the last 10 s, newest last; the last
         *  element of each is the time of the reading. */
        final ArrayDeque<long[]> recent = new ArrayDeque<>();
    }

    private final Map<Integer, Base> mBases = new HashMap<>();
    private String mPackage;
    private int mChosen = -1;

    /** Forget everything, e.g. after the screen was off. */
    void reset() {
        mBases.clear();
        mPackage = null;
        mChosen = -1;
    }

    /** Takes a reading for the app {@code pkg}. */
    Result update(String pkg, Reply reply) {
        final Result result = new Result();
        if (!pkg.equals(mPackage)) {
            reset();
            mPackage = pkg;
        }
        if (reply.records == null) {
            return result;
        }

        Record best = null;
        long bestFrames = -1;
        final Map<Integer, long[]> windows = new HashMap<>();
        final Set<Integer> seen = new HashSet<>();
        boolean fresh = false;
        for (Record r : reply.records) {
            seen.add(r.layerId);
            Base base = mBases.get(r.layerId);
            if (base != null && r.presented < base.presented) {
                // SurfaceFlinger restarted and handed the id out again
                base = null;
            }
            if (base == null) {
                base = new Base();
                base.presented = r.presented;
                base.endNs = r.lastPresentNs > 0 ? r.lastPresentNs : reply.nowNs;
                base.dropped = r.dropped;
                base.nowNs = reply.nowNs;
                base.buckets = r.buckets.clone();
                mBases.put(r.layerId, base);
                fresh = true;
                continue;
            }
            final long frames = r.presented - base.presented;
            final long start = base.endNs;
            final long end = windowEnd(frames, start, r.lastPresentNs, r.maxIntervalNs,
                    reply.nowNs);
            windows.put(r.layerId, new long[] {frames, start, end, base.dropped, base.nowNs});

            final long[] diff = new long[BUCKETS + 1];
            diff[BUCKETS] = reply.nowNs;
            for (int i = 0; i < BUCKETS && i < r.buckets.length; i++) {
                diff[i] = Math.max(0, r.buckets[i] - (i < base.buckets.length ? base.buckets[i] : 0));
            }
            base.recent.addLast(diff);
            while (reply.nowNs - base.recent.peekFirst()[BUCKETS] > LOW_WINDOW_NS) {
                base.recent.removeFirst();
            }
            base.presented = r.presented;
            base.endNs = end;
            base.dropped = r.dropped;
            base.nowNs = reply.nowNs;
            base.buckets = r.buckets.clone();

            if (frames > bestFrames
                    || (frames == bestFrames && better(r, best))) {
                best = r;
                bestFrames = frames;
            }
        }
        // Layers that are gone
        for (Iterator<Integer> it = mBases.keySet().iterator(); it.hasNext(); ) {
            if (!seen.contains(it.next())) {
                it.remove();
            }
        }
        if (best == null || (fresh && mChosen != -1 && !seen.contains(mChosen))) {
            // Nothing to compare with yet, or the layer measured is gone and a new one came
            // (another activity): give the new one a reading before picking again
            mChosen = -1;
            return result;
        }
        mChosen = best.layerId;
        final long[] w = windows.get(best.layerId);
        result.layer = best.name;
        result.frames = w[0];
        result.fps = perSecond(w[0], w[2] - w[1]);
        result.droppedPerSecond = perSecond(best.dropped - w[3], reply.nowNs - w[4]);
        long worst = best.maxIntervalNs;
        if (w[2] == reply.nowNs && best.lastPresentNs > 0) {
            // Stalling: the frame that is late counts too
            worst = Math.max(worst, reply.nowNs - best.lastPresentNs);
        }
        result.worstFrameMs = worst > 0 ? (int) ((worst + 500_000) / 1_000_000) : -1;
        result.lowFps = lowFps(mBases.get(best.layerId).recent, reply.periodNs);
        return result;
    }

    private boolean better(Record r, Record best) {
        if (best == null) {
            return true;
        }
        if (r.kind != best.kind) {
            return r.kind == KIND_SURFACE_VIEW;
        }
        return r.layerId == mChosen;
    }

    /**
     * Where a window that started at {@code start} ends: at the newest frame, or at
     * {@code now} if the app has been quiet for longer than its slowest frame interval.
     */
    static long windowEnd(long frames, long start, long lastPresentNs, long maxIntervalNs,
            long now) {
        if (frames <= 0 || lastPresentNs <= 0) {
            return Math.max(start, now);
        }
        final long mean = (lastPresentNs - start) / frames;
        final long slowest = Math.max(mean, maxIntervalNs);
        return now - lastPresentNs > slowest ? now : lastPresentNs;
    }

    /** {@code count} in {@code nanos} as a rate per second, rounded; -1 without time. */
    static int perSecond(long count, long nanos) {
        if (nanos <= 0 || count < 0) {
            return -1;
        }
        return (int) Math.round(count * 1e9 / nanos);
    }

    /**
     * The frame rate of the slowest 1 % of frame intervals: the 99th percentile interval
     * from the buckets, in refresh periods, turned into a rate. -1 without frames or period.
     */
    static int lowFps(Iterable<long[]> recent, long periodNs) {
        if (periodNs <= 0) {
            return -1;
        }
        final long[] sum = new long[BUCKETS];
        long total = 0;
        for (long[] diff : recent) {
            for (int i = 0; i < BUCKETS; i++) {
                sum[i] += diff[i];
                total += diff[i];
            }
        }
        if (total == 0) {
            return -1;
        }
        // From the slow end: the first bucket that holds the slowest 1 %
        final double limit = total * 0.01;
        long slow = 0;
        int bucket = 0;
        for (int i = BUCKETS - 1; i >= 0; i--) {
            slow += sum[i];
            if (slow >= limit && sum[i] > 0) {
                bucket = i;
                break;
            }
        }
        return (int) Math.round(1e9 / (BUCKET_PERIODS[bucket] * periodNs));
    }
}

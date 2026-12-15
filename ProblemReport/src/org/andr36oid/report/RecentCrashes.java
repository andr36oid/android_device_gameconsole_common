package org.andr36oid.report;

import android.os.DropBoxManager;
import android.util.Log;

import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.NavigableMap;
import java.util.TreeMap;

final class RecentCrashes {
    private static final int KEEP = 12;
    private static final long WINDOW_MS = 7L * 24 * 3600_000;
    private static final String[] TAGS = {"system_server_crash", "system_server_watchdog",
            "system_server_anr", "system_server_native_crash", "data_app_crash",
            "system_app_crash", "data_app_native_crash", "system_app_native_crash",
            "data_app_anr", "system_app_anr", "SYSTEM_TOMBSTONE"};

    static final class Crash {
        final String tag;
        final long time;
        final String summary;

        Crash(String tag, long time, String summary) {
            this.tag = tag;
            this.time = time;
            this.summary = summary;
        }
    }

    private RecentCrashes() { }

    static List<Crash> list(DropBoxManager box) {
        final NavigableMap<Long, Crash> newest = new TreeMap<>();
        final long cutoff = System.currentTimeMillis() - WINDOW_MS;
        for (String tag : TAGS) {
            long after = newest.size() < KEEP ? cutoff : newest.firstKey();
            for (DropBoxManager.Entry entry; (entry = box.getNextEntry(tag, after)) != null; ) {
                try (DropBoxManager.Entry current = entry) {
                    if (current.getTimeMillis() <= after) break;
                    after = current.getTimeMillis();
                    final String header = current.getText(8192);
                    if (header != null) {
                        newest.put(after, new Crash(tag, after, CrashExcerpt.summary(header)));
                        if (newest.size() > KEEP) newest.pollFirstEntry();
                    }
                }
            }
        }
        return new ArrayList<>(newest.descendingMap().values());
    }

    static String excerpt(DropBoxManager box, Crash crash) {
        try (DropBoxManager.Entry entry = box.getNextEntry(crash.tag, crash.time - 1)) {
            if (entry == null || entry.getTimeMillis() != crash.time) return null;
            try (InputStream input = entry.getInputStream()) {
                return input == null ? null : CrashExcerpt.read(input);
            }
        } catch (IOException e) {
            Log.w("ProblemReport", "Could not read crash", e);
            return null;
        }
    }
}

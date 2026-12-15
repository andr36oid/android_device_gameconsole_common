package org.andr36oid.report;

import android.os.SystemProperties;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/**
 * Talks to the andr36oid-report init service (helper/andr36oid-report.sh), which does the
 * collecting as root. We hand over the note and start it; it writes one status line.
 */
final class Reporter {

    private static final String TAG = "ProblemReport";
    static final String SERVICE = "andr36oid-report";
    /** The start-up report (make-report.txt on BOOT); it takes the same lock. */
    static final String BOOT_SERVICE = "andr36oid-report-boot";
    private static final File DIR = new File("/data/misc/andr36oid-report");
    private static final File NOTE = new File(DIR, "note.txt");
    private static final File STATUS = new File(DIR, "status");
    private static final File BOOT_HISTORY = new File(DIR, "boot-history");
    static final File PSTORE = new File("/sys/fs/pstore");

    static final int IDLE = 0, RUNNING = 1, DONE = 2, FAILED = 3;

    /** The parsed status line. */
    static final class Status {
        int state = IDLE;
        int step, steps;
        /** Step name while running, the saved file when done, the error code when failed. */
        String text = "";
    }

    private Reporter() {
    }

    static boolean start(String note) {
        try {
            STATUS.delete();
            try (FileOutputStream out = new FileOutputStream(NOTE)) {
                out.write((note == null ? "" : note).getBytes(StandardCharsets.UTF_8));
            }
            SystemProperties.set("ctl.start", SERVICE);
            android.app.ActivityThread.currentApplication().getContentResolver().notifyChange(android.net.Uri.parse("content://org.andr36oid.report.launcher"), null);
            return true;
        } catch (IOException | RuntimeException e) {
            Log.w(TAG, "can't start the report", e);
            return false;
        }
    }

    /** A report is being made: from this page, or the start-up one. */
    static boolean serviceRunning() {
        return running(SERVICE) || bootReportRunning();
    }

    /** The start-up report runs (at every start it looks at BOOT for make-report.txt). */
    static boolean bootReportRunning() {
        return running(BOOT_SERVICE);
    }

    private static boolean running(String service) {
        final String state = SystemProperties.get("init.svc." + service, "");
        return "running".equals(state) || "restarting".equals(state);
    }

    static Status readStatus() {
        final Status s = new Status();
        final String line = readSmall(STATUS);
        if (line == null) return s;
        final String[] parts = line.trim().split(" ", 4);
        switch (parts[0]) {
            case "running":
                if (parts.length < 4) break;
                s.state = RUNNING;
                try {
                    s.step = Integer.parseInt(parts[1]);
                    s.steps = Integer.parseInt(parts[2]);
                } catch (NumberFormatException e) {
                    s.step = s.steps = 0;
                }
                s.text = parts[3];
                break;
            case "done":
                s.state = DONE;
                s.text = line.trim().substring("done".length()).trim();
                break;
            case "error":
                s.state = FAILED;
                s.text = parts.length > 1 ? parts[1] : "";
                break;
        }
        return s;
    }

    /** A kernel crash record (oops or panic) from the last start, if pstore kept one. */
    static File crashRecord() {
        final File[] files = PSTORE.listFiles();
        if (files == null) return null;
        for (File f : files) {
            if (!f.getName().startsWith("dmesg-ramoops")) continue;
            // Kernel Tweaks "Save the log at every restart": the log of a normal restart
            final String head = readSmall(f);
            if (head != null && (head.startsWith("Restart#") || head.startsWith("Halt#")
                    || head.startsWith("Poweroff#"))) {
                continue;
            }
            return f;
        }
        return null;
    }

    /** The last start's kernel log, kept across a restart. */
    static boolean hasPreviousLog() {
        final File[] files = PSTORE.listFiles();
        if (files == null) return false;
        for (File f : files) {
            if (f.getName().startsWith("console-ramoops")) return true;
        }
        return false;
    }

    static String[] bootBudget() {
        try (InputStream input = new FileInputStream(BOOT_HISTORY)) {
            final byte[] data = new byte[2048];
            final int size = input.read(data);
            if (size <= 0) return null;
            final String content = new String(data, 0, size, StandardCharsets.US_ASCII).trim();
            final String[] last = content.substring(content.lastIndexOf('\n') + 1).split(" ");
            if (last.length == 5 && ("android".equals(last[1]) || "linux".equals(last[1]))
                    && last[2].matches("[0-9]{1,10}") && last[3].matches("[0-9]{1,10}")) {
                return last;
            }
        } catch (IOException e) {
            return null;
        }
        return null;
    }

    private static String readSmall(File f) {
        try (InputStream in = new FileInputStream(f)) {
            final byte[] buf = new byte[1024];
            final int n = in.read(buf);
            return n > 0 ? new String(buf, 0, n, StandardCharsets.UTF_8) : null;
        } catch (IOException e) {
            return null;
        }
    }
}

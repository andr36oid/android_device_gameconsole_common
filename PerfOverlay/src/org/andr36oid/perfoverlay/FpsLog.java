package org.andr36oid.perfoverlay;

import java.util.Locale;

/**
 * The FPS log per game for testers (2026-12-13): while the overlay runs and "Log to a file" is on, one line per
 * update goes into a file per game and day. Plain Java, so the host test can run it.
 */
final class FpsLog {
    static final String HEADER =
            "time,fps,low_fps,dropped_fps,cpu_percent,cpu_mhz,gpu_percent,gpu_mhz,temp_c,battery_percent,watts";
    private static final int MAX_NAME = 100;

    private FpsLog() {
    }

    /** "2026-12-13 Super Mario 64 (n64).csv"; the app's package when no game is known. */
    static String fileName(String day, String game, String system, String pkg) {
        String name = game == null || game.trim().isEmpty() ? pkg
                : game.trim() + (system == null || system.isEmpty() ? "" : " (" + system + ")");
        name = name.replaceAll("[\\\\/:*?\"<>|\\x00-\\x1f]", "_");
        if (name.length() > MAX_NAME) name = name.substring(0, MAX_NAME);
        return day + " " + name + ".csv";
    }

    /** One line, or null when there was no frame rate to log. Unknown values stay empty. */
    static String line(String time, int fps, int low, int dropped, int cpuPercent, int cpuMhz, int gpuPercent,
            int gpuMhz, float tempC, int batteryPercent, float watts) {
        if (fps < 0) return null;
        return time + "," + fps + "," + n(low) + "," + n(dropped) + "," + n(cpuPercent) + "," + n(cpuMhz) + ","
                + n(gpuPercent) + "," + n(gpuMhz) + "," + f(tempC) + "," + n(batteryPercent) + "," + f(watts);
    }

    private static String n(int v) {
        return v < 0 ? "" : Integer.toString(v);
    }

    private static String f(float v) {
        return Float.isNaN(v) ? "" : String.format(Locale.ROOT, "%.1f", v);
    }
}

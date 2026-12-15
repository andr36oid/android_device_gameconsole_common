package org.andr36oid.report;

import android.app.ActivityManager;
import android.content.Context;
import android.graphics.Bitmap;
import android.os.BatteryManager;
import android.os.Build;
import android.os.SystemClock;

import org.andr36oid.remotecontrol.qr.Qr;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;

/**
 * The few lines that tell most about a problem, short enough for a QR code a phone can read:
 * which build on which console, how it is doing, and the last crash. Nothing personal.
 */
final class ShortReport {
    private ShortReport() { }

    static String text(Context context, String detail) {
        final ActivityManager.MemoryInfo memory = new ActivityManager.MemoryInfo();
        context.getSystemService(ActivityManager.class).getMemoryInfo(memory);
        final StringBuilder out = new StringBuilder("andr36oid ")
                .append(Build.VERSION.INCREMENTAL).append('\n')
                .append(file("/proc/device-tree/model")).append('\n')
                .append(System.getProperty("os.version", "").split("-")[0])
                .append(", RAM ").append(memory.availMem >> 20).append('/')
                .append(memory.totalMem >> 20).append(", up ")
                .append(SystemClock.elapsedRealtime() / 60_000).append(" min, bat ")
                .append(context.getSystemService(BatteryManager.class)
                        .getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY));
        if (Reporter.crashRecord() != null) {
            out.append("\nkernel crash kept");
        }
        return PocketReportText.compose(out.toString(), detail);
    }

    static String crashDetail(RecentCrashes.Crash crash) {
        return crash.tag + " " + Math.max(0,
                (System.currentTimeMillis() - crash.time) / 60_000) + " min ago\n" + crash.summary;
    }

    private static String file(String path) {
        try {
            return new String(Files.readAllBytes(Paths.get(path)), StandardCharsets.US_ASCII)
                    .trim();
        } catch (java.io.IOException | RuntimeException e) {
            return "?";
        }
    }

    /** The code in black on white with the quiet edge readers need, at most size pixels wide. */
    static Bitmap code(String text, int size) {
        final boolean[][] on = Qr.encode(text);
        final int edge = 4;
        final int count = on.length + 2 * edge;
        final int scale = Math.max(1, size / count);
        final Bitmap out = Bitmap.createBitmap(count * scale, count * scale,
                Bitmap.Config.RGB_565);
        out.eraseColor(0xffffffff);
        for (int y = 0; y < on.length * scale; y++) {
            for (int x = 0; x < on.length * scale; x++) {
                if (on[y / scale][x / scale]) {
                    out.setPixel(x + edge * scale, y + edge * scale, 0xff000000);
                }
            }
        }
        return out;
    }
}

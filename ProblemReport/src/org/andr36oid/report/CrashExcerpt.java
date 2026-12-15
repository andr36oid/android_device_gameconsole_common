package org.andr36oid.report;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Keep the crash header and the end, where DropBox appends logcat. */
final class CrashExcerpt {
    private static final int HEAD_BYTES = 8192;
    private static final int TAIL_BYTES = 8192;
    private static final Pattern PROCESS = Pattern.compile("(?m)^Process: (\\S+)");
    private static final Pattern NATIVE_PROCESS = Pattern.compile(">>> ([^\\s]+) <<<");
    private static final Pattern SUBJECT = Pattern.compile("(?m)^Subject: ([^\\r\\n]+)");
    private static final Pattern SIGNAL = Pattern.compile("(?m)^signal [^\\r\\n]+");
    private static final Pattern PRIVATE_PATH =
            Pattern.compile("(?:/data/|/mnt/|/storage/|/sdcard/)\\S+");

    private CrashExcerpt() { }

    static String read(InputStream input) throws IOException {
        final ByteArrayOutputStream head = new ByteArrayOutputStream(HEAD_BYTES);
        final byte[] tail = new byte[TAIL_BYTES];
        final byte[] buf = new byte[4096];
        long bytesAfterHead = 0;
        for (int n; (n = input.read(buf)) != -1; ) {
            final int headerBytes = Math.min(HEAD_BYTES - head.size(), n);
            head.write(buf, 0, headerBytes);
            for (int i = headerBytes; i < n; i++) {
                tail[(int) (bytesAfterHead % TAIL_BYTES)] = buf[i];
                bytesAfterHead++;
            }
        }
        final String excerpt;
        if (bytesAfterHead <= TAIL_BYTES) {
            // Join bytes before decoding in case the head ends inside a character.
            head.write(tail, 0, (int) bytesAfterHead);
            excerpt = head.toString(StandardCharsets.UTF_8.name());
        } else {
            final int split = (int) (bytesAfterHead % TAIL_BYTES);
            final ByteArrayOutputStream end = new ByteArrayOutputStream(TAIL_BYTES);
            end.write(tail, split, tail.length - split);
            end.write(tail, 0, split);
            excerpt = head.toString(StandardCharsets.UTF_8.name()) + "\n\n[…]\n\n"
                    + end.toString(StandardCharsets.UTF_8.name());
        }
        return redact(excerpt);
    }

    static String summary(String text) {
        String process = group(PROCESS, text, 1);
        if (process.isEmpty()) process = group(NATIVE_PROCESS, text, 1);
        String reason = group(SUBJECT, text, 1);
        if (reason.isEmpty()) reason = group(SIGNAL, text, 0);
        if (reason.isEmpty()) {
            final int body = text.indexOf("\n\n");
            if (body >= 0) reason = text.substring(body + 2).trim().split("\\R", 2)[0];
        }
        final String result = redact((process + " " + reason).trim());
        return result.substring(0, Math.min(120, result.length()));
    }

    private static String group(Pattern pattern, String text, int index) {
        final Matcher match = pattern.matcher(text);
        return match.find() ? match.group(index) : "";
    }

    private static String redact(String text) {
        return PRIVATE_PATH.matcher(text).replaceAll("<path>");
    }
}

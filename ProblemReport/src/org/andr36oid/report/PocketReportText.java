package org.andr36oid.report;

import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

final class PocketReportText {
    private static final int CAPACITY = 205;
    private static final Pattern TITLE_ID = Pattern.compile("(?i)\\b(?:0x)?([0-9a-f]{16})\\b");
    private static final Pattern PRIVATE_PATH =
            Pattern.compile("(?:/data/|/mnt/|/storage/|/sdcard/)\\S+");

    private PocketReportText() { }

    static String summary(String facts) {
        if (facts == null || facts.length() > 32768) return null;
        String[] lines = facts.trim().split("\\r?\\n");
        if (!lines[0].toLowerCase(Locale.ROOT).startsWith("pocket native")) return null;
        String id = "";
        String stage = "";
        String error = "";
        for (int i = 1; i < lines.length; i++) {
            String[] field = lines[i].split("[:=]", 2);
            if (field.length != 2) continue;
            String key = field[0].toLowerCase(Locale.ROOT).replaceAll("[^a-z]", "");
            switch (key) {
                case "titleid":
                    Matcher match = TITLE_ID.matcher(field[1]);
                    if (id.isEmpty() && match.find()) id = match.group(1).toUpperCase(Locale.ROOT);
                    break;
                case "stage":
                case "buildstage":
                    if (stage.isEmpty()) stage = clip(ascii(field[1]).trim(), 18);
                    break;
                case "error":
                case "errorline":
                    if (error.isEmpty()) {
                        error = clip(ascii(PRIVATE_PATH.matcher(field[1]).replaceAll("<path>"))
                                .trim(), 64);
                    }
                    break;
                default:
                    break;
            }
        }
        if (id.isEmpty() || stage.isEmpty() || error.isEmpty()) return null;
        return "Pocket " + id + " " + stage + "\n" + error;
    }

    static String compose(String system, String pocket) {
        String digest = ascii(system);
        if (pocket == null || pocket.isEmpty()) return clip(digest, CAPACITY);
        String detail = clip(ascii(pocket), CAPACITY / 2 + 5);
        return clip(digest, CAPACITY - detail.length() - 1).trim() + "\n" + detail;
    }

    private static String ascii(String text) {
        return text.replaceAll("[^\\n\\x20-\\x7e]", "");
    }

    private static String clip(String text, int length) {
        return text.substring(0, Math.min(length, text.length()));
    }
}

package org.andr36oid.storagecare;

import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Games that can't work because the file is not whole: a copy or download that stopped, or a
 * card that lost data. Only what the file itself proves, from a few KB of it. ISO files are
 * left out: trimmed ones look cut off and work.
 */
final class Broken {

    private Broken() {
    }

    /** A file of these kinds is never empty on purpose (a .scummvm file may be). */
    private static final Set<String> KINDS = new HashSet<>(Arrays.asList("zip", "7z", "chd", "cso",
            "cue", "iso", "pbp", "gba", "gb", "gbc", "nes", "sfc", "smc", "md", "n64", "z64", "v64",
            "nds", "pce", "sms", "gg"));
    private static final Set<String> NOT_GAMES = new HashSet<>(Arrays.asList("bios", "ports",
            "tools", "backups", "themes"));
    private static final Pattern TRACK = Pattern.compile(
            "^\\s*FILE\\s+(?:\"([^\"]+)\"|(\\S+))\\s", Pattern.MULTILINE | Pattern.CASE_INSENSITIVE);

    static boolean candidate(String topFolder, String name) {
        return !name.startsWith(".") && KINDS.contains(kind(name))
                && !NOT_GAMES.contains(topFolder.toLowerCase(Locale.ROOT));
    }

    private static String kind(String name) {
        return name.substring(name.lastIndexOf('.') + 1).toLowerCase(Locale.ROOT);
    }

    /** True only when it is certain. A file that can't be read is not judged. */
    static boolean is(File f) {
        try (RandomAccessFile in = new RandomAccessFile(f, "r")) {
            final long size = in.length();
            if (size == 0) return true;
            switch (kind(f.getName())) {
                case "zip": return !zipEnd(in, size);
                case "7z": {
                    // 32 bytes of header say where the list of files is: at the very end
                    if (size < 32) return true;
                    final ByteBuffer b = at(in, 0, 32).order(ByteOrder.LITTLE_ENDIAN);
                    return b.getInt(0) != 0xAFBC7A37
                            || past(b.getLong(12), b.getLong(20), size - 32);
                }
                case "chd": {
                    if (size < 124) return true;
                    final ByteBuffer b = at(in, 0, 64);
                    if (b.getLong(0) != 0x4D436F6D70724844L) return true; // "MComprHD"
                    // version 5: the map is written last
                    return b.getInt(12) == 5 && past(b.getLong(40), 1, size);
                }
                case "cso": {
                    if (size < 32) return true;
                    final ByteBuffer b = at(in, 0, 24).order(ByteOrder.LITTLE_ENDIAN);
                    if (b.getInt(0) != 0x4F534943) return true; // "CISO"
                    final long block = b.getInt(16) & 0xffffffffL;
                    if (block == 0) return true;
                    final long last = 24 + (b.getLong(8) + block - 1) / block * 4;
                    if (past(last, 4, size)) return true;
                    final long end = at(in, last, 4).order(ByteOrder.LITTLE_ENDIAN).getInt(0)
                            & 0x7fffffffL;
                    return end << b.get(21) > size;
                }
                case "cue": return size < 64 * 1024 && trackMissing(f, at(in, 0, (int) size));
                default: return false;
            }
        } catch (IOException | RuntimeException e) {
            return false;
        }
    }

    private static boolean past(long from, long length, long size) {
        return from < 0 || length < 0 || from > size || length > size - from;
    }

    private static ByteBuffer at(RandomAccessFile in, long where, int n) throws IOException {
        final byte[] b = new byte[n];
        in.seek(where);
        in.readFully(b);
        return ByteBuffer.wrap(b);
    }

    /** The end record of a zip, with up to 64 KB of comment behind it. */
    private static boolean zipEnd(RandomAccessFile in, long size) throws IOException {
        for (int n : new int[] {22, 22 + 65535}) {
            final int have = (int) Math.min(n, size);
            final ByteBuffer b = at(in, size - have, have);
            for (int i = have - 22; i >= 0; i--) {
                if (b.getInt(i) == 0x504B0506) return true;
            }
        }
        return false;
    }

    private static boolean trackMissing(File cue, ByteBuffer text) {
        // Names with other letters may be in any encoding: those are not judged
        final Matcher m = TRACK.matcher(new String(text.array(), StandardCharsets.ISO_8859_1));
        while (m.find()) {
            final String name = m.group(1) != null ? m.group(1) : m.group(2);
            if (name.chars().allMatch(c -> c < 128) && name.indexOf('\\') < 0
                    && !new File(cue.getParentFile(), name).exists()) {
                return true;
            }
        }
        return false;
    }
}

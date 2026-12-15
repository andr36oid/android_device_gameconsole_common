package org.andr36oid.netfolder;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Locale;

/** The login of the console's own network drive, in the form Samba reads. */
final class Drive {

    private Drive() {
    }

    static String newPassword() {
        // No letters that look like a digit or like each other
        final String letters = "abcdefghjkmnpqrstuvwxyz23456789";
        final SecureRandom random = new SecureRandom();
        final StringBuilder out = new StringBuilder();
        for (int i = 0; i < 10; i++) out.append(letters.charAt(random.nextInt(letters.length())));
        return out.toString();
    }

    static String passwdLine(String password) {
        return String.format(Locale.ROOT, "root:0:%s:%s:[U          ]:LCT-%08X:\n",
                "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX", ntHash(password), 1);
    }

    /** MD4 of the password in UTF-16, which SMB logins are made from. Android has no MD4. */
    static String ntHash(String password) {
        final byte[] text = password.getBytes(StandardCharsets.UTF_16LE);
        final ByteBuffer in = ByteBuffer.allocate((text.length + 8) / 64 * 64 + 64)
                .order(ByteOrder.LITTLE_ENDIAN);
        in.put(text).put((byte) 0x80).putLong(in.capacity() - 8, text.length * 8L);
        final int[] h = {0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476};
        final int[][] order = {{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15},
                {0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15},
                {0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15}};
        final int[][] turn = {{3, 7, 11, 19}, {3, 5, 9, 13}, {3, 9, 11, 15}};
        final int[] plus = {0, 0x5a827999, 0x6ed9eba1};
        for (int block = 0; block < in.capacity(); block += 64) {
            int a = h[0], b = h[1], c = h[2], d = h[3];
            for (int i = 0; i < 48; i++) {
                final int r = i / 16;
                final int f = r == 0 ? (b & c) | (~b & d)
                        : r == 1 ? (b & c) | (b & d) | (c & d) : b ^ c ^ d;
                final int t = Integer.rotateLeft(a + f + in.getInt(block + order[r][i % 16] * 4)
                        + plus[r], turn[r][i % 4]);
                a = d;
                d = c;
                c = b;
                b = t;
            }
            h[0] += a;
            h[1] += b;
            h[2] += c;
            h[3] += d;
        }
        final ByteBuffer out = ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN);
        for (int x : h) out.putInt(x);
        final StringBuilder hex = new StringBuilder();
        for (byte x : out.array()) hex.append(String.format(Locale.ROOT, "%02X", x & 0xff));
        return hex.toString();
    }
}

package org.andr36oid.subsystemsetup;

import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/** Immutable catalog data; independent of the screen layout and Android services. */
final class ContainerCatalog {
    static final class Entry {
        final String id, sourceName, location, system, version, kind, place, state;
        final String displayName, sourcePath, generation, transport;
        final long originalBytes, optimizedBytes, privateBytes, revision;
        final String origin;
        final int memoryMb, cpuPercent;
        final boolean usable, ready, isDefault, startAtBoot, hasPortMaster, shareRetroArch;

        private Entry(String[] fields) throws CharacterCodingException {
            id = fields[0];
            sourceName = fields[1];
            location = fields[2];
            originalBytes = bytes(fields[3]);
            optimizedBytes = bytes(fields[4]);
            ready = flag(fields[5]);
            usable = fields.length <= 24 || flag(fields[24]);
            if (fields.length == 6) {
                system = inferSystem(sourceName);
                version = "";
                kind = "openwrt".equals(system) ? "background" : "fullscreen";
                place = "LINUX".equals(location) || "DARKOS".equals(location) ? "partition"
                        : location.startsWith("/mnt/media_rw/") || location.startsWith("/storage/") ? "games" : "internal";
                state = "stopped";
                isDefault = false;
                displayName = automaticName(system, version, sourceName);
                privateBytes = 0;revision=0;origin="own";
                startAtBoot = false;
                hasPortMaster = false;
                shareRetroArch = false;
                memoryMb = 256;
                cpuPercent = 50;
                sourcePath = "";
                generation = "";
                transport = "partition".equals(place) ? "partition" : "file";
                return;
            }
            system = validSystem(fields[6]) ? fields[6] : "other";
            revision=fields.length>21&&fields[21].matches("[0-9]+")?bytes(fields[21]):0;
            origin=fields.length>22&&"release".equals(fields[22])?"release":"own";
            version = fields[7];
            if (!version.matches("[a-zA-Z0-9._+\\-]{0,64}")) throw new IllegalArgumentException("version");
            kind = oneOf(fields[8], "fullscreen", "background");
            place = oneOf(fields[9], "partition", "games", "internal");
            state = oneOf(fields[10], "stopped", "starting", "running", "stopping", "updating", "error");
            isDefault = flag(fields[11]);
            String custom = decodeHex(fields[12], 256);
            validateName(custom);
            displayName = custom.isEmpty() ? automaticName(system, version, sourceName) : custom;
            privateBytes = bytes(fields[13]);
            startAtBoot = flag(fields[14]);
            hasPortMaster = fields.length > 20 && flag(fields[20]);
            shareRetroArch = fields.length > 23 && flag(fields[23]);
            long memory = bytes(fields[15]);
            if (memory > Integer.MAX_VALUE) throw new IllegalArgumentException("memory limit");
            memoryMb = (int) memory;
            if (memoryMb != 64 && memoryMb != 128 && memoryMb != 256 && memoryMb != 384 && memoryMb != 512)
                throw new IllegalArgumentException("memory limit");
            long cpu = bytes(fields[16]);
            if (cpu > Integer.MAX_VALUE) throw new IllegalArgumentException("CPU limit");
            cpuPercent = (int) cpu;
            if (cpuPercent != 10 && cpuPercent != 25 && cpuPercent != 50 && cpuPercent != 100 && cpuPercent != 200)
                throw new IllegalArgumentException("CPU limit");
            sourcePath = decodeHex(fields[17], 4096);
            if (!sourcePath.startsWith("/") || containsControl(sourcePath)) throw new IllegalArgumentException("source path");
            generation = fields[18];
            if (!generation.matches("[0-9a-f]{64}")) throw new IllegalArgumentException("generation");
            transport = oneOf(fields[19], "file", "partition");
        }

        long systemBytes() { return optimizedBytes > 0 ? optimizedBytes : originalBytes; }
        boolean running() { return "running".equals(state) || "starting".equals(state) || "stopping".equals(state); }
    }

    static Entry parse(String line) {
        if (line == null || line.startsWith("#") || line.length() > 16384) return null;
        String[] fields = line.split("\t", -1);
        if ((fields.length != 6 && fields.length < 20) || !fields[0].matches("[0-9a-f]{64}")
                || fields[1].isEmpty() || containsControl(fields[1]) || containsControl(fields[2])) return null;
        try {
            return new Entry(fields);
        } catch (IllegalArgumentException | CharacterCodingException error) {
            return null;
        }
    }

    static List<Entry> parseLines(String text) {
        List<Entry> result = new ArrayList<>();
        if (text != null) for (String line : text.split("\n")) {
            Entry entry = parse(line);
            if (entry != null) result.add(entry);
        }
        return result;
    }

    static String encodeName(String name) {
        if (name == null) name = "";
        name = name.trim();
        validateName(name);
        byte[] bytes = name.getBytes(StandardCharsets.UTF_8);
        if (bytes.length > 256) throw new IllegalArgumentException("name length");
        StringBuilder result = new StringBuilder(bytes.length * 2);
        char[] digits = "0123456789abcdef".toCharArray();
        for (byte value : bytes) {
            result.append(digits[(value & 255) >>> 4]).append(digits[value & 15]);
        }
        return result.toString();
    }

    private static void validateName(String name) {
        if (name.length() > 128 || containsControl(name)) throw new IllegalArgumentException("name");
    }

    private static boolean containsControl(String value) {
        for (int i = 0; i < value.length(); i++) if (Character.isISOControl(value.charAt(i))) return true;
        return false;
    }

    private static String decodeHex(String text, int maximumBytes) throws CharacterCodingException {
        if ((text.length() & 1) != 0 || text.length() > maximumBytes * 2 || !text.matches("[0-9a-f]*"))
            throw new IllegalArgumentException("hex text");
        byte[] bytes = new byte[text.length() / 2];
        for (int i = 0; i < bytes.length; i++) bytes[i] = (byte) Integer.parseInt(text.substring(i * 2, i * 2 + 2), 16);
        return StandardCharsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString();
    }

    private static boolean flag(String value) {
        if ("1".equals(value)) return true;
        if ("0".equals(value)) return false;
        throw new IllegalArgumentException("flag");
    }

    private static long bytes(String value) {
        if (!value.matches("[0-9]+")) throw new IllegalArgumentException("byte count");
        return Long.parseLong(value);
    }

    private static String oneOf(String value, String... allowed) {
        for (String option : allowed) if (option.equals(value)) return value;
        throw new IllegalArgumentException("catalog field");
    }

    private static boolean validSystem(String value) {
        return "darkos".equals(value) || "darkosre".equals(value) || "darkosen".equals(value) || "davos".equals(value)
                || "arkos".equals(value) || "arkos4clone".equals(value) || "darkos4clone".equals(value)
                || "mustardos".equals(value)
                || "openwrt".equals(value) || "debian".equals(value) || "other".equals(value);
    }

    private static String inferSystem(String name) {
        String lower = name.toLowerCase(Locale.ROOT);
        if (lower.contains("davos")) return "davos";
        if (lower.contains("darkosen")) return "darkosen";
        if (lower.contains("darkosre")) return "darkosre";
        if (lower.contains("mustardos")) return "mustardos";
        // "darkos4clone" also contains "arkos4clone" and "darkos": test it first.
        if (lower.contains("darkos4clone")) return "darkos4clone";
        if (lower.contains("arkos4clone")) return "arkos4clone";
        if (lower.contains("darkos")) return "darkos";
        if (lower.contains("arkos")) return "arkos";
        if (lower.contains("openwrt")) return "openwrt";
        if (lower.startsWith("debian")) return "debian";
        return "other";
    }

    private static String automaticName(String system, String version, String file) {
        String name;
        switch (system) {
            case "darkos": name = "dArkOS"; break;
            case "darkosre": name = "dArkOSRE"; break;
            case "davos": name = "DavOS"; break;
            case "darkosen": name = "dArkOSen"; break;
            case "arkos": name = "ArkOS"; break;
            case "arkos4clone": name = "ArkOS4Clone"; break;
            case "darkos4clone": name = "dArkOS4Clone"; break;
            case "mustardos": name = "MustardOS"; break;
            case "openwrt": name = "OpenWrt"; break;
            case "debian": name = "Debian"; break;
            default: return file;
        }
        return version.isEmpty() ? name : name + " " + version;
    }
}

package org.andr36oid.gamecomfort;

/** How a game that can't be loaded is named, from the file and the emulator RetroArch was started with. */
final class GameText {

    private static final int LONGEST = 60;

    private GameText() {}

    /** The file's name without folder and ending, null when there is none. */
    static String name(String file) {
        if (file == null) return null;
        String name = file.substring(Math.max(file.lastIndexOf('/'), file.lastIndexOf('#')) + 1)
                .replaceAll("[\\p{Cntrl}\\u200E\\u200F\\u202A-\\u202E\\u2066-\\u2069]", " ").trim();
        final int ending = name.lastIndexOf('.');
        if (ending > 0) name = name.substring(0, ending).trim();
        if (name.isEmpty()) return null;
        return name.length() <= LONGEST ? name : name.substring(0, LONGEST - 3) + "...";
    }

    /** The set an arcade emulator needs, null for every other one. */
    static String set(String core) {
        if (core == null) return null;
        if (core.contains("mame2003_plus")) return "MAME 2003-Plus";
        if (core.contains("mame2003")) return "MAME 2003";
        if (core.contains("fbneo")) return "FinalBurn Neo";
        return null;
    }
}

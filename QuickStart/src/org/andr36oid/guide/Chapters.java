package org.andr36oid.guide;

import android.content.ComponentName;
import android.content.Context;
import android.content.pm.PackageManager;
import android.os.SystemProperties;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * What the guide says. Parts that depend on optional features only show when the build has
 * them, so the guide never tells about a shortcut that isn't there.
 */
final class Chapters {

    /** A paragraph, a row of buttons with what they do, or a picture. */
    static final class Item {
        // Buttons pressed together; each entry may hold alternatives split by " / ".
        final List<String> keys;
        final CharSequence text;
        // A question or problem that the paragraphs below it answer
        final boolean heading;
        // A picture shown under the text before it (0 = none), e.g. a QR code
        final int image;
        // The drawing of the console instead of text
        final boolean drawing;

        Item(List<String> keys, CharSequence text) {
            this(keys, text, false);
        }

        Item(List<String> keys, CharSequence text, boolean heading) {
            this(keys, text, heading, 0);
        }

        Item(List<String> keys, CharSequence text, boolean heading, int image) {
            this.keys = keys;
            this.text = text;
            this.heading = heading;
            this.image = image;
            this.drawing = false;
        }

        private Item() {
            this.keys = new ArrayList<>();
            this.text = "";
            this.heading = false;
            this.image = 0;
            this.drawing = true;
        }

        /** The drawing of the console, in the button chapters. */
        static Item drawing() {
            return new Item();
        }

        boolean isParagraph() {
            return keys.isEmpty();
        }
    }

    static final class Chapter {
        final CharSequence title;
        final List<Item> items = new ArrayList<>();

        Chapter(CharSequence title) {
            this.title = title;
        }
    }

    private final Context mContext;

    private Chapters(Context context) {
        mContext = context;
    }

    /**
     * Whether the guide points to the Telegram community and mentions the Discord server. Not in Chinese, in any script
     * or region (owner 2026-12-02); everyone still gets the free-software note.
     */
    static boolean communityLinks(String language) {
        return !"zh".equals(language);
    }

    static List<Chapter> build(Context context) {
        return new Chapters(context).build();
    }

    private List<Chapter> build() {
        final boolean fnShortcuts = SystemProperties.getBoolean("ro.andr36oid.fn_hotkeys", false);
        final boolean romFolders = SystemProperties.getBoolean("ro.andr36oid.rom_folders", false);
        final boolean powerMenuStats =
                SystemProperties.getBoolean("ro.andr36oid.power_menu_stats", false);
        final boolean profiles = hasComponent(new ComponentName("org.andr36oid.cpuoverclock",
                "org.andr36oid.cpuoverclock.ProfileTileService"));
        final boolean usbMode = hasPackage("org.andr36oid.usbmode");
        final boolean batteryDetails = hasPackage("org.andr36oid.batterydetails");
        final boolean magisk = hasPackage("com.topjohnwu.magisk");
        final boolean wifiTransfer = hasPackage("org.andr36oid.wifitransfer");
        final boolean biosCheck = hasPackage("org.andr36oid.bioscheck");
        final boolean touchControls = hasPackage("org.andr36oid.touchmapper");
        final String dpad = s(R.string.key_dpad);
        final String power = s(R.string.key_power);
        final String volume = s(R.string.key_volume);
        final List<Chapter> chapters = new ArrayList<>();

        Chapter c = chapter(R.string.welcome_title, chapters);
        para(c, R.string.welcome_intro);
        row(c, R.string.welcome_choose, dpad);
        row(c, R.string.welcome_read, "A");
        row(c, R.string.welcome_page, "L1 / R1");
        row(c, R.string.welcome_tutorial, "X");
        row(c, R.string.welcome_close, "B");
        para(c, R.string.welcome_again);
        row(c, R.string.welcome_settings_search, "Y");

        // The buttons, the FN shortcuts, the emulator hotkeys and mouse mode, with a drawing of
        // the console: res/raw/controls.txt, checked against the build
        chapters.addAll(Controls.build(mContext));

        c = chapter(R.string.games_title, chapters);
        para(c, R.string.games_where);
        para(c, R.string.games_folders);
        if (romFolders) {
            para(c, R.string.games_folders_ready);
        }
        if (wifiTransfer) {
            para(c, R.string.games_wifi_transfer);
        }
        para(c, R.string.games_library_ready);

        c = chapter(R.string.emulators_title, chapters);
        para(c, R.string.emulators_included);
        para(c, R.string.emulators_psp);
        para(c, R.string.emulators_cheats);
        para(c, R.string.emulators_updates);

        if (hasPackage("org.andr36oid.controllers")) {
            c = chapter(R.string.pads_title, chapters);
            para(c, R.string.pads_connect);
            para(c, R.string.pads_players);
            para(c, R.string.pads_alone);
            para(c, R.string.pads_menu);
        }

        c = chapter(R.string.speed_title, chapters);
        if (profiles) {
            para(c, R.string.speed_profiles);
            para(c, R.string.speed_overclock);
            para(c, R.string.speed_close_apps);
        } else {
            para(c, R.string.speed_overclock_alone);
        }
        if (powerMenuStats) {
            para(c, R.string.speed_stats);
        }
        if (hasPackage("org.andr36oid.perfoverlay")) {
            para(c, R.string.speed_overlay_stor);
        }
        para(c, R.string.speed_screen);

        c = chapter(R.string.heatsink_title, chapters);
        para(c, R.string.heatsink_intro);
        para(c, R.string.heatsink_needs);

        if (touchControls) {
            c = chapter(R.string.touch_title, chapters);
            para(c, R.string.touch_intro);
            if (fnShortcuts) {
                row(c, R.string.touch_open, "FN", "L1");
            }
            para(c, R.string.touch_settings);
            row(c, R.string.touch_move, s(R.string.key_left_stick) + " / " + dpad);
            row(c, R.string.touch_add, "A");
            row(c, R.string.touch_size, "L1 / R1");
            row(c, R.string.touch_save, "Start");
            para(c, R.string.touch_kinds);
            para(c, R.string.touch_other_buttons);
        }

        // Two consoles, one game, no router: a hotspot on one and RetroArch netplay
        if (hasPackage("com.retroarch")) {
            c = chapter(R.string.netplay_title, chapters);
            para(c, R.string.netplay_intro);
            heading(c, R.string.netplay_hotspot_q);
            para(c, R.string.netplay_hotspot_a);
            para(c, R.string.netplay_hotspot_fail);
            heading(c, R.string.netplay_game_q);
            para(c, R.string.netplay_game_a);
            heading(c, R.string.netplay_host_q);
            row(c, R.string.netplay_menu, "Select", "X");
            para(c, R.string.netplay_host_a);
            heading(c, R.string.netplay_join_q);
            para(c, R.string.netplay_join_a);
            para(c, R.string.netplay_join_ip);
            heading(c, R.string.netplay_games_q);
            para(c, R.string.netplay_games_a);
            para(c, R.string.netplay_tips);
        }

        c = chapter(R.string.internet_title, chapters);
        para(c, R.string.internet_wifi);
        para(c, R.string.internet_browser);

        // Help: problems and how to get out of them. Written for someone who may only have a
        // PC and the SD card at hand, so every fix says where on the card to look.
        c = chapter(R.string.trouble_title, chapters);
        para(c, R.string.trouble_intro);
        heading(c, R.string.trouble_first_boot_q);
        para(c, R.string.trouble_first_boot_a);
        heading(c, R.string.trouble_panel_q);
        para(c, R.string.trouble_panel_a);
        heading(c, R.string.trouble_stuck_q);
        para(c, R.string.trouble_stuck_a);
        heading(c, R.string.trouble_frozen_q);
        para(c, R.string.trouble_frozen_a);
        if (biosCheck) {
            heading(c, R.string.trouble_bios_q);
            para(c, R.string.trouble_bios_a);
        }
        heading(c, R.string.trouble_buttons_q);
        para(c, R.string.mapping_reset);
        if (hasPackage("org.andr36oid.stickcalibration")) {
            heading(c, R.string.trouble_sticks_q);
            para(c, R.string.trouble_sticks_a);
            para(c, R.string.trouble_sticks_more);
        }
        heading(c, R.string.trouble_recovery_q);
        row(c, R.string.trouble_recovery_a, "FN", power);
        para(c, R.string.trouble_recovery_more);
        heading(c, R.string.trouble_clock_q);
        para(c, R.string.trouble_clock_a);

        // A console that no longer starts: safe mode (Vol- held) and Magisk's own safe mode.
        c = chapter(R.string.rescue_title, chapters);
        para(c, R.string.rescue_intro);
        heading(c, R.string.rescue_safe_q);
        row(c, R.string.rescue_safe_row, volume + "−", power);
        para(c, R.string.rescue_safe_a);
        if (magisk) {
            heading(c, R.string.rescue_magisk_q);
            para(c, R.string.rescue_magisk_a);
        }

        c = chapter(R.string.community_title, chapters);
        para(c, R.string.community_free);
        if (communityLinks(mContext.getResources().getConfiguration().getLocales().get(0).getLanguage())) {
            para(c, R.string.community_text);
            image(c, R.drawable.community_qr, R.string.community_qr_description);
            para(c, R.string.community_disclaimer);
        }

        c = chapter(R.string.usb_title, chapters);
        para(c, R.string.usb_card);
        if (usbMode) {
            heading(c, R.string.usb_mode_q);
            para(c, R.string.usb_mode_a);
            para(c, R.string.usb_mode_wifi);
            para(c, R.string.usb_mode_charging);
            para(c, R.string.usb_adb);
        } else {
            para(c, R.string.usb_host_only);
        }
        heading(c, R.string.usb_dongles_q);
        para(c, R.string.usb_dongles_a);
        para(c, R.string.usb_dongles_trouble);

        c = chapter(R.string.card_title, chapters);
        para(c, R.string.card_layout);
        heading(c, R.string.card_noroms_q);
        para(c, R.string.card_noroms_a);
        heading(c, R.string.card_backup_q);
        para(c, R.string.card_backup_a);
        if (hasPackage("com.github.catfriend1.syncthingfork")) {
            heading(c, R.string.card_sync_q);
            para(c, R.string.card_sync_a);
            para(c, R.string.card_sync_pair);
        }

        c = chapter(R.string.battery_title, chapters);
        heading(c, R.string.battery_percent_q);
        para(c, R.string.battery_percent_a);
        if (batteryDetails) {
            para(c, R.string.battery_details);
        }
        heading(c, R.string.battery_sleep_q);
        para(c, R.string.battery_sleep_a);
        heading(c, R.string.battery_storage_q);
        para(c, R.string.battery_storage_a);

        c = chapter(R.string.clone_title, chapters);
        para(c, R.string.clone_intro);
        heading(c, R.string.clone_which_q);
        para(c, R.string.clone_which_a);
        para(c, R.string.clone_soy);
        heading(c, R.string.clone_copy_q);
        para(c, R.string.clone_copy_a);
        heading(c, R.string.clone_black_q);
        para(c, R.string.clone_black_a);
        para(c, R.string.clone_emmc);

        if (magisk) {
            c = chapter(R.string.magisk_title, chapters);
            para(c, R.string.magisk_intro);
            heading(c, R.string.magisk_setup_q);
            para(c, R.string.magisk_setup_a);
            para(c, R.string.magisk_use);
            para(c, R.string.magisk_modules);
            heading(c, R.string.magisk_broken_q);
            para(c, R.string.magisk_broken_a);
        }

        return chapters;
    }

    private boolean hasComponent(ComponentName component) {
        try {
            mContext.getPackageManager().getServiceInfo(component,
                    PackageManager.MATCH_DISABLED_COMPONENTS);
            return true;
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        }
    }

    private boolean hasPackage(String packageName) {
        try {
            mContext.getPackageManager().getPackageInfo(packageName, 0);
            return true;
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        }
    }

    private String s(int res) {
        return mContext.getString(res);
    }

    private Chapter chapter(int title, List<Chapter> chapters) {
        final Chapter chapter = new Chapter(mContext.getText(title));
        chapters.add(chapter);
        return chapter;
    }

    private void para(Chapter chapter, int text) {
        chapter.items.add(new Item(new ArrayList<>(), mContext.getText(text)));
    }

    private void heading(Chapter chapter, int text) {
        chapter.items.add(new Item(new ArrayList<>(), mContext.getText(text), true));
    }

    private void image(Chapter chapter, int drawable, int description) {
        chapter.items.add(new Item(new ArrayList<>(), mContext.getText(description), false,
                drawable));
    }

    private void row(Chapter chapter, int text, String... keys) {
        chapter.items.add(new Item(Arrays.asList(keys), mContext.getText(text)));
    }
}

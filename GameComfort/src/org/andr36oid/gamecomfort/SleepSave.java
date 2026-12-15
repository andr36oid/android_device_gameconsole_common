package org.andr36oid.gamecomfort;

import android.app.ActivityManager;
import android.content.ComponentName;
import android.content.Context;
import android.hardware.input.InputManager;
import android.os.SystemClock;
import android.util.Log;
import android.view.InputDevice;
import android.view.KeyEvent;

import org.andr36oid.gamecomfort.resume.FileAccess;
import org.andr36oid.gamecomfort.resume.RetroArch;

import java.util.List;
import java.util.Map;

/**
 * Save on sleep and at 5 % battery (owner pick 2026-12-13): with a RetroArch game in front, presses the game's
 * save state buttons on the built-in pad. Before sleep the power key waits for it (PhoneWindowManager asks
 * through LauncherControlsProvider), as RetroArch stops reading buttons once the screen is off.
 */
final class SleepSave {
    private static final String TAG = "GameComfort";
    /** How long RetroArch gets to write the state before the console sleeps. */
    static final long WRITE_MS = 600;
    /** The hotkey button is held this long before the save button, past RetroArch's hotkey delay. */
    private static final long HOLD_MS = 150;
    private static final int PAD_VENDOR = 0x484b, PAD_PRODUCT = 0x1100;

    private SleepSave() {
    }

    /** For the power key: the time to wait before sleeping, 0 when nothing was saved. */
    static long beforeSleep(Context context) {
        return save(context, "sleep") ? WRITE_MS : 0;
    }

    /** Presses the save buttons when a RetroArch game is in front. True when it did. */
    static boolean save(Context context, String why) {
        final List<ActivityManager.RunningTaskInfo> tasks =
                context.getSystemService(ActivityManager.class).getRunningTasks(1);
        if (tasks.isEmpty()) return false;
        final ComponentName top = tasks.get(0).topActivity;
        if (top == null || !RetroArch.PACKAGE.equals(top.getPackageName())
                || !RetroArch.GAME_ACTIVITY.equals(top.getClassName())) return false;
        final String cfg = config();
        final InputManager input = context.getSystemService(InputManager.class);
        final int keyboard = SleepSaveRules.keyboardSaveKey(cfg);
        if (keyboard > 0) {
            // RetroArch's keyboard save key, as the shell's "input keyevent" sends it: injected pad presses never
            // reach its hotkeys (R36XX, 2026-12-13), this does
            final long downTime = SystemClock.uptimeMillis();
            injectKeyboard(input, keyboard, KeyEvent.ACTION_DOWN, downTime);
            SystemClock.sleep(HOLD_MS);
            injectKeyboard(input, keyboard, KeyEvent.ACTION_UP, downTime);
            Log.i(TAG, "Save before " + why + ": RetroArch save key pressed");
            return true;
        }
        final int[] keys = SleepSaveRules.saveKeys(cfg);
        final int pad = pad(input);
        if (keys == null || pad < 0) {
            Log.i(TAG, "Save before " + why + ": no save button or no pad");
            return false;
        }
        final long downTime = SystemClock.uptimeMillis();
        for (int i = 0; i < keys.length; i++) {
            inject(input, pad, keys[i], KeyEvent.ACTION_DOWN, downTime);
            SystemClock.sleep(HOLD_MS);
        }
        for (int i = keys.length - 1; i >= 0; i--) inject(input, pad, keys[i], KeyEvent.ACTION_UP, downTime);
        Log.i(TAG, "Save before " + why + ": RetroArch save state requested");
        return true;
    }

    private static void injectKeyboard(InputManager input, int code, int action, long downTime) {
        final KeyEvent event = new KeyEvent(downTime, SystemClock.uptimeMillis(), action, code, 0, 0,
                android.view.KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD);
        input.injectInputEvent(event, InputManager.INJECT_INPUT_EVENT_MODE_ASYNC);
    }

    private static void inject(InputManager input, int device, int code, int action, long downTime) {
        final KeyEvent event = new KeyEvent(downTime, SystemClock.uptimeMillis(), action, code, 0, 0, device, 0,
                0, InputDevice.SOURCE_GAMEPAD);
        input.injectInputEvent(event, InputManager.INJECT_INPUT_EVENT_MODE_ASYNC);
    }

    /** The built-in pad (RetroArch's player 1 by default), else the first gamepad. */
    private static int pad(InputManager input) {
        int first = -1;
        for (int id : input.getInputDeviceIds()) {
            final InputDevice d = input.getInputDevice(id);
            if (d == null || d.isVirtual() || (d.getSources() & InputDevice.SOURCE_GAMEPAD) != InputDevice.SOURCE_GAMEPAD) continue;
            if (d.getVendorId() == PAD_VENDOR && d.getProductId() == PAD_PRODUCT) return id;
            if (first < 0) first = id;
        }
        return first;
    }

    private static String config() {
        final List<String> configs = RetroArch.configCandidates();
        final Map<String, FileAccess.Found> files = new Broker().read(configs);
        for (String c : configs) {
            final FileAccess.Found f = files.get(c);
            if (f != null) return f.text;
        }
        return null;
    }
}

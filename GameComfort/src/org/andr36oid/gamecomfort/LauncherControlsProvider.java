package org.andr36oid.gamecomfort;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;
import android.os.Binder;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import org.andr36oid.gamecomfort.resume.Target;

/** Signature-only launcher surface; GameComfort remains the sole owner of game-mode policy. */
public final class LauncherControlsProvider extends ContentProvider {
    public boolean onCreate() { Comfort.update(getContext()); return true; }
    public Bundle call(String method,String arg,Bundle extras) {
        getContext().enforceCallingOrSelfPermission("android.permission.DEVICE_POWER","Console controls require a platform signature");
        if ("reset-player".equals(method)) {
            // one player's settings back to ours, saves kept (owner pick 2026-12-13); Yasaburo calls it off its
            // main thread
            if (!PlayerResetRules.valid(arg)) throw new IllegalArgumentException("Unknown player");
            final long identity = Binder.clearCallingIdentity();
            try {
                final Bundle result = new Bundle();
                result.putString("result", PlayerReset.run(getContext(), arg));
                return result;
            } finally {
                Binder.restoreCallingIdentity(identity);
            }
        }
        if ("battery-forecast".equals(method)) {
            return BatteryForecast.snapshot(getContext());
        }
        if ("save-before-sleep".equals(method)) {
            if (Binder.getCallingUid() != android.os.Process.SYSTEM_UID) {
                throw new SecurityException("Only system policy asks before sleep");
            }
            final long identity = Binder.clearCallingIdentity();
            try {
                final Bundle result = new Bundle();
                result.putLong("wait_ms", SleepSave.beforeSleep(getContext()));
                return result;
            } finally {
                Binder.restoreCallingIdentity(identity);
            }
        }
        if ("quick-switch-active".equals(method)) {
            if (Binder.getCallingUid() != android.os.Process.SYSTEM_UID) {
                throw new SecurityException("Only system policy can open Quick Switch");
            }
            final long identity = Binder.clearCallingIdentity();
            try {
                return QuickSwitch.active(getContext());
            } finally {
                Binder.restoreCallingIdentity(identity);
            }
        }
        if ("quick-switch-player".equals(method) || "quick-switch-save".equals(method)) {
            if (!QuickSwitch.LAUNCHER.equals(getCallingPackage())) {
                throw new SecurityException("Only Yasaburo can use the Quick Switch hook");
            }
            final long identity = Binder.clearCallingIdentity();
            try {
                final Bundle result = new Bundle();
                if ("quick-switch-player".equals(method)) {
                    if (extras != null) QuickSwitch.recordPlayer(arg, extras.getString("player_id"));
                } else {
                    result.putString("save_result", QuickSwitch.save(getContext(), arg));
                }
                return result;
            } finally {
                Binder.restoreCallingIdentity(identity);
            }
        }
        if ("close-idle-helpers".equals(method)) {
            long identity = Binder.clearCallingIdentity();
            try {
                Bundle result = new Bundle();
                result.putInt("closed", BackgroundApps.closeHelpers(getContext()));
                return result;
            } finally {
                Binder.restoreCallingIdentity(identity);
            }
        }
        if ("close-apps-for-port".equals(method)) {
            long identity = Binder.clearCallingIdentity();
            try {
                Bundle result = new Bundle();
                result.putInt("closed", BackgroundApps.close(
                        getContext(), "org.andr36oid.subsystemsetup"));
                return result;
            } finally {
                Binder.restoreCallingIdentity(identity);
            }
        }
        if("set".equals(method)&&"game_mode_level".equals(arg)) {
            // owner 2026-12-19: one Game mode with levels; the launcher's Everyday tile picks one
            String value=extras==null?null:extras.getString("value");
            if(value==null||!java.util.Arrays.asList(GameMode.LEVELS).contains(value))throw new IllegalArgumentException("Unsupported level");
            final long identity=Binder.clearCallingIdentity();
            try{if(!GameMode.setLevel(getContext(),value))throw new IllegalStateException("Game mode level was not saved");}
            finally{Binder.restoreCallingIdentity(identity);}
            getContext().getContentResolver().notifyChange(Uri.parse("content://org.andr36oid.gamecomfort.launcher"),null);
        } else if("set".equals(method)) {
            if(extras==null||!extras.containsKey("on")||!("game_mode".equals(arg)||"automatic".equals(arg)||"brightness_rules".equals(arg)))throw new IllegalArgumentException("Unsupported control");
            boolean on=extras.getBoolean("on");
            FutureTask<Void> change=new FutureTask<>(()->{
                if("game_mode".equals(arg))GameMode.setActive(getContext(),on,false);
                // the same two steps as the switch on the app brightness page
                else if("brightness_rules".equals(arg)){if(!Comfort.prefs(getContext()).edit().putBoolean(BrightnessRules.KEY_ENABLED,on).commit())throw new IllegalStateException("App brightness was not saved");Comfort.update(getContext());}
                else {
                    Comfort.prefs(getContext()).edit().putBoolean(GameMode.KEY_AUTOMATIC,on).apply();
                    if(!on&&GameMode.isOnByAutomatic(getContext()))GameMode.setActive(getContext(),false,true);
                    Comfort.update(getContext());GameMode.updateTile(getContext());
                }
                return null;
            });
            if(Looper.myLooper()==Looper.getMainLooper())change.run();else new Handler(Looper.getMainLooper()).post(change);
            // a change that has not started by the timeout is called off, so "failed" means it did not happen;
            // one that already started is waited for and counts as done
            try{try{change.get(3,TimeUnit.SECONDS);}catch(java.util.concurrent.TimeoutException late){if(change.cancel(false))throw late;change.get();}getContext().getContentResolver().notifyChange(Uri.parse("content://org.andr36oid.gamecomfort.launcher"),null);}catch(Exception e){throw new IllegalStateException("Game mode change did not complete",e);}
        } else if(!"snapshot".equals(method))return null;
        Bundle result=new Bundle();
        result.putBoolean("game_mode",GameMode.isActive(getContext()));
        result.putBoolean("automatic",GameMode.isAutomatic(getContext()));
        result.putBundle("game_mode_level",level());
        result.putBoolean("brightness_rules",BrightnessRules.enabled(getContext()));
        // tells the launcher that "set brightness_rules" exists; without it the tile opens the page as before
        result.putBoolean("brightness_rules_set",true);
        int rules=0;for(String key:Comfort.prefs(getContext()).getAll().keySet())if(key.startsWith(BrightnessRules.KEY_PREFIX))rules++;
        result.putInt("brightness_rule_count",rules);
        Target target=Continue.cached(getContext());result.putBoolean("can_continue",target!=null);
        if(target!=null){result.putString("continue_label",target.label);result.putString("continue_package",target.pkg);}
        result.putBoolean("game_open",Continue.wasGameOpen(getContext()));
        return result;
    }
    /** The level as a launcher choice (kind, values, labels as the launcher's options read them). */
    private Bundle level(){
        Bundle b=new Bundle();String level=GameMode.level(getContext());
        String[] labels=getContext().getResources().getStringArray(R.array.game_mode_level_entries);
        int at=java.util.Arrays.asList(GameMode.LEVELS).indexOf(level);
        b.putString("key","game_mode_level");b.putString("part","playing");b.putString("kind","choice");
        b.putString("label",getContext().getString(R.string.game_mode_title));
        b.putString("value",labels[Math.max(at,0)]);b.putString("selected",level);
        b.putStringArray("values",GameMode.LEVELS);b.putStringArray("labels",labels);
        b.putString("help",getContext().getResources().getStringArray(R.array.game_mode_level_summaries)[Math.max(at,0)]);
        b.putBoolean("on",GameMode.isActive(getContext()));
        return b;
    }
    public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
    public String getType(Uri u){return null;}
    public Uri insert(Uri u,ContentValues v){return null;}
    public int delete(Uri u,String s,String[] a){return 0;}
    public int update(Uri u,ContentValues v,String s,String[] a){return 0;}
}

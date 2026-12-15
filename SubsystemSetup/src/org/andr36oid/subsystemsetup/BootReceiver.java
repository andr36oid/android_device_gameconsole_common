package org.andr36oid.subsystemsetup;

import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.util.Log;
import java.io.File;
import java.nio.file.Files;
import java.nio.charset.StandardCharsets;

/** Shows the boot Settings entry after the broker finds a Linux image. */
public class BootReceiver extends BroadcastReceiver {

    @Override
    public void onReceive(Context context, Intent intent) {
        if (Intent.ACTION_SHUTDOWN.equals(intent.getAction())) {
            SubsystemBackend.set("sys.andr36oid.subsystem.prestage_block","shutdown");
            SubsystemBackend.requestPrestage(false);
            return;
        }
        if (!Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())
                && !Intent.ACTION_LOCKED_BOOT_COMPLETED.equals(intent.getAction())
                && !"org.andr36oid.subsystemsetup.UPDATE_SETTINGS".equals(intent.getAction())) return;
        if (Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())) {
            // A pending launch only makes sense within the boot that started it. The
            // setup activity persists launch_pending across process death so the boot
            // console survives a full handoff, but it must not survive a REBOOT: a
            // session that ended uncleanly (e.g. an external stop after a game) otherwise
            // leaves the setup screen stuck on "Waiting for the subsystem service" with
            // no live session. A completed boot means any carried-over pending is stale.
            final SharedPreferences prefs =
                    context.getSharedPreferences("subsystem_setup", Context.MODE_PRIVATE);
            if (prefs.getBoolean("launch_pending", false)) {
                prefs.edit().remove("launch_pending").remove("launch_elapsed")
                        .remove("launch_saw_running").apply();
            }
        }
        if (Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction()) ||
                ("org.andr36oid.subsystemsetup.UPDATE_SETTINGS".equals(intent.getAction()) &&
                 !"1".equals(SubsystemBackend.get("sys.andr36oid.subsystem.prestaged")))) {
            // Also cover a games card discovered after the first idle boot job.
            PrestageJob.schedule(context);
        }
        SubsystemSetupActivity.updateLauncher(context);
        showBootFallback(context);
        if (Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())) showStartFailure(context);
        refreshEntry(context);
    }

    static void refreshEntry(Context context) {
        final ComponentName entry = new ComponentName(context, SubsystemBootActivity.class);
        final String image = SubsystemBackend.get(SubsystemBackend.IMAGE);
        // Not looked yet, as early in every boot: off and on again made Android load the
        // permission controller each time
        if (image.isEmpty()) return;
        // The broker reports 0 after a scan finds no image.
        final int state = (!image.isEmpty() && !"0".equals(image)) || shownByUser(context, entry)
                ? PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                : PackageManager.COMPONENT_ENABLED_STATE_DISABLED;
        final PackageManager pm = context.getPackageManager();
        if (pm.getComponentEnabledSetting(entry) != state) {
            pm.setComponentEnabledSetting(entry, state, PackageManager.DONT_KILL_APP);
        }
    }

    private static boolean shownByUser(Context context, ComponentName entry) {
        try {
            final String saved = android.provider.Settings.Global.getString(
                    context.getContentResolver(), "andr36oid_shown_entries");
            if (saved == null) return false;
            for (String name : saved.split(",")) {
                if (entry.equals(ComponentName.unflattenFromString(name.trim()))) return true;
            }
            return false;
        } catch (RuntimeException e) {
            Log.w("ShownSettingsEntries", "Cannot read entry override", e);
            return true;
        }
    }

    /**
     * A start from the app that failed after Android handed the screen over: Android restarted, so the app could not
     * show what went wrong. Say it once, in a notification that opens the boot logs.
     */
    private static void showStartFailure(Context context) {
        SharedPreferences prefs=context.getSharedPreferences("subsystem_setup",Context.MODE_PRIVATE);
        long asked=prefs.getLong("failure_asked_at",0);
        if(asked<=0)return;
        java.util.List<StartHistory.Entry> history=StartHistory.read(StartHistory.DIRECTORY);
        if(history.isEmpty())return;
        StartHistory.Entry e=history.get(0);
        if(!"app".equals(e.trigger)||e.id.equals(prefs.getString("failure_notified",""))||
                LaunchResult.decide(asked,e.started,e.outcome,LaunchResult.RECORD_WAIT_MS)!=LaunchResult.Verdict.FAILED)return;
        NotificationManager manager=context.getSystemService(NotificationManager.class);
        if(manager==null)return;
        String label=prefs.getString("failure_label","");
        String title=label.isEmpty()?context.getString(R.string.sf_title):context.getString(R.string.sf_title_named,label);
        String hint=StartHistory.hint(context,e);
        String text=StartHistory.cause(context,e)+(hint.isEmpty()?"":"\n"+hint);
        manager.createNotificationChannel(new NotificationChannel("start_failure",context.getString(R.string.cth_title),NotificationManager.IMPORTANCE_DEFAULT));
        PendingIntent open=PendingIntent.getActivity(context,2,new Intent(context,SubsystemSetupActivity.class),
                PendingIntent.FLAG_UPDATE_CURRENT|PendingIntent.FLAG_IMMUTABLE);
        manager.notify(1802,new Notification.Builder(context,"start_failure").setSmallIcon(R.drawable.ic_subsystem)
                .setContentTitle(title).setContentText(text).setStyle(new Notification.BigTextStyle().bigText(text))
                .setContentIntent(open).setAutoCancel(true).build());
        prefs.edit().putString("failure_notified",e.id).apply();
    }

    private void showBootFallback(Context context) {
        String reason=SubsystemBackend.get("persist.andr36oid.subsystem.autostart_error");
        String state=SubsystemBackend.get("sys.andr36oid.subsystem.boot_reason");
        String outcome=SubsystemBackend.get("sys.andr36oid.subsystem.boot_outcome");
        String token=SubsystemBackend.get("sys.andr36oid.subsystem.boot_outcome_token");
        String boot="";
        try{boot=new String(Files.readAllBytes(new File("/proc/sys/kernel/random/boot_id").toPath()),StandardCharsets.US_ASCII).trim();}
        catch(Exception ignored){}
        NotificationManager manager=context.getSystemService(NotificationManager.class);
        if(manager==null)return;
        boolean androidChosen="1".equals(SubsystemBackend.get("sys.andr36oid.subsystem.boot_android"));
        if(!BootOutcome.showFailure(outcome,token,boot,state,reason,androidChosen)){
            manager.cancel(1801);
            Log.i("ContainerBoot","cancel boot="+boot+" outcome="+outcome+" reason="+state+" android="+androidChosen);
            return;
        }
        String id=SubsystemBackend.get("sys.andr36oid.subsystem.boot_source");
        if(!id.matches("[0-9a-f]{64}"))id=SubsystemBackend.get(SubsystemBackend.BOOT_CONTAINER);
        String name=context.getString(R.string.ct_boot_chosen);
        try{
            File catalog=new File("/data/local/tmp/portmaster/containers.tsv");
            if(catalog.length()<=262144)for(ContainerCatalog.Entry entry:ContainerCatalog.parseLines(
                    new String(Files.readAllBytes(catalog.toPath()),StandardCharsets.UTF_8)))
                if(entry.id.equals(id)){name=entry.displayName;break;}
        }catch(Exception ignored){}
        if(name.equals(context.getString(R.string.ct_boot_chosen))&&id.matches("[0-9a-f]{64}"))
            name=context.getString(R.string.ct_boot_id,id.substring(0,12));
        int message;
        switch(reason) {
            case "no_image":message=R.string.ct_boot_missing;break;
            case "fail_safe":message=R.string.ct_boot_failed_twice;break;
            case "busy":message=R.string.ct_boot_busy;break;
            case "not_fullscreen":message=R.string.ct_boot_not_fullscreen;break;
            default:
                String detail=SubsystemBackend.get("persist.andr36oid.subsystem.autostart_detail");
                message="missing_frontend".equals(detail)?R.string.ct_boot_no_frontend:
                        "missing_init".equals(detail)?R.string.ct_boot_no_init:R.string.ct_boot_failed;break;
        }
        Context storage=context.createDeviceProtectedStorageContext();
        SharedPreferences prefs=storage.getSharedPreferences("container_boot",Context.MODE_PRIVATE);
        String notice=boot+":"+id+":"+reason;
        if(notice.equals(prefs.getString("notice","")))return;
        manager.createNotificationChannel(new NotificationChannel("container_boot",context.getString(R.string.ct_boot_choice),NotificationManager.IMPORTANCE_DEFAULT));
        PendingIntent open=PendingIntent.getActivity(context,1,new Intent(context,SubsystemSetupActivity.class)
                .putExtra("containers",true),PendingIntent.FLAG_UPDATE_CURRENT|PendingIntent.FLAG_IMMUTABLE);
        String summary=context.getString(message,name);
        String detail=SubsystemBackend.get("persist.andr36oid.subsystem.autostart_detail");
        try(java.io.InputStream stream=context.getAssets().open("attempt-causes.json")){
            java.io.ByteArrayOutputStream data=new java.io.ByteArrayOutputStream();
            byte[] buffer=new byte[4096];int length;
            while((length=stream.read(buffer))!=-1){data.write(buffer,0,length);if(data.size()>32768)throw new java.io.IOException("cause table size");}
            org.json.JSONObject table=new org.json.JSONObject(data.toString("UTF-8"));
            org.json.JSONObject cause=table.getJSONObject("causes").optJSONObject(detail);
            if(cause!=null){int step=cause.getInt("step");
                summary=context.getString(R.string.ct_boot_step_failure,name,step,
                        StartHistory.step(context,step),StartHistory.causeCode(context,detail));}
        }catch(Exception ignored){}
        manager.notify(1801,new Notification.Builder(context,"container_boot").setSmallIcon(R.drawable.ic_subsystem)
                .setContentTitle(context.getString(R.string.ct_boot_fallback_title)).setContentText(summary)
                .setStyle(new Notification.BigTextStyle().bigText(summary)).setContentIntent(open).setAutoCancel(true).build());
        Log.i("ContainerBoot","post boot="+boot+" container="+id+" reason="+reason+" detail="+
                SubsystemBackend.get("persist.andr36oid.subsystem.autostart_detail"));
        prefs.edit().putString("notice",notice).putString("posted_boot",boot)
                .putLong("posted_at",System.currentTimeMillis()).putString("posted_container",id).putString("posted_reason",reason).apply();
    }
}

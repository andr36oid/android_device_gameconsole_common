package org.andr36oid.subsystemsetup;

import android.content.Context;
import android.os.SystemClock;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.io.InputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;

/** Structured start history. Raw log text is displayed, never interpreted. */
final class StartHistory {
    static final File DIRECTORY=new File("/data/local/tmp/portmaster/attempts");
    static final class Entry {
        final String id,boot,container,name,trigger,outcome,cause,causeText,action,endedBy,rawJson;
        final long started,startMs,endMs,runningMs;
        final int failingStep;
        final boolean reconstructed;
        final JSONArray steps,notes,raw;
        Entry(String text) throws Exception {
            JSONObject j=new JSONObject(text);
            if(j.getInt("format")!=1)throw new IllegalArgumentException("format");
            id=j.getString("id");if(!id.matches("[0-9a-f]{32}"))throw new IllegalArgumentException("id");
            boot=bounded(j,"boot",64);container=bounded(j,"container",64);name=bounded(j,"name",256);
            trigger=bounded(j,"trigger",32);outcome=bounded(j,"outcome",32);cause=bounded(j,"cause",64);
            causeText=bounded(j,"cause_text",512);action=bounded(j,"action",64);endedBy=bounded(j,"ended_by",64);
            started=Instant.parse(j.getString("started")).toEpochMilli();
            startMs=j.getLong("start_ms");endMs=j.optLong("end_ms");runningMs=j.optLong("running_ms");
            failingStep=j.optInt("failing_step");if(failingStep<0||failingStep>7)throw new IllegalArgumentException("step");
            steps=j.optJSONArray("steps");notes=j.optJSONArray("notes");raw=j.optJSONArray("raw");
            if(steps==null||steps.length()>7||notes!=null&&notes.length()>12||raw!=null&&raw.length()>20)throw new IllegalArgumentException("size");
            for(int i=0;i<steps.length();i++){JSONObject s=steps.getJSONObject(i);if(s.getInt("number")<1||s.getInt("number")>7)throw new IllegalArgumentException("step");}
            reconstructed=j.optBoolean("reconstructed");rawJson=text;
        }
        boolean failed(){return "failed".equals(outcome);}
        private boolean unfinished(){return "starting".equals(outcome)||"running".equals(outcome);}
        boolean live(){return unfinished()&&!boot.isEmpty()&&boot.equals(currentBoot());}
        boolean interrupted(){return unfinished()&&!live();}
        long runtime(){return runningMs<=0||endMs<=0&&!live()?0:Math.max(0,(endMs>0?endMs:SystemClock.elapsedRealtime())-runningMs);}
    }
    private static String currentBoot() {
        try{return new String(Files.readAllBytes(new File("/proc/sys/kernel/random/boot_id").toPath()),StandardCharsets.US_ASCII).trim();}
        catch(Exception ignored){return "";}
    }
    static List<Entry> read(File directory) {
        List<Entry> entries=new ArrayList<>();File[] files=directory.listFiles();if(files==null)return entries;
        // A corrupt or incomplete record cannot hide the other starts.
        for(File file:files)try{
            if(!file.getName().matches("[0-9a-f]{32}\\.json")||file.length()>32768||!file.isFile()
                    ||!file.getCanonicalFile().getParentFile().equals(directory.getCanonicalFile()))continue;
            Entry e=new Entry(new String(Files.readAllBytes(file.toPath()),StandardCharsets.UTF_8));
            if(file.getName().equals(e.id+".json"))entries.add(e);
        }catch(Exception ignored){}
        entries.sort(Comparator.comparingLong((Entry e)->e.started).reversed());
        if(entries.size()>20)return new ArrayList<>(entries.subList(0,20));return entries;
    }
    private static String bounded(JSONObject j,String key,int max) throws Exception {
        String value=j.optString(key,"");if(value.length()>max)throw new IllegalArgumentException(key);return value;
    }
    private static JSONObject cachedTable;
    static synchronized JSONObject table(Context context) throws Exception {
        if(cachedTable!=null)return cachedTable;
        try(InputStream stream=context.getAssets().open("attempt-causes.json")){
            ByteArrayOutputStream bytes=new ByteArrayOutputStream();byte[] b=new byte[4096];int n;
            while((n=stream.read(b))!=-1){bytes.write(b,0,n);if(bytes.size()>32768)throw new IllegalArgumentException("cause table");}
            cachedTable=new JSONObject(bytes.toString("UTF-8"));return cachedTable;
        }
    }
    static String step(Context context,int number) {
        try{return localized(context,"start_step_"+number,table(context).getJSONArray("steps").getString(number-1));}catch(Exception ignored){return Integer.toString(number);}
    }
    static String cause(Context context,Entry entry) {
        try{return causeCode(context,entry.cause);}
        catch(Exception ignored){if(entry.raw!=null&&entry.raw.length()>0)return entry.raw.optString(entry.raw.length()-1);return entry.causeText;}
    }
    /** What the player can do about a failed start, in their language; empty when there is nothing to do. */
    static String hint(Context context,Entry entry) {
        try{String key=table(context).getJSONObject("causes").getJSONObject(entry.cause).optString("hint","");
            if(key.isEmpty())return "";return localized(context,"start_hint_"+key,"");}
        catch(Exception ignored){return localized(context,"start_hint_default","");}
    }
    static String note(Context context,String code){try{return causeCode(context,code);}catch(Exception ignored){return code;}}
    private static String localized(Context context,String key,String fallback){int id=context.getResources().getIdentifier(key,"string",context.getPackageName());return id==0?fallback:context.getString(id);}
    static String causeCode(Context context,String code)throws Exception{return localized(context,"start_cause_"+code,table(context).getJSONObject("causes").getJSONObject(code).getString("text"));}
    static String clock(long ms){long seconds=Math.max(0,ms/1000);return (seconds/60)+":"+String.format(java.util.Locale.ROOT,"%02d",seconds%60);}
}

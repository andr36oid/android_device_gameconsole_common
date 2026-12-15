package org.andr36oid.cardcheck;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.os.SystemProperties;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import org.json.JSONObject;

/** Signature-only, read-only access to the boot helper's system-uid identifier file. */
public final class LauncherFactsProvider extends ContentProvider {
    public boolean onCreate() { return true; }
    public Bundle call(String method, String arg, Bundle extras) {
        getContext().enforceCallingOrSelfPermission("android.permission.DEVICE_POWER", "Hardware identifiers require a platform signature");
        if ("changed".equals(method)) {getContext().getContentResolver().notifyChange(Uri.parse("content://org.andr36oid.cardcheck.launcher"),null);return Bundle.EMPTY;}
        if ("card_info".equals(method)) {
            if (arg == null || !arg.matches("mmcblk[0-9]+")) return null;
            File base = new File("/sys/block/" + arg + "/device");
            CardId id = CardId.parse(Card.read(new File(base,"cid")),Card.read(new File(base,"csd")),Card.read(new File(base,"scr")),Card.read(new File(base,"ssr")));
            Bundle result = new Bundle();String marks=id.marks();result.putString("speed_class",marks.isEmpty()?"Not reported by this card":marks);
            String state="No completed check";
            for(Card card:Card.list(getContext())) {
                try { if(!new File(card.sysPath).getCanonicalFile().getName().equals(arg))continue; } catch(java.io.IOException e){continue;}
                java.util.Map<String,String> previous=Checker.result(Checker.FULL,card);
                String verdict=previous.get("result");
                if("pass".equals(verdict))state="Full check passed";
                else if("wraps".equals(verdict))state="Fake card suspected";
                else if(verdict!=null)state="Check found damaged data";
                else if(Checker.running())state="Check running";
                break;
            }
            result.putString("result",state);return result;
        }
        if (!("identifier".equals(method) || "masked_identifier".equals(method)) || arg == null) return null;
        if (!arg.equals("ro.serialno") && !arg.equals("/proc/cpuinfo#Serial")
                && !arg.matches("/sys/block/mmcblk[0-9]+/device/(cid|serial)")
                && !arg.matches("/sys/class/net/[a-zA-Z0-9_-]+/address")
                && !arg.matches("/sys/bus/usb/devices/[0-9A-Za-z.:-]+/serial")) return null;
        String value = "";
        try {
            if (arg.equals("ro.serialno")) value = SystemProperties.get("ro.serialno", "");
            else {
                if (arg.startsWith("/sys/")) {
                    try { value = new String(Files.readAllBytes(new File(arg).toPath()), StandardCharsets.UTF_8).trim(); }
                    catch (java.io.IOException ignored) { }
                }
                File file = new File("/data/andr36oid-info/ids.json");
                if (file.length() > 65536) return null;
                if (value.isEmpty()) value = new JSONObject(new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8)).optString(arg, "");
            }
        } catch (Exception ignored) { return null; }
        if ("masked_identifier".equals(method) && !value.isEmpty()) value = "****" + value.substring(Math.max(0, value.length()-4));
        Bundle result = new Bundle(); result.putString("value", value); return result;
    }
    public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
    public String getType(Uri u){return null;}
    public Uri insert(Uri u,ContentValues v){return null;}
    public int delete(Uri u,String s,String[] a){return 0;}
    public int update(Uri u,ContentValues v,String s,String[] a){return 0;}
}

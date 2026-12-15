package org.andr36oid.storagecare;
import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.os.*;
import android.provider.Settings;
import java.util.*;

/** Signature-only value surface. All mutations remain in this app's existing implementation. */
public final class LauncherControlsProvider extends ContentProvider {
 public boolean onCreate(){return true;}
 public Bundle call(String method,String key,Bundle extras){
  getContext().enforceCallingOrSelfPermission("android.permission.DEVICE_POWER","Platform console controls only");
  long identity=Binder.clearCallingIdentity();try{return perform(method,key,extras);}finally{Binder.restoreCallingIdentity(identity);}
 }
 private Bundle perform(String method,String key,Bundle extras){
  if("changed".equals(method)){getContext().getContentResolver().notifyChange(Uri.parse("content://"+getContext().getPackageName()+".launcher"),null);return Bundle.EMPTY;}
  if("snapshot".equals(method))return snapshot();
  Bundle before=snapshot(),item=before.getBundle(key);
  if(item==null)for(String name:before.keySet())if(name.startsWith("page.")){ArrayList<Bundle> rows=before.getParcelableArrayList(name);if(rows!=null)for(Bundle row:rows)if(key.equals(row.getString("key")))item=row;}
  if(item==null)throw new IllegalArgumentException("Unavailable control");
  if("open".equals(method)&&"launch".equals(item.getString("kind"))){getContext().startActivity(new Intent().setClassName(getContext(),getContext().getPackageName()+item.getString("target")).putExtra(item.getString("extra_name","console_control"),item.getString("extra_value",item.getString("control"))).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));return Bundle.EMPTY;}
  if(!"set".equals(method)||extras==null)throw new IllegalArgumentException("Unsupported operation");
  String value=extras.getString("value");String kind=item.getString("kind");
  if("toggle".equals(kind)){if(!"0".equals(value)&&!"1".equals(value))throw new IllegalArgumentException("Boolean required");}
  else if("choice".equals(kind)){String[] allowed=item.getStringArray("values");if(allowed==null||!Arrays.asList(allowed).contains(value))throw new IllegalArgumentException("Unsupported choice");}
  else throw new IllegalArgumentException("Read-only control");
  apply(key,value);getContext().getContentResolver().notifyChange(Uri.parse("content://"+getContext().getPackageName()+".launcher"),null);return snapshot();
 }
 private String s(int id){return getContext().getString(id);}
 private Bundle item(String key,String part,int label,String value,String kind){Bundle b=new Bundle();b.putString("key",key);b.putString("part",part);b.putString("label",s(label));b.putString("value",value==null||value.isEmpty()?"-":value);b.putString("kind",kind);return b;}
 private Bundle toggle(String key,String part,int label,boolean on){Bundle b=item(key,part,label,s(on?R.string.cx_on:R.string.cx_off),"toggle");b.putBoolean("on",on);return b;}
 private Bundle choice(String key,String part,int label,String selected,String[] values,String[] labels){int at=Arrays.asList(values).indexOf(selected);Bundle b=item(key,part,label,at<0?"-":labels[at],"choice");b.putString("selected",selected);b.putStringArray("values",values);b.putStringArray("labels",labels);return b;}
 private Bundle launch(String key,String part,int label,String value,String target){Bundle b=item(key,part,label,value,"launch");b.putString("target",target);return b;}
 private Bundle restart(Bundle b){b.putBoolean("restart",true);return b;}
 
 private Bundle snapshot(){Bundle out=new Bundle();String state=Helper.status();long bytes=0;Scan scan=Helper.scan();for(Scan.Item item:scan.items)bytes+=item.bytes;String value=Helper.running()?s(R.string.cx_scanning):state.startsWith("error")?s(R.string.cx_scan_failed):state.startsWith("done")?(bytes==0?s(R.string.cx_nothing):android.text.format.Formatter.formatShortFileSize(getContext(),bytes)):s(R.string.cx_not_scanned);
  out.putBundle("cleanup",launch("cleanup","space",R.string.cx_cleanup,value,".FreeSpaceActivity"));boolean duplicates=Prefs.dups(getContext());Bundle rules=item("storage_rules","care",R.string.cx_rules,s(duplicates?R.string.cx_dups_on:R.string.cx_dups_off),"page");rules.putString("short_value",s(duplicates?R.string.cx_dups_on_short:R.string.cx_dups_off_short));out.putBundle("storage_rules",rules);out.putBundle("care_info",item("care_info","care",R.string.cx_keep_states,getContext().getResources().getQuantityString(R.plurals.cx_states,Prefs.keepStates(getContext()),Prefs.keepStates(getContext())),"info"));ArrayList<Bundle> rows=new ArrayList<>();String[] values=getContext().getResources().getStringArray(R.array.keep_entries);String[] states=new String[values.length],backups=new String[values.length];for(int n=0;n<values.length;n++){int count=Integer.parseInt(values[n]);states[n]=getContext().getResources().getQuantityString(R.plurals.cx_states,count,count);backups[n]=getContext().getResources().getQuantityString(R.plurals.cx_backups,count,count);}rows.add(choice("care_states","care",R.string.opt_keep_states,Integer.toString(Prefs.keepStates(getContext())),values,states));rows.add(choice("care_backups","care",R.string.opt_keep_backups,Integer.toString(Prefs.keepBackups(getContext())),values,backups));rows.add(toggle("care_dups","care",R.string.opt_dups,Prefs.dups(getContext())));rows.add(toggle("care_warn","care",R.string.opt_warn,Prefs.warn(getContext())));out.putParcelableArrayList("page.storage_rules",rows);return out;
 }
 private void apply(String key,String value){String preference;switch(key){case "care_states":preference=Prefs.KEEP_STATES;break;case "care_backups":preference=Prefs.KEEP_BACKUPS;break;case "care_dups":preference=Prefs.DUPS;break;case "care_warn":preference=Prefs.WARN;break;default:throw new IllegalArgumentException("Unknown scan rule");}if(preference.equals(Prefs.DUPS)||preference.equals(Prefs.WARN))Prefs.get(getContext()).edit().putBoolean(preference,"1".equals(value)).apply();else Prefs.get(getContext()).edit().putString(preference,value).apply();Prefs.afterChange(getContext(),preference);}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

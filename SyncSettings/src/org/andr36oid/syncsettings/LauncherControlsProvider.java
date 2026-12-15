package org.andr36oid.syncsettings;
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
  if("snapshot".equals(method))return snapshot();
  Bundle before=snapshot(),item=before.getBundle(key);
  if(item==null)for(String name:before.keySet())if(name.startsWith("page.")){ArrayList<Bundle> rows=before.getParcelableArrayList(name);if(rows!=null)for(Bundle row:rows)if(key.equals(row.getString("key")))item=row;}
  if(item==null)throw new IllegalArgumentException("Unavailable control");
  if("open".equals(method)&&"launch".equals(item.getString("kind"))){getContext().startActivity(new Intent().setClassName(getContext(),getContext().getPackageName()+item.getString("target")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));return Bundle.EMPTY;}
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
 
 private Bundle snapshot(){Bundle out=new Bundle();String master=SyncSettingsFragment.MASTER;boolean enabled=SyncSettingsFragment.enabled(master);out.putBundle("sync",item("sync","adapters",R.string.sync_title,enabled?syncScope():s(R.string.cx_off),"page"));
  ArrayList<Bundle> rows=new ArrayList<>();rows.add(toggle("sync_master","sync",R.string.sync_master,enabled));String[] keys={"favorite","playcount","lastplayed","desc","art","on_session","at_boot","retroarch"};int[] labels={R.string.sync_favorite,R.string.sync_playcount,R.string.sync_lastplayed,R.string.sync_desc,R.string.sync_art,R.string.sync_on_session,R.string.sync_at_boot,R.string.sync_retroarch};
  if(enabled)for(int n=0;n<keys.length;n++)rows.add(toggle("sync_"+keys[n],n<5?"sync_what":n<7?"sync_when":"sync",labels[n],SyncSettingsFragment.enabled(SyncSettingsFragment.PREFIX+keys[n])));out.putParcelableArrayList("page.sync",rows);return out;
 }
 private String syncScope(){
  boolean library=false;for(String key:new String[]{"favorite","playcount","lastplayed","desc","art"})library|=SyncSettingsFragment.enabled(SyncSettingsFragment.PREFIX+key);
  boolean settings=SyncSettingsFragment.enabled(SyncSettingsFragment.PREFIX+"retroarch");
  return s(library?(settings?R.string.cx_library_settings:R.string.cx_library):(settings?R.string.cx_settings:R.string.cx_nothing));
 }
 private void apply(String key,String value){String prop=key.equals("sync_master")?SyncSettingsFragment.MASTER:SyncSettingsFragment.PREFIX+key.substring(5);SyncSettingsFragment.choose(prop,"1".equals(value));}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

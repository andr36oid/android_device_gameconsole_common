package org.andr36oid.batterydetails;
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
 
 private Bundle snapshot(){
  Bundle out=new Bundle();Gauge gauge=Gauge.read();String dir=Gauge.findBattery();if(dir==null)return out;
  if(ChargeSpeed.isSupported()){
   // The choices of the details page, each faster one with that page's warning: the launcher asks it before it sets the value.
   int ma=ChargeSpeed.chosen(),normal=ChargeSpeed.defaultMa();java.util.ArrayList<String> speeds=new java.util.ArrayList<>(),names=new java.util.ArrayList<>(),warnings=new java.util.ArrayList<>();
   for(int choice:ChargeSpeed.CHOICES){if(choice==normal)continue;speeds.add(Integer.toString(choice));names.add(choice==0?getContext().getString(R.string.speed_default,normal,ChargeSpeed.batteryWatts(normal)):getContext().getString(R.string.speed_choice,choice,ChargeSpeed.batteryWatts(choice)));warnings.add(choice>normal?getContext().getString(R.string.speed_warning,choice,ChargeSpeed.batteryWatts(choice),ChargeSpeed.chargerAmps(choice),ChargeSpeed.chargerWatts(choice)):"");}
   Bundle speed=choice("charge_current","battery",R.string.cx_current,Integer.toString(ma),speeds.toArray(new String[0]),names.toArray(new String[0]));speed.putStringArray("confirms",warnings.toArray(new String[0]));speed.putString("value",(ma==0?normal:ma)+" mA");out.putBundle("charge_current",speed);
  }
  if(DeepSleep.isSupported()){Bundle deep=toggle("deep_sleep","sleep",R.string.cx_deep,DeepSleep.chosen());
   // switched off by the start check after a kernel update: the tile says so (FINDINGS S11)
   if(DeepSleep.offByCheck()){deep.putString("value",s(R.string.cx_deep_off_by_check));deep.putString("help",s(R.string.cx_deep_off_by_check_help));}
   out.putBundle("deep_sleep",deep);}
  if(Measure.isSupported()){
   int result=Measure.resultMah(getContext());
   if(Measure.state(getContext())==Measure.DONE&&result>0)out.putBundle("measured_capacity",launch("measured_capacity","battery",R.string.cx_capacity,result+" mAh",".DetailsActivity"));
  }
  int full=Gauge.readInt(dir+"charge_full",1000),design=gauge.capacity;
  int health=healthPercent(full,design);
  if(health>=0)out.putBundle("battery_health",launch("battery_health","battery",R.string.cx_health,worn(health)?getContext().getString(R.string.cx_health_worn,health):health+" %", ".DetailsActivity"));
  return out;
 }
 /** The battery's real capacity, as the fuel gauge learned it over charge cycles, against its design capacity; -1 without a reading. */
 static int healthPercent(int full,int design){return full>0&&design>0?Math.round(full*100f/design):-1;}
 /** Owner pick 2026-12-14: a warning once the battery holds less than 70 % of what it was made for. */
 static boolean worn(int percent){return percent>=0&&percent<70;}
 private void apply(String key,String value){switch(key){case "deep_sleep":if(!DeepSleep.choose("1".equals(value)))throw new IllegalStateException("Not stored");break;case "charge_current":if(!ChargeSpeed.choose(Integer.parseInt(value)))throw new IllegalStateException("Not stored");break;default:throw new IllegalArgumentException("Unsupported control");}}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

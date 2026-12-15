package org.andr36oid.statuslight;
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
 
 private String color(String value){if(value==null)return "-";String[] known=StatusLightFragment.knownColors();int[] labels=StatusLightFragment.knownLabels();for(int n=0;n<known.length;n++)if(known[n].equals(value))return s(labels[n]);switch(value){case "default":return s(R.string.cx_default);case "release":return s(R.string.cx_hardware);case "battery":return s(R.string.cx_follow);case "keep":return s(R.string.cx_keep);default:return s(R.string.cx_custom);}}
 private Bundle colorChoice(String key,int label,String part,boolean sleep){
  ArrayList<String> values=new ArrayList<>();values.add("default");if(sleep)values.add("keep");else{values.add("battery");values.add("release");}values.addAll(Led.colors());String[] ids=values.toArray(new String[0]),labels=new String[ids.length];for(int n=0;n<ids.length;n++)labels[n]=color(ids[n]);String selected=SystemProperties.get(Led.PROP+key,"default");return choice("light_"+key,part,label,selected,ids,labels);
 }
 private Bundle snapshot(){Bundle out=new Bundle();if(!Led.present())return out;
  String mode=Led.read("mode");out.putBundle("status_light",item("status_light","lighting",R.string.cx_light,"battery".equals(mode)?s(R.string.cx_battery):color(mode),"page"));
  out.putBundle("light_info",item("light_info","lighting",R.string.sl_charging,color(Led.read("charging")),"info"));
  ArrayList<Bundle> rows=new ArrayList<>();rows.add(launch("light_style","battery",R.string.sl_style,"battery".equals(mode)?s(R.string.cx_battery):color(mode),".StatusLightActivity"));rows.add(colorChoice("charging",R.string.sl_charging,"charger",false));rows.add(colorChoice("full",R.string.sl_full,"charger",false));if(Led.sleepSupported())rows.add(colorChoice("sleep",R.string.sl_sleep,"sleep",true));
  rows.add(toggle("light_notifications","notifications",R.string.sl_notify,Settings.System.getInt(getContext().getContentResolver(),"notification_light_pulse",1)!=0));out.putParcelableArrayList("page.status_light",rows);return out;
 }
 private void apply(String key,String value){switch(key){case "light_charging":case "light_full":case "light_sleep":Led.save(key.substring(6),value);break;case "light_notifications":Settings.System.putInt(getContext().getContentResolver(),"notification_light_pulse","1".equals(value)?1:0);break;default:throw new IllegalArgumentException("Unsupported control");}}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

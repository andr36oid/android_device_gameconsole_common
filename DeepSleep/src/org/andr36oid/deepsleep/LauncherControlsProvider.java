package org.andr36oid.deepsleep;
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
 
 private Bundle snapshot(){Bundle out=new Bundle();long[] mode=DeepSleepFragment.read("sleep_mode"),wake=DeepSleepFragment.read("sleep_wakeup");
  if(mode!=null){int count=0;ArrayList<Bundle> rows=new ArrayList<>();for(int[] step:DeepSleepFragment.MODE_STEPS){boolean on=(mode[0]&(1L<<step[0]))!=0;if(on)count++;rows.add(toggle("sleep_bit_"+step[0],"sleep",step[1],on));}
   for(Object[] state:DeepSleepFragment.IDLE_STATES){String disabled=DeepSleepFragment.readLine(DeepSleepFragment.IDLE+state[0]+"/disable");if(disabled!=null)rows.add(toggle("idle_"+state[0],"idle",(Integer)state[2],"0".equals(disabled)));}
   out.putBundle("sleep_steps",item("sleep_steps","sleep",R.string.deep_sleep_steps,getContext().getString(R.string.cx_steps,count,DeepSleepFragment.MODE_STEPS.length),"page"));out.putParcelableArrayList("page.sleep_steps",rows);
  }
  if(wake!=null){boolean usb=(wake[0]&(1L<<7))!=0;out.putBundle("wake_up",item("wake_up","sleep",R.string.deep_sleep_wake,s(usb?R.string.cx_power_usb:R.string.cx_power),"page"));ArrayList<Bundle> rows=new ArrayList<>();rows.add(toggle("wake_usb","wake",R.string.wake_usb,usb));out.putParcelableArrayList("page.wake_up",rows);}return out;
 }
 private void apply(String key,String value){boolean on="1".equals(value);if(key.startsWith("sleep_bit_")){int bit=Integer.parseInt(key.substring(10));DeepSleepFragment.saveBit(DeepSleepFragment.MODE_PROP,DeepSleepFragment.read("sleep_mode"),bit,on);}else if(key.equals("wake_usb"))DeepSleepFragment.saveBit(DeepSleepFragment.WAKEUP_PROP,DeepSleepFragment.read("sleep_wakeup"),7,on);else if(key.startsWith("idle_")){for(Object[] state:DeepSleepFragment.IDLE_STATES)if(key.equals("idle_"+state[0])){SystemProperties.set((String)state[1],on?"0":"1");return;}throw new IllegalArgumentException("Unknown idle state");}else throw new IllegalArgumentException("Unsupported control");}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

package org.andr36oid.cpuoverclock;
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
  if("more".equals(method)){
   Bundle available=snapshot();String[] keys=available.getStringArray("more_keys");
   if(keys==null||!Arrays.asList(keys).contains(key))throw new IllegalArgumentException("Unavailable control");
   String target=key.equals("app_profiles")?".AppProfilesActivity":Arrays.asList("game_turbo","affinity","background_apps").contains(key)?".InGameActivity":".AdvancedActivity";
   getContext().startActivity(new Intent().setClassName(getContext(),getContext().getPackageName()+target).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));return Bundle.EMPTY;
  }
  Bundle before=snapshot(),item=before.getBundle(key);
  if(item==null)for(String name:before.keySet())if(name.startsWith("page.")){ArrayList<Bundle> rows=before.getParcelableArrayList(name);if(rows!=null)for(Bundle row:rows)if(key.equals(row.getString("key")))item=row;}
  if(item==null)throw new IllegalArgumentException("Unavailable control");
  if("open".equals(method)&&("launch".equals(item.getString("kind"))||"ram_clock".equals(key))){String target="ram_clock".equals(key)?".AdvancedActivity":item.getString("target");getContext().startActivity(new Intent().setClassName(getContext(),getContext().getPackageName()+target).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));return Bundle.EMPTY;}
  if(!"set".equals(method)||extras==null)throw new IllegalArgumentException("Unsupported operation");
  String value=extras.getString("value");String kind=item.getString("kind");
  // a GPU or memory speed for every boot (the launcher asks, keep_question): "<hz>:boot"
  boolean everyBoot=false;if(item.containsKey("keep_question")&&value!=null&&value.endsWith(":boot")){everyBoot=true;value=value.substring(0,value.length()-5);}
  if("toggle".equals(kind)){if(!"0".equals(value)&&!"1".equals(value))throw new IllegalArgumentException("Boolean required");}
  else if("choice".equals(kind)){String[] allowed=item.getStringArray("values");if(allowed==null||!Arrays.asList(allowed).contains(value))throw new IllegalArgumentException("Unsupported choice");}
  else throw new IllegalArgumentException("Read-only control");
  apply(key,value,everyBoot);getContext().getContentResolver().notifyChange(Uri.parse("content://"+getContext().getPackageName()+".launcher"),null);return snapshot();
 }
 private String s(int id){return getContext().getString(id);}
 private Bundle item(String key,String part,int label,String value,String kind){Bundle b=new Bundle();b.putString("key",key);b.putString("part",part);b.putString("label",s(label));b.putString("value",value==null||value.isEmpty()?"-":value);b.putString("kind",kind);return b;}
 private Bundle toggle(String key,String part,int label,boolean on){Bundle b=item(key,part,label,s(on?R.string.cx_on:R.string.cx_off),"toggle");b.putBoolean("on",on);return b;}
 private Bundle choice(String key,String part,int label,String selected,String[] values,String[] labels){int at=Arrays.asList(values).indexOf(selected);Bundle b=item(key,part,label,at<0?"-":labels[at],"choice");b.putString("selected",selected);b.putStringArray("values",values);b.putStringArray("labels",labels);return b;}
 private Bundle launch(String key,String part,int label,String value,String target){Bundle b=item(key,part,label,value,"launch");b.putString("target",target);return b;}
 private Bundle restart(Bundle b){b.putBoolean("restart",true);return b;}

 private Bundle ramChoice(GpuRamOverclock clocks, int[] speeds) {
  String[] values=new String[speeds.length+1], labels=new String[values.length], warnings=new String[values.length];
  String stock=clocks.ramStockMhz();
  values[0]="0";
  labels[0]=getContext().getString(R.string.ram_oc_off,stock);
  for(int n=0;n<speeds.length;n++){
   int hz=speeds[n];
   values[n+1]=Integer.toString(hz);
   labels[n+1]=clocks.ramLabel(hz);
   if(GpuRamOverclock.isExperimental(hz)){
    warnings[n+1]=s(R.string.ram_oc_warning_title)+"\n\n"+s(R.string.ram_oc_warning);
   }
  }
  int chosen=clocks.getChosen(GpuRamOverclock.DMC);
  Bundle row=choice("ram_clock","clocks",R.string.cx_ram,Integer.toString(chosen),values,labels);
  row.putString("value",chosen==0?stock:getContext().getString(R.string.speed_mhz,GpuRamOverclock.realMhz(chosen)));
  row.putStringArray("confirms",warnings);
  return asksKeep(row);
 }
 
 /** The performance preset as the quick-settings tile picks it (owner 2026-12-19: settable from the launcher's Everyday). */
 private Bundle preset(){PerformanceProfiles profiles=PerformanceProfiles.inEffect(getContext());String[] values=new String[PerformanceProfiles.COUNT],labels=new String[values.length];for(int n=0;n<values.length;n++){values[n]=Integer.toString(n);labels[n]=profiles.getName(n);}return choice("performance_preset","playing",R.string.profile_tile_label,Integer.toString(profiles.get()),values,labels);}
 private Bundle snapshot(){Bundle out=new Bundle();Overclock cpu=new Overclock(getContext());out.putBundle("performance_preset",preset());
  if(cpu.isSupported()){
   out.putBundle("cpu_clock",item("cpu_clock","clocks",R.string.cx_cpu,cpu.formatSpeed(cpu.getMaxSpeed()),"page"));
   ArrayList<Bundle> rows=new ArrayList<>();rows.add(toggle("cpu_boost","clocks",R.string.cx_boost,cpu.isOn()));int[] speeds=cpu.getSpeeds();String[] ids=new String[speeds.length],labels=new String[ids.length];for(int n=0;n<ids.length;n++){ids[n]=Integer.toString(speeds[n]);labels[n]=cpu.formatSpeed(speeds[n]);}rows.add(choice("cpu_speed","clocks",R.string.cx_speed,Integer.toString(cpu.getChosenSpeed()),ids,labels));out.putParcelableArrayList("page.cpu_clock",rows);
  }
  GpuRamOverclock clocks=new GpuRamOverclock(getContext());int[] gpu=GpuRamOverclock.getSpeeds(GpuRamOverclock.GPU);if(gpu.length>0){String[] ids=new String[gpu.length+1],labels=new String[ids.length];ids[0]="0";int stock=GpuRamOverclock.getStockMax(GpuRamOverclock.GPU,PerformanceProfiles.readAvailable(GpuRamOverclock.GPU));labels[0]=s(R.string.cx_off)+" - "+stock/1000000+" MHz";for(int n=0;n<gpu.length;n++){ids[n+1]=Integer.toString(gpu[n]);labels[n+1]=GpuRamOverclock.realMhz(gpu[n])+" MHz";}Bundle item=choice("gpu_clock","clocks",R.string.cx_gpu,Integer.toString(clocks.getChosen(GpuRamOverclock.GPU)),ids,labels);int chosen=clocks.getChosen(GpuRamOverclock.GPU);item.putString("value",(chosen>0?GpuRamOverclock.realMhz(chosen):stock/1000000)+" MHz");out.putBundle("gpu_clock",asksKeep(item));}
  int[] ram=GpuRamOverclock.getSpeeds(GpuRamOverclock.DMC);if(ram.length>0)out.putBundle("ram_clock",ramChoice(clocks,ram));
  Undervolt undervolt=new Undervolt();if(undervolt.isSupported()){int[] steps=Undervolt.STEPS_UV;String[] ids=new String[steps.length],labels=new String[ids.length];for(int n=0;n<steps.length;n++){ids[n]=Integer.toString(steps[n]);labels[n]=steps[n]==0?s(R.string.cx_off):steps[n]/1000+" mV";}out.putBundle("undervolt",choice("undervolt","clocks",R.string.cx_uv,Integer.toString(undervolt.get()),ids,labels));}
  boolean profilesEnabled=AppProfiles.isEnabled(getContext());int profileCount=profilesEnabled?AppProfiles.countSet(getContext()):0;Bundle profiles=launch("app_profiles","clocks",R.string.cx_apps,profilesEnabled?getContext().getResources().getQuantityString(R.plurals.cx_app_count,profileCount,profileCount):s(R.string.cx_off),".AppProfilesActivity");if(profilesEnabled)profiles.putString("short_value",getContext().getResources().getQuantityString(R.plurals.cx_app_count_short,profileCount,profileCount));out.putBundle("app_profiles",profiles);ArrayList<String> more=new ArrayList<>(Arrays.asList("game_turbo","affinity","background_apps"));for(String key:new String[]{"cpu_clock","gpu_clock","ram_clock","undervolt","app_profiles"})if(out.containsKey(key))more.add(key);out.putStringArray("more_keys",more.toArray(new String[0]));return out;
 }
 /** The question the launcher asks when a GPU or memory speed is set (owner 2026-12-19). */
 private Bundle asksKeep(Bundle row){row.putString("keep_question",s(R.string.keep_question));row.putString("keep_yes",s(R.string.keep_every_boot));row.putString("keep_no",s(R.string.keep_until_restart));if(GpuRamOverclock.keep(getContext()).getBoolean(GpuRamOverclock.KEEP_DROPPED,false))row.putString("help",s(R.string.keep_dropped));return row;}
 private void apply(String key,String value,boolean everyBoot){boolean done;switch(key){
  case "cpu_boost":done=new Overclock(getContext()).setOn("1".equals(value));break;
  case "cpu_speed":done=new Overclock(getContext()).setChosenSpeed(Integer.parseInt(value));break;
  case "gpu_clock":int hz=Integer.parseInt(value);if(GpuRamOverclock.isExperimental(hz))throw new IllegalArgumentException("Use owner warning");done=new GpuRamOverclock(getContext()).applyChoice(GpuRamOverclock.GPU,hz,new PerformanceProfiles(getContext()),everyBoot);break;
  case "ram_clock":done=new GpuRamOverclock(getContext()).applyChoice(GpuRamOverclock.DMC,Integer.parseInt(value),new PerformanceProfiles(getContext()),everyBoot);break;
  case "undervolt":done=new Undervolt().set(Integer.parseInt(value));break;
  case "performance_preset":done=PerformanceProfiles.inEffect(getContext()).set(Integer.parseInt(value));PerformanceProfiles.updateTile(getContext());break;
  default:throw new IllegalArgumentException("Unsupported clock control");
 }if(!done)throw new IllegalStateException("Clock owner rejected the change");}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

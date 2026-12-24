package org.andr36oid.kerneltweaks;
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
  if("capabilities".equals(method)){Bundle out=new Bundle();out.putBoolean("single_requests",KernelTweaksFragment.singleHelperAvailable());return out;}
  if("request".equals(method)&&"boot_log".equals(key)){if(!KernelTweaksFragment.singleHelperAvailable())throw new IllegalStateException("Kernel helper absent");KernelTweaksFragment.requestSingleChange("boot_log");return Bundle.EMPTY;}
  if("changed".equals(method)){getContext().getContentResolver().notifyChange(Uri.parse("content://org.andr36oid.kerneltweaks.launcher"),null);return Bundle.EMPTY;}
  if("snapshot".equals(method))return snapshot(extras!=null&&extras.getBoolean("tiles_only"));
  Bundle before=snapshot(),item=before.getBundle(key);
  if(item==null)for(String name:before.keySet())if(name.startsWith("page.")){ArrayList<Bundle> rows=before.getParcelableArrayList(name);if(rows!=null)for(Bundle row:rows)if(key.equals(row.getString("key")))item=row;}
  if(item==null)throw new IllegalArgumentException("Unavailable control");
  if("open".equals(method)&&"launch".equals(item.getString("kind"))){getContext().startActivity(new Intent().setClassName(getContext(),getContext().getPackageName()+item.getString("target")).putExtra("console_control",item.getString("control")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));return Bundle.EMPTY;}
  if(!"set".equals(method)||extras==null)throw new IllegalArgumentException("Unsupported operation");
  String value=extras.getString("value");String kind=item.getString("kind");
  if("toggle".equals(kind)){if(!"0".equals(value)&&!"1".equals(value))throw new IllegalArgumentException("Boolean required");}
  else if("choice".equals(kind)){String[] allowed=item.getStringArray("values");if(allowed==null||!Arrays.asList(allowed).contains(value))throw new IllegalArgumentException("Unsupported choice");}
  else if(!"action".equals(kind))throw new IllegalArgumentException("Read-only control");
  apply(key,value);getContext().getContentResolver().notifyChange(Uri.parse("content://"+getContext().getPackageName()+".launcher"),null);return snapshot();
 }
 private String s(int id){return getContext().getString(id);}
 private Bundle item(String key,String part,int label,String value,String kind){Bundle b=new Bundle();b.putString("key",key);b.putString("part",part);b.putString("label",s(label));b.putString("value",value==null||value.isEmpty()?"-":value);b.putString("kind",kind);return b;}
 private Bundle toggle(String key,String part,int label,boolean on){Bundle b=item(key,part,label,s(on?R.string.cx_on:R.string.cx_off),"toggle");b.putBoolean("on",on);return b;}
 private Bundle choice(String key,String part,int label,String selected,String[] values,String[] labels){int at=Arrays.asList(values).indexOf(selected);Bundle b=item(key,part,label,at<0?"-":labels[at],"choice");b.putString("selected",selected);b.putStringArray("values",values);b.putStringArray("labels",labels);return b;}
 private Bundle launch(String key,String part,int label,String value,String target){Bundle b=item(key,part,label,value,"launch");b.putString("target",target);return b;}
 private Bundle restart(Bundle b){b.putBoolean("restart",true);return b;}
 private void finish(Bundle row,String caption,String help,String mark,boolean restart){row.putString("caption",caption);row.putString("help",help);row.putString("mark",mark);row.putBoolean("restart",restart);}
 private static final int[] LEVEL_TEXTS={R.string.kt_level_safe,R.string.kt_level_last_resort,R.string.kt_level_risky};
 /** The app's Explain text, as plain text: what, why, the risk level, the default and where it is set. */
 private String doc(Tweak t){StringBuilder b=new StringBuilder();b.append(s(R.string.kt_doc_what)).append('\n').append(s(t.what)).append("\n\n").append(s(R.string.kt_doc_why)).append('\n').append(s(t.why)).append("\n\n");
  if(t.level>=Tweak.SAFE&&t.level<=Tweak.RISKY)b.append(s(LEVEL_TEXTS[t.level-Tweak.SAFE])).append("\n\n");
  String def=SystemProperties.get(t.defaultProp(),"");if(!def.isEmpty())b.append(getContext().getString(R.string.kt_doc_default,t.kind==Tweak.AXES?s(R.string.kt_stick_normal):label(t,def))).append('\n');
  if(t.once)b.append(s(R.string.kt_once)).append('\n');
  b.append(getContext().getString(t.atBoot?R.string.kt_doc_boot_option:t.systemSetting?R.string.kt_doc_property:R.string.kt_doc_file,t.file));return b.toString();}
 
 private List<Tweak> available(){List<Tweak> result=new ArrayList<>();for(Tweaks.Category category:Tweaks.all())for(Tweak tweak:category.tweaks)if(tweak.availableOnKernel(System.getProperty("os.version",""))&&(tweak.requiredNode==null||new java.io.File(tweak.requiredNode).exists())&&!SystemProperties.get(tweak.defaultProp(),"").isEmpty())result.add(tweak);return result;}
 static String direct(Tweak t){if(t.atBoot||t.key.equals("zram_size")||!t.file.startsWith("/sys/")&&!t.file.startsWith("/proc/"))return "";try(java.io.BufferedReader reader=new java.io.BufferedReader(new java.io.FileReader(t.file))){String line=reader.readLine();if(line==null)return "";line=line.trim();int left=line.indexOf('['),right=line.indexOf(']');return left>=0&&right>left?line.substring(left+1,right):line;}catch(java.io.IOException|SecurityException e){return "";}}
 private String current(Tweak t){String value=direct(t);if(value.isEmpty())value=t.kind==Tweak.SWITCH&&t.atBoot?SystemProperties.get("sys.andr36oid.ktb."+t.key,"false"):SystemProperties.get(t.currentProp(),"");if(value.isEmpty())value=SystemProperties.get(t.defaultProp(),"");if(Arrays.asList(t.values).contains("0")&&Arrays.asList(t.values).contains("1")){if(value.equals("Y"))value="1";else if(value.equals("N"))value="0";}return value;}
 private String label(Tweak t,String value){
  if(t.kind==Tweak.AXES)return Tweaks.axesLabel(getContext(),value,SystemProperties.get(t.defaultProp(),""));if(t.kind==Tweak.STICKS)return Tweaks.sticksLabel(getContext(),value,SystemProperties.get(t.defaultProp(),""));
  if(t.key.equals("swappiness"))return getContext().getString(R.string.cx_swap_value,value);
  if(t.key.equals("cache_pressure"))return value+" %";
  if(t.key.equals("cma_size")&&value.equals("default")){String base=SystemProperties.get(t.defaultProp(),"");String size=base.isEmpty()||base.equals("default")?"128":base;return getContext().getString(R.string.kt_cma_default,getContext().getString(R.string.kt_unit_mb,size));}
  if(t.key.equals("storage")){if(value.equals("sdcardfs"))return s(R.string.cx_sdcardfs);if(value.equals("fuse"))return s(R.string.cx_fuse);}
  return t.label(getContext(),value).replaceAll("(?<=\\d)%"," %");
 }
 private Bundle snapshot(){return snapshot(false);}
 // A tile read must expose the same controls, including the board-dependent stick swap.
 // Only the two large option lists (and the card scan for profiles) wait for a page open.
 private Bundle snapshot(boolean tilesOnly){Bundle out=new Bundle();List<Tweak> supported=available();if(supported.isEmpty())return out;boolean single=KernelTweaksFragment.singleHelperAvailable();
  String paused=SystemProperties.get("persist.andr36oid.kt.paused","");boolean enabled=!"1".equals(paused)&&!"crash".equals(paused);out.putBundle("kernel_tweaks",item("kernel_tweaks","kernel",R.string.cx_tweaks,s(enabled?R.string.cx_on:R.string.cx_off),"page"));
  int saved=0;for(Tweak t:supported)if(!SystemProperties.get(t.prop(),"").isEmpty())saved++;Bundle profiles=item("kernel_profiles","kernel",R.string.cx_profiles,getContext().getResources().getQuantityString(R.plurals.cx_saved,saved,saved),"page");profiles.putString("target","kernel_profiles");profiles.putString("short_value",getContext().getResources().getQuantityString(R.plurals.cx_saved_short,saved,saved));out.putBundle("kernel_profiles",profiles);
  ArrayList<Bundle> rows=new ArrayList<>();
  // owner 2026-12-14: every tweak changes here, with its explanation and its risk dot; nothing opens the app
  Bundle use=toggle("kernel_enabled","kernel",R.string.kt_use,enabled);use.putString("help",s("crash".equals(paused)?R.string.kt_paused_crash:R.string.kt_use_off));rows.add(use);
  String storageNext=null;for(Tweak t:supported)if(t.key.equals("storage")){String want=SystemProperties.get(t.prop(),"");storageNext=want.isEmpty()?current(t):want;}
  for(Tweaks.Category category:Tweaks.all())for(Tweak t:category.tweaks)if(supported.stream().anyMatch(candidate->candidate.key.equals(t.key))){
   if(tilesOnly&&!Tweaks.XY_SWAP.equals(t.key))continue;
   String now=current(t),want=SystemProperties.get(t.prop(),"");String selected=t.atBoot&&enabled&&!want.isEmpty()?want:now;
   String part="kernel."+category.title,caption=s(category.title),help=doc(t),mark="level:"+t.level;boolean restart=t.atBoot; // a boot-time tweak always needs a restart, the first change included
   if(Tweaks.XY_SWAP.equals(t.key)){
    String shown=!enabled&&!want.isEmpty()?want:now;
    int mask=Tweaks.xyMask(shown);
    String summary=enabled?label(t,shown):getContext().getString(R.string.kt_paused_value,label(t,shown));
    Bundle tile=item(t.key,"buttons",t.title,summary,"page");
    tile.putString("help",help);
    out.putBundle(t.key,tile);
    ArrayList<Bundle> sides=new ArrayList<>();
    for(int side=0;side<2;side++){
     int title=side==0?R.string.kt_stick_sens_left_title:R.string.kt_stick_sens_right_title;
     Bundle row=toggle("tweak_"+t.key+"#"+side,part,title,(mask&(1<<side))!=0);
     if(!enabled)row.putString("value",getContext().getString(R.string.kt_paused_value,row.getString("value")));
     finish(row,caption,help,mark,restart);
     sides.add(row);
     Bundle full=new Bundle(row);
     full.putString("label",s(t.title)+" - "+s(title));
     rows.add(full);
    }
    out.putParcelableArrayList("page."+t.key,sides);
    continue;
   }
   if(t.kind==Tweak.AXES){
    boolean[] def=Tweaks.axes(SystemProperties.get(t.defaultProp(),"")),cur=Tweaks.axes(selected);if(def==null||cur==null)continue;
    for(int n=0;n<Tweaks.AXIS_NAMES.length;n++){Bundle row=toggle("tweak_"+t.key+"#"+n,part,t.title,cur[n]!=def[n]);row.putString("label",s(t.title)+" - "+s(Tweaks.AXIS_NAMES[n]));row.putString("value",s(cur[n]!=def[n]?R.string.kt_axis_flipped:R.string.kt_stick_normal));finish(row,caption,help,mark,restart);rows.add(row);}
    continue;
   }
   if(t.kind==Tweak.STICKS){
    int[] v=Tweaks.sticks(selected);if(v==null)v=Tweaks.sticks(SystemProperties.get(t.defaultProp(),""));if(v==null)continue;
    for(int side=0;side<2;side++){String[] values=t.values.clone(),labels=new String[values.length];for(int n=0;n<labels.length;n++)labels[n]=getContext().getString(R.string.kt_unit_percent,values[n]);
     Bundle row=choice("tweak_"+t.key+"#"+side,part,side==0?R.string.kt_stick_sens_left_title:R.string.kt_stick_sens_right_title,Integer.toString(v[side]),values,labels);finish(row,caption,help,mark,restart);rows.add(row);}
    continue;
   }
   Bundle row;
   if(t.key.equals("fuse")&&"fuse".equals(storageNext)){row=item("tweak_"+t.key,part,t.title,label(t,"on"),"info");}
   else{ArrayList<String> offered=new ArrayList<>(Arrays.asList(t.values));if(!offered.contains(selected))offered.add(selected);String[] values=offered.toArray(new String[0]),labels=new String[values.length],confirms=new String[values.length];
    for(int n=0;n<labels.length;n++){labels[n]=label(t,values[n]);confirms[n]=t.warning(values[n],selected)!=0?s(t.confirm):"";}
    row=choice("tweak_"+t.key,part,t.title,selected,values,labels);row.putStringArray("confirms",confirms);row.putBoolean("danger",t.level==Tweak.RISKY);}
   row.putString("value",label(t,selected));finish(row,caption,help,mark,restart);rows.add(row);
  }
  if(tilesOnly){out.putBoolean("deferred_kernel_pages",true);return out;}
  out.putParcelableArrayList("page.kernel_tweaks",rows);out.putParcelableArrayList("page.kernel_profiles",profileRows(supported));return out;
 }
 private void apply(String key,String value){
  if(key.equals("profile_export")){try{lastExport=Profiles.export(s(R.string.kt_profile_readme));}catch(java.io.IOException e){lastExport="";throw new IllegalStateException(e);}return;}
  if(key.startsWith("profile_apply#")){applyProfile(key.substring(14));return;}
  if(key.equals("kernel_enabled")){SystemProperties.set("persist.andr36oid.kt.paused","1".equals(value)?"0":"1");KernelTweaksFragment.requestChange(null);return;}
  String base=key,sub=null;int hash=key.indexOf('#');if(hash>0){base=key.substring(0,hash);sub=key.substring(hash+1);}
  for(Tweak t:available())if(base.equals("tweak_"+t.key)){
   String next;
   if(Tweaks.XY_SWAP.equals(t.key)){
    if(!"0".equals(sub)&&!"1".equals(sub))throw new IllegalArgumentException("Invalid stick");
    int bit="0".equals(sub)?1:2;
    // Merge with the last request even if the kernel helper has not applied it yet.
    // Clearing the last bit stores an empty property while sysfs may still show the old bit.
    int mask=Tweaks.xyMask(SystemProperties.get(t.prop(),""));
    next=Integer.toString("1".equals(value)?(mask|bit):(mask&~bit));
   }
   else if(t.kind==Tweak.AXES){boolean[] def=Tweaks.axes(SystemProperties.get(t.defaultProp(),"")),cur=Tweaks.axes(wanted(t));if(def==null||cur==null||sub==null)throw new IllegalArgumentException("Unavailable axis");int n=Integer.parseInt(sub);cur[n]="1".equals(value)?!def[n]:def[n];next=Tweaks.axesValue(cur);}
   else if(t.kind==Tweak.STICKS){int[] v=Tweaks.sticks(wanted(t));if(v==null)v=Tweaks.sticks(SystemProperties.get(t.defaultProp(),""));if(v==null||sub==null||!Arrays.asList(t.values).contains(value))throw new IllegalArgumentException("Unavailable stick");v[Integer.parseInt(sub)]=Integer.parseInt(value);next=Tweaks.sticksValue(v[0],v[1]);}
   else{if(!Arrays.asList(t.values).contains(value)){if(value.equals(current(t)))return;throw new IllegalArgumentException("Unsupported tweak choice");}next=value;}
   String def=SystemProperties.get(t.defaultProp(),"");SystemProperties.set(t.prop(),next.equals(def)&&!"sleep_type".equals(t.key)?"":next);KernelTweaksFragment.requestChange(t.key);return;}
  throw new IllegalArgumentException("Unavailable tweak");
 }
 // ---- profiles in Yasaburo (owner 2026-12-14: nothing opens the app). The card scan runs the helper, so it is kept a minute.
 private static String lastExport="";private static Profiles.Scan scan;private static long scannedAt;
 private Profiles.Scan scan(List<Tweak> supported){long now=android.os.SystemClock.elapsedRealtime();if(scan==null||now-scannedAt>60_000){try{scan=Profiles.scan(supported);}catch(java.io.IOException e){scan=null;}scannedAt=now;}return scan;}
 private java.util.Map<Tweak,String> saved(List<Tweak> supported){java.util.Map<Tweak,String> m=new java.util.LinkedHashMap<>();for(Tweak t:supported)m.put(t,SystemProperties.get(t.prop(),""));return m;}
 private java.util.Map<Tweak,String> defaults(List<Tweak> supported){java.util.Map<Tweak,String> m=new java.util.LinkedHashMap<>();for(Tweak t:supported)m.put(t,SystemProperties.get(t.defaultProp(),""));return m;}
 private ArrayList<Bundle> profileRows(List<Tweak> supported){
  ArrayList<Bundle> rows=new ArrayList<>();
  Bundle export=item("profile_export","profiles",R.string.kt_profile_export,lastExport.isEmpty()?s(R.string.kt_profile_export_summary):getContext().getString(R.string.kt_profile_saved,lastExport),"action");export.putString("help",s(R.string.kt_profile_export_summary));export.putString("caption",s(R.string.cx_profiles));rows.add(export);
  Profiles.Scan found=scan(supported);
  if(found==null||found.entries.isEmpty()){Bundle none=item("profile_none","profiles",R.string.kt_profile_import,s(R.string.kt_profile_none),"info");none.putString("caption",s(R.string.cx_profiles));rows.add(none);return rows;}
  java.util.Map<Tweak,String> saved=saved(supported),defaults=defaults(supported);
  for(int i=0;i<found.entries.size();i++){Profiles.Entry entry=found.entries.get(i);ProfileSelection all=new ProfileSelection(entry.profile,saved,defaults);
   String name=entry.builtin?getContext().getString(R.string.kt_profile_recommended,entry.name):entry.name;
   ProfileSelection safe=new ProfileSelection(entry.profile,saved,defaults);safe.safeOnly();
   int safeCount=0;boolean risky=false;for(Tweak t:all.changes.keySet()){if(t.level==Tweak.SAFE)safeCount++;else risky=true;}
   Bundle row=item("profile_apply#"+i+"#all","profiles",R.string.kt_profile_import,"",all.changes.isEmpty()?"info":"action");row.putString("label",name);
   row.putString("value",getContext().getResources().getQuantityString(R.plurals.cx_saved_short,all.changes.size(),all.changes.size()));
   row.putString("confirm",explain(entry,found.console,all.changes,saved,defaults));row.putString("confirm_title",name);row.putBoolean("danger",risky);row.putString("caption",s(R.string.cx_profiles));rows.add(row);
   if(risky&&safeCount>0){Bundle only=item("profile_apply#"+i+"#safe","profiles",R.string.kt_profile_safe_only,"","action");only.putString("label",name+" - "+s(R.string.kt_profile_safe_only));
    java.util.Map<Tweak,String> safeChanges=new java.util.LinkedHashMap<>();for(java.util.Map.Entry<Tweak,String> c:all.changes.entrySet())if(c.getKey().level==Tweak.SAFE)safeChanges.put(c.getKey(),c.getValue());
    only.putString("value",getContext().getResources().getQuantityString(R.plurals.cx_saved_short,safeCount,safeCount));only.putString("confirm",explain(entry,found.console,safeChanges,saved,defaults));only.putString("confirm_title",name);only.putString("caption",s(R.string.cx_profiles));rows.add(only);}
  }
  return rows;
 }
 /** The app's own preview text: console differences, then each change with its risk level. */
 private String explain(Profiles.Entry entry,Profile console,java.util.Map<Tweak,String> changes,java.util.Map<Tweak,String> saved,java.util.Map<Tweak,String> defaults){
  StringBuilder b=new StringBuilder();List<String> differences=entry.profile.differences(console.identity);
  if(!differences.isEmpty()){b.append(s(R.string.kt_profile_mismatch)).append('\n');int[] titles={R.string.kt_profile_model,R.string.kt_profile_compatible,R.string.kt_profile_boot,R.string.kt_profile_version,R.string.kt_profile_panel};
   for(int i=0;i<Profile.IDENTITY.length;i++)if(differences.contains(Profile.IDENTITY[i]))b.append(getContext().getString(R.string.kt_profile_change,s(titles[i]),console.identity.getOrDefault(Profile.IDENTITY[i],""),entry.profile.identity.getOrDefault(Profile.IDENTITY[i],""))).append('\n');b.append('\n');}
  if(changes.isEmpty())b.append(s(R.string.kt_profile_no_changes)).append('\n');
  for(java.util.Map.Entry<Tweak,String> c:changes.entrySet()){Tweak t=c.getKey();b.append(getContext().getString(R.string.kt_profile_change,s(t.title),label(t,ProfileSelection.value(t,saved,defaults)),label(t,c.getValue()))).append('\n').append(s(LEVEL_TEXTS[t.level-Tweak.SAFE])).append("\n\n");}
  if(!entry.profile.unknown.isEmpty())b.append(getContext().getString(R.string.kt_profile_unknown,String.join(", ",entry.profile.unknown))).append('\n');
  if(!entry.profile.invalid.isEmpty())b.append(getContext().getString(R.string.kt_profile_invalid,String.join(", ",entry.profile.invalid))).append('\n');
  b.append(s(R.string.kt_profile_keep));return b.toString();
 }
 /** Applies a profile as the app's Apply does: only what still differs and is still allowed, then the helper. */
 private void applyProfile(String which){
  String[] parts=which.split("#");List<Tweak> supported=available();Profiles.Scan found=scan(supported);
  int i=Integer.parseInt(parts[0]);if(found==null||i<0||i>=found.entries.size())throw new IllegalArgumentException("Profile gone");
  java.util.Map<Tweak,String> saved=saved(supported),defaults=defaults(supported);ProfileSelection selection=new ProfileSelection(found.entries.get(i).profile,saved,defaults);
  if(parts.length>1&&parts[1].equals("safe"))selection.safeOnly();
  ProfileSelection.Result result=selection.result(saved,defaults);if(!result.valid)throw new IllegalStateException("Profile needs a change it cannot make");
  for(java.util.Map.Entry<Tweak,String> c:result.values.entrySet())SystemProperties.set(c.getKey().prop(),c.getValue());
  KernelTweaksFragment.requestChange(null);scan=null;
 }

 /** The value saved for the next change: what was asked for, else what runs now. */
 private String wanted(Tweak t){String want=SystemProperties.get(t.prop(),"");return want.isEmpty()?current(t):want;}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

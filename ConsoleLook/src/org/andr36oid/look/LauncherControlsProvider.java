package org.andr36oid.look;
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
  Bundle out=new Bundle();out.putString("update_status",UpdateStatus.read(getContext()));String[] values={"lineage","retro","orbit","signal","cartridge","xp"};String[] labels={s(R.string.cx_lineage),s(R.string.cx_retro),s(R.string.cx_orbit),s(R.string.cx_signal),s(R.string.cx_cartridge),s(R.string.cx_xp)};
  out.putBundle("boot_animation",restart(choice("boot_animation","boot",R.string.cx_animation,Looks.bootAnimation(),values,labels)));
  out.putBundle("boot_progress",restart(toggle("boot_progress","boot",R.string.cx_progress,Looks.bootFlag(Looks.BOOT_PROGRESS_PROP))));
  out.putBundle("boot_details",restart(toggle("boot_details","boot",R.string.cx_details,Looks.bootFlag(Looks.BOOT_DETAILS_PROP))));
  if(Looks.bootLogAvailable(getContext()))out.putBundle("boot_log",restart(toggle("boot_log","boot",R.string.cx_log,Looks.bootLogOn())));
  List<Looks.Accent> accents=Looks.accents(getContext());String[] packages=new String[accents.size()+1],names=new String[packages.length];packages[0]="";names[0]=s(R.string.cx_default);for(int n=0;n<accents.size();n++){packages[n+1]=accents.get(n).pkg;names[n+1]=accents.get(n).label;}
  Bundle theme=choice("theme","appearance",R.string.cx_theme,Looks.currentAccent(getContext()),packages,names);
  // The launcher shows each choice with its colour: read from the accent package itself, nothing kept here.
  String[] swatches=new String[packages.length];for(int n=0;n<packages.length;n++)swatches[n]=accentSwatch(packages[n]);theme.putStringArray("marks",swatches);
  out.putBundle("theme",theme);
  boolean enabled=Settings.System.getInt(getContext().getContentResolver(),Settings.System.SOUND_EFFECTS_ENABLED,1)!=0;
  out.putBundle("ui_sounds",item("ui_sounds","output",R.string.cx_sounds,enabled?s(Looks.retroSoundsOn()?R.string.cx_retro:R.string.cx_android):s(R.string.cx_off),"page"));
  ArrayList<Bundle> sound=new ArrayList<>();sound.add(toggle("sounds_enabled","output",R.string.cx_enabled,enabled));
  if(Looks.retroSoundsInstalled())sound.add(choice("sounds_style","output",R.string.cx_style,Looks.retroSoundsOn()?"retro":"android",new String[]{"android","retro"},new String[]{s(R.string.cx_android),s(R.string.cx_retro)}));
  out.putParcelableArrayList("page.ui_sounds",sound);return out;
 }
 /** "swatch:#rrggbb" of an accent package's dark-theme accent colour; "" when it cannot be read (the default has no package). */
 private String accentSwatch(String pkg){
  if(pkg==null||pkg.isEmpty())return "";
  try{android.content.res.Resources res=getContext().getPackageManager().getResourcesForApplication(pkg);
   for(String name:new String[]{"accent_device_default_dark","accent_device_default_light"}){int id=res.getIdentifier(name,"color",pkg);if(id!=0)return String.format(java.util.Locale.US,"swatch:#%06x",res.getColor(id,null)&0xffffff);}
  }catch(android.content.pm.PackageManager.NameNotFoundException|RuntimeException unreadable){}
  return "";
 }
 private void apply(String key,String value){boolean on="1".equals(value);switch(key){
  case "theme":Looks.setAccent(getContext(),value);break;
  case "sounds_style":Looks.setRetroSounds(getContext(),"retro".equals(value));break;
  case "sounds_enabled":Settings.System.putInt(getContext().getContentResolver(),Settings.System.SOUND_EFFECTS_ENABLED,on?1:0);break;
  case "boot_animation":Looks.setBootAnimation(value);break;
  case "boot_progress":Looks.setBootFlag(Looks.BOOT_PROGRESS_PROP,on);break;
  case "boot_details":Looks.setBootFlag(Looks.BOOT_DETAILS_PROP,on);break;
  case "boot_log":if(!Looks.setBootLog(getContext(),on))throw new IllegalStateException("Boot log request rejected");break;
  default:throw new IllegalArgumentException("Unsupported control");
 }}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

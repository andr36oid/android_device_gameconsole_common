package org.andr36oid.report;
import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.os.*;
import android.provider.Settings;
import java.util.*;

/** Signature-only value surface. All mutations remain in this app's existing implementation. */
public final class LauncherControlsProvider extends ContentProvider {
 public boolean onCreate(){return true;}
 private static final java.io.File LATEST=new java.io.File("/data/misc/andr36oid-report/latest.zip");
 private static String readStatusLine(){try{byte[] b=java.nio.file.Files.readAllBytes(new java.io.File("/data/misc/andr36oid-report/status").toPath());return new String(b,java.nio.charset.StandardCharsets.UTF_8).trim();}catch(java.io.IOException e){return "";}}
 /** The newest report, read only, for Remote Control (DEVICE_POWER, like the calls). */
 @Override public ParcelFileDescriptor openFile(Uri uri,String mode)throws java.io.FileNotFoundException{
  getContext().enforceCallingOrSelfPermission("android.permission.DEVICE_POWER","Platform console controls only");
  if(!"/latest.zip".equals(uri.getPath())||!"r".equals(mode))throw new java.io.FileNotFoundException(uri.toString());
  return ParcelFileDescriptor.open(LATEST,ParcelFileDescriptor.MODE_READ_ONLY);
 }
 public Bundle call(String method,String key,Bundle extras){
  getContext().enforceCallingOrSelfPermission("android.permission.DEVICE_POWER","Platform console controls only");
  long identity=Binder.clearCallingIdentity();try{return perform(method,key,extras);}finally{Binder.restoreCallingIdentity(identity);}
 }
 private Bundle perform(String method,String key,Bundle extras){
  // Remote Control's problem report download (2026-12-13): start one, follow it, then openFile latest.zip
  if("report-start".equals(method)){Bundle b=new Bundle();b.putBoolean("started",!Reporter.serviceRunning()&&Reporter.start(extras==null?"":extras.getString("note","")));return b;}
  if("report-status".equals(method)){Bundle b=new Bundle();b.putBoolean("running",Reporter.serviceRunning());b.putString("status",readStatusLine());b.putBoolean("file",LATEST.isFile());return b;}
  if("changed".equals(method)){getContext().getContentResolver().notifyChange(Uri.parse("content://"+getContext().getPackageName()+".launcher"),null);return Bundle.EMPTY;}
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
  Bundle out=new Bundle();Reporter.Status status=Reporter.readStatus();String value,shortValue=null;
  if(Reporter.serviceRunning())value=s(R.string.cx_collecting);
  else if(status.state==Reporter.DONE){
   long time=new java.io.File(status.text).lastModified();
   if(time<=0)time=new java.io.File("/data/misc/andr36oid-report/status").lastModified();
   if(time>0){
    String date=new java.text.SimpleDateFormat("d MMM",java.util.Locale.getDefault()).format(new java.util.Date(time));
    value=getContext().getString(R.string.cx_last_saved,date);
    shortValue=getContext().getString(R.string.cx_last_saved_short,date);
   }else value=s(R.string.cx_none);
  }else{
   value=s(status.state==Reporter.FAILED?R.string.cx_failed:R.string.cx_none);
   if(status.state==Reporter.FAILED)shortValue=s(R.string.cx_failed_short);
  }
  Bundle report=launch("problem_report","tools",R.string.cx_report,value,".ReportActivity");
  if(shortValue!=null)report.putString("short_value",shortValue);
  out.putBundle("problem_report",report);return out;
 }

 private void apply(String key,String value){throw new IllegalArgumentException("Use the report procedure");}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

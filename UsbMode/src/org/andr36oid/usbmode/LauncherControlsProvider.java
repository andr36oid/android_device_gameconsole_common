package org.andr36oid.usbmode;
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
 
 private Bundle shortcut(String id,int label,String value,String role){Bundle row=launch(id,"devices",label,value,".UsbDriveActivity");row.putString("extra_name",UsbFunctionsActivity.EXTRA_PRESET);row.putString("extra_value",role);return row;}
 private Bundle snapshot(){Bundle out=new Bundle();UsbMode mode=new UsbMode(getContext());if(!mode.isSupported())return out;out.putBundle("usb_mode",launch("usb_mode","mode",R.string.cx_mode,s(mode.isDevice()?R.string.cx_device:R.string.cx_host),".UsbModeActivity"));int active=UsbDeviceControl.functions();boolean sharing="sharing".equals(UsbDriveControl.state());out.putBundle("usb_drive",shortcut("usb_drive",R.string.cx_drive,s(sharing&&(active&UsbFunctions.STORAGE)!=0?R.string.cx_sharing:R.string.cx_not_sharing),"drive"));out.putBundle("usb_pad",shortcut("usb_pad",R.string.cx_pad,s(sharing&&(active&UsbFunctions.CONTROLLERS)!=0?R.string.cx_on:R.string.cx_off),"game"));out.putBundle("usb_mouse",shortcut("usb_mouse",R.string.cx_input,s(sharing&&(active&(UsbFunctions.KEYBOARD|UsbFunctions.MOUSE))!=0?R.string.cx_on:R.string.cx_off),"input"));return out;}
 private void apply(String key,String value){throw new IllegalArgumentException("Use the owner's cable, Wi-Fi and drive admission flow");}

 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}
 public String getType(Uri u){return null;}
 public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}
 public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}
 public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

package org.andr36oid.guide;
import android.content.*;import android.database.Cursor;import android.net.Uri;import android.os.*;
/** The guide and Settings share the system uid; callers cannot choose an arbitrary fragment. */
public final class LauncherConsoleProvider extends ContentProvider {
 public boolean onCreate(){return true;}
 public Bundle call(String method,String arg,Bundle extras){
  getContext().enforceCallingOrSelfPermission("android.permission.DEVICE_POWER","Platform console details only");
  if(!"console_details".equals(method))throw new IllegalArgumentException("Unsupported guide action");
  long identity=Binder.clearCallingIdentity();try{getContext().startActivity(new Intent().setClassName("com.android.settings","com.android.settings.SubSettings").putExtra(":settings:show_fragment","com.android.settings.deviceinfo.consoledetails.ConsoleDetailsFragment").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));return Bundle.EMPTY;}finally{Binder.restoreCallingIdentity(identity);}
 }
 public Cursor query(Uri u,String[] p,String s,String[] a,String o){return null;}public String getType(Uri u){return null;}public Uri insert(Uri u,ContentValues v){throw new UnsupportedOperationException();}public int delete(Uri u,String s,String[] a){throw new UnsupportedOperationException();}public int update(Uri u,ContentValues v,String s,String[] a){throw new UnsupportedOperationException();}
}

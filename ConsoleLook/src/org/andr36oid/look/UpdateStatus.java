package org.andr36oid.look;

import android.content.Context;
import android.os.Bundle;
import android.os.SystemClock;
import java.io.File;
import java.util.List;

/** Read-only cached status, using the installed Updater's exact variant/channel parser. */
final class UpdateStatus {
 private static long checked=-5000;
 private static String cached;
 static synchronized String read(Context context){
  long now=SystemClock.elapsedRealtime();if(cached!=null&&now-checked<5000)return cached;checked=now;
  try{
   Context updater=context.createPackageContext("org.lineageos.updater",Context.CONTEXT_INCLUDE_CODE|Context.CONTEXT_IGNORE_SECURITY);
   File list=new File(updater.getCacheDir(),"updates.json");
   if(!list.isFile()){cached=context.getString(R.string.cx_update_unchecked);return cached;}
   // Refresh cross-process preferences before the owner's parser chooses its channel.
   updater.getSharedPreferences("org.lineageos.updater_preferences",Context.MODE_MULTI_PROCESS);
   Class<?> utils=updater.getClassLoader().loadClass("org.lineageos.updater.misc.Utils");
   List<?> updates=(List<?>)utils.getMethod("parseJson",Context.class,File.class,boolean.class).invoke(null,updater,list,true);
   cached=context.getString(updates.isEmpty()?R.string.cx_update_current:R.string.cx_update_ready);
  }catch(Exception|LinkageError error){cached=context.getString(R.string.cx_update_open);}
  return cached;
 }
}

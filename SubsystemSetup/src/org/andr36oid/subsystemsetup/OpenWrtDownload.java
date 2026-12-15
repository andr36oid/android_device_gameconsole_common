package org.andr36oid.subsystemsetup;

import android.app.DownloadManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.net.Uri;
import java.io.*;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.zip.GZIPInputStream;

/** Pinned public R36S release. Only its root is imported; no card image is written. */
final class OpenWrtDownload {
    static final String VERSION="0.4.0-beta2";
    static final long DOWNLOAD_BYTES=83384350L,ROOT_BYTES=73199616L,ROOT_OFFSET=134217728L;
    static final String URL="https://github.com/itskenny0/openwrt-rk3326/releases/download/v0.4.0-beta2/openwrt-rk3326-generic-gameconsole_r36s-squashfs-sdcard.img.gz";
    static final String DOWNLOAD_SHA="27c49d2f17c4070aee052446ce2a7702fe19a89f8b67c9a0d776291b89ff95fa";
    static final String ROOT_SHA="246f4efb15ac4df14f9182f859ed3be6bac66792fded515847a7211436ee3e66";
    static final long REQUIRED=DOWNLOAD_BYTES+ROOT_BYTES*2+(64L<<20);
    private final Context context;
    private final SharedPreferences prefs;
    OpenWrtDownload(Context context){this.context=context.getApplicationContext();prefs=context.getSharedPreferences("openwrt_download",Context.MODE_PRIVATE);}
    boolean active(){return !prefs.getString("phase","").isEmpty();}
    static boolean squashfsAvailable(){try{return new String(Files.readAllBytes(new File("/proc/filesystems").toPath()),"US-ASCII").contains("squashfs");}catch(IOException e){return false;}}
    String start(){
        if(active())return "busy";
        if(!squashfsAvailable())return "openwrt_prepared_root";
        if(context.getCacheDir().getUsableSpace()<REQUIRED)return "no_space";
        try{
            File directory=context.getExternalFilesDir("openwrt");if(directory==null)return "card_unavailable";
            if(!directory.isDirectory()&&!directory.mkdirs())return "io_error";
            File target=new File(directory,"r36s-"+VERSION+"-"+java.util.UUID.randomUUID()+".img.gz");
            DownloadManager manager=context.getSystemService(DownloadManager.class);if(manager==null)return "download";
            long id=manager.enqueue(new DownloadManager.Request(Uri.parse(URL)).setDestinationUri(Uri.fromFile(target)).setTitle("OpenWrt "+VERSION).setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE).setAllowedOverMetered(true));
            prefs.edit().putLong("id",id).putString("archive",target.getAbsolutePath()).putString("phase","download").commit();return "";
        }catch(RuntimeException e){return "download";}
    }
    ReleaseUpdate.State poll(){
        ReleaseUpdate.State state=new ReleaseUpdate.State();state.distribution="openwrt";state.version=VERSION;
        String phase=prefs.getString("phase","");if(phase.isEmpty())return state;state.active=true;
        try{
            if(phase.equals("download")){
                state.step=ReleaseUpdate.DOWNLOADING;state.cancellable=true;state.total=DOWNLOAD_BYTES;
                DownloadManager manager=context.getSystemService(DownloadManager.class);if(manager==null)throw new IOException("download");
                try(Cursor cursor=manager.query(new DownloadManager.Query().setFilterById(prefs.getLong("id",-1)))){
                    if(cursor==null||!cursor.moveToFirst())throw new IOException("download");
                    state.done=cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR));
                    int status=cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
                    if(status==DownloadManager.STATUS_FAILED)throw new IOException("download");
                    if(status==DownloadManager.STATUS_SUCCESSFUL)prefs.edit().putString("phase","extract").commit();
                }
            }else if(phase.equals("extract")){
                state.step=ReleaseUpdate.CHECKING;
                File archive=new File(prefs.getString("archive",""));if(archive.length()!=DOWNLOAD_BYTES||!sha(archive).equals(DOWNLOAD_SHA))throw new IOException("download_hash");
                File partial=new File(context.getCacheDir(),"openwrt-r36s.partial"),root=new File(context.getCacheDir(),"openwrt-r36s-"+VERSION+".sqsh");
                extractRoot(archive,partial);Files.move(partial.toPath(),root.toPath(),java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                String token=SubsystemBackend.importContainer(context,root,"openwrt",VERSION,"OpenWrt "+VERSION);
                prefs.edit().putString("phase","import").putString("token",token).putString("root",root.getAbsolutePath()).commit();
                if(!SubsystemBackend.set(SubsystemSetupActivity.P+"container_edit",token)||!SubsystemBackend.set(SubsystemBackend.REQUEST,"select"))throw new IOException("busy");
            }else if(phase.equals("import")){
                state.step=ReleaseUpdate.WRITING;
                if(prefs.getString("token","").equals(SubsystemBackend.get(SubsystemSetupActivity.P+"bg_done_token"))){
                    if(!"0".equals(SubsystemBackend.get(SubsystemSetupActivity.P+"bg_error")))throw new IOException("setup_failed");
                    prefs.edit().putString("phase","done").commit();cleanup();
                }
            }else{state.finished=true;state.success=phase.equals("done");state.step=ReleaseUpdate.FINISHING;state.error=prefs.getString("error","");}
        }catch(IOException|RuntimeException error){String reason=error.getMessage();if(reason==null||reason.length()>64)reason="io_error";prefs.edit().putString("phase","failed").putString("error",reason).commit();state.finished=true;state.success=false;state.error=reason;}
        return state;
    }
    static void extractRoot(File archive,File output)throws IOException{
        try(InputStream stream=new GZIPInputStream(new BufferedInputStream(new FileInputStream(archive),131072));FileOutputStream out=new FileOutputStream(output)){
            byte[] buffer=new byte[131072];long remaining=ROOT_OFFSET;
            while(remaining>0){int n=stream.read(buffer,0,(int)Math.min(buffer.length,remaining));if(n<0)throw new IOException("image_hash");remaining-=n;}
            remaining=ROOT_BYTES;while(remaining>0){int n=stream.read(buffer,0,(int)Math.min(buffer.length,remaining));if(n<0)throw new IOException("image_hash");out.write(buffer,0,n);remaining-=n;}out.getFD().sync();
        }catch(IOException error){output.delete();throw error;}
        if(!sha(output).equals(ROOT_SHA)){output.delete();throw new IOException("image_hash");}
    }
    private static String sha(File file)throws IOException{
        try{MessageDigest hash=MessageDigest.getInstance("SHA-256");try(InputStream in=new FileInputStream(file)){byte[] buffer=new byte[131072];int n;while((n=in.read(buffer))>=0)if(n>0)hash.update(buffer,0,n);}StringBuilder text=new StringBuilder();for(byte value:hash.digest())text.append(String.format(java.util.Locale.ROOT,"%02x",value));return text.toString();}
        catch(java.security.NoSuchAlgorithmException e){throw new IOException(e);}
    }
    void cancel(){if(prefs.getString("phase","").equals("download")){cleanup();prefs.edit().clear().commit();}}
    void acknowledge(){String phase=prefs.getString("phase","");if(phase.equals("done")||phase.equals("failed")){cleanup();prefs.edit().clear().commit();}}
    private void cleanup(){DownloadManager manager=context.getSystemService(DownloadManager.class);if(manager!=null&&prefs.contains("id"))try{manager.remove(prefs.getLong("id",-1));}catch(RuntimeException ignored){}String path=prefs.getString("root","");if(!path.isEmpty())new File(path).delete();}
}

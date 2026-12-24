package org.andr36oid.subsystemsetup;

import android.app.DownloadManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.Uri;
import android.os.Environment;
import android.os.SystemProperties;
import android.os.storage.StorageManager;
import android.os.storage.VolumeInfo;
import android.util.Log;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Property client only. Mounting, scanning and display ownership belong to the broker. */
final class SubsystemBackend {
    static final String DAIJISHOU_CORES = "persist.andr36oid.subsystem.daijishou_cores";
    static final String DAIJISHOU_TOOLS = "persist.andr36oid.subsystem.daijishou_tools";
    static final String DEFAULT = "persist.andr36oid.subsystem.default";
    static final String DEFAULT_TARGET = "persist.andr36oid.subsystem.default_target";
    static final String BOOT_CONTAINER = "persist.andr36oid.subsystem.boot_container";
    static final String PRESTAGE = "persist.andr36oid.subsystem.prestage";
    static final String ROOTFS = "sys.andr36oid.subsystem.rootfs";
    static final String HANDOFF = "sys.andr36oid.subsystem.handoff";
    static final String PORT = "sys.andr36oid.subsystem.port";
    static final String REQUEST = "sys.andr36oid.subsystem.request";
    static final String IMAGE = "sys.andr36oid.subsystem.image";
    static final String SESSION = "sys.andr36oid.subsystem.session";
    static final String PROVISIONING = "sys.andr36oid.subsystem.provisioning";
    private static final String URL = "persist.andr36oid.subsystem.image_url";
    private static final String TAG = "SubsystemSetup";
    private static final String DOWNLOAD_ID = "download_id";
    private static final String DOWNLOAD_DIRECTORY = "download_directory";
    private static final String IMAGE_NAME = "darkosen.img";
    private static final String PARTIAL_NAME = "darkosen.img.download";

    static void requestPrestage(boolean enable) {
        if ("running".equals(get(SESSION)) || !get(REQUEST).isEmpty()) return;
        if (enable && !"1".equals(get(IMAGE))) return;
        set(ROOTFS, ""); set(HANDOFF, "1");
        set(PORT, enable ? "PRESTAGE" : "UNSTAGE");
        set(REQUEST, "run");
    }

    static final class Snapshot {
        String image = "", session = "", log = "";
        boolean online, downloading, logUnreadable, provisioning;
        int downloadText = R.string.subsystem_download_offline;
        int downloadPercent = -1, notice;
        boolean canDownload;
    }

    private final Context mContext;
    private final SharedPreferences mPrefs;
    final BootLogReader log = new BootLogReader(new File("/data/local/tmp/portmaster/boot.log"));

    SubsystemBackend(Context context) {
        mContext = context.getApplicationContext();
        mPrefs = mContext.getSharedPreferences("subsystem_setup", Context.MODE_PRIVATE);
        log.restore(mPrefs.getString("boot_log_boundary", ""));
    }

    static String get(String key) {
        try {
            return SystemProperties.get(key, "");
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot read " + key, e);
            return "";
        }
    }

    static boolean set(String key, String value) {
        try {
            SystemProperties.set(key, value);
            return true;
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot write " + key, e);
            return false;
        }
    }

    /** Only a short opaque id crosses properties; filenames can exceed PROP_VALUE_MAX. */
    static String retroArchRequest(Context context, String core, String rom) throws IOException {
        if (!"1".equals(get(DAIJISHOU_CORES)) || core == null
                || !core.matches("[a-zA-Z0-9_]{1,64}") || rom == null
                || !rom.startsWith("/") || rom.indexOf('\n') >= 0 || rom.indexOf('\r') >= 0
                || rom.indexOf('\0') >= 0 || rom.length() > 4096) {
            throw new IOException("Invalid or disabled RetroArch request");
        }
        final File directory = context.getFilesDir();
        // A framework restart can interrupt a queued launch. Retire only our old requests.
        final File[] old = directory.listFiles();
        if (old != null) for (File file : old) {
            if (file.getName().matches("ra-[0-9a-f]{32}\\.request")
                    && System.currentTimeMillis() - file.lastModified() > 86400000L) file.delete();
        }
        final String id = java.util.UUID.randomUUID().toString().replace("-", "");
        final File temporary = new File(directory, "ra-" + id + ".tmp");
        final File request = new File(directory, "ra-" + id + ".request");
        try {
            try (java.io.FileOutputStream out = new java.io.FileOutputStream(temporary)) {
                out.write((core + "\n" + rom + "\n").getBytes(StandardCharsets.UTF_8));
                out.getFD().sync();
            }
            Files.move(temporary.toPath(), request.toPath());
        } finally {
            temporary.delete();
        }
        return "RACORE:" + id;
    }

    static String containerRequest(Context context, String id, String action, String value) throws IOException {
        if (id == null || !id.matches("[0-9a-f]{64}") || action == null
                || !action.matches("name_hex|kind|boot|memory_mb|cpu_percent|bg_start|bg_stop|bg_remove|bg_network|bg_init|bg_cpu_shares|bg_pids|bg_stop_seconds|retroarch_sync|import|remove|background_start|background_stop|background_remove") || value == null
                || value.length() > 512 || value.indexOf('\n') >= 0 || value.indexOf('\r') >= 0 || value.indexOf('\0') >= 0)
            throw new IOException("Invalid container request");
        String token = java.util.UUID.randomUUID().toString().replace("-", "");
        File temporary = new File(context.getFilesDir(), "container-" + token + ".tmp");
        File request = new File(context.getFilesDir(), "container-" + token + ".request");
        try {
            try (java.io.FileOutputStream out = new java.io.FileOutputStream(temporary)) {
                out.write((id + "\n" + action + "\n" + value + "\n").getBytes(StandardCharsets.UTF_8));
                out.getFD().sync();
            }
            Files.move(temporary.toPath(), request.toPath());
        } finally { temporary.delete(); }
        return token;
    }

    static String importContainer(Context context,File source) throws IOException {
        return importContainer(context,source,"other","",source.getName());
    }
    static String importContainer(Context context,File source,String system,String version,String name)throws IOException {
        if(!system.matches("other|openwrt")||!version.matches("[a-zA-Z0-9._+\\-]{0,64}"))throw new IOException("invalid container metadata");
        String importToken=java.util.UUID.randomUUID().toString().replace("-","");
        String path=source.getCanonicalPath();if(path.length()>4096||!source.isFile()||!source.canRead())throw new IOException("Invalid root filesystem");
        String id;
        try{byte[] hash=java.security.MessageDigest.getInstance("SHA-256").digest((path+"\0"+importToken).getBytes(StandardCharsets.UTF_8));StringBuilder b=new StringBuilder();for(byte value:hash)b.append(String.format(java.util.Locale.ROOT,"%02x",value));id=b.toString();}
        catch(java.security.NoSuchAlgorithmException e){throw new IOException(e);}
        StringBuilder pathHex=new StringBuilder();for(byte value:path.getBytes(StandardCharsets.UTF_8))pathHex.append(String.format(java.util.Locale.ROOT,"%02x",value));
        String nameHex=ContainerCatalog.encodeName(name);
        File temporary=new File(context.getFilesDir(),"container-import-"+importToken+".tmp");
        File request=new File(context.getFilesDir(),"container-import-"+importToken+".conf");
        try{
            try(java.io.FileOutputStream out=new java.io.FileOutputStream(temporary)){out.write(("format=1\nid="+id+"\nkind=background\nsystem="+system+"\nversion="+version+"\nsource_path_hex="+pathHex+"\nname_hex="+nameHex+"\n").getBytes(StandardCharsets.UTF_8));out.getFD().sync();}
            Files.move(temporary.toPath(),request.toPath());
        }finally{temporary.delete();}
        try{return containerRequest(context,id,"import",importToken);}catch(IOException|RuntimeException error){request.delete();throw error;}
    }

    BackgroundContainerStatus backgroundStatus(String id) {
        String boot;
        try { boot=new String(Files.readAllBytes(new File("/proc/sys/kernel/random/boot_id").toPath()),StandardCharsets.US_ASCII).trim(); }
        catch(IOException|RuntimeException error) { return BackgroundContainerStatus.unknown(id); }
        return BackgroundContainerStatus.read(new File("/data/misc/andr36oid-containers/public/"+id+".status"),id,boot,android.os.SystemClock.elapsedRealtime());
    }
    static String backgroundShellCommand(String id) {
        if(id==null||!id.matches("[0-9a-f]{64}")) throw new IllegalArgumentException("container id");
        return "adb shell -t '/debug_ramdisk/su -c \"/system/bin/sh /system/bin/andr36oid-container-init.sh shell "+id+"\"'";
    }

    static String defaultTarget() {
        return "PM".equals(get(DEFAULT_TARGET)) ? "PM" : "ES";
    }

    static boolean saveBootChoice(String id) {
        if(id==null||!(id.isEmpty()||"android".equals(id)||id.matches("[0-9a-f]{64}")))return false;
        // A deliberate selection is also an explicit retry after the fail-safe.
        return set(BOOT_CONTAINER,"android".equals(id)?"":id)
                &&set("persist.andr36oid.subsystem.autostart_failures","0")
                &&set("persist.andr36oid.subsystem.autostart_error","")
                &&set(DEFAULT,"android".equals(id)?"android":"subsystem");
    }

    // Called on the activity's single IO executor, including DownloadManager and log IO.
    Snapshot poll(boolean readLog) {
        final Snapshot s = new Snapshot();
        checkDownload(s);
        s.image = get(IMAGE);
        s.session = get(SESSION);
        s.provisioning = "1".equals(get(PROVISIONING));
        s.online = online();
        s.downloading = mPrefs.getLong(DOWNLOAD_ID, -1) != -1;
        if (s.downloading) s.downloadText = R.string.subsystem_download_pending;
        else if (!s.online) s.downloadText = R.string.subsystem_download_offline;
        else if (imageUrl() == null) s.downloadText = R.string.subsystem_download_unavailable;
        else if (gamesCard() == null) s.downloadText = R.string.subsystem_download_no_card;
        else {
            s.downloadText = R.string.subsystem_download_online;
            s.canDownload = true;
        }
        if (readLog) {
            try {
                s.log = log.read();
            } catch (IOException | SecurityException e) {
                s.logUnreadable = true;
            }
        }
        return s;
    }

    boolean online() {
        try {
            final ConnectivityManager cm = mContext.getSystemService(ConnectivityManager.class);
            if (cm == null) return false;
            final Network network = cm.getActiveNetwork();
            final NetworkCapabilities caps = cm.getNetworkCapabilities(network);
            return caps != null && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED);
        } catch (RuntimeException e) {
            return false;
        }
    }

    private Uri imageUrl() {
        final String url = get(URL).trim();
        if (url.isEmpty()) return null;
        final Uri uri = Uri.parse(url);
        final String scheme = uri.getScheme();
        return ("https".equalsIgnoreCase(scheme) || "http".equalsIgnoreCase(scheme))
                && uri.getHost() != null && !uri.getHost().isEmpty() ? uri : null;
    }

    private File gamesCard() {
        try {
            String id = get("sys.andr36oid.easyroms.id");
            if (id.isEmpty() && "1".equals(get("sys.andr36oid.easyroms.ready"))) {
                return Environment.getExternalStorageDirectory();
            }
            if (id.isEmpty() && !"1".equals(get("sys.andr36oid.easyroms.ready"))) {
                id = "public:179,7";
            }
            final StorageManager sm = mContext.getSystemService(StorageManager.class);
            if (sm == null || id.isEmpty()) return null;
            for (VolumeInfo volume : sm.getVolumes()) {
                if (id.equals(volume.getId()) && volume.getType() == VolumeInfo.TYPE_PUBLIC
                        && volume.isMountedWritable()) return volume.getPath();
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot find the games card", e);
        }
        return null;
    }

    int downloadImage() {
        if (mPrefs.getLong(DOWNLOAD_ID, -1) != -1) return R.string.subsystem_download_pending;
        if (!online()) return R.string.subsystem_download_offline;
        final Uri url = imageUrl();
        if (url == null) return R.string.subsystem_download_unavailable;
        final File card = gamesCard();
        if (card == null) return R.string.subsystem_download_no_card;
        try {
            final File directory = new File(card, "subsystem/darkosen");
            if (!directory.isDirectory() && !directory.mkdirs()) {
                throw new IllegalStateException("Cannot create image directory");
            }
            if (new File(directory, IMAGE_NAME).exists()) return R.string.subsystem_download_exists;
            if (new File(directory, PARTIAL_NAME).exists()) {
                return R.string.subsystem_download_partial;
            }
            final DownloadManager dm = mContext.getSystemService(DownloadManager.class);
            if (dm == null) throw new IllegalStateException("DownloadManager unavailable");
            final DownloadManager.Request request = new DownloadManager.Request(url)
                    .setTitle(mContext.getString(R.string.subsystem_title))
                    .setDescription(mContext.getString(R.string.subsystem_download_online))
                    .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                    .setDestinationUri(Uri.fromFile(new File(directory, PARTIAL_NAME)));
            final long id = dm.enqueue(request);
            mPrefs.edit().putLong(DOWNLOAD_ID, id)
                    .putString(DOWNLOAD_DIRECTORY, directory.getAbsolutePath()).apply();
            return R.string.subsystem_download_started;
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot start image download", e);
            return R.string.subsystem_download_failed;
        }
    }

    private void checkDownload(Snapshot s) {
        final long id = mPrefs.getLong(DOWNLOAD_ID, -1);
        if (id == -1) return;
        try {
            final DownloadManager dm = mContext.getSystemService(DownloadManager.class);
            if (dm == null) throw new IllegalStateException("DownloadManager unavailable");
            try (Cursor cursor = dm.query(new DownloadManager.Query().setFilterById(id))) {
                if (cursor == null || !cursor.moveToFirst()) {
                    throw new IllegalStateException("Download no longer exists");
                }
                final int status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
                if (status == DownloadManager.STATUS_FAILED) throw new IllegalStateException("Download failed");
                if (status != DownloadManager.STATUS_SUCCESSFUL) {
                    final long done = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR));
                    final long total = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES));
                    if (total > 0) s.downloadPercent = (int) Math.min(100, 100.0 * done / total);
                    return;
                }
            }
            final String path = mPrefs.getString(DOWNLOAD_DIRECTORY, "");
            if (path.isEmpty()) throw new IllegalStateException("Missing download directory");
            final File directory = new File(path);
            final File image = new File(directory, IMAGE_NAME);
            final File partial = new File(directory, PARTIAL_NAME);
            if (image.exists() || partial.length() == 0) {
                throw new IllegalStateException("Cannot finalize image without replacing a file");
            }
            Files.move(partial.toPath(), image.toPath());
            clearDownload();
            s.notice = set(REQUEST, "scan") ? R.string.subsystem_download_complete
                    : R.string.subsystem_scan_failed;
        } catch (IOException | RuntimeException e) {
            Log.w(TAG, "Cannot finish image download", e);
            clearDownload();
            s.notice = R.string.subsystem_download_failed;
        }
    }

    private void clearDownload() {
        mPrefs.edit().remove(DOWNLOAD_ID).remove(DOWNLOAD_DIRECTORY).apply();
    }

    List<File> storageRoots() {
        final Map<String, File> roots = new LinkedHashMap<>();
        addRoot(roots, gamesCard());
        try {
            final StorageManager sm = mContext.getSystemService(StorageManager.class);
            if (sm != null) {
                for (VolumeInfo volume : sm.getVolumes()) {
                    if (volume.getType() == VolumeInfo.TYPE_PUBLIC && volume.isMountedReadable()) {
                        addRoot(roots, volume.getPath());
                    }
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot enumerate volumes", e);
        }
        final File[] storage = new File("/storage").listFiles();
        if (storage != null) {
            for (File file : storage) {
                if (!"emulated".equals(file.getName()) && !"self".equals(file.getName())) {
                    addRoot(roots, file);
                }
            }
        }
        addRoot(roots, Environment.getExternalStorageDirectory());
        for (String path : new String[] {"/storage/emulated/0/subsystem", "/EASYROMS", "/SD2",
                "/USB", "/mnt/SD2", "/mnt/USB"}) addRoot(roots, new File(path));
        return new ArrayList<>(roots.values());
    }

    private static void addRoot(Map<String, File> roots, File file) {
        if (file == null) return;
        try {
            final File canonical = file.getCanonicalFile();
            if (canonical.isDirectory() && canonical.canRead()) {
                roots.put(canonical.getAbsolutePath(), canonical);
            }
        } catch (IOException | SecurityException ignored) {
            // Unmounted and inaccessible locations simply do not appear in the picker.
        }
    }

    String storageLabel(File root) {
        try {
            if (Environment.getExternalStorageDirectory().getCanonicalFile().equals(root)) {
                return mContext.getString(R.string.subsystem_internal_storage);
            }
            final File games = gamesCard();
            if (games != null && games.getCanonicalFile().equals(root)) {
                return mContext.getString(R.string.subsystem_games_card);
            }
            final StorageManager sm = mContext.getSystemService(StorageManager.class);
            if (sm != null) {
                for (VolumeInfo volume : sm.getVolumes()) {
                    final File path = volume.getPath();
                    if (path != null && path.getCanonicalFile().equals(root)) {
                        final String description = sm.getBestVolumeDescription(volume);
                        if (description != null && !description.isEmpty()) return description;
                    }
                }
            }
        } catch (IOException | RuntimeException ignored) {
            // A volume disappearing during enumeration still has its path as a label.
        }
        return root.getName();
    }

    static boolean eligible(File file, List<File> roots) {
        try {
            final File canonical = file.getCanonicalFile();
            if (!canonical.getName().toLowerCase(java.util.Locale.ROOT).endsWith(".img")
                    || !canonical.isFile() || !canonical.canRead() || canonical.length() == 0
                    || canonical.getAbsolutePath().getBytes(StandardCharsets.UTF_8).length
                            > SystemProperties.PROP_VALUE_MAX) return false;
            return inside(canonical, roots);
        } catch (IOException | SecurityException e) {
            return false;
        }
    }

    static boolean rootFile(File file,List<File> roots) {
        try{String name=file.getName().toLowerCase(java.util.Locale.ROOT);
            return file.isFile()&&file.canRead()&&file.length()>0&&inside(file,roots)
                &&(name.endsWith(".img")||name.endsWith(".ext4")||name.endsWith(".erofs")||name.endsWith(".squashfs")||name.endsWith(".sqsh")||name.endsWith(".btrfs")
                ||name.endsWith(".tar")||name.endsWith(".tar.gz")||name.endsWith(".tgz")||name.endsWith(".tar.xz")||name.endsWith(".txz"));}
        catch(IOException|SecurityException e){return false;}
    }

    static boolean inside(File file, List<File> roots) throws IOException {
        final String path = file.getCanonicalPath();
        for (File root : roots) {
            final String base = root.getCanonicalPath();
            if (path.equals(base) || path.startsWith(base + File.separator)) return true;
        }
        return false;
    }

    /** A copied-but-not-extracted dArkOSen release sitting in the games card. */
    static final class Archive {
        final String name, display; final long size;
        Archive(String name, String display, long size) { this.name = name; this.display = display; this.size = size; }
    }

    /**
     * Release archives a user copied into a folder of the games card's subsystem
     * (subsystem/darkosen or one of its own, such as subsystem/davos) without
     * extracting them (split {@code *.7z.001}, a lone {@code *.7z}, a {@code *.zip}, or a
     * lone {@code *.img.xz} as legacy ArkOS ships it).
     * The broker's unpack dispatch looks for the primary volume by bare name,
     * subsystem/darkosen first, so an equal name in a second folder is not offered.
     * Neither is one whose image is there already (the broker never overwrites one).
     */
    List<Archive> archives() {
        final File card = gamesCard();
        final Map<String, Archive> byDisplay = new LinkedHashMap<>();
        if (card == null) return new ArrayList<>();
        final File subsystem = new File(card, "subsystem"), first = new File(subsystem, "darkosen");
        archives(first, byDisplay);
        final File[] folders = subsystem.listFiles(File::isDirectory);
        if (folders != null) {
            java.util.Arrays.sort(folders);
            for (File folder : folders) if (!folder.getName().equalsIgnoreCase("darkosen")) archives(folder, byDisplay);
        }
        return new ArrayList<>(byDisplay.values());
    }

    static void archives(File dir, Map<String, Archive> byDisplay) {
        if (!dir.isDirectory() || !dir.canRead()) return;
        if (new File(dir, PARTIAL_NAME).exists()) return;
        final File[] files = dir.listFiles();
        if (files == null) return;
        for (File file : files) {
            if (!file.isFile() || !file.canRead()) continue;
            final String name = file.getName();
            final String lower = name.toLowerCase(java.util.Locale.ROOT);
            final String display;
            if (lower.endsWith(".7z.001")) display = name.substring(0, name.length() - 7);
            else if (lower.endsWith(".7z")) {
                if (new File(dir, name + ".001").exists()) continue; // first volume represents the set
                display = name.substring(0, name.length() - 3);
            } else if (lower.endsWith(".zip")) display = name.substring(0, name.length() - 4);
            else if (lower.endsWith(".img.xz")) display = name.substring(0, name.length() - 7);
            else continue;
            // The broker refuses to overwrite the image this archive would become.
            if (new File(dir, unpackedName(lower)).exists()) continue;
            if (name.indexOf('/') >= 0
                    || name.getBytes(StandardCharsets.UTF_8).length > SystemProperties.PROP_VALUE_MAX) continue;
            final long size = archiveSize(dir, name, lower);
            if (size <= 0) continue;
            byDisplay.putIfAbsent(display, new Archive(name, display, size));
        }
    }

    /** Same rule as the broker's unp_output_name: ArkOS-family archives get their own name. */
    static String unpackedName(String lower) {
        if (lower.contains("davos")) return "davos.img";
        if (lower.contains("davos")) return "davos.img";
        if (lower.contains("darkosen") || lower.contains("darkosre")) return IMAGE_NAME;
        if (lower.contains("mustardos")) return "mustardos.img";
        if (lower.startsWith("debian")) return "debian.img";
        if (lower.contains("darkos4clone")) return "darkos4clone.img";
        if (lower.contains("arkos4clone")) return "arkos4clone.img";
        if (lower.contains("darkos")) return IMAGE_NAME;
        if (lower.contains("arkos")) return "arkos.img";
        return IMAGE_NAME;
    }

    /** Total on-disk size of an archive, summing every split volume. */
    private static long archiveSize(File dir, String primary, String lower) {
        if (!lower.endsWith(".7z.001")) return new File(dir, primary).length();
        final String base = primary.substring(0, primary.length() - 3); // keep "...7z.", drop "001"
        long sum = 0;
        for (int volume = 1; ; volume++) {
            final File file = new File(dir, base + String.format(java.util.Locale.ROOT, "%03d", volume));
            if (!file.isFile()) break;
            sum += file.length();
        }
        return sum;
    }
}

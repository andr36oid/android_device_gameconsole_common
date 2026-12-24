package org.andr36oid.subsystemsetup;

import android.content.Context;
import android.os.SystemClock;
import android.os.storage.StorageManager;
import android.os.storage.VolumeInfo;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.UUID;

/** Worker thread only. No raw host paths cross this interface. */
final class MountSettings {
    private static final String TOKEN = "sys.andr36oid.subsystem.mounts_token";
    private static final String SERVICE = "init.svc.andr36oid-subsystem-mounts";
    private static final Object LOCK = new Object();
    private final Context context;

    MountSettings(Context context) { this.context = context; }

    JSONObject readMounts() { return call("read", "", "", "", null); }
    JSONObject listMountFolders(String cardId, String relativeFolder) {
        return call("list", cardId, relativeFolder, "", null);
    }
    JSONObject previewMounts(String revision, JSONArray rules) {
        return call("preview", "", "", revision, rules);
    }
    JSONObject replaceMounts(String revision, JSONArray rules) {
        return call("replace", "", "", revision, rules);
    }

    private static JSONObject status(String code) {
        try { return new JSONObject().put("status", code); }
        catch (JSONException impossible) { throw new AssertionError(impossible); }
    }

    private void labels(JSONObject reply) throws JSONException {
        JSONArray cards = reply.optJSONArray("cards");
        if (cards == null) return;
        try {
            StorageManager manager = context.getSystemService(StorageManager.class);
            if (manager == null) return;
            for (VolumeInfo vol : manager.getVolumes()) {
                if (vol.getType() != VolumeInfo.TYPE_PUBLIC || vol.getFsUuid() == null) continue;
                for (int i = 0; i < cards.length(); i++) {
                    JSONObject card = cards.getJSONObject(i);
                    if (!vol.getFsUuid().equalsIgnoreCase(card.optString("cardId"))) continue;
                    String label = manager.getBestVolumeDescription(vol);
                    if (label != null) card.put("label", label);
                    if (vol.getDisk() != null && vol.getDisk().isUsb()) card.put("type", "usb");
                }
            }
        } catch (RuntimeException ignored) {
            // Labels are optional and cannot change the broker's identity or eligibility.
        }
    }

    private JSONObject call(String action, String id, String path, String revision, JSONArray rules) {
        synchronized (LOCK) {
            String token = UUID.randomUUID().toString().replace("-", "");
            File dir = context.getFilesDir();
            File tmp = new File(dir, "mounts-" + token + ".tmp");
            File request = new File(dir, "mounts-" + token + ".request");
            File reply = new File(dir, "mounts-" + token + ".reply");
            try {
                long deadline = SystemClock.elapsedRealtime() + 15000;
                while ("running".equals(SubsystemBackend.get(SERVICE))) {
                    if (SystemClock.elapsedRealtime() >= deadline) return status("busy");
                    SystemClock.sleep(40);
                }
                if (!SubsystemBackend.get(SubsystemBackend.REQUEST).isEmpty()) return status("busy");
                byte[] data = new JSONObject().put("version", 1).put("token", token)
                        .put("action", action).put("cardId", id).put("folder", path)
                        .put("revision", revision).put("rules", rules).toString()
                        .getBytes(StandardCharsets.UTF_8);
                if (data.length > 65536) return status("invalid");
                try (FileOutputStream stream = new FileOutputStream(tmp)) {
                    if (!tmp.setReadable(false, false) || !tmp.setWritable(false, false)
                            || !tmp.setReadable(true, true) || !tmp.setWritable(true, true))
                        return status("io");
                    stream.write(data);
                    stream.getFD().sync();
                }
                Files.move(tmp.toPath(), request.toPath(), StandardCopyOption.ATOMIC_MOVE);
                if (!SubsystemBackend.set(TOKEN, token)
                        || !SubsystemBackend.set(SubsystemBackend.REQUEST, "mounts")) return status("io");
                while (!reply.isFile()) {
                    if (SystemClock.elapsedRealtime() >= deadline) return status("io");
                    SystemClock.sleep(40);
                }
                if (Files.isSymbolicLink(reply.toPath()) || reply.length() > 1048576) return status("io");
                JSONObject result = new JSONObject(new String(Files.readAllBytes(reply.toPath()),
                        StandardCharsets.UTF_8));
                if (!token.equals(result.optString("token")) || result.optInt("version") != 1)
                    return status("io");
                labels(result);
                return result;
            } catch (IOException | JSONException | RuntimeException error) {
                return status("io");
            } finally {
                tmp.delete();
                request.delete();
                reply.delete();
            }
        }
    }
}

package com.antunes.app;

import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMetadataRetriever;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.provider.OpenableColumns;
import android.util.AtomicFile;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.*;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Locale;
import java.util.Map;

final class OfflineDownload {
    private static final String FOLDER_PREFS = "offline_download_folders";
    private static final String RELATIVE_ROOT = Environment.DIRECTORY_MUSIC + "/Antunes/";

    record Entry(Uri uri, File audio, JSONObject metadata, long bytes, long lastModified) {
        String playbackUri() {
            return uri != null ? uri.toString() : Uri.fromFile(audio).toString();
        }
    }

    record AudioFormat(String ext, String mime) {}

    static String owner(MusicApi api, QQMusicAuth qq, ExtraPlatformAuth extra) {
        try {
            if (extra.isLoggedIn() && !extra.activeScope().isEmpty()) return extra.activeScope();
            if (qq.isLoggedIn()) {
                String uin = qq.status().optString("uin").trim();
                if (!uin.isEmpty()) return "qq:" + uin;
            }
            if (api.activeAccountId() > 0) return "ne:" + api.activeAccountId();
        } catch (Exception ignored) {}
        return "guest";
    }

    /**
     * 账号对应的可见目录名：`<平台>-<用户名>`（对齐 iOS OfflineMirror）。
     * 每个账号首次绑定后持久化，后续昵称变更保持目录名不变，避免同一账号分裂出多个文件夹。
     */
    static synchronized String folderName(Context context, String owner, MusicApi api, QQMusicAuth qq, ExtraPlatformAuth extra) {
        if (owner == null || owner.isEmpty() || "guest".equals(owner)) return "本地聚合";
        SharedPreferences prefs = context.getSharedPreferences(FOLDER_PREFS, Context.MODE_PRIVATE);
        String saved = prefs.getString(owner, null);
        if (saved != null && !saved.isEmpty()) return saved;

        String platform;
        String user = "";
        String fallbackId = owner;
        try {
            if (owner.startsWith("qq:")) {
                platform = "QQ音乐";
                fallbackId = owner.substring(3);
                if (qq != null && qq.isLoggedIn()) user = qq.status().optString("nickname", "").trim();
            } else if (owner.startsWith("ne:")) {
                platform = "网易云";
                fallbackId = owner.substring(3);
                if (api != null) user = api.activeAccountNickname();
            } else {
                int colon = owner.indexOf(':');
                String prefix = colon > 0 ? owner.substring(0, colon) : owner;
                fallbackId = colon > 0 ? owner.substring(colon + 1) : owner;
                platform = ExtraPlatformAuth.platformLabel(prefix);
                if (extra != null && extra.isLoggedIn()) user = extra.status().optString("nickname", "").trim();
            }
        } catch (Exception ignored) {
            platform = "Antunes";
        }

        String safePlatform = sanitizeSegment(platform);
        if (safePlatform.isEmpty()) safePlatform = "Antunes";
        String safeUser = sanitizeSegment(user);
        if (safeUser.isEmpty()) safeUser = sanitizeSegment(fallbackId);
        if (safeUser.isEmpty()) safeUser = "未登录";

        String base = safePlatform + "-" + safeUser;
        String candidate = base;
        Map<String, ?> existing = prefs.getAll();
        if (isFolderClaimedByOther(existing, owner, candidate)) {
            String suffix = sanitizeSegment(fallbackId);
            if (suffix.length() > 6) suffix = suffix.substring(0, 6);
            if (suffix.isEmpty()) suffix = Integer.toHexString(owner.hashCode() & 0xFFFF);
            candidate = base + "-" + suffix;
            int n = 2;
            while (isFolderClaimedByOther(existing, owner, candidate)) {
                candidate = base + "-" + suffix + "-" + (n++);
            }
        }
        prefs.edit().putString(owner, candidate).apply();
        return candidate;
    }

    private static boolean isFolderClaimedByOther(Map<String, ?> existing, String owner, String folder) {
        for (Map.Entry<String, ?> item : existing.entrySet()) {
            if (!owner.equals(item.getKey()) && folder.equals(item.getValue())) return true;
        }
        return false;
    }

    /** Android 外部存储（FUSE / exFAT）文件名清洗：替换非法字符、去控制符与末尾点/空格。 */
    static String sanitizeSegment(String value) {
        if (value == null) return "";
        String trimmed = value.trim();
        StringBuilder sb = new StringBuilder(trimmed.length());
        for (int i = 0; i < trimmed.length(); i++) {
            char ch = trimmed.charAt(i);
            if (ch < 0x20 || ch == 0x7F) continue;
            switch (ch) {
                case '/': sb.append('／'); break;
                case ':': sb.append('：'); break;
                case '\\': sb.append('＼'); break;
                case '*': sb.append('＊'); break;
                case '?': sb.append('？'); break;
                case '"': sb.append('＂'); break;
                case '<': sb.append('＜'); break;
                case '>': sb.append('＞'); break;
                case '|': sb.append('｜'); break;
                default: sb.append(ch); break;
            }
        }
        String text = sb.toString().trim();
        while (text.endsWith(".") || text.endsWith(" ")) {
            text = text.substring(0, text.length() - 1).trim();
        }
        if (text.length() > 80) {
            text = text.substring(0, 80).trim();
            while (text.endsWith(".") || text.endsWith(" ")) {
                text = text.substring(0, text.length() - 1).trim();
            }
        }
        return text;
    }

    static String displayArtists(JSONObject track) {
        if (track == null) return "";
        StringBuilder sb = new StringBuilder();
        Object raw = track.opt("ar");
        if (raw == null || (raw instanceof JSONArray && ((JSONArray) raw).length() == 0)) raw = track.opt("artists");
        if (raw instanceof JSONArray names) {
            for (int i = 0; i < names.length(); i++) {
                JSONObject entry = names.optJSONObject(i);
                String name = entry != null ? entry.optString("name", "").trim() : names.optString(i, "").trim();
                if (name.isEmpty()) continue;
                if (sb.length() > 0) sb.append(" / ");
                sb.append(name);
            }
        } else if (raw instanceof String text && !text.trim().isEmpty()) {
            sb.append(text.trim());
        }
        if (sb.length() == 0) {
            String single = track.optString("artist", "").trim();
            if (!single.isEmpty()) sb.append(single);
        }
        return sb.toString();
    }

    private static String albumName(JSONObject track) {
        if (track == null) return "";
        JSONObject al = track.optJSONObject("al");
        if (al != null) {
            String name = al.optString("name", "").trim();
            if (!name.isEmpty()) return name;
        }
        JSONObject album = track.optJSONObject("album");
        if (album != null) {
            String name = album.optString("name", "").trim();
            if (!name.isEmpty()) return name;
        }
        return track.optString("albumName", "").trim();
    }

    private static String buildDisplayName(File dir, String key, JSONObject track, String ext) {
        String title = sanitizeSegment(track != null ? track.optString("name", "") : "");
        if (title.isEmpty()) title = "未命名";
        String artist = sanitizeSegment(displayArtists(track));
        String stem = artist.isEmpty() ? title : artist + " - " + title;
        String base = ext.isEmpty() ? stem : stem + "." + ext;
        if (!isDisplayNameUsedByOtherKey(dir, key, base)) return base;
        String suffix = key.length() > 6 ? key.substring(key.length() - 6) : key;
        String candidate = ext.isEmpty() ? stem + " (" + suffix + ")" : stem + " (" + suffix + ")." + ext;
        int n = 2;
        while (isDisplayNameUsedByOtherKey(dir, key, candidate)) {
            candidate = ext.isEmpty()
                    ? stem + " (" + suffix + "-" + (n++) + ")"
                    : stem + " (" + suffix + "-" + (n++) + ")." + ext;
        }
        return candidate;
    }

    private static boolean isDisplayNameUsedByOtherKey(File dir, String currentKey, String displayName) {
        File[] records = dir.listFiles((d, name) -> name.endsWith(".json"));
        if (records == null) return false;
        for (File record : records) {
            String otherKey = record.getName().substring(0, record.getName().length() - 5);
            if (otherKey.equals(currentKey)) continue;
            try {
                JSONObject info = new JSONObject(new String(new AtomicFile(record).readFully(), StandardCharsets.UTF_8));
                if (displayName.equalsIgnoreCase(info.optString("displayName", ""))) return true;
            } catch (Exception ignored) {}
        }
        return false;
    }

    static File directory(Context context, String owner) {
        return new File(context.getFilesDir(), "audio/accounts/" + owner.replaceAll("[^A-Za-z0-9._-]", "_"));
    }

    static AtomicFile metadata(File dir, String key) { return new AtomicFile(new File(dir, key + ".json")); }

    static synchronized Entry read(Context context, File dir, String key, String owner) {
        if (key == null || !key.matches("[a-z0-9_]+")) return null;
        try {
            JSONObject info = new JSONObject(new String(metadata(dir, key).readFully(), StandardCharsets.UTF_8));
            if (owner != null && !info.optString("owner", owner).equals(owner)) return null;
            String mediaUriStr = info.optString("mediaUri", "").trim();
            if (!mediaUriStr.isEmpty()) {
                Uri uri = Uri.parse(mediaUriStr);
                long[] stat = queryMediaStat(context, uri);
                if (stat == null) return null;
                long bytes = stat[0] > 0 ? stat[0] : info.optLong("bytes", 0L);
                long modified = stat[1] > 0 ? stat[1] : info.optLong("downloadedAt", 0L);
                return new Entry(uri, null, info, bytes, modified);
            }
            String name = info.optString("audioName", key + ".audio");
            if (!name.equals(key + ".audio") && !name.matches(key + "-[0-9a-f-]{36}\\.audio")) return null;
            File audio = new File(dir, name);
            return audio.isFile() ? new Entry(null, audio, info, audio.length(), audio.lastModified()) : null;
        } catch (Exception ignored) { return null; }
    }

    /** 校验 MediaStore URI 仍存在，返回 [sizeBytes, dateModifiedMs]；若已被用户删除返回 null。 */
    private static long[] queryMediaStat(Context context, Uri uri) {
        if (context == null || uri == null) return null;
        String[] projection = { OpenableColumns.SIZE, MediaStore.MediaColumns.DATE_MODIFIED };
        try (Cursor cursor = context.getContentResolver().query(uri, projection, null, null, null)) {
            if (cursor == null || !cursor.moveToFirst()) return null;
            int sizeCol = cursor.getColumnIndex(OpenableColumns.SIZE);
            int modCol = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED);
            long size = sizeCol >= 0 && !cursor.isNull(sizeCol) ? cursor.getLong(sizeCol) : 0L;
            long modSec = modCol >= 0 && !cursor.isNull(modCol) ? cursor.getLong(modCol) : 0L;
            return new long[] { size, modSec > 0 ? modSec * 1000L : 0L };
        } catch (Exception ignored) {
            return null;
        }
    }

    /**
     * 将已校验的音频文件发布到可见目录 `Music/Antunes/<folderName>/<歌手 - 歌名>.<ext>`，
     * 并原子提交私有元数据（保存 MediaStore URI）；提交成功后清理旧版本文件。
     */
    static synchronized void publish(Context context, File dir, String key, File pending, JSONObject info,
                                     String owner, String folderName) throws Exception {
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("下载目录创建失败");
        Entry previous = read(context, dir, key, owner);
        AudioFormat fmt = detectFormat(pending);
        String displayName = buildDisplayName(dir, key, info, fmt.ext());

        // Android 9 (API 28) 无 MediaStore RELATIVE_PATH / IS_PENDING，落盘至应用私有目录，不影响 Android 10+。
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            publishPrivate(context, dir, key, pending, info, owner, fmt, displayName, previous);
            return;
        }

        String relPath = RELATIVE_ROOT + folderName;

        ContentResolver resolver = context.getContentResolver();
        ContentValues values = new ContentValues();
        values.put(MediaStore.Audio.Media.DISPLAY_NAME, displayName);
        values.put(MediaStore.Audio.Media.MIME_TYPE, fmt.mime());
        values.put(MediaStore.Audio.Media.RELATIVE_PATH, relPath);
        values.put(MediaStore.Audio.Media.IS_MUSIC, 1);
        values.put(MediaStore.Audio.Media.IS_PENDING, 1);
        String title = info.optString("name", "").trim();
        if (!title.isEmpty()) values.put(MediaStore.Audio.Media.TITLE, title);
        String artist = displayArtists(info);
        if (!artist.isEmpty()) values.put(MediaStore.Audio.Media.ARTIST, artist);
        String album = albumName(info);
        if (!album.isEmpty()) values.put(MediaStore.Audio.Media.ALBUM, album);

        Uri inserted = resolver.insert(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, values);
        if (inserted == null) throw new IOException("无法写入系统音乐目录");

        long written = 0L;
        try {
            try (InputStream in = new FileInputStream(pending);
                 OutputStream out = resolver.openOutputStream(inserted, "w")) {
                if (out == null) throw new IOException("无法打开系统音乐目录输出流");
                byte[] buffer = new byte[32768];
                for (int n; (n = in.read(buffer)) != -1;) {
                    out.write(buffer, 0, n);
                    written += n;
                }
                out.flush();
            }
            if (written != pending.length()) throw new IOException("音频写入不完整");
            ContentValues done = new ContentValues();
            done.put(MediaStore.Audio.Media.IS_PENDING, 0);
            resolver.update(inserted, done, null, null);
        } catch (Exception e) {
            try { resolver.delete(inserted, null, null); } catch (Exception ignored) {}
            throw e;
        }

        String actualDisplayName = queryDisplayName(resolver, inserted, displayName);
        info.put("owner", owner)
                .put("mediaUri", inserted.toString())
                .put("displayName", actualDisplayName)
                .put("relativePath", relPath)
                .put("audioExt", fmt.ext())
                .put("audioMime", fmt.mime())
                .put("bytes", written);
        info.remove("audioName");

        AtomicFile metadata = metadata(dir, key);
        FileOutputStream stream = null;
        try {
            stream = metadata.startWrite();
            stream.write(info.toString().getBytes(StandardCharsets.UTF_8));
            metadata.finishWrite(stream);
            stream = null;
            Entry saved = read(context, dir, key, owner);
            if (saved == null || !inserted.equals(saved.uri())) throw new IOException("元数据保存失败");
        } catch (Exception e) {
            if (stream != null) metadata.failWrite(stream);
            try { resolver.delete(inserted, null, null); } catch (Exception ignored) {}
            throw e;
        }

        if (previous != null) {
            if (previous.uri() != null && !previous.uri().equals(inserted)) {
                try { resolver.delete(previous.uri(), null, null); } catch (Exception ignored) {}
            }
            if (previous.audio() != null) {
                previous.audio().delete();
            }
        }
    }

    private static void publishPrivate(Context context, File dir, String key, File pending, JSONObject info,
                                       String owner, AudioFormat fmt, String displayName, Entry previous) throws Exception {
        String audioName = key + "-" + java.util.UUID.randomUUID().toString() + ".audio";
        File dest = new File(dir, audioName);
        long written = 0L;
        try {
            try (InputStream in = new FileInputStream(pending);
                 OutputStream out = new FileOutputStream(dest)) {
                byte[] buffer = new byte[32768];
                for (int n; (n = in.read(buffer)) != -1;) {
                    out.write(buffer, 0, n);
                    written += n;
                }
                out.flush();
            }
            if (written != pending.length()) throw new IOException("音频写入不完整");
        } catch (Exception e) {
            dest.delete();
            throw e;
        }

        info.put("owner", owner)
                .put("audioName", audioName)
                .put("displayName", displayName)
                .put("audioExt", fmt.ext())
                .put("audioMime", fmt.mime())
                .put("bytes", written);
        info.remove("mediaUri");
        info.remove("relativePath");

        AtomicFile metadata = metadata(dir, key);
        FileOutputStream stream = null;
        try {
            stream = metadata.startWrite();
            stream.write(info.toString().getBytes(StandardCharsets.UTF_8));
            metadata.finishWrite(stream);
            stream = null;
            Entry saved = read(context, dir, key, owner);
            if (saved == null || saved.audio() == null || !dest.equals(saved.audio())) throw new IOException("元数据保存失败");
        } catch (Exception e) {
            if (stream != null) metadata.failWrite(stream);
            dest.delete();
            throw e;
        }

        if (previous != null && previous.audio() != null && !dest.equals(previous.audio())) {
            previous.audio().delete();
        }
    }

    private static String queryDisplayName(ContentResolver resolver, Uri uri, String fallback) {
        try (Cursor cursor = resolver.query(uri, new String[] { OpenableColumns.DISPLAY_NAME }, null, null, null)) {
            if (cursor != null && cursor.moveToFirst() && !cursor.isNull(0)) {
                String name = cursor.getString(0);
                if (name != null && !name.isEmpty()) return name;
            }
        } catch (Exception ignored) {}
        return fallback;
    }

    static synchronized void delete(Context context, File dir, String key, String owner) throws IOException {
        Entry entry = read(context, dir, key, owner);
        if (entry != null) {
            if (entry.uri() != null) {
                try { context.getContentResolver().delete(entry.uri(), null, null); } catch (Exception ignored) {}
            }
            if (entry.audio() != null && entry.audio().exists() && !entry.audio().delete()) {
                throw new IOException("文件删除失败");
            }
        }
        metadata(dir, key).delete();
    }

    /**
     * 自动迁移：
     * 1. 回收更早版本散落在 `files/audio/` 或错位账号目录的私有文件；
     * 2. 将本账号私有目录里尚未迁移的 `.audio` 文件迁移到可见目录 `Music/Antunes/<folderName>/`。
     */
    static synchronized void migrateLegacy(Context context, String owner, String folderName) {
        if ("guest".equals(owner)) return;
        File root = new File(context.getFilesDir(), "audio");
        File target = directory(context, owner);
        if (!target.isDirectory() && !target.mkdirs()) return;

        migrateFrom(context, root, target, owner, folderName);
        File[] accounts = new File(root, "accounts").listFiles(File::isDirectory);
        if (accounts != null) {
            for (File from : accounts) {
                if (!from.equals(target)) migrateFrom(context, from, target, owner, folderName);
            }
        }
        migratePrivateFilesToMediaStore(context, target, owner, folderName);
    }

    private static void migrateFrom(Context context, File from, File target, String owner, String folderName) {
        File[] records = from.listFiles((dir, name) -> name.endsWith(".json"));
        if (records == null) return;
        for (File record : records) {
            String key = record.getName().substring(0, record.getName().length() - 5);
            Entry entry = read(context, from, key, owner);
            if (entry == null || !owner.equals(entry.metadata().optString("owner")) ||
                    metadata(target, key).getBaseFile().exists()) continue;
            if (entry.audio() == null || !entry.audio().isFile()) continue;
            try {
                JSONObject info = entry.metadata();
                if (info.optString("quality", "").isEmpty()) {
                    String q = quality(context, entry);
                    if (!q.isEmpty()) info.put("quality", q);
                }
                publish(context, target, key, entry.audio(), info, owner, folderName);
                if (entry.audio().delete()) metadata(from, key).delete();
            } catch (Exception ignored) {
                // The original remains accessible to a future migration.
            }
        }
    }

    private static void migratePrivateFilesToMediaStore(Context context, File target, String owner, String folderName) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return;
        if (!Environment.MEDIA_MOUNTED.equals(Environment.getExternalStorageState())) return;
        File[] records = target.listFiles((dir, name) -> name.endsWith(".json"));
        if (records == null) return;
        for (File record : records) {
            String key = record.getName().substring(0, record.getName().length() - 5);
            Entry entry = read(context, target, key, owner);
            if (entry == null || entry.uri() != null || entry.audio() == null || !entry.audio().isFile()) continue;
            try {
                JSONObject info = entry.metadata();
                if (info.optString("quality", "").isEmpty()) {
                    String q = quality(context, entry);
                    if (!q.isEmpty()) info.put("quality", q);
                }
                if (info.optLong("downloadedAt", 0L) <= 0L) {
                    info.put("downloadedAt", entry.audio().lastModified());
                }
                // publish() 会在提交新 MediaStore 记录与元数据后自动删除旧的 previous.audio()
                publish(context, target, key, entry.audio(), info, owner, folderName);
            } catch (Exception ignored) {
                // 迁移失败时保留私有文件，下次仍可正常播放并重试迁移。
            }
        }
    }

    static File qishuiLocalFile(Context context, String address) throws Exception {
        File root = new File(context.getCacheDir(), "qishui_audio").getCanonicalFile();
        File file = new File(URI.create(address)).getCanonicalFile();
        if (!root.equals(file.getParentFile()) || !file.isFile()) throw new IOException("无效的本地音频");
        return file;
    }

    static boolean completeRange(String range, long total) {
        return total > 0 && ("bytes 0-" + (total - 1) + "/" + total).equals(range);
    }

    static boolean coversTrack(long duration, long expected) {
        return duration >= 1000 && (expected < 15000 || duration >= expected * .92 || expected - duration <= 4000);
    }

    /// 同一等级的不同叫法：网易云「无损」= QQ「SQ」，网易云「Hi-Res」= QQ「高解析」。
    static boolean sameLevel(String a, String b) {
        String x = canonicalLevel(a), y = canonicalLevel(b);
        return !x.isEmpty() && x.equals(y);
    }

    private static String canonicalLevel(String quality) {
        if (quality == null) return "";
        String value = quality.trim().toLowerCase(Locale.ROOT);
        return "higher".equals(value) ? "exhigh" : value;   // 旧版本存下的「较高」
    }

    /// 别的账号下载过的同一首：列表仍按账号过滤，播放可以借用。
    static Entry anyAccount(Context context, String key, String requestedQuality) {
        File[] dirs = new File(context.getFilesDir(), "audio/accounts").listFiles();
        if (dirs == null) return null;
        for (File dir : dirs) {
            if (!dir.isDirectory()) continue;
            Entry entry = read(context, dir, key, null);
            if (entry != null && sameLevel(quality(context, entry), requestedQuality)) return entry;
        }
        return null;
    }

    /**
     * 「本地文件大于一切」：同一首在本机任意账号、任意平台下过，开启本地优先时忽略档位，否则只取同档。
     * 跨平台不能按编号找（网易云与 QQ 的同一首歌 id 不同），所以按离线元数据里的歌名/歌手/时长认歌
     * （{@link PlaybackSources#sameSong}，与 iOS 同一套规则）。
     * preferredOwner 的目录先查，其余账号按目录名排序，同一档位有多份时选择稳定。
     */
    static Entry anyAccountAnyPlatform(Context context, JSONObject track, String requestedQuality, String preferredOwner, boolean preferLocal) {
        // 云盘曲目没有可靠的平台编号，同名可能不是同一份录音，不参与借用。
        if (track.has("pc") || !track.optString("kugouCloudAudioId", "").isEmpty()) return null;
        File[] dirs = new File(context.getFilesDir(), "audio/accounts").listFiles(File::isDirectory);
        if (dirs == null) return null;
        File own = preferredOwner == null ? null : directory(context, preferredOwner);
        Arrays.sort(dirs, (a, b) -> a.equals(own) != b.equals(own)
                ? (a.equals(own) ? -1 : 1) : a.getName().compareTo(b.getName()));
        for (File dir : dirs) {
            File[] records = dir.listFiles((d, name) -> name.endsWith(".json"));
            if (records == null) continue;
            Arrays.sort(records);
            for (File record : records) {
                String key = record.getName().substring(0, record.getName().length() - 5);
                Entry entry = read(context, dir, key, null);   // 指针与音频文件都校验过，坏记录自然跳过
                if (entry == null || !PlaybackSources.sameSong(track, entry.metadata())) continue;
                if (preferLocal || sameLevel(quality(context, entry), requestedQuality)) return entry;
            }
        }
        return null;
    }

    static boolean isFlac(Context context, Entry entry) {
        if (entry == null) return false;
        String ext = entry.metadata().optString("audioExt", "");
        String mime = entry.metadata().optString("audioMime", "");
        if ("flac".equalsIgnoreCase(ext) || "audio/flac".equalsIgnoreCase(mime)) return true;
        if (!ext.isEmpty()) return false;
        if (entry.audio() != null) return hasFlacHeader(entry.audio());
        if (entry.uri() != null && context != null) {
            try (InputStream in = context.getContentResolver().openInputStream(entry.uri())) {
                return in != null && hasFlacHeader(in);
            } catch (Exception ignored) {}
        }
        return false;
    }

    private static boolean hasFlacHeader(File file) {
        if (file == null || !file.isFile()) return false;
        try (InputStream in = new FileInputStream(file)) {
            return hasFlacHeader(in);
        } catch (Exception ignored) {
            return false;
        }
    }

    private static boolean hasFlacHeader(InputStream in) throws IOException {
        byte[] head = new byte[10];
        int n = readFully(in, head);
        if (n >= 4 && head[0] == 'f' && head[1] == 'L' && head[2] == 'a' && head[3] == 'C') return true;
        if (n == 10 && head[0] == 'I' && head[1] == 'D' && head[2] == '3') {
            long id3Len = ((long) (head[6] & 0x7F) << 21)
                    | ((long) (head[7] & 0x7F) << 14)
                    | ((long) (head[8] & 0x7F) << 7)
                    | (head[9] & 0x7F);
            long skipped = 0;
            while (skipped < id3Len) {
                long s = in.skip(id3Len - skipped);
                if (s <= 0) break;
                skipped += s;
            }
            if (skipped == id3Len) {
                byte[] magic = new byte[4];
                return readFully(in, magic) == 4 && magic[0] == 'f' && magic[1] == 'L' && magic[2] == 'a' && magic[3] == 'C';
            }
        }
        return false;
    }

    private static int readFully(InputStream in, byte[] buf) throws IOException {
        int total = 0;
        while (total < buf.length) {
            int n = in.read(buf, total, buf.length - total);
            if (n <= 0) break;
            total += n;
        }
        return total;
    }

    static AudioFormat detectFormat(File file) {
        byte[] head = new byte[12];
        int n = 0;
        try (InputStream in = new FileInputStream(file)) {
            n = readFully(in, head);
        } catch (Exception ignored) {}

        if (n >= 4 && head[0] == 'f' && head[1] == 'L' && head[2] == 'a' && head[3] == 'C') {
            return new AudioFormat("flac", "audio/flac");
        }
        if (n >= 8 && head[4] == 'f' && head[5] == 't' && head[6] == 'y' && head[7] == 'p') {
            return new AudioFormat("m4a", "audio/mp4");
        }
        if (n >= 4 && head[0] == 'O' && head[1] == 'g' && head[2] == 'g' && head[3] == 'S') {
            return new AudioFormat("ogg", "audio/ogg");
        }
        if (n >= 12 && head[0] == 'R' && head[1] == 'I' && head[2] == 'F' && head[3] == 'F'
                && head[8] == 'W' && head[9] == 'A' && head[10] == 'V' && head[11] == 'E') {
            return new AudioFormat("wav", "audio/wav");
        }
        if (hasFlacHeader(file)) {
            return new AudioFormat("flac", "audio/flac");
        }
        if (n >= 3 && head[0] == 'I' && head[1] == 'D' && head[2] == '3') {
            return new AudioFormat("mp3", "audio/mpeg");
        }
        if (n >= 2 && (head[0] & 0xFF) == 0xFF && (head[1] & 0xE0) == 0xE0) {
            return new AudioFormat("mp3", "audio/mpeg");
        }

        MediaMetadataRetriever retriever = new MediaMetadataRetriever();
        try {
            retriever.setDataSource(file.getAbsolutePath());
            String mime = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_MIMETYPE);
            if (mime != null) {
                String lower = mime.toLowerCase(Locale.ROOT);
                if (lower.contains("flac")) return new AudioFormat("flac", "audio/flac");
                if (lower.contains("mp4") || lower.contains("aac") || lower.contains("m4a")) return new AudioFormat("m4a", "audio/mp4");
                if (lower.contains("ogg") || lower.contains("opus")) return new AudioFormat("ogg", "audio/ogg");
                if (lower.contains("wav")) return new AudioFormat("wav", "audio/wav");
                if (lower.contains("mpeg") || lower.contains("mp3")) return new AudioFormat("mp3", "audio/mpeg");
            }
        } catch (Exception ignored) {
        } finally {
            try { retriever.release(); } catch (Exception ignored) {}
        }
        return new AudioFormat("mp3", "audio/mpeg");
    }

    static String quality(Context context, Entry entry) {
        String recorded = entry.metadata().optString("quality", "");
        if (!recorded.isEmpty()) return recorded;
        try {
            long expected = entry.metadata().optLong("duration", entry.metadata().optLong("dt", 0));
            if (entry.audio() != null) return inspect(entry.audio(), expected, false);
            if (entry.uri() != null && context != null) return inspectUri(context, entry.uri(), entry.bytes(), expected);
        } catch (IOException ignored) {}
        return "";
    }

    static String verify(File file, long expectedDurationMs) throws IOException {
        return inspect(file, expectedDurationMs, true);
    }

    private static long lastAudioSampleMs(File file) throws IOException {
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(file.getAbsolutePath());
            for (int i = 0; i < extractor.getTrackCount(); i++) {
                String mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME);
                if (mime == null || !mime.startsWith("audio/")) continue;
                extractor.selectTrack(i);
                long last = -1;
                do {
                    last = Math.max(last, extractor.getSampleTime());
                } while (extractor.advance());
                return last < 0 ? -1 : last / 1000;
            }
            return -1;
        } finally { extractor.release(); }
    }

    private static String inspectUri(Context context, Uri uri, long byteLength, long expectedDurationMs) throws IOException {
        byte[] header = new byte[42];
        int read = 0;
        try (InputStream input = context.getContentResolver().openInputStream(uri)) {
            if (input == null) throw new IOException("无法读取音频");
            read = readFully(input, header);
        }
        boolean flac = read >= 4 && header[0] == 'f' && header[1] == 'L' && header[2] == 'a' && header[3] == 'C';
        MediaMetadataRetriever retriever = new MediaMetadataRetriever();
        try {
            retriever.setDataSource(context, uri);
            long duration = Long.parseLong(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION));
            if (!"yes".equals(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO))
                    || !coversTrack(duration, expectedDurationMs))
                throw new IOException("音频不完整或只有试听");
            if (flac || "audio/flac".equalsIgnoreCase(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_MIMETYPE))) {
                if (flac && read == 42 && (header[4] & 0x7f) == 0 && header[5] == 0 && header[6] == 0 && header[7] == 34) {
                    long info = 0;
                    for (int i = 18; i < 26; i++) info = (info << 8) | (header[i] & 255L);
                    if ((info >>> 44) > 48_000 || ((info >>> 36) & 31) + 1 > 16) return "hires";
                }
                return "lossless";
            }
            double bitrate = byteLength * 8000.0 / duration;
            return bitrate <= 128_000 ? "standard" : bitrate <= 192_000 ? "higher" : "exhigh";
        } catch (RuntimeException e) {
            throw new IOException("下载的内容不是可播放音频", e);
        } finally { try { retriever.release(); } catch (Exception ignored) {} }
    }

    private static String inspect(File file, long expectedDurationMs, boolean checkSamples) throws IOException {
        if (file.length() < 4096) throw new IOException("音频下载不完整");
        byte[] header = new byte[42];
        int read = 0;
        try (InputStream input = new FileInputStream(file)) {
            for (int n; read < header.length && (n = input.read(header, read, header.length - read)) > 0;) read += n;
        }
        boolean flac = read >= 4 && header[0]=='f' && header[1]=='L' && header[2]=='a' && header[3]=='C';
        MediaMetadataRetriever retriever = new MediaMetadataRetriever();
        try {
            retriever.setDataSource(file.getAbsolutePath());
            long duration = Long.parseLong(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION));
            if (!"yes".equals(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO))
                    || !coversTrack(duration, expectedDurationMs))
                throw new IOException("音频不完整或只有试听");
            if (checkSamples && !coversTrack(lastAudioSampleMs(file), Math.max(duration, expectedDurationMs)))
                throw new IOException("音频数据未覆盖整曲");
            // Leading tags can precede STREAMINFO. The extractor still identifies FLAC.
            if (flac || "audio/flac".equalsIgnoreCase(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_MIMETYPE))) {
                if (flac && read == 42 && (header[4] & 0x7f) == 0 && header[5] == 0 && header[6] == 0 && header[7] == 34) {
                    long info = 0;
                    for (int i = 18; i < 26; i++) info = (info << 8) | (header[i] & 255L);
                    if ((info >>> 44) > 48_000 || ((info >>> 36) & 31) + 1 > 16) return "hires";
                }
                return "lossless";
            }
            double bitrate = file.length() * 8000.0 / duration;
            return bitrate <= 128_000 ? "standard" : bitrate <= 192_000 ? "higher" : "exhigh";
        } catch (RuntimeException e) {
            throw new IOException("下载的内容不是可播放音频", e);
        } finally { try { retriever.release(); } catch (Exception ignored) {} }
    }
}

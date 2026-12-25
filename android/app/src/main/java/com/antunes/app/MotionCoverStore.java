package com.antunes.app;

import android.content.Context;
import android.icu.text.Transliterator;
import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import org.json.JSONArray;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.RandomAccessFile;
import java.net.HttpURLConnection;
import java.net.URI;
import java.net.URLEncoder;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.text.Normalizer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicReference;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Matches albums on Apple Music's public web pages and caches looping MP4
 * motion covers on disk.
 */
final class MotionCoverStore {
    private static volatile MotionCoverStore instance;

    static MotionCoverStore shared(Context context) {
        if (instance == null) {
            synchronized (MotionCoverStore.class) {
                if (instance == null) {
                    instance = new MotionCoverStore(new File(context.getCacheDir(), "motion-covers"));
                }
            }
        }
        return instance;
    }

    static final long MAXIMUM_BYTES = 300L * 1024 * 1024;
    static final long MAXIMUM_FILE_BYTES = 30L * 1024 * 1024;
    private static final long NO_VIDEO_LIFETIME_MS = 7L * 86_400_000L;
    private static final long UNMATCHED_LIFETIME_MS = 86_400_000L;
    private static final long FAILURE_LIFETIME_MS = 5L * 60_000L;
    private static final int PAGE_LIMIT = 4;
    private static final int MAXIMUM_WIDTH = 1100;
    private static final int MAXIMUM_BANDWIDTH = 5_000_000;
    private static final String USER_AGENT =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";
    private static final Pattern SAFE_MP4_NAME = Pattern.compile("^[0-9A-Za-z_-]+\\.mp4$");

    private static final class Entry {
        String file;
        boolean matched;
        long checkedAtMs;

        Entry(String file, boolean matched, long checkedAtMs) {
            this.file = file;
            this.matched = matched;
            this.checkedAtMs = checkedAtMs;
        }
    }

    private final File directory;
    private final Map<String, Entry> entries = new HashMap<>();
    private final Map<String, Long> failures = new HashMap<>();
    private final ConcurrentHashMap<String, CompletableFuture<File>> inflight = new ConcurrentHashMap<>();
    private final AtomicReference<String> storefront = new AtomicReference<>("cn");
    private int generation = 0;

    private MotionCoverStore(File directory) {
        this.directory = directory;
        loadIndex();
    }

    private final Object remuxLock = new Object();

    File fileByName(String name) {
        if (name == null || !SAFE_MP4_NAME.matcher(name).matches()) return null;
        File file = new File(directory, name);
        if (!file.isFile()) return null;
        ensureStandardMp4(file);
        return file;
    }

    static String albumKey(JSONObject track) {
        if (track == null) return "";
        String album = normalized(trackAlbumName(track));
        List<String> artists = trackArtists(track);
        if (album.isEmpty() || artists.isEmpty()) return "";
        String main = artistKey(artists.get(0));
        if (main.isEmpty()) return "";
        return main + "|" + album;
    }

    private static String songKey(JSONObject track, String album) {
        return album + "|" + normalized(track.optString("name", ""));
    }

    interface ProgressListener {
        void onProgress(String phase, double progress);
    }

    synchronized File cached(JSONObject track) {
        String key = albumKey(track);
        if (key.isEmpty()) return null;
        Entry entry = entries.get(key);
        if (entry == null || entry.file == null || entry.file.isEmpty()) return null;
        File file = new File(directory, entry.file);
        if (!file.isFile()) return null;
        ensureStandardMp4(file);
        return file;
    }

    File video(JSONObject track) {
        return video(track, null);
    }

    File video(JSONObject track, ProgressListener listener) {
        String album = albumKey(track);
        if (album.isEmpty()) return null;
        File existing = cached(track);
        if (existing != null) {
            existing.setLastModified(System.currentTimeMillis());
            return existing;
        }
        String song = songKey(track, album);
        long now = System.currentTimeMillis();
        synchronized (this) {
            if (isCurrent(entries.get(album), now) || isCurrent(entries.get(song), now)) return null;
            Long failed = failures.get(song);
            if (failed != null && (now - failed) < FAILURE_LIFETIME_MS) return null;
        }
        if (listener != null) listener.onProgress("searching", 0);
        CompletableFuture<File> created = new CompletableFuture<>();
        CompletableFuture<File> prev = inflight.putIfAbsent(song, created);
        if (prev != null) {
            try {
                return prev.get();
            } catch (Exception ignored) {
                return null;
            }
        }
        try {
            File result = load(track, album, song, listener);
            created.complete(result);
            return result;
        } catch (Exception e) {
            synchronized (this) {
                failures.put(song, System.currentTimeMillis());
            }
            created.complete(null);
            return null;
        } finally {
            inflight.remove(song, created);
        }
    }

    private File load(JSONObject track, String album, String song, ProgressListener listener) throws Exception {
        int started;
        synchronized (this) {
            started = generation;
        }
        if (listener != null) listener.onProgress("searching", 0);
        MatchOutcome outcome = findMotionCover(track);
        if (outcome.kind == MatchOutcome.Kind.VIDEO) {
            String name = outcome.albumId + ".mp4";
            File file = new File(directory, name);
            if (!file.isFile()) {
                downloadVideo(outcome.playlistUrl, file, listener);
            }
            synchronized (this) {
                if (generation != started) {
                    if (file.exists()) file.delete();
                    return null;
                }
                entries.put(album, new Entry(name, true, System.currentTimeMillis()));
                trim(name);
                saveIndex();
            }
            return file;
        }
        synchronized (this) {
            if (generation != started) return null;
            long now = System.currentTimeMillis();
            if (outcome.kind == MatchOutcome.Kind.NO_VIDEO) {
                entries.put(album, new Entry(null, true, now));
            } else {
                entries.put(song, new Entry(null, false, now));
            }
            saveIndex();
        }
        return null;
    }

    synchronized void clear() {
        generation++;
        entries.clear();
        failures.clear();
        deleteRecursively(directory);
    }

    private static void deleteRecursively(File target) {
        if (target == null || !target.exists()) return;
        File[] children = target.listFiles();
        if (children != null) {
            for (File child : children) deleteRecursively(child);
        }
        target.delete();
    }

    private boolean isCurrent(Entry entry, long now) {
        if (entry == null || entry.file != null) return false;
        long lifetime = entry.matched ? NO_VIDEO_LIFETIME_MS : UNMATCHED_LIFETIME_MS;
        return (now - entry.checkedAtMs) < lifetime;
    }

    private void loadIndex() {
        File file = new File(directory, "index.json");
        if (!file.isFile()) return;
        try {
            String raw;
            try (InputStream in = new FileInputStream(file)) {
                raw = new String(Compat.readAllBytes(in), StandardCharsets.UTF_8);
            }
            JSONObject obj = new JSONObject(raw);
            Iterator<String> keys = obj.keys();
            while (keys.hasNext()) {
                String key = keys.next();
                JSONObject item = obj.optJSONObject(key);
                if (item == null) continue;
                String f = item.has("file") && !item.isNull("file") ? item.optString("file", null) : null;
                if (f != null && f.isEmpty()) f = null;
                entries.put(key, new Entry(f, item.optBoolean("matched", false), item.optLong("checkedAtMs", 0L)));
            }
        } catch (Exception ignored) {}
    }

    private void saveIndex() {
        long now = System.currentTimeMillis();
        entries.entrySet().removeIf(e -> e.getValue().file == null && !isCurrent(e.getValue(), now));
        if (!directory.exists()) directory.mkdirs();
        File tmp = new File(directory, "index.json.tmp");
        File target = new File(directory, "index.json");
        try {
            JSONObject root = new JSONObject();
            for (Map.Entry<String, Entry> entry : entries.entrySet()) {
                JSONObject obj = new JSONObject()
                        .put("matched", entry.getValue().matched)
                        .put("checkedAtMs", entry.getValue().checkedAtMs);
                if (entry.getValue().file != null) obj.put("file", entry.getValue().file);
                root.put(entry.getKey(), obj);
            }
            try (FileOutputStream out = new FileOutputStream(tmp)) {
                out.write(root.toString().getBytes(StandardCharsets.UTF_8));
            }
            if (!tmp.renameTo(target)) {
                try (FileOutputStream out = new FileOutputStream(target)) {
                    out.write(root.toString().getBytes(StandardCharsets.UTF_8));
                }
                tmp.delete();
            }
        } catch (Exception ignored) {}
    }

    private void trim(String keepingName) {
        File[] rawFiles = directory.listFiles((dir, name) -> name.endsWith(".mp4"));
        if (rawFiles == null || rawFiles.length == 0) return;
        long total = 0;
        for (File f : rawFiles) total += f.length();
        Arrays.sort(rawFiles, Comparator.comparingLong(File::lastModified));
        for (File f : rawFiles) {
            if (total <= MAXIMUM_BYTES) break;
            if (f.getName().equals(keepingName)) continue;
            long len = f.length();
            if (f.delete()) {
                total -= len;
                entries.entrySet().removeIf(e -> f.getName().equals(e.getValue().file));
            }
        }
    }

    // MARK: - Network & Playlist

    private static final class MatchOutcome {
        enum Kind { VIDEO, NO_VIDEO, UNMATCHED }
        final Kind kind;
        final String albumId;
        final String playlistUrl;

        MatchOutcome(Kind kind, String albumId, String playlistUrl) {
            this.kind = kind;
            this.albumId = albumId;
            this.playlistUrl = playlistUrl;
        }
    }

    private MatchOutcome findMotionCover(JSONObject track) throws Exception {
        Target target = new Target(track);
        String albumName = trackAlbumName(track);
        List<String> artists = trackArtists(track);
        if (target.album.isEmpty() || artists.isEmpty() || artists.get(0).isEmpty()) {
            return new MatchOutcome(MatchOutcome.Kind.UNMATCHED, null, null);
        }
        Set<String> opened = new HashSet<>();
        boolean[] matched = {false};

        // 1. Search by album + main artist first.
        SearchHits albumSearch = parseSearch(fetchPage("search", "term", albumName + " " + artists.get(0)));
        if (albumSearch != null) {
            List<AlbumHit> albums = new ArrayList<>();
            List<AlbumHit> exact = new ArrayList<>();
            for (AlbumHit hit : albumSearch.albums) {
                if (sameRelease(hit.title, albumName) && creditsMainArtist(hit.artists, target)) {
                    albums.add(hit);
                    if (exactTitle(hit.title, albumName)) exact.add(hit);
                }
            }
            List<String> ids = new ArrayList<>();
            for (AlbumHit hit : (exact.isEmpty() ? albums : exact)) ids.add(hit.id);
            MatchOutcome found = openAlbumPages(ids, opened, matched, track, target);
            if (found != null) return found;
        }
        if (matched[0]) return new MatchOutcome(MatchOutcome.Kind.NO_VIDEO, null, null);

        // 2. Fallback to song search for compilations or albums credited differently.
        SearchHits songSearch = parseSearch(fetchPage("search", "term", searchKeyword(track)));
        if (songSearch != null) {
            List<String> ids = new ArrayList<>();
            for (SongHit hit : songSearch.songs) {
                if (titleMatch(hit.title, target) != null && creditsMainArtist(hit.artists, target)) {
                    ids.add(hit.albumId);
                }
            }
            MatchOutcome found = openAlbumPages(ids, opened, matched, track, target);
            if (found != null) return found;
        }
        return new MatchOutcome(matched[0] ? MatchOutcome.Kind.NO_VIDEO : MatchOutcome.Kind.UNMATCHED, null, null);
    }

    private MatchOutcome openAlbumPages(List<String> ids, Set<String> opened, boolean[] matched,
                                        JSONObject track, Target target) throws Exception {
        for (String id : ids) {
            if (opened.size() >= PAGE_LIMIT) break;
            if (!opened.add(id)) continue;
            AlbumPage album = parseAlbum(fetchPage("album/" + id, null, null));
            if (album == null || !acceptsAlbum(album, track, target)) continue;
            matched[0] = true;
            String playlist = album.tallVideo != null ? album.tallVideo : album.squareVideo;
            if (playlist != null) return new MatchOutcome(MatchOutcome.Kind.VIDEO, album.id, playlist);
        }
        return null;
    }

    private String fetchPage(String path, String queryName, String queryValue) throws Exception {
        for (int attempt = 0; attempt < 2; attempt++) {
            String code = storefront.get();
            String url = "https://music.apple.com/" + code + "/" + path;
            if (queryName != null && queryValue != null) {
                url += "?" + URLEncoder.encode(queryName, "UTF-8") + "=" + URLEncoder.encode(queryValue, "UTF-8");
            }
            HttpURLConnection conn = openConnection(url, 15_000, 15_000);
            try {
                int status = conn.getResponseCode();
                if (status == 404) return "";
                if (status < 200 || status >= 300) throw new IOException("HTTP " + status);
                String landed = storefrontCode(conn.getURL() == null ? null : conn.getURL().getPath());
                if (landed != null && !landed.equals(code)) {
                    storefront.set(landed);
                    continue;
                }
                return readText(conn.getInputStream());
            } finally {
                conn.disconnect();
            }
        }
        throw new IOException("Too many storefront redirects");
    }

    private static String storefrontCode(String path) {
        if (path == null) return null;
        String[] parts = path.split("/");
        for (String part : parts) {
            if (part.isEmpty()) continue;
            if (part.length() == 2 && Character.isLowerCase(part.charAt(0)) && Character.isLowerCase(part.charAt(1))
                    && part.charAt(0) >= 'a' && part.charAt(0) <= 'z'
                    && part.charAt(1) >= 'a' && part.charAt(1) <= 'z') {
                return part;
            }
            return null;
        }
        return null;
    }

    private static void downloadVideo(String masterUrl, File destination, ProgressListener listener) throws Exception {
        String masterText = fetchText(masterUrl);
        String variantUrl = pickVariant(masterText, masterUrl);
        if (variantUrl == null) throw new IOException("Unusable master playlist");
        String variantText = fetchText(variantUrl);
        MediaFile media = parseMediaFile(variantText, variantUrl);
        if (media == null) throw new IOException("Unusable media playlist");
        if (media.length > MAXIMUM_FILE_BYTES) throw new IOException("Motion cover too large");

        File parent = destination.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        File tmp = new File(parent, destination.getName() + ".part." + Thread.currentThread().getId());
        HttpURLConnection conn = openConnection(media.url, 15_000, 120_000);
        try {
            int status = conn.getResponseCode();
            if (status != 200) throw new IOException("HTTP " + status);
            long written = 0;
            double lastReported = -0.05;
            if (listener != null) listener.onProgress("downloading", 0);
            byte[] buf = new byte[16384];
            try (InputStream in = conn.getInputStream(); FileOutputStream out = new FileOutputStream(tmp)) {
                int n;
                while ((n = in.read(buf)) >= 0) {
                    if (n == 0) continue;
                    written += n;
                    if (written > MAXIMUM_FILE_BYTES) throw new IOException("Download exceeded limit");
                    out.write(buf, 0, n);
                    if (listener != null && media.length > 0) {
                        double fraction = Math.min(1.0, Math.max(0.0, (double) written / (double) media.length));
                        if (fraction - lastReported >= 0.03 || fraction >= 1.0) {
                            lastReported = fraction;
                            listener.onProgress("downloading", fraction);
                        }
                    }
                }
            }
            if (written != media.length) throw new IOException("Incomplete motion cover download");
            if (!remuxToStandardMp4(tmp, destination)) {
                if (destination.exists()) destination.delete();
                if (!tmp.renameTo(destination)) throw new IOException("Failed to move downloaded file");
            } else {
                tmp.delete();
            }
        } finally {
            if (tmp.exists()) tmp.delete();
            conn.disconnect();
        }
    }

    private void ensureStandardMp4(File file) {
        if (file == null || !file.isFile()) return;
        boolean frag = isFragmentedMp4(file);
        boolean moovLast = !frag && isMoovAfterMdat(file);
        if (!frag && !moovLast) return;
        synchronized (remuxLock) {
            if (!file.isFile()) return;
            frag = isFragmentedMp4(file);
            moovLast = !frag && isMoovAfterMdat(file);
            if (!frag && !moovLast) return;
            File tmpOut = new File(file.getParentFile(), file.getName() + ".mux.tmp");
            try {
                boolean ok = frag ? remuxToStandardMp4(file, tmpOut) : makeFastStart(file, tmpOut);
                if (ok && tmpOut.isFile() && tmpOut.length() > 0) {
                    File backup = new File(file.getParentFile(), file.getName() + ".old.tmp");
                    if (backup.exists()) backup.delete();
                    if (file.renameTo(backup)) {
                        if (tmpOut.renameTo(file)) {
                            backup.delete();
                        } else {
                            backup.renameTo(file);
                        }
                    }
                }
            } finally {
                if (tmpOut.exists()) tmpOut.delete();
            }
        }
    }

    static boolean isMoovAfterMdat(File file) {
        try (RandomAccessFile raf = new RandomAccessFile(file, "r")) {
            long totalLen = raf.length();
            long pos = 0L;
            long moovOff = -1L, mdatOff = -1L;
            byte[] four = new byte[4];
            while (pos + 8 <= totalLen) {
                raf.seek(pos);
                long sz = raf.readInt() & 0xFFFFFFFFL;
                raf.readFully(four);
                String typ = new String(four, StandardCharsets.ISO_8859_1);
                long hdr = 8L;
                if (sz == 1L) {
                    if (pos + 16 > totalLen) break;
                    sz = raf.readLong();
                    hdr = 16L;
                }
                if (sz < hdr || pos + sz > totalLen) break;
                if ("moov".equals(typ) && moovOff < 0) moovOff = pos;
                if ("mdat".equals(typ) && mdatOff < 0) mdatOff = pos;
                pos += sz;
            }
            return moovOff > 0 && mdatOff > 0 && moovOff > mdatOff;
        } catch (Exception ignored) {}
        return false;
    }

    static boolean makeFastStart(File source, File destination) {
        if (source == null || !source.isFile()) return false;
        File parent = destination.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        File tmpOut = new File(parent, destination.getName() + ".fs.part." + Thread.currentThread().getId());
        try (RandomAccessFile raf = new RandomAccessFile(source, "r")) {
            long totalLen = raf.length();
            long pos = 0L;
            long ftypOff = -1L, ftypSz = 0L;
            long moovOff = -1L, moovSz = 0L;
            long mdatOff = -1L, mdatSz = 0L;
            byte[] four = new byte[4];
            while (pos + 8 <= totalLen) {
                raf.seek(pos);
                long sz = raf.readInt() & 0xFFFFFFFFL;
                raf.readFully(four);
                String typ = new String(four, StandardCharsets.ISO_8859_1);
                long hdr = 8L;
                if (sz == 1L) {
                    if (pos + 16 > totalLen) break;
                    sz = raf.readLong();
                    hdr = 16L;
                }
                if (sz < hdr || pos + sz > totalLen) break;
                if ("ftyp".equals(typ) && ftypOff < 0) { ftypOff = pos; ftypSz = sz; }
                else if ("moov".equals(typ) && moovOff < 0) { moovOff = pos; moovSz = sz; }
                else if ("mdat".equals(typ) && mdatOff < 0) { mdatOff = pos; mdatSz = sz; }
                pos += sz;
            }
            if (ftypOff != 0L || moovOff < 0 || mdatOff < 0 || moovOff < mdatOff || moovSz > 8 * 1024 * 1024L) {
                return false;
            }
            byte[] ftypBytes = new byte[(int) ftypSz];
            raf.seek(ftypOff);
            raf.readFully(ftypBytes);

            byte[] moovBytes = new byte[(int) moovSz];
            raf.seek(moovOff);
            raf.readFully(moovBytes);

            long delta = (ftypSz + moovSz) - mdatOff;
            patchChunkOffsets(ByteBuffer.wrap(moovBytes), 0, moovBytes.length, delta);

            try (FileOutputStream out = new FileOutputStream(tmpOut)) {
                out.write(ftypBytes);
                out.write(moovBytes);
                raf.seek(mdatOff);
                byte[] buf = new byte[65536];
                long remaining = mdatSz;
                while (remaining > 0) {
                    int n = raf.read(buf, 0, (int) Math.min(buf.length, remaining));
                    if (n <= 0) throw new IOException("Unexpected EOF in mdat");
                    out.write(buf, 0, n);
                    remaining -= n;
                }
            }
            if (destination.exists()) destination.delete();
            return tmpOut.renameTo(destination);
        } catch (Throwable ignored) {
            return false;
        } finally {
            if (tmpOut.exists()) tmpOut.delete();
        }
    }

    private static void patchChunkOffsets(ByteBuffer bb, int start, int end, long delta) {
        int pos = start;
        while (pos + 8 <= end) {
            long sz = bb.getInt(pos) & 0xFFFFFFFFL;
            String typ = new String(new byte[]{bb.get(pos + 4), bb.get(pos + 5), bb.get(pos + 6), bb.get(pos + 7)}, StandardCharsets.ISO_8859_1);
            int hdr = 8;
            if (sz == 1L) {
                if (pos + 16 > end) break;
                sz = bb.getLong(pos + 8);
                hdr = 16;
            }
            if (sz < hdr || pos + sz > end) break;
            int boxEnd = (int) (pos + sz);
            if ("moov".equals(typ) || "trak".equals(typ) || "mdia".equals(typ) || "minf".equals(typ) || "stbl".equals(typ)) {
                patchChunkOffsets(bb, pos + hdr, boxEnd, delta);
            } else if ("stco".equals(typ) && pos + hdr + 8 <= boxEnd) {
                int count = bb.getInt(pos + hdr + 4);
                int p = pos + hdr + 8;
                for (int i = 0; i < count && p + 4 <= boxEnd; i++, p += 4) {
                    long cur = bb.getInt(p) & 0xFFFFFFFFL;
                    bb.putInt(p, (int) (cur + delta));
                }
            } else if ("co64".equals(typ) && pos + hdr + 8 <= boxEnd) {
                int count = bb.getInt(pos + hdr + 4);
                int p = pos + hdr + 8;
                for (int i = 0; i < count && p + 8 <= boxEnd; i++, p += 8) {
                    long cur = bb.getLong(p);
                    bb.putLong(p, cur + delta);
                }
            }
            pos = boxEnd;
        }
    }

    static boolean isFragmentedMp4(File file) {
        try (RandomAccessFile raf = new RandomAccessFile(file, "r")) {
            long totalLen = raf.length();
            long pos = 0L;
            byte[] four = new byte[4];
            while (pos + 8 <= totalLen) {
                raf.seek(pos);
                long sz = raf.readInt() & 0xFFFFFFFFL;
                raf.readFully(four);
                String typ = new String(four, StandardCharsets.ISO_8859_1);
                long hdr = 8L;
                if (sz == 1L) {
                    if (pos + 16 > totalLen) break;
                    sz = raf.readLong();
                    hdr = 16L;
                }
                if (sz < hdr || pos + sz > totalLen) break;
                if ("moof".equals(typ) || "mvex".equals(typ)) return true;
                if ("moov".equals(typ)) {
                    long cPos = pos + hdr;
                    long moovEnd = pos + sz;
                    while (cPos + 8 <= moovEnd) {
                        raf.seek(cPos);
                        long cSz = raf.readInt() & 0xFFFFFFFFL;
                        raf.readFully(four);
                        String cTyp = new String(four, StandardCharsets.ISO_8859_1);
                        long cHdr = 8L;
                        if (cSz == 1L) {
                            if (cPos + 16 > moovEnd) break;
                            cSz = raf.readLong();
                            cHdr = 16L;
                        }
                        if (cSz < cHdr || cPos + cSz > moovEnd) break;
                        if ("mvex".equals(cTyp)) return true;
                        cPos += cSz;
                    }
                }
                pos += sz;
            }
        } catch (Exception ignored) {}
        return false;
    }

    static boolean remuxToStandardMp4(File source, File destination) {
        if (source == null || !source.isFile()) return false;
        File parent = destination.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        File tmpOut = new File(parent, destination.getName() + ".mux.part." + Thread.currentThread().getId());
        File tmpFast = new File(parent, destination.getName() + ".fast.part." + Thread.currentThread().getId());
        MediaExtractor extractor = new MediaExtractor();
        MediaMuxer muxer = null;
        boolean started = false;
        try {
            extractor.setDataSource(source.getAbsolutePath());
            int videoTrack = -1;
            MediaFormat format = null;
            for (int i = 0; i < extractor.getTrackCount(); i++) {
                MediaFormat f = extractor.getTrackFormat(i);
                String mime = f.getString(MediaFormat.KEY_MIME);
                if (mime != null && mime.startsWith("video/")) {
                    videoTrack = i;
                    format = f;
                    break;
                }
            }
            if (videoTrack < 0 || format == null) return false;
            extractor.selectTrack(videoTrack);
            muxer = new MediaMuxer(tmpOut.getAbsolutePath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);
            int dstTrack = muxer.addTrack(format);
            muxer.start();
            started = true;

            int cap = 2 * 1024 * 1024;
            if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                cap = Math.max(cap, format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE));
            }
            ByteBuffer buf = ByteBuffer.allocate(cap);
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            long baseUs = -1L;
            int count = 0;
            while (true) {
                buf.clear();
                int size = extractor.readSampleData(buf, 0);
                if (size < 0) break;
                long sampleUs = extractor.getSampleTime();
                if (sampleUs < 0) {
                    extractor.advance();
                    continue;
                }
                if (baseUs < 0) baseUs = sampleUs;
                info.offset = 0;
                info.size = size;
                info.presentationTimeUs = Math.max(0L, sampleUs - baseUs);
                int sFlags = extractor.getSampleFlags();
                info.flags = (sFlags & MediaExtractor.SAMPLE_FLAG_SYNC) != 0 ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0;
                buf.limit(size);
                muxer.writeSampleData(dstTrack, buf, info);
                count++;
                if (!extractor.advance()) break;
            }
            if (count == 0) return false;
            muxer.stop();
            started = false;
            muxer.release();
            muxer = null;
            if (destination.exists()) destination.delete();
            if (makeFastStart(tmpOut, tmpFast) && tmpFast.isFile() && tmpFast.length() > 0) {
                return tmpFast.renameTo(destination);
            }
            return tmpOut.renameTo(destination);
        } catch (Throwable ignored) {
            return false;
        } finally {
            if (muxer != null) {
                try { if (started) muxer.stop(); } catch (Throwable ignored) {}
                try { muxer.release(); } catch (Throwable ignored) {}
            }
            try { extractor.release(); } catch (Throwable ignored) {}
            if (tmpOut.exists()) tmpOut.delete();
            if (tmpFast.exists()) tmpFast.delete();
        }
    }

    private static HttpURLConnection openConnection(String address, int connectMs, int readMs) throws Exception {
        HttpURLConnection conn = (HttpURLConnection) new URI(address).toURL().openConnection();
        conn.setInstanceFollowRedirects(true);
        conn.setUseCaches(false);
        conn.setConnectTimeout(connectMs);
        conn.setReadTimeout(readMs);
        conn.setRequestProperty("User-Agent", USER_AGENT);
        return conn;
    }

    private static String fetchText(String url) throws Exception {
        HttpURLConnection conn = openConnection(url, 15_000, 30_000);
        try {
            if (conn.getResponseCode() != 200) throw new IOException("HTTP " + conn.getResponseCode());
            return readText(conn.getInputStream());
        } finally {
            conn.disconnect();
        }
    }

    private static String readText(InputStream in) throws IOException {
        try (InputStream input = in; ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[16384];
            int n;
            while ((n = input.read(buf)) >= 0) {
                if (n > 0) out.write(buf, 0, n);
            }
            return out.toString(StandardCharsets.UTF_8);
        }
    }

    // MARK: - Apple Music Web Page Parsing

    private static final class AlbumHit {
        final String id;
        final String title;
        final List<String> artists;

        AlbumHit(String id, String title, List<String> artists) {
            this.id = id;
            this.title = title;
            this.artists = artists;
        }
    }

    private static final class SongHit {
        final String albumId;
        final String title;
        final List<String> artists;

        SongHit(String albumId, String title, List<String> artists) {
            this.albumId = albumId;
            this.title = title;
            this.artists = artists;
        }
    }

    private static final class SearchHits {
        final List<AlbumHit> albums;
        final List<SongHit> songs;

        SearchHits(List<AlbumHit> albums, List<SongHit> songs) {
            this.albums = albums;
            this.songs = songs;
        }
    }

    private static final class AlbumTrack {
        final String title;
        final String artist;
        final double durationSec;

        AlbumTrack(String title, String artist, double durationSec) {
            this.title = title;
            this.artist = artist;
            this.durationSec = durationSec;
        }
    }

    private static final class AlbumPage {
        final String id;
        final String title;
        final List<String> artists;
        final List<AlbumTrack> tracks;
        final String tallVideo;
        final String squareVideo;

        AlbumPage(String id, String title, List<String> artists, List<AlbumTrack> tracks, String tallVideo, String squareVideo) {
            this.id = id;
            this.title = title;
            this.artists = artists;
            this.tracks = tracks;
            this.tallVideo = tallVideo;
            this.squareVideo = squareVideo;
        }
    }

    private static JSONArray extractSections(String html) {
        if (html == null || html.isEmpty()) return null;
        int marker = html.indexOf("id=\"serialized-server-data\"");
        if (marker < 0) return null;
        int open = html.indexOf('>', marker);
        if (open < 0) return null;
        int close = html.indexOf("</script>", open + 1);
        if (close < 0) return null;
        try {
            Object root = new JSONTokener(html.substring(open + 1, close)).nextValue();
            JSONArray pages = null;
            if (root instanceof JSONArray) {
                pages = (JSONArray) root;
            } else if (root instanceof JSONObject) {
                pages = ((JSONObject) root).optJSONArray("data");
            }
            if (pages == null || pages.length() == 0) return null;
            JSONObject first = pages.optJSONObject(0);
            JSONObject data = first == null ? null : first.optJSONObject("data");
            return data == null ? null : data.optJSONArray("sections");
        } catch (Exception ignored) {
            return null;
        }
    }

    private static List<String> linkTitles(JSONArray links) {
        List<String> out = new ArrayList<>();
        if (links == null) return out;
        for (int i = 0; i < links.length(); i++) {
            JSONObject obj = links.optJSONObject(i);
            String title = obj == null ? "" : obj.optString("title", "");
            if (!title.isEmpty()) out.add(title);
        }
        return out;
    }

    private static SearchHits parseSearch(String html) {
        JSONArray sections = extractSections(html);
        if (sections == null) return null;
        List<AlbumHit> albums = new ArrayList<>();
        List<SongHit> songs = new ArrayList<>();
        Set<String> seenAlbums = new HashSet<>();
        Set<String> seenSongs = new HashSet<>();
        for (int s = 0; s < sections.length(); s++) {
            JSONObject section = sections.optJSONObject(s);
            JSONArray items = section == null ? null : section.optJSONArray("items");
            if (items == null) continue;
            for (int i = 0; i < items.length(); i++) {
                JSONObject item = items.optJSONObject(i);
                if (item == null) continue;
                JSONObject desc = item.optJSONObject("contentDescriptor");
                if (desc == null) continue;
                String kind = desc.optString("kind", "");
                JSONObject ids = desc.optJSONObject("identifiers");
                String id = ids == null ? "" : ids.optString("storeAdamID", "");
                String url = desc.optString("url", "");
                if (kind.isEmpty() || id.isEmpty()) continue;

                String title = item.optString("title", "");
                if (title.isEmpty()) {
                    List<String> tLinks = linkTitles(item.optJSONArray("titleLinks"));
                    if (!tLinks.isEmpty()) title = tLinks.get(0);
                }
                List<String> artists = linkTitles(item.optJSONArray("subtitleLinks"));
                if (title.isEmpty() || artists.isEmpty()) continue;

                if ("album".equals(kind)) {
                    if (seenAlbums.add(id)) albums.add(new AlbumHit(id, title, artists));
                } else if ("song".equals(kind)) {
                    try {
                        URI uri = new URI(url);
                        String p = uri.getPath();
                        if (p == null || !p.contains("/album/")) continue;
                        String[] parts = p.split("/");
                        String albumId = parts.length > 0 ? parts[parts.length - 1] : "";
                        if (albumId.isEmpty() || !isAllDigits(albumId)) continue;
                        if (seenSongs.add(id)) songs.add(new SongHit(albumId, title, artists));
                    } catch (Exception ignored) {}
                }
            }
        }
        return new SearchHits(albums, songs);
    }

    private static AlbumPage parseAlbum(String html) {
        JSONArray sections = extractSections(html);
        if (sections == null) return null;
        JSONObject header = null;
        for (int s = 0; s < sections.length(); s++) {
            JSONObject sec = sections.optJSONObject(s);
            if (sec != null && sec.optString("id", "").startsWith("album-detail-header")) {
                JSONArray items = sec.optJSONArray("items");
                if (items != null && items.length() > 0) header = items.optJSONObject(0);
                break;
            }
        }
        if (header == null) return null;
        JSONObject desc = header.optJSONObject("contentDescriptor");
        JSONObject ids = desc == null ? null : desc.optJSONObject("identifiers");
        String id = ids == null ? "" : ids.optString("storeAdamID", "");
        String title = header.optString("title", "");
        if (id.isEmpty() || title.isEmpty()) return null;

        List<String> artists = linkTitles(header.optJSONArray("subtitleLinks"));
        String fallbackArtist = artists.isEmpty() ? "" : artists.get(0);
        List<AlbumTrack> tracks = new ArrayList<>();
        for (int s = 0; s < sections.length(); s++) {
            JSONObject sec = sections.optJSONObject(s);
            if (sec == null || !sec.optString("id", "").startsWith("track-list - ")) continue;
            JSONArray items = sec.optJSONArray("items");
            if (items == null) continue;
            for (int i = 0; i < items.length(); i++) {
                JSONObject item = items.optJSONObject(i);
                if (item == null) continue;
                String trackTitle = item.optString("title", "");
                if (trackTitle.isEmpty()) continue;
                String artistName = item.optString("artistName", "");
                if (artistName.isEmpty()) artistName = fallbackArtist;
                double dur = item.optDouble("duration", 0.0) / 1000.0;
                tracks.add(new AlbumTrack(trackTitle, artistName, dur));
            }
        }
        return new AlbumPage(id, title, artists, tracks,
                extractVideoUrl(header.optJSONObject("tallVideoArtwork"), "motionDetailTall"),
                extractVideoUrl(header.optJSONObject("videoArtwork"), "motionDetailSquare"));
    }

    private static String extractVideoUrl(JSONObject artwork, String key) {
        if (artwork == null) return null;
        JSONObject crops = artwork.optJSONObject("dictionary");
        JSONObject crop = crops == null ? null : crops.optJSONObject(key);
        String address = crop == null ? "" : crop.optString("video", "");
        return address.startsWith("https://") ? address : null;
    }

    private static boolean isAllDigits(String s) {
        if (s.isEmpty()) return false;
        for (int i = 0; i < s.length(); i++) if (!Character.isDigit(s.charAt(i))) return false;
        return true;
    }

    // MARK: - HLS Playlist Parsing

    private static final class Variant {
        final String url;
        final int width;
        final int bandwidth;
        final boolean avc1;

        Variant(String url, int width, int bandwidth, boolean avc1) {
            this.url = url;
            this.width = width;
            this.bandwidth = bandwidth;
            this.avc1 = avc1;
        }
    }

    private static final class MediaFile {
        final String url;
        final long length;

        MediaFile(String url, long length) {
            this.url = url;
            this.length = length;
        }
    }

    private static String pickVariant(String master, String baseUrl) {
        String[] lines = master.split("\\R");
        URI base;
        try {
            base = new URI(baseUrl);
        } catch (Exception e) {
            return null;
        }
        Variant best = null;
        for (int i = 0; i + 1 < lines.length; i++) {
            String line = lines[i];
            String addr = lines[i + 1];
            if (!line.startsWith("#EXT-X-STREAM-INF:") || addr.startsWith("#")) continue;
            String videoRange = attribute("VIDEO-RANGE", line);
            if (videoRange != null && !"SDR".equals(videoRange)) continue;
            String codecs = attribute("CODECS", line);
            if (codecs == null || !(codecs.startsWith("hvc1") || codecs.startsWith("avc1"))) continue;
            String res = attribute("RESOLUTION", line);
            if (res == null || !res.contains("x")) continue;
            int width;
            try {
                width = Integer.parseInt(res.substring(0, res.indexOf('x')));
            } catch (Exception ignored) {
                continue;
            }
            String bwStr = attribute("AVERAGE-BANDWIDTH", line);
            if (bwStr == null) bwStr = attribute("BANDWIDTH", line);
            if (bwStr == null) continue;
            int bandwidth;
            try {
                bandwidth = Integer.parseInt(bwStr);
            } catch (Exception ignored) {
                continue;
            }
            if (width > MAXIMUM_WIDTH || bandwidth > MAXIMUM_BANDWIDTH) continue;
            String resolved = base.resolve(addr.trim()).toString();
            // Android WebView hardware/software H.264 decoding is universally reliable.
            Variant candidate = new Variant(resolved, width, bandwidth, codecs.startsWith("avc1"));
            if (best == null || compareVariant(best, candidate) < 0) best = candidate;
        }
        return best == null ? null : best.url;
    }

    private static int compareVariant(Variant a, Variant b) {
        int c = Integer.compare(a.width / 50, b.width / 50);
        if (c != 0) return c;
        c = Boolean.compare(a.avc1, b.avc1);
        if (c != 0) return c;
        return Integer.compare(a.bandwidth, b.bandwidth);
    }

    private static MediaFile parseMediaFile(String playlist, String baseUrl) {
        String name = null;
        long end = 0;
        String pending = null;
        for (String line : playlist.split("\\R")) {
            if (line.startsWith("#EXT-X-MAP:")) {
                if (name != null) return null;
                String uri = attribute("URI", line);
                String range = attribute("BYTERANGE", line);
                if (uri == null || range == null) return null;
                long nextEnd = takeRange(range, end);
                if (nextEnd < 0) return null;
                end = nextEnd;
                name = uri;
            } else if (line.startsWith("#EXT-X-BYTERANGE:")) {
                pending = line.substring("#EXT-X-BYTERANGE:".length());
            } else if (!line.startsWith("#") && !line.trim().isEmpty()) {
                if (!line.equals(name) || pending == null) return null;
                long nextEnd = takeRange(pending, end);
                if (nextEnd < 0) return null;
                end = nextEnd;
                pending = null;
            }
        }
        if (name == null || end <= 0) return null;
        try {
            return new MediaFile(new URI(baseUrl).resolve(name).toString(), end);
        } catch (Exception e) {
            return null;
        }
    }

    private static long takeRange(String range, long expectedOffset) {
        try {
            String[] parts = range.trim().split("@");
            long length = Long.parseLong(parts[0]);
            if (length <= 0) return -1;
            if (parts.length > 1) {
                long offset = Long.parseLong(parts[1]);
                if (offset != expectedOffset) return -1;
            }
            return expectedOffset + length;
        } catch (Exception e) {
            return -1;
        }
    }

    private static String attribute(String name, String line) {
        Pattern p = Pattern.compile("(?<=[:,])" + Pattern.quote(name) + "=(\"[^\"]*\"|[^,]*)");
        Matcher m = p.matcher(line);
        if (!m.find()) return null;
        String val = m.group(1);
        if (val.length() >= 2 && val.startsWith("\"") && val.endsWith("\"")) {
            val = val.substring(1, val.length() - 1);
        }
        return val;
    }

    // MARK: - Recording & Release Matching

    private static final Pattern DASH_SUFFIX = Pattern.compile("\\s+[-–—－]\\s+");
    private static final Pattern FEAT_SUFFIX = Pattern.compile("\\s+(feat\\.?|ft\\.?|featuring)\\s+", Pattern.CASE_INSENSITIVE);
    private static final Pattern PLAIN_ALBUM = Pattern.compile("\\s+-\\s+(single|ep)$", Pattern.CASE_INSENSITIVE);
    private static final Pattern BRACKET_STRIP = Pattern.compile("[(（\\[【〔][^)）\\]】〕]*[)）\\]】〕]");
    private static final Map<String, Pattern> TAG_PATTERNS = new LinkedHashMap<>();
    private static final Map<Character, Character> SHINJITAI = new HashMap<>();
    private static volatile Transliterator TRADITIONAL_TO_SIMPLIFIED;

    static {
        Object[][] tags = {
                {"live", "\\blive\\b|现场|現場|演唱会|演唱會|音乐会|ライブ"},
                {"inst", "伴奏|\\binst\\b|\\binst\\.|instrumental|karaoke|off\\s*vocal|オフボーカル|纯音乐版|純音樂版|消音"},
                {"remix", "remix|\\brmx\\b|\\bmix\\b"},
                {"dj", "\\bdj\\b|dj版|慢摇|慢搖"},
                {"acoustic", "acoustic|不插电|不插電|unplugged"},
                {"piano", "钢琴|鋼琴|piano"},
                {"guitar", "吉他|guitar"},
                {"orchestra", "交响|交響|orchestra|symphon"},
                {"female", "女声|女聲|女生版|female"},
                {"male", "男声|男聲|男生版|(?<!fe)\\bmale\\b"},
                {"chorus", "合唱版|对唱版|對唱版|duet"},
                {"demo", "\\bdemo\\b|小样|小樣"},
                {"cover", "\\bcover\\b|翻唱|翻自"},
                {"speed", "加速|降速|减速|慢速|倍速|sped\\s*up|slowed|nightcore|\\d(\\.\\d+)?\\s*x\\b"},
                {"extended", "extended|加长|加長"},
                {"edit", "radio\\s*edit|\\bedit\\b|剪辑版|剪輯版"},
                {"short", "tv\\s*size|tv版|short\\s*ver|片段"},
                {"lang:yue", "粤语|粵語"},
                {"lang:zh", "国语|國語|普通话|普通話"},
                {"lang:ja", "日语版|日語版|日文版|japanese\\s*ver"},
                {"lang:en", "英文版|英语版|英語版|english\\s*ver"},
                {"lang:ko", "韩语版|韓語版|韩文版|korean\\s*ver"}
        };
        for (Object[] row : tags) {
            TAG_PATTERNS.put((String) row[0], Pattern.compile((String) row[1]));
        }
        String[][] pairs = {
                {"譲", "让"}, {"沢", "泽"}, {"浜", "滨"}, {"広", "广"}, {"歩", "步"}, {"竜", "龙"}, {"桜", "樱"},
                {"恵", "惠"}, {"斎", "斋"}, {"斉", "齐"}, {"辺", "边"}, {"邉", "边"}, {"渕", "渊"}, {"栄", "荣"},
                {"亜", "亚"}, {"円", "圆"}, {"駅", "驿"}, {"嶋", "岛"}, {"嶌", "岛"}, {"徳", "德"}, {"瀬", "濑"},
                {"滝", "泷"}, {"鉄", "铁"}, {"塚", "冢"}, {"剣", "剑"}, {"薫", "薰"}, {"黒", "黑"}, {"涼", "凉"},
                {"霊", "灵"}, {"聡", "聪"}, {"伝", "传"}, {"継", "继"}, {"続", "续"}, {"対", "对"}, {"単", "单"},
                {"戦", "战"}, {"鶴", "鹤"}, {"亀", "龟"}, {"髙", "高"}, {"﨑", "崎"}, {"実", "实"}, {"穂", "穗"},
                {"県", "县"}, {"険", "险"}, {"検", "检"}, {"験", "验"}, {"楽", "乐"}, {"気", "气"}, {"帰", "归"},
                {"団", "团"}, {"様", "样"}, {"経", "经"}, {"総", "总"}, {"読", "读"}, {"顕", "显"}, {"芸", "艺"}
        };
        for (String[] pair : pairs) SHINJITAI.put(pair[0].charAt(0), pair[1].charAt(0));
        try {
            TRADITIONAL_TO_SIMPLIFIED = Transliterator.getInstance("Traditional-Simplified");
        } catch (Throwable ignored) {}
    }

    private static final class ParsedTitle {
        final String base;
        final Set<String> versions;
        final List<String> annotations;

        ParsedTitle(String raw) {
            StringBuilder outside = new StringBuilder();
            List<String> segments = new ArrayList<>();
            int depth = 0;
            StringBuilder current = new StringBuilder();
            for (int i = 0; i < raw.length(); i++) {
                char c = raw.charAt(i);
                if (c == '(' || c == '（' || c == '[' || c == '【' || c == '〔') {
                    if (depth == 0) current.setLength(0); else current.append(c);
                    depth++;
                } else if ((c == ')' || c == '）' || c == ']' || c == '】' || c == '〕') && depth > 0) {
                    depth--;
                    if (depth == 0) segments.add(current.toString()); else current.append(c);
                } else if (depth > 0) {
                    current.append(c);
                } else {
                    outside.append(c);
                }
            }
            if (depth > 0) outside.append(current);
            String outStr = outside.toString();
            Matcher dm = DASH_SUFFIX.matcher(outStr);
            if (dm.find()) {
                segments.add(outStr.substring(dm.end()));
                outStr = outStr.substring(0, dm.start());
            }
            Matcher fm = FEAT_SUFFIX.matcher(outStr);
            if (fm.find()) {
                segments.add(outStr.substring(fm.start()));
                outStr = outStr.substring(0, fm.start());
            }
            this.base = normalized(outStr);
            Set<String> vers = new HashSet<>();
            List<String> annots = new ArrayList<>();
            for (String seg : segments) {
                Set<String> tags = versionTags(seg);
                if (tags.isEmpty()) {
                    String key = normalized(seg);
                    if (!key.isEmpty()) annots.add(key);
                } else {
                    vers.addAll(tags);
                }
            }
            this.versions = vers;
            this.annotations = annots;
        }

        Set<String> names(List<String> aliases) {
            Set<String> out = new HashSet<>();
            if (!base.isEmpty()) out.add(base);
            out.addAll(annotations);
            if (aliases != null) {
                for (String alias : aliases) {
                    String b = new ParsedTitle(alias).base;
                    if (!b.isEmpty()) out.add(b);
                }
            }
            return out;
        }
    }

    private static Set<String> versionTags(String segment) {
        String text = segment.toLowerCase(Locale.ROOT);
        Set<String> out = new HashSet<>();
        for (Map.Entry<String, Pattern> e : TAG_PATTERNS.entrySet()) {
            if (e.getValue().matcher(text).find()) out.add(e.getKey());
        }
        return out;
    }

    private static final class Target {
        final ParsedTitle title;
        final String rawTitle;
        final Set<String> names;
        final List<Set<String>> artists;
        final String album;
        final double durationSec;

        Target(JSONObject track) {
            String raw = track.optString("name", "");
            this.title = new ParsedTitle(raw);
            this.rawTitle = raw;
            List<String> aliases = new ArrayList<>();
            collectStrings(track.optJSONArray("alias"), aliases);
            collectStrings(track.optJSONArray("alia"), aliases);
            collectStrings(track.optJSONArray("transNames"), aliases);
            collectStrings(track.optJSONArray("tns"), aliases);
            this.names = this.title.names(aliases);
            this.artists = targetCredits(trackArtists(track));
            this.album = new ParsedTitle(trackAlbumName(track)).base;
            long durMs = track.has("duration") ? track.optLong("duration", 0L) : track.optLong("dt", 0L);
            this.durationSec = durMs > 0 ? durMs / 1000.0 : 0.0;
        }
    }

    private static void collectStrings(JSONArray arr, List<String> out) {
        if (arr == null) return;
        for (int i = 0; i < arr.length(); i++) {
            String s = arr.optString(i, "");
            if (!s.isEmpty()) out.add(s);
        }
    }

    private static String trackAlbumName(JSONObject track) {
        JSONObject al = track.optJSONObject("album");
        if (al == null) al = track.optJSONObject("al");
        if (al != null) {
            String name = al.optString("name", "");
            if (!name.isEmpty()) return name;
        }
        return track.optString("albumName", "");
    }

    private static List<String> trackArtists(JSONObject track) {
        List<String> out = new ArrayList<>();
        JSONArray arr = track.optJSONArray("artists");
        if (arr == null || arr.length() == 0) arr = track.optJSONArray("ar");
        if (arr != null) {
            for (int i = 0; i < arr.length(); i++) {
                JSONObject item = arr.optJSONObject(i);
                String name = item == null ? "" : item.optString("name", "");
                if (!name.isEmpty()) out.add(name);
            }
        }
        if (out.isEmpty()) {
            String joined = track.optString("artist", "");
            if (!joined.isEmpty()) out.addAll(credits(joined));
        }
        return out;
    }

    private static String searchKeyword(JSONObject track) {
        String title = BRACKET_STRIP.matcher(track.optString("name", "")).replaceAll(" ");
        Matcher dm = DASH_SUFFIX.matcher(title);
        if (dm.find()) title = title.substring(0, dm.start());
        title = title.trim();
        if (title.isEmpty()) title = track.optString("name", "");
        StringBuilder artists = new StringBuilder();
        for (String a : trackArtists(track)) {
            if (artists.length() > 0) artists.append(' ');
            artists.append(chineseScript(a));
        }
        if (title.isEmpty()) return artists.toString();
        if (artists.length() == 0) return title;
        return title + " " + artists;
    }

    private static String normalized(String text) {
        if (text == null || text.isEmpty()) return "";
        String simplified = text;
        if (TRADITIONAL_TO_SIMPLIFIED != null) {
            try {
                simplified = TRADITIONAL_TO_SIMPLIFIED.transliterate(text);
            } catch (Throwable ignored) {}
        }
        String nfkd = Normalizer.normalize(simplified, Normalizer.Form.NFKD);
        String nfkc = Normalizer.normalize(nfkd.replaceAll("\\p{M}", ""), Normalizer.Form.NFKC);
        String lower = nfkc.toLowerCase(Locale.US);
        StringBuilder out = new StringBuilder(lower.length());
        for (int i = 0; i < lower.length(); i++) {
            char c = lower.charAt(i);
            if (Character.isLetterOrDigit(c)) out.append(c);
        }
        return out.toString();
    }

    private static String chineseScript(String name) {
        StringBuilder out = new StringBuilder(name.length());
        for (int i = 0; i < name.length(); i++) {
            char c = name.charAt(i);
            Character repl = SHINJITAI.get(c);
            out.append(repl != null ? repl : c);
        }
        return out.toString();
    }

    private static String artistKey(String name) {
        return chineseScript(normalized(name));
    }

    private static Set<String> artistSpellings(String name) {
        StringBuilder outside = new StringBuilder();
        StringBuilder inside = new StringBuilder();
        int depth = 0;
        for (int i = 0; i < name.length(); i++) {
            char c = name.charAt(i);
            if ("(（[【".indexOf(c) >= 0) {
                depth++;
                inside.append(' ');
            } else if (")）]】".indexOf(c) >= 0) {
                depth = Math.max(0, depth - 1);
            } else if (depth > 0) {
                inside.append(c);
            } else {
                outside.append(c);
            }
        }
        Set<String> out = new HashSet<>();
        for (String candidate : new String[]{name, outside.toString(), inside.toString()}) {
            String k = artistKey(candidate);
            if (!k.isEmpty()) out.add(k);
        }
        return out;
    }

    private static List<String> credits(String text) {
        String[] parts = text.split("[/、,，;；&＆]");
        List<String> out = new ArrayList<>();
        for (String part : parts) {
            String trimmed = part.trim();
            if (!trimmed.isEmpty()) out.add(trimmed);
        }
        return out;
    }

    private static List<Set<String>> targetCredits(List<String> names) {
        List<Set<String>> out = new ArrayList<>();
        for (String name : names) {
            Set<String> whole = artistSpellings(name);
            List<String> parts = credits(name);
            if (parts.size() <= 1) {
                if (!whole.isEmpty()) out.add(whole);
            } else {
                for (String p : parts) {
                    Set<String> combined = new HashSet<>(artistSpellings(p));
                    combined.addAll(whole);
                    if (!combined.isEmpty()) out.add(combined);
                }
            }
        }
        return out;
    }

    private static List<Set<String>> candidateCredits(List<String> names, Target target) {
        List<Set<String>> out = new ArrayList<>();
        for (String name : names) {
            Set<String> whole = artistSpellings(name);
            boolean matchesExisting = false;
            for (Set<String> targetArtist : target.artists) {
                if (!disjoint(targetArtist, whole)) {
                    matchesExisting = true;
                    break;
                }
            }
            if (matchesExisting) {
                if (!whole.isEmpty()) out.add(whole);
            } else {
                for (String part : credits(name)) {
                    Set<String> s = artistSpellings(part);
                    if (!s.isEmpty()) out.add(s);
                }
            }
        }
        return out;
    }

    private static boolean disjoint(Set<String> a, Set<String> b) {
        for (String x : a) if (b.contains(x)) return false;
        return true;
    }

    private static final class TitleMatch {
        final boolean exact;
        final boolean sameBase;
        final boolean needsDuration;

        TitleMatch(boolean exact, boolean sameBase, boolean needsDuration) {
            this.exact = exact;
            this.sameBase = sameBase;
            this.needsDuration = needsDuration;
        }
    }

    private static TitleMatch titleMatch(String title, Target target) {
        ParsedTitle found = new ParsedTitle(title);
        ParsedTitle own = target.title;
        boolean untaggedLive = found.versions.isEmpty() && own.versions.size() == 1 && own.versions.contains("live");
        if (found.base.isEmpty() || !(found.versions.equals(own.versions) || untaggedLive)) return null;
        if (found.base.equals(own.base)) {
            return new TitleMatch(normalized(title).equals(normalized(target.rawTitle)), true, untaggedLive);
        }
        return disjoint(found.names(null), target.names) ? null : new TitleMatch(false, false, untaggedLive);
    }

    private static boolean creditsMainArtist(List<String> artists, Target target) {
        if (target.artists.isEmpty()) return false;
        Set<String> main = target.artists.get(0);
        for (Set<String> credit : candidateCredits(artists, target)) {
            if (!disjoint(credit, main)) return true;
        }
        return false;
    }

    private static boolean acceptsAlbum(AlbumPage album, JSONObject track, Target target) {
        if (!sameRelease(album.title, trackAlbumName(track))) return false;
        for (AlbumTrack item : album.tracks) {
            List<String> creditList = new ArrayList<>();
            creditList.add(item.artist);
            creditList.addAll(album.artists);
            if (scorePlayback(item.title, creditList, item.durationSec, target)) return true;
        }
        return false;
    }

    private static boolean scorePlayback(String title, List<String> artists, double durationSec, Target target) {
        TitleMatch match = titleMatch(title, target);
        if (match == null) return false;
        if (!(durationSec > 0 && target.durationSec > 0)) return false;
        double diff = Math.abs(durationSec - target.durationSec);
        if (diff > Math.min(5.0, Math.max(3.0, target.durationSec * 0.04))) return false;
        if (match.needsDuration && diff > 2.0) return false;
        if (target.artists.isEmpty()) return false;
        Set<String> main = target.artists.get(0);
        for (Set<String> credit : candidateCredits(artists, target)) {
            if (!disjoint(credit, main)) return true;
        }
        return false;
    }

    private static String plainAlbum(String title) {
        return PLAIN_ALBUM.matcher(title == null ? "" : title).replaceAll("");
    }

    private static boolean sameRelease(String lhs, String rhs) {
        ParsedTitle a = new ParsedTitle(plainAlbum(lhs));
        ParsedTitle b = new ParsedTitle(plainAlbum(rhs));
        return !a.base.isEmpty() && a.base.equals(b.base) && a.versions.equals(b.versions);
    }

    private static boolean exactTitle(String lhs, String rhs) {
        return normalized(plainAlbum(lhs)).equals(normalized(plainAlbum(rhs)));
    }
}

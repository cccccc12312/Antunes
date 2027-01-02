package com.antunes.app;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Base64;
import android.util.Log;
import android.webkit.JavascriptInterface;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import org.json.JSONArray;
import org.json.JSONObject;

import javax.crypto.Cipher;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.ByteBuffer;
import java.nio.charset.Charset;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.PublicKey;
import java.security.spec.X509EncodedKeySpec;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorCompletionService;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Future;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

/**
 * Android 端 LX Music 2.0 自定义音源管理器与沙箱运行时（与 iOS / Coda 格式 100% 互通）。
 * 每个已启用脚本运行在独立的离屏 WebView（V8）中，网络请求与加密通过原生桥接完成。
 */
final class CustomSourceManager {
    private static final int MAX_SCRIPT_SIZE = 5 * 1024 * 1024;
    private static final List<String> TOKEN_ORDER = Arrays.asList(
        "128k", "320k", "flac", "flac24bit",
        "hires", "dolby", "viper_clear", "atmos",
        "jyeffect", "viper_atmos", "atmos_2", "atmos_plus",
        "sky", "viper_tape", "master", "jymaster"
    );
    private static final List<String> SEARCHABLE_PLATFORMS = Arrays.asList("wy", "tx", "kg", "kw");
    private static final String USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";

    private static CustomSourceManager instance;

    static synchronized CustomSourceManager shared(Context context) {
        if (instance == null) instance = new CustomSourceManager(context.getApplicationContext());
        return instance;
    }

    static final class ResolvedStream {
        final String url;
        final String quality;
        final String scriptName;
        final String sourcePlatform;
        final boolean isFlac;
        final double bitrateKbps;
        ResolvedStream(String url, String quality, String scriptName, String sourcePlatform, boolean isFlac) {
            this(url, quality, scriptName, sourcePlatform, isFlac, 0.0);
        }
        ResolvedStream(String url, String quality, String scriptName, String sourcePlatform, boolean isFlac, double bitrateKbps) {
            this.url = url;
            this.quality = quality;
            this.scriptName = scriptName;
            this.sourcePlatform = sourcePlatform;
            this.isFlac = isFlac;
            this.bitrateKbps = bitrateKbps;
        }
    }

    private final CustomAudioFiles audioFiles = new CustomAudioFiles();
    private final File audioDirectory;
    private final Context appContext;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final ExecutorService httpPool = Executors.newCachedThreadPool();
    private final ExecutorService platformProbes = Executors.newFixedThreadPool(3);
    private final File storeFile;
    private final List<JSONObject> sources = new ArrayList<>();
    private final Map<String, ScriptRuntime> runtimes = new ConcurrentHashMap<>();
    private final Map<String, String> statuses = new ConcurrentHashMap<>();
    private final Map<String, String> statusErrors = new ConcurrentHashMap<>();
    private final Map<String, Integer> latencies = new ConcurrentHashMap<>();
    private final Map<String, String> latencyErrors = new ConcurrentHashMap<>();
    private final Map<String, Boolean> measuring = new ConcurrentHashMap<>();
    private final Map<String, JSONObject> updateNotices = new ConcurrentHashMap<>();

    /** 刚探测通过的流：点选时直接复用，避免二次 musicUrl + 二次探测（慢，而且容易撞上配额/链接过期）。 */
    private static final long VERIFIED_TTL_MS = 180_000L;
    private final Map<String, VerifiedHit> verifiedHits = new ConcurrentHashMap<>();

    private static final class VerifiedHit {
        final ResolvedStream stream;
        final long at;
        VerifiedHit(ResolvedStream stream, long at) { this.stream = stream; this.at = at; }
    }

    private static String hitKey(long trackId, String sourceId, String platform, String token) {
        return trackId + "|" + sourceId + "|" + platform + "|" + token;
    }

    private CustomSourceManager(Context appContext) {
        this.appContext = appContext;
        audioDirectory = new File(appContext.getCacheDir(), "custom-audio-shared-v1");
        File[] old = audioDirectory.listFiles();
        if (old != null) for (File file : old) file.delete();
        File dir = new File(appContext.getFilesDir(), "custom_sources");
        if (!dir.exists()) dir.mkdirs();
        this.storeFile = new File(dir, "sources.json");
        loadFromDisk();
    }

    private synchronized void loadFromDisk() {
        sources.clear();
        if (!storeFile.exists()) return;
        try (InputStream in = new FileInputStream(storeFile)) {
            JSONArray arr = new JSONArray(new String(readBytes(in, 64 * 1024 * 1024), StandardCharsets.UTF_8));
            for (int i = 0; i < arr.length(); i++) {
                JSONObject o = arr.optJSONObject(i);
                if (o != null) sources.add(o);
            }
        } catch (Exception ignored) {}
    }

    private synchronized void saveToDisk() {
        JSONArray arr = new JSONArray();
        for (JSONObject o : sources) arr.put(o);
        File tmp = new File(storeFile.getParentFile(), "sources.json.tmp");
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(arr.toString().getBytes(StandardCharsets.UTF_8));
            out.getFD().sync();
            tmp.renameTo(storeFile);
        } catch (Exception ignored) {
            if (tmp.exists()) tmp.delete();
        }
    }

    synchronized boolean hasEnabledSources() {
        for (JSONObject o : sources) {
            if (o.optBoolean("isEnabled", true)) return true;
        }
        return false;
    }

    synchronized JSONArray snapshot() {
        JSONArray out = new JSONArray();
        for (JSONObject s : sources) {
            try {
                String id = s.getString("id");
                JSONObject item = new JSONObject();
                item.put("id", id);
                item.put("name", s.optString("name", "未命名音源"));
                item.put("summary", s.optString("summary", ""));
                item.put("version", s.optString("version", ""));
                item.put("author", s.optString("author", ""));
                item.put("homepage", s.optString("homepage", ""));
                item.put("sourceURL", s.optString("sourceURL", ""));
                item.put("isEnabled", s.optBoolean("isEnabled", true));
                item.put("capabilities", s.optJSONObject("capabilities"));
                item.put("status", statuses.getOrDefault(id, "idle"));
                item.put("error", statusErrors.getOrDefault(id, ""));
                item.put("measuring", Boolean.TRUE.equals(measuring.get(id)));
                Integer ms = latencies.get(id);
                if (ms != null) item.put("latencyMs", ms);
                String lErr = latencyErrors.get(id);
                if (lErr != null && !lErr.isEmpty()) item.put("latencyError", lErr);
                JSONObject notice = updateNotices.get(id);
                if (notice != null) item.put("updateNotice", notice);
                out.put(item);
            } catch (Exception ignored) {}
        }
        return out;
    }

    // MARK: - Import / Export

    static String decodeScriptBytes(byte[] bytes) throws IOException {
        if (bytes == null || bytes.length == 0) throw new IOException("文件为空");
        if (bytes.length > MAX_SCRIPT_SIZE) throw new IOException("脚本超过 5 MB");
        String text;
        if (bytes.length >= 3 && (bytes[0] & 0xFF) == 0xEF && (bytes[1] & 0xFF) == 0xBB && (bytes[2] & 0xFF) == 0xBF) {
            text = new String(bytes, 3, bytes.length - 3, StandardCharsets.UTF_8);
        } else if (bytes.length >= 2 && (bytes[0] & 0xFF) == 0xFF && (bytes[1] & 0xFF) == 0xFE) {
            text = new String(bytes, StandardCharsets.UTF_16LE);
        } else if (bytes.length >= 2 && (bytes[0] & 0xFF) == 0xFE && (bytes[1] & 0xFF) == 0xFF) {
            text = new String(bytes, StandardCharsets.UTF_16BE);
        } else {
            try {
                text = StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(bytes))
                    .toString();
            } catch (Exception e) {
                try {
                    text = new String(bytes, Charset.forName("GB18030"));
                } catch (Exception ignored) {
                    text = new String(bytes, StandardCharsets.UTF_8);
                }
            }
        }
        if (text.startsWith("\uFEFF")) text = text.substring(1);
        return text.replace("\r\n", "\n").replace('\r', '\n');
    }

    JSONObject importScriptBytes(byte[] bytes, String fileName, String sourceURL) throws Exception {
        return importScript(decodeScriptBytes(bytes), fileName, sourceURL);
    }

    JSONObject importScript(String text, String fileName, String sourceURL) throws Exception {
        if (text == null || text.isEmpty()) throw new IOException("文件为空");
        if (text.getBytes(StandardCharsets.UTF_8).length > MAX_SCRIPT_SIZE) throw new IOException("脚本超过 5 MB");
        JSONObject item = upsert(text, stripExt(fileName), sourceURL, null);
        try { ensureRuntime(item.getString("id")); } catch (Exception ignored) {}
        return snapshotItem(item.getString("id"));
    }

    JSONObject importOnline(String address) throws Exception {
        String trimmed = address == null ? "" : address.trim();
        if (!trimmed.toLowerCase(Locale.ROOT).startsWith("http://") && !trimmed.toLowerCase(Locale.ROOT).startsWith("https://")) {
            throw new IOException("请输入 http 或 https 链接");
        }
        HttpURLConnection conn = (HttpURLConnection) new URL(trimmed).openConnection();
        byte[] raw;
        try {
            conn.setRequestMethod("GET");
            conn.setConnectTimeout(15000);
            conn.setReadTimeout(20000);
            conn.setInstanceFollowRedirects(true);
            conn.setRequestProperty("User-Agent", "Mozilla/5.0");
            int code = conn.getResponseCode();
            if (code < 200 || code >= 300) throw new IOException("下载失败（HTTP " + code + "）");
            try (InputStream is = conn.getInputStream()) {
                raw = readBytes(is, MAX_SCRIPT_SIZE + 1);
            }
        } finally {
            conn.disconnect();
        }
        String path = new URL(trimmed).getPath();
        String fileName = path != null && path.contains("/") ? path.substring(path.lastIndexOf('/') + 1) : "script.js";
        return importScriptBytes(raw, fileName, trimmed);
    }

    private synchronized JSONObject upsert(String text, String fallbackName, String sourceURL, Boolean isEnabled) throws Exception {
        if (text == null) throw new IOException("文件为空");
        if (text.startsWith("\uFEFF")) text = text.substring(1);
        if (text.isEmpty()) throw new IOException("文件为空");
        if (text.getBytes(StandardCharsets.UTF_8).length > MAX_SCRIPT_SIZE) throw new IOException("脚本超过 5 MB");
        if (text.indexOf('\0') >= 0) throw new IOException("不是有效的音源脚本");
        String head = text.trim().toLowerCase(Locale.ROOT);
        if (head.startsWith("<!doctype html") || head.startsWith("<html")) throw new IOException("不是有效的音源脚本");
        Map<String, String> header = parseHeader(text);
        boolean recognized = text.contains("lx") || text.contains("LX")
            || header.containsKey("name")
            || text.contains("EVENT_NAMES")
            || text.contains("musicUrl");
        if (!recognized) throw new IOException("不是有效的音源脚本");
        String name = header.getOrDefault("name", "").trim();
        if (name.isEmpty()) name = (fallbackName != null && !fallbackName.isEmpty()) ? fallbackName : "未命名音源";
        if (name.length() > 48) name = name.substring(0, 48);

        int existingIdx = -1;
        String id = UUID.randomUUID().toString();
        boolean enabled = isEnabled != null ? isEnabled : true;
        for (int i = 0; i < sources.size(); i++) {
            if (name.equals(sources.get(i).optString("name"))) {
                existingIdx = i;
                id = sources.get(i).getString("id");
                if (isEnabled == null) enabled = sources.get(i).optBoolean("isEnabled", true);
                break;
            }
        }
        JSONObject item = new JSONObject();
        item.put("id", id);
        item.put("name", name);
        item.put("summary", clip(header.getOrDefault("description", ""), 200));
        item.put("version", clip(header.getOrDefault("version", ""), 24));
        item.put("author", clip(header.getOrDefault("author", ""), 48));
        item.put("homepage", clip(header.getOrDefault("homepage", ""), 200));
        item.put("script", text);
        item.put("sourceURL", sourceURL == null ? "" : sourceURL);
        item.put("isEnabled", enabled);
        item.put("importedAt", System.currentTimeMillis());

        if (existingIdx >= 0) sources.set(existingIdx, item);
        else sources.add(item);
        unload(id);
        saveToDisk();
        return item;
    }

    private JSONObject snapshotItem(String id) {
        JSONArray arr = snapshot();
        for (int i = 0; i < arr.length(); i++) {
            JSONObject o = arr.optJSONObject(i);
            if (o != null && id.equals(o.optString("id"))) return o;
        }
        return new JSONObject();
    }

    // MARK: - Edit / Lifecycle

    synchronized void setEnabled(String id, boolean enabled) {
        for (JSONObject s : sources) {
            if (id.equals(s.optString("id"))) {
                try { s.put("isEnabled", enabled); } catch (Exception ignored) {}
                if (!enabled) unload(id);
                else httpPool.execute(() -> { try { ensureRuntime(id); } catch (Exception ignored) {} });
                saveToDisk();
                return;
            }
        }
    }

    synchronized void move(String id, int delta) {
        int idx = -1;
        for (int i = 0; i < sources.size(); i++) {
            if (id.equals(sources.get(i).optString("id"))) { idx = i; break; }
        }
        if (idx < 0) return;
        int target = Math.max(0, Math.min(sources.size() - 1, idx + delta));
        if (target == idx) return;
        JSONObject moved = sources.remove(idx);
        sources.add(target, moved);
        saveToDisk();
    }

    synchronized void remove(String id) {
        unload(id);
        for (int i = 0; i < sources.size(); i++) {
            if (id.equals(sources.get(i).optString("id"))) { sources.remove(i); break; }
        }
        statuses.remove(id);
        statusErrors.remove(id);
        updateNotices.remove(id);
        saveToDisk();
    }

    void reload(String id) {
        unload(id);
        try { ensureRuntime(id); } catch (Exception ignored) {}
    }

    void loadEnabledAsync() {
        List<String> ids = new ArrayList<>();
        synchronized (this) {
            for (JSONObject s : sources) {
                if (s.optBoolean("isEnabled", true)) ids.add(s.optString("id"));
            }
        }
        for (String id : ids) {
            if (!runtimes.containsKey(id) && !"loading".equals(statuses.get(id))) {
                httpPool.execute(() -> { try { ensureRuntime(id); } catch (Exception ignored) {} });
            }
        }
    }

    private void unload(String id) {
        ScriptRuntime rt = runtimes.remove(id);
        if (rt != null) rt.close();
        statuses.put(id, "idle");
        statusErrors.remove(id);
        latencies.remove(id);
        latencyErrors.remove(id);
        measuring.remove(id);
        updateNotices.remove(id);
    }

    // MARK: - Latency

    JSONObject measureLatency(String id) {
        measuring.put(id, true);
        latencies.remove(id);
        latencyErrors.remove(id);
        try {
            ScriptRuntime rt = ensureRuntime(id);
            int ms = measureRuntimeLatency(rt);
            latencies.put(id, ms);
        } catch (Exception e) {
            latencyErrors.put(id, e.getMessage() != null ? e.getMessage() : "检测失败");
        } finally {
            measuring.remove(id);
        }
        return snapshotItem(id);
    }

    JSONArray measureAllLatencies() {
        List<String> ids = new ArrayList<>();
        synchronized (this) {
            for (JSONObject s : sources) {
                if (s.optBoolean("isEnabled", true)) ids.add(s.optString("id"));
            }
        }
        List<CompletableFuture<Void>> futs = new ArrayList<>();
        for (String id : ids) {
            futs.add(CompletableFuture.runAsync(() -> measureLatency(id), httpPool));
        }
        for (CompletableFuture<Void> f : futs) {
            try { f.get(20, TimeUnit.SECONDS); } catch (Exception ignored) {}
        }
        return snapshot();
    }

    private int measureRuntimeLatency(ScriptRuntime rt) throws Exception {
        List<String> candidates = new ArrayList<>();
        for (String p : Arrays.asList("wy", "tx", "kg", "kw")) {
            if (rt.capabilities.containsKey(p)) candidates.add(p);
        }
        if (candidates.isEmpty()) throw new IOException("脚本不支持可匹配的平台");
        Exception firstErr = null;
        for (String p : candidates) {
            try {
                JSONObject info = baseMusicInfo("海阔天空", "Beyond", "海阔天空", 326000, p);
                if ("wy".equals(p)) info.put("songmid", "347230");
                else if ("kw".equals(p)) info.put("songmid", "5886682");
                else if ("tx".equals(p)) {
                    info.put("songmid", "0003ZpE43y0mph");
                    info.put("strMediaMid", "0003ZpE43y0mph");
                    info.put("songId", 102065756L);
                } else if ("kg".equals(p)) {
                    info.put("hash", "53A1E983651B54C16B1C40D0E5D7706D");
                    info.put("songmid", "53A1E983651B54C16B1C40D0E5D7706D");
                    info.put("albumAudioId", "");
                }
                String tok = selectToken("standard", rt.capabilities.get(p));
                long start = System.nanoTime();
                String url = rt.musicUrl(p, tok, info);
                ProbeResult probe = probeAudio(url, 326000);
                if (!probe.ok) throw new IOException(probe.error != null ? probe.error : "音频服务器没有返回数据");
                long elapsedMs = (System.nanoTime() - start) / 1_000_000L;
                return (int) Math.max(1L, elapsedMs);
            } catch (Exception e) {
                if (firstErr == null) firstErr = e;
            }
        }
        throw firstErr != null ? firstErr : new IOException("检测失败");
    }

    // MARK: - Playback Resolution

    ResolvedStream resolve(JSONObject track, String quality, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        List<JSONObject> enabled = new ArrayList<>();
        synchronized (this) {
            for (JSONObject s : sources) {
                if (s.optBoolean("isEnabled", true)) enabled.add(s);
            }
        }
        if (enabled.isEmpty()) return null;

        String origin = track.optString("platform", "");
        if (origin.isEmpty()) origin = track.optString("mid", "").isEmpty() ? "netease" : "qq";
        long durationMs = sourceDurationMs(track);

        for (JSONObject src : enabled) {
            String id = src.optString("id");
            String scriptName = src.optString("name", "自定义音源");
            try {
                ScriptRuntime rt = ensureRuntime(id);
                List<String> plats = candidatePlatforms(origin, rt.capabilities);
                for (String p : plats) {
                    JSONObject info = buildMusicInfo(p, track, origin, api, qqAuth, extraAuth);
                    if (info == null) continue;
                    for (String tok : tokenChain(quality, rt.capabilities.get(p))) {
                        try {
                            String url = rt.musicUrl(p, tok, info);
                            ProbeResult probe = probeAudio(url, durationMs);
                            if (probe.refused) continue;
                            String requested = tokenToAntunesQuality(tok);
                            String served = (requested != null && !requested.isEmpty())
                                    ? requested
                                    : (probe.quality != null ? probe.quality : "standard");
                            double kbps = probe.bps > 0 ? probe.bps / 1000.0
                                    : (probe.byteCount > 0 && durationMs > 10_000 ? (probe.byteCount * 8.0) / durationMs : 0.0);
                            boolean isFlac = probe.isFlac || (!probe.isMp4 && (
                                "lossless".equals(served) || "hires".equals(served)
                                || "jyeffect".equals(served) || "sky".equals(served) || "jymaster".equals(served)));
                            return new ResolvedStream(url, served, scriptName, p, isFlac, kbps);
                        } catch (Exception ignored) {}
                    }
                }
            } catch (Exception ignored) {}
        }
        return null;
    }

    private record LookupKey(String owner, long session, String origin, long track, String scripts) {}
    private record MatchKey(LookupKey track, String platform) {}
    private record CatalogMatch(long checkedAt, JSONObject info) {}
    private record MenuRow(String sourceId, String sourceName, String platform, String token, String quality,
                           long byteCount, String format, double bitrateKbps) {
        List<String> key() { return Compat.listOf(sourceId, platform, token); }
        JSONObject json(boolean previous) throws Exception {
            JSONObject obj = new JSONObject().put("sourceID", sourceId).put("sourceName", sourceName).put("platform", platform)
                    .put("token", token).put("quality", quality).put("previous", previous)
                    .put("byteCount", byteCount).put("format", format);
            if (bitrateKbps > 0) obj.put("bitrateKbps", bitrateKbps);
            return obj;
        }
    }
    private record RecentRow(long checkedAt, MenuRow row) {}

    private static final long DISCOVERY_TTL = 10 * 60 * 1000L;
    private final LinkedHashMap<MatchKey, CatalogMatch> catalogMatches = new LinkedHashMap<>(32, .75f, true);
    private final LinkedHashMap<LookupKey, List<RecentRow>> recentOptions = new LinkedHashMap<>(32, .75f, true);

    private LookupKey lookupKey(JSONObject track, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        return new LookupKey(OfflineDownload.owner(api, qqAuth, extraAuth), api.sessionEpoch(),
                PlaybackSources.originalPlatform(track), track.optLong("id"), audioSourceSignature());
    }

    private static boolean fresh(long checkedAt, long now) { return now - checkedAt < DISCOVERY_TTL; }

    private synchronized void rememberOptions(LookupKey key, List<ProbeRow> found) {
        if (found.isEmpty() || key.track() <= 0 || key.scripts().isEmpty()) return;
        long now = android.os.SystemClock.elapsedRealtime();
        var rows = new LinkedHashMap<List<String>, RecentRow>();
        for (var row : found) {
            var option = row.menuRow();
            rows.put(option.key(), new RecentRow(now, option));
        }
        for (var old : recentOptions.getOrDefault(key, Compat.listOf())) {
            if (fresh(old.checkedAt(), now)) rows.putIfAbsent(old.row().key(), old);
        }
        recentOptions.put(key, new ArrayList<>(rows.values()));
        if (recentOptions.size() > 80) recentOptions.remove(recentOptions.keySet().iterator().next());
    }

    private synchronized List<MenuRow> previousOptions(LookupKey key) {
        long now = android.os.SystemClock.elapsedRealtime();
        List<MenuRow> rows = new ArrayList<>();
        for (var old : recentOptions.getOrDefault(key, Compat.listOf())) {
            if (fresh(old.checkedAt(), now)) rows.add(old.row());
        }
        return rows;
    }

    JSONArray availableQualities(JSONObject track, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth,
                                 Consumer<JSONObject> onVerified) {
        LookupKey key = lookupKey(track, api, qqAuth, extraAuth);
        var found = scanVerified(track, api, qqAuth, extraAuth, key, null, false, false, row -> {
            if (!key.equals(lookupKey(track, api, qqAuth, extraAuth))) return;
            try { onVerified.accept(row.menuRow().json(false)); }
            catch (Exception ignored) {}
        });
        JSONArray qualities = new JSONArray();
        if (!key.equals(lookupKey(track, api, qqAuth, extraAuth))) return qualities;
        rememberOptions(key, found);
        var verifiedNow = new java.util.HashSet<List<String>>();
        for (var result : found) {
            var row = result.menuRow();
            try { if (verifiedNow.add(row.key())) qualities.put(row.json(false)); }
            catch (Exception ignored) {}
        }
        // An empty refresh must not discard probes already verified by the player.
        for (var row : previousOptions(key)) {
            try { if (!verifiedNow.contains(row.key())) qualities.put(row.json(true)); }
            catch (Exception ignored) {}
        }
        return qualities;
    }

    private JSONObject catalogMusicInfo(String platform, JSONObject track, LookupKey key, MusicApi api,
                                        QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        if (key.track() <= 0) return buildMusicInfo(platform, track, key.origin(), api, qqAuth, extraAuth);
        MatchKey matchKey = new MatchKey(key, platform);
        synchronized (catalogMatches) {
            CatalogMatch known = catalogMatches.get(matchKey);
            if (known != null && fresh(known.checkedAt(), android.os.SystemClock.elapsedRealtime())) return known.info();
        }
        JSONObject info = buildMusicInfo(platform, track, key.origin(), api, qqAuth, extraAuth);
        if (info != null && key.equals(lookupKey(track, api, qqAuth, extraAuth))) {
            synchronized (catalogMatches) {
                catalogMatches.put(matchKey, new CatalogMatch(android.os.SystemClock.elapsedRealtime(), info));
                if (catalogMatches.size() > 240) catalogMatches.remove(catalogMatches.keySet().iterator().next());
            }
        }
        return info;
    }

    private synchronized String audioSourceSignature() {
        StringBuilder signature = new StringBuilder();
        for (JSONObject source : sources) if (source.optBoolean("isEnabled", true))
            signature.append(source.optString("id")).append(':').append(source.optLong("importedAt")).append(';');
        return signature.toString();
    }

    /** 同曲同档位已经整首落在本地缓存里的文件（跨进程重启需索引配合），没有就返回 null。 */
    void evictTrackCache(long trackId) {
        audioFiles.evictTrack(trackId);
    }

    void clearCachedAudio(String activePath) { audioFiles.clearCachedAudio(activePath); }

    CustomAudioFiles.Lease cachedAudio(JSONObject track, String requested, String owner) {
        try {
            if (track.has("pc") || !track.optString("kugouCloudAudioId").isEmpty()) return null;
            String quality = MusicApi.normalizeQuality(requested);
            String scripts = audioSourceSignature();
            if (scripts.isEmpty()) return null;
            var key = new CustomAudioFiles.Key(owner, PlaybackSources.originalPlatform(track), track.getLong("id"), quality, scripts);
            return audioFiles.lookup(key);
        } catch (Exception ignored) { return null; }
    }

    CustomAudioFiles.Lease acquireAudio(JSONObject track, String requested, String owner, ResolvedStream selected,
                                        MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) throws Exception {
        if (track.has("pc") || !track.optString("kugouCloudAudioId").isEmpty()) throw new IOException("云盘歌曲不使用自定义音源");
        String quality = MusicApi.normalizeQuality(requested);
        String scripts = audioSourceSignature();
        if (scripts.isEmpty()) throw new IOException("暂无启用的自定义音源");
        var key = new CustomAudioFiles.Key(owner, PlaybackSources.originalPlatform(track), track.getLong("id"), quality, scripts);
        return audioFiles.acquire(key, selected != null, () -> {
            requireAudioScope(owner, scripts, api, qqAuth, extraAuth);
            ResolvedStream first = selected != null ? selected : bestAvailable(track, quality, api, qqAuth, extraAuth);
            if (first == null) throw new IOException("当前歌曲暂无完整音源");
            requireAudioScope(owner, scripts, api, qqAuth, extraAuth);
            try { return fetchAudio(track, quality, first); }
            catch (IOException invalid) {
                if (selected != null) throw invalid;
                requireAudioScope(owner, scripts, api, qqAuth, extraAuth);
                LookupKey lookup = lookupKey(track, api, qqAuth, extraAuth);
                var alternatives = scanVerified(track, api, qqAuth, extraAuth, lookup, quality, false, false, null);
                rememberOptions(lookup, alternatives);
                alternatives.sort((a, b) -> Integer.compare(b.rank(), a.rank()));
                var attempted = new java.util.HashSet<String>();
                attempted.add(first.url);
                for (var row : alternatives) {
                    var candidate = row.candidate();
                    if (!attempted.add(candidate.stream().url)) continue;
                    requireAudioScope(owner, scripts, api, qqAuth, extraAuth);
                    try { return fetchAudio(track, candidate.selectionTier(), candidate.stream()); }
                    catch (IOException ignored) {}
                }
                throw invalid;
            }
        });
    }

    private void requireAudioScope(String owner, String scripts, MusicApi api, QQMusicAuth qqAuth,
                                   ExtraPlatformAuth extraAuth) throws IOException {
        if (Thread.currentThread().isInterrupted() || !owner.equals(OfflineDownload.owner(api, qqAuth, extraAuth))
                || !scripts.equals(audioSourceSignature())) throw new IOException("播放账号或音源已切换");
    }

    private CustomAudioFiles.Audio fetchAudio(JSONObject track, String tier, ResolvedStream stream) throws IOException {
        if (!audioDirectory.isDirectory() && !audioDirectory.mkdirs() && !audioDirectory.isDirectory())
            throw new IOException("音频缓存目录创建失败");
        File file = File.createTempFile("clip-", ".audio", audioDirectory);
        HttpURLConnection connection = null;
        boolean keep = false;
        try {
            URL currentUrl = new URL(stream.url);
            int status = -1;
            for (int hop = 0; hop < 5; hop++) {
                connection = (HttpURLConnection) currentUrl.openConnection();
                connection.setInstanceFollowRedirects(false);
                connection.setConnectTimeout(15000);
                connection.setReadTimeout(30000);
                connection.setRequestProperty("Accept-Encoding", "identity");
                connection.setRequestProperty("User-Agent", "Mozilla/5.0");
                status = connection.getResponseCode();
                if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
                    String location = connection.getHeaderField("Location");
                    connection.disconnect();
                    connection = null;
                    if (location == null || location.trim().isEmpty()) throw new IOException("服务端重定向无效");
                    currentUrl = new URL(currentUrl, location.trim());
                    continue;
                }
                break;
            }
            if (connection == null) throw new IOException("服务端重定向过多");
            long bytes = 0, expected = connection.getContentLengthLong();
            long limit = 600L * 1024 * 1024;
            if (expected > limit || (status != 200 && (status != 206 ||
                    !OfflineDownload.completeRange(connection.getHeaderField("Content-Range"), expected))))
                throw new IOException("服务端未返回完整音频");
            try (InputStream in = connection.getInputStream(); FileOutputStream out = new FileOutputStream(file)) {
                byte[] buffer = new byte[32768];
                for (int n; (n = in.read(buffer)) != -1; ) {
                    bytes += n;
                    if (bytes > limit || Thread.currentThread().isInterrupted()) throw new IOException("音频传输中止");
                    out.write(buffer, 0, n);
                }
                out.getFD().sync();
            }
            if (expected > 0 && bytes != expected) throw new IOException("音频下载不完整");
            String actual = OfflineDownload.verify(file, sourceDurationMs(track));
            String shown = (stream.quality != null && !stream.quality.isEmpty()) ? stream.quality : actual;
            keep = true;
            return new CustomAudioFiles.Audio(file, shown, stream.scriptName, stream.sourcePlatform,
                    stream.isFlac || "lossless".equals(shown) || "hires".equals(shown)
                            || "jyeffect".equals(shown) || "sky".equals(shown) || "jymaster".equals(shown));
        } finally {
            if (connection != null) connection.disconnect();
            if (!keep) file.delete();
        }
    }

    ResolvedStream bestAvailable(JSONObject track, String ceiling, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        return bestAvailable(track, ceiling, null, api, qqAuth, extraAuth);
    }

    ResolvedStream bestAvailable(JSONObject track, String ceiling, String exactTier, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        LookupKey key = lookupKey(track, api, qqAuth, extraAuth);
        boolean strict = exactTier != null && !exactTier.isEmpty();
        int minRank = strict ? customTierRank(exactTier) : -1;
        // 播放链路：路径优先拿到首个可用平台即停；音质优先（strict）只探测达标档位，未达标时继续探后续平台/脚本。
        var found = scanVerified(track, api, qqAuth, extraAuth, key, ceiling, minRank, strict, !strict, null);
        if (!key.equals(lookupKey(track, api, qqAuth, extraAuth))) return null;
        if (!strict) rememberOptions(key, found);
        ProbeRow best = null;
        for (var row : found) {
            if (strict && row.rank() < minRank) continue;
            if (best == null || row.rank() > best.rank()) best = row;
        }
        return best != null ? best.candidate().stream() : null;
    }

    private record VerifiedCandidate(ResolvedStream stream, String selectionTier, long byteCount, String format, double bitrateKbps) {}
    private record ProbeRow(String sourceId, String token, VerifiedCandidate candidate) {
        int rank() { return customTierRank(candidate.selectionTier()); }
        MenuRow menuRow() {
            var stream = candidate.stream();
            return new MenuRow(sourceId, stream.scriptName, stream.sourcePlatform, token, stream.quality,
                    candidate.byteCount(), candidate.format(), candidate.bitrateKbps());
        }
    }

    private static int customTierRank(String quality) {
        return MusicApi.QUALITY_LEVELS.size() - 1 - MusicApi.QUALITY_LEVELS.indexOf(MusicApi.normalizeQuality(quality));
    }

    // The token selects the provider's rendition; the badge only reports what the file verifies.
    private static String selectionTier(String requested, String measured, boolean isMp4, double bitrate) {
        if ("jymaster".equals(requested) && "hires".equals(measured)) return requested;
        if (("sky".equals(requested) || "jyeffect".equals(requested)) &&
                ("hires".equals(measured) || "lossless".equals(measured) || (isMp4 && bitrate >= 240_000))) return requested;
        return measured;
    }

    private record PlatformInfo(String platform, JSONObject info) {}

    private List<ProbeRow> scanVerified(JSONObject track, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth,
                                        LookupKey key, String ceiling, boolean stopAtExact, boolean firstFoundOnly,
                                        Consumer<ProbeRow> onVerified) {
        return scanVerified(track, api, qqAuth, extraAuth, key, ceiling, -1, stopAtExact, firstFoundOnly, onVerified);
    }

    private List<ProbeRow> scanVerified(JSONObject track, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth,
                                        LookupKey key, String ceiling, int minRank, boolean stopAtExact, boolean firstFoundOnly,
                                        Consumer<ProbeRow> onVerified) {
        List<JSONObject> enabled = new ArrayList<>();
        synchronized (this) {
            for (JSONObject source : sources) if (source.optBoolean("isEnabled", true)) enabled.add(source);
        }
        String origin = key.origin();
        long duration = sourceDurationMs(track);
        int maxRank = ceiling == null ? Integer.MAX_VALUE : customTierRank(ceiling);
        int targetRank = minRank >= 0 ? minRank : maxRank;
        List<ProbeRow> results = new ArrayList<>();
        for (var source : enabled) {
            if (Thread.currentThread().isInterrupted()) break;
            String id = source.optString("id");
            String name = source.optString("name", "自定义音源");
            var ready = new ExecutorCompletionService<PlatformInfo>(platformProbes);
            var tasks = new ArrayList<Future<PlatformInfo>>();
            try {
                ScriptRuntime runtime = ensureRuntime(id);
                for (String platform : candidatePlatforms(origin, runtime.capabilities))
                    tasks.add(ready.submit(() -> new PlatformInfo(platform, catalogMusicInfo(platform, track, key, api, qqAuth, extraAuth))));
                // The picker consumes ready matches; playback keeps its priority order. LX requests stay serial per scan.
                for (var task : tasks) {
                    PlatformInfo match;
                    try { match = (onVerified == null ? task : ready.take()).get(); }
                    catch (ExecutionException failedPlatform) { continue; }
                    if (match.info() == null) continue;
                    var rows = probePlatform(runtime, id, name, match.platform(), match.info(), duration,
                                             maxRank, minRank, stopAtExact, firstFoundOnly, onVerified);
                    long now = SystemClock.elapsedRealtime();
                    for (ProbeRow row : rows)
                        verifiedHits.put(hitKey(track.optLong("id"), row.sourceId(),
                                row.candidate().stream().sourcePlatform, row.token()), new VerifiedHit(row.candidate().stream(), now));
                    results.addAll(rows);
                    if (firstFoundOnly && !rows.isEmpty()) return results;
                    if (stopAtExact && !rows.isEmpty() && rows.get(rows.size()-1).rank() >= targetRank)
                        return results;
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                break;
            } catch (Exception ignored) {
            } finally {
                for (var task : tasks) if (!task.isDone()) task.cancel(true);
            }
        }
        return results;
    }

    private static List<ProbeRow> probePlatform(ScriptRuntime runtime, String sourceId, String name, String platform,
                                                 JSONObject info, long duration, int maxRank, int minRank, boolean stopAtExact,
                                                 boolean firstFoundOnly, Consumer<ProbeRow> onVerified) {
        List<String> declared = runtime.capabilities.get(platform);
        List<String> tokens = new ArrayList<>();
        for (String tier : TOKEN_ORDER) {
            if (declared != null) for (String token : declared) {
                if (tier.equalsIgnoreCase(token)) { tokens.add(token); break; }
            }
        }
        if (tokens.isEmpty()) tokens.addAll(Compat.listOf("128k", "320k", "flac", "flac24bit"));
        Collections.reverse(tokens);
        List<String> candidateTokens = new ArrayList<>();
        for (String token : tokens) {
            int rank = customTierRank(tokenToAntunesQuality(token));
            if (rank <= maxRank && (minRank < 0 || rank >= minRank)) candidateTokens.add(token);
        }
        if (candidateTokens.isEmpty()) {
            if (minRank >= 0) return Collections.emptyList();
            if (!tokens.isEmpty()) candidateTokens.add(tokens.get(tokens.size() - 1));
        }
        int targetRank = minRank >= 0 ? minRank : maxRank;
        List<ProbeRow> rows = new ArrayList<>();
        for (String token : candidateTokens) {
            if (Thread.currentThread().isInterrupted()) break;
            try {
                String url = runtime.musicUrl(platform, token, info);
                VerifiedCandidate candidate = verifiedStream(url, duration, token, name, platform);
                if (candidate == null) continue;
                ProbeRow row = new ProbeRow(sourceId, token, candidate);
                if (minRank >= 0 && row.rank() < minRank) continue;
                if (minRank < 0 && !candidateTokens.equals(Collections.singletonList(tokens.get(tokens.size() - 1))) && row.rank() > maxRank) continue;
                rows.add(row);
                if (onVerified != null) onVerified.accept(row);
                if (firstFoundOnly) break;
                if (stopAtExact && row.rank() >= targetRank) break;
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                break;
            } catch (Exception ignored) {}
        }
        return rows;
    }

    ResolvedStream resolveCandidate(JSONObject track, JSONObject candidate, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) throws Exception {
        String sourceID = candidate.optString("sourceID"), platform = candidate.optString("platform"), token = candidate.optString("token");
        JSONObject source = null;
        synchronized (this) {
            for (JSONObject item : sources) if (item.optBoolean("isEnabled", true) && sourceID.equals(item.optString("id"))) { source = item; break; }
        }
        if (source == null || !TOKEN_ORDER.contains(token.toLowerCase(Locale.ROOT))) return null;
        VerifiedHit hit = verifiedHits.get(hitKey(track.optLong("id"), sourceID, platform, token));
        if (hit != null && SystemClock.elapsedRealtime() - hit.at < VERIFIED_TTL_MS) return hit.stream;
        ScriptRuntime runtime = ensureRuntime(sourceID);
        LookupKey key = lookupKey(track, api, qqAuth, extraAuth);
        if (!candidatePlatforms(key.origin(), runtime.capabilities).contains(platform)) return null;
        JSONObject info = catalogMusicInfo(platform, track, key, api, qqAuth, extraAuth);
        if (info == null) return null;
        String url = runtime.musicUrl(platform, token, info);
        VerifiedCandidate verified = verifiedStream(url, sourceDurationMs(track), token,
                source.optString("name", "自定义音源"), platform);
        if (verified == null || !key.equals(lookupKey(track, api, qqAuth, extraAuth))) return null;
        rememberOptions(key, Compat.listOf(new ProbeRow(sourceID, token, verified)));
        return verified.stream();
    }

    private static VerifiedCandidate verifiedStream(String url, long duration, String token, String source, String platform) {
        if (url == null || (!url.startsWith("http://") && !url.startsWith("https://"))) return null;
        ProbeResult probe = probeAudio(url, duration);
        if (probe.refused) return null;
        String declared = tokenToAntunesQuality(token);
        String served = (declared != null && !declared.isEmpty())
                ? declared
                : (probe.quality != null ? probe.quality : ("320k".equalsIgnoreCase(token) ? "exhigh" : "standard"));
        if (!probe.ok || !probe.codaRecognized) {
            boolean highTier = Arrays.asList("lossless", "hires", "jyeffect", "sky", "jymaster").contains(served);
            boolean isFlac = url.toLowerCase(Locale.ROOT).contains(".flac") || highTier;
            ResolvedStream fallback = new ResolvedStream(url, served, source, platform, isFlac, 0.0);
            String fmt = isFlac ? "FLAC" : (url.toLowerCase(Locale.ROOT).contains(".m4a") ? "M4A" : "MP3");
            return new VerifiedCandidate(fallback, served, -1L, fmt, 0.0);
        }
        double kbps = probe.bps > 0 ? probe.bps / 1000.0
                : (probe.byteCount > 0 && duration > 10_000 ? (probe.byteCount * 8.0) / duration : 0.0);
        ResolvedStream stream = new ResolvedStream(url, served, source, platform, probe.isFlac, kbps);
        String format = probe.isFlac ? "FLAC" : probe.isMp4 ? "M4A" : "MP3";
        return new VerifiedCandidate(stream, served, probe.byteCount, format, kbps);
    }

    private List<String> candidatePlatforms(String origin, Map<String, List<String>> caps) {
        String own = "netease".equals(origin) ? "wy"
            : "qq".equals(origin) ? "tx"
            : "kugou".equals(origin) ? "kg"
            : "bodian".equals(origin) ? "kw"
            : "qishui".equals(origin) ? (caps.containsKey("qs") ? "qs" : "qsvip")
            : null;
        List<String> order = new ArrayList<>();
        if (own != null) order.add(own);
        for (String p : SEARCHABLE_PLATFORMS) {
            if (!p.equals(own)) order.add(p);
        }
        List<String> out = new ArrayList<>();
        for (String p : order) {
            if (caps.containsKey(p)) out.add(p);
        }
        return out;
    }

    private JSONObject buildMusicInfo(String platform, JSONObject track, String origin,
                                      MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        try {
            String name = track.optString("name", "");
            String artist = PlaybackSources.artist(track);
            List<String> artists = PlaybackSources.artistNames(track);
            String rawQuery = name + (artists.isEmpty() ? "" : " " + artists.get(0));
            String stripped = name.replaceAll("[（(\\[【][^）)\\]】]*[）)\\]】]", " ").replaceAll("\\s*[-–—]\\s*(?:live|remaster.*)$", "").trim();
            String altQuery = stripped.isEmpty() ? rawQuery : (stripped + (artists.isEmpty() ? "" : " " + artists.get(0))).trim();
            List<String> queries = altQuery.equals(rawQuery) ? Collections.singletonList(rawQuery) : Arrays.asList(rawQuery, altQuery);
            String album = "";
            JSONObject alObj = track.optJSONObject("album");
            if (alObj != null) album = alObj.optString("name", "");
            else album = track.optString("album", "");
            long dur = sourceDurationMs(track);
            JSONObject info = baseMusicInfo(name, artist, album, dur, platform);

            if ("wy".equals(platform)) {
                if ("netease".equals(origin) && track.optLong("id", 0L) > 0) {
                    info.put("songmid", String.valueOf(track.optLong("id")));
                    return info;
                }
                if (api != null) {
                    for (String query : queries) {
                        JSONObject res = api.request("/cloudsearch/pc", new JSONObject().put("s", query).put("type", 1).put("limit", 10).put("offset", 0).put("total", true), api.sessionEpoch()).optJSONObject("result");
                        JSONArray songs = res != null ? res.optJSONArray("songs") : null;
                        for (int i = 0; songs != null && i < songs.length(); i++) {
                            JSONObject c = songs.optJSONObject(i);
                            if (c != null && PlaybackSources.matches(track, c)) {
                                info.put("songmid", String.valueOf(c.optLong("id")));
                                return info;
                            }
                        }
                    }
                }
                return null;
            }
            if ("tx".equals(platform)) {
                String mid = "qq".equals(origin) ? track.optString("mid", "") : "";
                String mediaMid = "qq".equals(origin) ? track.optString("mediaMid", "") : "";
                long songId = "qq".equals(origin) ? track.optLong("id", 0L) : 0L;
                if (mid.isEmpty() && qqAuth != null) {
                    for (String query : queries) {
                        JSONObject res = qqAuth.search(query, 1, 10).optJSONObject("result");
                        JSONArray songs = res != null ? res.optJSONArray("songs") : null;
                        for (int i = 0; songs != null && i < songs.length(); i++) {
                            JSONObject c = songs.optJSONObject(i);
                            if (c != null && PlaybackSources.matches(track, c)) {
                                mid = c.optString("mid", "");
                                mediaMid = c.optString("mediaMid", mid);
                                songId = c.optLong("id", 0L);
                                break;
                            }
                        }
                        if (!mid.isEmpty()) break;
                    }
                }
                if (mid.isEmpty()) return null;
                info.put("songmid", mid);
                info.put("strMediaMid", mediaMid.isEmpty() ? mid : mediaMid);
                info.put("songId", songId);
                return info;
            }
            if ("kg".equals(platform)) {
                String hash = "kugou".equals(origin) ? track.optString("kugouHash", "") : "";
                String aa = "kugou".equals(origin) ? track.optString("kugouAlbumAudioId", "") : "";
                if (hash.isEmpty() && extraAuth != null) {
                    for (String query : queries) {
                        JSONObject res = extraAuth.search(query, 1, 10, "kugou");
                        JSONArray songs = res != null ? res.optJSONArray("songs") : null;
                        for (int i = 0; songs != null && i < songs.length(); i++) {
                            JSONObject c = songs.optJSONObject(i);
                            if (c != null && PlaybackSources.matches(track, c)) {
                                hash = c.optString("kugouHash", "");
                                aa = c.optString("kugouAlbumAudioId", "");
                                break;
                            }
                        }
                        if (!hash.isEmpty()) break;
                    }
                }
                if (hash.isEmpty()) return null;
                info.put("hash", hash.toUpperCase(Locale.ROOT));
                info.put("songmid", aa.isEmpty() ? hash.toUpperCase(Locale.ROOT) : aa);
                info.put("albumAudioId", aa);
                return info;
            }
            if ("kw".equals(platform)) {
                String rid = "bodian".equals(origin) ? track.optString("musicId", String.valueOf(track.optLong("id", 0L))) : "";
                if ((rid.isEmpty() || "0".equals(rid)) && extraAuth != null) {
                    for (String query : queries) {
                        JSONObject res = extraAuth.search(query, 1, 10, "bodian");
                        JSONArray songs = res != null ? res.optJSONArray("songs") : null;
                        for (int i = 0; songs != null && i < songs.length(); i++) {
                            JSONObject c = songs.optJSONObject(i);
                            if (c != null && PlaybackSources.matches(track, c)) {
                                rid = c.optString("musicId", String.valueOf(c.optLong("id", 0L)));
                                if (!rid.isEmpty() && !"0".equals(rid)) break;
                            }
                        }
                        if (!rid.isEmpty() && !"0".equals(rid)) break;
                    }
                }
                if (rid.isEmpty() || "0".equals(rid)) return null;
                info.put("songmid", rid);
                return info;
            }
            if ("qs".equals(platform) || "qsvip".equals(platform)) {
                String tid = "qishui".equals(origin) ? track.optString("qishuiTrackId", "") : "";
                if (tid.isEmpty() && extraAuth != null) {
                    for (String query : queries) {
                        JSONObject res = extraAuth.search(query, 1, 10, "qishui");
                        JSONArray songs = res != null ? res.optJSONArray("songs") : null;
                        for (int i = 0; songs != null && i < songs.length(); i++) {
                            JSONObject c = songs.optJSONObject(i);
                            if (c != null && PlaybackSources.matches(track, c)) {
                                tid = c.optString("qishuiTrackId", "");
                                if (!tid.isEmpty()) break;
                            }
                        }
                        if (!tid.isEmpty()) break;
                    }
                }
                if (tid.isEmpty()) return null;
                info.put("songmid", tid);
                return info;
            }
        } catch (Exception ignored) {}
        return null;
    }

    static long sourceDurationMs(JSONObject track) {
        if (track == null) return 0L;
        long duration = track.optLong("duration");
        if (duration <= 0) duration = track.optLong("dt", 0L);
        // 旧队列中的酷狗时长有秒值；脚本 interval 和音频校验都必须接收毫秒。
        return duration > 0 && duration < 6_000 && "kugou".equals(track.optString("platform"))
                ? duration * 1_000 : duration;
    }

    /**
     * 校验返回媒体的真实时长是否与期望歌曲时长严重不符（过滤广告/提示语音/短试听）。
     * 仅当原曲期望时长 >= 60s 时启用，避免误过滤本身只有几十秒的短曲/Interlude。
     */
    static boolean isDurationMismatch(double actualSec, double expectedSec) {
        if (expectedSec < 60.0 || !Double.isFinite(actualSec) || actualSec <= 0.0) return false;
        return actualSec < 25.0 || actualSec < expectedSec * 0.45;
    }

    private static double probeRemoteDurationSec(String address) {
        android.media.MediaMetadataRetriever retriever = new android.media.MediaMetadataRetriever();
        try {
            java.util.HashMap<String, String> headers = new java.util.HashMap<>();
            headers.put("User-Agent", USER_AGENT);
            retriever.setDataSource(address, headers);
            String dur = retriever.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION);
            if (dur == null || dur.isEmpty()) return -1.0;
            long ms = Long.parseLong(dur.trim());
            return ms > 0 ? ms / 1000.0 : -1.0;
        } catch (Throwable ignored) {
            return -1.0;
        } finally {
            try { retriever.release(); } catch (Throwable ignored) {}
        }
    }

    private static JSONObject baseMusicInfo(String name, String singer, String album, long durationMs, String source) throws Exception {
        long sec = Math.max(0L, durationMs / 1000L);
        String interval = String.format(Locale.US, "%02d:%02d", sec / 60, sec % 60);
        return new JSONObject()
            .put("name", name)
            .put("singer", singer)
            .put("albumName", album)
            .put("interval", interval)
            .put("source", source)
            .put("img", "")
            .put("albumId", "")
            .put("types", new JSONArray())
            .put("_types", new JSONObject())
            .put("typeUrl", new JSONObject());
    }

    private static List<String> tierTokens(String tier) {
        if ("standard".equals(tier)) return Collections.singletonList("128k");
        if ("higher".equals(tier) || "exhigh".equals(tier)) return Collections.singletonList("320k");
        if ("lossless".equals(tier)) return Collections.singletonList("flac");
        if ("hires".equals(tier)) return Arrays.asList("flac24bit", "hires");
        if ("jyeffect".equals(tier)) return Arrays.asList("jyeffect", "atmos", "viper_clear", "dolby");
        if ("sky".equals(tier)) return Arrays.asList("sky", "atmos_plus", "atmos_2", "viper_atmos", "atmos", "dolby");
        if ("jymaster".equals(tier)) return Arrays.asList("jymaster", "master", "viper_tape");
        return Collections.singletonList("320k");
    }

    private static List<String> defaultTokensForTier(String tier) {
        if ("jymaster".equals(tier)) return Arrays.asList("jymaster", "master");
        if ("sky".equals(tier)) return Arrays.asList("sky", "atmos_plus");
        if ("jyeffect".equals(tier)) return Arrays.asList("jyeffect", "atmos");
        if ("hires".equals(tier)) return Collections.singletonList("flac24bit");
        if ("lossless".equals(tier)) return Collections.singletonList("flac");
        if ("higher".equals(tier) || "exhigh".equals(tier)) return Collections.singletonList("320k");
        return Collections.singletonList("128k");
    }

    private static List<String> tierLadder(String quality) {
        if ("jymaster".equals(quality)) return Arrays.asList("jymaster", "sky", "jyeffect", "hires", "lossless", "exhigh", "standard");
        if ("sky".equals(quality)) return Arrays.asList("sky", "jyeffect", "hires", "lossless", "exhigh", "standard");
        if ("jyeffect".equals(quality)) return Arrays.asList("jyeffect", "hires", "lossless", "exhigh", "standard");
        if ("hires".equals(quality)) return Arrays.asList("hires", "lossless", "exhigh", "standard");
        if ("lossless".equals(quality)) return Arrays.asList("lossless", "exhigh", "standard");
        if ("higher".equals(quality) || "exhigh".equals(quality)) return Arrays.asList("exhigh", "standard");
        return Collections.singletonList("standard");
    }

    private static String selectToken(String quality, List<String> declared) {
        List<String> chain = tokenChain(quality, declared);
        return chain.isEmpty() ? "320k" : chain.get(0);
    }

    private static List<String> tokenChain(String quality, List<String> declared) {
        List<String> ladder = tierLadder(quality);
        List<String> out = new ArrayList<>();
        java.util.Set<String> seen = new java.util.HashSet<>();
        if (declared != null && !declared.isEmpty()) {
            // 脚本声明的标记大小写不统一（Master / Hires / JYMASTER 都见过），而
            // tokenToAntunesQuality 是按小写判档的：这里也按小写比对，否则母带档匹配不上，
            // ladder 直接落到环绕声（表现为「超清母带被降为高清环绕声」）。
            // 比对用小写，回传给脚本的仍是它自己声明的原样标记。
            java.util.Map<String, String> canonical = new java.util.HashMap<>();
            for (String token : declared) {
                if (token == null) continue;
                canonical.putIfAbsent(token.toLowerCase(Locale.ROOT), token);
            }
            for (String tier : ladder) {
                for (String tok : tierTokens(tier)) {
                    String original = canonical.get(tok);
                    if (original != null && seen.add(tok)) out.add(original);
                }
            }
            if (!out.isEmpty()) return out;
            for (String tok : TOKEN_ORDER) {
                String original = canonical.get(tok);
                if (original != null) return Collections.singletonList(original);
            }
            return Collections.singletonList(declared.get(0));
        }
        for (String tier : ladder) {
            for (String tok : defaultTokensForTier(tier)) {
                if (seen.add(tok)) out.add(tok);
            }
        }
        return out;
    }

    static String tokenToAntunesQuality(String tok) {
        if (tok == null) return "exhigh";
        String t = tok.toLowerCase(Locale.ROOT);
        if ("128k".equals(t)) return "standard";
        if ("320k".equals(t)) return "exhigh";
        if ("flac".equals(t)) return "lossless";
        if ("flac24bit".equals(t) || "hires".equals(t)) return "hires";
        if ("jyeffect".equals(t) || "atmos".equals(t) || "dolby".equals(t) || "viper_clear".equals(t)) return "jyeffect";
        if ("sky".equals(t) || "atmos_plus".equals(t) || "atmos_2".equals(t) || "viper_atmos".equals(t)) return "sky";
        if ("jymaster".equals(t) || "master".equals(t) || "viper_tape".equals(t)) return "jymaster";
        return "exhigh";
    }

    private static final class ProbeResult {
        boolean ok, refused, isFlac, isMp4, codaRecognized;
        long byteCount;
        double bps;
        String quality, error;
    }

    private static ProbeResult probeAudio(String address, long durationMs) {
        return probeAudio(address, durationMs, true);
    }

    private static ProbeResult probeAudio(String address, long durationMs, boolean ranged) {
        ProbeResult out = new ProbeResult();
        if (address == null || (!address.startsWith("http://") && !address.startsWith("https://"))) {
            out.refused = true;
            out.error = "返回的播放地址无效";
            return out;
        }
        HttpURLConnection conn = null;
        try {
            conn = (HttpURLConnection) new URL(address).openConnection();
            conn.setRequestMethod("GET");
            conn.setConnectTimeout(8000);
            conn.setReadTimeout(8000);
            conn.setInstanceFollowRedirects(true);
            conn.setRequestProperty("User-Agent", USER_AGENT);
            if (ranged) conn.setRequestProperty("Range", "bytes=0-41");
            int code = conn.getResponseCode();
            if (ranged && (code == 400 || code == 403 || code == 405 || code == 416)) {
                conn.disconnect();
                conn = null;
                return probeAudio(address, durationMs, false);
            }
            if (code < 200 || code >= 300) {
                out.refused = code >= 400 && code < 500;
                out.error = "播放地址已失效（HTTP " + code + "）";
                return out;
            }
            String ct = conn.getContentType();
            if (ct != null && (ct.toLowerCase(Locale.ROOT).contains("text/html") || ct.toLowerCase(Locale.ROOT).contains("application/json"))) {
                // 部分音源服务器给 Range 请求回落地页，整段请求才是音频；再试一次不带 Range。
                if (ranged) {
                    conn.disconnect();
                    conn = null;
                    return probeAudio(address, durationMs, false);
                }
                out.refused = true;
                out.error = "返回的不是音频文件";
                return out;
            }
            byte[] header = new byte[42];
            int read = 0;
            try (InputStream is = conn.getInputStream()) {
                while (read < 42) {
                    int n = is.read(header, read, 42 - read);
                    if (n < 0) break;
                    read += n;
                }
            }
            long total = -1L;
            if (code == 206) {
                String cr = conn.getHeaderField("Content-Range");
                if (cr != null && cr.contains("/")) {
                    try { total = Long.parseLong(cr.substring(cr.lastIndexOf('/') + 1).trim()); } catch (Exception ignored) {}
                }
            } else {
                total = conn.getContentLengthLong();
            }
            boolean hasFlacTag = false;
            for (int i = 0; i <= read - 4; i++) {
                if (header[i] == 'f' && header[i + 1] == 'L' && header[i + 2] == 'a' && header[i + 3] == 'C') {
                    hasFlacTag = true;
                    break;
                }
            }
            boolean isFlac = hasFlacTag || (ct != null && ct.toLowerCase(Locale.ROOT).contains("flac"));
            boolean isMp4 = (read >= 8 && header[4] == 'f' && header[5] == 't' && header[6] == 'y' && header[7] == 'p')
                    || (read >= 2 && (header[0] & 0xff) == 0xff && (header[1] & 0xf6) == 0xf0);
            boolean isOgg = read >= 4 && header[0] == 'O' && header[1] == 'g' && header[2] == 'g' && header[3] == 'S';
            boolean isWav = read >= 4 && header[0] == 'R' && header[1] == 'I' && header[2] == 'F' && header[3] == 'F';
            double seconds = durationMs / 1000.0;
            if (total > 0 && seconds > 10) {
                double bps = (total * 8.0) / seconds;
                out.bps = bps;
                double minBps = isMp4 ? 48_000.0 : 96_000.0;
                if (bps < minBps) {
                    out.refused = true;
                    out.error = "仅提供试听片段";
                    return out;
                }
                if (!isFlac) {
                    out.quality = bps >= 240_000.0 ? "exhigh" : "standard";
                }
            }
            out.isFlac = isFlac;
            out.isMp4 = isMp4;
            out.byteCount = total;
            out.codaRecognized = isFlac || isMp4 || isOgg || isWav
                    || (read >= 3 && header[0] == 'I' && header[1] == 'D' && header[2] == '3')
                    || (read >= 2 && (header[0] & 0xff) == 0xff && (header[1] & 0xe0) == 0xe0 && (header[1] & 0x06) != 0);
            double flacActualSec = -1.0;
            if (isFlac) {
                if (read == 42 && (header[4] & 0x7f) == 0 && header[5] == 0 && header[6] == 0 && header[7] == 34) {
                    long info = 0L;
                    for (int i = 18; i < 26; i++) {
                        info = (info << 8) | (header[i] & 0xFFL);
                    }
                    long sampleRate = (info >>> 44);
                    long bitDepth = ((info >>> 36) & 31L) + 1L;
                    long totalSamples = info & 0x0000_000F_FFFF_FFFFL;
                    if (sampleRate > 0 && totalSamples > 0) {
                        flacActualSec = totalSamples / (double) sampleRate;
                    }
                    if (sampleRate > 0) {
                        out.quality = (sampleRate > 48_000L || bitDepth > 16L) ? "hires" : "lossless";
                    } else {
                        out.quality = "lossless";
                    }
                } else {
                    out.quality = "lossless";
                }
            }
            if (seconds >= 60.0) {
                double actualSec = flacActualSec > 0 ? flacActualSec : probeRemoteDurationSec(address);
                if (actualSec > 0 && isDurationMismatch(actualSec, seconds)) {
                    out.refused = true;
                    out.error = "媒体时长不符（疑似广告或试听片段）";
                    return out;
                }
            }
            out.ok = true;
            return out;
        } catch (Exception e) {
            out.error = e.getMessage();
            // 部分音源对 Range 请求直接超时/断流，整段请求却正常；再给一次无 Range 的机会。
            if (ranged) return probeAudio(address, durationMs, false);
            return out;
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    // MARK: - Runtime Management

    private ScriptRuntime ensureRuntime(String id) throws Exception {
        ScriptRuntime existing = runtimes.get(id);
        if (existing != null && existing.ready) return existing;

        JSONObject source = null;
        synchronized (this) {
            for (JSONObject s : sources) {
                if (id.equals(s.optString("id"))) { source = new JSONObject(s.toString()); break; }
            }
        }
        if (source == null) throw new IOException("音源不存在");
        statuses.put(id, "loading");
        statusErrors.remove(id);
        ScriptRuntime rt = new ScriptRuntime(id, source);
        try {
            Map<String, List<String>> caps = rt.start();
            runtimes.put(id, rt);
            if (caps.isEmpty()) {
                statuses.put(id, "failed");
                statusErrors.put(id, "脚本没有声明可用的平台");
            } else {
                statuses.put(id, "ready");
                statusErrors.remove(id);
                JSONObject capObj = new JSONObject();
                for (Map.Entry<String, List<String>> e : caps.entrySet()) {
                    JSONArray a = new JSONArray();
                    for (String q : e.getValue()) a.put(q);
                    capObj.put(e.getKey(), a);
                }
                synchronized (this) {
                    for (JSONObject s : sources) {
                        if (id.equals(s.optString("id"))) { s.put("capabilities", capObj); break; }
                    }
                    saveToDisk();
                }
            }
            return rt;
        } catch (Exception e) {
            rt.close();
            statuses.put(id, "failed");
            statusErrors.put(id, e.getMessage() != null ? e.getMessage() : "加载失败");
            throw e;
        }
    }

    // MARK: - Sandbox WebView Runtime

    private final class ScriptRuntime {
        final String id;
        final JSONObject source;
        final String key = UUID.randomUUID().toString();
        volatile WebView webView;
        volatile boolean ready = false;
        volatile boolean closed = false;
        Map<String, List<String>> capabilities = Collections.emptyMap();
        private final CompletableFuture<Map<String, List<String>>> initFuture = new CompletableFuture<>();
        private final Map<String, CompletableFuture<String>> pendingCalls = new ConcurrentHashMap<>();

        ScriptRuntime(String id, JSONObject source) {
            this.id = id;
            this.source = source;
        }

        Map<String, List<String>> start() throws Exception {
            CompletableFuture<Void> pageReady = new CompletableFuture<>();
            ui.post(() -> {
                if (closed) { pageReady.completeExceptionally(new IOException("closed")); return; }
                try {
                    WebView wv = new WebView(appContext);
                    WebSettings ws = wv.getSettings();
                    ws.setJavaScriptEnabled(true);
                    ws.setDomStorageEnabled(false);
                    ws.setAllowFileAccess(false);
                    ws.setAllowContentAccess(false);
                    wv.addJavascriptInterface(new HostBridge(), "__antunes_android_host__");
                    wv.setWebViewClient(new WebViewClient() {
                        @Override public void onPageFinished(WebView view, String url) {
                            pageReady.complete(null);
                        }
                        @Override public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                            Log.w("Antunes", "CustomSource runtime render process gone, didCrash=" + (detail != null && detail.didCrash()));
                            ready = false;
                            IOException err = new IOException("音源运行环境已重置");
                            pageReady.completeExceptionally(err);
                            initFuture.completeExceptionally(err);
                            for (CompletableFuture<String> f : pendingCalls.values()) {
                                f.completeExceptionally(err);
                            }
                            pendingCalls.clear();
                            if (ScriptRuntime.this.webView == view) {
                                ScriptRuntime.this.webView = null;
                            }
                            try { view.destroy(); } catch (Exception ignored) {}
                            return true;
                        }
                    });
                    this.webView = wv;
                    wv.loadDataWithBaseURL("https://lx-sandbox.local/", "<!doctype html><html><body></body></html>", "text/html", "UTF-8", null);
                } catch (Exception e) {
                    pageReady.completeExceptionally(e);
                }
            });
            pageReady.get(8, TimeUnit.SECONDS);

            JSONObject info = new JSONObject();
            info.put("name", source.optString("name", ""));
            info.put("description", source.optString("summary", ""));
            info.put("version", source.optString("version", ""));
            info.put("author", source.optString("author", ""));
            info.put("homepage", source.optString("homepage", ""));
            info.put("rawScript", source.optString("script", ""));

            String setupJs = LX_PRELOAD_JS
                + "\nglobalThis.__antunes_setup__(" + JSONObject.quote(key) + "," + info.toString() + ");";
            evalOnUi(setupJs);
            evalOnUi("try{\n" + source.optString("script", "") + "\n}catch(e){__antunes_android_host__.call(" + JSONObject.quote(key) + ",'initError',String(e&&e.message||e));}");

            Map<String, List<String>> caps = initFuture.get(12, TimeUnit.SECONDS);
            this.capabilities = caps;
            this.ready = true;
            return caps;
        }

        String musicUrl(String platform, String quality, JSONObject musicInfo) throws Exception {
            if (closed || !ready) throw new IOException("音源脚本未加载");
            String callId = UUID.randomUUID().toString();
            CompletableFuture<String> fut = new CompletableFuture<>();
            pendingCalls.put(callId, fut);
            try {
                JSONObject payload = new JSONObject()
                    .put("id", callId)
                    .put("source", platform)
                    .put("action", "musicUrl")
                    .put("info", new JSONObject().put("type", quality).put("musicInfo", musicInfo));
                callNativeJs("call", payload.toString());
                return fut.get(12, TimeUnit.SECONDS);
            } finally {
                pendingCalls.remove(callId);
            }
        }

        void close() {
            closed = true;
            ready = false;
            initFuture.completeExceptionally(new IOException("音源已卸载"));
            for (CompletableFuture<String> f : pendingCalls.values()) {
                f.completeExceptionally(new IOException("音源已卸载"));
            }
            pendingCalls.clear();
            ui.post(() -> {
                WebView wv = webView;
                webView = null;
                if (wv != null) {
                    try { wv.stopLoading(); wv.destroy(); } catch (Exception ignored) {}
                }
            });
        }

        private void evalOnUi(String js) {
            ui.post(() -> {
                WebView wv = webView;
                if (wv != null && !closed) wv.evaluateJavascript(js, null);
            });
        }

        private void callNativeJs(String action, String jsonPayload) {
            evalOnUi("if(globalThis.__antunes_native__)globalThis.__antunes_native__("
                + JSONObject.quote(key) + "," + JSONObject.quote(action) + "," + JSONObject.quote(jsonPayload) + ");");
        }

        final class HostBridge {
            @JavascriptInterface
            public void call(String callerKey, String action, String payload) {
                if (!key.equals(callerKey) || closed) return;
                try {
                    if ("initError".equals(action)) {
                        initFuture.completeExceptionally(new IOException("脚本错误：" + payload));
                        return;
                    }
                    JSONObject data = (payload != null && payload.startsWith("{")) ? new JSONObject(payload) : new JSONObject();
                    switch (action) {
                        case "inited": {
                            JSONObject srcs = data.optJSONObject("sources");
                            Map<String, List<String>> caps = new LinkedHashMap<>();
                            if (srcs != null) {
                                for (Iterator<String> it = srcs.keys(); it.hasNext(); ) {
                                    String p = it.next();
                                    JSONObject v = srcs.optJSONObject(p);
                                    if (v == null) continue;
                                    JSONArray actions = v.optJSONArray("actions");
                                    boolean hasMusicUrl = false;
                                    if (actions != null) {
                                        for (int i = 0; i < actions.length(); i++) {
                                            if ("musicUrl".equals(actions.optString(i))) { hasMusicUrl = true; break; }
                                        }
                                    }
                                    if (!hasMusicUrl) continue;
                                    List<String> quals = new ArrayList<>();
                                    JSONArray qa = v.optJSONArray("qualitys");
                                    if (qa != null) {
                                        for (int i = 0; i < qa.length(); i++) quals.add(qa.optString(i));
                                    }
                                    caps.put(p, quals);
                                }
                            }
                            initFuture.complete(caps);
                            break;
                        }
                        case "reply": {
                            String cid = data.optString("id", "");
                            CompletableFuture<String> fut = pendingCalls.remove(cid);
                            if (fut != null) {
                                if (data.optBoolean("ok", false)) fut.complete(data.optString("url", ""));
                                else fut.completeExceptionally(new IOException(data.optString("error", "音源没有返回有效地址")));
                            }
                            break;
                        }
                        case "request": {
                            httpPool.execute(() -> performHttp(data));
                            break;
                        }
                        case "updateAlert": {
                            updateNotices.put(id, data);
                            break;
                        }
                        default: break;
                    }
                } catch (Exception ignored) {}
            }

            @JavascriptInterface
            public String md5(String text) {
                try {
                    MessageDigest md = MessageDigest.getInstance("MD5");
                    byte[] dig = md.digest((text == null ? "" : text).getBytes(StandardCharsets.UTF_8));
                    StringBuilder sb = new StringBuilder(32);
                    for (byte b : dig) sb.append(String.format("%02x", b & 0xff));
                    return sb.toString();
                } catch (Exception e) { return ""; }
            }

            @JavascriptInterface
            public String aesEncrypt(String dataB64, String keyB64, String ivB64, String mode) {
                try {
                    byte[] input = Base64.decode(dataB64, Base64.DEFAULT);
                    byte[] keyBytes = Base64.decode(keyB64, Base64.DEFAULT);
                    boolean isCbc = mode != null && mode.toLowerCase(Locale.ROOT).contains("cbc");
                    Cipher cipher = Cipher.getInstance(isCbc ? "AES/CBC/PKCS5Padding" : "AES/ECB/PKCS5Padding");
                    SecretKeySpec ks = new SecretKeySpec(keyBytes, "AES");
                    if (isCbc) {
                        byte[] iv = (ivB64 != null && !ivB64.isEmpty()) ? Base64.decode(ivB64, Base64.DEFAULT) : new byte[16];
                        cipher.init(Cipher.ENCRYPT_MODE, ks, new IvParameterSpec(iv));
                    } else {
                        cipher.init(Cipher.ENCRYPT_MODE, ks);
                    }
                    return Base64.encodeToString(cipher.doFinal(input), Base64.NO_WRAP);
                } catch (Exception e) { return null; }
            }

            @JavascriptInterface
            public String rsaEncrypt(String dataB64, String publicKeyPem) {
                try {
                    byte[] input = Base64.decode(dataB64, Base64.DEFAULT);
                    String clean = publicKeyPem
                        .replace("-----BEGIN PUBLIC KEY-----", "")
                        .replace("-----END PUBLIC KEY-----", "")
                        .replaceAll("\\s+", "");
                    byte[] der = Base64.decode(clean, Base64.DEFAULT);
                    PublicKey pub = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(der));
                    Cipher cipher = Cipher.getInstance("RSA/ECB/NoPadding");
                    cipher.init(Cipher.ENCRYPT_MODE, pub);
                    return Base64.encodeToString(cipher.doFinal(input), Base64.NO_WRAP);
                } catch (Exception e) { return null; }
            }
        }

        private void performHttp(JSONObject req) {
            String reqId = req.optString("id", "");
            String urlStr = req.optString("url", "");
            HttpURLConnection conn = null;
            try {
                if (!urlStr.toLowerCase(Locale.ROOT).startsWith("http://") && !urlStr.toLowerCase(Locale.ROOT).startsWith("https://")) {
                    throw new IOException("Invalid URL");
                }
                conn = (HttpURLConnection) new URL(urlStr).openConnection();
                String method = req.optString("method", "GET").toUpperCase(Locale.ROOT);
                conn.setRequestMethod(method);
                int timeout = req.optInt("timeout", 0);
                int ms = timeout > 0 ? Math.min(timeout, 60000) : 15000;
                conn.setConnectTimeout(ms);
                conn.setReadTimeout(ms);
                conn.setInstanceFollowRedirects(true);
                conn.setRequestProperty("User-Agent", USER_AGENT);
                JSONObject headers = req.optJSONObject("headers");
                boolean hasCt = false;
                if (headers != null) {
                    for (Iterator<String> it = headers.keys(); it.hasNext(); ) {
                        String k = it.next();
                        if (headers.isNull(k)) continue;
                        if ("content-type".equalsIgnoreCase(k)) hasCt = true;
                        conn.setRequestProperty(k, String.valueOf(headers.get(k)));
                    }
                }
                byte[] outBytes = null;
                if (!req.isNull("body")) {
                    Object b = req.get("body");
                    if (b instanceof String) outBytes = ((String) b).getBytes(StandardCharsets.UTF_8);
                    else {
                        outBytes = b.toString().getBytes(StandardCharsets.UTF_8);
                        if (!hasCt) conn.setRequestProperty("Content-Type", "application/json");
                    }
                } else if (!req.isNull("form") || !req.isNull("formData")) {
                    Object f = !req.isNull("form") ? req.get("form") : req.get("formData");
                    if (f instanceof String) outBytes = ((String) f).getBytes(StandardCharsets.UTF_8);
                    else if (f instanceof JSONObject) outBytes = formEncode((JSONObject) f).getBytes(StandardCharsets.UTF_8);
                    if (!hasCt) conn.setRequestProperty("Content-Type", "application/x-www-form-urlencoded");
                }
                if (outBytes != null) {
                    conn.setDoOutput(true);
                    try (OutputStream os = conn.getOutputStream()) { os.write(outBytes); }
                }
                int status = conn.getResponseCode();
                byte[] respBytes;
                try (InputStream is = (status >= 200 && status < 300) ? conn.getInputStream() : conn.getErrorStream()) {
                    respBytes = is == null ? new byte[0] : readBytes(is, 8 * 1024 * 1024);
                }
                JSONObject respHeaders = new JSONObject();
                Map<String, List<String>> hf = conn.getHeaderFields();
                if (hf != null) {
                    for (Map.Entry<String, List<String>> e : hf.entrySet()) {
                        if (e.getKey() != null && e.getValue() != null && !e.getValue().isEmpty()) {
                            respHeaders.put(e.getKey().toLowerCase(Locale.ROOT), String.join(", ", e.getValue()));
                        }
                    }
                }
                JSONObject respObj = new JSONObject()
                    .put("statusCode", status)
                    .put("statusMessage", conn.getResponseMessage() != null ? conn.getResponseMessage() : "")
                    .put("headers", respHeaders);
                if (req.optBoolean("binary", false)) {
                    respObj.put("bodyBase64", Base64.encodeToString(respBytes, Base64.NO_WRAP));
                } else {
                    respObj.put("body", new String(respBytes, StandardCharsets.UTF_8));
                }
                callNativeJs("response", new JSONObject().put("id", reqId).put("response", respObj).toString());
            } catch (Exception e) {
                try {
                    callNativeJs("response", new JSONObject().put("id", reqId).put("error", e.getMessage() != null ? e.getMessage() : "network error").toString());
                } catch (Exception ignored) {}
            } finally {
                if (conn != null) conn.disconnect();
            }
        }
    }

    // MARK: - Helpers

    private static Map<String, String> parseHeader(String script) {
        Map<String, String> map = new HashMap<>();
        int start = script.indexOf("/*");
        if (start < 0 || !script.substring(0, start).trim().isEmpty()) return map;
        int end = script.indexOf("*/", start + 2);
        if (end < 0) return map;
        for (String line : script.substring(start + 2, end).split("\\r?\\n")) {
            String trimmed = line.replaceAll("^[\\s*!]+", "").trim();
            if (!trimmed.startsWith("@")) continue;
            String rest = trimmed.substring(1);
            int sp = -1;
            for (int i = 0; i < rest.length(); i++) {
                if (Character.isWhitespace(rest.charAt(i))) { sp = i; break; }
            }
            String k = sp < 0 ? rest : rest.substring(0, sp);
            String v = sp < 0 ? "" : rest.substring(sp).trim();
            if (!k.isEmpty() && !map.containsKey(k)) map.put(k, v);
        }
        return map;
    }

    private static String stripExt(String name) {
        if (name == null) return "";
        int dot = name.lastIndexOf('.');
        return dot > 0 ? name.substring(0, dot) : name;
    }

    private static String clip(String s, int max) {
        if (s == null) return "";
        return s.length() > max ? s.substring(0, max) : s;
    }

    private static String formEncode(JSONObject obj) throws Exception {
        StringBuilder sb = new StringBuilder();
        for (Iterator<String> it = obj.keys(); it.hasNext(); ) {
            String k = it.next();
            if (sb.length() > 0) sb.append('&');
            sb.append(URLEncoder.encode(k, "UTF-8")).append('=').append(URLEncoder.encode(String.valueOf(obj.get(k)), "UTF-8"));
        }
        return sb.toString();
    }

    static byte[] readBytes(InputStream is, int maxBytes) throws IOException {
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n, total = 0;
        while ((n = is.read(buf)) != -1) {
            total += n;
            if (total > maxBytes) throw new IOException("响应过大");
            bos.write(buf, 0, n);
        }
        return bos.toByteArray();
    }

    private static final String LX_PRELOAD_JS =
        "'use strict';\n"
        + "globalThis.__antunes_setup__ = (key, scriptInfo) => {\n"
        + "  delete globalThis.__antunes_setup__;\n"
        + "  const host = globalThis.__antunes_android_host__;\n"
        + "  const send = (action, data) => host.call(key, action, JSON.stringify(data === undefined ? null : data));\n"
        + "  const utf8Encode = (t) => Array.from(new TextEncoder().encode(String(t)));\n"
        + "  const utf8Decode = (b) => new TextDecoder().decode(new Uint8Array(b));\n"
        + "  const b64Encode = (bytes) => { let bin=''; for(let i=0;i<bytes.length;i++) bin+=String.fromCharCode(bytes[i]); return btoa(bin); };\n"
        + "  const b64Decode = (text) => { const clean=String(text).replace(/[^A-Za-z0-9+/_-]/g,'').replace(/-/g,'+').replace(/_/g,'/'); const bin=atob(clean); const out=new Uint8Array(bin.length); for(let i=0;i<bin.length;i++) out[i]=bin.charCodeAt(i); return out; };\n"
        + "  const toBytes = (d) => { if(typeof d==='string') return utf8Encode(d); if(Array.isArray(d)||ArrayBuffer.isView(d)) return Array.from(d); if(d instanceof ArrayBuffer) return Array.from(new Uint8Array(d)); throw new Error('Unsupported data type'); };\n"
        + "  const pendingRequests = new Map(); let reqSeq = 1;\n"
        + "  const request = (url, options, callback) => {\n"
        + "    if (typeof options === 'function') { callback = options; options = {}; }\n"
        + "    const { method='get', timeout, headers, body, form, formData, binary } = options || {};\n"
        + "    const id = String(reqSeq++);\n"
        + "    pendingRequests.set(id, callback);\n"
        + "    send('request', { id, url:String(url), method:String(method).toUpperCase(), timeout:typeof timeout==='number'&&timeout>0?timeout:0, headers:headers||{}, body:body===undefined?null:body, form:form||null, formData:formData||null, binary:binary===true });\n"
        + "    return () => { pendingRequests.delete(id); };\n"
        + "  };\n"
        + "  const handleResponse = ({ id, error, response }) => {\n"
        + "    const cb = pendingRequests.get(id); if (!pendingRequests.delete(id) || typeof cb !== 'function') return;\n"
        + "    if (error) return cb(new Error(error), null, null);\n"
        + "    if (response.bodyBase64 != null) { response.body = b64Decode(response.bodyBase64); delete response.bodyBase64; }\n"
        + "    else if (typeof response.body === 'string') { try { response.body = JSON.parse(response.body); } catch (_) {} }\n"
        + "    cb(null, response, response.body);\n"
        + "  };\n"
        + "  const EVENT_NAMES = { request:'request', inited:'inited', updateAlert:'updateAlert' };\n"
        + "  const PLATFORMS = ['kw','kg','tx','wy','mg','qs','qsvip'];\n"
        + "  let requestHandler = null, isInited = false, isAlerted = false;\n"
        + "  const handleInited = (info) => {\n"
        + "    const sources = {}, declared = (info && info.sources) || {};\n"
        + "    for (const p of PLATFORMS) {\n"
        + "      const s = declared[p]; if (!s || s.type !== 'music') continue;\n"
        + "      sources[p] = { name:typeof s.name==='string'?s.name:'', actions:Array.isArray(s.actions)?s.actions.filter(a=>typeof a==='string'):[], qualitys:Array.isArray(s.qualitys)?s.qualitys.filter(q=>typeof q==='string'):[] };\n"
        + "    }\n"
        + "    send('inited', { sources });\n"
        + "  };\n"
        + "  const handleCall = ({ id, source, action, info }) => {\n"
        + "    const fail = (err) => send('reply', { id, ok:false, error:String((err&&err.message)||err||'failed').slice(0,300) });\n"
        + "    if (!requestHandler) return fail('The script did not register a request handler');\n"
        + "    try {\n"
        + "      Promise.resolve(requestHandler.call(globalThis.lx, { source, action, info })).then(result => {\n"
        + "        if (action !== 'musicUrl') throw new Error('Unsupported action');\n"
        + "        const raw = typeof result === 'string' ? result : (result && typeof result === 'object' ? (result.url || (result.data && result.data.url) || result.playUrl || result.music_url) : null);\n"
        + "        const addr = typeof raw === 'string' ? raw.trim() : '';\n"
        + "        if (!addr || addr.length > 4096 || !/^https?:/i.test(addr)) throw new Error('Invalid music URL');\n"
        + "        send('reply', { id, ok:true, url:addr });\n"
        + "      }).catch(fail);\n"
        + "    } catch (err) { fail(err); }\n"
        + "  };\n"
        + "  const utils = {\n"
        + "    crypto: {\n"
        + "      md5(text) { return host.md5(String(text)); },\n"
        + "      randomBytes(size) { const b=new Uint8Array(size); for(let i=0;i<size;i++) b[i]=Math.floor(Math.random()*256); return b; },\n"
        + "      aesEncrypt(buf, mode, k, iv) { const r=host.aesEncrypt(b64Encode(toBytes(buf)), b64Encode(toBytes(k)), iv==null?'':b64Encode(toBytes(iv)), String(mode)); if(r==null) throw new Error('aesEncrypt failed'); return b64Decode(r); },\n"
        + "      rsaEncrypt(buf, pub) { const r=host.rsaEncrypt(b64Encode(toBytes(buf)), String(pub)); if(r==null) throw new Error('rsaEncrypt failed'); return b64Decode(r); }\n"
        + "    },\n"
        + "    buffer: {\n"
        + "      from(input, enc) {\n"
        + "        if (typeof input === 'string') {\n"
        + "          if (enc==='base64') return b64Decode(input);\n"
        + "          if (enc==='hex') return new Uint8Array((input.match(/.{1,2}/g)||[]).map(x=>parseInt(x,16)));\n"
        + "          if (enc==='binary'||enc==='latin1') return new Uint8Array(Array.from(input, c=>c.charCodeAt(0)&0xff));\n"
        + "          return new Uint8Array(utf8Encode(input));\n"
        + "        }\n"
        + "        if (Array.isArray(input)||ArrayBuffer.isView(input)) return new Uint8Array(input);\n"
        + "        if (input instanceof ArrayBuffer) return new Uint8Array(input);\n"
        + "        throw new Error('Unsupported input type');\n"
        + "      },\n"
        + "      bufToString(buf, fmt) {\n"
        + "        const b = toBytes(buf);\n"
        + "        if (fmt==='hex') return b.map(x=>x.toString(16).padStart(2,'0')).join('');\n"
        + "        if (fmt==='base64') return b64Encode(b);\n"
        + "        if (fmt==='binary'||fmt==='latin1') return b.map(x=>String.fromCharCode(x)).join('');\n"
        + "        return utf8Decode(b);\n"
        + "      }\n"
        + "    }\n"
        + "  };\n"
        + "  const lx = {\n"
        + "    EVENT_NAMES, request, utils, currentScriptInfo: scriptInfo, version:'2.0.0', env:'mobile',\n"
        + "    send(eventName, data) {\n"
        + "      return new Promise((resolve, reject) => {\n"
        + "        if (eventName === EVENT_NAMES.inited) { if (isInited) return reject(new Error('Script is inited')); isInited = true; handleInited(data); return resolve(); }\n"
        + "        if (eventName === EVENT_NAMES.updateAlert) { if (isAlerted) return reject(new Error('Already alerted')); isAlerted = true; send('updateAlert', { log:String(data&&data.log||'').slice(0,1024), updateUrl:typeof(data&&data.updateUrl)==='string'&&/^https?:\\/\\//i.test(data.updateUrl)?data.updateUrl.slice(0,1024):null }); return resolve(); }\n"
        + "        reject(new Error('Unsupported event: ' + eventName));\n"
        + "      });\n"
        + "    },\n"
        + "    on(eventName, handler) { if (eventName !== EVENT_NAMES.request) return Promise.reject(new Error('Unsupported event')); requestHandler = handler; return Promise.resolve(); }\n"
        + "  };\n"
        + "  Object.defineProperty(globalThis, 'lx', { value: lx, writable: false, configurable: false, enumerable: true });\n"
        + "  Object.defineProperty(globalThis, '__antunes_native__', {\n"
        + "    enumerable:false, configurable:false, writable:false,\n"
        + "    value: (callerKey, action, payload) => {\n"
        + "      if (callerKey !== key) return;\n"
        + "      const data = payload == null ? null : JSON.parse(payload);\n"
        + "      if (action === 'response') return handleResponse(data);\n"
        + "      if (action === 'call') return handleCall(data);\n"
        + "    }\n"
        + "  });\n"
        + "};\n";
}

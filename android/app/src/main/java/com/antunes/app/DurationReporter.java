package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.SystemClock;
import android.util.Base64;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.math.BigInteger;
import java.net.ConnectException;
import java.net.HttpURLConnection;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.net.URLEncoder;
import java.net.UnknownHostException;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.PublicKey;
import java.security.SecureRandom;
import java.security.spec.RSAPublicKeySpec;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TimeZone;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.zip.CRC32;
import java.util.zip.Inflater;
import javax.crypto.Cipher;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import javax.net.ssl.SSLException;

/**
 * 四平台官方听歌时长上报服务（网易云 NCBL、QQ imusic_tj、汽水 applog+played_media、酷狗 grade_info）。
 * 采用真实收听时钟（elapsedRealtime 锚点差分）分段结算：暂停报增量、切歌/播完报余量，
 * 误触 <5s 不报、曲长封顶、每日 24h 上限、发送前失败落盘待补、已发出永不重发。
 */
final class DurationReporter {
    private static final String PREFS_PLAYER = "player";
    private static final String PREFS_STATE = "duration_reporter";
    static final String KEY_ENABLED = "durationReportEnabled";
    static final String KEY_NETEASE = "durationReportNetease";
    static final String KEY_QQ = "durationReportQQ";
    static final String KEY_QISHUI = "durationReportQishui";
    static final String KEY_KUGOU = "durationReportKugou";

    private static final SecureRandom RNG = new SecureRandom();
    private static final int OUTCOME_ACCEPTED = 0;
    private static final int OUTCOME_PRE_SEND_FAILED = 1;
    private static final int OUTCOME_DROP = 2;

    private final Context context;
    private final MusicApi api;
    private final QQMusicAuth qqAuth;
    private final ExtraPlatformAuth extraAuth;
    private final SharedPreferences statePrefs;
    private final File queueDir;

    private final Map<String, ExecutorService> executors = new HashMap<>();
    private final Set<String> flushing = new HashSet<>();
    private final Map<String, Object> queueLocks = new HashMap<>();
    private final Map<String, VkeyEntry> qqVkeyCache = new HashMap<>();
    private final Map<String, Long> qqVkeyCooldown = new HashMap<>();

    // Active session (synchronized on this)
    private TrackInfo current;
    private boolean playing;
    private double accumulatedSeconds;
    private int reportedSeconds;
    private long anchorUptimeMs;
    private boolean startReported;
    private boolean qqReportedAny;
    private boolean qishuiProgressReported;
    private boolean qishuiFinishReported;
    private boolean sessionClosed;

    private final String qishuiSessionId = UUID.randomUUID().toString();
    private final long qishuiLaunchElapsedMs = SystemClock.elapsedRealtime();
    private final AtomicInteger qishuiReportCount = new AtomicInteger(0);
    private final ScheduledExecutorService retryScheduler = Executors.newSingleThreadScheduledExecutor();
    private ScheduledFuture<?> qishuiRetryFuture;

    private record VkeyEntry(String vkey, long atSec) {}

    private static final class TrackInfo {
        final String platform; // netease | qq | qishui | kugou
        final String identityKey;
        final String name;
        final String artists;
        final double durationSec;
        final int fee;
        final long neteaseTrackId;
        final long neteaseSourceId;
        final String qqMid;
        final String qqMediaMid;
        final long qqSongId;
        final String qishuiTrackId;
        final String kugouHash;
        final String kugouMixSongId;

        TrackInfo(String platform, String identityKey, String name, String artists, double durationSec, int fee,
                  long neteaseTrackId, long neteaseSourceId,
                  String qqMid, String qqMediaMid, long qqSongId,
                  String qishuiTrackId, String kugouHash, String kugouMixSongId) {
            this.platform = platform;
            this.identityKey = identityKey;
            this.name = name;
            this.artists = artists;
            this.durationSec = durationSec;
            this.fee = fee;
            this.neteaseTrackId = neteaseTrackId;
            this.neteaseSourceId = neteaseSourceId;
            this.qqMid = qqMid;
            this.qqMediaMid = qqMediaMid;
            this.qqSongId = qqSongId;
            this.qishuiTrackId = qishuiTrackId;
            this.kugouHash = kugouHash;
            this.kugouMixSongId = kugouMixSongId;
        }
    }

    DurationReporter(Context context, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        this.context = context.getApplicationContext();
        this.api = api;
        this.qqAuth = qqAuth;
        this.extraAuth = extraAuth;
        this.statePrefs = this.context.getSharedPreferences(PREFS_STATE, Context.MODE_PRIVATE);
        this.queueDir = new File(this.context.getFilesDir(), "duration-reporter");
        if (!this.queueDir.exists()) this.queueDir.mkdirs();
        for (String p : new String[]{"netease", "qq", "qishui", "kugou"}) {
            executors.put(p, Executors.newSingleThreadExecutor());
            queueLocks.put(p, new Object());
        }
    }

    // Native preferences record explicit switches. Older WebView snapshots
    // also persisted the previous implicit true and must not opt users in.
    static boolean reportingEnabled(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS_PLAYER, Context.MODE_PRIVATE);
        return prefs.getBoolean(KEY_ENABLED, false);
    }

    private static String platformKey(String platform) {
        switch (platform) {
            case "netease": return KEY_NETEASE;
            case "qq": return KEY_QQ;
            case "qishui": return KEY_QISHUI;
            case "kugou": return KEY_KUGOU;
            default: return "";
        }
    }

    static boolean allowsHistory(Context context, String platform) {
        if (!reportingEnabled(context)) return false;
        if ("bodian".equals(platform)) return true;
        String key = platformKey(platform);
        return !key.isEmpty() && context.getSharedPreferences(PREFS_PLAYER, Context.MODE_PRIVATE).getBoolean(key, true);
    }

    boolean isEnabled(String platform) {
        return allowsHistory(context, platform);
    }

    synchronized void settingsChanged(String key) {
        if (current != null && !sessionClosed && (KEY_ENABLED.equals(key) || platformKey(current.platform).equals(key))) {
            resetSession(current, playing);
        }
        flushAllPending();
    }

    synchronized void onTrackChanged(JSONObject track, double durationSec, boolean isPlaying) {
        TrackInfo next = parseTrack(track, durationSec);
        if (next != null && current != null && next.identityKey.equals(current.identityKey)) {
            if (durationSec > 0 && current.durationSec <= 0) current = next;
            onPlayingChanged(isPlaying, track, durationSec, 0);
            return;
        }
        if (current != null) {
            accumulateListening();
            boolean completed = current.durationSec > 0 && accumulatedSeconds >= current.durationSec - 2.0;
            settleCurrentSegment(true, completed);
        }
        resetSession(next, isPlaying);
        if (isPlaying) maybeReportStart(0);
    }

    synchronized void onPlayingChanged(boolean isPlaying, JSONObject track, double durationSec, double progressSec) {
        if (track != null) {
            TrackInfo snap = parseTrack(track, durationSec);
            String snapKey = snap != null ? snap.identityKey : null;
            String curKey = current != null ? current.identityKey : null;
            if ((snapKey != null && !snapKey.equals(curKey)) || (snapKey == null && curKey != null)) {
                onTrackChanged(track, durationSec, isPlaying);
                return;
            }
            if (snap != null && current != null && current.durationSec <= 0 && durationSec > 0) {
                current = snap;
            }
        }
        if (isPlaying == this.playing) {
            if (isPlaying) maybeReportStart(progressSec);
            return;
        }
        if (isPlaying) {
            this.playing = true;
            this.anchorUptimeMs = SystemClock.elapsedRealtime();
            maybeReportStart(progressSec);
        } else {
            this.playing = false;
            accumulateListening();
            settleCurrentSegment(false, false);
        }
    }

    synchronized void onTrackCompleted(JSONObject track, double durationSec) {
        if (current == null && track != null) current = parseTrack(track, durationSec);
        accumulateListening();
        settleCurrentSegment(true, true);
        resetSession(current, false);
        sessionClosed = true;
    }

    synchronized void onTrackRestarted(JSONObject track, double durationSec, boolean isPlaying) {
        TrackInfo next = parseTrack(track, durationSec);
        if (!sessionClosed && next != null && current != null && next.identityKey.equals(current.identityKey)) {
            if (isPlaying) maybeReportStart(0);
            return;
        }
        accumulateListening();
        if (current != null && !sessionClosed) {
            boolean completed = current.durationSec > 0 && accumulatedSeconds >= current.durationSec - 2.0;
            settleCurrentSegment(true, completed);
        }
        resetSession(next, isPlaying);
        if (isPlaying) maybeReportStart(0);
    }

    synchronized void onProgressUpdated(double progressSec) {
        if (!playing || sessionClosed || current == null) return;
        if (!"qishui".equals(current.platform) || !isEnabled("qishui")) return;
        if (qishuiProgressReported || progressSec <= 0.5) return;
        qishuiProgressReported = true;
        try {
            JSONObject seg = baseSegment(current, "progress");
            seg.put("progress", progressSec);
            enqueueAndFlush("qishui", seg);
        } catch (Exception ignored) {}
    }

    void flushAllPending() {
        for (String p : new String[]{"netease", "qq", "qishui", "kugou"}) {
            if (isEnabled(p)) flushPlatform(p);
        }
    }

    // MARK: - Track Parsing & Segment Accounting

    private TrackInfo parseTrack(JSONObject track, double fallbackDurationSec) {
        if (track == null) return null;
        String platform = firstNonEmpty(track.optString("platform"), track.optString("source"));
        String qqMid = firstNonEmpty(track.optString("mid"), track.optString("qqMid"), track.optString("songmid"));
        if (platform.isEmpty()) platform = qqMid.isEmpty() ? "netease" : "qq";
        String name = track.optString("name", "");
        String artists = track.optString("artist", track.optString("artists", ""));
        double durationSec = fallbackDurationSec > 0 ? fallbackDurationSec : 0;
        if (durationSec <= 0) {
            long durMs = track.optLong("duration", track.optLong("dt", 0));
            durationSec = durMs > 1000 ? durMs / 1000.0 : durMs;
        }
        int fee = track.optInt("fee", 0);
        switch (platform) {
            case "netease": {
                long id = track.optLong("id", 0);
                if (id <= 0) return null;
                long albumId = track.optLong("albumId", 0);
                if (albumId <= 0 && track.optJSONObject("al") != null) albumId = track.optJSONObject("al").optLong("id", 0);
                return new TrackInfo("netease", "netease:" + id, name, artists, durationSec, fee,
                        id, albumId, "", "", 0, "", "", "");
            }
            case "qq": {
                String mid = qqMid;
                if (mid.isEmpty()) return null;
                String mediaMid = firstNonEmpty(track.optString("mediaMid"), track.optString("qqMediaMid"));
                long songId = track.optLong("qqSongId", 0);
                return new TrackInfo("qq", "qq:" + mid, name, artists, durationSec, fee,
                        0, 0, mid, mediaMid, songId, "", "", "");
            }
            case "qishui": {
                String tid = firstNonEmpty(track.optString("qishuiTrackId"), track.optString("qishuiId"), track.optString("rawId"));
                if (tid.isEmpty()) {
                    long id = track.optLong("id", 0);
                    if (id > 0) tid = String.valueOf(id);
                }
                if (tid.isEmpty()) return null;
                return new TrackInfo("qishui", "qishui:" + tid, name, artists, durationSec, fee,
                        0, 0, "", "", 0, tid, "", "");
            }
            case "kugou": {
                String hash = firstNonEmpty(track.optString("kugouHash"), track.optString("hash"));
                String mixId = firstNonEmpty(track.optString("kugouMixSongId"), track.optString("kugouMixSongID"),
                        track.optString("mixSongId"), track.optString("kugouAlbumAudioId"));
                if (hash.isEmpty() && mixId.isEmpty()) return null;
                String key = !hash.isEmpty() ? hash : mixId;
                return new TrackInfo("kugou", "kugou:" + key, name, artists, durationSec, fee,
                        0, 0, "", "", 0, "", hash, mixId);
            }
            default:
                return null;
        }
    }

    private void resetSession(TrackInfo next, boolean isPlaying) {
        current = next;
        playing = isPlaying;
        accumulatedSeconds = 0;
        reportedSeconds = 0;
        anchorUptimeMs = isPlaying ? SystemClock.elapsedRealtime() : 0;
        startReported = false;
        qqReportedAny = false;
        qishuiProgressReported = false;
        qishuiFinishReported = false;
        sessionClosed = false;
    }

    private void accumulateListening() {
        if (anchorUptimeMs > 0) {
            long now = SystemClock.elapsedRealtime();
            if (now > anchorUptimeMs) accumulatedSeconds += (now - anchorUptimeMs) / 1000.0;
            anchorUptimeMs = playing ? now : 0;
        }
    }

    private void maybeReportStart(double progressSec) {
        if (!playing || sessionClosed || current == null) return;
        if (!isEnabled(current.platform)) return;
        if ("netease".equals(current.platform)) {
            if (startReported || current.neteaseTrackId <= 0) return;
            startReported = true;
            TrackInfo snap = current;
            ExecutorService exec = executors.get("netease");
            if (exec != null) exec.execute(() -> {
                if (isEnabled("netease")) uploadNCBL("_plv", snap.neteaseTrackId, snap.neteaseSourceId,
                        (int) Math.round(snap.durationSec), snap.fee, -1, false);
            });
        } else if ("qishui".equals(current.platform)) {
            if (!startReported) {
                startReported = true;
                try {
                    enqueueAndFlush("qishui", baseSegment(current, "start"));
                } catch (Exception ignored) {}
            }
            if (!qishuiProgressReported && progressSec > 0.5) onProgressUpdated(progressSec);
        }
    }

    private void settleCurrentSegment(boolean isFinal, boolean completed) {
        if (sessionClosed || current == null) return;
        if (!isEnabled(current.platform)) {
            if (isFinal) sessionClosed = true;
            return;
        }
        int cap = current.durationSec > 0 ? (int) Math.round(current.durationSec) : Integer.MAX_VALUE;
        int cappedPlayed = Math.min((int) accumulatedSeconds, cap);
        int segment = cappedPlayed - reportedSeconds;
        int minimum = completed ? 1 : 5;
        boolean finishCatchUp = "qishui".equals(current.platform) && isFinal && !qishuiFinishReported && cappedPlayed >= minimum;
        if ((segment < minimum && !finishCatchUp) || cappedPlayed >= 3 * 3600) {
            if (isFinal) sessionClosed = true;
            return;
        }
        int allowance = 24 * 3600 - dailyReportedSeconds(current.platform);
        if (allowance <= 0 && !finishCatchUp) {
            reportedSeconds += segment;
            if (isFinal) sessionClosed = true;
            return;
        }
        int reportSeconds = Math.max(0, Math.min(segment, allowance));
        int cumulative = Math.max(cappedPlayed, reportedSeconds + reportSeconds);
        boolean isFirstQQ = "qq".equals(current.platform) && !qqReportedAny;
        if ("qq".equals(current.platform)) qqReportedAny = true;
        try {
            JSONObject pending = baseSegment(current, "duration");
            pending.put("seconds", reportSeconds);
            pending.put("cumulativeSeconds", cumulative);
            pending.put("interrupted", !completed);
            pending.put("final", isFinal);
            pending.put("completed", completed);
            pending.put("first", isFirstQQ);
            enqueueAndFlush(current.platform, pending);
        } catch (Exception ignored) {}
        reportedSeconds += segment;
        if (isFinal) {
            if ("qishui".equals(current.platform)) qishuiFinishReported = true;
            sessionClosed = true;
        }
    }

    private JSONObject baseSegment(TrackInfo t, String kind) throws Exception {
        JSONObject o = new JSONObject();
        o.put("id", UUID.randomUUID().toString());
        o.put("platform", t.platform);
        o.put("kind", kind);
        o.put("trackKey", t.identityKey);
        o.put("neteaseTrackID", t.neteaseTrackId);
        o.put("neteaseSourceID", t.neteaseSourceId);
        o.put("fee", t.fee);
        o.put("qqMid", t.qqMid);
        o.put("qqMediaMid", t.qqMediaMid);
        o.put("qqSongID", t.qqSongId);
        o.put("title", t.name);
        o.put("artists", t.artists);
        o.put("qishuiTrackID", t.qishuiTrackId);
        o.put("kugouHash", t.kugouHash);
        o.put("kugouMixSongID", t.kugouMixSongId);
        o.put("duration", Math.max(0, (int) Math.round(t.durationSec)));
        o.put("queuedAt", System.currentTimeMillis() / 1000L);
        o.put("attemptCount", 0);
        o.put("nextAttemptAt", 0L);
        o.put("attempted", false);
        return o;
    }

    // MARK: - Pending Queue & Flushing

    private File queueFile(String platform) {
        return new File(queueDir, "pending-" + platform + ".json");
    }

    private JSONArray loadQueue(String platform) {
        File f = queueFile(platform);
        if (!f.isFile()) return new JSONArray();
        try (FileInputStream in = new FileInputStream(f)) {
            byte[] data = readAll(in);
            return new JSONArray(new String(data, StandardCharsets.UTF_8));
        } catch (Exception e) {
            return new JSONArray();
        }
    }

    private void saveQueue(String platform, JSONArray list) {
        File tmp = new File(queueDir, "pending-" + platform + ".tmp");
        File dst = queueFile(platform);
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(list.toString().getBytes(StandardCharsets.UTF_8));
            out.getFD().sync();
        } catch (Exception ignored) {
            return;
        }
        if (!tmp.renameTo(dst)) {
            try (FileOutputStream out = new FileOutputStream(dst)) {
                out.write(list.toString().getBytes(StandardCharsets.UTF_8));
            } catch (Exception ignored) {}
            tmp.delete();
        }
    }

    private void enqueueAndFlush(String platform, JSONObject segment) {
        Object lock = queueLocks.get(platform);
        if (lock == null) return;
        synchronized (lock) {
            JSONArray list = loadQueue(platform);
            list.put(segment);
            int max = "netease".equals(platform) ? 50 : 100;
            while (list.length() > max) list.remove(0);
            saveQueue(platform, list);
        }
        flushPlatform(platform);
    }

    private void flushPlatform(String platform) {
        flushPlatform(platform, false);
    }

    JSONObject manualRefreshAndFlushSync() {
        synchronized (this) {
            if (playing && !sessionClosed && current != null) {
                accumulateListening();
                settleCurrentSegment(false, false);
            }
        }
        int uploadedSegments = 0;
        int uploadedSeconds = 0;
        int remainingSegments = 0;
        int remainingSeconds = 0;
        for (String p : new String[]{"netease", "qq", "qishui", "kugou"}) {
            if (!isEnabled(p)) continue;
            int[] res = flushPlatformSync(p, true);
            uploadedSegments += res[0];
            uploadedSeconds += res[1];
            remainingSegments += res[2];
            remainingSeconds += res[3];
        }
        JSONObject out = new JSONObject();
        try {
            out.put("uploadedSegments", uploadedSegments);
            out.put("uploadedSeconds", uploadedSeconds);
            out.put("remainingSegments", remainingSegments);
            out.put("remainingSeconds", remainingSeconds);
            out.put("summaries", reportedSummaries(context));
        } catch (Exception ignored) {}
        return out;
    }

    private void flushPlatform(String platform, boolean force) {
        if (!isEnabled(platform)) return;
        ExecutorService exec = executors.get(platform);
        if (exec == null) return;
        exec.execute(() -> flushPlatformSync(platform, force));
    }

    private int[] flushPlatformSync(String platform, boolean force) {
        if (!isEnabled(platform)) return new int[]{0, 0, 0, 0};
        synchronized (flushing) {
            if (flushing.contains(platform)) {
                int[] rem = countPending(platform);
                return new int[]{0, 0, rem[0], rem[1]};
            }
            flushing.add(platform);
        }
        int uploadedSegments = 0;
        int uploadedSeconds = 0;
        try {
            Object lock = queueLocks.get(platform);
            long now = System.currentTimeMillis() / 1000L;
            synchronized (lock) {
                JSONArray list = loadQueue(platform);
                JSONArray kept = new JSONArray();
                boolean changed = false;
                for (int i = 0; i < list.length(); i++) {
                    JSONObject seg = list.optJSONObject(i);
                    if (seg == null || now - seg.optLong("queuedAt", 0) > 7L * 24 * 3600) {
                        changed = true;
                        continue;
                    }
                    if (seg.optBoolean("attempted", false)) {
                        seg.put("attempted", false);
                        changed = true;
                    }
                    kept.put(seg);
                }
                if (changed) saveQueue(platform, kept);
            }

            int maxPerFlush = force ? 100 : ("netease".equals(platform) ? 5 : 3);
            int tried = 0;
            while (tried < maxPerFlush && isEnabled(platform)) {
                JSONObject picked = null;
                synchronized (lock) {
                    JSONArray list = loadQueue(platform);
                    for (int i = 0; i < list.length(); i++) {
                        JSONObject cand = list.optJSONObject(i);
                        if (cand != null && !cand.optBoolean("attempted", false)
                                && (force || cand.optLong("nextAttemptAt", 0) <= now)) {
                            cand.put("attempted", true);
                            saveQueue(platform, list);
                            picked = new JSONObject(cand.toString());
                            break;
                        }
                    }
                }
                if (picked == null) break;
                tried++;

                int outcome;
                switch (platform) {
                    case "netease":
                        outcome = uploadNCBL("_pld", picked.optLong("neteaseTrackID"),
                                picked.optLong("neteaseSourceID"), picked.optInt("duration"),
                                picked.optInt("fee"), picked.optInt("seconds"),
                                picked.optBoolean("interrupted"));
                        break;
                    case "qq":
                        outcome = sendQQSegment(picked);
                        break;
                    case "qishui":
                        outcome = sendQishuiSegment(picked);
                        break;
                    case "kugou":
                        outcome = sendKugouSegment(picked);
                        break;
                    default:
                        outcome = OUTCOME_DROP;
                }

                synchronized (lock) {
                    JSONArray list = loadQueue(platform);
                    String id = picked.optString("id");
                    int found = -1;
                    for (int i = 0; i < list.length(); i++) {
                        JSONObject cand = list.optJSONObject(i);
                        if (cand != null && id.equals(cand.optString("id"))) { found = i; break; }
                    }
                    if (outcome == OUTCOME_PRE_SEND_FAILED) {
                        int attempts = picked.optInt("attemptCount", 0) + 1;
                        long delay;
                        if ("qishui".equals(platform)) {
                            delay = attempts <= 1 ? 10L
                                    : (attempts == 2 ? 30L : Math.min(60L * (1L << Math.min(attempts - 3, 5)), 1800L));
                        } else {
                            delay = Math.min(60L * (1L << Math.min(attempts - 1, 5)), 1800L);
                        }
                        picked.put("attempted", false);
                        picked.put("attemptCount", attempts);
                        picked.put("nextAttemptAt", now + delay);
                        picked.put("queuedAt", now);
                        if (found >= 0) list.put(found, picked);
                        saveQueue(platform, list);
                        if ("qishui".equals(platform)) scheduleQishuiRetry(delay);
                        break;
                    }
                    if (found >= 0) list.remove(found);
                    saveQueue(platform, list);
                    if (outcome == OUTCOME_ACCEPTED && "duration".equals(picked.optString("kind")) && picked.optInt("seconds") > 0) {
                        int sec = picked.optInt("seconds");
                        addDailyReportedSeconds(platform, sec);
                        uploadedSegments++;
                        uploadedSeconds += sec;
                    }
                }
            }
        } catch (Exception ignored) {
        } finally {
            synchronized (flushing) { flushing.remove(platform); }
        }
        int[] rem = countPending(platform);
        return new int[]{uploadedSegments, uploadedSeconds, rem[0], rem[1]};
    }

    private int[] countPending(String platform) {
        Object lock = queueLocks.get(platform);
        if (lock == null) return new int[]{0, 0};
        synchronized (lock) {
            JSONArray list = loadQueue(platform);
            int count = 0, secs = 0;
            for (int i = 0; i < list.length(); i++) {
                JSONObject seg = list.optJSONObject(i);
                if (seg != null && "duration".equals(seg.optString("kind")) && seg.optInt("seconds", 0) > 0) {
                    count++;
                    secs += seg.optInt("seconds", 0);
                }
            }
            return new int[]{count, secs};
        }
    }

    // MARK: - Credentials Lookup (Same-Platform, Active First)

    private JSONObject credentialsFor(String platform) {
        try {
            List<PlaybackSources.Account> accounts;
            String active;
            if ("netease".equals(platform)) {
                JSONObject current = api.activeReportCredentials();
                if (current != null) return current;
                active = "";
                accounts = api.savedPlaybackAccounts();
            } else if ("qq".equals(platform)) {
                active = qqAuth.status().optString("uin");
                accounts = qqAuth.savedPlaybackAccounts();
            } else {
                active = extraAuth.activeScope();
                accounts = extraAuth.savedPlaybackAccounts();
            }
            PlaybackSources.Account fallback = null;
            for (PlaybackSources.Account account : accounts) {
                if (!platform.equals(account.platform())) continue;
                if (account.id().equals(active)) return account.credentials();
                if (fallback == null) fallback = account;
            }
            if (fallback != null) return fallback.credentials();
        } catch (Exception ignored) {}
        return null;
    }

    // MARK: - 1. NetEase NCBL v3

    private int uploadNCBL(String action, long trackId, long sourceId, int duration, int fee,
                           int playedSeconds, boolean interrupted) {
        JSONObject creds = credentialsFor("netease");
        if (creds == null) return OUTCOME_PRE_SEND_FAILED;
        String musicU = creds.optString("MUSIC_U", "");
        if (musicU.isEmpty()) return OUTCOME_PRE_SEND_FAILED;
        String csrf = creds.optString("__csrf", "");

        String deviceId = persisted("ncblDeviceID", () -> randomHex(26, true));
        String wnmcid = persisted("ncblWNMCID", () -> {
            StringBuilder sb = new StringBuilder();
            String letters = "abcdefghijklmnopqrstuvwxyz";
            byte[] r = randomBytes(6);
            for (int i = 0; i < 6; i++) sb.append(letters.charAt((r[i] & 0xFF) % 26));
            return sb + "." + System.currentTimeMillis() + ".01.0";
        });
        String nmtid = persisted("ncblNMTID", () -> randomHex(16, false));
        String nuid = persisted("ncblNuid", () -> randomHex(32, false));
        long ms = System.currentTimeMillis();

        String[][] pairs = {
            {"JSESSIONID-WYYY", ""},
            {"MUSIC_U", musicU},
            {"NMTID", nmtid},
            {"WEVNSM", "1.0.0"},
            {"WNMCID", wnmcid},
            {"__csrf", csrf},
            {"__remember_me", "true"},
            {"_iuqxldmzr_", "33"},
            {"_ntes_nnid", nuid + "," + ms},
            {"_ntes_nuid", nuid},
            {"appver", "3.1.35.205293"},
            {"channel", "netease"},
            {"clientSign", "18:C0:4D:B9:8F:FE@@@453832335F384641365F424635335F303030315F303031425F343434415F343643365F333638332@@@@@@6ff673ef74955b38bce2fa8562d95c976ed4758b1227c4e9ee345987cee17bc9"},
            {"deviceId", deviceId},
            {"mode", ""},
            {"ntes_kaola_ad", "1"},
            {"os", "pc"},
            {"osver", "Microsoft-Windows-10-Professional-build-19045-64bit"},
        };
        try {
            JSONObject metaObj = new JSONObject();
            StringBuilder cookieSb = new StringBuilder();
            for (int i = 0; i < pairs.length; i++) {
                if (i > 0) cookieSb.append("; ");
                cookieSb.append(pairs[i][0]).append('=').append(pairs[i][1]);
                if (!"__remember_me".equals(pairs[i][0])) metaObj.put(pairs[i][0], pairs[i][1]);
            }
            byte[] meta = metaObj.toString().getBytes(StandardCharsets.UTF_8);
            if (meta.length >= 60000) return OUTCOME_DROP;

            long nowMs = System.currentTimeMillis();
            JSONObject rec = new JSONObject();
            rec.put("mode", "circulation").put("download", 0).put("alg", "").put("status", "front")
               .put("id", String.valueOf(trackId)).put("bitrate", 320).put("type", "song")
               .put("is_listentogether", 0).put("source", "list").put("is_heart", 0)
               .put("resource_ratio", "").put("resource_time", duration)
               .put("bitrate_level", "exhigh").put("vipType", "0").put("fee", fee)
               .put("file", 4).put("rightSource", 0).put("sourceId", String.valueOf(sourceId))
               .put("sourcetype", "track").put("libra_abt", "").put("channel", "netease")
               .put("curStartChannel", "");
            if ("_plv".equals(action)) {
                rec.put("musiceffect_id", "").put("app_mode", 2)
                   .put("_addrefer", "[F:63][" + nowMs + "#933#3.1.35#205293#c9156c3][e][2][23][cell_pc_songlist_song:2|page_pc_songlist_songflow|page_mine_like_music][" + trackId + ":song:x:x|:::|" + sourceId + ":list::]")
                   .put("_multirefers", new JSONArray()
                       .put("[F:26][s][18][_ai]").put("[F:26][s][12][_ai]")
                       .put("[F:63][" + nowMs + "#933#3.1.35#205293#c9156c3][e][2][8][cell_pc_main_tab_entrance:6|page_pc_main_tab][我喜欢的音乐:spm::|:::]")
                       .put("[F:26][s][5][_ai]").put("[F:26][s][0][_ai]"));
            } else {
                int played = Math.max(0, Math.min(playedSeconds, Math.max(duration, 0)));
                rec.put("time", played).put("realtime", played).put("musiceffect_id", "1001")
                   .put("app_mode", 1).put("lyriceffect", "default").put("displayMode", "classic")
                   .put("end", interrupted ? "interrupt" : "playend")
                   .put("_addrefer", "[F:63][" + nowMs + "#616#3.1.35#205293#c9156c3][e][2][92][btn_pc_cover_play|cell_pc_songlist_song:6|page_pc_songlist_songflow|page_mine_like_music][:::|" + trackId + ":song:x:x|:::|" + sourceId + ":list::]")
                   .put("_multirefers", new JSONArray()
                       .put("[F:26][s][87][_ai]").put("[F:26][s][81][_ai]")
                       .put("[F:26][s][75][_ai]").put("[F:26][s][69][_ai]").put("[F:26][s][63][_ai]"));
            }
            String line = (System.currentTimeMillis() / 1000L) + "\u0001" + action + "\u0001" + rec;
            byte[] payload = ncblEncrypt(meta, line.getBytes(StandardCharsets.UTF_8));

            String boundary = UUID.randomUUID().toString().replace("-", "");
            long suffix = (RNG.nextInt() & 0xFFFFFFFFL);
            if (suffix == 0) suffix = 1;
            String fileName = "op_" + (10000 + (suffix % 90000)) + "_0_" + suffix;
            ByteArrayOutputStream body = new ByteArrayOutputStream();
            body.write(("--" + boundary + "\r\n").getBytes(StandardCharsets.UTF_8));
            body.write(("Content-Disposition: form-data; name=\"file\"; filename=\"" + fileName + "\"\r\n").getBytes(StandardCharsets.UTF_8));
            body.write("Content-Type: multipart/form-data\r\n\r\n".getBytes(StandardCharsets.UTF_8));
            body.write(payload);
            body.write(("\r\n--" + boundary + "--\r\n").getBytes(StandardCharsets.UTF_8));
            byte[] bodyBytes = body.toByteArray();

            String[] hosts = {"https://clientlog3.music.163.com", "https://music.163.com"};
            for (int h = 0; h < hosts.length; h++) {
                Map<String, String> headers = new HashMap<>();
                headers.put("Content-Type", "multipart/form-data; boundary=" + boundary);
                headers.put("Referer", "https://music.163.com/di");
                headers.put("User-Agent", "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.35");
                headers.put("Accept-Encoding", "gzip,deflate");
                headers.put("Accept-Language", "zh-CN,zh;q=0.8");
                headers.put("Cookie", cookieSb.toString());
                HttpResult res = httpPost("netease", hosts[h] + "/api/clientlog/encrypt/upload?multiupload=true", headers, bodyBytes, 15000);
                if (res.error != null) {
                    if (isConnectFailure(res.error)) {
                        if (h + 1 < hosts.length) continue;
                        return OUTCOME_PRE_SEND_FAILED;
                    }
                    return OUTCOME_DROP;
                }
                if (res.status < 200 || res.status >= 300 || res.data == null) return OUTCOME_DROP;
                JSONObject root = new JSONObject(new String(res.data, StandardCharsets.UTF_8));
                if (root.optInt("code") != 200) return OUTCOME_DROP;
                JSONObject data = root.optJSONObject("data");
                JSONArray files = data != null ? data.optJSONArray("successfiles") : null;
                if (files != null) {
                    for (int i = 0; i < files.length(); i++) {
                        if (fileName.equals(files.optString(i))) return OUTCOME_ACCEPTED;
                    }
                }
                return OUTCOME_DROP;
            }
            return OUTCOME_PRE_SEND_FAILED;
        } catch (Exception e) {
            return OUTCOME_DROP;
        }
    }

    // MARK: - 2. QQ Music imusic_tj

    private static final class QQCreds {
        final String musicId, authst, loginKey, gtkKey, cookie;
        final int loginType;
        QQCreds(String musicId, String authst, String loginKey, String gtkKey, int loginType, String cookie) {
            this.musicId = musicId; this.authst = authst; this.loginKey = loginKey;
            this.gtkKey = gtkKey; this.loginType = loginType; this.cookie = cookie;
        }
    }

    private QQCreds deriveQQCreds(JSONObject raw) {
        if (raw == null || raw.length() == 0) return null;
        Map<String, String> map = new HashMap<>();
        Iterator<String> it = raw.keys();
        while (it.hasNext()) {
            String k = it.next();
            String v = raw.optString(k, "").trim();
            if (!v.isEmpty()) map.put(k.toLowerCase(Locale.ROOT), v);
        }
        String musicId = null;
        for (String k : new String[]{"str_musicid", "qqmusic_uin", "uin", "wxuin", "pt2gguin", "p_uin", "loginuin"}) {
            musicId = qqUsableId(map.get(k));
            if (musicId != null) break;
        }
        String authst = firstMapVal(map, "musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey");
        if (musicId == null || authst == null) return null;
        String loginKey = firstMapVal(map, "qm_keyst", "qqmusic_key", "music_key", "wxskey", "musickey", "p_skey");
        if (loginKey == null) loginKey = authst;
        String gtkKey = firstMapVal(map, "qqmusic_key", "qm_keyst", "wxskey", "p_skey", "skey");
        if (gtkKey == null) gtkKey = "";
        boolean wechat = qqUsableId(map.get("wxuin")) != null || map.containsKey("wxopenid");
        int loginType = parseIntSafe(map.get("music_login_type"), 0);
        if (loginType == 0) loginType = parseIntSafe(map.get("tmelogintype"), 0);
        if (loginType == 0) loginType = wechat ? 1 : 2;
        List<String> pairs = new ArrayList<>();
        if (qqUsableId(map.get("uin")) == null && map.containsKey("wxuin")) pairs.add("uin=" + map.get("wxuin"));
        for (String k : new String[]{"uin", "wxuin", "p_uin", "wxopenid", "qm_keyst", "qqmusic_key",
                "music_key", "wxskey", "wx_skey", "musickey", "p_skey", "skey", "pt4_token", "str_musicid"}) {
            if (map.containsKey(k)) pairs.add(k + "=" + map.get(k));
        }
        pairs.add("tmeLoginType=" + loginType);
        return new QQCreds(musicId, authst, loginKey, gtkKey, loginType, String.join("; ", pairs));
    }

    private String qqUsableId(String v) {
        if (v == null) return null;
        String s = v.trim();
        if (s.startsWith("o")) s = s.substring(1);
        if (s.isEmpty()) return null;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c < '0' || c > '9') return null;
        }
        while (s.length() > 1 && s.startsWith("0")) s = s.substring(1);
        return "0".equals(s) ? null : s;
    }

    private String qqOpenUDID() { return persisted("qq.openUDID", () -> UUID.randomUUID().toString().toLowerCase(Locale.ROOT).replace("-", "")); }
    private String qqAndroidID() { return persisted("qq.androidID", () -> randomHex(8, false)); }
    private String qqGUID() { return persisted("qq.guid", () -> String.valueOf(100_000_000 + RNG.nextInt(900_000_000))); }
    private String qqROM() { return persisted("qq.rom", () -> "xiaomi/iarim/sagit:10/eomam.200122.001/" + (1_000_000 + RNG.nextInt(9_000_000)) + ":user/release-keys"); }
    private String qqQIMEI() { return statePrefs.getLong("qq.qimeiExpiry", 0) > System.currentTimeMillis() / 1000L ? statePrefs.getString("qq.qimei", "") : ""; }
    private String qqQIMEI36() { return statePrefs.getLong("qq.qimeiExpiry", 0) > System.currentTimeMillis() / 1000L ? statePrefs.getString("qq.qimei36", "") : ""; }

    private void ensureQQQIMEI() {
        if (!qqQIMEI().isEmpty()) return;
        try {
            String appKey = "0AND0HD6FE4HY80F";
            String key = randomHex(8, false);
            String nonce = randomHex(8, false);
            long ts = System.currentTimeMillis() / 1000L;
            String imei = persisted("qq.imei", () -> {
                StringBuilder sb = new StringBuilder();
                for (int i = 0; i < 15; i++) sb.append(RNG.nextInt(10));
                return sb.toString();
            });
            String kernel = persisted("qq.kernel", () -> "Linux 5.4.0-54-generic-" + randomHex(4, false) + " (android-build@google.com)");
            SimpleDateFormat utc = new SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US);
            utc.setTimeZone(TimeZone.getTimeZone("UTC"));
            String uptimes = utc.format(new Date(System.currentTimeMillis() - RNG.nextInt(14400) * 1000L));
            JSONObject reserved = new JSONObject()
                    .put("harmony", "0").put("clone", "0").put("containe", "")
                    .put("oz", "UhYmelwouA+V2nPWbOvLTgN2/m8jwGB+yUB5v9tysQg=")
                    .put("oo", "Xecjt+9S1+f8Pz2VLSxgpw==").put("kelong", "0").put("uptimes", uptimes)
                    .put("multiUser", "0").put("bod", "Xiaomi").put("dv", "sagit").put("firstLevel", "")
                    .put("manufact", "Xiaomi").put("name", "MI 6").put("host", "se.infra").put("kernel", kernel);
            SimpleDateFormat monthFmt = new SimpleDateFormat("yyyy-MM", Locale.US);
            monthFmt.setTimeZone(TimeZone.getTimeZone("UTC"));
            String monthPrefix = monthFmt.format(new Date());
            Set<Integer> dated = new HashSet<>(java.util.Arrays.asList(1,2,13,14,17,18,21,22,25,26,29,30,33,34,37,38));
            StringBuilder beacon = new StringBuilder();
            for (int i = 1; i <= 40; i++) {
                String val;
                if (i == 3) val = "0000000000000000";
                else if (i == 4) val = randomHex(8, false).replace('0', '1');
                else if (dated.contains(i)) val = String.format(Locale.US, "%s-01%06d.%09d", monthPrefix, RNG.nextInt(1_000_000), RNG.nextInt(1_000_000_000));
                else val = String.valueOf(RNG.nextInt(10000));
                beacon.append('k').append(i).append(':').append(val).append(';');
            }
            JSONObject payload = new JSONObject()
                    .put("androidId", qqAndroidID()).put("platformId", 1).put("appKey", appKey)
                    .put("appVersion", "14.9.0.8").put("beaconIdSrc", beacon.toString()).put("brand", "Xiaomi")
                    .put("channelId", "10003505").put("cid", "").put("imei", imei).put("imsi", "").put("mac", "")
                    .put("model", "MI 6").put("networkType", "unknown").put("oaid", "")
                    .put("osVersion", "Android 10,level 29").put("qimei", "").put("qimei36", "")
                    .put("sdkVersion", "1.2.13.6").put("targetSdkVersion", "33").put("audit", "")
                    .put("userId", "{}").put("packageId", "com.tencent.qqmusic").put("deviceType", "Phone")
                    .put("sdkName", "").put("reserved", reserved.toString());
            byte[] keyBytes = key.getBytes(StandardCharsets.UTF_8);
            Cipher aes = Cipher.getInstance("AES/CBC/PKCS5Padding");
            aes.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(keyBytes, "AES"), new IvParameterSpec(keyBytes));
            String params = Base64.encodeToString(aes.doFinal(payload.toString().getBytes(StandardCharsets.UTF_8)), Base64.NO_WRAP);

            // PKCS#1 RSAPublicKey (modulus + exponent 65537)
            byte[] pkcs1Der = Base64.decode("MIGJAoGBAMQjGDCi61/CgnFwZB552A/sUb2poi5LSrN9HyBaSuRNkozaJYefZqNCkFFmMxKhJ/r4oka9qvY5GEF+kNfJW1kIqmotD4UuSmdwKUpUisHC/o8fJS+4JvSshquaAOfOR9ACpW58S1HriJrMYMpq28n3LoH00xsd10ZIBSZFMKsdAgMBAAE=", Base64.DEFAULT);
            PublicKey pubKey = parsePKCS1RSAPublicKey(pkcs1Der);
            Cipher rsa = Cipher.getInstance("RSA/ECB/PKCS1Padding");
            rsa.init(Cipher.ENCRYPT_MODE, pubKey);
            String wrappedKey = Base64.encodeToString(rsa.doFinal(keyBytes), Base64.NO_WRAP);

            String extra = "{\"appKey\":\"0AND0HD6FE4HY80F\"}";
            String sign = md5Hex(wrappedKey + params + (ts * 1000L) + nonce + "ZdJqM15EeO2zWc08" + extra, false);
            JSONObject body = new JSONObject().put("app", 0).put("os", 1).put("qimeiParams", new JSONObject()
                    .put("key", wrappedKey).put("params", params).put("time", String.valueOf(ts))
                    .put("nonce", nonce).put("sign", sign).put("extra", extra));
            Map<String, String> headers = new HashMap<>();
            headers.put("Content-Type", "application/json");
            headers.put("method", "GetQimei");
            headers.put("service", "trpc.tme_datasvr.qimeiproxy.QimeiProxy");
            headers.put("appid", "qimei_qq_android");
            headers.put("User-Agent", "QQMusic");
            headers.put("timestamp", String.valueOf(ts));
            headers.put("sign", md5Hex("qimei_qq_androidpzAuCmaFAaFaHrdakPjLIEqKrGnSOOvH" + ts, false));
            HttpResult res = httpPost("qq", "https://api.tencentmusic.com/tme/trpc/proxy", headers,
                    body.toString().getBytes(StandardCharsets.UTF_8), 20000);
            if (res.status != 200 || res.data == null) return;
            JSONObject root = new JSONObject(new String(res.data, StandardCharsets.UTF_8));
            Object dataNode = root.opt("data");
            if (dataNode instanceof String) dataNode = new JSONObject((String) dataNode);
            if (dataNode instanceof JSONObject && ((JSONObject) dataNode).optJSONObject("data") != null) {
                dataNode = ((JSONObject) dataNode).optJSONObject("data");
            }
            if (!(dataNode instanceof JSONObject)) return;
            JSONObject d = (JSONObject) dataNode;
            String q16 = d.optString("q16", ""), q36 = d.optString("q36", "");
            if (!q16.isEmpty() && !q36.isEmpty()) {
                statePrefs.edit().putString("qq.qimei", q16).putString("qq.qimei36", q36)
                        .putLong("qq.qimeiExpiry", System.currentTimeMillis() / 1000L + 86400).apply();
            }
        } catch (Exception ignored) {}
    }

    private JSONObject qqDeviceComm() throws Exception {
        JSONObject comm = new JSONObject()
                .put("ct", 11).put("cv", 14090008).put("v", 14090008).put("chid", "10003505")
                .put("tmeAppID", "qqmusic").put("QIMEI", qqQIMEI()).put("QIMEI36", qqQIMEI36())
                .put("OpenUDID", qqOpenUDID()).put("udid", qqOpenUDID()).put("OpenUDID2", qqOpenUDID())
                .put("aid", qqAndroidID()).put("os_ver", "10").put("phonetype", "MI 6")
                .put("devicelevel", 29).put("newdevicelevel", 29).put("rom", qqROM());
        String uid = statePrefs.getString("qq.sessionUID", "");
        String sid = statePrefs.getString("qq.sessionSID", "");
        if (!uid.isEmpty()) comm.put("uid", uid);
        if (!sid.isEmpty()) comm.put("sid", sid);
        return comm;
    }

    private static final class MusicuResult {
        final JSONObject data;
        final int code;
        MusicuResult(JSONObject data, int code) { this.data = data; this.code = code; }
    }

    private MusicuResult qqMusicu(String module, String method, JSONObject param, QQCreds creds, boolean includeAuth) {
        try {
            JSONObject comm = qqDeviceComm();
            if (includeAuth && creds != null) {
                comm.put("qq", creds.musicId).put("authst", creds.authst).put("tmeLoginType", creds.loginType);
            }
            JSONObject body = new JSONObject().put("comm", comm)
                    .put("req_0", new JSONObject().put("module", module).put("method", method)
                            .put("param", param != null ? param : new JSONObject()));
            Map<String, String> headers = new HashMap<>();
            headers.put("Content-Type", "application/json");
            headers.put("User-Agent", "QQMusic 14090008(android 10)");
            if (creds != null) headers.put("Cookie", creds.cookie);
            HttpResult res = httpPost("qq", "https://u.y.qq.com/cgi-bin/musicu.fcg", headers,
                    body.toString().getBytes(StandardCharsets.UTF_8), 25000);
            if (res.error != null || res.data == null) return new MusicuResult(null, -1);
            JSONObject root = new JSONObject(new String(res.data, StandardCharsets.UTF_8));
            int topCode = root.optInt("code", 0);
            if (topCode != 0) return new MusicuResult(null, topCode);
            JSONObject req0 = root.optJSONObject("req_0");
            if (req0 == null) return new MusicuResult(null, -3);
            int code = req0.optInt("code", 0);
            if (code != 0) return new MusicuResult(null, code);
            int subcode = req0.optInt("subcode", 0);
            if (subcode != 0) return new MusicuResult(null, subcode);
            return new MusicuResult(req0.optJSONObject("data"), 0);
        } catch (Exception e) {
            return new MusicuResult(null, -2);
        }
    }

    private String[] ensureQQSession() {
        String uid = statePrefs.getString("qq.sessionUID", "");
        String sid = statePrefs.getString("qq.sessionSID", "");
        if (!uid.isEmpty() && !sid.isEmpty() && dailyDateKey().equals(statePrefs.getString("qq.sessionDay", ""))) {
            return new String[]{uid, sid};
        }
        try {
            MusicuResult res = qqMusicu("music.getSession.session", "GetSession",
                    new JSONObject().put("uid", uid).put("vkey", 0).put("caller", uid.isEmpty() ? 2 : 1),
                    null, false);
            JSONObject session = res.data != null ? res.data.optJSONObject("session") : null;
            if (session == null) return null;
            String newUid = session.optString("uid", ""), newSid = session.optString("sid", "");
            if (newUid.isEmpty() || newSid.isEmpty()) return null;
            statePrefs.edit().putString("qq.sessionUID", newUid).putString("qq.sessionSID", newSid)
                    .putString("qq.sessionDay", dailyDateKey()).apply();
            return new String[]{newUid, newSid};
        } catch (Exception e) {
            return null;
        }
    }

    private String[] resolveQQIdentity(JSONObject segment, QQCreds creds) {
        String songMid = segment.optString("qqMid", "");
        long songId = segment.optLong("qqSongID", 0);
        String mediaMid = segment.optString("qqMediaMid", "");
        try {
            JSONObject idMap = new JSONObject(statePrefs.getString("qq.songIDs", "{}"));
            JSONObject mmMap = new JSONObject(statePrefs.getString("qq.mediaMids", "{}"));
            if (songId == 0) songId = idMap.optLong(songMid, 0);
            if (mediaMid.isEmpty()) mediaMid = mmMap.optString(songMid, "");
            if (songId > 0 && !mediaMid.isEmpty()) return new String[]{String.valueOf(songId), mediaMid};

            MusicuResult res = qqMusicu("music.pf_song_detail_svr", "get_song_detail_yqq",
                    new JSONObject().put("song_type", 0).put("song_mid", songMid), creds, true);
            JSONObject trackInfo = res.data != null ? res.data.optJSONObject("track_info") : null;
            if (trackInfo != null) {
                String mid = trackInfo.optString("mid", "");
                if (!mid.isEmpty() && !mid.equals(songMid)) return null;
                if (songId == 0) songId = trackInfo.optLong("id", 0);
                if (mediaMid.isEmpty()) {
                    JSONObject file = trackInfo.optJSONObject("file");
                    mediaMid = firstNonEmpty(
                            file != null ? file.optString("media_mid") : "",
                            file != null ? file.optString("strMediaMid") : "",
                            file != null ? file.optString("mediaMid") : "",
                            trackInfo.optString("strMediaMid"),
                            trackInfo.optString("media_mid"),
                            trackInfo.optString("mediaMid"));
                }
            }
            if (songId <= 0) return null;
            idMap.put(songMid, songId);
            if (!mediaMid.isEmpty()) mmMap.put(songMid, mediaMid);
            statePrefs.edit().putString("qq.songIDs", idMap.toString()).putString("qq.mediaMids", mmMap.toString()).apply();
            return new String[]{String.valueOf(songId), mediaMid};
        } catch (Exception e) {
            return null;
        }
    }

    private String extractQQVKey(JSONObject data) {
        if (data == null) return null;
        JSONArray infos = data.optJSONArray("midurlinfo");
        if (infos == null) return null;
        for (int i = 0; i < infos.length(); i++) {
            JSONObject info = infos.optJSONObject(i);
            if (info == null) continue;
            String vk = info.optString("vkey", "");
            if (!vk.isEmpty()) return vk;
            String purl = info.optString("purl", "");
            int idx = purl.indexOf("vkey=");
            if (idx >= 0) {
                String rest = purl.substring(idx + 5);
                int amp = rest.indexOf('&');
                String val = amp >= 0 ? rest.substring(0, amp) : rest;
                if (!val.isEmpty()) return val;
            }
        }
        return null;
    }

    private String fetchQQVKey(String songMid, String mediaMid, QQCreds creds) {
        String cacheKey = creds.musicId + "|" + songMid + "|" + mediaMid;
        long now = System.currentTimeMillis() / 1000L;
        VkeyEntry cached = qqVkeyCache.get(cacheKey);
        if (cached != null && now - cached.atSec < 900) return cached.vkey;
        Long cd = qqVkeyCooldown.get(cacheKey);
        if (cd != null && cd > now) return null;
        try {
            String pref = !mediaMid.isEmpty() ? mediaMid : songMid;
            List<String> filenames = new ArrayList<>();
            for (String[] pair : new String[][]{{"M500","mp3"},{"M800","mp3"},{"C400","m4a"},{"RS02","mp3"}}) {
                for (String n : new String[]{
                        pair[0] + songMid + pref + "." + pair[1],
                        pair[0] + pref + "." + pair[1],
                        pair[0] + songMid + songMid + "." + pair[1],
                        pair[0] + songMid + "." + pair[1]
                }) {
                    if (!filenames.contains(n)) filenames.add(n);
                }
            }
            JSONArray fnArr = new JSONArray(), mids = new JSONArray(), types = new JSONArray();
            for (String n : filenames) { fnArr.put(n); mids.put(songMid); types.put(0); }
            JSONObject vkeyParam = new JSONObject()
                    .put("filename", fnArr).put("guid", qqGUID()).put("songmid", mids)
                    .put("songtype", types).put("uin", creds.musicId).put("loginflag", 1).put("platform", "20");
            int hash = 5381;
            for (byte b : creds.gtkKey.getBytes(StandardCharsets.UTF_8)) hash = hash * 33 + (b & 0xFF);
            int gtk = hash & 0x7FFFFFFF;
            JSONObject webBody = new JSONObject()
                    .put("comm", new JSONObject().put("uin", Long.parseLong(creds.musicId)).put("format", "json")
                            .put("ct", 19).put("cv", 0).put("g_tk", gtk).put("authst", creds.loginKey))
                    .put("req", new JSONObject().put("module", "CDN.SrfCdnDispatchServer").put("method", "GetCdnDispatch")
                            .put("param", new JSONObject().put("guid", qqGUID()).put("calltype", 0).put("userip", "")))
                    .put("req_0", new JSONObject().put("module", "vkey.GetVkeyServer").put("method", "CgiGetVkey")
                            .put("param", vkeyParam));
            String url = "https://u.y.qq.com/cgi-bin/musicu.fcg?format=json&data=" + URLEncoder.encode(webBody.toString(), "UTF-8");
            Map<String, String> headers = new HashMap<>();
            headers.put("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0");
            headers.put("Referer", "https://y.qq.com/");
            headers.put("Origin", "https://y.qq.com");
            headers.put("Cookie", creds.cookie);
            HttpResult res = httpGet("qq", url, headers, 15000);
            String vkey = null;
            boolean transportFail = res.error != null || res.status != 200 || res.data == null;
            if (!transportFail) {
                JSONObject root = new JSONObject(new String(res.data, StandardCharsets.UTF_8));
                if (root.optInt("code", -1) == 0) {
                    JSONObject req0 = root.optJSONObject("req_0");
                    if (req0 != null && req0.optInt("code", -1) == 0) vkey = extractQQVKey(req0.optJSONObject("data"));
                } else transportFail = true;
            }
            if (vkey == null) {
                MusicuResult fallback = qqMusicu("vkey.GetVkeyServer", "CgiGetVkey", vkeyParam, creds, true);
                if (fallback.data != null) vkey = extractQQVKey(fallback.data);
            }
            if (vkey != null) {
                if (qqVkeyCache.size() > 64) qqVkeyCache.clear();
                qqVkeyCache.put(cacheKey, new VkeyEntry(vkey, now));
            } else {
                qqVkeyCooldown.put(cacheKey, now + (transportFail ? 300 : 3600));
            }
            return vkey;
        } catch (Exception e) {
            return null;
        }
    }

    private int sendQQSegment(JSONObject segment) {
        int seconds = segment.optInt("seconds", 0);
        int allowance = 24 * 3600 - dailyReportedSeconds("qq");
        if (seconds <= 0 || allowance <= 0) return OUTCOME_DROP;
        seconds = Math.min(seconds, allowance);
        QQCreds creds = deriveQQCreds(credentialsFor("qq"));
        if (creds == null) return OUTCOME_PRE_SEND_FAILED;
        ensureQQQIMEI();

        MusicuResult probe = qqMusicu("music.soundPower.SoundPowerSvr", "QueryLevelDetailPage",
                new JSONObject(), creds, true);
        if (probe.code != 0) {
            return OUTCOME_PRE_SEND_FAILED;
        }
        String[] session = ensureQQSession();
        if (session == null) return OUTCOME_PRE_SEND_FAILED;
        String[] identity = resolveQQIdentity(segment, creds);
        if (identity == null) return OUTCOME_PRE_SEND_FAILED;
        String songMid = segment.optString("qqMid");
        String vkey = fetchQQVKey(songMid, identity[1], creds);
        if (vkey == null) return OUTCOME_PRE_SEND_FAILED;

        try {
            long optime = System.currentTimeMillis() / 1000L;
            String timekey = md5Hex(optime + "" + seconds + creds.musicId + "gk2$Lh-&l4#!4iow", true);
            JSONObject scene = new JSONObject()
                    .put("screen_on", 1).put("app_in", 1).put("app_time", seconds)
                    .put("playpage_time", (int) (seconds * 0.4)).put("tag_id", 10001)
                    .put("tag_type", 15).put("start_playtype", 0).put("start_playtime", 0);
            String sceneBase64 = Base64.encodeToString(scene.toString().getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
            String[][] commPairs = {
                {"ct","11"},{"cv","14090008"},{"v","14090008"},{"chid","10003505"},{"tmeAppID","qqmusic"},
                {"QIMEI",qqQIMEI()},{"QIMEI36",qqQIMEI36()},{"OpenUDID",qqOpenUDID()},{"udid",qqOpenUDID()},
                {"OpenUDID2",qqOpenUDID()},{"aid",qqAndroidID()},{"os_ver","10"},{"phonetype","MI 6"},
                {"devicelevel","29"},{"newdevicelevel","29"},{"rom",qqROM()},{"guid",qqGUID()},
                {"qq",creds.musicId},{"authst",creds.authst},{"tmeLoginType",String.valueOf(creds.loginType)},
                {"uid",session[0]},{"sid",session[1]}
            };
            String artists = segment.optString("artists", "").replace(" / ", ",");
            String[][] attrs = {
                {"cmd","1"},{"optime",String.valueOf(optime)},{"nettype","1030"},{"QQ",creds.musicId},
                {"uid",session[0]},{"os","10"},{"model","MI 6"},{"version","14.9.0.8"},{"songtype","1"},
                {"playtype","5"},{"from","8,"},{"openstore","0"},{"crytype","2"},{"paytype","1"},
                {"hijackflag","1001"},{"desktoplyric","0"},{"playdevice","0"},{"playlist_mode","0"},
                {"outdev","0"},{"url","16"},{"playmode","1"},{"repeat_times","-1"},{"string25","free"},
                {"string26","n"},{"string29","0"},{"supersound","5"},{"cdn",""},{"cdnip",""},
                {"hasFirstBuffer","3"},{"filetype","4"},{"err","0"},{"time2","161"},{"issoftdecode","1"},
                {"component_type","-1"},{"wait_time","325"},{"player_retry","0"},
                {"audiotime",String.valueOf(segment.optInt("duration") * 1000L)},
                {"timekey",timekey},{"co_singer",artists},{"vkey",vkey},
                {"time",String.valueOf(seconds)},{"play_duration_mi",String.valueOf(seconds * 1000L)},
                {"errcode",""},{"play_speed","1.0"},{"vip_level","69632"},{"audio_effect","0:0"},
                {"string27",sceneBase64},{"songid",identity[0]},{"singerid","0"},{"fversion","0"},{"buildver","1"}
            };
            StringBuilder xml = new StringBuilder("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\r\n<root>\r\n");
            for (String[] p : commPairs) {
                xml.append("    <").append(p[0]).append('>').append(xmlEscape(p[1])).append("</").append(p[0]).append(">\r\n");
            }
            xml.append("    <cid>228</cid>\r\n    <item");
            for (String[] p : attrs) {
                xml.append(' ').append(p[0]).append("=\"").append(xmlEscape(p[1])).append('"');
            }
            xml.append("/>\r\n</root>");

            Map<String, String> headers = new HashMap<>();
            headers.put("Content-Type", "application/octet-stream");
            headers.put("Content-Encoding", "gzip");
            headers.put("User-Agent", "QQMusic 14090008(android 10)");
            headers.put("Cookie", creds.cookie);
            HttpResult res = httpPost("qq", "https://stat6.y.qq.com/android/fcgi-bin/imusic_tj", headers,
                    gzipStored(xml.toString().getBytes(StandardCharsets.UTF_8)), 20000);
            if (res.error != null || res.status != 200 || res.data == null) return OUTCOME_PRE_SEND_FAILED;
            Integer code = parseQQReportCode(res.data);
            if (code == null || code != 0) return OUTCOME_PRE_SEND_FAILED;
            if (segment.optBoolean("first", false)) {
                JSONObject item = new JSONObject()
                        .put("id", identity[0]).put("type", 2)
                        .put("lastTime", System.currentTimeMillis() / 1000L)
                        .put("listenCnt", 1).put("auxillaryID", songMid);
                qqMusicu("music.musicasset.PlayRecentlyWrite", "ReportPlayRecentlyInfo",
                        new JSONObject().put("data", new JSONArray().put(item)), creds, true);
            }
            return OUTCOME_ACCEPTED;
        } catch (Exception e) {
            return OUTCOME_DROP;
        }
    }

    // MARK: - 3. Qishui (PC 4.0.0 MCS applog + signed mcheck/action/played_media)

    private static final String QISHUI_FIXED_DEVICE_ID = "3515564171222387";
    private static final String QISHUI_FIXED_INSTALL_ID = "3515564171226483";
    private static final String QISHUI_PC_UA = "LunaPC/4.0.0(604844871)";
    private static final String QISHUI_CRONET_UA = "Cronet/TTNetVersion:992a646e 2026-06-12 QuicVersion:40cc763c 2025-07-01";
    private static final String KEY_QISHUI_SIGNER_URL = "qishuiSignerURL";
    private static final String KEY_QISHUI_SIGNER_URLS = "qishuiSignerURLs";
    private static final String KEY_QISHUI_SIGNER_TOKEN = "qishuiSignerToken";
    private static final String KEY_QISHUI_SIGNER_FETCHED_AT = "qishuiSignerURLFetchedAt";

    private static String qishuiBuiltInSignerToken() {
        return "12a43d3b4a940156" + "2721cf3070447090" + "2954805fdf0cda29";
    }

    private synchronized void scheduleQishuiRetry(long delaySec) {
        if (qishuiRetryFuture != null) qishuiRetryFuture.cancel(false);
        qishuiRetryFuture = retryScheduler.schedule(() -> flushPlatform("qishui"), Math.max(1L, delaySec), TimeUnit.SECONDS);
    }

    private String qishuiDeviceID() {
        if (!QISHUI_FIXED_DEVICE_ID.equals(statePrefs.getString("qishuiDeviceID", null))) {
            statePrefs.edit().putString("qishuiDeviceID", QISHUI_FIXED_DEVICE_ID).apply();
        }
        return QISHUI_FIXED_DEVICE_ID;
    }

    private String qishuiInstallID() {
        if (!QISHUI_FIXED_INSTALL_ID.equals(statePrefs.getString("qishuiInstallID", null))) {
            statePrefs.edit().putString("qishuiInstallID", QISHUI_FIXED_INSTALL_ID).apply();
        }
        return QISHUI_FIXED_INSTALL_ID;
    }

    private double qishuiLaunchDurationMs() {
        long elapsed = Math.max(0L, SystemClock.elapsedRealtime() - qishuiLaunchElapsedMs);
        return elapsed + 1000.0;
    }

    private String qishuiCommonQuery(String deviceId) {
        String installId = qishuiInstallID();
        String[][] common = {
            {"aid","386088"},{"app_name","luna_pc"},{"region","cn"},{"geo_region","cn"},
            {"os_region","cn"},{"sim_region",""},{"device_id",deviceId},{"cdid",""},{"iid",installId},
            {"version_name","4.0.0"},{"version_code","40000000"},{"channel","official"},{"build_mode","master"},
            {"network_carrier",""},{"ac","wifi"},{"tz_name",TimeZone.getDefault().getID()},
            {"resolution",""},{"device_platform","windows"},{"device_type","Windows"},
            {"os_version","Windows 11 Home China"},{"fp",deviceId}
        };
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < common.length; i++) {
            if (i > 0) sb.append('&');
            try {
                sb.append(common[i][0]).append('=').append(URLEncoder.encode(common[i][1], "UTF-8"));
            } catch (Exception ignored) {}
        }
        return sb.toString();
    }

    private String qishuiCookieHeader(JSONObject creds) {
        if (creds == null) return "";
        String cookie = creds.optString("cookie", "");
        String sid = creds.optString("sessionid", "");
        if (!sid.isEmpty() && !cookie.contains("sessionid=")) {
            cookie = cookie.isEmpty() ? "sessionid=" + sid : cookie + "; sessionid=" + sid;
        }
        if (!cookie.isEmpty() && !cookie.contains("=")) cookie = "sessionid=" + cookie;
        return cookie;
    }

    private static boolean qishuiResponseBodyOK(byte[] data) {
        if (data == null || data.length == 0) return true;
        try {
            JSONObject dict = new JSONObject(new String(data, StandardCharsets.UTF_8));
            for (String key : new String[]{"status_code", "code", "err_code"}) {
                if (dict.has(key) && !dict.isNull(key)) {
                    Object val = dict.opt(key);
                    if (val instanceof Number) {
                        if (((Number) val).intValue() != 0) return false;
                    } else if (val instanceof String) {
                        try {
                            if (Integer.parseInt(((String) val).trim()) != 0) return false;
                        } catch (NumberFormatException ignored) {}
                    }
                }
            }
        } catch (Exception ignored) {}
        return true;
    }

    private boolean qishuiFillBuiltInTokenIfNeeded() {
        String existing = statePrefs.getString(KEY_QISHUI_SIGNER_TOKEN, "");
        if (existing != null && !existing.isEmpty()) return false;
        statePrefs.edit().putString(KEY_QISHUI_SIGNER_TOKEN, qishuiBuiltInSignerToken()).apply();
        return true;
    }

    private static boolean isHex40(String s) {
        if (s == null || s.length() != 40) return false;
        for (int i = 0; i < 40; i++) {
            char c = s.charAt(i);
            boolean ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
            if (!ok) return false;
        }
        return true;
    }

    private static boolean isValidSignerToken(String s) {
        if (s == null || s.length() < 16 || s.length() > 128) return false;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            boolean ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
                    || (c >= '0' && c <= '9') || c == '_' || c == '-';
            if (!ok) return false;
        }
        return true;
    }

    private static String normalizeSignerUrl(String raw) {
        if (raw == null || raw.isEmpty()) return null;
        try {
            URL u = new URL(raw.trim());
            String scheme = u.getProtocol() != null ? u.getProtocol().toLowerCase(Locale.US) : "";
            String host = u.getHost() != null ? u.getHost().toLowerCase(Locale.US) : "";
            String path = u.getPath() != null ? u.getPath() : "";
            if (!"https".equals(scheme) || host.isEmpty() || !host.contains(".")
                    || "localhost".equals(host) || host.endsWith(".local")
                    || u.getUserInfo() != null || u.getPort() != -1
                    || (!path.isEmpty() && !"/".equals(path))) {
                return null;
            }
            return "https://" + host;
        } catch (Exception ignored) {
            return null;
        }
    }

    private List<String> qishuiSignerUrls() {
        List<String> urls = new ArrayList<>();
        String saved = statePrefs.getString(KEY_QISHUI_SIGNER_URLS, "");
        if (saved != null && !saved.isEmpty()) {
            for (String line : saved.split("\\s+")) {
                String clean = normalizeSignerUrl(line);
                if (clean != null && !urls.contains(clean)) urls.add(clean);
            }
        }
        String single = normalizeSignerUrl(statePrefs.getString(KEY_QISHUI_SIGNER_URL, ""));
        if (single != null && !urls.contains(single)) urls.add(single);
        return urls;
    }

    private void saveQishuiSignerUrls(List<String> urls) {
        if (urls == null || urls.isEmpty()) return;
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < urls.size(); i++) {
            if (i > 0) sb.append('\n');
            sb.append(urls.get(i));
        }
        statePrefs.edit()
                .putString(KEY_QISHUI_SIGNER_URLS, sb.toString())
                .putString(KEY_QISHUI_SIGNER_URL, urls.get(0))
                .apply();
    }

    private boolean qishuiRefreshSignerConfig(boolean force, boolean overwriteToken) {
        long nowSec = System.currentTimeMillis() / 1000L;
        long lastFetched = statePrefs.getLong(KEY_QISHUI_SIGNER_FETCHED_AT, 0L);
        if (!force && nowSec - lastFetched < 600L) {
            return qishuiFillBuiltInTokenIfNeeded();
        }
        statePrefs.edit().putLong(KEY_QISHUI_SIGNER_FETCHED_AT, nowSec).apply();

        // 先取 main 最新 commit SHA，把不可变 SHA 路径的 raw / ghfast 源排最前绕开 CDN 缓存。
        String commitSha = "";
        Map<String, String> shaHeaders = new HashMap<>();
        shaHeaders.put("Accept", "application/vnd.github.sha");
        shaHeaders.put("Cache-Control", "no-cache");
        shaHeaders.put("User-Agent", "CodaDurationTweak");
        HttpResult shaRes = httpGet("qishui",
                "https://api.github.com/repos/AuqarX/coda-duration-tweak/commits/main?t=" + nowSec,
                shaHeaders, 12000);
        if (shaRes.error == null && shaRes.status == 200 && shaRes.data != null
                && shaRes.data.length > 0 && shaRes.data.length <= 128) {
            String shaText = new String(shaRes.data, StandardCharsets.UTF_8).trim();
            if (isHex40(shaText)) commitSha = shaText.toLowerCase(Locale.US);
        }

        List<String> sources = new ArrayList<>();
        if (!commitSha.isEmpty()) {
            sources.add("https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/" + commitSha + "/signer-url.txt");
            sources.add("https://ghfast.top/https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/" + commitSha + "/signer-url.txt");
        }
        sources.add("https://api.github.com/repos/AuqarX/coda-duration-tweak/contents/signer-url.txt?ref=main&t=" + nowSec);
        sources.add("https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/main/signer-url.txt?t=" + nowSec);
        sources.add("https://ghfast.top/https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/main/signer-url.txt?t=" + nowSec);

        List<String> matchedUrls = null;
        String matchedToken = "";
        for (String src : sources) {
            Map<String, String> reqHeaders = new HashMap<>();
            reqHeaders.put("Cache-Control", "no-cache");
            reqHeaders.put("User-Agent", "CodaDurationTweak");
            if (src.startsWith("https://api.github.com/")) {
                reqHeaders.put("Accept", "application/vnd.github.raw+json");
            }
            HttpResult res = httpGet("qishui", src, reqHeaders, 20000);
            if (res.error != null || res.status != 200 || res.data == null
                    || res.data.length == 0 || res.data.length > 2048) continue;
            String text = new String(res.data, StandardCharsets.UTF_8);
            String[] parts = text.split("\\s+");
            List<String> urls = new ArrayList<>();
            String tokenCandidate = "";
            for (String p : parts) {
                if (p == null || p.isEmpty()) continue;
                String clean = normalizeSignerUrl(p);
                if (clean != null) {
                    if (!urls.contains(clean)) urls.add(clean);
                } else if (tokenCandidate.isEmpty() && !p.contains("://") && isValidSignerToken(p)) {
                    tokenCandidate = p;
                }
            }
            if (urls.isEmpty()) continue;
            matchedUrls = urls;
            matchedToken = tokenCandidate;
            break;
        }

        if (matchedUrls == null || matchedUrls.isEmpty()) return qishuiFillBuiltInTokenIfNeeded();
        boolean changed = false;
        List<String> oldUrls = qishuiSignerUrls();
        if (!matchedUrls.equals(oldUrls)) {
            saveQishuiSignerUrls(matchedUrls);
            changed = true;
        }
        if (!matchedToken.isEmpty()) {
            String oldToken = statePrefs.getString(KEY_QISHUI_SIGNER_TOKEN, "");
            if (!matchedToken.equals(oldToken) && (overwriteToken || oldToken.isEmpty())) {
                statePrefs.edit().putString(KEY_QISHUI_SIGNER_TOKEN, matchedToken).apply();
                changed = true;
            }
        }
        if (qishuiFillBuiltInTokenIfNeeded()) changed = true;
        return changed;
    }

    private boolean qishuiApplySignature(String requestUrl, Map<String, String> headers, byte[] bodyBytes,
                                         boolean allowRefresh, boolean retried) {
        List<String> bases = qishuiSignerUrls();
        String token = statePrefs.getString(KEY_QISHUI_SIGNER_TOKEN, "");
        token = token != null ? token : "";
        if ((bases.isEmpty() || token.isEmpty()) && !retried && allowRefresh) {
            qishuiRefreshSignerConfig(true, false);
            return qishuiApplySignature(requestUrl, headers, bodyBytes, allowRefresh, true);
        }
        if (bases.isEmpty() || token.isEmpty()) return false;
        try {
            JSONObject payload = new JSONObject()
                    .put("url", requestUrl)
                    .put("ua", headers.get("User-Agent") != null ? headers.get("User-Agent") : "")
                    .put("body", new String(bodyBytes, StandardCharsets.UTF_8))
                    .put("deviceId", qishuiDeviceID());
            byte[] payloadBytes = payload.toString().getBytes(StandardCharsets.UTF_8);
            Map<String, String> signHeaders = new HashMap<>();
            signHeaders.put("Content-Type", "application/json");
            signHeaders.put("x-signer-token", token);
            int timeoutMs = allowRefresh ? 15000 : 8000;
            for (int i = 0; i < bases.size(); i++) {
                String base = bases.get(i).trim();
                while (base.endsWith("/")) base = base.substring(0, base.length() - 1);
                HttpResult res = httpPost("qishui", base + "/sign", signHeaders, payloadBytes, timeoutMs);
                JSONObject signedHeaders = null;
                if (res.error == null && res.status == 200 && res.data != null && res.data.length > 0) {
                    try {
                        JSONObject parsed = new JSONObject(new String(res.data, StandardCharsets.UTF_8));
                        signedHeaders = parsed.optJSONObject("headers");
                    } catch (Exception ignored) {}
                }
                if (signedHeaders != null && !signedHeaders.optString("X-Helios").isEmpty()
                        && !signedHeaders.optString("X-Medusa").isEmpty()) {
                    Iterator<String> it = signedHeaders.keys();
                    while (it.hasNext()) {
                        String k = it.next();
                        String v = signedHeaders.optString(k, "");
                        if (!v.isEmpty()) headers.put(k, v);
                    }
                    if (i > 0) {
                        List<String> reordered = new ArrayList<>();
                        reordered.add(bases.get(i));
                        for (int j = 0; j < bases.size(); j++) {
                            if (j != i) reordered.add(bases.get(j));
                        }
                        saveQishuiSignerUrls(reordered);
                    }
                    return true;
                }
            }
            if (allowRefresh && !retried && qishuiRefreshSignerConfig(true, true)) {
                return qishuiApplySignature(requestUrl, headers, bodyBytes, allowRefresh, true);
            }
            return false;
        } catch (Exception e) {
            return false;
        }
    }

    private int sendQishuiSegment(JSONObject segment) {
        JSONObject creds = credentialsFor("qishui");
        String cookieHeader = qishuiCookieHeader(creds);
        String userId = creds != null ? firstNonEmpty(creds.optString("userid"), creds.optString("user_id")) : "";
        if (cookieHeader.isEmpty() && userId.isEmpty()) return OUTCOME_PRE_SEND_FAILED;
        try {
            String deviceId = qishuiDeviceID();
            String kind = segment.optString("kind");
            boolean isPlaying = !"duration".equals(kind) || !segment.optBoolean("final");
            JSONObject custom = new JSONObject()
                    .put("pc_channel", "official").put("scale_factor", 1.5)
                    .put("readable_os_version", "10")
                    .put("is_playing", isPlaying).put("is_background", 0)
                    .put("background_type", "foreground")
                    .put("user_login_status", 1).put("user_vip_status", 1)
                    .put("network_type", "").put("os_arch", "x64")
                    .put("pc_channel_vip_buy_qualification", 1)
                    .put("auto_startup", 0)
                    .put("running_duration", (long) (qishuiLaunchDurationMs() / 1000.0));
            JSONObject body = new JSONObject()
                    .put("caller", "luna.desktop.client")
                    .put("user", new JSONObject()
                            .put("user_unique_id", deviceId).put("user_type", 12)
                            .put("user_id", userId)
                            .put("user_is_auth", true).put("user_is_login", true)
                            .put("device_id", deviceId))
                    .put("header", new JSONObject()
                            .put("app_id", 386088).put("app_channel", "master")
                            .put("channel", "master").put("pc_channel", "official")
                            .put("app_version", "4.0.0").put("os_name", "windows")
                            .put("os_version", "10.0.22631")
                            .put("resolution", "1707x1067")
                            .put("custom", custom.toString()))
                    .put("events", qishuiEvents(segment));
            byte[] bodyBytes = body.toString().getBytes(StandardCharsets.UTF_8);
            Map<String, String> headers = new HashMap<>();
            headers.put("Content-Type", "application/json");
            headers.put("User-Agent", QISHUI_CRONET_UA);
            headers.put("X-SS-STUB", md5Hex(bodyBytes, true));
            HttpResult res = httpPost("qishui", "https://mcs.zijieapi.com/v1/json", headers, bodyBytes, 20000);
            if (res.error != null) return isConnectFailure(res.error) ? OUTCOME_PRE_SEND_FAILED : OUTCOME_DROP;
            if (res.status < 200 || res.status >= 300) return OUTCOME_DROP;

            String trackId = segment.optString("qishuiTrackID");
            String query = qishuiCommonQuery(deviceId);
            if ("start".equals(kind)) {
                if (!cookieHeader.isEmpty()) {
                    byte[] rBytes = new JSONObject().put("track_ids", new JSONArray().put(trackId))
                            .toString().getBytes(StandardCharsets.UTF_8);
                    Map<String, String> rh = new HashMap<>();
                    rh.put("Content-Type", "application/json");
                    rh.put("User-Agent", QISHUI_PC_UA);
                    rh.put("Referer", "https://www.qishui.com/");
                    rh.put("X-SS-STUB", md5Hex(rBytes, true));
                    rh.put("Cookie", cookieHeader);
                    httpPost("qishui", "https://api.qishui.com/luna/me/recently-played?" + query, rh, rBytes, 20000);
                }
                // 开播前非阻塞 mcheck 试探（PC 4.0.0），失败跳过，不影响主链路。
                try {
                    JSONObject mItem = new JSONObject()
                            .put("type", "track").put("id", trackId)
                            .put("play_count", new JSONObject().put("600", 0).put("3600", 0).put("86400", 0))
                            .put("attr", new JSONObject().put("duration", Math.max(0, segment.optInt("duration")) * 1000L));
                    byte[] mBytes = new JSONObject()
                            .put("media_list", new JSONArray().put(mItem))
                            .put("scene", 1).put("scene_name", "track_reco").put("queue_type", "daily_mix")
                            .toString().getBytes(StandardCharsets.UTF_8);
                    String mUrl = "https://api.qishui.com/luna/pc/mcheck?" + query;
                    Map<String, String> mh = new HashMap<>();
                    mh.put("Content-Type", "application/json; charset=utf-8");
                    mh.put("User-Agent", QISHUI_PC_UA);
                    mh.put("x-luna-background-type", "foreground");
                    mh.put("x-luna-is-background-req", "0");
                    mh.put("x-luna-is-local-user", "1");
                    mh.put("X-SS-STUB", md5Hex(mBytes, true));
                    if (qishuiApplySignature(mUrl, mh, mBytes, false, false)) {
                        if (!cookieHeader.isEmpty()) mh.put("Cookie", cookieHeader);
                        httpPost("qishui", mUrl, mh, mBytes, 8000);
                    }
                } catch (Exception ignored) {}

                JSONObject act = new JSONObject()
                        .put("action_type", "play").put("item_type", "track").put("item_id", trackId)
                        .put("scene_name", "track_reco").put("queue_type", "daily_mix").put("sub_queue_type", "")
                        .put("is_collected", false).put("need_report_feed", false)
                        .put("feed_request_id", "").put("is_listen_video", false);
                byte[] aBytes = new JSONObject().put("actions", new JSONArray().put(act))
                        .toString().getBytes(StandardCharsets.UTF_8);
                String aUrl = "https://api.qishui.com/luna/pc/action?" + query;
                Map<String, String> ah = new HashMap<>();
                ah.put("Content-Type", "application/json; charset=utf-8");
                ah.put("User-Agent", QISHUI_PC_UA);
                ah.put("X-SS-STUB", md5Hex(aBytes, true));
                if (!qishuiApplySignature(aUrl, ah, aBytes, true, false)) return OUTCOME_PRE_SEND_FAILED;
                if (!cookieHeader.isEmpty()) ah.put("Cookie", cookieHeader);
                HttpResult aRes = httpPost("qishui", aUrl, ah, aBytes, 20000);
                if (aRes.error != null || aRes.status < 200 || aRes.status >= 300 || !qishuiResponseBodyOK(aRes.data)) {
                    return OUTCOME_PRE_SEND_FAILED;
                }
            } else if ("duration".equals(kind) && segment.optInt("seconds", 0) > 0) {
                int cumulative = segment.optInt("cumulativeSeconds", 0);
                if (cumulative <= 0) cumulative = segment.optInt("seconds", 0);
                if (cumulative > 0) {
                    int feedCount = statePrefs.getInt("qishuiFeedCount", 0) + 1;
                    statePrefs.edit().putInt("qishuiFeedCount", feedCount).apply();
                    JSONObject pm = new JSONObject()
                            .put("media_id", trackId).put("type", "track").put("media_type", "track")
                            .put("duration", segment.optInt("duration")).put("played_mills", cumulative * 1000L);
                    byte[] fBytes = new JSONObject()
                            .put("played_media", new JSONArray().put(pm))
                            .put("is_first_request", false).put("is_did_first_request", false)
                            .put("feed_counts", new JSONObject().put("mix_session_count", feedCount))
                            .toString().getBytes(StandardCharsets.UTF_8);
                    String fUrl = "https://api.qishui.com/luna/pc/feed/song-tab?" + query;
                    Map<String, String> fh = new HashMap<>();
                    fh.put("Content-Type", "application/json; charset=utf-8");
                    fh.put("User-Agent", QISHUI_PC_UA);
                    fh.put("x-luna-background-type", "foreground");
                    fh.put("x-luna-is-background-req", "0");
                    fh.put("x-luna-is-local-user", "1");
                    fh.put("X-SS-STUB", md5Hex(fBytes, true));
                    if (!qishuiApplySignature(fUrl, fh, fBytes, true, false)) return OUTCOME_PRE_SEND_FAILED;
                    if (!cookieHeader.isEmpty()) fh.put("Cookie", cookieHeader);
                    HttpResult fRes = httpPost("qishui", fUrl, fh, fBytes, 20000);
                    if (fRes.error != null || fRes.status < 200 || fRes.status >= 300 || !qishuiResponseBodyOK(fRes.data)) {
                        return OUTCOME_PRE_SEND_FAILED;
                    }
                }
            }
            return OUTCOME_ACCEPTED;
        } catch (Exception e) {
            return OUTCOME_DROP;
        }
    }

    private JSONArray qishuiEvents(JSONObject segment) throws Exception {
        long now = System.currentTimeMillis() / 1000L;
        String kind = segment.optString("kind");
        String trackId = segment.optString("qishuiTrackID");
        int duration = Math.max(0, segment.optInt("duration"));
        JSONArray list = new JSONArray();
        if ("start".equals(kind)) {
            list.put(qishuiEvent("audio_play", qishuiBaseParams(trackId), now));
            return list;
        }
        if ("progress".equals(kind)) {
            JSONObject p = qishuiBaseParams(trackId)
                    .put("type", "progressed")
                    .put("engine_version", "v4")
                    .put("enable_disk_cache", 1)
                    .put("enable_player_precreate", 1)
                    .put("session_id", qishuiSessionId)
                    .put("extra_data", String.valueOf(segment.optDouble("progress", 0)))
                    .put("duration", duration);
            list.put(qishuiEvent("player_metrics", p, now));
            return list;
        }
        int seconds = Math.max(0, segment.optInt("seconds"));
        int cumulativeSec = Math.max(segment.optInt("cumulativeSeconds", 0), seconds);
        boolean isFinal = segment.optBoolean("final");
        boolean completed = segment.optBoolean("completed");
        String status = completed ? "finished" : (isFinal ? "next" : "pause");
        long segmentMs = seconds * 1000L;
        long playedMs = cumulativeSec * 1000L;
        double pct = Math.min(Math.max(playedMs / Math.max(duration * 1000.0, 1.0), 0.0), 1.0);
        list.put(qishuiEvent("audio_over", qishuiBaseParams(trackId)
                .put("duration", playedMs).put("duration_pct", pct).put("audio_over_status", status), now));
        if (isFinal) {
            list.put(qishuiEvent("audio_finish", qishuiBaseParams(trackId)
                    .put("duration", playedMs).put("duration_pct", pct).put("audio_finish_status", status)
                    .put("foreground_dur", playedMs).put("background_dur", 0)
                    .put("is_lyrics_move", 0).put("is_progress_bar_move", 0), now));
            list.put(qishuiEvent("player_metrics", qishuiBaseParams(trackId)
                    .put("type", "finish").put("engine_version", "v4")
                    .put("enable_disk_cache", 1).put("enable_player_precreate", 1)
                    .put("session_id", qishuiSessionId).put("cost", playedMs)
                    .put("duration", duration).put("extra_data", ""), now));
        }
        if (seconds > 0) {
            long nowMs = System.currentTimeMillis();
            list.put(qishuiEvent("usage_statistics", new JSONObject()
                    .put("type", "tick")
                    .put("datetime", String.valueOf(nowMs))
                    .put("foreground_duration", segmentMs)
                    .put("background_duration", 0)
                    .put("duration", segmentMs), now));
        }
        return list;
    }

    private JSONObject qishuiBaseParams(String trackId) throws Exception {
        return new JSONObject()
                .put("group_type", "track").put("group_id", trackId)
                .put("media_type", "track").put("scene_name", "track_reco")
                .put("page", "track_reco").put("queue_type", "daily_mix")
                .put("is_red_collected", 0).put("media_start_play_mode", "loop")
                .put("play_action_type", "next").put("risk_result", 0)
                .put("is_preview", 0).put("track_quality", "highest")
                .put("user_selected_quality", "highest");
    }

    private JSONObject qishuiEvent(String name, JSONObject params, long ts) throws Exception {
        if (!params.has("report_count")) params.put("report_count", qishuiReportCount.incrementAndGet());
        if (!params.has("duration_from_launch")) params.put("duration_from_launch", qishuiLaunchDurationMs());
        return new JSONObject().put("event", name).put("params", params.toString()).put("time", ts);
    }

    // MARK: - 4. Kugou (get_grade_info baseline + delta)

    private int sendKugouSegment(JSONObject segment) {
        JSONObject creds = credentialsFor("kugou");
        if (creds == null) return OUTCOME_PRE_SEND_FAILED;
        String token = creds.optString("token", "");
        long userid = parseLongSafe(creds.optString("userid", ""), 0);
        if (token.isEmpty() || userid <= 0) return OUTCOME_PRE_SEND_FAILED;
        long diffSec = segment.optInt("seconds", 0);
        JSONObject query = kugouGradeRequest(creds, token, userid, false, 0, 0);
        JSONObject queryData = query != null ? query.optJSONObject("data") : null;
        if (queryData == null || !queryData.has("d_sec")) return OUTCOME_PRE_SEND_FAILED;
        long baseline = queryData.optLong("d_sec", -1);
        if (baseline < 0) return OUTCOME_PRE_SEND_FAILED;
        JSONObject report = kugouGradeRequest(creds, token, userid, true, baseline + diffSec, diffSec);
        if (report == null) return OUTCOME_PRE_SEND_FAILED;
        return (report.optInt("status") == 1 && report.optInt("error_code", -1) == 0) ? OUTCOME_ACCEPTED : OUTCOME_DROP;
    }

    private JSONObject kugouGradeRequest(JSONObject creds, String token, long userid,
                                         boolean report, long dSec, long diffSec) {
        try {
            String mid = creds.optString("mid", "");
            if (mid.isEmpty()) mid = persisted("kugouMid", () -> randomHex(16, false));
            String uuid = creds.optString("uuid", "");
            if (uuid.isEmpty()) uuid = "-";
            String dfid = creds.optString("dfid", "");
            if (dfid.isEmpty()) dfid = "-";
            long clienttime = System.currentTimeMillis() / 1000L;
            String key = md5Hex("3116LnT6xpN3khm36zse0QzvmgTZ3waWdRSA10597" + clienttime, false);
            JSONObject body = new JSONObject()
                    .put("mid", mid).put("type", 1).put("uuid", uuid).put("userid", userid)
                    .put("appid", "3116").put("clientver", "10597")
                    .put("clienttime", clienttime).put("key", key);
            String plain;
            if (report) {
                String md5 = md5Hex(dSec + "" + diffSec + "00", false);
                plain = "{\"token\":\"" + token + "\",\"md5\":\"" + md5 + "\"}";
                body.put("d_sec", dSec).put("diff_sec", diffSec).put("y_type", 0).put("m_type", 0);
            } else {
                plain = "{\"clienttime\":" + clienttime + ",\"userid\":" + userid + "}";
            }
            String p = kugouRSAEncryptHex(plain);
            if (p == null) return null;
            body.put("p", p);
            String url = "http://userinfo.user.kugou.com/v2/get_grade_info?dfid=" + URLEncoder.encode(dfid, "UTF-8");
            Map<String, String> headers = new HashMap<>();
            headers.put("Content-Type", "text/plain; charset=ISO-8859-1");
            headers.put("User-Agent", "Android15-1070-10597-201-0-get_user_grade_info-wifi");
            headers.put("KG-THash", randomHex(4, false));
            headers.put("KG-Rec", "1");
            headers.put("KG-RC", "1");
            HttpResult res = httpPost("kugou", url, headers, body.toString().getBytes(StandardCharsets.UTF_8), 15000);
            if (res.status != 200 || res.data == null) return null;
            return new JSONObject(new String(res.data, StandardCharsets.UTF_8));
        } catch (Exception e) {
            return null;
        }
    }

    // MARK: - Crypto & Compression Helpers

    private static byte[] ncblEncrypt(byte[] meta, byte[] body) throws Exception {
        byte[] modBytes = hexToBytes("FD90BD466FF9BC8A3FEC2FBCF263B90D5C564879FA5D7AAB89B31C1D5CB4139D");
        byte[] keyA = randomBytes(32);
        if ((keyA[0] & 0xFF) >= 0xA3) keyA[0] = (byte) 0xA2;
        byte[] keyB = bigModPowFixed(keyA, modBytes, 65537, 32);
        byte[] uuid = randomBytes(16);
        uuid[6] = (byte) ((uuid[6] & 0x0F) | 0x40);
        uuid[8] = (byte) ((uuid[8] & 0x3F) | 0x80);
        byte[] nonce = new byte[12];
        System.arraycopy(uuid, 0, nonce, 0, 12);
        int counter = readLE32(uuid, 12) >>> 2;
        int baseSeq = RNG.nextInt(65536);

        byte[] metaCipher = chaCha20(keyB, counter, nonce, meta);
        ByteArrayOutputStream metaBlock = new ByteArrayOutputStream();
        writeLE16(metaBlock, 0x4343);
        writeLE16(metaBlock, metaCipher.length);
        metaBlock.write(metaCipher);
        byte[] metaBlockBytes = metaBlock.toByteArray();
        int headerLen = 70 + metaBlockBytes.length;

        byte[] compressed = zstdRawFrame(body);
        ByteArrayOutputStream trailing = new ByteArrayOutputStream();
        int seq = baseSeq;
        int offset = 0;
        while (true) {
            int end = Math.min(offset + 0x8000, compressed.length);
            byte[] slice = new byte[end - offset];
            System.arraycopy(compressed, offset, slice, 0, slice.length);
            byte[] cipher = chaCha20(keyA, counter, nonce, slice);
            writeLE16(trailing, cipher.length);
            writeLE32(trailing, seq);
            trailing.write(cipher);
            seq++;
            if (compressed.length == 0 || end >= compressed.length) break;
            offset += 0x8000;
        }
        int frameCount = seq - baseSeq;
        byte[] trailingBytes = trailing.toByteArray();

        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write("NCBL".getBytes(StandardCharsets.US_ASCII));
        writeLE32(out, 3);
        writeLE16(out, headerLen);
        out.write(uuid);
        out.write(keyB);
        writeLE32(out, baseSeq);
        writeLE32(out, baseSeq + frameCount - 1);
        writeLE32(out, trailingBytes.length);
        out.write(metaBlockBytes);
        out.write(trailingBytes);
        return out.toByteArray();
    }

    private static String kugouRSAEncryptHex(String plain) {
        byte[] bytes = plain.getBytes(StandardCharsets.UTF_8);
        if (bytes.length > 128) return null;
        byte[] padded = new byte[128];
        System.arraycopy(bytes, 0, padded, 0, bytes.length);
        byte[] mod = hexToBytes(
            "C40A2D0DA76511F3BB1CC2BBD3AFBD8BEA83B4D6B05B6C13EB8920C53F1AF767" +
            "9B32BA0D0EDB843240EF1B836EFED3EE240734C14C1399FD6594D16AF22F5252" +
            "5D14D72E0155C6DCC8638D4F7BB94F3A0B1F4C29F991972F2A160A25EB0A9E72" +
            "4336BE7F69BBD319FFAB1C6DD8470B021DC434F3FABA89F4A2A01B33BDBDD08B");
        byte[] cipher = bigModPowFixed(padded, mod, 65537, 128);
        return toHex(cipher, true);
    }

    private static byte[] bigModPowFixed(byte[] baseBE, byte[] modBE, int exp, int outLen) {
        BigInteger r = new BigInteger(1, baseBE).modPow(BigInteger.valueOf(exp), new BigInteger(1, modBE));
        byte[] raw = r.toByteArray();
        byte[] out = new byte[outLen];
        if (raw.length >= outLen) {
            System.arraycopy(raw, raw.length - outLen, out, 0, outLen);
        } else {
            System.arraycopy(raw, 0, out, outLen - raw.length, raw.length);
        }
        return out;
    }

    private static byte[] chaCha20(byte[] key, int counter, byte[] nonce, byte[] data) {
        byte[] out = new byte[data.length];
        for (int offset = 0; offset < data.length; offset += 64) {
            int[] state = {
                0x61707865, 0x3320646E, 0x79622D32, 0x6B206574,
                readLE32(key, 0), readLE32(key, 4), readLE32(key, 8), readLE32(key, 12),
                readLE32(key, 16), readLE32(key, 20), readLE32(key, 24), readLE32(key, 28),
                counter + (offset >>> 6),
                readLE32(nonce, 0), readLE32(nonce, 4), readLE32(nonce, 8)
            };
            int[] w = state.clone();
            for (int r = 0; r < 10; r++) {
                qr(w,0,4,8,12); qr(w,1,5,9,13); qr(w,2,6,10,14); qr(w,3,7,11,15);
                qr(w,0,5,10,15); qr(w,1,6,11,12); qr(w,2,7,8,13); qr(w,3,4,9,14);
            }
            int end = Math.min(offset + 64, data.length);
            for (int i = offset; i < end; i++) {
                int j = i - offset;
                int word = w[j / 4] + state[j / 4];
                out[i] = (byte) (data[i] ^ ((word >>> ((j % 4) * 8)) & 0xFF));
            }
        }
        return out;
    }

    private static void qr(int[] s, int a, int b, int c, int d) {
        s[a] += s[b]; s[d] ^= s[a]; s[d] = Integer.rotateLeft(s[d], 16);
        s[c] += s[d]; s[b] ^= s[c]; s[b] = Integer.rotateLeft(s[b], 12);
        s[a] += s[b]; s[d] ^= s[a]; s[d] = Integer.rotateLeft(s[d], 8);
        s[c] += s[d]; s[b] ^= s[c]; s[b] = Integer.rotateLeft(s[b], 7);
    }

    private static byte[] zstdRawFrame(byte[] data) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(new byte[]{0x28, (byte) 0xB5, 0x2F, (byte) 0xFD, (byte) 0xA0});
        writeLE32(out, data.length);
        if (data.length == 0) {
            writeZstdBlockHeader(out, true, 0);
            return out.toByteArray();
        }
        for (int off = 0; off < data.length; off += 131072) {
            int end = Math.min(off + 131072, data.length);
            writeZstdBlockHeader(out, end == data.length, end - off);
            out.write(data, off, end - off);
        }
        return out.toByteArray();
    }

    private static void writeZstdBlockHeader(OutputStream out, boolean last, int size) throws Exception {
        int h = (last ? 1 : 0) | (size << 3);
        out.write(h & 0xFF); out.write((h >>> 8) & 0xFF); out.write((h >>> 16) & 0xFF);
    }

    private static byte[] gzipStored(byte[] data) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(new byte[]{0x1f, (byte) 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0x03});
        int off = 0;
        do {
            int chunk = Math.min(data.length - off, 65535);
            boolean last = off + chunk >= data.length;
            out.write(last ? 0x01 : 0x00);
            writeLE16(out, chunk);
            writeLE16(out, (~chunk) & 0xFFFF);
            if (chunk > 0) out.write(data, off, chunk);
            off += chunk;
        } while (off < data.length);
        CRC32 crc = new CRC32();
        crc.update(data);
        writeLE32(out, (int) crc.getValue());
        writeLE32(out, data.length);
        return out.toByteArray();
    }

    private static Integer parseQQReportCode(byte[] data) {
        if (data == null || data.length == 0) return null;
        int start = 0;
        while (start < data.length && data[start] == 0) start++;
        byte[] stripped = start > 0 && start < data.length
                ? java.util.Arrays.copyOfRange(data, start, data.length) : data;
        Integer c = tryJsonCode(data);
        if (c != null) return c;
        if (start > 0 && (c = tryJsonCode(stripped)) != null) return c;
        for (int i = 0; i < stripped.length; i++) {
            if (stripped[i] == '{') {
                c = tryJsonCode(java.util.Arrays.copyOfRange(stripped, i, stripped.length));
                if (c != null) return c;
                break;
            }
        }
        c = tryJsonCode(rawInflate(stripped));
        if (c != null) return c;
        if (stripped.length > 2) return tryJsonCode(rawInflate(java.util.Arrays.copyOfRange(stripped, 2, stripped.length)));
        return null;
    }

    private static Integer tryJsonCode(byte[] bytes) {
        if (bytes == null || bytes.length == 0) return null;
        try {
            JSONObject obj = new JSONObject(new String(bytes, StandardCharsets.UTF_8));
            return obj.has("code") ? obj.getInt("code") : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] rawInflate(byte[] input) {
        Inflater inf = new Inflater(true);
        try {
            inf.setInput(input);
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[4096];
            while (!inf.finished()) {
                int n = inf.inflate(buf);
                if (n <= 0) break;
                out.write(buf, 0, n);
            }
            return out.size() > 0 ? out.toByteArray() : null;
        } catch (Exception e) {
            return null;
        } finally {
            inf.end();
        }
    }

    // Parse PKCS#1 RSAPublicKey ASN.1 DER (SEQUENCE { INTEGER n, INTEGER e }).
    private static PublicKey parsePKCS1RSAPublicKey(byte[] der) throws Exception {
        int[] idx = {0};
        if (der[idx[0]++] != 0x30) throw new IllegalArgumentException("Not ASN.1 SEQUENCE");
        readASN1Len(der, idx);
        BigInteger n = readASN1Int(der, idx);
        BigInteger e = readASN1Int(der, idx);
        return KeyFactory.getInstance("RSA").generatePublic(new RSAPublicKeySpec(n, e));
    }

    private static int readASN1Len(byte[] der, int[] idx) {
        int b = der[idx[0]++] & 0xFF;
        if ((b & 0x80) == 0) return b;
        int count = b & 0x7F, len = 0;
        for (int i = 0; i < count; i++) len = (len << 8) | (der[idx[0]++] & 0xFF);
        return len;
    }

    private static BigInteger readASN1Int(byte[] der, int[] idx) {
        if (der[idx[0]++] != 0x02) throw new IllegalArgumentException("Not ASN.1 INTEGER");
        int len = readASN1Len(der, idx);
        byte[] bytes = java.util.Arrays.copyOfRange(der, idx[0], idx[0] + len);
        idx[0] += len;
        return new BigInteger(1, bytes);
    }

    // MARK: - HTTP & Utility Helpers

    private static final class HttpResult {
        final int status;
        final byte[] data;
        final Exception error;
        HttpResult(int status, byte[] data, Exception error) {
            this.status = status; this.data = data; this.error = error;
        }
    }

    private HttpResult httpPost(String platform, String url, Map<String, String> headers, byte[] body, int timeoutMs) {
        if (!isEnabled(platform)) return new HttpResult(0, null, new IOException("Reporting disabled"));
        HttpURLConnection con = null;
        try {
            con = (HttpURLConnection) new URL(url).openConnection();
            con.setRequestMethod("POST");
            con.setConnectTimeout(timeoutMs);
            con.setReadTimeout(timeoutMs);
            con.setDoOutput(true);
            for (Map.Entry<String, String> e : headers.entrySet()) con.setRequestProperty(e.getKey(), e.getValue());
            try (OutputStream out = con.getOutputStream()) { out.write(body); }
            int status = con.getResponseCode();
            InputStream in = status >= 400 ? con.getErrorStream() : con.getInputStream();
            return new HttpResult(status, in != null ? readAll(in) : new byte[0], null);
        } catch (Exception e) {
            return new HttpResult(0, null, e);
        } finally {
            if (con != null) con.disconnect();
        }
    }

    private HttpResult httpGet(String platform, String url, Map<String, String> headers, int timeoutMs) {
        if (!isEnabled(platform)) return new HttpResult(0, null, new IOException("Reporting disabled"));
        HttpURLConnection con = null;
        try {
            con = (HttpURLConnection) new URL(url).openConnection();
            con.setRequestMethod("GET");
            con.setConnectTimeout(timeoutMs);
            con.setReadTimeout(timeoutMs);
            for (Map.Entry<String, String> e : headers.entrySet()) con.setRequestProperty(e.getKey(), e.getValue());
            int status = con.getResponseCode();
            InputStream in = status >= 400 ? con.getErrorStream() : con.getInputStream();
            return new HttpResult(status, in != null ? readAll(in) : new byte[0], null);
        } catch (Exception e) {
            return new HttpResult(0, null, e);
        } finally {
            if (con != null) con.disconnect();
        }
    }

    private static boolean isConnectFailure(Exception e) {
        return e instanceof UnknownHostException || e instanceof ConnectException
                || e instanceof SSLException || e instanceof SocketTimeoutException;
    }

    private static byte[] readAll(InputStream in) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[4096];
        int n;
        while ((n = in.read(buf)) >= 0) out.write(buf, 0, n);
        return out.toByteArray();
    }

    private String dailyDateKey() {
        SimpleDateFormat fmt = new SimpleDateFormat("yyyy-M-d", Locale.US);
        fmt.setTimeZone(TimeZone.getTimeZone("Asia/Shanghai"));
        return fmt.format(new Date());
    }

    private int dailyReportedSeconds(String platform) {
        if (!dailyDateKey().equals(statePrefs.getString("dailyDate." + platform, ""))) return 0;
        return statePrefs.getInt("dailySec." + platform, 0);
    }

    private void addDailyReportedSeconds(String platform, int seconds) {
        if (seconds <= 0) return;
        int cur = dailyReportedSeconds(platform);
        statePrefs.edit().putString("dailyDate." + platform, dailyDateKey())
                .putInt("dailySec." + platform, cur + seconds)
                .putLong("lastReportedAt." + platform, System.currentTimeMillis()).apply();
    }

    static JSONObject reportedSummaries(Context ctx) {
        JSONObject out = new JSONObject();
        SharedPreferences sp = ctx.getApplicationContext().getSharedPreferences("duration_reporter", Context.MODE_PRIVATE);
        SimpleDateFormat dayFmt = new SimpleDateFormat("yyyy-M-d", Locale.US);
        dayFmt.setTimeZone(TimeZone.getTimeZone("Asia/Shanghai"));
        String today = dayFmt.format(new Date());
        SimpleDateFormat clockFmt = new SimpleDateFormat("HH:mm", Locale.US);
        SimpleDateFormat dateFmt = new SimpleDateFormat("MM/dd HH:mm", Locale.US);
        String[] platforms = {"netease", "qq", "qishui", "kugou"};
        File qDir = new File(ctx.getApplicationContext().getFilesDir(), "duration-reporter");
        for (String p : platforms) {
            int sec = today.equals(sp.getString("dailyDate." + p, "")) ? sp.getInt("dailySec." + p, 0) : 0;
            long lastMs = sp.getLong("lastReportedAt." + p, 0L);
            int pendingSec = 0;
            try {
                File f = new File(qDir, "pending-" + p + ".json");
                if (f.exists()) {
                    try (FileInputStream fis = new FileInputStream(f)) {
                        ByteArrayOutputStream bos = new ByteArrayOutputStream();
                        byte[] buf = new byte[4096]; int n;
                        while ((n = fis.read(buf)) > 0) bos.write(buf, 0, n);
                        JSONArray arr = new JSONArray(bos.toString("UTF-8"));
                        for (int i = 0; i < arr.length(); i++) {
                            JSONObject seg = arr.optJSONObject(i);
                            if (seg != null && "duration".equals(seg.optString("kind")) && seg.optInt("seconds", 0) > 0) {
                                pendingSec += seg.optInt("seconds", 0);
                            }
                        }
                    }
                }
            } catch (Exception ignored) {}
            String text;
            if (pendingSec > 0) {
                int ph = pendingSec / 3600, pm = (pendingSec % 3600) / 60, ps = pendingSec % 60;
                String pd = ph > 0 ? (pm > 0 ? ph + "小时" + pm + "分" : ph + "小时")
                        : (pm > 0 ? (ps > 0 ? pm + "分" + ps + "秒" : pm + "分") : ps + "秒");
                if (sec > 0) {
                    int h = sec / 3600, m = (sec % 3600) / 60, s = sec % 60;
                    String dur = h > 0 ? (m > 0 ? h + "小时" + m + "分" : h + "小时")
                            : (m > 0 ? (s > 0 ? m + "分" + s + "秒" : m + "分") : s + "秒");
                    text = dur + " · 待补报 " + pd;
                } else {
                    text = "待补报 " + pd;
                }
            } else if (sec > 0) {
                int h = sec / 3600, m = (sec % 3600) / 60, s = sec % 60;
                String dur = h > 0 ? (m > 0 ? h + "小时" + m + "分" : h + "小时")
                        : (m > 0 ? (s > 0 ? m + "分" + s + "秒" : m + "分") : s + "秒");
                text = lastMs > 0 ? (dur + " · " + clockFmt.format(new Date(lastMs))) : dur;
            } else if (lastMs > 0) {
                Date d = new Date(lastMs);
                text = today.equals(dayFmt.format(d)) ? clockFmt.format(d) : dateFmt.format(d);
            } else {
                text = "未上报";
            }
            try { out.put(p, text); } catch (Exception ignored) {}
        }
        return out;
    }

    private interface Supplier { String get(); }

    private String persisted(String key, Supplier gen) {
        String existing = statePrefs.getString(key, "");
        if (!existing.isEmpty()) return existing;
        String val = gen.get();
        statePrefs.edit().putString(key, val).apply();
        return val;
    }

    private static byte[] randomBytes(int n) {
        byte[] b = new byte[n];
        RNG.nextBytes(b);
        return b;
    }

    private static String randomHex(int byteCount, boolean upper) {
        return toHex(randomBytes(byteCount), upper);
    }

    private static String toHex(byte[] bytes, boolean upper) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        String fmt = upper ? "%02X" : "%02x";
        for (byte b : bytes) sb.append(String.format(Locale.US, fmt, b & 0xFF));
        return sb.toString();
    }

    private static byte[] hexToBytes(String hex) {
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) {
            out[i] = (byte) Integer.parseInt(hex.substring(i * 2, i * 2 + 2), 16);
        }
        return out;
    }

    private static String md5Hex(String s, boolean upper) throws Exception {
        return md5Hex(s.getBytes(StandardCharsets.UTF_8), upper);
    }

    private static String md5Hex(byte[] data, boolean upper) throws Exception {
        MessageDigest md = MessageDigest.getInstance("MD5");
        return toHex(md.digest(data), upper);
    }

    private static int readLE32(byte[] b, int off) {
        return (b[off] & 0xFF) | ((b[off + 1] & 0xFF) << 8)
                | ((b[off + 2] & 0xFF) << 16) | ((b[off + 3] & 0xFF) << 24);
    }

    private static void writeLE16(OutputStream out, int v) throws Exception {
        out.write(v & 0xFF); out.write((v >>> 8) & 0xFF);
    }

    private static void writeLE32(OutputStream out, int v) throws Exception {
        out.write(v & 0xFF); out.write((v >>> 8) & 0xFF);
        out.write((v >>> 16) & 0xFF); out.write((v >>> 24) & 0xFF);
    }

    private static String xmlEscape(String s) {
        if (s == null) return "";
        return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
                .replace("\"", "&quot;").replace("'", "&apos;");
    }

    private static String firstNonEmpty(String... values) {
        for (String v : values) if (v != null && !v.isEmpty()) return v;
        return "";
    }

    private static String firstMapVal(Map<String, String> map, String... keys) {
        for (String k : keys) if (map.containsKey(k)) return map.get(k);
        return null;
    }

    private static int parseIntSafe(String s, int def) {
        if (s == null || s.isEmpty()) return def;
        try { return Integer.parseInt(s); } catch (Exception e) { return def; }
    }

    private static long parseLongSafe(String s, long def) {
        if (s == null || s.isEmpty()) return def;
        try { return Long.parseLong(s); } catch (Exception e) { return def; }
    }
}

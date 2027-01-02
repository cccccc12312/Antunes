package com.antunes.app;

import android.app.*;
import android.content.*;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.drawable.Icon;
import android.media.*;
import android.media.audiofx.Equalizer;
import android.media.session.*;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.Uri;
import android.net.wifi.WifiManager;
import android.os.*;
import android.util.LruCache;
import androidx.media3.common.C;
import androidx.media3.common.MediaItem;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.database.StandaloneDatabaseProvider;
import androidx.media3.datasource.DataSource;
import androidx.media3.datasource.DataSpec;
import androidx.media3.datasource.DefaultDataSource;
import androidx.media3.datasource.DefaultHttpDataSource;
import androidx.media3.datasource.cache.CacheDataSource;
import androidx.media3.datasource.cache.CacheWriter;
import androidx.media3.datasource.cache.ContentMetadata;
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor;
import androidx.media3.datasource.cache.SimpleCache;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.SeekParameters;
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory;
import androidx.media3.exoplayer.source.MediaSource;
import org.json.*;
import java.io.*;
import java.security.SecureRandom;
import java.util.HashMap;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.*;

public class PlaybackService extends Service {
    static volatile Engine current;
    static volatile PlaybackService instance;
    static final String EVENT = "com.antunes.app.PLAYBACK";
    static String stateName(int slot) { return slot == 1 ? "player.secondary" : "player"; }

    private Engine first, second;
    volatile Engine selected;
    volatile boolean started, destroyed;
    boolean dual, waitingForPair;
    int mainSlot;
    private final Handler ui = new Handler(Looper.getMainLooper());

    final class SessionBinder extends Binder {
        Engine service() { return selected; }
    }
    @Override public IBinder onBind(Intent i) { return selected.session == null ? null : new SessionBinder(); }

    @Override public void onCreate() {
        super.onCreate();
        instance = this;
        SharedPreferences prefs = getSharedPreferences("dualPlayback", MODE_PRIVATE);
        dual = prefs.getBoolean("enabled",false);
        mainSlot = prefs.getInt("main",0);
        first = new Engine(this,0);
        selected = first;
        if (dual || mainSlot == 1) {
            first.restore();
            second = new Engine(this,1);
            second.restore();
            select(dual ? prefs.getInt("focus",mainSlot) : mainSlot);
        }
    }

    Engine deck(int slot) { return slot == 1 ? second : first; }
    void each(java.util.function.Consumer<Engine> body) {
        body.accept(first);
        if (second != null) body.accept(second);
    }
    Engine other() { return selected == first ? second : first; }
    boolean anyPlaying() { return first.isPlaying() || (second != null && second.isPlaying()); }

    void select(int slot) {
        Engine next = slot == 1 ? second : first;
        if (next == null || selected == next) return;
        CarBrowserService browser = selected.carBrowser;
        selected.carBrowser = null;
        if (browser != null) {
            selected.session.setQueue(null);
            selected.carQueue = null;
            next.carQueue = null;
            next.carRevision = selected.carRevision;
        }
        selected = next;
        getSharedPreferences("dualPlayback",MODE_PRIVATE).edit().putInt("focus",next.slot).apply();
        selected.carBrowser = browser;
        if (started) current = selected;
        if (browser != null) browser.changeDeck(selected);
        selected.lastMetadataKey = "";
        selected.bindCommands();
        selected.updateSession();
    }

    void configure(boolean enabled, int main, int focus) {
        mainSlot = main;
        if (!started && enabled) first.restore();
        if ((enabled || main == 1) && second == null) {
            second = new Engine(this,1);
            second.restore();
            if (started) second.handler.post(second.tick);
        }
        select(enabled ? focus : main);
        if (!enabled && dual) {
            other().pause();
            other().resumeAfterFocus = false;
            releasePair();
        }
        dual = enabled;
        selected.showNotification();
        selected.changed();
    }

    private boolean pairReady(Engine deck) {
        return deck.pausedByUser || (!deck.loading && (deck.player == null || deck.prepared));
    }

    private long deadline;
    private final Runnable waitForDecoders = new Runnable() {
        @Override public void run() {
            if (!waitingForPair) return;
            if ((pairReady(first) && pairReady(second)) || SystemClock.uptimeMillis() >= deadline) releasePair();
            else ui.postDelayed(this,20);
        }
    };

    private void releasePair() {
        if (!waitingForPair) return;
        waitingForPair = false;
        ui.removeCallbacks(waitForDecoders);
        boolean granted = first.acquirePlaybackFocus();
        for (Engine deck : new Engine[]{first,second}) {
            if (deck.pausedByUser || deck.player == null) continue;
            if (granted) deck.player.play();
            else { deck.error = "其他应用正在使用音频"; deck.changed(); }
        }
    }

    void pauseAll() {
        first.resumeAfterFocus = false;
        if (second != null) second.resumeAfterFocus = false;
        waitingForPair = false;
        ui.removeCallbacks(waitForDecoders);
        first.pause();
        if (second != null) second.pause();
    }

    private void together() {
        if (!dual) return;
        if (first.queue.length() == 0 || second.queue.length() == 0) {
            Engine only = first.queue.length() == 0 ? second : first;
            if (only.queue.length() == 0) return;
            if (only.wantsPlay()) only.pause(); else only.resume();
        } else if (waitingForPair || (first.wantsPlay() && second.wantsPlay())) {
            pauseAll();
        } else if (!first.wantsPlay() && !second.wantsPlay()) {
            waitingForPair = true;
            deadline = SystemClock.uptimeMillis()+10000;
            first.preparePair();
            second.preparePair();
            waitForDecoders.run();
        } else {
            if (!first.wantsPlay()) first.resume();
            if (!second.wantsPlay()) second.resume();
        }
        selected.changed();
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        if (!started) {
            if (dual || mainSlot == 1) {
                first.restore();
                if (second != null) second.restore();
            }
            started = true;
            first.handler.post(first.tick);
            if (second != null) second.handler.post(second.tick);
        }
        Engine target = selected;
        if (intent != null && intent.hasExtra("deck")) {
            int slot = intent.getIntExtra("deck",mainSlot);
            if (dual && deck(slot) != null) target = deck(slot);
            else if (slot != mainSlot) { selected.showNotification(); return START_NOT_STICKY; }
        }
        current = selected;
        selected.showNotification();
        String action = intent == null ? "" : intent.getStringExtra("action");
        if ("both".equals(action)) { together(); return START_NOT_STICKY; }
        if (dual && "toggle".equals(action) && target.wantsPlay()) { target.pause(); return START_NOT_STICKY; }
        return target.handle(intent);
    }

    void clearAccount() {
        if (Looper.myLooper()!=Looper.getMainLooper()) { ui.post(this::clearAccount); return; }
        waitingForPair = false;
        first.resetDeck();
        if (second != null) second.resetDeck();
        else getSharedPreferences(stateName(1),MODE_PRIVATE).edit().remove("queue").remove("index").remove("position").apply();
        if (selected.carBrowser != null) selected.carBrowser.accountChanged();
        selected.updateSession();
        stopForeground(STOP_FOREGROUND_REMOVE);
        current = null;
        started = false;
        stopSelf();
    }

    @Override public void onDestroy() {
        destroyed = true;
        LyriconBridge.destroyIfInitialized();
        ui.removeCallbacksAndMessages(null);
        if (second != null) second.dispose();
        first.dispose();
        if (current == selected) current = null;
        if (instance == this) instance = null;
        super.onDestroy();
    }

    static final class Engine extends ContextWrapper {
    final PlaybackService host;
    final int slot;
    float level;
    boolean pausedByUser = true;
    Engine(PlaybackService service, int slot) {
        super(service);
        host = service;
        this.slot = slot;
        level = getSharedPreferences(stateName(slot), MODE_PRIVATE).getFloat("deckVolume",1f);
        initialize();
    }
    float gain() { return DlnaCastService.get().isCasting() ? 0f : (ducked ? .2f : 1f) * level; }
    void refreshDlnaMute() { applyVolume(); }
    void pushCurrentToDlna() {
        ActivePlaybackStream s = activeStream;
        if (s == null || !DlnaCastService.get().isCasting()) return;
        JSONObject track = queue.optJSONObject(index);
        String title = track == null ? "" : track.optString("name", "");
        String album = "";
        String artUrl = "";
        String artist = "";
        if (track != null) {
            JSONObject al = track.optJSONObject("album");
            if (al != null) {
                album = al.optString("name", "");
                artUrl = al.optString("picUrl", "");
            }
            JSONArray ars = track.optJSONArray("artists");
            if (ars != null) {
                StringBuilder sb = new StringBuilder();
                for (int i = 0; i < ars.length(); i++) {
                    JSONObject a = ars.optJSONObject(i);
                    if (a == null) continue;
                    String n = a.optString("name", "");
                    if (!n.isEmpty()) {
                        if (sb.length() > 0) sb.append(" / ");
                        sb.append(n);
                    }
                }
                artist = sb.toString();
            }
        }
        long pos = player != null ? Math.max(0, player.getCurrentPosition()) : Math.max(0, lastPositionMs);
        boolean autoPlay = !pausedByUser;
        DlnaCastService.get().onStreamChanged(s.url, s.local, s.mime, title, artist, album, artUrl, s.trackId, autoPlay, pos);
    }
    void setLevel(float value) {
        level = Math.min(1f,Math.max(0f,value));
        getSharedPreferences(stateName(slot),MODE_PRIVATE).edit().putFloat("deckVolume",level).apply();
        applyVolume();
    }
    void restore() {
        if (queue.length() != 0) return;
        SharedPreferences prefs = getSharedPreferences(stateName(slot), MODE_PRIVATE);
        try { queue = new JSONArray(prefs.getString("queue","[]")); } catch (JSONException ignored) { return; }
        index = Math.max(0,Math.min(queue.length()-1,prefs.getInt("index",0)));
        mode = prefs.getString("mode","list");
        repeatPassesLeft = prefs.getInt("repeatPassesLeft",0);
        lastPositionMs = prefs.getInt("position",0);
        JSONObject song = queue.optJSONObject(index);
        lastDurationMs = song == null ? 0 : song.optLong("duration");
        String seed = prefs.getString("styleSeed","");
        if (song != null && !seed.isEmpty()) try {
            radio = new RadioStation("netease","similarStyle",-1,api.sessionEpoch(),new JSONObject(seed));
            song.remove("preferActiveOfficial");
        } catch (JSONException ignored) { radio = null; }
    }
    boolean wantsPlay() {
        return isPlaying() || (!pausedByUser && (loading || host.waitingForPair || (player != null && player.getPlayWhenReady())));
    }
    void preparePair() {
        pausedByUser = false;
        if (radio != null) radioPaused = false;
        if (player == null && !loading) load(lastPositionMs,false);
    }
    private static final SecureRandom RANDOM = new SecureRandom();
    private static final long AUDIO_CACHE_MAX_BYTES = 512L * 1024 * 1024;
    /** 自定义音源播放过的缓存索引：同一首歌 + 同一选中档位，下次直接复用本机缓存，先出声再说。 */
    private static final String CUSTOM_CACHE_INDEX = "custom_cache_index.json";
    private static SimpleCache mediaCache;

    ExoPlayer player;
    MediaSession session;
    private PendingIntent openPlayer;
    Equalizer equalizer;
    AudioManager audio;
    AudioFocusRequest focus;
    /** 被系统「压低音量」时为 true；任何一次恢复都要重置，避免音量卡在 0.2。 */
    private volatile boolean ducked;
    private boolean allowConcurrentPlayback;
    PowerManager.WakeLock transitionWakeLock;
    WifiManager.WifiLock transitionWifiLock;
    final ExecutorService prefetchWorker = Executors.newSingleThreadExecutor();
    volatile long prefetchGeneration = 0;
    volatile Future<?> prefetchFuture;
    volatile JSONArray queue = new JSONArray();
    /** 上一次成功送进播放器的地址，冷启动续播时优先用它（网络差也能立刻出声）。 */
    volatile String lastPlayedUrl = "";
    String lastPlayedMime = "";
    String lastPlayedQuality = "";
    volatile String lastPlayedCacheKey = "";
    long lastPlayedTrackId = 0;
    volatile int index = 0;
    volatile String mode = "list", error = "";
    // 包含当前遍。0 为普通无限单曲循环；有限循环只属于这首歌。
    volatile int repeatPassesLeft;

    // 播放、预加载和封面共用一份顺序，原队列下标保持不变，关闭随机即可恢复。
    private JSONArray shuffleSource;
    private JSONArray shuffleOrder = new JSONArray();

    private synchronized JSONArray playbackOrder() {
        JSONArray source = queue;
        int size = source.length();
        if (radio != null || !"shuffle".equals(mode) || size < 2) {
            shuffleSource = null;
            if (shuffleOrder.length() > 0) shuffleOrder = new JSONArray();
        } else if (source != shuffleSource || size != shuffleOrder.length()) {
            int first = Math.max(0, Math.min(index, size - 1));
            java.util.ArrayList<Integer> rest = new java.util.ArrayList<>(size - 1);
            for (int i = 0; i < size; i++) if (i != first) rest.add(i);
            java.util.Collections.shuffle(rest, RANDOM);
            JSONArray order = new JSONArray().put(first);
            for (int i : rest) order.put(i);
            shuffleOrder = order;
            shuffleSource = source;
        }
        return shuffleOrder;
    }

    private int queueStep(int from, int delta) {
        JSONArray order = playbackOrder();
        int n = order.length();
        for (int i = 0; i < n; i++) {
            if (order.optInt(i) == from) return order.optInt((i + delta + n) % n);
        }
        int count = Math.max(1, queue.length());
        return (from + delta + count) % count;
    }

    void setQueueMode(String selected, long passes) {
        cancelMix();
        mode = selected;
        playbackOrder();
        repeatPassesLeft = "single".equals(mode) ? (int)Math.max(0, Math.min(Integer.MAX_VALUE, passes)) : 0;
        retryMix = 0;
    }

    private boolean repeatsCurrentPass() {
        return "single".equals(mode) && repeatPassesLeft != 1;
    }

    private void finishCountedRepeat() {
        if (repeatPassesLeft > 0) {
            repeatPassesLeft = 0;
            mode = "list";
        }
    }
    volatile boolean prepared = false, loading = false, lastPlaying = false;
    volatile long lastPositionMs = 0, lastDurationMs = 0, lastSnapshotAtMs = 0;
    boolean resumeAfterFocus = false;
    long generation = 0;
    volatile long sleepAt = 0;
    final Handler handler = new Handler(Looper.getMainLooper());
    long lastPersistAt = 0;
    final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final ExecutorService radioWorker = Executors.newSingleThreadExecutor();
    private final ExecutorService artworkWorker = Executors.newSingleThreadExecutor();
    private final LruCache<String, Bitmap> artworkCache = new LruCache<>(8);
    private volatile String artworkUrl = "";
    private volatile Bitmap artworkBitmap = null;
    private String artworkRequestedUrl = "";
    private volatile RadioStation radio;
    private boolean radioWaiting;
    private boolean radioPaused;
    private boolean radioAdvanceOnResume;
    private int radioFailures;

    private static final class RadioStation {
        final String platform, sceneMode;
        final int sceneId;
        final long accountEpoch;
        final SimilarStyleRadio style;
        final RadioBuffer<JSONObject> buffer = new RadioBuffer<>(track -> track.optLong("id", 0));
        final List<JSONObject> history = new ArrayList<>();
        long startedAt = System.currentTimeMillis() / 1000L;
        int requests;
        String cursor = "";
        JSONArray played = new JSONArray();

        RadioStation(String platform, String sceneMode, int sceneId, long accountEpoch, JSONObject seed) {
            this.style = seed == null ? null : new SimilarStyleRadio(seed);
            this.platform = platform;
            this.sceneMode = sceneMode;
            this.sceneId = sceneId;
            this.accountEpoch = accountEpoch;
        }

        void restartFeed() {
            startedAt = Math.max(startedAt + 1, System.currentTimeMillis() / 1000L);
            requests = 0;
            cursor = "";
        }
    }

    MusicApi api;
    QQMusicAuth qqAuth;
    ExtraPlatformAuth extraAuth;
    CustomSourceManager customSources;
    DurationReporter durationReporter;
    private long durationRejectTrackId = Long.MIN_VALUE;
    final BroadcastReceiver noisy = new BroadcastReceiver() { public void onReceive(Context c, Intent i) { host.pauseAll(); } };

    static synchronized SimpleCache sharedCache(Context context) {
        if (mediaCache == null) {
            File dir = new File(context.getApplicationContext().getCacheDir(), "exo_audio");
            if (!dir.isDirectory()) dir.mkdirs();
            mediaCache = new SimpleCache(
                dir,
                new LeastRecentlyUsedCacheEvictor(AUDIO_CACHE_MAX_BYTES),
                new StandaloneDatabaseProvider(context.getApplicationContext())
            );
        }
        return mediaCache;
    }

    /** 若在线播放缓存已完整持有该曲，直接导出到下载临时文件，免重复网络下载。 */
    static boolean exportFromCacheIfComplete(Context context, String cacheKey, File destFile) {
        if (cacheKey == null || cacheKey.isEmpty()) return false;
        try {
            SimpleCache cache = sharedCache(context);
            long length = ContentMetadata.getContentLength(cache.getContentMetadata(cacheKey));
            if (length <= 1024 || !cache.isCached(cacheKey, 0, length)) return false;
            CacheDataSource cds = new CacheDataSource(cache, null);
            DataSpec spec = new DataSpec.Builder()
                .setUri(Uri.parse("cache://" + cacheKey))
                .setKey(cacheKey)
                .setPosition(0)
                .setLength(length)
                .build();
            long total = 0;
            cds.open(spec);
            try (FileOutputStream out = new FileOutputStream(destFile)) {
                byte[] buf = new byte[64 * 1024];
                int n;
                while ((n = cds.read(buf, 0, buf.length)) != C.RESULT_END_OF_INPUT) {
                    if (n > 0) {
                        out.write(buf, 0, n);
                        total += n;
                    }
                }
                out.getFD().sync();
            } finally {
                try { cds.close(); } catch (Exception ignored) {}
            }
            return total == length;
        } catch (Exception ignored) {
            return false;
        }
    }

    /** 歌曲已进入「我的下载」后清除对应在线缓存（SimpleCache），确保不占双份空间。 */
    static void evictTrackCache(Context context, String prefix) {
        try {
            SimpleCache cache = sharedCache(context);
            String keyPrefix = prefix + "_";
            for (String key : new java.util.ArrayList<>(cache.getKeys())) {
                if (key != null && (key.equals(prefix) || key.startsWith(keyPrefix))) {
                    cache.removeResource(key);
                }
            }
        } catch (Exception ignored) {}
    }

    /** 启动时后台一次性清理旧版本遗留的 files/flac 整曲缓存目录。 */
    private void cleanupLegacyFlacDir() {
        worker.execute(() -> {
            try {
                File legacyDir = new File(getFilesDir(), "flac");
                File[] files = legacyDir.listFiles();
                if (files != null) {
                    for (File f : files) f.delete();
                }
                legacyDir.delete();
            } catch (Exception ignored) {}
        });
    }

    /** 检查本地 `.audio` 文件头（自动跳过可能内嵌封面的 ID3v2 标签），精准识别 FLAC 格式。 */
    static boolean isFlacFile(File file) {
        if (file == null || !file.isFile()) return false;
        try (RandomAccessFile raf = new RandomAccessFile(file, "r")) {
            if (raf.length() < 4) return false;
            byte[] head = new byte[10];
            int n = raf.read(head);
            if (n >= 4 && head[0] == 0x66 && head[1] == 0x4C && head[2] == 0x61 && head[3] == 0x43) {
                return true;
            }
            if (n == 10 && head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
                long id3Len = ((long)(head[6] & 0x7F) << 21)
                    | ((long)(head[7] & 0x7F) << 14)
                    | ((long)(head[8] & 0x7F) << 7)
                    | (long)(head[9] & 0x7F);
                long offset = 10L + id3Len;
                if (offset + 4 <= raf.length()) {
                    raf.seek(offset);
                    byte[] magic = new byte[4];
                    if (raf.read(magic) == 4) {
                        return magic[0] == 0x66 && magic[1] == 0x4C && magic[2] == 0x61 && magic[3] == 0x43;
                    }
                }
            }
        } catch (Exception ignored) {}
        return false;
    }

    private void initialize() {
        try { api = MusicApi.shared(this); qqAuth = QQMusicAuth.shared(this); extraAuth = ExtraPlatformAuth.shared(this); customSources = CustomSourceManager.shared(this); } catch (Exception e) { host.stopSelf(); return; }
        durationReporter = new DurationReporter(this, api, qqAuth, extraAuth);
        durationReporter.flushAllPending();
        audio = (AudioManager)getSystemService(AUDIO_SERVICE);
        PowerManager pm = (PowerManager)getSystemService(POWER_SERVICE);
        if (pm != null) {
            transitionWakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Antunes:TrackTransition");
            transitionWakeLock.setReferenceCounted(false);
        }
        WifiManager wm = (WifiManager)getApplicationContext().getSystemService(WIFI_SERVICE);
        if (wm != null) {
            int wifiMode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                    ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                    : WifiManager.WIFI_MODE_FULL_HIGH_PERF;
            transitionWifiLock = wm.createWifiLock(wifiMode, "Antunes:TrackTransitionWifi");
            transitionWifiLock.setReferenceCounted(false);
        }
        allowConcurrentPlayback = getSharedPreferences("player", MODE_PRIVATE)
            .getBoolean("allowConcurrentPlayback", false);
        if (slot == 1) {
            focus = host.first.focus;
            session = host.first.session;
            openPlayer = host.first.openPlayer;
            return;
        }
        focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            .setOnAudioFocusChangeListener(change -> {
                focusChanged(change);
                if (host.second != null) host.second.focusChanged(change);
            }).build();
        session = new MediaSession(this, "Antunes");
        openPlayer = PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class),
            PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        session.setSessionActivity(openPlayer);
        bindCommands();
        ((NotificationManager)getSystemService(NOTIFICATION_SERVICE)).createNotificationChannel(new NotificationChannel("playback", I18n.tr("音乐播放", "Music Playback"), NotificationManager.IMPORTANCE_LOW));
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(noisy, new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(noisy, new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY));
        }
        cleanupLegacyFlacDir();
        // Start periodic work only when playback is requested, not on a car browse bind.
    }

    private void focusChanged(int change) {
                if (allowConcurrentPlayback) return;
                // 只有 GAIN 才把音量调回来是不够的：系统音、通知音经常发来
                // CAN_DUCK 之后直接 LOSS/TRANSIENT，再也没有 GAIN，音量就永久停在 0.2，
                // 表现就是「偶尔整首都听不到声音，但进度还在走」。
                if (change == AudioManager.AUDIOFOCUS_LOSS) { ducked = false; resumeAfterFocus = false; applyVolume(); pause(); }
                else if (change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) { ducked = false; resumeAfterFocus = isPlaying(); applyVolume(); pause(); }
                else if (change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK) { ducked = true; applyVolume(); }
                else if (change == AudioManager.AUDIOFOCUS_GAIN) { ducked = false; applyVolume(); if (resumeAfterFocus) { resumeAfterFocus=false; resume(); } }
    }

    private void bindCommands() {
        session.setCallback(new MediaSession.Callback() {
            @Override public void onPlay() {
                if (current == null && carBrowser != null) carBrowser.resumeQueue();
                else resume();
            }
            @Override public void onPlayFromMediaId(String id, Bundle extras) {
                if (carBrowser != null) carBrowser.select(id);
            }
            @Override public void onCustomAction(String action, Bundle extras) {
                if (carBrowser == null || host.selected != Engine.this) return;
                if (CAR_LIKE.equals(action)) carBrowser.toggleFavorite(queue.optJSONObject(index));
                if (CAR_MODE.equals(action) && radio == null) {
                    setQueueMode("list".equals(mode) ? "single" : "single".equals(mode) ? "shuffle" : "list", 0);
                    persist();
                    changed();
                }
            }
            @Override public void onSkipToQueueItem(long id) {
                if (carBrowser == null || host.selected != Engine.this || carQueue != queue
                        || carCount != queue.length() || (id >>> 32) != carRevision) return;
                int target = (int)id;
                if (radio != null) {
                    if (target <= 0 || target > radio.buffer.inserted.size() || target >= carSongs.size()
                            || carSongs.get(target) != radio.buffer.inserted.get(target - 1)) return;
                    radio.buffer.inserted.subList(0, target - 1).clear();
                    nextRadio(false);
                } else if (target >= 0 && target < queue.length()) {
                    if (target == index) { if (!isPlaying()) resume(); return; }
                    finishCountedRepeat();
                    index = target;
                    load();
                }
            }
            @Override public void onPause() { pause(); }
            @Override public void onSkipToNext() { next(1, false); }
            @Override public void onSkipToPrevious() { if (radio != null && radio.style == null) nextRadio(true); else next(-1, false); }
            @Override public void onSeekTo(long pos) { seek(pos); }
            @Override public void onStop() { pause(); if (!host.anyPlaying()) host.stopForeground(STOP_FOREGROUND_REMOVE); }
        }, handler);
    }

    CarBrowserService carBrowser;
    private static final String CAR_LIKE = "com.antunes.app.car.LIKE";
    private static final String CAR_MODE = "com.antunes.app.car.MODE";
    private JSONArray carQueue, carOrder;
    private int carCount;
    private long carRevision;
    private final List<JSONObject> carSongs = new ArrayList<>();

    // 系统播放列表使用原队列下标，切换队列后旧车机页面的点击失效。
    private void publishCarQueue(PlaybackState.Builder state, JSONObject currentSong) {
        if (carBrowser == null || currentSong == null) {
            if (carQueue != null) {
                session.setQueue(null);
                carQueue = carOrder = null;
                carSongs.clear();
            }
            return;
        }
        JSONArray order = playbackOrder();
        boolean rebuild = carQueue != queue || carOrder != order || carCount != queue.length();
        if (!rebuild && radio != null) {
            rebuild = carSongs.size() != 1 + radio.buffer.inserted.size()
                || !carSongs.subList(1, carSongs.size()).equals(radio.buffer.inserted);
        }
        if (rebuild) {
            carQueue = queue;
            carOrder = order;
            carCount = queue.length();
            carRevision++;
            carSongs.clear();
            if (radio != null) {
                carSongs.add(currentSong);
                carSongs.addAll(radio.buffer.inserted);
            }
            List<MediaSession.QueueItem> rows = new ArrayList<>();
            int total = radio == null ? carCount : carSongs.size();
            for (int i = 0; i < total; i++) {
                int n = order.optInt(i, i);
                JSONObject song = radio == null ? queue.optJSONObject(n) : carSongs.get(n);
                if (song == null) continue;
                MediaDescription description = new MediaDescription.Builder()
                    .setMediaId(song.optString("platform") + ":" + song.optString("id"))
                    .setTitle(song.optString("name")).setSubtitle(song.optString("artist")).build();
                rows.add(new MediaSession.QueueItem(description, (carRevision << 32) | n));
            }
            session.setQueueTitle(I18n.tr("播放列表", "Queue"));
            session.setQueue(rows);
        }
        state.setActiveQueueItemId((carRevision << 32) | index);
        boolean liked = carBrowser.isFavorite(currentSong);
        state.addCustomAction(CAR_LIKE, liked ? I18n.tr("取消收藏", "Unlike") : I18n.tr("收藏", "Like"), liked ? R.drawable.ic_auto_liked : R.drawable.ic_auto_heart);
        if (radio == null) {
            boolean single = "single".equals(mode), shuffle = "shuffle".equals(mode);
            state.addCustomAction(CAR_MODE, single ? I18n.tr("单曲循环", "Repeat One") : shuffle ? I18n.tr("随机播放", "Shuffle") : I18n.tr("列表循环", "Repeat All"),
                single ? R.drawable.ic_auto_single : shuffle ? R.drawable.ic_auto_shuffle : R.drawable.ic_auto_loop);
        }
    }

    /** 队列优先从 MainActivity 落盘的文件读取（避免 Intent 触发 Binder 大小限制），兼容旧的 queue extra。 */
    private String queueExtra(Intent intent) {
        String name = intent.getStringExtra("queueFile");
        if (name == null || name.isEmpty()) return intent.getStringExtra("queue");
        if (name.indexOf('/') >= 0 || name.indexOf('\\') >= 0 || name.indexOf((char)0) >= 0 || name.equals(".") || name.equals("..")) return null;
        File file = new File(new File(getFilesDir(), "playback_queue"), name);
        try {
            return new String(java.nio.file.Files.readAllBytes(file.toPath()), java.nio.charset.StandardCharsets.UTF_8);
        } catch (Exception e) {
            return null;
        } finally {
            if (file.isFile()) file.delete();
        }
    }

    int handle(Intent intent) {
        if (intent != null) {
            String action = intent.getStringExtra("action");
            if ("carSelection".equals(action)) {
                if (carBrowser != null && carBrowser.consume(intent.getStringExtra("selection"))) return START_NOT_STICKY;
                if (queue.length() == 0 && !host.anyPlaying()) { host.stopForeground(STOP_FOREGROUND_REMOVE); host.stopSelf(); }
            } else if ("styleRadio".equals(action)) {
                try {
                    JSONObject seed = new JSONArray(queueExtra(intent)).getJSONObject(0);
                    if (seed.optLong("id")==0 || seed.optString("name").isEmpty()) throw new JSONException("invalid seed");
                    startRadio("netease","similarStyle",-1,seed);
                } catch (Exception invalid) { error="无法识别漫游歌曲"; changed(); }
            } else if ("resumeStyle".equals(action)) {
                restore();
                if (radio != null && radio.style != null) {
                    if (intent.getBooleanExtra("advance",false)) nextRadio(false);
                    else load(lastPositionMs,false);
                }
            } else if ("radio".equals(action)) {
                startRadio(intent.getStringExtra("radioPlatform"), intent.getStringExtra("sceneMode"),
                           intent.getIntExtra("sceneId", -1), null);
            } else if ("radioInsert".equals(action)) {
                if (radio != null) try {
                    JSONObject track = new JSONArray(queueExtra(intent)).getJSONObject(0);
                    if (track.optLong("id") == 0 || radio.buffer.inserted.size() >= 1999) throw new JSONException("invalid queue");
                    radio.buffer.inserted.add(track);
                    changed();
                } catch (Exception e) { error = "播放队列无效"; changed(); }
            } else if ("radioJump".equals(action)) {
                int n = (int) intent.getLongExtra("value", -1);
                if (radio != null && !radioWaiting && n > 0 && n <= radio.buffer.inserted.size()) {
                    radio.buffer.inserted.subList(0, n - 1).clear();
                    nextRadio(false);
                }
            } else if ("radioTrash".equals(action)) {
                if (radio != null && radio.style == null) nextRadio(true);
            } else if ("queue".equals(action)) {
                radio = null;
                radioWaiting = false;
                try {
                    JSONArray next = new JSONArray(queueExtra(intent));
                    if (next.length() == 0 || next.length() > 2000) throw new Exception();
                    queue=next; index=Math.max(0,Math.min(intent.getIntExtra("index",0),queue.length()-1));
                    setQueueMode(intent.getStringExtra("mode"),intent.getLongExtra("value",0)); load();
                } catch (Exception e) { error="播放队列无效"; changed(); }
            } else if ("replaceQueue".equals(action)) {
                if (radio != null) return START_NOT_STICKY;
                try { JSONArray next = new JSONArray(queueExtra(intent)); if(next.length() > 0 && next.length() <= 2000) { queue = next; index = Math.max(0,Math.min(intent.getIntExtra("index",index),queue.length()-1));persist();changed(); } } catch(Exception e) { error="播放队列无效";changed(); }
            } else if ("reload".equals(action)) {
                long resumePos = intent.hasExtra("value") ? Math.max(0, intent.getLongExtra("value", 0)) : currentPositionMs();
                String quality = intent.getStringExtra("quality");
                load(resumePos, false, false, quality);
            } else if ("resumeCached".equals(action)) {
                pausedByUser = false;
                // 直接用上次播过的地址出声，不等重新解析；解析失败/地址过期时由 JS 兜底 reload。
                android.content.SharedPreferences p = getSharedPreferences(stateName(slot),MODE_PRIVATE);
                String cached = p.getString("lastUrl","");
                long cachedId = p.getLong("lastUrlId",0);
                JSONObject trackNow = queue.optJSONObject(index);
                long wantId = trackNow == null ? 0 : trackNow.optLong("id");
                long at = intent.hasExtra("value") ? Math.max(0, intent.getLongExtra("value",0)) : Math.max(0, p.getInt("position",0));
                PlaybackSources.Mode sourceMode = new PlaybackSources(this).mode();
                String owner = OfflineDownload.owner(api, qqAuth, extraAuth);
                if (trackNow != null && (preferLocal() || sourceMode == PlaybackSources.Mode.CUSTOM || cached.startsWith("file:") || cached.startsWith("content:") || downloaded(trackNow, owner) != null
                        || PlaybackSources.followsActiveOfficial(trackNow, sourceMode, !owner.equals("guest")))) {
                    load(at, false);
                } else if (!cached.isEmpty() && wantId != 0 && cachedId == wantId) {
                    loading = true;
                    servedQuality = p.getString("lastUrlQuality", "");
                    startExoPlayer(generation, cached, cached.startsWith("file://") || cached.startsWith("content://"), p.getString("lastUrlMime",""),
                                   null, null, p.getString("lastUrlCacheKey",""), at, false);
                    changed();
                }
            } else if ("customSource".equals(action)) {
                pausedByUser = false;
                // 面板选档：服务可能是被这次点击拉起来的，所以音源信息随 Intent 一起带进来。
                try {
                    long wantId = intent.getLongExtra("trackId", 0);
                    String rawTrack = intent.getStringExtra("trackJson");
                    // 冷启动时队列可能还没恢复：用 Intent 带的这一首兜底。
                    if ((queue == null || queue.length() == 0) && rawTrack != null) {
                        queue = new JSONArray().put(new JSONObject(rawTrack));
                        index = 0;
                    }
                    for (int i = 0; queue != null && i < queue.length(); i++) {
                        JSONObject t = queue.optJSONObject(i);
                        if (t != null && t.optLong("id") == wantId) { index = i; break; }
                    }
                    JSONObject trackNow = queue == null ? null : queue.optJSONObject(index);
                    String pickedUrl = intent.getStringExtra("customUrl");
                    CustomSourceManager.ResolvedStream picked = pickedUrl == null || pickedUrl.isEmpty() ? null
                            : new CustomSourceManager.ResolvedStream(pickedUrl,
                                    intent.getStringExtra("customServed"),
                                    intent.getStringExtra("customScript"),
                                    intent.getStringExtra("customPlatform"),
                                    intent.getBooleanExtra("customFlac", false));
                    if (trackNow != null) {
                        switchCustomSource(trackNow, picked, intent.getStringExtra("customQuality"));
                    }
                } catch (Exception ignored) { }
            } else if ("next".equals(action)) next(1, false);
            else if ("previous".equals(action)) next(-1, false);
            else if ("toggle".equals(action)) { if (isPlaying()) pause(); else resume(); }
            else if ("pause".equals(action)) pause();
            else if ("seek".equals(action)) seek(intent.getLongExtra("value",0));
            else if ("mode".equals(action)) { setQueueMode(intent.getStringExtra("mode"),intent.getLongExtra("value",0)); persist(); changed(); }
            else if ("sleep".equals(action)) { long mins = intent.getLongExtra("value",0); sleepAt=mins > 0 ? System.currentTimeMillis()+mins*60000 : 0; changed(); }
            else if ("remove".equals(action)) {
                int n=(int)intent.getLongExtra("value",-1);
                if (radio != null) {
                    if (n > 0 && n <= radio.buffer.inserted.size()) {
                        radio.buffer.inserted.remove(n - 1);
                        changed();
                    }
                } else if (n >= 0 && n < queue.length() && n != index) { queue.remove(n); if(n<index)index--; persist(); changed(); }
            }
        }
        return START_NOT_STICKY;
    }

    private void acquireTransitionWakeLock() {
        try {
            if (transitionWakeLock != null) transitionWakeLock.acquire(30_000L);
            if (transitionWifiLock != null && !transitionWifiLock.isHeld()) transitionWifiLock.acquire();
        } catch (Exception ignored) {}
    }

    private void releaseTransitionWakeLock() {
        try {
            if (transitionWakeLock != null && transitionWakeLock.isHeld()) transitionWakeLock.release();
            if (transitionWifiLock != null && transitionWifiLock.isHeld()) transitionWifiLock.release();
        } catch (Exception ignored) {}
    }

    private CustomAudioFiles.Lease customPlaybackFile;

    private OfflineDownload.Entry downloaded(JSONObject track, String owner) {
        String platform = PlaybackSources.originalPlatform(track);
        String id = ""+track.optLong("id");
        return OfflineDownload.read(this, OfflineDownload.directory(this, owner), "netease".equals(platform) ? id : platform+"_"+id, owner);
    }

    private boolean preferLocal() {
        return getSharedPreferences("player", MODE_PRIVATE).getBoolean("preferLocal", false);
    }

    private OfflineDownload.Entry localCopy(JSONObject track, String owner, String quality, boolean localFirst, boolean offlineFallback) {
        var own = downloaded(track, owner);
        if (own != null && (localFirst || OfflineDownload.sameLevel(OfflineDownload.quality(this, own), quality))) return own;
        var matched = OfflineDownload.anyAccountAnyPlatform(this, track, quality, owner, localFirst);
        if (matched == null && offlineFallback && own != null && disconnected()) return own;
        return matched;
    }

    void switchCustomSource(JSONObject expected, CustomSourceManager.ResolvedStream stream, String requested) {
        JSONObject currentTrack = queue.optJSONObject(index);
        if (currentTrack == null || currentTrack.optLong("id", -1) != expected.optLong("id", -2)
                || !currentTrack.optString("platform", "").equals(expected.optString("platform", ""))) return;
        long resumeAt = currentPositionMs();
        if (preferLocal() || new PlaybackSources(this).mode() == PlaybackSources.Mode.CUSTOM ||
                downloaded(currentTrack, OfflineDownload.owner(api, qqAuth, extraAuth)) != null) {
            load(resumeAt, false, false, requested, stream);
            return;
        }
        long token = ++generation;
        prepared = false; loading = true; error = "";
        lastPositionMs = 0; lastDurationMs = 0; lastPlaying = false; lastSnapshotAtMs = SystemClock.elapsedRealtime();
        acquireTransitionWakeLock();
        releasePlayer();
        servedQuality = stream.quality; playedLocal = false; borrowedPlatform = true;
        servedPlatform = stream.scriptName; servedSourcePlatform = stream.sourcePlatform;
        showNotification(); changed(); persist();
        startExoPlayer(token, stream.url, false, stream.isFlac ? MimeTypes.AUDIO_FLAC : null, null, null, null, resumeAt, true);
    }

    void load() {
        load(-1, false);
    }

    void load(final long initialSeekMs, final boolean forceNetwork) {
        load(initialSeekMs, forceNetwork, false, null);
    }

    private void load(long initialSeekMs, boolean skipLocal, boolean fallbackOnly, String qualityOverride) {
        load(initialSeekMs, skipLocal, fallbackOnly, qualityOverride, null);
    }

    static final class ActivePlaybackStream {
        final long trackId;
        final String url;
        final boolean local;
        final String mime;
        final String referer;
        final String cookie;
        final String quality;
        final String platform;
        final boolean preview;
        final boolean isCustomSource;
        ActivePlaybackStream(long trackId, String url, boolean local, String mime, String referer,
                             String cookie, String quality, String platform, boolean preview, boolean isCustomSource) {
            this.trackId = trackId;
            this.url = url;
            this.local = local;
            this.mime = mime;
            this.referer = referer;
            this.cookie = cookie;
            this.quality = quality;
            this.platform = platform;
            this.preview = preview;
            this.isCustomSource = isCustomSource;
        }
    }
    volatile ActivePlaybackStream activeStream;
    private boolean pendingPreparedPreview = false;

    private record PreparedAudio(String url, boolean local, String mime, String referer, String cookie,
                                 String cacheKey, String quality, String platform, String sourcePlatform,
                                 boolean borrowed, boolean preview, boolean offlineDownload) {}

    private static String cacheQuality(String quality) {
        return quality == null || quality.isEmpty() ? "lossless" : quality;
    }

    /** 音质优先的档位判断：实际拿到的档位不低于目标档位才算成功（拿不到或认不出的档位按失败算）。 */
    private static boolean meetsTier(String quality, String tier) {
        int have = tierRank(quality), need = tierRank(tier);
        return have >= 0 && need >= 0 && have >= need;
    }

    /// 只认已知档位名；未知字符串不再等于「无损」。
    private static int tierRank(String quality) {
        if (quality == null) return -1;
        switch (quality.trim().toLowerCase(java.util.Locale.ROOT)) {
            case "standard": return 0;
            case "higher": return 1;
            case "exhigh": return 2;
            case "lossless": return 3;
            case "hires": return 4;
            case "jyeffect", "sky": return 5;
            case "jymaster": return 6;
            default: return -1;
        }
    }

    private static boolean isTransientNetworkError(Throwable e) {
        for (Throwable cur = e; cur != null; cur = cur.getCause()) {
            if (cur instanceof java.net.SocketException
                    || cur instanceof java.net.SocketTimeoutException
                    || cur instanceof java.net.UnknownHostException
                    || cur instanceof javax.net.ssl.SSLException
                    || cur instanceof java.io.EOFException) {
                return true;
            }
            String m = cur.getMessage();
            if (m != null && (m.contains("Connection reset") || m.contains("unexpected end of stream")
                    || m.contains("timed out") || m.contains("Broken pipe"))) {
                return true;
            }
        }
        return false;
    }

    private void load(long initialSeekMs, boolean skipLocal, boolean fallbackOnly, String qualityOverride,
                      CustomSourceManager.ResolvedStream selectedCustom) {
        load(initialSeekMs, skipLocal, fallbackOnly, qualityOverride, selectedCustom, false);
    }

    private void load(long initialSeekMs, boolean skipLocal, boolean fallbackOnly, String qualityOverride,
                      CustomSourceManager.ResolvedStream selectedCustom, boolean transientRetry) {
        pausedByUser = false;
        final long token=++generation, submittedSession=api.sessionEpoch();
        if (radio != null && radio.style != null) fillStyleRadio(radio);
        prepared=false; loading=true; error="";
        activeStream=null; pendingPreparedPreview=false;
        servedQuality=""; servedPlatform=""; servedSourcePlatform=""; borrowedPlatform=false; playedLocal=false;
        lastPositionMs=Math.max(0,initialSeekMs); lastDurationMs=0; lastPlaying=false; lastSnapshotAtMs=SystemClock.elapsedRealtime();
        acquireTransitionWakeLock();
        releasePlayer();
        final JSONObject track=queue.optJSONObject(index); if(track==null){loading=false;releaseTransitionWakeLock();changed();return;}
        showNotification(); changed(); persist();
        worker.execute(() -> {
            try {
                String origin = PlaybackSources.originalPlatform(track);
                String originalID = ""+track.getLong("id");
                String owner=OfflineDownload.owner(api,qqAuth,extraAuth);
                String activePlat=activePlatform();
                PlaybackSources sources = new PlaybackSources(this);
                PlaybackSources.Mode mode = sources.mode();
                boolean followsActive = PlaybackSources.followsActiveOfficial(track, mode, !owner.equals("guest"));
                boolean crossOfficial = followsActive && !activePlat.equals(origin);
                String requestedQuality = qualityOverride == null
                        ? effectivePlaybackQuality(this)
                        : MusicApi.normalizeQuality(qualityOverride);
                if (!skipLocal) {
                    OfflineDownload.Entry local = localCopy(track, owner, requestedQuality, preferLocal(), true);
                    if (local != null) {
                        playPrepared(token, submittedSession, mode, owner, track, initialSeekMs,
                                localAudio(track, local, origin, originalID), false);
                        return;
                    }
                }
                if (mode == PlaybackSources.Mode.CUSTOM) {
                    if (playCustomFile(track, owner, sources, token, submittedSession, initialSeekMs, requestedQuality, selectedCustom)) return;
                    throw new IOException("当前歌曲暂无完整音源");
                }
                // 手选音源也先查下载。未命中时沿用已选地址，不重新搜索。
                if (selectedCustom != null && preferLocal() && mode.allowsCustom()) {
                    playPrepared(token, submittedSession, mode, owner, track, initialSeekMs,
                            new PreparedAudio(selectedCustom.url, false, selectedCustom.isFlac ? MimeTypes.AUDIO_FLAC : null,
                                    null, null, null, selectedCustom.quality, selectedCustom.scriptName,
                                    selectedCustom.sourcePlatform, true, false, false), true);
                    return;
                }
                if (fallbackOnly || !mode.allowsOfficial()) {
                    // 官方层失败后的兜底，或显式的「其他已登录平台」：只走账号层（允许时再排自定义层）。
                    if (tryAlternate(track, mode, token, submittedSession, initialSeekMs, requestedQuality, null)) return;
                    throw new IOException("当前选择的来源暂无可用音源");
                }
                // 跨官方平台匹配只做一次；音质优先模式下各档位复用同一首候选。
                JSONObject officialTrack = crossOfficial
                        ? PlaybackSources.matchActiveOfficial(track, activePlat, submittedSession, api, qqAuth, extraAuth) : track;
                if (mode == PlaybackSources.Mode.QUALITY) {
                    qualityFirst(track, mode, sources, token, submittedSession, initialSeekMs, requestedQuality,
                            owner, origin, activePlat, followsActive, crossOfficial, officialTrack);
                    return;
                }
                // PATH / OFFICIAL：官方层整层（含跨官方匹配、从高到低降档）→ 账号层 → 自定义层。
                PreparedAudio official = null;
                IOException officialError = null;
                if (officialTrack == null) officialError = new IOException("当前登录平台暂无匹配歌曲");
                else try {
                    official = resolveOfficial(track, sources, mode, submittedSession, officialTrack, origin,
                            requestedQuality, null, activePlat, crossOfficial, followsActive, owner);
                } catch (Exception failure) { officialError = failure instanceof IOException io ? io : new IOException(String.valueOf(failure.getMessage())); }
                // 试听片段不算成功：先去账号/自定义层找完整音源，都没有才退回试听。
                if (official != null && !official.preview()) {
                    playPrepared(token, submittedSession, mode, owner, track, initialSeekMs, official, false);
                    return;
                }
                if (tryAlternate(track, mode, token, submittedSession, initialSeekMs, requestedQuality, null)) return;
                if (official != null) {
                    playPrepared(token, submittedSession, mode, owner, track, initialSeekMs, official, false);
                    return;
                }
                throw officialError != null ? officialError : new IOException("当前歌曲暂无完整音源");
            } catch(Exception e) {
                if (BuildConfig.DEBUG) android.util.Log.d("AntunesMatch","load failed: "+e);
                if (!transientRetry && isTransientNetworkError(e)) {
                    // 锁屏久放后系统休眠/长连接断开导致切歌取链瞬断：保持唤醒锁，800ms 后自动重试一次。
                    handler.postDelayed(() -> {
                        if (token != generation || pausedByUser) return;
                        load(initialSeekMs, skipLocal, fallbackOnly, qualityOverride, selectedCustom, true);
                    }, 800L);
                    return;
                }
                handler.post(() -> {
                    if (token != generation) return;
                    if (radio!=null && radio.style!=null && !radio.buffer.playingInsertion())
                        radio.style.unavailable(queue.optJSONObject(index));
                    if (radio != null && !radioPaused && ++radioFailures < 5) { nextRadio(false); return; }
                    loading=false;
                    releaseTransitionWakeLock();
                    error = e.getMessage()==null ? "歌曲加载失败" : e.getMessage();
                    if (track.optBoolean("noCopyright") && !(e instanceof java.net.SocketException)
                            && !(e instanceof java.net.UnknownHostException) && !(e instanceof java.net.SocketTimeoutException)) {
                        error = "当前平台无版权，所选播放来源暂无可用音源";
                    }
                    retryStyleAdvance(radio);
                    showNotification(); changed();
                });
            }
        });
    }

    /** 本地离线文件：读取已确认的实际档位，交给统一起播出口。 */
    private PreparedAudio localAudio(JSONObject track, OfflineDownload.Entry offline, String origin, String originalID) {
        evictTrackCache(this, ("netease".equals(origin) ? "ne" : origin) + "_" + originalID);
        boolean flac = OfflineDownload.isFlac(this, offline);
        return new PreparedAudio(offline.playbackUri(), true,
                flac ? MimeTypes.AUDIO_FLAC : null, null, null, null,
                OfflineDownload.quality(this, offline), track.optString("platform", ""), "", false, false, true);
    }

    /**
     * 官方层：把一首（可能已经跨平台匹配到当前官方平台的）曲目解析成可播放结果。
     * exactLevel 非空时该次只取这一档（音质优先用，接口内部降档不会被当成这一档的成功）；
     * 为空时从 requestedQuality 起逐档下降（路径优先用）。
     */
    private PreparedAudio resolveOfficial(JSONObject track, PlaybackSources sources, PlaybackSources.Mode mode,
            long submittedSession, JSONObject officialTrack, String origin, String requestedQuality, String exactLevel,
            String activePlat, boolean crossOfficial, boolean followsActive, String owner) throws Exception {
        if (followsActive && (submittedSession != api.sessionEpoch()
                || !owner.equals(OfflineDownload.owner(api,qqAuth,extraAuth))
                || sources.mode() != mode)) throw new IOException("播放来源已切换");
        String platform = crossOfficial ? activePlat : origin;
        String id = ""+officialTrack.getLong("id");
        String quality = exactLevel == null ? requestedQuality : exactLevel;
        if (!"qq".equals(platform) && !"netease".equals(platform)) {
            if ("spotify".equals(platform) || "applemusic".equals(platform)) {
                boolean hasAccountFallback = mode.allowsAccounts()
                        && (!api.savedPlaybackAccounts().isEmpty()
                            || !qqAuth.savedPlaybackAccounts().isEmpty()
                            || !extraAuth.savedPlaybackAccounts().isEmpty());
                boolean hasCustomFallback = mode.allowsCustom() && customSources != null && customSources.hasEnabledSources();
                if (mode == PlaybackSources.Mode.OFFICIAL || (!hasAccountFallback && !hasCustomFallback)) {
                    throw new IOException("applemusic".equals(platform)
                            ? I18n.t("Apple Music 不提供官方音源，请启用其他平台或自定义音源", "Apple Music has no official audio stream. Enable another platform or a custom source.")
                            : I18n.t("Spotify 不提供官方音源，请启用其他平台或自定义音源", "Spotify has no official audio stream. Enable another platform or a custom source."));
                }
                throw new IOException(I18n.t("其他平台或自定义音源未匹配到该歌曲", "No matching track found in other platforms or custom sources."));
            }
            ExtraPlatformAuth.ResolvedAudio ra = extraAuth.resolveAudioDescending(officialTrack, quality, crossOfficial);
            if (ra.url == null || ra.url.isEmpty()) throw new IOException("当前歌曲暂无完整音源");
            boolean isLocal = ra.url.startsWith("file://");
            return new PreparedAudio(ra.url, isLocal, "flac".equalsIgnoreCase(ra.format) ? MimeTypes.AUDIO_FLAC : null,
                    null, null, isLocal ? null : platform + "_" + id + "_" + cacheQuality(ra.quality),
                    ra.quality, platform, "", !platform.equals(activePlat), false, false);
        }
        if ("qq".equals(platform)) {
            QQMusicAuth.ResolvedAudio ra = qqAuth.resolveAudio(officialTrack.optString("mid"), officialTrack.optString("mediaMid"), quality);
            String url = ra.url;
            if (url == null || url.isEmpty()) throw new IOException("当前歌曲暂无完整音源");
            if (crossOfficial && (Uri.parse(url).getPath() == null ||
                    Uri.parse(url).getPath().toLowerCase(java.util.Locale.ROOT).contains("trial")))
                throw new IOException("当前登录平台暂无完整音源");
            if (BuildConfig.DEBUG) android.util.Log.d("AntunesPlay", "QQ resolved type="+ra.type+" level="+ra.level);
            return new PreparedAudio(url, false, "flac".equalsIgnoreCase(ra.type) ? MimeTypes.AUDIO_FLAC : null,
                    "https://y.qq.com/", null, "qq_" + id + "_" + cacheQuality(ra.level),
                    ra.level, "qq", "", !"qq".equals(activePlat), false, false);
        }
        String url = exactLevel != null
                ? api.audioURLAtLevel(officialTrack.getLong("id"), exactLevel, submittedSession)
                : crossOfficial ? api.downloadAudioURL(officialTrack.getLong("id"), requestedQuality, submittedSession)
                : api.audioURL(officialTrack.getLong("id"), requestedQuality, submittedSession);
        String level = api.lastResolvedLevel();
        if (BuildConfig.DEBUG) android.util.Log.d("AntunesPlay", "resolved type="+api.lastResolvedType()+" level="+level);
        return new PreparedAudio(url, false, "flac".equalsIgnoreCase(api.lastResolvedType()) ? MimeTypes.AUDIO_FLAC : null,
                null, null, "ne_" + id + "_" + cacheQuality(level),
                level, "netease", "", !"netease".equals(activePlat), api.lastResolvedWasPreview(), false);
    }

    /**
     * 音质优先（QUALITY）：外层按档位从用户所选降到 standard；每档内 官方(T) → 账号(T) → 自定义(T)，
     * 只接受实际档位 >= T 的结果，三路都失败才降一档。
     */
    private void qualityFirst(JSONObject track, PlaybackSources.Mode mode, PlaybackSources sources, long token,
            long submittedSession, long seek, String requestedQuality, String owner, String origin,
            String activePlat, boolean followsActive, boolean crossOfficial, JSONObject officialTrack) throws Exception {
        IOException lastError = null;
        for (String tier : MusicApi.qualityFallbacks(requestedQuality)) {
            if (token != generation) return;
            if (submittedSession != api.sessionEpoch()) throw new IOException("账号已切换");
            if (officialTrack != null) {
                try {
                    PreparedAudio prepared = resolveOfficial(track, sources, mode, submittedSession, officialTrack,
                            origin, requestedQuality, tier, activePlat, crossOfficial, followsActive, owner);
                    if (!prepared.preview() && meetsTier(prepared.quality(), tier)) {
                        playPrepared(token, submittedSession, mode, owner, track, seek, prepared, false);
                        return;
                    }
                } catch (Exception failure) {
                    if (lastError == null) lastError = failure instanceof IOException io ? io : new IOException(String.valueOf(failure.getMessage()));
                }
            }
            if (tryAlternate(track, mode, token, submittedSession, seek, tier, tier)) return;
        }
        throw lastError != null ? lastError : new IOException("当前歌曲暂无完整音源");
    }

    /** 统一起播出口：校验代次/账号/模式/队列格后写入 served* 状态并交给 startExoPlayer。 */
    private void playPrepared(long token, long submittedSession, PlaybackSources.Mode mode, String owner,
            JSONObject track, long seek, PreparedAudio prepared, boolean alternate) {
        final long trackId = track.optLong("id");
        handler.post(() -> {
            if (token != generation || submittedSession != api.sessionEpoch()) return;
            if (new PlaybackSources(this).mode() != mode || !owner.equals(OfflineDownload.owner(api,qqAuth,extraAuth))) {
                loading=false; releaseTransitionWakeLock(); changed(); return;
            }
            // 这一代要播的必须是队列里这一格，别把上一格的声音接上来。
            JSONObject expect = queue.optJSONObject(index);
            if (expect == null || expect.optLong("id") != trackId) { loading=false; releaseTransitionWakeLock(); changed(); return; }
            String playedCacheKey = prepared.cacheKey();
            if (playedCacheKey == null || playedCacheKey.isEmpty()) {
                String originPlat = PlaybackSources.originalPlatform(track);
                playedCacheKey = ("netease".equals(originPlat) ? "ne" : originPlat) + "_" + trackId;
            }
            markPrefetchKeyPlayed(playedCacheKey);
            servedQuality = prepared.quality();
            servedPlatform = prepared.platform();
            servedSourcePlatform = prepared.sourcePlatform();
            borrowedPlatform = prepared.borrowed();
            playedLocal = prepared.offlineDownload();
            pendingPreparedPreview = prepared.preview();
            changed();
            startExoPlayer(token, prepared.url(), prepared.local(), prepared.mime(), prepared.referer(),
                    prepared.cookie(), prepared.cacheKey(), seek, alternate);
        });
    }

    private String activePlatform() {
        if (extraAuth.isLoggedIn()) return extraAuth.activePlatform();
        return qqAuth.isLoggedIn() ? "qq" : "netease";
    }

    static String customCacheKey(String platform, long trackId, String quality) {
        return "custom_" + platform + "_" + trackId + "_" + cacheQuality(quality);
    }

    // A manual clear uses Media3's index, never deletes its directory or download files.
    static synchronized void clearSongCache(Context context) throws Exception {
        Engine active = current;
        Engine peer = active == null ? null : active.host.other();
        if (peer != null && peer.loading) throw new IOException("正在加载歌曲，请稍后重试");
        if (active != null && active.loading) throw new java.io.IOException("正在加载歌曲，请稍后重试");
        String playingUrl = active == null ? "" : active.lastPlayedUrl;
        String playingKey = active == null ? "" : active.lastPlayedCacheKey;
        SimpleCache cache = sharedCache(context);
        for (String key : new java.util.ArrayList<>(cache.getKeys())) {
            if (!key.equals(playingKey) && !key.equals(playingUrl) && (peer == null || (!key.equals(peer.lastPlayedCacheKey) && !key.equals(peer.lastPlayedUrl)))) cache.removeResource(key);
        }
        // Remove only the custom playback lookup, not source definitions.
        File index = new File(context.getFilesDir(), CUSTOM_CACHE_INDEX);
        if (index.isFile() && !index.delete()) throw new java.io.IOException("音源缓存索引清理失败");
        File folder = new File(context.getCacheDir(), "qishui_audio");
        File[] files = folder.listFiles();
        if (files != null) for (File file : files) {
            if (!file.getName().matches("[a-fA-F0-9]{32}[.]m4a") || !file.isFile()) continue;
            if (android.net.Uri.fromFile(file).toString().equals(playingUrl) || (peer != null && android.net.Uri.fromFile(file).toString().equals(peer.lastPlayedUrl))) continue;
            if (new File(folder, file.getName() + ".enc").exists()) continue;
            if (!file.delete() && file.exists()) throw new java.io.IOException("部分歌曲缓存清理失败");
        }
    }

    private File customCacheFile() { return new File(getFilesDir(), CUSTOM_CACHE_INDEX); }

    private JSONObject customCacheIndex() {
        try {
            File file = customCacheFile();
            if (!file.isFile()) return new JSONObject();
            return new JSONObject(new String(java.nio.file.Files.readAllBytes(file.toPath()), java.nio.charset.StandardCharsets.UTF_8));
        } catch (Exception ignored) { return new JSONObject(); }
    }

    private void saveCustomCacheIndex(JSONObject index) {
        synchronized (PlaybackService.class) { writeCustomCacheIndex(index); }
    }

    private void writeCustomCacheIndex(JSONObject index) {
        try {
            File tmp = new File(getFilesDir(), CUSTOM_CACHE_INDEX + ".tmp");
            java.nio.file.Files.write(tmp.toPath(), index.toString().getBytes(java.nio.charset.StandardCharsets.UTF_8));
            if (!tmp.renameTo(customCacheFile())) { customCacheFile().delete(); tmp.renameTo(customCacheFile()); }
        } catch (Exception ignored) {}
    }

    /** 上次同档位播过的自定义音源缓存；只有整首都落在 SimpleCache 里才算命中。 */
    private JSONObject customCacheHit(JSONObject track, String quality) {
        JSONObject entry = customCacheIndex().optJSONObject(track.optLong("id") + "|" + cacheQuality(quality));
        if (entry == null) return null;
        String key = entry.optString("key");
        if (key.isEmpty()) return null;
        try {
            SimpleCache cache = sharedCache(this);
            long length = ContentMetadata.getContentLength(cache.getContentMetadata(key));
            if (length <= 1024 || !cache.isCached(key, 0, length)) return null;
        } catch (Exception ignored) { return null; }
        return entry;
    }

    private void rememberCustomCache(JSONObject track, String quality, String key,
                                     CustomSourceManager.ResolvedStream stream) {
        JSONObject index = customCacheIndex();
        try {
            index.put(track.optLong("id") + "|" + cacheQuality(quality), new JSONObject()
                    .put("key", key)
                    .put("url", stream.url)
                    .put("script", stream.scriptName)
                    .put("platform", stream.sourcePlatform)
                    .put("quality", stream.quality)
                    .put("flac", stream.isFlac)
                    .put("at", System.currentTimeMillis()));
            saveCustomCacheIndex(index);
        } catch (Exception ignored) {}
    }

    private boolean playCustomFile(JSONObject track, String owner, PlaybackSources sources, long token, long session,
                                   long seek, String quality, CustomSourceManager.ResolvedStream selection) {
        if (customSources == null) return false;
        // 同曲同档位播过、而且整首都在本机缓存里：直接用它起播，不取链也不探测。
        JSONObject cached = customCacheHit(track, quality);
        if (BuildConfig.DEBUG) android.util.Log.d("AntunesCache", "lookup id=" + track.optLong("id") + " q=" + quality + " hit=" + (cached != null));
        // 优先用「整首已落盘」的本地文件：不取链、不联网、随便拖进度条。
        try {
            var warm = customSources.cachedAudio(track, quality, owner);
            if (warm != null) {
                var audio = warm.audio();
                boolean hitLocal = handler.post(() -> {
                    if (token != generation || session != api.sessionEpoch() || sources.mode() != PlaybackSources.Mode.CUSTOM ||
                            !owner.equals(OfflineDownload.owner(api, qqAuth, extraAuth))) {
                        warm.close();
                        if (token == generation) { loading = false; releaseTransitionWakeLock(); changed(); }
                        return;
                    }
                    servedQuality = audio.quality();
                    servedPlatform = audio.script();
                    servedSourcePlatform = audio.platform();
                    borrowedPlatform = true;
                    playedLocal = false;
                    changed();
                    startExoPlayer(token, Uri.fromFile(audio.file()).toString(), true,
                            audio.flac() ? MimeTypes.AUDIO_FLAC : null, null, null, null, seek, false);
                    if (player != null) customPlaybackFile = warm; else warm.close();
                });
                if (hitLocal) {
                    if (BuildConfig.DEBUG) android.util.Log.d("AntunesCache", "local hit " + audio.file().getName());
                    return true;
                }
                warm.close();
            }
        } catch (Exception ignored) { }
        // 进程重启后内存索引为空，但文件还在：索引里记着路径，直接放文件。
        JSONObject saved = customCacheIndex().optJSONObject(track.optLong("id") + "|" + cacheQuality(quality));
        String savedPath = saved == null ? "" : saved.optString("file", "");
        if (!savedPath.isEmpty()) {
            java.io.File local = new java.io.File(savedPath);
            if (local.isFile() && local.length() > 1024) {
                final String localQuality = saved.optString("served", quality);
                final String localScript = saved.optString("script", "");
                final String localPlatform = saved.optString("platform", "");
                final boolean localFlac = saved.optBoolean("flac", local.getName().endsWith(".flac"));
                boolean played = handler.post(() -> {
                    if (token != generation || session != api.sessionEpoch() || sources.mode() != PlaybackSources.Mode.CUSTOM ||
                            !owner.equals(OfflineDownload.owner(api, qqAuth, extraAuth))) {
                        if (token == generation) { loading = false; releaseTransitionWakeLock(); changed(); }
                        return;
                    }
                    servedQuality = localQuality;
                    servedPlatform = localScript;
                    servedSourcePlatform = localPlatform;
                    borrowedPlatform = true;
                    playedLocal = false;
                    changed();
                    startExoPlayer(token, Uri.fromFile(local).toString(), true,
                            localFlac ? MimeTypes.AUDIO_FLAC : null, null, null, null, seek, false);
                });
                if (played) return true;
            }
        }
        if (cached != null) {
            final String cachedKey = cached.optString("key"), cachedUrl = cached.optString("url");
            final String cachedQuality = cached.optString("quality", quality);
            final String cachedScript = cached.optString("script", "");
            final String cachedPlatform = cached.optString("platform", "");
            final String cachedMime = cached.optBoolean("flac", false) ? MimeTypes.AUDIO_FLAC : null;
            boolean hit = handler.post(() -> {
                if (token != generation || session != api.sessionEpoch() || sources.mode() != PlaybackSources.Mode.CUSTOM ||
                        !owner.equals(OfflineDownload.owner(api, qqAuth, extraAuth))) {
                    if (token == generation) { loading = false; releaseTransitionWakeLock(); changed(); }
                    return;
                }
                servedQuality = cachedQuality;
                servedPlatform = cachedScript;
                servedSourcePlatform = cachedPlatform;
                borrowedPlatform = true;
                playedLocal = false;
                changed();
                startExoPlayer(token, cachedUrl, false, cachedMime, null, null, cachedKey, seek, false);
            });
            if (hit) return true;
        }
        // 命中的音源直接流播：先出声再谈落盘，不再等整曲下载完。
        CustomSourceManager.ResolvedStream stream = selection;
        if (stream == null) {
            stream = customSources.bestAvailable(track, quality, api, qqAuth, extraAuth);
        }
        if (stream == null) return false;
        final CustomSourceManager.ResolvedStream chosen = stream;
        final String cacheKey = customCacheKey(chosen.sourcePlatform, track.optLong("id"), quality);
        boolean enqueued = handler.post(() -> {
            if (token != generation || session != api.sessionEpoch() || sources.mode() != PlaybackSources.Mode.CUSTOM ||
                    !owner.equals(OfflineDownload.owner(api, qqAuth, extraAuth))) {
                if (token == generation) { loading = false; releaseTransitionWakeLock(); changed(); }
                return;
            }
            servedQuality = chosen.quality;
            servedPlatform = chosen.scriptName;
            servedSourcePlatform = chosen.sourcePlatform;
            borrowedPlatform = true;
            playedLocal = false;
            changed();
            // alternate=false 才会写进 SimpleCache：这一遍播完，同档位下次直接命中。
            startExoPlayer(token, chosen.url, false, chosen.isFlac ? MimeTypes.AUDIO_FLAC : null,
                    null, null, cacheKey, seek, false);
            rememberCustomCache(track, quality, cacheKey, chosen);
            if (BuildConfig.DEBUG) android.util.Log.d("AntunesCache", "remember key=" + cacheKey);
            // 边听边把整首落到本地文件：下次同曲同档位直接命中，不再取链。
            final String warmQuality = quality, warmOwner = owner;
            worker.execute(() -> {
                try {
                    var lease = customSources.acquireAudio(track, warmQuality, warmOwner, chosen, api, qqAuth, extraAuth);
                    if (lease != null) {
                        var audio = lease.audio();
                        JSONObject index = customCacheIndex();
                        index.put(track.optLong("id") + "|" + cacheQuality(warmQuality), new JSONObject()
                                .put("file", audio.file().getAbsolutePath())
                                .put("served", audio.quality())
                                .put("script", audio.script())
                                .put("platform", audio.platform())
                                .put("flac", audio.flac())
                                .put("at", System.currentTimeMillis()));
                        saveCustomCacheIndex(index);
                        if (BuildConfig.DEBUG) android.util.Log.d("AntunesCache", "warmed " + audio.file().getName());
                        // 文件在 trim 时会被回收，这里保留租约直到下一次播放结束前不删。
                        lease.close();
                    }
                } catch (Exception ignored) { }
            });
        });
        return enqueued;
    }

    /**
     * 账号层 → 自定义音源层（顺序固定：账号在前，自定义在后；只在对应层被允许时尝试）。
     * minTier 非空表示音质优先：实际档位低于它的结果视为该档失败，不拿低档顶替。
     */
    private boolean tryAlternate(JSONObject track, PlaybackSources.Mode mode, long token,
                                 long submittedSession, long seek, String quality, String minTier) {
        try {
            if (BuildConfig.DEBUG) android.util.Log.d("AntunesMatch","enter name="+track.optString("name")+" platform="+track.optString("platform"));
            // 「pc」是网易云云盘曲目字段，不走跨平台借源；kugouCloudAudioId 只是酷狗云盘标记，不影响跨平台认歌。
            if (track.has("pc")) return false;
            PlaybackSources sources=new PlaybackSources(this);
            String active=activePlatform();
            String original=PlaybackSources.followsActiveOfficial(track, mode, !OfflineDownload.owner(api,qqAuth,extraAuth).equals("guest"))
                    ? active : PlaybackSources.originalPlatform(track);
            String url=null, referer=null, cookie=null, level="", mime=null;
            String borrowedBy=null;
            String customSourcePlat="";
            // 账号层：会员优先，从高到低；minTier 非空时只请求该档，返回后再校验实际档位。
            if (mode.allowsAccounts()) {
                var result = PlaybackSources.resolveAccountAudio(track, mode, active, original, quality,
                        submittedSession, api, qqAuth, extraAuth, minTier != null);
                if (result != null && (minTier == null || meetsTier(result.quality(), minTier))) {
                    url = result.url();
                    level = result.quality();
                    mime = "flac".equalsIgnoreCase(result.format()) ? MimeTypes.AUDIO_FLAC : null;
                    referer = result.headers() == null ? null : result.headers().get("Referer");
                    cookie = result.playbackCookie();
                    borrowedBy = result.platform();
                }
            }
            // 自定义音源层：按档位从高到低（bestAvailable 以 ceiling 封顶），返回后同样校验实际档位。
            if (url == null && mode.allowsCustom() && customSources != null && customSources.hasEnabledSources()) {
                CustomSourceManager.ResolvedStream cs = customSources.bestAvailable(track, quality, minTier, api, qqAuth, extraAuth);
                if (cs != null && (minTier == null || meetsTier(cs.quality, minTier))) {
                    url = cs.url;
                    level = cs.quality;
                    borrowedBy = cs.scriptName;
                    customSourcePlat = cs.sourcePlatform != null ? cs.sourcePlatform : "";
                    mime = cs.isFlac ? MimeTypes.AUDIO_FLAC : null;
                }
            }
            if (url==null||submittedSession!=api.sessionEpoch()||sources.mode()!=mode) return false;
            final String selected=url, selectedReferer=referer, selectedCookie=cookie, selectedLevel=level, selectedMime=mime;
            final String borrowedPlatformName=borrowedBy;
            final String selectedCustomSourcePlat=customSourcePlat;
            handler.post(()->{
                if(token!=generation||submittedSession!=api.sessionEpoch()
                        || new PlaybackSources(this).mode()!=mode||selectedLevel.isEmpty()) return;
                JSONObject expect=queue.optJSONObject(index);
                if(expect==null||expect.optLong("id")!=track.optLong("id")) return;
                servedQuality=selectedLevel;
                servedPlatform=borrowedPlatformName;
                servedSourcePlatform=selectedCustomSourcePlat;
                borrowedPlatform=true; playedLocal=false;
                changed();
                startExoPlayer(token, selected, false, selectedMime, selectedReferer, selectedCookie, null, seek, true);
            });
            return true;
        } catch(Exception ignored) { return false; }
    }

    private void startExoPlayer(long token, String url, boolean isLocal, String mimeType, String referer, String cookie, String cacheKey,
                                long initialSeekMs, boolean alternate) {
        try {
            // 记住这次真正播出去的地址：冷启动时网络差、解析不出来，可以直接用它先出声。
            lastPlayedUrl = url;
            lastPlayedMime = mimeType;
            lastPlayedQuality = servedQuality;
            lastPlayedCacheKey = cacheKey;
            JSONObject playingTrack = queue.optJSONObject(index);
            lastPlayedTrackId = playingTrack == null ? 0 : playingTrack.optLong("id");
            boolean isCustom = servedSourcePlatform != null && !servedSourcePlatform.isEmpty();
            activeStream = lastPlayedTrackId > 0
                    ? new ActivePlaybackStream(lastPlayedTrackId, url, isLocal, mimeType, referer, cookie,
                            servedQuality, servedPlatform, pendingPreparedPreview, isCustom)
                    : null;
            pushCurrentToDlna();
            pendingPreparedPreview = false;
            releasePlayer();
            ExoPlayer exo=makeDeck(url,isLocal,mimeType,referer,cookie,cacheKey,alternate);
            player=exo;
            listenDeck(exo,token,initialSeekMs,alternate);
            exo.prepare();
            if (pausedByUser || host.waitingForPair) {
                exo.setPlayWhenReady(false);
            } else if (acquirePlaybackFocus()) {
                exo.setPlayWhenReady(true);
            } else {
                error = "其他应用正在使用音频";
                exo.setPlayWhenReady(false);
                changed();
            }
        } catch (Exception e) {
            loading = false;
            releaseTransitionWakeLock();
            error = "音频加载失败";
            changed();
        }
    }

    void selectCarQueueItem(int selected) {
        if (selected == index) { if (!isPlaying()) resume(); return; }
        if (radio != null) {
            if (!radioWaiting && selected > 0 && selected <= radio.buffer.inserted.size()) {
                radio.buffer.inserted.subList(0, selected - 1).clear();
                nextRadio(false);
            }
        } else if (selected >= 0 && selected < queue.length()) {
            index = selected;
            load();
        }
    }

    void playCarQueue(JSONArray tracks, int start, long position) {
        radio = null;
        radioWaiting = false;
        if (queue.length() == 0) mode = getSharedPreferences(stateName(slot), MODE_PRIVATE).getString("mode", "list");
        finishCountedRepeat();
        queue = tracks;
        index = start;
        load(position, false);
    }

    private void startRadio(String platform, String sceneMode, int sceneId, JSONObject seed) {
        if (platform == null || !Compat.setOf("netease","qq","kugou","qishui","bodian","spotify","applemusic").contains(platform)) return;
        generation++;
        releasePlayer();
        queue = new JSONArray();
        index = 0;
        finishCountedRepeat();
        radio = new RadioStation(platform, sceneMode == null ? "default" : sceneMode, sceneId, api.sessionEpoch(), seed);
        radioWaiting = false;
        radioFailures = 0;
        radioPaused = false;
        radioAdvanceOnResume = false;
        if (seed != null) playRadioTrack(seed);
        else nextRadio(false);
    }

    // Start filling while the reference song is playing. A skip during a pending
    // request waits for the same worker; a superseded station cannot publish.
    private void fillStyleRadio(RadioStation station) { fillStyleRadio(station,false); }

    private void fillStyleRadio(RadioStation station,boolean continuing) {
        SimilarStyleRadio style = station.style;
        int queued=station.buffer.pendingCount();
        if (style.loading || queued >= (continuing?30:10)) return;
        List<JSONObject> history = style.history();
        style.loading = true;
        radioWorker.execute(() -> {
            List<JSONObject> batch = new ArrayList<>();
            try {
                String owner=OfflineDownload.owner(api,qqAuth,extraAuth);
                batch.addAll(style.nextBatch(api,qqAuth,history,queued,new java.io.File(getFilesDir(),"lyrics"),
                        OfflineDownload.directory(Engine.this,owner)));
                if (!batch.isEmpty() && !style.checkedLocalSeed) {
                    style.checkedLocalSeed=true;
                    sampleLocalStyle(station,new JSONObject(style.seedJSON),owner);
                }
                if (style.hasSeedSound()) {
                    for (JSONObject song:batch.subList(0,Math.min(3,batch.size()))) sampleLocalStyle(station,song,owner);
                }
                batch.removeIf(item -> !style.eligible(item));
            } catch (Exception unavailable) { /* An empty batch can still resume from history. */ }
            handler.post(() -> finishStyleBatch(station,batch));
        });
    }

    private void sampleLocalStyle(RadioStation station,JSONObject track,String owner) {
        if (station!=radio || host.destroyed) return;
        OfflineDownload.Entry file=downloaded(track,owner);
        if (file==null) return;
        MixTempo.Analysis sample=MixTempo.localStyleSample(this,file.playbackUri(),()->station==radio && !host.destroyed);
        if (sample.energy>0 || sample.bpm>0) station.style.observeAudio(track.optLong("id"),sample.bpm,sample.energy);
    }

    private void retryStyleAdvance(RadioStation station) {
        if (station==null || station.style==null || radioPaused || pausedByUser) return;
        SimilarStyleRadio style=station.style;
        int delay=style.retrySeconds;
        style.retrySeconds=Math.min(60,delay*2);
        int ticket=++style.retryTicket;
        long token=generation;
        radioAdvanceOnResume=true;
        error="正在重新寻找可播放的相似歌曲";
        handler.postDelayed(() -> {
            if (host.destroyed || station!=radio || token!=generation || style.retryTicket!=ticket
                    || radioPaused || pausedByUser || station.accountEpoch!=api.sessionEpoch()) return;
            radioFailures=0;
            nextRadio(false);
        },delay*1000L);
    }

    private void finishStyleBatch(RadioStation station, List<JSONObject> batch) {
        if (radio != station || station.accountEpoch != api.sessionEpoch()) return;
        station.style.loading = false;
        int before=station.buffer.pendingCount();
        JSONObject playing = queue.optJSONObject(index);
        for (JSONObject item : batch) {
            if (playing == null || playing.optLong("id") != item.optLong("id")) station.buffer.offer(item,false);
        }
        if (!radioWaiting) {
            scheduleQueuePrefetch();
            if (!radioPaused && station.buffer.pendingCount()>before) fillStyleRadio(station,true);
            return;
        }
        radioWaiting = false;
        JSONObject next = radioPaused ? null : station.buffer.next();
        if (next==null && !radioPaused) next=styleReserve(station,playing);
        if (next != null) { playRadioTrack(next); return; }
        loading = false;
        if (!radioPaused) retryStyleAdvance(station);
        releaseTransitionWakeLock();
        showNotification();
        changed();
    }

    private JSONObject styleReserve(RadioStation station,JSONObject playing) {
        List<JSONObject> heard=station.style.history();
        heard.removeIf(item -> !station.style.replayable(item));
        java.util.Collections.shuffle(heard.subList(0,Math.min(8,heard.size())));
        for (JSONObject item:heard) {
            if (playing!=null && item.optLong("id")==playing.optLong("id")) continue;
            station.buffer.offer(item,true);
            JSONObject replay=station.buffer.next();
            if (replay!=null) return replay;
        }
        JSONObject seed=station.style.replaySeed(playing);
        if (seed!=null) station.buffer.useSeed();
        return seed;
    }

    private void nextRadio(boolean reject) {
        RadioStation station = radio;
        if (station == null || radioWaiting) return;
        if (station.style!=null) station.style.retryTicket++;
        radioPaused = false;
        JSONObject currentTrack = queue.optJSONObject(index);
        if (!station.buffer.playingInsertion() && currentTrack != null && "qishui".equals(station.platform)
                && durationReporter != null && durationReporter.isEnabled("qishui")) {
            String id = currentTrack.optString("qishuiTrackId");
            if (!id.isEmpty() && (currentPositionMs() > 0 || reject)) try {
                station.played.put(new JSONObject().put("media_id", id).put("type", "track")
                    .put("duration", currentDurationMs() / 1000L).put("played_mills", currentPositionMs()));
                while (station.played.length() > 24) station.played.remove(0);
            } catch (JSONException ignored) {}
        }
        if (!reject && currentTrack != null) {
            long curId = currentTrack.optLong("id", 0);
            JSONObject last = station.history.isEmpty() ? null : station.history.get(station.history.size() - 1);
            if (last == null || last.optLong("id", 0) != curId) {
                station.history.add(currentTrack);
                while (station.history.size() > 50) station.history.remove(0);
            }
        }
        if (reject && !station.buffer.playingInsertion()) {
            if (station.style!=null && currentTrack!=null) station.style.rejectSeedIfCurrent(currentTrack);
            station.buffer.rejectCurrent();
            if (station.style == null && "netease".equals(station.platform) && currentTrack != null && api.loggedIn()) {
                long trackID = currentTrack.optLong("id");
                radioWorker.execute(() -> {
                    try {
                        api.request("/radio/trash/add", new JSONObject().put("alg","RT").put("songId",String.valueOf(trackID))
                            .put("time","25"), station.accountEpoch);
                    } catch (Exception ignored) {}
                });
            }
        }
        if (station.style!=null) station.buffer.filterPending(station.style::eligible);
        JSONObject ready = station.buffer.next();
        if (ready==null && station.style!=null) ready=styleReserve(station,currentTrack);
        if (ready != null) { playRadioTrack(ready); return; }

        radioWaiting = true;
        radioAdvanceOnResume = true;
        loading = true;
        error = "";
        acquireTransitionWakeLock();
        changed();
        if (station.style != null) {
            fillStyleRadio(station);
            return;
        }
        radioWorker.execute(() -> {
            List<JSONArray> pages = new ArrayList<>();
            // Empty/end-of-feed pages get a fresh session rather than terminating the station.
            for (int attempt = 0; attempt < 3; attempt++) {
                if (Thread.currentThread().isInterrupted()) break;
                try {
                    JSONArray page = radioPage(station);
                    if (page == null || page.length() == 0) continue;
                    JSONArray normalized = new JSONArray();
                    boolean fresh = false;
                    for (int i=0;i<page.length();i++) {
                        JSONObject raw = page.optJSONObject(i);
                        if (raw == null) continue;
                        JSONObject item = normalizeRadioTrack(raw, station.platform);
                        normalized.put(item);
                        fresh |= station.buffer.accepts(item, false);
                    }
                    pages.add(normalized);
                    if (fresh || !"qishui".equals(station.platform)) break;
                    station.restartFeed();
                } catch (Exception ignored) {}
            }
            handler.post(() -> {
                if (radio != station || station.accountEpoch != api.sessionEpoch()) return;
                radioWaiting = false;
                for (JSONArray page : pages) {
                    for (int i=0;i<page.length();i++) { JSONObject item=page.optJSONObject(i); if(item!=null)station.buffer.offer(item,false); }
                }
                JSONObject next = radioPaused ? null : station.buffer.next();
                if (next == null && !radioPaused) {
                    // A provider can return the same picks (e.g. a public chart). Rotate them, except the current/rejected song.
                    for (JSONArray page : pages) {
                        for (int i=0;i<page.length();i++) { JSONObject item=page.optJSONObject(i); if(item!=null)station.buffer.offer(item,true); }
                    }
                    next = station.buffer.next();
                }
                if (next != null) playRadioTrack(next);
                else {
                    loading = false;
                    if (!radioPaused) error = "暂未取得下一首，点击下一首重试";
                    releaseTransitionWakeLock();
                    showNotification(); changed();
                }
            });
        });
    }

    private JSONArray radioPage(RadioStation station) throws Exception {
        if (station.style != null) throw new IllegalStateException("独立单曲漫游");
        switch (station.platform) {
            case "qishui":
                JSONObject state = new JSONObject();
                try {
                    JSONArray page = extraAuth.fetchQishuiRadioPage(station.sceneMode, station.sceneId, station.startedAt,
                                                                   station.requests, station.cursor, station.played, state);
                    station.requests++;
                    station.cursor = state.optString("cursor");
                    if (page.length() == 0 || !state.optBoolean("more",true)) station.restartFeed();
                    return page;
                } catch (Exception error) {
                    station.restartFeed();
                    throw error;
                }
            case "qq": return qqAuth.fetchFM().optJSONArray("data");
            case "kugou":
            case "bodian":
            case "spotify":
            case "applemusic":
                try {
                    JSONArray preferred = extraAuth.fetchFM(station.platform);
                    if (preferred != null && preferred.length() > 0) return preferred;
                } catch (Exception ignored) {}
                JSONArray charts = extraAuth.fetchExplore("排行榜", 0, null, station.platform).optJSONArray("playlists");
                JSONObject first = charts == null ? null : charts.optJSONObject(0);
                return first == null ? null : extraAuth.fetchPlaylistDetail(first.optString("id"), true, "", "", 0, station.platform)
                    .optJSONArray("tracks");
            default:
                JSONObject result = null;
                try {
                    if (api.loggedIn()) result = api.request("/v1/radio/get", new JSONObject(), station.accountEpoch);
                    else {
                        for (PlaybackSources.Account account : api.savedPlaybackAccounts()) {
                            if (!AccountSessionHealth.isExpired(this, "netease", account.id())) {
                                result = api.requestAs(Long.parseLong(account.id()), "/v1/radio/get", new JSONObject());
                                break;
                            }
                        }
                    }
                } catch (Exception ignored) {}
                JSONArray songs = result == null ? null : result.optJSONArray("data");
                if (songs != null && songs.length() > 0) return songs;
                JSONObject publicChart = api.request("/v6/playlist/detail",
                    new JSONObject().put("id",19723756).put("n",30).put("s",0), station.accountEpoch).optJSONObject("playlist");
                return publicChart == null ? null : publicChart.optJSONArray("tracks");
        }
    }

    static JSONObject normalizeRadioTrack(JSONObject raw, String platform) throws JSONException {
        JSONObject song = raw.optJSONObject("simpleSong");
        if (song == null) song = raw.optJSONObject("song");
        if (song == null) song = raw;
        if (!"netease".equals(platform)) return song;
        return radioSongMetadata(song,platform);
    }

    static JSONObject radioSongMetadata(JSONObject song,String platform) throws JSONException {
        JSONObject album = song.optJSONObject("al");
        if (album == null) album = song.optJSONObject("album");
        JSONArray artists = song.optJSONArray("ar");
        if (artists == null) artists = song.optJSONArray("artists");
        List<String> names = new ArrayList<>();
        if (artists != null) for (int i=0;i<artists.length();i++) {
            JSONObject artist = artists.optJSONObject(i);
            if (artist != null && !artist.optString("name").isEmpty()) names.add(artist.optString("name"));
        }
        return song.put("platform", platform).put("cover", album == null ? "" : album.optString("picUrl"))
                   .put("artist", String.join(" / ", names)).put("duration", song.optLong("dt",song.optLong("duration")));
    }

    private void playRadioTrack(JSONObject track) {
        radioAdvanceOnResume = false;
        queue = new JSONArray().put(track);
        index = 0;
        load();
    }

    private void previousRadio() {
        RadioStation station = radio;
        if (station == null || radioWaiting) return;
        if (station.history.isEmpty()) { seek(0); return; }
        JSONObject prev = station.history.remove(station.history.size() - 1);
        JSONObject currentTrack = queue.optJSONObject(index);
        if (currentTrack != null && currentTrack.optLong("id", 0) != prev.optLong("id", 0)) {
            station.buffer.inserted.add(0, currentTrack);
        }
        playRadioTrack(prev);
    }

    void next(int direction, boolean ended) {
        if(ended&&direction>0&&promoteMix())return;
        cancelMix();
        if (radio != null) {
            if (direction < 0) { previousRadio(); return; }
            nextRadio(false);
            return;
        }
        if(queue.length()==0)return;
        if (ended && repeatsCurrentPass()) {
            if (repeatPassesLeft > 1) repeatPassesLeft--;
            seek(0);
            resume();
            persist();
            return;
        }
        finishCountedRepeat();
        index = queueStep(index, direction);
        load();
    }

    private boolean acquirePlaybackFocus() {
        return allowConcurrentPlayback ||
            audio.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED;
    }

    void setConcurrentPlayback(boolean enabled) {
        if (allowConcurrentPlayback == enabled) return;
        allowConcurrentPlayback = enabled;
        resumeAfterFocus = false;
        ducked = false;
        applyVolume();
        if (enabled) {
            audio.abandonAudioFocusRequest(focus);
        } else if (player != null && player.getPlayWhenReady() && !acquirePlaybackFocus()) {
            pause();
            error = "其他应用正在使用音频";
            changed();
        }
    }

    /** 统一出口：把当前音量状态应用到播放器（新建播放器 / 恢复播放 / 焦点变化都要走这里）。 */
    private void applyVolume() {
        ExoPlayer target = player;
        if (target != null) target.setVolume(gain());
    }

    void resume() {
        pausedByUser = false;
        if (radio != null) {
            radioPaused = false;
            if (radioWaiting) return;
            if (radioAdvanceOnResume || (!loading && (player == null || player.getPlaybackState() == Player.STATE_ENDED))) {
                nextRadio(false);
                return;
            }
        }
        if(player==null) {if(!loading && queue.length()>0)load(lastPositionMs,false);return;}
        if(!acquirePlaybackFocus()){error="其他应用正在使用音频";changed();return;}
        applyVolume();   // 用户点播放就说明要听，若之前被压低过，这里一并恢复
        player.setPlayWhenReady(true);
        DlnaCastService.get().onPlayingChanged(true);
        error="";
        updateSnapshot();
        showNotification();
        changed();
    }

    void clearForAccountChange() { host.clearAccount(); }

    private void resetDeck() {
        finishCountedRepeat();
        generation++;
        radio = null;
        radioWaiting = false;
        releasePlayer();
        queue = new JSONArray();
        index = 0;
        loading = false;
        prepared = false;
        lastPlaying = false;
        lastPositionMs = 0;
        lastDurationMs = 0;
        resumeAfterFocus = false;
        sleepAt = 0;
        error = "";
        servedQuality = "";
        servedPlatform = "";
        servedSourcePlatform = "";
        borrowedPlatform = false;
        playedLocal = false;
        persist();
        changed();
        handler.removeCallbacks(tick);
    }

    void pause() {
        if (!host.started) return;
        pausedByUser = true;
        cancelMix();
        if (radio != null) radioPaused = true;
        if (player != null) player.setPlayWhenReady(false);
        DlnaCastService.get().onPlayingChanged(false);
        updateSnapshot();
        // 用户主动暂停要立刻落盘：定时落盘只在播放中跑，否则强停后读到的还是「正在播」，
        // 冷启动就会误续播。这里一并把暂停时刻的进度写进去。
        persist();
        showNotification();
        changed();
    }

    void seek(long pos) {
        cancelMix();
        if (player == null && !loading) lastPositionMs = Math.max(0,pos);
        if (player != null) {
            long dur = player.getDuration();
            long target = dur > 0 ? Math.max(0, Math.min(pos, dur)) : Math.max(0, pos);
            player.seekTo(target);
            DlnaCastService.get().onSeeked(target);
            LyriconBridge.get(host).seekTo(target);
            retryMix=0;
            updateMix(target);
            lastPositionMs = target;
            lastSnapshotAtMs = SystemClock.elapsedRealtime();
            if (session != null) updateSession();
        }
        changed();
    }

    boolean isPlaying() {
        if (Looper.myLooper() == Looper.getMainLooper() && player != null) {
            return player.isPlaying();
        }
        return lastPlaying;
    }

    private void updateSnapshot() {
        if (Looper.myLooper() != Looper.getMainLooper()) return;
        if (player != null && prepared) {
            long dur = player.getDuration();
            long validDur = dur != C.TIME_UNSET && dur > 0 ? dur : 0;
            long pos = Math.max(0, player.getCurrentPosition());
            if (validDur > 0 && pos > validDur) pos = validDur;
            lastPositionMs = pos;
            lastDurationMs = validDur;
            lastPlaying = player.isPlaying();
        } else {
            lastPlaying = false;
        }
        lastSnapshotAtMs = SystemClock.elapsedRealtime();
        if (lastPlaying && radio!=null && radio.style!=null && !radio.buffer.playingInsertion()) {
            radio.style.didPlay(queue.optJSONObject(index));
        }
        if (durationReporter != null) {
            JSONObject curTrack = queue.optJSONObject(index);
            durationReporter.onPlayingChanged(lastPlaying, curTrack, lastDurationMs / 1000.0, lastPositionMs / 1000.0);
            if (lastPlaying) durationReporter.onProgressUpdated(lastPositionMs / 1000.0);
        }
    }

    private long currentPositionMs() {
        if (Looper.myLooper() == Looper.getMainLooper() && player != null && prepared) {
            long pos = Math.max(0, player.getCurrentPosition());
            long dur = player.getDuration();
            if (dur != C.TIME_UNSET && dur > 0 && pos > dur) pos = dur;
            return pos;
        }
        if (!prepared) return lastPositionMs;
        long pos = lastPositionMs;
        if (lastPlaying) {
            long delta = Math.max(0, SystemClock.elapsedRealtime() - lastSnapshotAtMs);
            pos += delta;
            long dur = lastDurationMs;
            if (dur > 0 && pos > dur) pos = dur;
        }
        return pos;
    }

    private long currentDurationMs() {
        if (Looper.myLooper() == Looper.getMainLooper() && player != null && prepared) {
            long dur = player.getDuration();
            return dur != C.TIME_UNSET && dur > 0 ? dur : 0;
        }
        return lastDurationMs;
    }

    /** 当前这首实际用的档位（如 exhigh / lossless / hires）。 */
    volatile String servedQuality = "";
    /** 实际提供音源的平台；borrowed=true 表示这一路是「借」了别的平台或跨平台搜索源。 */
    volatile String servedPlatform = "";
    /** 自定义音源命中的底层平台代号（wy / tx / kg / kw）。 */
    volatile String servedSourcePlatform = "";
    volatile boolean borrowedPlatform = false;
    /** 当前是否正在播放本地离线下载文件。 */
    volatile boolean playedLocal = false;
    private String lastMetadataKey = "";

    JSONObject phoneState() {
        JSONObject state = state();
        try {
            state.put("carConnected", carBrowser != null);
            if (carBrowser != null) state.put("carFavorite", carBrowser.favoriteChange);
            state.put("shuffleOrder", playbackOrder());
            state.put("deck",slot).put("dual",host.dual).put("mainDeck",host.mainSlot)
                .put("level",level).put("deckPlaying",wantsPlay()).put("live",true);
            if (host.dual) {
                Engine other = host.other();
                JSONObject peer = other.state();
                peer.remove("queue");
                peer.put("track",other.queue.optJSONObject(other.index)).put("level",other.level)
                    .put("deck",other.slot).put("deckPlaying",other.wantsPlay());
                state.put("peer",peer);
            } else state.put("peer", JSONObject.NULL);
        } catch (JSONException ignored) {}
        return state;
    }

    JSONObject state() {
        JSONObject s=new JSONObject();
        RadioStation station = radio;
        JSONArray visible = queue;
        if (station != null && queue.length() > 0 && !station.buffer.inserted.isEmpty()) {
            visible = new JSONArray().put(queue.optJSONObject(index));
            for (JSONObject item : station.buffer.inserted) visible.put(item);
        }
        boolean isStyleRadio = station != null && station.style != null;
        boolean isPersonalFM = station != null && station.style == null;
        try { s.put("queue",visible).put("index",index).put("radioInserted",station != null && station.buffer.playingInsertion())
            .put("fm",isPersonalFM).put("liveRadio",isPersonalFM).put("styleRadio",isStyleRadio)
            .put("radioPrev", (station != null && !station.history.isEmpty()) ? station.history.get(station.history.size() - 1) : JSONObject.NULL)
            .put("radioPlatform",isPersonalFM ? radio.platform : "").put("radioScene",isPersonalFM ? radio.sceneMode : "")
            .put("playing",isPlaying()).put("loading",loading).put("error",error).put("mode",mode).put("repeatPassesLeft",repeatPassesLeft).put("sleepAt",sleepAt).put("position",currentPositionMs()).put("duration",currentDurationMs()).put("quality",servedQuality).put("platform",servedPlatform).put("sourcePlatform",servedSourcePlatform).put("borrowed",borrowedPlatform).put("local",playedLocal); } catch(Exception ignored){}
        return s;
    }

    void persist() {
        int pos = (int) currentPositionMs();
        // 「playing」是冷启动自动续播的唯一依据：暂停会立刻落盘一次（false），
        // 被系统杀掉/强停则停在最后一次 3 秒定时落盘上（true）。
        getSharedPreferences(stateName(slot),MODE_PRIVATE).edit().putString("queue",queue.toString()).putInt("index",index).putString("mode",mode).putInt("repeatPassesLeft",repeatPassesLeft).putInt("position",pos).putBoolean("playing",isPlaying())
            .putString("styleSeed", radio == null || radio.style == null ? null : radio.style.seedJSON)
            .putString("lastUrl",lastPlayedUrl == null ? "" : lastPlayedUrl).putString("lastUrlMime",lastPlayedMime == null ? "" : lastPlayedMime)
            .putString("lastUrlCacheKey",lastPlayedCacheKey == null ? "" : lastPlayedCacheKey)
            .putString("lastUrlQuality",lastPlayedQuality == null ? "" : lastPlayedQuality)
            .putLong("lastUrlId",lastPlayedTrackId).apply();
    }

    void changed() {
        sendBroadcast(new Intent(EVENT).setPackage(getPackageName()));
        if (carBrowser != null) {
            carBrowser.queueChanged();
            if (Looper.myLooper() == handler.getLooper()) updateSession();
            else handler.post(this::updateSession);
        }
    }

    final Runnable tick=new Runnable(){
        public void run(){
            if(sleepAt>0&&System.currentTimeMillis()>=sleepAt){sleepAt=0;pause();}
            updateSnapshot();
            if(isPlaying()){
                updateSession();
                if(System.currentTimeMillis()-lastPersistAt>3000){lastPersistAt=System.currentTimeMillis();persist();}
            }
            updateMix();
            handler.postDelayed(this,250);
        }
    };

    private static String extractCoverUrl(JSONObject t) {
        if (t == null) return "";
        String[] candidates = {
            t.optString("cover", ""),
            t.optString("coverUrl", ""),
            t.optJSONObject("album") != null ? t.optJSONObject("album").optString("picUrl", "") : "",
            t.optJSONObject("al") != null ? t.optJSONObject("al").optString("picUrl", "") : "",
            t.optString("picUrl", "")
        };
        for (String c : candidates) {
            if (c != null) {
                String trimmed = c.trim();
                if (!trimmed.isEmpty()) return trimmed;
            }
        }
        return "";
    }

    private static String extractAlbumName(JSONObject t) {
        if (t == null) return "";
        JSONObject album = t.optJSONObject("album");
        if (album != null) {
            String name = album.optString("name", "").trim();
            if (!name.isEmpty()) return name;
        }
        JSONObject al = t.optJSONObject("al");
        if (al != null) {
            String name = al.optString("name", "").trim();
            if (!name.isEmpty()) return name;
        }
        return t.optString("albumName", "").trim();
    }

    private static Bitmap decodeBoundedBitmap(byte[] data, String filePath, int maxDim) {
        BitmapFactory.Options o = new BitmapFactory.Options();
        o.inJustDecodeBounds = true;
        if (filePath != null) BitmapFactory.decodeFile(filePath, o);
        else BitmapFactory.decodeByteArray(data, 0, data.length, o);
        int max = Math.max(o.outWidth, o.outHeight);
        if (max <= 0) return null;
        o.inJustDecodeBounds = false;
        o.inSampleSize = 1;
        while (max / o.inSampleSize > maxDim) o.inSampleSize *= 2;
        Bitmap bmp = filePath != null
            ? BitmapFactory.decodeFile(filePath, o)
            : BitmapFactory.decodeByteArray(data, 0, data.length, o);
        if (bmp == null) return null;
        int w = bmp.getWidth(), h = bmp.getHeight();
        int curMax = Math.max(w, h);
        if (curMax > maxDim) {
            float ratio = (float) maxDim / (float) curMax;
            int nw = Math.max(1, Math.round(w * ratio));
            int nh = Math.max(1, Math.round(h * ratio));
            Bitmap scaled = Bitmap.createScaledBitmap(bmp, nw, nh, true);
            if (scaled != bmp) bmp.recycle();
            return scaled;
        }
        return bmp;
    }

    private static Bitmap fetchHttpArtwork(String targetUrl) throws IOException {
        java.net.URL url = new java.net.URL(targetUrl);
        java.net.HttpURLConnection c = (java.net.HttpURLConnection) url.openConnection();
        c.setInstanceFollowRedirects(true);
        c.setConnectTimeout(6000);
        c.setReadTimeout(9000);
        c.setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36");
        String host = url.getHost() == null ? "" : url.getHost().toLowerCase();
        if (host.contains("126.net") || host.contains("music.163.com")) {
            c.setRequestProperty("Referer", "https://music.163.com/");
        } else if (host.contains("gtimg.cn") || host.contains("qq.com")) {
            c.setRequestProperty("Referer", "https://y.qq.com/");
        }
        try (InputStream in = c.getInputStream()) {
            ByteArrayOutputStream buf = new ByteArrayOutputStream();
            byte[] chunk = new byte[8192];
            int total = 0;
            int n;
            while ((n = in.read(chunk)) != -1) {
                total += n;
                if (total > 10 * 1024 * 1024) return null;
                buf.write(chunk, 0, n);
            }
            byte[] data = buf.toByteArray();
            return decodeBoundedBitmap(data, null, 512);
        } finally {
            c.disconnect();
        }
    }

    private static Bitmap loadArtworkBitmap(String rawUrl) {
        if (rawUrl == null || rawUrl.isEmpty()) return null;
        try {
            if (rawUrl.startsWith("file://") || rawUrl.startsWith("/")) {
                String path = rawUrl.startsWith("file://") ? Uri.parse(rawUrl).getPath() : rawUrl;
                return path == null || path.isEmpty() ? null : decodeBoundedBitmap(null, path, 512);
            }
            if (rawUrl.startsWith("http://") || rawUrl.startsWith("https://")) {
                String httpsUrl = rawUrl.replaceFirst("^http://", "https://");
                try {
                    Bitmap bmp = fetchHttpArtwork(httpsUrl);
                    if (bmp != null) return bmp;
                } catch (Exception ignored) {}
                if (!httpsUrl.equals(rawUrl)) {
                    try {
                        return fetchHttpArtwork(rawUrl);
                    } catch (Exception ignored) {}
                }
            }
        } catch (Exception ignored) {}
        return null;
    }

    private Bitmap currentTrackArtwork(JSONObject t) {
        String url = extractCoverUrl(t);
        if (url.isEmpty()) return null;
        Bitmap cached;
        synchronized (artworkCache) {
            cached = artworkCache.get(url);
        }
        if (cached != null && !cached.isRecycled()) {
            artworkUrl = url;
            artworkBitmap = cached;
            return cached;
        }
        if (url.equals(artworkUrl) && artworkBitmap != null && !artworkBitmap.isRecycled()) {
            return artworkBitmap;
        }
        if (!url.equals(artworkRequestedUrl) && !artworkWorker.isShutdown()) {
            artworkRequestedUrl = url;
            try {
                artworkWorker.submit(() -> {
                    Bitmap loaded = loadArtworkBitmap(url);
                    if (loaded == null) return;
                    synchronized (artworkCache) {
                        artworkCache.put(url, loaded);
                    }
                    handler.post(() -> {
                        if (isDestroyedCurrent()) return;
                        if (!url.equals(extractCoverUrl(queue.optJSONObject(index)))) return;
                        artworkUrl = url;
                        artworkBitmap = loaded;
                        lastMetadataKey = "";
                        showNotification();
                    });
                });
            } catch (RejectedExecutionException ignored) {}
        }
        return null;
    }

    private boolean isDestroyedCurrent() {
        return host.destroyed || !host.started;
    }

    void updateSession() {
        if (host.selected != this || session == null) return;
        long actions=PlaybackState.ACTION_PLAY|PlaybackState.ACTION_PAUSE|PlaybackState.ACTION_PLAY_PAUSE|PlaybackState.ACTION_SKIP_TO_NEXT|PlaybackState.ACTION_SKIP_TO_PREVIOUS|PlaybackState.ACTION_SEEK_TO;
        if (carBrowser != null) actions |= PlaybackState.ACTION_PLAY_FROM_MEDIA_ID;
        // Publish duration before state for controllers that read metadata on state changes.
        long dur=currentDurationMs();
        JSONObject t=queue.optJSONObject(index);
        if(t!=null){
            if (dur <= 0) dur = t.optLong("duration");
            if (dur <= 0) dur = Math.max(0L, t.optLong("dt"));
            String mediaId = t.optString("platform") + ":" + t.optString("id");
            String coverUrl=extractCoverUrl(t);
            String albumName=extractAlbumName(t);
            Bitmap art=currentTrackArtwork(t);
            String lyric = carBrowser == null ? "" : carBrowser.lyricTitle(t, currentPositionMs());
            int sep = lyric.indexOf(31);
            boolean third = sep >= 0 && lyric.length() > sep + 1 && lyric.charAt(sep + 1) == 30;
            String mainLine = sep < 0 ? lyric : lyric.substring(0, sep);
            String subLine = lyric.isEmpty() ? t.optString("artist")
                : sep >= 0 && !third ? lyric.substring(sep + 1) : t.optString("name") + " · " + t.optString("artist");
            String metaKey=lyric+"|"+mediaId+"|"+t.optString("name")+"|"+t.optString("artist")+"|"+albumName+"|"+dur+"|"+(art!=null?"1":"0")+"|"+coverUrl;
            if(!metaKey.equals(lastMetadataKey)){
                lastMetadataKey=metaKey;
                MediaMetadata.Builder meta=new MediaMetadata.Builder()
                    .putString(MediaMetadata.METADATA_KEY_MEDIA_ID, mediaId)
                    .putString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE, lyric.isEmpty() ? t.optString("name") : mainLine)
                    .putString(MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE, subLine)
                    .putString(MediaMetadata.METADATA_KEY_TITLE, lyric.isEmpty() ? t.optString("name") : mainLine)
                    .putString(MediaMetadata.METADATA_KEY_ARTIST, subLine)
                    .putLong(MediaMetadata.METADATA_KEY_DURATION,dur);
                if (third) meta.putString(MediaMetadata.METADATA_KEY_DISPLAY_DESCRIPTION, lyric.substring(sep + 2));
                if(!albumName.isEmpty())meta.putString(MediaMetadata.METADATA_KEY_ALBUM,albumName);
                if(art!=null){
                    meta.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART,art)
                        .putBitmap(MediaMetadata.METADATA_KEY_ART,art)
                        .putBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON,art);
                }
                if(coverUrl.startsWith("http://")||coverUrl.startsWith("https://")){
                    meta.putString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI,coverUrl)
                        .putString(MediaMetadata.METADATA_KEY_ART_URI,coverUrl);
                }
                session.setMetadata(meta.build());
            }
        }
        if (t == null && !lastMetadataKey.isEmpty()) {
            session.setMetadata(null);
            lastMetadataKey = "";
        }
        boolean playing=isPlaying();
        long position=Math.max(0L,currentPositionMs());
        if (carBrowser != null && t != null) actions |= PlaybackState.ACTION_SKIP_TO_QUEUE_ITEM;
        PlaybackState.Builder stateBuilder = new PlaybackState.Builder().setActions(actions);
        publishCarQueue(stateBuilder, t);
        PlaybackState pbState = stateBuilder
            .setState(playing?PlaybackState.STATE_PLAYING:PlaybackState.STATE_PAUSED,
                position,playing?1f:0f,SystemClock.elapsedRealtime()).build();
        session.setPlaybackState(pbState);
        if (t == null) {
            LyriconBridge.get(host).clear();
        } else {
            LyriconBridge.get(host).updatePlayback(pbState, playing, position);
        }
        // Controllers querying a newly active session must see metadata and actions together.
        if (session.isActive() != (t != null)) session.setActive(t != null);
    }

    void showNotification() {
        if(session==null || host.selected != this || !host.started)return;
        updateSession(); JSONObject t=queue.optJSONObject(index);
        Bitmap art=t==null?null:currentTrackArtwork(t);
        boolean playing = isPlaying();
        // Some lock screens render MediaStyle actions directly instead of PlaybackState.
        Notification.Builder nb = new Notification.Builder(this, "playback")
            .setSmallIcon(R.drawable.ic_music)
            .setCategory(Notification.CATEGORY_TRANSPORT)
            .setContentTitle(t == null ? "Antunes" : t.optString("name"))
            .setContentText(t == null ? "" : t.optString("artist"))
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setOngoing(playing)
            .setOnlyAlertOnce(true)
            .setContentIntent(openPlayer)
            .addAction(mediaAction(R.drawable.ic_media_previous, (radio != null && radio.style == null) ? "不喜欢，换一首" : "上一首",
                (radio != null && radio.style == null) ? "radioTrash" : "previous", 1))
            .addAction(mediaAction(playing ? R.drawable.ic_media_pause : R.drawable.ic_media_play,
                playing ? "暂停" : "播放", "toggle", 2))
            .addAction(mediaAction(R.drawable.ic_media_next, "下一首", "next", 3))
            .setStyle(new Notification.MediaStyle().setMediaSession(session.getSessionToken())
                .setShowActionsInCompactView(0, 1, 2));
        if(art!=null)nb.setLargeIcon(art);
        host.startForeground(1,nb.build());
    }

    private Notification.Action mediaAction(int drawable, String label, String action, int id) {
        return new Notification.Action.Builder(Icon.createWithResource(this, drawable),
            label, pending(action, id)).build();
    }

    PendingIntent pending(String action,int id){return PendingIntent.getService(this,id,new Intent(this,PlaybackService.class).putExtra("action",action),PendingIntent.FLAG_IMMUTABLE|PendingIntent.FLAG_UPDATE_CURRENT);}

    private Equalizer buildEqualizer(ExoPlayer target, boolean reportError) {
        if (target == null) return null;
        android.content.SharedPreferences p = getSharedPreferences("player", MODE_PRIVATE);
        if (!p.getBoolean("eqEnabled", false)) return null;
        int sessionId = target.getAudioSessionId();
        if (sessionId == C.AUDIO_SESSION_ID_UNSET || sessionId == 0) return null;
        try {
            Equalizer eq = new Equalizer(0, sessionId);
            JSONArray levels = new JSONArray(p.getString("eq", "[]"));
            short[] range = eq.getBandLevelRange();
            for (short b = 0; b < eq.getNumberOfBands(); b++) {
                double frequency = eq.getCenterFreq(b) / 1000.0;
                double[] centers = {31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000};
                int nearest = 0;
                for (int i = 1; i < centers.length; i++) {
                    if (Math.abs(Math.log(frequency / centers[i])) < Math.abs(Math.log(frequency / centers[nearest]))) nearest = i;
                }
                int db = levels.optInt(nearest, 0) * 100;
                eq.setBandLevel(b, (short) Math.max(range[0], Math.min(range[1], db)));
            }
            eq.setEnabled(true);
            return eq;
        } catch (Exception e) {
            if (reportError) {
                error = "当前设备不支持音效处理";
                changed();
            }
            return null;
        }
    }

    void applyEQ(){
        if (equalizer != null) { equalizer.release(); equalizer = null; }
        if (player == null || !prepared) return;
        equalizer = buildEqualizer(player, true);
    }

    private final List<Runnable> pendingCleanups = new ArrayList<>();
    private void retireOutgoing(ExoPlayer oldPlayer, Equalizer oldEq, CustomAudioFiles.Lease oldLease) {
        if (oldPlayer == null && oldEq == null && oldLease == null) return;
        final Runnable[] box = new Runnable[1];
        Runnable cleanup = () -> {
            pendingCleanups.remove(box[0]);
            if (oldEq != null) { try { oldEq.release(); } catch (Exception ignored) {} }
            if (oldPlayer != null) {
                try { oldPlayer.stop(); oldPlayer.release(); } catch (Exception ignored) {}
            }
            if (oldLease != null) { try { oldLease.close(); } catch (Exception ignored) {} }
        };
        box[0] = cleanup;
        pendingCleanups.add(cleanup);
        handler.postDelayed(cleanup, 180);
    }

    void releasePlayer(){
        cancelMix();retryMix=0;
        if(equalizer!=null){equalizer.release();equalizer=null;}
        if(player!=null){player.release();player=null;}
        if(customPlaybackFile!=null){customPlaybackFile.close();customPlaybackFile=null;}
        prepared=false;
        lastPlaying=false;
    }

    private boolean disconnected() {
        ConnectivityManager cm = getSystemService(ConnectivityManager.class);
        if (cm == null) return false;
        Network active = cm.getActiveNetwork();
        if (active == null) return true;
        NetworkCapabilities caps = cm.getNetworkCapabilities(active);
        return caps != null && !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED);
    }

    static boolean isCellularNetwork(Context ctx) {
        try {
            ConnectivityManager cm = (ConnectivityManager) ctx.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm == null) return false;
            Network active = cm.getActiveNetwork();
            if (active == null) return false;
            NetworkCapabilities caps = cm.getNetworkCapabilities(active);
            if (caps == null) return false;
            return caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                    && !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                    && !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET);
        } catch (Exception ignored) {
            return false;
        }
    }

    static String effectivePlaybackQuality(Context ctx) {
        SharedPreferences p = ctx.getSharedPreferences("player", MODE_PRIVATE);
        String fallback = p.getString("quality", "exhigh");
        return p.getString(isCellularNetwork(ctx) ? "qualityCellular" : "qualityWifi", fallback);
    }

    void dispose(){
        radio = null;
        radioWorker.shutdownNow();
        mixWorker.shutdownNow();
        artworkWorker.shutdownNow();
        // A browse-only bind must not overwrite the last phone queue.
        if (host.started) persist();
        generation++;
        handler.removeCallbacksAndMessages(null);
        for (Runnable r : new ArrayList<>(pendingCleanups)) r.run();
        pendingCleanups.clear();
        releaseTransitionWakeLock();
        releasePlayer();
        worker.shutdownNow();
        if (slot == 0) {
            if(session!=null)session.release();
            if(audio!=null&&focus!=null)audio.abandonAudioFocusRequest(focus);
            try{unregisterReceiver(noisy);}catch(Exception ignored){}
        }
    }

    private ExoPlayer makeDeck(String url,boolean isLocal,String mimeType,String referer,String cookie,String cacheKey,boolean alternate) {
            DataSource.Factory dsFactory;
            if (isLocal) {
                dsFactory = new DefaultDataSource.Factory(this);
            } else {
                DefaultHttpDataSource.Factory httpFactory = new DefaultHttpDataSource.Factory()
                    .setAllowCrossProtocolRedirects(true)
                    .setConnectTimeoutMs(15000)
                    .setReadTimeoutMs(30000);
                Map<String, String> headers = new HashMap<>();
                if (servedSourcePlatform != null && !servedSourcePlatform.isEmpty()) {
                    headers.put("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36");
                }
                if (referer != null && !referer.isEmpty()) headers.put("Referer", referer);
                if (cookie != null && !cookie.isEmpty()) headers.put("Cookie", cookie);
                if (!headers.isEmpty()) httpFactory.setDefaultRequestProperties(headers);
                dsFactory = alternate ? httpFactory : new CacheDataSource.Factory()
                    .setCache(sharedCache(this))
                    .setUpstreamDataSourceFactory(httpFactory)
                    .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR);
            }

            ExoPlayer exo = new ExoPlayer.Builder(this, ArtworkSpectrum.renderers(this))
                .setWakeMode(C.WAKE_MODE_NETWORK)
                .build();
            exo.setVolume(gain());
            // 帧精确跳转：确保无损/Hi-Res/母带 FLAC 在边下边播与任意 seek 时，声音与进度条、歌词严格对齐。
            exo.setSeekParameters(SeekParameters.EXACT);
            exo.setAudioAttributes(new androidx.media3.common.AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC).build(), false);

            MediaItem.Builder itemBuilder = new MediaItem.Builder().setUri(Uri.parse(url));
            if (mimeType != null && !mimeType.isEmpty()) itemBuilder.setMimeType(mimeType);
            if (cacheKey != null && !cacheKey.isEmpty()) itemBuilder.setCustomCacheKey(cacheKey);
            MediaSource source = new DefaultMediaSourceFactory(dsFactory).createMediaSource(itemBuilder.build());

            exo.setMediaSource(source);
            return exo;
    }
    private static final long PREFETCH_UNPLAYED_TTL_MS = 24L * 3600_000L;
    private volatile long lastPrefetchPurgeMs = 0L;

    private void recordPrefetchedKey(String cacheKey) {
        if (cacheKey == null || cacheKey.isEmpty()) return;
        getSharedPreferences("prefetch_expiry", MODE_PRIVATE).edit()
                .putLong(cacheKey, System.currentTimeMillis()).apply();
    }

    private void markPrefetchKeyPlayed(String cacheKey) {
        if (cacheKey == null || cacheKey.isEmpty()) return;
        SharedPreferences sp = getSharedPreferences("prefetch_expiry", MODE_PRIVATE);
        if (sp.contains(cacheKey)) sp.edit().remove(cacheKey).apply();
    }

    private void purgeExpiredPrefetchCache() {
        long now = System.currentTimeMillis();
        if (now - lastPrefetchPurgeMs < 60_000L) return;
        lastPrefetchPurgeMs = now;
        SharedPreferences sp = getSharedPreferences("prefetch_expiry", MODE_PRIVATE);
        Map<String, ?> all = sp.getAll();
        if (all == null || all.isEmpty()) return;
        List<String> expired = new ArrayList<>();
        for (Map.Entry<String, ?> entry : all.entrySet()) {
            if (entry.getValue() instanceof Long ts && now - ts >= PREFETCH_UNPLAYED_TTL_MS) {
                expired.add(entry.getKey());
            }
        }
        if (expired.isEmpty()) return;
        SharedPreferences.Editor editor = sp.edit();
        SimpleCache cache = sharedCache(Engine.this);
        for (String key : expired) {
            try { cache.removeResource(key); } catch (Exception ignored) {}
            editor.remove(key);
        }
        editor.apply();
    }

    void scheduleQueuePrefetch() {
        SharedPreferences playerPrefs = getSharedPreferences("player", MODE_PRIVATE);
        int preloadCount = Math.max(1, Math.min(10, playerPrefs.getInt("preload_count", 1)));
        boolean wifiOnly = playerPrefs.getBoolean("preload_wifi_only", true);
        final long pfGen = ++prefetchGeneration;
        Future<?> prev = prefetchFuture;
        if (prev != null) prev.cancel(true);
        prefetchWorker.execute(this::purgeExpiredPrefetchCache);
        // 默认 1 首（或开启「仅 Wi-Fi」且当前为移动数据）：仅保留最后 20 秒的 MixDeck 预加载，不做额外全量预缓存。
        if (preloadCount < 2 || (wifiOnly && isCellularNetwork(this))) {
            prefetchFuture = null;
            return;
        }
        final List<JSONObject> upcoming = new ArrayList<>();
        if (radio != null) {
            for (int i = 0; i < preloadCount; i++) {
                JSONObject item = radio.buffer.peek(i);
                if (item != null) upcoming.add(item);
            }
        } else if (queue != null && queue.length() > 1) {
            int len = queue.length();
            int limit = Math.min(preloadCount, len - 1);
            for (int step = 1; step <= limit; step++) {
                int targetIdx = (index + step) % len;
                JSONObject item = queue.optJSONObject(targetIdx);
                if (item != null) upcoming.add(item);
            }
        }
        if (upcoming.isEmpty()) {
            prefetchFuture = null;
            return;
        }
        final long submittedSession = api.sessionEpoch();
        final String owner = OfflineDownload.owner(api, qqAuth, extraAuth);
        final String quality = effectivePlaybackQuality(this);
        final String activePlat = activePlatform();
        final PlaybackSources sources = new PlaybackSources(this);
        final PlaybackSources.Mode sourceMode = sources.mode();
        prefetchFuture = prefetchWorker.submit(() -> {
            SimpleCache cache = sharedCache(Engine.this);
            for (JSONObject song : upcoming) {
                if (pfGen != prefetchGeneration || Thread.currentThread().isInterrupted()) return;
                if (submittedSession != api.sessionEpoch()) return;
                if (wifiOnly && isCellularNetwork(Engine.this)) return;
                try {
                    if (preferLocal() ? localCopy(song, owner, null, true, false) != null : downloaded(song, owner) != null) continue;
                    String origin = PlaybackSources.originalPlatform(song);
                    String originalID = "" + song.optLong("id");
                    String cacheKey = ("netease".equals(origin) ? "ne" : origin) + "_" + originalID;
                    long totalLen = ContentMetadata.getContentLength(cache.getContentMetadata(cacheKey));
                    if (totalLen > 0 && cache.getCachedBytes(cacheKey, 0, totalLen) >= totalLen) continue;
                    boolean follows = PlaybackSources.followsActiveOfficial(song, sourceMode, !"guest".equals(owner));
                    boolean cross = follows && !activePlat.equals(origin);
                    JSONObject official = song;
                    if (cross && sourceMode.allowsOfficial()) {
                        try { official = PlaybackSources.matchActiveOfficial(song, activePlat, submittedSession, api, qqAuth, extraAuth); }
                        catch (Exception ignored) { official = null; }
                    }
                    PreparedAudio audio = null;
                    if (sourceMode.allowsOfficial() && official != null) {
                        try {
                            PreparedAudio v = resolveOfficial(song, sources, sourceMode, submittedSession, official, origin,
                                    quality, null, activePlat, cross, follows, owner);
                            if (v != null && !v.preview() && !v.local()) audio = v;
                        } catch (Exception ignored) {}
                    }
                    if (audio == null || audio.url() == null || audio.url().isEmpty()) continue;
                    if (pfGen != prefetchGeneration || Thread.currentThread().isInterrupted()) return;
                    DefaultHttpDataSource.Factory httpFactory = new DefaultHttpDataSource.Factory()
                            .setConnectTimeoutMs(15_000).setReadTimeoutMs(20_000)
                            .setAllowCrossProtocolRedirects(true)
                            .setUserAgent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/17.0 Safari/605.1.15");
                    Map<String, String> headers = new HashMap<>();
                    if (audio.referer() != null && !audio.referer().isEmpty()) headers.put("Referer", audio.referer());
                    if (audio.cookie() != null && !audio.cookie().isEmpty()) headers.put("Cookie", audio.cookie());
                    if (!headers.isEmpty()) httpFactory.setDefaultRequestProperties(headers);
                    CacheDataSource cacheDataSource = new CacheDataSource.Factory()
                            .setCache(cache)
                            .setUpstreamDataSourceFactory(httpFactory)
                            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
                            .createDataSourceForDownloading();
                    String resolvedKey = audio.cacheKey() != null && !audio.cacheKey().isEmpty() ? audio.cacheKey() : cacheKey;
                    DataSpec spec = new DataSpec.Builder()
                            .setUri(Uri.parse(audio.url()))
                            .setKey(resolvedKey)
                            .build();
                    CacheWriter writer = new CacheWriter(cacheDataSource, spec, null, null);
                    writer.cache();
                    recordPrefetchedKey(resolvedKey);
                } catch (Exception ignored) {}
            }
        });
    }

    private void listenDeck(ExoPlayer exo,long token,long initialSeekMs,boolean alternate) {
            exo.addListener(new Player.Listener() {
                @Override public void onTimelineChanged(androidx.media3.common.Timeline timeline, int reason) {
                    if (exo != player || token != generation || !prepared || session == null) return;
                    // A seekable timeline can arrive after READY, including while paused.
                    if (exo.getDuration() > 0 && exo.getDuration() != lastDurationMs) {
                        updateSnapshot();
                        updateSession();
                    }
                }

                @Override public void onPlaybackStateChanged(int playbackState) {
                    if (exo != player || token != generation) return;
                    if (playbackState == Player.STATE_READY) {
                        if (radio != null) radioFailures = 0;
                        boolean firstReady = !prepared;
                        boolean isAltStream = alternate || borrowedPlatform
                                || (servedSourcePlatform != null && !servedSourcePlatform.isEmpty());
                        if (firstReady && isAltStream && !playedLocal && !pendingPreparedPreview) {
                            JSONObject curTrack = queue.optJSONObject(index);
                            long actualDurMs = exo.getDuration();
                            long expectedDurMs = CustomSourceManager.sourceDurationMs(curTrack);
                            long trackId = curTrack != null ? curTrack.optLong("id", Long.MIN_VALUE) : Long.MIN_VALUE;
                            if (actualDurMs != C.TIME_UNSET && actualDurMs > 0
                                    && CustomSourceManager.isDurationMismatch(actualDurMs / 1000.0, expectedDurMs / 1000.0)) {
                                if (durationRejectTrackId != trackId) {
                                    durationRejectTrackId = trackId;
                                    load(Math.max(initialSeekMs, currentPositionMs()), true, true, null);
                                    return;
                                }
                                prepared = false;
                                loading = false;
                                releaseTransitionWakeLock();
                                releasePlayer();
                                error = "音源返回媒体时长不符（疑似广告或试听片段）";
                                updateSnapshot();
                                showNotification();
                                changed();
                                return;
                            }
                        }
                        prepared = true;
                        loading = false;
                        releaseTransitionWakeLock();
                        if (firstReady) {
                            applyEQ();
                            if (initialSeekMs > 0) {
                                exo.seekTo(initialSeekMs);
                            }
                            scheduleQueuePrefetch();
                        }
                        updateSnapshot();
                        if (firstReady && durationReporter != null) {
                            durationReporter.onTrackRestarted(queue.optJSONObject(index), lastDurationMs / 1000.0, lastPlaying);
                        }
                        showNotification();
                        changed();
                    } else if (playbackState == Player.STATE_BUFFERING) {
                        loading = true;
                        updateSnapshot();
                        changed();
                    } else if (playbackState == Player.STATE_ENDED) {
                        updateSnapshot();
                        if (durationReporter != null) {
                            durationReporter.onTrackCompleted(queue.optJSONObject(index), lastDurationMs / 1000.0);
                        }
                        next(1, true);
                    }
                }

                @Override public void onIsPlayingChanged(boolean playing) {
                    if (exo != player || token != generation) return;
                    updateSnapshot();
                    showNotification();
                    changed();
                }

                @Override public void onPlayerError(PlaybackException err) {
                    if (exo != player || token != generation) return;
                    PlaybackSources sources = new PlaybackSources(Engine.this);
                    if (playedLocal || customPlaybackFile != null) {
                        load(Math.max(initialSeekMs,currentPositionMs()),true,false,null);
                        return;
                    }
                    boolean isCustomStream = servedSourcePlatform != null && !servedSourcePlatform.isEmpty();
                    if (customPlaybackFile == null && (alternate || isCustomStream || sources.mode().isAuto())) {
                        load(Math.max(initialSeekMs,currentPositionMs()),true,true,null);
                        return;
                    }
                    if (radio!=null && radio.style!=null && !radio.buffer.playingInsertion())
                        radio.style.unavailable(queue.optJSONObject(index));
                    if (radio != null && !radioPaused && ++radioFailures < 5) { nextRadio(false); return; }
                    prepared = false;
                    loading = false;
                    releaseTransitionWakeLock();
                    error = "音频播放失败 (" + err.errorCode + ")";
                    retryStyleAdvance(radio);
                    updateSnapshot();
                    showNotification();
                    changed();
                }
            });

    }

    // Only the active generation may consume a prepared item. Never pop a radio item during preload.
    private final ExecutorService mixWorker=Executors.newSingleThreadExecutor();
    private volatile MixDeck mix;
    private long retryMix;
    private static String mixFingerprint(android.content.SharedPreferences prefs){
        boolean tempo=prefs.contains("mixTempo")?prefs.getBoolean("mixTempo",true):prefs.getBoolean("mixSmart",true);
        return prefs.getBoolean("preferLocal",false)+"|"+prefs.getBoolean("mixEnabled",false)+"|"
            +prefs.getString("mixMode","smart")+"|"
            +prefs.getInt("mixSeconds",8)+"|"
            +prefs.getString("mixCurve","equalPower")+"|"
            +prefs.getInt("mixBars",8)+"|"
            +prefs.getInt("mixCut",4)+"|"
            +tempo+"|"
            +prefs.getInt("mixMaxRate",5)+"|"
            +prefs.getBoolean("mixSkip",true)+"|"
            +prefs.getBoolean("mixStreams",true)+"|"
            +Math.round(prefs.getFloat("mixConfidence",0.42f)*100f)+"|"
            +prefs.getString("mixFallback","crossfade");
    }
    void mixConfigChanged(){
        if(Looper.myLooper()!=Looper.getMainLooper()){handler.post(this::mixConfigChanged);return;}
        updateMix();
    }
    private final class MixDeck {
        final long token=generation, epoch=api.sessionEpoch();
        final int from=index,count=queue.length(),to;
        final JSONObject outgoingTrack=queue.optJSONObject(index);
        final int skippedIndex;
        final JSONObject skipped;
        final android.content.SharedPreferences mixPrefs=getSharedPreferences("player",MODE_PRIVATE);
        final String mixConfigKey=mixFingerprint(mixPrefs);
        final boolean mixing=mixPrefs.getBoolean("mixEnabled",false);
        final String mixMode=mixPrefs.getString("mixMode","smart");
        final int mixSeconds=Math.max(3,Math.min(20,mixPrefs.getInt("mixSeconds",8)));
        final String mixCurve=mixPrefs.getString("mixCurve","equalPower");
        final int mixBars=mixPrefs.getInt("mixBars",8);
        final int mixCut=mixPrefs.getInt("mixCut",4);
        final boolean mixTempo=mixPrefs.contains("mixTempo")?mixPrefs.getBoolean("mixTempo",true):mixPrefs.getBoolean("mixSmart",true);
        final int mixMaxRate=Math.max(1,Math.min(8,mixPrefs.getInt("mixMaxRate",5)));
        final boolean mixSkip=mixPrefs.getBoolean("mixSkip",true);
        final boolean mixStreams=mixPrefs.getBoolean("mixStreams",true);
        final double mixConfidence=Math.max(0.2,Math.min(0.8,mixPrefs.getFloat("mixConfidence",0.42f)));
        final String mixFallback=mixPrefs.getString("mixFallback","crossfade");
        final String order=mode,owner=OfflineDownload.owner(api,qqAuth,extraAuth);
        final PlaybackSources.Mode source=new PlaybackSources(Engine.this).mode();
        final String quality=effectivePlaybackQuality(Engine.this);
        final RadioStation station=radio;
        final JSONObject song;
        ExoPlayer next;
        Equalizer eq;
        boolean eqPrepared, eqPreparedEnabled;
        PreparedAudio audio;
        CustomAudioFiles.Lease lease;
        long overlap, endCut;
        boolean analyzing;
        volatile boolean analyzed;
        final String outgoingURL=lastPlayedUrl,outgoingKey=lastPlayedCacheKey;
        volatile double ratio=1, detectedBpm=0;
        volatile long smartWindowMs=0, tailCutMs=0, introSkipMs=0;
        double startRate=1;
        void analyze(){
            if(mix!=this)return;
            try{
                if(!"smart".equals(mixMode))return;
                boolean outLocal=outgoingURL!=null&&outgoingURL.startsWith("file:");
                boolean inLocal=audio!=null&&audio.url()!=null&&audio.url().startsWith("file:");
                if(!mixStreams&&!(outLocal&&inLocal))return;
                var cache=sharedCache(Engine.this);
                var out=MixTempo.analyze(cache,outgoingURL,outgoingKey,true,mixConfidence,false,()->mix==this);
                if(mix!=this)return;
                var in=MixTempo.analyze(cache,audio.url(),audio.cacheKey(),false,mixConfidence,mixSkip,()->mix==this);
                if(mix!=this)return;
                if(station!=null && station.style!=null && outgoingTrack!=null) {
                    station.style.observeAudio(outgoingTrack.optLong("id"),out.bpm,out.energy);
                    station.style.observeAudio(song.optLong("id"),in.bpm,in.energy);
                    if(!station.style.eligible(song)) handler.post(() -> {
                        if(mix!=this || station!=radio || station.buffer.inserted.contains(song)) return;
                        cancelMix();
                        station.buffer.filterPending(station.style::eligible);
                        fillStyleRadio(station);
                    });
                }
                if(mixSkip&&in.introSkipMs>300)introSkipMs=in.introSkipMs;
                if(out.bpm>0&&in.bpm>0){
                    detectedBpm=out.bpm;
                    if(mixTempo)ratio=MixTempo.ratio(out.bpm,in.bpm,mixMaxRate/100.0);
                    long barsMs=Math.round(mixBars*4.0*60_000.0/out.bpm);
                    smartWindowMs=Math.max(3_000L,Math.min(20_000L,barsMs));
                    tailCutMs=mixCut>0?Math.min(10_000L,Math.round(mixCut*4.0*60_000.0/out.bpm)):0L;
                }
            }catch(RuntimeException ignored){}
            finally{analyzed=true;}
        }
        MixDeck(MixDeck unavailable){
            skipped=unavailable==null?null:unavailable.song;
            skippedIndex=unavailable==null?-1:unavailable.to;
            if(station!=null){
                to=0;
                song=station.buffer.peek(skipped==null?0:1);
                return;
            }
            to = queueStep(from, skipped == null ? 1 : 2);
            song=to==from?null:queue.optJSONObject(to);
        }
        boolean valid(){
            var prefs=getSharedPreferences("player",MODE_PRIVATE);
            return mix==this && token==generation && epoch==api.sessionEpoch() && station==radio
                && mixConfigKey.equals(mixFingerprint(prefs)) && from==index && order.equals(mode)
                && quality.equals(effectivePlaybackQuality(Engine.this)) && source==new PlaybackSources(Engine.this).mode()
                && owner.equals(OfflineDownload.owner(api,qqAuth,extraAuth))
                && (station!=null ? !radioWaiting && (skipped==null || station.buffer.peek()==skipped)
                    && (station.style==null || station.buffer.inserted.contains(song) || station.style.eligible(song))
                    && station.buffer.peek(skipped==null?0:1)==song
                    : count==queue.length() && (skipped==null || queue.optJSONObject(skippedIndex)==skipped)
                    && queue.optJSONObject(to)==song);
        }
        PreparedAudio resolve() throws Exception {
            var local=localCopy(song,owner,quality,preferLocal(),false);
            if(local!=null)return new PreparedAudio(local.playbackUri(),true,
                OfflineDownload.isFlac(Engine.this, local)?MimeTypes.AUDIO_FLAC:null,null,null,null,OfflineDownload.quality(Engine.this, local),song.optString("platform"),"",false,false,true);
            String origin=PlaybackSources.originalPlatform(song),active=activePlatform();
            boolean follows=PlaybackSources.followsActiveOfficial(song,source,!owner.equals("guest")),cross=follows&&!active.equals(origin);
            JSONObject official=song;
            if(cross&&source.allowsOfficial()){
                try{official=PlaybackSources.matchActiveOfficial(song,active,epoch,api,qqAuth,extraAuth);}
                catch(Exception unavailable){official=null;}
            }
            var sources=new PlaybackSources(Engine.this);
            boolean strict=source==PlaybackSources.Mode.QUALITY;
            for(String tier:MusicApi.qualityFallbacks(quality)){
                if(mix!=this || epoch!=api.sessionEpoch())return null;
                String q=strict?tier:quality;
                if(source.allowsOfficial()&&official!=null)try{
                    var v=resolveOfficial(song,sources,source,epoch,official,origin,quality,strict?tier:null,active,cross,follows,owner);
                    if(v!=null&&!v.preview()&&(!strict||meetsTier(v.quality(),tier)))return v;
                }catch(Exception ignored){}
                if(source.allowsAccounts()&&!song.has("pc"))try{
                    var v=PlaybackSources.resolveAccountAudio(song,source,active,follows?active:origin,q,epoch,api,qqAuth,extraAuth,strict);
                    if(v!=null&&(!strict||meetsTier(v.quality(),tier)))return new PreparedAudio(v.url(),false,
                        "flac".equalsIgnoreCase(v.format())?MimeTypes.AUDIO_FLAC:null,v.headers()==null?null:v.headers().get("Referer"),
                        v.playbackCookie(),null,v.quality(),v.platform(),"",true,false,false);
                }catch(Exception ignored){}
                if(source.allowsCustom()&&customSources!=null&&mix==this)try{
                    var l=customSources.acquireAudio(song,q,owner,null,api,qqAuth,extraAuth);
                    if(l!=null){
                        var v=l.audio();
                        if(!strict||meetsTier(v.quality(),tier)){
                            lease=l;
                            return new PreparedAudio(Uri.fromFile(v.file()).toString(),true,v.flac()?MimeTypes.AUDIO_FLAC:null,
                                null,null,null,v.quality(),v.script(),v.platform(),true,false,false);
                        }
                        l.close();
                    }
                }catch(Exception ignored){}
                if(!strict)break;
            }
            return null;
        }
        void prepare(){
            if(mix!=this)return;
            try{audio=resolve();}catch(Exception ignored){}
            synchronized(this){
                if(mix!=this||!handler.post(this::attach)){if(lease!=null)lease.close();}
                else published=true;
            }
        }
        boolean published;
        void attach(){
            if(!valid()){if(mix==this)cancelMix();return;}
            if(audio==null){
                // Try at most one more candidate. Do not consume either entry until handoff.
                if(skipped==null&&(station!=null||count>2)){
                    MixDeck fallback=new MixDeck(this);
                    if(fallback.song!=null){
                        mix=fallback;
                        discard();
                        mixWorker.execute(fallback::prepare);
                        return;
                    }
                }
                fail();return;
            }
            try{
                next=makeDeck(audio.url(),audio.local(),audio.mime(),audio.referer(),audio.cookie(),audio.cacheKey(),audio.borrowed());
                next.setVolume(0);next.prepare();
            }catch(Exception ex){fail();}
        }
        void fail(){if(mix==this){retryMix=android.os.SystemClock.elapsedRealtime()+12000;cancelMix();}}
        synchronized void discard(){
            if(eq!=null){try{eq.release();}catch(Exception ignored){} eq=null;}
            if(next!=null)next.release();
            if(published&&lease!=null)lease.close();
        }
    }
    private void cancelMix(){
        MixDeck m=mix;if(m==null)return;
        mix=null;handler.removeCallbacks(mixStep);m.discard();if(player!=null&&m.startRate!=1)player.setPlaybackSpeed(1f);applyVolume();
    }
    private final Runnable mixStep=this::updateMix;
    private static final long MIX_LEAD_MS = 20_000L;
    private void updateMix(){ updateMix(-1L); }
    private void updateMix(long seekTarget){
        // A seek may temporarily put ExoPlayer into BUFFERING. Prepare without starting playback.
        boolean seeking=seekTarget>=0;
        handler.removeCallbacks(mixStep);
        var prefs=getSharedPreferences("player",MODE_PRIVATE);
        if(player==null||
            (radio==null&&(repeatsCurrentPass()||queue.length()<2))){cancelMix();return;}
        long duration=player.getDuration();
        if(duration<=0){cancelMix();return;}
        long left=duration-(seeking?seekTarget:player.getCurrentPosition());
        MixDeck m=mix;
        if(!seeking&&!player.isPlaying()){
            if(m!=null&&(m.overlap>0||!m.valid()))cancelMix();
            return;
        }
        if(left<=0||left>MIX_LEAD_MS){cancelMix();return;}
        if(m==null){
            if(android.os.SystemClock.elapsedRealtime()<retryMix)return;
            m=new MixDeck(null);if(m.song==null)return;
            mix=m;mixWorker.execute(m::prepare);return;
        }
        if(!m.valid()){cancelMix();return;}
        if(seeking||m.next==null)return;
        if(m.next.getPlayerError()!=null||m.next.getPlaybackState()==Player.STATE_ENDED){m.fail();return;}
        if(m.next.getPlaybackState()!=Player.STATE_READY){if(m.overlap>0)m.fail();return;}
        if(!m.eqPrepared){
            m.eqPrepared=true;
            m.eqPreparedEnabled=prefs.getBoolean("eqEnabled",false);
            m.eq=buildEqualizer(m.next,false);
        }
        // With mixing off the prepared, muted deck waits for STATE_ENDED.
        if(!m.mixing)return;
        boolean smart="smart".equals(m.mixMode);
        long window=m.mixSeconds*1000L;
        long cut=0L;
        if(smart){
            if(!m.analyzing&&!m.analyzed&&left>4000){
                m.analyzing=true;mixWorker.execute(m::analyze);
            }
            if(m.analyzed){
                if(m.detectedBpm>0&&m.smartWindowMs>0){
                    window=m.smartWindowMs;
                    if(m.tailCutMs>0)cut=Math.min(m.tailCutMs,duration/4);
                }else if("normal".equals(m.mixFallback)){
                    return;
                }else if("shortCrossfade".equals(m.mixFallback)){
                    window=Math.min(window,3000L);
                }
            }
        }
        long nextDur=m.next.getDuration();
        window=Math.min(duration/3,window);
        if(nextDur>0)window=Math.min(window,nextDur/3);
        if(m.overlap==0){
            if(left>window+cut||left<150+cut)return;
            m.endCut=cut;
            m.overlap=Math.max(300L,left-cut);
            m.startRate=m.ratio;
            if(m.introSkipMs>300&&(nextDur<=0||m.introSkipMs<nextDur-Math.max(window,3000L))){
                m.next.seekTo(m.introSkipMs);
            }
            if(m.startRate!=1)m.next.setPlaybackSpeed((float)m.startRate);
            m.next.play();
        }
        if(m.next.isPlaying()){
            double p=Math.max(0,Math.min(1,1-(left-m.endCut)/(double)m.overlap));
            double s=p*p*(3-2*p);
            if(m.startRate!=1){
                player.setPlaybackSpeed((float)(1+(1/m.startRate-1)*s));
                m.next.setPlaybackSpeed((float)(m.startRate+(1-m.startRate)*s));
            }
            double outGain,inGain;
            if("linear".equals(m.mixCurve)){
                outGain=1-p;inGain=p;
            }else if("smooth".equals(m.mixCurve)){
                outGain=1-s;inGain=s;
            }else{
                double angle=s*Math.PI/2;
                outGain=Math.cos(angle);inGain=Math.sin(angle);
            }
            float gain=gain();
            player.setVolume(gain*(float)outGain);m.next.setVolume(gain*(float)inGain);
            if(p>=0.999&&promoteMix())return;
        }
        handler.postDelayed(mixStep,30);
    }
    private boolean promoteMix(){
        MixDeck m=mix;
        if(m==null||!m.valid()||m.next==null||m.next.getPlaybackState()!=Player.STATE_READY)return false;
        mix=null;handler.removeCallbacks(mixStep);retryMix=0;
        ExoPlayer oldPlayer=player;
        Equalizer oldEq=equalizer;
        CustomAudioFiles.Lease oldLease=customPlaybackFile;
        equalizer=null;player=null;customPlaybackFile=null;
        if(oldPlayer!=null)oldPlayer.setVolume(0f);
        if(radio!=null){if(m.skipped!=null)radio.buffer.next();radio.buffer.next();queue=new JSONArray().put(m.song);radioAdvanceOnResume=false;radioFailures=0;if(radio.style!=null)fillStyleRadio(radio);}
        finishCountedRepeat();
        index=m.to;generation++;
        player=m.next;customPlaybackFile=m.lease;
        equalizer=m.eq;m.eq=null;
        if(m.startRate!=1&&Math.abs(player.getPlaybackParameters().speed-1f)>0.001f)player.setPlaybackSpeed(1f);
        PreparedAudio a=m.audio;
        servedQuality=a.quality();servedPlatform=a.platform();servedSourcePlatform=a.sourcePlatform();
        borrowedPlatform=a.borrowed();playedLocal=a.offlineDownload();
        lastPlayedUrl=a.url();lastPlayedMime=a.mime();lastPlayedQuality=servedQuality;
        lastPlayedCacheKey=a.cacheKey();lastPlayedTrackId=m.song.optLong("id");
        boolean promotedCustom=(a.sourcePlatform()!=null && !a.sourcePlatform().isEmpty()) || m.lease!=null;
        activeStream=lastPlayedTrackId>0
                ? new ActivePlaybackStream(lastPlayedTrackId,a.url(),a.local(),a.mime(),a.referer(),a.cookie(),
                        servedQuality,servedPlatform,a.preview(),promotedCustom)
                : null;
        listenDeck(player,generation,0,a.borrowed());
        prepared=true;loading=false;error="";lastPlaying=false;
        applyVolume();
        boolean eqNow=getSharedPreferences("player",MODE_PRIVATE).getBoolean("eqEnabled",false);
        if(!m.eqPrepared||m.eqPreparedEnabled!=eqNow)applyEQ();
        if(!player.getPlayWhenReady())player.play();
        updateSnapshot();changed();
        final long promotedGen=generation;
        handler.post(()->{if(generation==promotedGen)showNotification();});
        handler.postDelayed(()->{if(generation==promotedGen){lastPersistAt=System.currentTimeMillis();persist();}},600);
        retireOutgoing(oldPlayer,oldEq,oldLease);
        return true;
    }
}
}

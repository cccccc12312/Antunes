package com.antunes.app;

import android.content.*;
import android.content.pm.PackageManager;
import android.support.v4.media.MediaDescriptionCompat;
import android.support.v4.media.MediaBrowserCompat.MediaItem;
import android.os.*;
import androidx.media.MediaBrowserServiceCompat;
import org.json.*;
import java.io.File;
import java.util.*;
import java.util.concurrent.*;

/** Android Auto browses metadata only. Playback and audio focus stay in PlaybackService. */
public final class CarBrowserService extends MediaBrowserServiceCompat {
    private static final String ROOT = "root", STORE = "car-library";
    static volatile CarBrowserService live;
    final Handler main = new Handler(Looper.getMainLooper());
    final ExecutorService worker = Executors.newFixedThreadPool(2);
    private final Map<String, Batch> batches = new LinkedHashMap<>();
    private record Batch(String owner, JSONArray tracks, int current, long position, boolean sources) {
        Batch(String owner, JSONArray tracks, int current, long position) { this(owner, tracks, current, position, false); }
    }
    private record Selection(Batch batch, int index, String token) {}
    private Selection pending;
    PlaybackService.Engine player;
    private boolean bound;
    private JSONArray lastQueue;
    private int lastIndex = -1, lastCount;
    volatile int generation;

    void changeDeck(PlaybackService.Engine deck) { player = deck; accountChanged(); }

    void queueChanged() {
        if (Looper.myLooper() != Looper.getMainLooper()) { main.post(this::queueChanged); return; }
        if (player == null || live != this) return;
        if (lastQueue == player.queue && lastIndex == player.index && lastCount == player.queue.length()) return;
        lastQueue = player.queue;
        lastIndex = player.index;
        lastCount = player.queue.length();
        notifyChildrenChanged("queue");
    }

    void accountChanged() {
        generation++;
        favoriteIds = null;
        favoriteChange = null;
        lyricSong = null;
        lyricLines = null;
        favoriteMatches.clear();
        favoriteBusy = false;
        favoriteAttempt = pendingFavorite = null;
        pending = null;
        batches.clear();
        folders.clear();
        lastQueue = null;
        notifyChildrenChanged(ROOT);
        for (String key : Arrays.asList("library","charts","liked","recent","downloads","daily","queue")) {
            notifyChildrenChanged(key);
        }
    }
    MusicApi api;
    QQMusicAuth qq;
    ExtraPlatformAuth extra;

    // 车机独立于手机页面工作。每次账号会话只加载一次收藏，未知状态先查询再决定是否取消。
    private Set<Long> favoriteIds;
    private final Map<String, Long> favoriteMatches = new HashMap<>();
    private boolean favoriteBusy;
    private JSONObject favoriteAttempt, pendingFavorite;
    JSONObject favoriteChange;

    private static String songKey(JSONObject song) {
        return PlaybackSources.originalPlatform(song) + ":" + song.optString("id");
    }

    boolean isFavorite(JSONObject song) {
        if (favoriteIds == null && !favoriteBusy && favoriteAttempt != song) {
            favoriteAttempt = song;
            syncFavorite(song, false);
        }
        if (favoriteIds == null) return false;
        Long id = favoriteMatches.get(songKey(song));
        if (id == null && platform().equals(PlaybackSources.originalPlatform(song))) id = song.optLong("id");
        return id != null && favoriteIds.contains(id);
    }

    void toggleFavorite(JSONObject song) {
        if (song == null) return;
        if (favoriteBusy) {
            if (favoriteIds == null && pendingFavorite == null) pendingFavorite = song;
            return;
        }
        syncFavorite(song, true);
    }

    private Set<Long> readFavorites(String p, long epoch) throws Exception {
        Set<Long> ids = new HashSet<>();
        if ("netease".equals(p)) {
            JSONArray values = api.request("/song/like/get", new JSONObject().put("uid", api.activeAccountId()), epoch).getJSONArray("ids");
            for (int i = 0; i < values.length(); i++) ids.add(values.getLong(i));
        } else {
            boolean isQQ = "qq".equals(p);
            JSONObject list = (isQQ ? qq.fetchLibrary() : extra.fetchLibrary()).getJSONObject("likedPlaylist");
            String id = list.getString("id");
            JSONObject detail = isQQ ? qq.fetchPlaylistDetail(id).getJSONObject("playlist")
                : extra.fetchPlaylistDetail(id, false, list.optString("listId"), list.optString("specialId"), list.optInt("sourceType"), p);
            JSONArray tracks = detail.getJSONArray("tracks");
            for (int i = 0; i < tracks.length(); i++) ids.add(tracks.getJSONObject(i).getLong("id"));
        }
        return ids;
    }

    private void syncFavorite(JSONObject song, boolean toggle) {
        String scope = owner(), p = platform();
        if (live != this || "guest".equals(scope) || worker.isShutdown()) return;
        int request = generation;
        long epoch = api.sessionEpoch();
        Set<Long> cached = favoriteIds == null ? null : new HashSet<>(favoriteIds);
        favoriteBusy = true;
        worker.execute(() -> {
            try {
                Set<Long> ids = cached != null ? cached : readFavorites(p, epoch);
                JSONObject match = !toggle || p.equals(PlaybackSources.originalPlatform(song)) ? song
                    : PlaybackSources.matchActiveOfficial(song, p, epoch, api, qq, extra);
                if (match == null || match.optLong("id") == 0) throw new IllegalStateException();
                long id = match.getLong("id");
                boolean add = !ids.contains(id);
                JSONObject change = new JSONObject();
                if (toggle) {
                    if (live != this || !enabled(this) || epoch != api.sessionEpoch() || !scope.equals(owner())) return;
                    if ("netease".equals(p)) {
                        api.request("/radio/like", new JSONObject().put("alg","itembased").put("trackId",id)
                            .put("like",add).put("time","3"), epoch);
                    } else if ("qq".equals(p)) {
                        qq.otherAccountModifyPlaylistSongs(scope.substring(3), 201, 0, new JSONArray().put(id), add);
                    } else {
                        extra.otherAccountPlaylistTracks(p, scope, new JSONObject().put("favoriteTarget",true), new JSONArray().put(match), add);
                    }
                    change.put("owner",scope).put("song",songKey(song)).put("id",id).put("liked",add)
                        .put("token",UUID.randomUUID().toString());
                }
                main.post(() -> {
                    if (live != this || request != generation || !scope.equals(owner())) return;
                    if (favoriteIds == null) favoriteIds = ids;
                    if (toggle) {
                        favoriteMatches.put(songKey(song),id);
                        if (add) favoriteIds.add(id); else favoriteIds.remove(id);
                        favoriteChange = change;
                        notifyChildrenChanged("liked");
                    }
                    if (player != null) { player.updateSession(); if (toggle) player.changed(); }
                });
            } catch (Exception unavailable) {
                // 未确认写入成功时沿用原有图标。
            } finally {
                main.post(() -> {
                    if (live != this || request != generation) return;
                    favoriteBusy = false;
                    JSONObject pending = pendingFavorite;
                    pendingFavorite = null;
                    if (pending != null && !toggle && scope.equals(owner())) toggleFavorite(pending);
                });
            }
        });
    }

    // 只接收当前曲目的时间和原文，保留在内存中。车机切歌后即使手机页面暂停也不会串词。
    private JSONObject lyricSong;
    private JSONArray lyricLines;
    private String measuredText;
    private float measuredWidth;
    private final List<String> lyricFrames = new ArrayList<>();

    static void updateLyrics(JSONObject data) {
        CarBrowserService service = live;
        if (service == null) return;
        service.main.post(() -> {
            PlaybackService.Engine engine = service.player;
            if (live != service || engine == null || engine.carBrowser != service || engine.slot != data.optInt("deck")) return;
            JSONObject song = engine.queue.optJSONObject(engine.index);
            if (song == null || !song.optString("id").equals(data.optString("id"))
                    || !song.optString("platform").equals(data.optString("platform"))) return;
            service.lyricSong = song;
            service.lyricLines = data.optJSONArray("lines");
            engine.updateSession();
        });
    }

    String lyricTitle(JSONObject song, long position) {
        if (song != lyricSong || lyricLines == null || lyricLines.length() == 0) return "";
        int lo = 0, hi = lyricLines.length();
        while (lo < hi) {
            int mid = (lo + hi) >>> 1;
            JSONArray line = lyricLines.optJSONArray(mid);
            if (line == null) return "";
            if (line.optLong(0) <= position) lo = mid + 1; else hi = mid;
        }
        if (lo == 0) return "";
        JSONArray row = lyricLines.optJSONArray(lo - 1), next = lyricLines.optJSONArray(lo);
        String text = row.optString(1).trim();
        if (text.isEmpty()) return "";
        // 投屏模式没有公开标题控件的宽度，使用保守的单行宽度。车载系统直接运行时采用其屏宽。
        android.content.res.Configuration config = getResources().getConfiguration();
        boolean car = (config.uiMode & android.content.res.Configuration.UI_MODE_TYPE_MASK)
            == android.content.res.Configuration.UI_MODE_TYPE_CAR;
        float width = car && config.screenWidthDp > 0 ? Math.max(140, config.screenWidthDp * .46f - 18) : 512;
        if (!text.equals(measuredText) || width != measuredWidth) {
            measuredText = text;
            measuredWidth = width;
            lyricFrames.clear();
            android.graphics.Paint paint = new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
            paint.setTextSize(22 * config.fontScale);
            paint.setFakeBoldText(true);
            android.icu.text.BreakIterator chars = android.icu.text.BreakIterator.getCharacterInstance();
            chars.setText(text);
            int end = 0;
            for (int start = 0; start < text.length(); start = chars.following(start)) {
                if (end <= start) end = chars.following(start);
                while (end < text.length()) {
                    int more = chars.following(end);
                    if (more < 0 || paint.measureText(text, start, more) > width) break;
                    end = more;
                }
                if (!Character.isWhitespace(text.charAt(start)) || end == text.length())
                    lyricFrames.add(text.substring(start,end));
                if (end == text.length()) break;
            }
        }
        long start = row.optLong(0);
        long span = next == null ? 5000 : Math.max(250, Math.min(6000, next.optLong(0) - start));
        double fraction = Math.max(0, Math.min(1, ((position - start) / (double) span - .10) / .76));
        String frame = lyricFrames.get((int)Math.round(fraction * (lyricFrames.size() - 1)));
        String preview = row.length() == 2 && next != null ? next.optString(1) : row.optString(2);
        if (preview.startsWith("\n")) return frame + preview;
        return preview.isEmpty() ? frame : frame + (char)31 + preview;
    }

    static boolean enabled(Context context) {
        return context.getPackageManager().getComponentEnabledSetting(
            new ComponentName(context, CarBrowserService.class)) == PackageManager.COMPONENT_ENABLED_STATE_ENABLED;
    }

    static boolean setEnabled(Context context, boolean value) {
        context.getPackageManager().setComponentEnabledSetting(new ComponentName(context, CarBrowserService.class),
            value ? PackageManager.COMPONENT_ENABLED_STATE_ENABLED : PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
            PackageManager.DONT_KILL_APP);
        CarBrowserService service = live;
        if (service != null) service.main.post(() -> {
            service.accountChanged();
            if (service.player != null) {
                service.player.carBrowser = value ? service : null;
                service.player.updateSession();
            }
        });
        return enabled(context);
    }

    static void updateLibrary(Context context, JSONObject data) throws JSONException {
        if (!enabled(context)) return;
        SharedPreferences.Editor edit = context.getSharedPreferences(STORE, MODE_PRIVATE).edit();
        if (data.has("lists")) edit.putString("lists", data.getJSONArray("lists").toString());
        if (data.has("recent")) {
            edit.putString("recent", data.getJSONArray("recent").toString());
            edit.putString("owner", data.getString("owner"));
        }
        edit.apply();
        CarBrowserService service = live;
        if (service != null) service.main.post(() -> {
            if (service != live) return;
            if (data.has("favoriteId") && service.owner().equals(data.optString("owner"))) {
                long id = data.optLong("favoriteId");
                if (service.favoriteIds != null) {
                    if (data.optBoolean("liked")) service.favoriteIds.add(id); else service.favoriteIds.remove(id);
                }
                service.favoriteChange = null;
                service.notifyChildrenChanged("liked");
                if (service.player != null) service.player.updateSession();
            }
            if (data.has("lists")) service.notifyChildrenChanged("local");
            if (data.has("recent")) service.notifyChildrenChanged("recent");
        });
    }

    private final ServiceConnection connection = new ServiceConnection() {
        @Override public void onServiceConnected(ComponentName name, IBinder binder) {
            player = ((PlaybackService.SessionBinder) binder).service();
            if (enabled(CarBrowserService.this)) player.carBrowser = CarBrowserService.this;
            player.updateSession();
            setSessionToken(android.support.v4.media.session.MediaSessionCompat.Token.fromToken(player.session.getSessionToken()));
        }
        @Override public void onServiceDisconnected(ComponentName name) { player = null; }
    };

    @Override public BrowserRoot onGetRoot(String pkg, int uid, Bundle hints) {
        // The platform validates the package/UID pair before invoking onGetRoot.
        if (!enabled(this) || !"com.google.android.projection.gearhead".equals(pkg)) return null;
        if (!bound) {
            try { api = MusicApi.shared(this); qq = QQMusicAuth.shared(this); extra = ExtraPlatformAuth.shared(this); }
            catch (Exception unavailable) { return null; }
            bound = bindService(new Intent(this, PlaybackService.class), connection, BIND_AUTO_CREATE);
            if (!bound) return null;
            live = this;
        }
        Bundle options = new Bundle();
        options.putBoolean(androidx.media.utils.MediaConstants.BROWSER_SERVICE_EXTRAS_KEY_SEARCH_SUPPORTED, true);
        return new BrowserRoot(ROOT, options);
    }

    @Override public void onDestroy() {
        if (live == this) live = null;
        if (player != null && player.carBrowser == this) {
            player.carBrowser = null;
            player.updateSession();
        }
        if (bound) unbindService(connection);
        worker.shutdownNow();
        batches.clear();
        pending = null;
        super.onDestroy();
    }

    private String owner() { return OfflineDownload.owner(api, qq, extra); }
    private String platform() { return extra.isLoggedIn() ? extra.activePlatform() : qq.isLoggedIn() ? "qq" : "netease"; }

    private static MediaItem item(String id, String title, String subtitle, boolean folder) {
        MediaDescriptionCompat description = new MediaDescriptionCompat.Builder().setMediaId(id)
            .setTitle(title).setSubtitle(subtitle).build();
        return new MediaItem(description, folder ? MediaItem.FLAG_BROWSABLE : MediaItem.FLAG_PLAYABLE);
    }

    private enum SearchScope { ONLINE, LIKED, ALL_LIKED }
    private SearchScope searchScope = SearchScope.ONLINE;
    private static String sourceLabel(JSONObject song) {
        return switch (song.optString("platform")) {
            case "qq" -> I18n.tr("QQ音乐", "QQ Music");
            case "netease" -> I18n.tr("网易云", "NetEase");
            case "qishui" -> I18n.tr("汽水音乐", "Soda Music");
            case "kugou" -> I18n.tr("酷狗", "KuGou");
            case "bodian" -> I18n.tr("波点", "Bodian");
            case "spotify" -> "Spotify";
            case "applemusic" -> "Apple Music";
            default -> song.optString("platform", I18n.tr("其他", "Other"));
        };
    }
    private int searchSerial;

    private JSONArray currentLikes(String p, long epoch, String scope) throws Exception {
        if ("netease".equals(p)) {
            long uid = api.activeAccountId();
            if (uid <= 0 || !scope.equals("ne:" + uid)) throw new IllegalStateException();
            JSONArray ids = api.request("/song/like/get", new JSONObject().put("uid", uid), epoch).getJSONArray("ids");
            JSONArray songs = new JSONArray();
            for (int start = 0; start < ids.length(); start += 400) {
                if (!scope.equals(owner()) || Thread.currentThread().isInterrupted()) throw new InterruptedException();
                JSONArray chunk = new JSONArray();
                for (int i = start; i < Math.min(start + 400, ids.length()); i++)
                    chunk.put(new JSONObject().put("id", ids.getLong(i)));
                JSONArray rows = api.request("/v3/song/detail", new JSONObject().put("c", chunk.toString()), epoch).getJSONArray("songs");
                for (int j = 0; j < rows.length(); j++) songs.put(rows.get(j));
            }
            return normalized(songs, p);
        }
        boolean isQQ = "qq".equals(p);
        JSONObject list = (isQQ ? qq.fetchLibrary() : extra.fetchLibrary()).getJSONObject("likedPlaylist");
        if (!scope.equals(owner())) throw new IllegalStateException();
        String id = list.getString("id");
        JSONObject data = isQQ ? qq.fetchPlaylistDetail(id).getJSONObject("playlist") :
            extra.fetchPlaylistDetail(id, false, list.optString("listId"), list.optString("specialId"), list.optInt("sourceType"), p);
        return normalized(data.getJSONArray("tracks"), p);
    }

    private JSONArray online(String p, String query, long epoch) throws Exception {
        JSONObject data = switch (p) {
            case "netease" -> api.request("/cloudsearch/pc", new JSONObject().put("s", query)
                .put("type", 1).put("limit", 30).put("offset", 0).put("total", true), epoch).getJSONObject("result");
            case "qq" -> qq.search(query, 1, 30).getJSONObject("result");
            default -> extra.search(query, 1, 30, p);
        };
        JSONArray songs = data.optJSONArray("songs");
        if (songs == null && data.optJSONObject("result") != null) songs = data.optJSONObject("result").optJSONArray("songs");
        return normalized(songs, p);
    }

    @Override public void onSearch(String query, Bundle extras, Result<List<MediaItem>> result) {
        if (live != this || !enabled(this) || query == null || query.trim().isEmpty() || query.length() > 256) {
            result.sendResult(Collections.emptyList());
            return;
        }
        String scope = owner(), p = platform();
        if ("guest".equals(scope)) { result.sendResult(Collections.emptyList()); return; }
        SearchScope mode = searchScope;
        int serial = ++searchSerial, gen = generation;
        long epoch = api.sessionEpoch();
        result.detach();
        worker.execute(() -> {
            JSONArray found = null;
            try {
                if (scope.equals(owner()) && generation == gen)
                    found = switch (mode) {
                        case ONLINE -> online(p, query.trim(), epoch);
                        case LIKED -> SearchFilter.matching(currentLikes(p, epoch, scope), query);
                        case ALL_LIKED -> SearchFilter.matching(browse("liked", new ArrayList<>()), query);
                    };
            } catch (Exception unavailable) { /* No fallback to other accounts or search scopes. */ }
            JSONArray songs = found;
            main.post(() -> {
                if (live != this || !enabled(this) || serial != searchSerial || generation != gen ||
                        !scope.equals(owner()) || !p.equals(platform()) || songs == null || songs.length() == 0) {
                    result.sendResult(Collections.emptyList());
                    return;
                }
                Batch batch = new Batch(scope, songs, -1, 0, mode == SearchScope.ALL_LIKED);
                result.sendResult(page(remember(batch), batch, 0));
            });
        });
    }

    @Override public void onLoadChildren(String parent, Result<List<MediaItem>> result) {
        if (!enabled(this) || live != this) { result.sendResult(Collections.emptyList()); return; }
        if (ROOT.equals(parent)) {
            result.sendResult(CarPlatforms.root(Arrays.asList(
                item("findOnline", I18n.tr("在线搜索", "Online Search") + (searchScope == SearchScope.ONLINE ? " ✓" : ""), I18n.tr("当前平台 · 选中后点放大镜", "Active platform · Tap search icon"), false),
                item("findLiked", I18n.tr("收藏搜索", "Liked Search") + (searchScope == SearchScope.LIKED ? " ✓" : ""), I18n.tr("当前账号 · 选中后点放大镜", "Current account · Tap search icon"), false),
                item("queue", I18n.tr("播放列表", "Queue"), null, true), item("recent", I18n.tr("最近播放", "Recently Played"), null, true),
                item("daily", I18n.tr("每日推荐", "Daily Recs"), null, true), item("radio", I18n.tr("私人漫游", "Personal FM"), null, false),
                item("charts", I18n.tr("排行榜", "Charts"), null, true), item("library", I18n.tr("我的歌单", "My Playlists"), null, true),
                item("liked", I18n.tr("全平台收藏", "All-Platform Liked"), searchScope == SearchScope.ALL_LIKED ? I18n.tr("全平台收藏搜索 ✓", "All-Liked Search ✓") : null, true),
                item("local", I18n.tr("本地聚合", "Local Collection"), null, true),
                item("downloads", I18n.tr("已下载", "Downloaded"), null, true))));
            return;
        }
        if (parent.startsWith("more:")) {
            String[] parts = parent.split(":");
            Batch batch = parts.length == 3 ? batches.get(parts[1]) : null;
            int offset = parts.length == 3 ? parseIndex(parts[2]) : -1;
            result.sendResult(batch != null && batch.owner.equals(owner()) && offset >= 0
                ? page(parts[1], batch, offset) : Collections.emptyList());
            return;
        }
        int requestGeneration = generation;
        if ("queue".equals(parent) && PlaybackService.current != null) {
            // Capture the queue on its owner thread. Never iterate a mutating radio buffer.
            try {
                Batch batch = queueSnapshot(owner());
                String id = remember(batch);
                result.sendResult(page(id, batch, 0));
            } catch (JSONException unavailable) { result.sendResult(Collections.emptyList()); }
            return;
        }
        result.detach();
        worker.execute(() -> {
            List<MediaItem> rows = new ArrayList<>();
            String scope = owner();
            Batch batch = null;
            try {
                if ("queue".equals(parent)) batch = savedQueue(scope);
                else {
                    JSONArray tracks = browse(parent, rows);
                    if (tracks != null) batch = new Batch(scope, tracks, -1, 0, "liked".equals(parent));
                }
            } catch (Exception unavailable) { rows.clear(); }
            Batch loaded = batch;
            main.post(() -> {
                if (live != this || requestGeneration != generation || !enabled(this) || !scope.equals(owner())) {
                    result.sendResult(Collections.emptyList());
                } else if (loaded == null) result.sendResult(rows);
                else {
                    String id = remember(loaded);
                    List<MediaItem> items = page(id, loaded, 0);
                    if ("liked".equals(parent)) items.add(0, item("findAllLiked", I18n.tr("搜索全部收藏", "Search All Liked"), I18n.tr("所有平台和账号 · 选中后点放大镜", "All platforms & accounts · Tap search icon"), false));
                    result.sendResult(items);
                }
            });
        });
    }

    private String remember(Batch batch) {
        String id = UUID.randomUUID().toString();
        batches.put(id, batch);
        if (batches.size() > 12) batches.remove(batches.keySet().iterator().next());
        return id;
    }

    private List<MediaItem> page(String id, Batch batch, int offset) {
        List<MediaItem> rows = new ArrayList<>();
        int end = Math.min(batch.tracks.length(), offset + 80);
        for (int i = offset; i < end; i++) {
            JSONObject t = batch.tracks.optJSONObject(i);
            if (t == null) continue;
            rows.add(item("song:" + id + ":" + i, t.optString("name"), t.optString("artist") + (batch.sources ? " · " + sourceLabel(t) : ""), false));
        }
        if (end < batch.tracks.length()) rows.add(item("more:"+id+":"+end, "下一页", null, true));
        return rows;
    }

    private Batch queueSnapshot(String scope) throws JSONException {
        PlaybackService.Engine current = PlaybackService.current;
        if (current != null) {
            JSONObject state = current.state();
            JSONArray source = state.getJSONArray("queue"), copy = new JSONArray();
            for (int i=0;i<source.length();i++) copy.put(source.opt(i));
            return new Batch(scope, copy, state.optInt("index"), state.optLong("position"));
        }
        return savedQueue(scope);
    }

    private Batch savedQueue(String scope) throws JSONException {
        SharedPreferences decks = getSharedPreferences("dualPlayback", MODE_PRIVATE);
        int main = decks.getInt("main",0);
        int slot = decks.getBoolean("enabled",false) ? decks.getInt("focus",main) : main;
        SharedPreferences p = getSharedPreferences(PlaybackService.stateName(slot), MODE_PRIVATE);
        return new Batch(scope, new JSONArray(p.getString("queue","[]")), p.getInt("index",0), p.getInt("position",0));
    }

    private static int parseIndex(String s) {
        try { return Integer.parseInt(s); } catch (NumberFormatException invalid) { return -1; }
    }

    void resumeQueue() {
        if (!enabled(this)) return;
        try {
            Batch batch = queueSnapshot(owner());
            submit(batch, batch.current);
        } catch (JSONException ignored) {}
    }

    void select(String id) {
        if (id == null || live != this || !enabled(this)) return;
        if ("findOnline".equals(id) || "findLiked".equals(id) || "findAllLiked".equals(id)) {
            searchScope = "findAllLiked".equals(id) ? SearchScope.ALL_LIKED :
                "findLiked".equals(id) ? SearchScope.LIKED : SearchScope.ONLINE;
            searchSerial++;
            notifyChildrenChanged(ROOT);
            android.widget.Toast.makeText(this, (searchScope == SearchScope.ALL_LIKED ? I18n.tr("全平台收藏搜索", "All-Liked Search") : searchScope == SearchScope.LIKED ? I18n.tr("收藏搜索", "Liked Search") : I18n.tr("在线搜索", "Online Search")) + I18n.tr("已选中，请点放大镜", " selected — tap search"), android.widget.Toast.LENGTH_SHORT).show();
            return;
        }
        if (CarPlatforms.select(this, id)) return;
        if ("radio".equals(id)) {
            try {
                startForegroundService(new Intent(this,PlaybackService.class)
                    .putExtra("action","radio").putExtra("radioPlatform",platform()).putExtra("sceneMode","default"));
            } catch (IllegalStateException unavailable) { notifyChildrenChanged(ROOT); }
            return;
        }
        String[] parts = id.split(":");
        if (parts.length != 3 || !"song".equals(parts[0])) return;
        Batch batch = batches.get(parts[1]);
        int index = parseIndex(parts[2]);
        if (batch == null || !batch.owner.equals(owner())) return;
        if (batch.current >= 0 && PlaybackService.current != null) {
            JSONObject now = player.state();
            if (index < 0 || batch.tracks.optJSONObject(index) == null ||
                batch.tracks.optJSONObject(index) != now.optJSONArray("queue").optJSONObject(index)) {
                notifyChildrenChanged("queue");
                return;
            }
            player.selectCarQueueItem(index);
            return;
        }
        submit(batch, index);
    }

    private void submit(Batch batch, int index) {
        if (!batch.owner.equals(owner()) || index < 0 || index >= batch.tracks.length()) return;
        pending = new Selection(batch,index,UUID.randomUUID().toString());
        try {
            startForegroundService(new Intent(this,PlaybackService.class).putExtra("action","carSelection")
                .putExtra("selection",pending.token));
        } catch (IllegalStateException unavailable) { pending = null; }
    }

    boolean consume(String token) {
        Selection choice = pending;
        if (choice == null || !choice.token.equals(token) || !enabled(this) || !choice.batch.owner.equals(owner())) return false;
        pending = null;
        Batch batch = choice.batch;
        player.playCarQueue(batch.tracks, choice.index, choice.index == batch.current ? batch.position : -1);
        return true;
    }

    private record Folder(String scope, String platform, JSONObject summary, boolean chart) {}
    private final Map<String, Folder> folders = Collections.synchronizedMap(new LinkedHashMap<>());

    private void addFolders(List<MediaItem> items, JSONArray lists, String platform, boolean chart, String scope) {
        if (lists == null) return;
        for (int i = 0; i < lists.length() && items.size() < 100; i++) {
            JSONObject list = lists.optJSONObject(i);
            if (list == null || list.optString("id").isEmpty()) continue;
            String key = "list:" + UUID.randomUUID();
            synchronized (folders) {
                folders.put(key, new Folder(scope, platform, list, chart));
                if (folders.size() > 500) folders.remove(folders.keySet().iterator().next());
            }
            items.add(item(key, list.optString("name","歌单"), null, true));
        }
    }

    String carOwner() { return owner(); }
    JSONArray carDaily() throws Exception { return browse("daily", new ArrayList<>()); }
    void carSubmit(String scope, JSONArray tracks) { submit(new Batch(scope, tracks, -1, 0), 0); }

    private JSONArray browse(String parent, List<MediaItem> rows) throws Exception {
        if (CarPlatforms.menu(this, parent, rows)) return null;
        SharedPreferences store = getSharedPreferences(STORE, MODE_PRIVATE);
        String p = platform(), scope = owner();
        switch (parent) {
            case "recent":
                return scope.equals(store.getString("owner","")) ? new JSONArray(store.getString("recent","[]")) : new JSONArray();
            case "local": {
                JSONArray lists = new JSONArray(store.getString("lists","[]"));
                for (int i=0; i<lists.length(); i++) {
                    JSONObject list = lists.getJSONObject(i);
                    rows.add(item("local:"+list.getString("id"),list.optString("name"),null,true));
                }
                return null;
            }
            case "downloads": {
                JSONArray tracks = new JSONArray();
                File dir = OfflineDownload.directory(this,scope);
                File[] files = dir.listFiles((d,name)->name.endsWith(".json"));
                if (files != null && !"guest".equals(scope)) {
                    Arrays.sort(files, Comparator.comparingLong(File::lastModified).reversed());
                    for (File file : files) {
                        String name = file.getName();
                        OfflineDownload.Entry entry = OfflineDownload.read(this,dir,name.substring(0,name.length()-5),scope);
                        if (entry != null) tracks.put(entry.metadata());
                    }
                }
                return normalized(tracks,null);
            }
            case "liked": {
                JSONArray tracks = new JSONArray();
                Set<String> seen = new HashSet<>();
                for (int i=0; i<3; i++) {
                    if (Thread.currentThread().isInterrupted()) break;
                    try {
                        JSONArray accounts = i == 0 ? api.allAccountLiked() : i == 1 ? qq.allAccountLiked() : extra.allAccountLiked();
                        for (int j=0; j<accounts.length(); j++) {
                            JSONObject a = accounts.getJSONObject(j);
                            JSONArray songs = normalized(a.optJSONArray("tracks"), a.optString("platform"));
                            for (int k=0; k<songs.length(); k++) {
                                JSONObject t = songs.getJSONObject(k);
                                if (seen.add(t.optString("platform")+":"+t.optString("id"))) tracks.put(t);
                            }
                        }
                    } catch (Exception ignored) { /* Keep the available platforms. */ }
                }
                return tracks;
            }
            case "daily": {
                JSONArray songs;
                if ("qq".equals(p)) songs = qq.fetchDailyTracks().optJSONArray("data");
                else if ("qishui".equals(p)) songs = extra.fetchQishuiSceneFeed("default",-1);
                else if (!"netease".equals(p)) songs = extra.fetchDaily(p);
                else {
                    JSONObject response = api.request("/v3/discovery/recommend/songs",new JSONObject());
                    JSONObject data = response.optJSONObject("data");
                    songs = data == null ? response.optJSONArray("recommend") : data.optJSONArray("dailySongs");
                }
                return normalized(songs,p);
            }
            case "charts":
            case "library": {
                boolean charts = "charts".equals(parent);
                if ("netease".equals(p)) {
                    JSONObject data = charts ? api.request("/toplist",new JSONObject())
                        : api.request("/user/playlist",new JSONObject().put("uid",api.activeAccountId()).put("offset",0).put("limit",500));
                    addFolders(rows,data.optJSONArray(charts ? "list" : "playlist"),p,charts,scope);
                } else if (charts) {
                    JSONObject data = "qq".equals(p) ? qq.fetchExplore("排行榜",0) : extra.fetchExplore("排行榜",0,null,p);
                    addFolders(rows,data.optJSONArray("playlists"),p,true,scope);
                } else {
                    boolean isQQ = "qq".equals(p);
                    JSONObject data = isQQ ? qq.fetchLibrary() : extra.fetchLibrary();
                    addFolders(rows,new JSONArray().put(data.optJSONObject("likedPlaylist")),p,false,scope);
                    addFolders(rows,data.optJSONArray(isQQ ? "createdPlaylists":"created"),p,false,scope);
                    addFolders(rows,data.optJSONArray(isQQ ? "collectedPlaylists":"collected"),p,false,scope);
                }
                return null;
            }
            default:
                if (parent.startsWith("local:")) {
                    JSONArray lists = new JSONArray(store.getString("lists","[]"));
                    for (int i=0; i<lists.length(); i++) {
                        JSONObject list = lists.getJSONObject(i);
                        if (parent.equals("local:"+list.optString("id"))) return list.optJSONArray("tracks");
                    }
                    return null;
                }
                Folder folder = folders.get(parent);
                if (folder == null || !folder.scope.equals(scope) || !folder.platform.equals(p)) return null;
                JSONObject info = folder.summary;
                String id = info.getString("id");
                JSONObject detail;
                if ("netease".equals(p)) {
                    detail = api.request("/v6/playlist/detail",new JSONObject().put("id",Long.parseLong(id))
                        .put("n",2000).put("s",0)).getJSONObject("playlist");
                } else if ("qq".equals(p)) {
                    detail = (folder.chart ? qq.fetchToplistDetail(Integer.parseInt(id)) : qq.fetchPlaylistDetail(id))
                        .getJSONObject("playlist");
                } else {
                    detail = extra.fetchPlaylistDetail(id,folder.chart,info.optString("listId"),
                        info.optString("specialId"),info.optInt("sourceType"),p);
                }
                return normalized(detail.optJSONArray("tracks"),p);
        }
    }

    private static JSONArray normalized(JSONArray source, String platform) throws JSONException {
        JSONArray tracks = new JSONArray();
        if (source == null) return tracks;
        for (int i=0; i<source.length(); i++) {
            JSONObject raw = source.optJSONObject(i);
            if (raw == null) continue;
            JSONObject track = platform == null ? raw : PlaybackService.Engine.normalizeRadioTrack(raw,platform);
            if (track.optLong("id") == 0) continue;
            if (platform != null) track.put("platform",platform);
            if (track.optString("cover").isEmpty()) track.put("cover",track.optString("coverUrl"));
            tracks.put(track);
        }
        return tracks;
    }
}

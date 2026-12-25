package com.antunes.app;

import android.content.*;
import android.content.pm.PackageManager;
import android.media.MediaDescription;
import android.media.browse.MediaBrowser.MediaItem;
import android.os.*;
import android.service.media.MediaBrowserService;
import org.json.*;
import java.io.File;
import java.util.*;
import java.util.concurrent.*;

/** Android Auto browses metadata only. Playback and audio focus stay in PlaybackService. */
public final class CarBrowserService extends MediaBrowserService {
    private static final String ROOT = "root", STORE = "car-library";
    private static volatile CarBrowserService live;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService worker = Executors.newFixedThreadPool(2);
    private final Map<String, Batch> batches = new LinkedHashMap<>();
    private record Batch(String owner, JSONArray tracks, int current, long position) {}
    private record Selection(Batch batch, int index, String token) {}
    private Selection pending;
    private PlaybackService.Engine player;
    private boolean bound;
    private JSONArray lastQueue;
    private int lastIndex = -1, lastCount;
    private int generation;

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
        pending = null;
        batches.clear();
        folders.clear();
        lastQueue = null;
        notifyChildrenChanged(ROOT);
        for (String key : Arrays.asList("library","charts","liked","recent","downloads","daily","queue")) {
            notifyChildrenChanged(key);
        }
    }
    private MusicApi api;
    private QQMusicAuth qq;
    private ExtraPlatformAuth extra;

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
            if (data.has("lists")) service.notifyChildrenChanged("local");
            if (data.has("recent")) service.notifyChildrenChanged("recent");
        });
    }

    private final ServiceConnection connection = new ServiceConnection() {
        @Override public void onServiceConnected(ComponentName name, IBinder binder) {
            player = ((PlaybackService.SessionBinder) binder).service();
            if (enabled(CarBrowserService.this)) player.carBrowser = CarBrowserService.this;
            player.updateSession();
            setSessionToken(player.session.getSessionToken());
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
        return new BrowserRoot(ROOT, null);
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
        MediaDescription description = new MediaDescription.Builder().setMediaId(id)
            .setTitle(title).setSubtitle(subtitle).build();
        return new MediaItem(description, folder ? MediaItem.FLAG_BROWSABLE : MediaItem.FLAG_PLAYABLE);
    }

    @Override public void onLoadChildren(String parent, Result<List<MediaItem>> result) {
        if (!enabled(this) || live != this) { result.sendResult(Collections.emptyList()); return; }
        if (ROOT.equals(parent)) {
            result.sendResult(Arrays.asList(
                item("queue","播放队列",null,true), item("recent","最近播放",null,true),
                item("daily","每日推荐",null,true), item("radio","私人漫游",null,false),
                item("charts","排行榜",null,true), item("library","我的歌单",null,true),
                item("liked","全平台收藏",null,true), item("local","本地聚合",null,true),
                item("downloads","已下载",null,true)));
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
                    if (tracks != null) batch = new Batch(scope, tracks, -1, 0);
                }
            } catch (Exception unavailable) { rows.clear(); }
            Batch loaded = batch;
            main.post(() -> {
                if (live != this || requestGeneration != generation || !enabled(this) || !scope.equals(owner())) {
                    result.sendResult(Collections.emptyList());
                } else if (loaded == null) result.sendResult(rows);
                else {
                    String id = remember(loaded);
                    result.sendResult(page(id, loaded, 0));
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
            rows.add(item("song:"+id+":"+i, t.optString("name"), t.optString("artist"), false));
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

    private JSONArray browse(String parent, List<MediaItem> rows) throws Exception {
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

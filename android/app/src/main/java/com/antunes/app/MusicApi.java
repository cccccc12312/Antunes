package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.BitmapFactory;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import android.util.Log;
import org.json.*;
import javax.crypto.*;
import javax.crypto.spec.GCMParameterSpec;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.*;
import java.util.*;

final class MusicApi {
    private static final SecureRandom RANDOM = new SecureRandom();
    private static MusicApi shared;
    static synchronized MusicApi shared(Context context) throws Exception { if(shared==null)shared=new MusicApi(context.getApplicationContext());return shared; }
    private final Context appContext;
    private final SharedPreferences prefs;
    private JSONObject cookies;
    private long activeAccountId;
    private String loginAttempt;
    private JSONObject loginCandidate;
    private long epoch = 0;
    static final int MAX_COVER_BYTES = 768 * 1024;
    private static final Set<String> PATHS = Compat.setOf(
        "/personalized/playlist", "/v1/discovery/recommend/resource", "/v3/discovery/recommend/songs",
        "/homepage/block/page",
        "/top/song",
        "/personalized/newsong",
        "/simi/song",
        "/toplist", "/album/new", "/toplist/artist", "/playlist/list", "/playlist/highquality/list",
        "/v6/playlist/detail", "/v3/song/detail", "/cloudsearch/pc", "/search/suggest/web", "/search/defaultkeyword/get",
        "/search/hot/detail", "/search/hot",
        "/song/enhance/player/url/v1", "/song/enhance/player/url", "/song/enhance/download/url/v1", "/song/lyric/v1", "/song/lyric", "/song/chorus",
        "/login/qrcode/unikey", "/login/qrcode/client/login", "/nuser/account/get", "/login/token/refresh",
        "/sms/captcha/sent", "/w/login/cellphone", "/logout", "/user/playlist", "/song/like/get",         "/album/sublist", "/artist/sublist", "/playmode/intelligence/list",
        "/playlist/create", "/playlist/desc/update", "/playlist/remove", "/playlist/subscribe", "/playlist/unsubscribe", "/playlist/manipulate/tracks",
        "/album/sub", "/album/unsub", "/artist/sub", "/artist/unsub", "/v1/artist/songs", "/v1/discovery/simiSong",
        "/v1/radio/get", "/radio/trash/add", "/v1/play/record", "/msg/private/users", "/msg/private/history", "/msg/private/send",
        "/v1/comment/like", "/v1/comment/unlike", "/radio/like", "/like", "/cloud/get", "/cloud/del", "/play-record/song/list", "/feedback/weblog");
    MusicApi(Context context) throws Exception {
        appContext = context.getApplicationContext();
        prefs = context.getSharedPreferences("api", Context.MODE_PRIVATE);
        String device = prefs.getString("device", "");
        if (device.isEmpty()) { byte[] b = new byte[26]; new SecureRandom().nextBytes(b); prefs.edit().putString("device", RequestCrypto.hex(b).toUpperCase(Locale.ROOT)).commit(); }
        String saved = prefs.getString("auth", "");
        JSONObject loadedCookies = new JSONObject();
        if (!saved.isEmpty()) {
            try {
                loadedCookies = new JSONObject(open(saved));
            } catch (Exception e) {
                Log.w("Antunes", "MusicApi auth decrypt failed", e);
            }
        }
        cookies = loadedCookies;
        activeAccountId = loggedIn() ? prefs.getLong("active-account", 0) : 0;
    }
    static final Object KEYSTORE_LOCK = new Object();
    static SecretKey getOrCreateAuthKey(boolean forceRecreate) throws Exception {
        synchronized (KEYSTORE_LOCK) {
            KeyStore ks = KeyStore.getInstance("AndroidKeyStore"); ks.load(null);
            if (forceRecreate && ks.containsAlias("kumone-auth")) {
                try { ks.deleteEntry("kumone-auth"); } catch (Exception ignored) {}
            }
            if (!forceRecreate && ks.containsAlias("kumone-auth")) {
                Key k = ks.getKey("kumone-auth", null);
                if (k instanceof SecretKey) return (SecretKey) k;
            }
            KeyGenerator gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
            gen.init(new KeyGenParameterSpec.Builder("kumone-auth", KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT).setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
            return gen.generateKey();
        }
    }
    private SecretKey key() throws Exception {
        return getOrCreateAuthKey(false);
    }
    private String seal(String plain) throws Exception {
        byte[] bytes = plain.getBytes(StandardCharsets.UTF_8);
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.ENCRYPT_MODE, key());
            return Base64.encodeToString(c.getIV(), Base64.NO_WRAP) + ":" + Base64.encodeToString(c.doFinal(bytes), Base64.NO_WRAP);
        } catch (GeneralSecurityException e) {
            SecretKey fresh = getOrCreateAuthKey(true);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.ENCRYPT_MODE, fresh);
            return Base64.encodeToString(c.getIV(), Base64.NO_WRAP) + ":" + Base64.encodeToString(c.doFinal(bytes), Base64.NO_WRAP);
        }
    }
    private String open(String value) throws Exception {
        String[] parts = value.split(":", 2); Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, Base64.decode(parts[0], Base64.NO_WRAP)));
        return new String(c.doFinal(Base64.decode(parts[1], Base64.NO_WRAP)), StandardCharsets.UTF_8);
    }
    synchronized long sessionEpoch() { return epoch; }
    synchronized boolean loggedIn() { return !cookies.optString("MUSIC_U").isEmpty(); }
    synchronized JSONObject activeReportCredentials() throws JSONException {
        if (!loggedIn()) return null;
        return new JSONObject().put("MUSIC_U", cookies.optString("MUSIC_U"))
                .put("__csrf", cookies.optString("__csrf"));
    }

    private synchronized void saveCookies(JSONObject value) throws Exception {
        String encoded = seal(value.toString());
        if (!prefs.edit().putString("auth", encoded).commit()) throw new IOException("登录状态保存失败");
        cookies = value;
    }
    private JSONArray readAccounts() throws Exception {
        String encoded = prefs.getString("saved-accounts", "");
        if (encoded.isEmpty()) return new JSONArray();
        try {
            return new JSONArray(open(encoded));
        } catch (Exception e) {
            Log.w("Antunes", "MusicApi saved-accounts decrypt failed", e);
            return new JSONArray();
        }
    }

    static JSONArray updatingAccounts(JSONArray accounts, JSONObject profile, JSONObject authentication) throws Exception {
        return updatingAccounts(accounts, profile, authentication, 0);
    }

    static JSONArray updatingAccounts(JSONArray accounts, JSONObject profile, JSONObject authentication, int otherPlatformCount) throws Exception {
        long id = profile.optLong("userId");
        if (id <= 0 || authentication.optString("MUSIC_U").isEmpty()) throw new IOException("需要登录");
        String avatarUrl = profile.optString("avatarUrl", "");
        JSONObject record = new JSONObject().put("id", id).put("nickname", profile.optString("nickname")).put("avatarUrl", avatarUrl).put("auth", authentication);
        if (profile.has("vipType")) record.put("vipType", profile.optInt("vipType"));
        for (int i = 0; i < accounts.length(); i++) {
            JSONObject existing = accounts.getJSONObject(i);
            if (existing.getLong("id") == id) {
                if (avatarUrl.isEmpty()) record.put("avatarUrl", existing.optString("avatarUrl", ""));
                if (record.optString("nickname").trim().isEmpty()) record.put("nickname", existing.optString("nickname"));
                if (!record.has("vipType") && existing.has("vipType")) record.put("vipType", existing.optInt("vipType"));
                return accounts.put(i, record);
            }
        }
        if (accounts.length() + otherPlatformCount >= 10) throw new IOException("最多保存十个账号，请先移除一个");
        return accounts.put(record);
    }

    synchronized List<PlaybackSources.Account> savedPlaybackAccounts() throws Exception {
        List<PlaybackSources.Account> result = new ArrayList<>();
        JSONArray rows = readAccounts();
        for (int i=0;i<rows.length();i++) {
            JSONObject row = rows.getJSONObject(i), auth = row.optJSONObject("auth");
            if (auth != null && !auth.optString("MUSIC_U").isEmpty())
                result.add(new PlaybackSources.Account("netease",row.getString("id"),row.has("vipType") ? row.optInt("vipType")>0 : null,auth));
        }
        return result;
    }

    /**
     * 其他已登录网易云账号创建的歌单：用该账号自己的 cookies 请求，generation=-1 表示不读也不写全局会话。
     * QQ 音乐不在本方法范围内（歌单接口需要 QQ 客户端签名，iOS 侧同样跳过）。
     */
    synchronized JSONArray otherAccountPlaylists(long skipUid) {
        return otherAccountPlaylists(skipUid, null);
    }

    /** 可参与「展示其他已登录账号的歌单」的网易云账号清单（不含当前 uid）。 */
    synchronized JSONArray otherAccountScopes(long skipUid) {
        JSONArray out = new JSONArray();
        JSONArray accounts;
        try { accounts = readAccounts(); } catch (Exception e) { return out; }
        for (int i = 0; i < accounts.length(); i++) {
            JSONObject entry = accounts.optJSONObject(i);
            if (entry == null) continue;
            long uid = entry.optLong("id", 0);
            JSONObject auth = entry.optJSONObject("auth");
            if (uid <= 0 || uid == skipUid || auth == null || auth.optString("MUSIC_U").isEmpty()) continue;
            try {
                out.put(new JSONObject().put("platform", "netease").put("accountId", String.valueOf(uid))
                    .put("scope", "netease:" + uid)
                    .put("nickname", entry.optString("nickname", "")));
            } catch (Exception ignored) {}
        }
        return out;
    }

    /**
     * 只读借用另一个已登录网易云账号的凭证发请求。
     * 多平台推荐页里当前平台可能是 QQ/酷狗，但网易云那一块仍应该用网易云账号自己的会话
     * 取它自己的推荐内容；借来的凭证只用于这次请求，不改变当前激活账号。
     */
    synchronized JSONObject requestAs(long uid, String path, JSONObject payload) throws Exception {
        if (uid <= 0) throw new IOException("账号无效");
        if (!allowedPath(path)) throw new IOException("未识别的接口: " + path);
        JSONArray accounts = readAccounts();
        for (int i = 0; i < accounts.length(); i++) {
            JSONObject entry = accounts.optJSONObject(i);
            if (entry == null || entry.optLong("id", 0) != uid) continue;
            JSONObject auth = entry.optJSONObject("auth");
            if (auth == null || auth.optString("MUSIC_U").isEmpty()) break;
            return transport(path, payload == null ? new JSONObject() : payload,
                new JSONObject(auth.toString()), -1, false, false);
        }
        throw new IOException("该网易云账号未登录");
    }

    /** 读取每个已登录网易云账号的「我喜欢的音乐」，供「全平台收藏」只读聚合。 */
    synchronized JSONArray allAccountLiked() throws Exception {
        JSONArray out = new JSONArray();
        JSONArray accounts = readAccounts();
        for (int i = 0; i < accounts.length(); i++) {
            JSONObject entry = accounts.optJSONObject(i);
            if (entry == null) continue;
            long uid = entry.optLong("id", 0);
            JSONObject auth = entry.optJSONObject("auth");
            if (uid <= 0 || auth == null || auth.optString("MUSIC_U").isEmpty()) continue;
            JSONObject item = new JSONObject()
                .put("platform", "netease")
                .put("accountId", String.valueOf(uid))
                .put("nickname", entry.optString("nickname", ""))
                .put("avatarUrl", entry.optString("avatarUrl", ""));
            try {
                JSONObject playlistResp = requestAs(uid, "/user/playlist",
                    new JSONObject().put("uid", uid).put("limit", 1000).put("offset", 0).put("total", true));
                JSONArray playlists = playlistResp.optJSONArray("playlist");
                JSONObject liked = null;
                if (playlists != null) {
                    for (int j = 0; j < playlists.length(); j++) {
                        JSONObject pl = playlists.optJSONObject(j);
                        if (pl == null) continue;
                        String name = pl.optString("name", "");
                        if (pl.optInt("specialType", 0) == 5 || "我喜欢的音乐".equals(name) || "我喜欢".equals(name)) {
                            liked = pl;
                            if (pl.optInt("specialType", 0) == 5) break;
                        }
                    }
                }
                if (liked == null) throw new IOException("未找到喜欢的音乐");
                String playlistId = liked.optString("id", "");
                item.put("playlistId", playlistId);
                item.put("playlistName", liked.optString("name", "我喜欢的音乐"));
                JSONObject detail = requestAs(uid, "/v6/playlist/detail",
                    new JSONObject().put("id", playlistId).put("n", 100000).put("s", 8));
                JSONObject info = detail.optJSONObject("playlist");
                if (info == null) throw new IOException("喜欢歌单暂不可用");
                JSONArray tracks = info.optJSONArray("tracks");
                if (tracks == null) tracks = new JSONArray();
                JSONArray ids = info.optJSONArray("trackIds");
                if (ids != null && ids.length() > tracks.length()) {
                    JSONArray all = new JSONArray();
                    JSONArray chunk = new JSONArray();
                    for (int j = 0; j < ids.length(); j++) {
                        JSONObject ref = ids.optJSONObject(j);
                        long sid = ref != null ? ref.optLong("id", 0) : ids.optLong(j, 0);
                        if (sid <= 0) continue;
                        chunk.put(new JSONObject().put("id", sid));
                        if (chunk.length() < 400 && j + 1 < ids.length()) continue;
                        JSONObject songResp = requestAs(uid, "/v3/song/detail",
                            new JSONObject().put("c", chunk.toString()));
                        JSONArray songs = songResp.optJSONArray("songs");
                        if (songs != null) {
                            for (int k = 0; k < songs.length(); k++) all.put(songs.get(k));
                        }
                        chunk = new JSONArray();
                        if (all.length() >= ids.length()) break;
                    }
                    if (all.length() > 0) tracks = all;
                }
                item.put("tracks", tracks);
            } catch (Exception error) {
                String message = error.getMessage();
                item.put("error", message == null || message.isEmpty() ? "网易云收藏同步失败" : message);
            }
            out.put(item);
        }
        return out;
    }

    /** @param exclude 形如 netease:599449991 的账号作用域，命中的账号直接不发请求。 */
    synchronized JSONArray otherAccountPlaylists(long skipUid, JSONArray exclude) {
        java.util.Set<String> skip = new java.util.HashSet<>();
        if (exclude != null) for (int i = 0; i < exclude.length(); i++) skip.add(exclude.optString(i, ""));
        JSONArray out = new JSONArray();
        JSONArray accounts;
        try { accounts = readAccounts(); } catch (Exception e) { return out; }
        for (int i = 0; i < accounts.length(); i++) {
            JSONObject entry = accounts.optJSONObject(i);
            if (entry == null) continue;
            long uid = entry.optLong("id", 0);
            JSONObject auth = entry.optJSONObject("auth");
            if (uid <= 0 || uid == skipUid || auth == null || auth.optString("MUSIC_U").isEmpty()) continue;
            if (skip.contains("netease:" + uid)) continue;
            try {
                JSONObject resp = transport("/user/playlist",
                    new JSONObject().put("uid", uid).put("limit", 500).put("offset", 0),
                    new JSONObject(auth.toString()), -1, false, false);
                JSONArray rows = resp.optJSONArray("playlist");
                if (rows == null) continue;
                for (int j = 0; j < rows.length(); j++) {
                    JSONObject pl = rows.optJSONObject(j);
                    if (pl == null) continue;
                    JSONObject creator = pl.optJSONObject("creator");
                    if (creator == null || creator.optLong("userId") != uid) continue;
                    out.put(new JSONObject()
                        .put("platform", "netease")
                        .put("accountId", String.valueOf(uid))
                        .put("name", pl.optString("name", ""))
                        .put("trackCount", pl.optInt("trackCount", 0))
                        .put("coverUrl", pl.optString("coverImgUrl", ""))
                        .put("playlistId", String.valueOf(pl.optLong("id", 0))));
                }
            } catch (Exception ignored) {}
        }
        return out;
    }

    JSONObject savedPlaybackRequest(PlaybackSources.Account account, String path, JSONObject payload) throws Exception {
        if (!"netease".equals(account.platform()) || !Compat.setOf("/nuser/account/get","/cloudsearch/pc","/song/enhance/player/url/v1").contains(path))
            throw new IOException("无效的播放账号请求");
        return transport(path,payload,new JSONObject(account.credentials().toString()),-1,false,true);
    }

    long likedPlaylistId(String accountId) throws Exception {
        long uid = Long.parseLong(accountId);
        JSONArray rows = requestAs(uid, "/user/playlist",
                new JSONObject().put("uid", uid).put("limit", 1000).put("offset", 0)).optJSONArray("playlist");
        for (int i = 0; rows != null && i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null || row.optInt("specialType") != 5) continue;
            JSONObject creator = row.optJSONObject("creator");
            if (creator != null && creator.optLong("userId") == uid) return row.getLong("id");
        }
        throw new IOException("未找到该账号的我喜欢歌单");
    }

    JSONObject otherAccountModifyPlaylist(String accountId, long pid, JSONArray trackIds, boolean add) throws Exception {
        long targetUid = 0L;
        try { targetUid = Long.parseLong(accountId == null ? "" : accountId.trim()); } catch (Exception ignored) {}
        if (targetUid <= 0 || pid <= 0 || trackIds == null || trackIds.length() == 0) {
            throw new IOException("歌单或歌曲参数无效");
        }
        JSONObject auth = null;
        synchronized (this) {
            JSONArray accounts = readAccounts();
            for (int i = 0; i < accounts.length(); i++) {
                JSONObject entry = accounts.optJSONObject(i);
                if (entry != null && entry.optLong("id", 0) == targetUid) {
                    JSONObject a = entry.optJSONObject("auth");
                    if (a != null && !a.optString("MUSIC_U").isEmpty()) auth = new JSONObject(a.toString());
                    break;
                }
            }
        }
        if (auth == null) throw new IOException("该网易云账号未登录或凭证已失效");
        JSONObject payload = new JSONObject()
            .put("op", add ? "add" : "del")
            .put("pid", pid)
            .put("trackIds", trackIds.toString())
            .put("imme", "true");
        JSONObject res = transport("/playlist/manipulate/tracks", payload, auth, -1, false, false);
        int code = res.optInt("code", 200);
        if (code == 512 && add) {
            JSONArray doubled = new JSONArray();
            for (int i = 0; i < trackIds.length(); i++) doubled.put(trackIds.opt(i));
            for (int i = 0; i < trackIds.length(); i++) doubled.put(trackIds.opt(i));
            JSONObject retryPayload = new JSONObject()
                .put("op", "add")
                .put("pid", pid)
                .put("trackIds", doubled.toString())
                .put("imme", "true");
            res = transport("/playlist/manipulate/tracks", retryPayload, auth, -1, false, false);
            code = res.optInt("code", 200);
        }
        if (code != 200) {
            String msg = res.optString("message", "").trim();
            throw new IOException(msg.isEmpty() ? ("添加到网易云歌单失败 (" + code + ")") : msg);
        }
        return res;
    }

    /** 同步当前网易云账号自建歌单内歌曲顺序到官方服务器。 */
    JSONObject reorderPlaylistTracks(long pid, JSONArray trackIds) throws Exception {
        if (!loggedIn()) throw new IOException("请先登录网易云音乐");
        if (pid <= 0 || trackIds == null || trackIds.length() == 0) throw new IOException("参数无效");
        JSONObject payload = new JSONObject()
            .put("op", "update")
            .put("pid", pid)
            .put("trackIds", trackIds.toString())
            .put("imme", "true");
        JSONObject res = transport("/playlist/manipulate/tracks", payload, cookies, -1, false, false);
        int code = res.optInt("code", 200);
        if (code != 200) {
            String msg = res.optString("message", "").trim();
            throw new IOException(msg.isEmpty() ? ("歌单排序同步失败 (" + code + ")") : msg);
        }
        return res;
    }

    synchronized int savedAccountCount() {
        try { return readAccounts().length(); } catch (Exception e) { return 0; }
    }

    /** 登录数据搬运：已保存账号的原始记录，不读取也不改动激活账号。 */
    synchronized JSONArray savedLoginRecords() throws Exception {
        return new JSONArray(readAccounts().toString());
    }

    /** 只补新账号，写回时沿用当前生效的凭证与激活账号。 */
    synchronized int importLoginRecords(JSONArray incoming) throws Exception {
        if (incoming == null || incoming.length() == 0) return 0;
        JSONArray accounts = readAccounts();
        Set<Long> existing = new HashSet<>();
        for (int i = 0; i < accounts.length(); i++) {
            JSONObject entry = accounts.optJSONObject(i);
            if (entry != null) existing.add(entry.optLong("id"));
        }
        int added = 0;
        for (int i = 0; i < incoming.length(); i++) {
            JSONObject row = incoming.optJSONObject(i);
            if (row == null) continue;
            JSONObject auth = row.optJSONObject("auth");
            long id = row.optLong("id");
            if (id <= 0 || auth == null || auth.optString("MUSIC_U").isEmpty() || !existing.add(id)) continue;
            JSONObject record = new JSONObject().put("id", id)
                .put("nickname", row.optString("nickname"))
                .put("avatarUrl", row.optString("avatarUrl", ""))
                .put("auth", auth);
            if (row.has("vipType")) record.put("vipType", row.optInt("vipType"));
            accounts.put(record);
            added++;
        }
        if (added > 0) commitAccounts(accounts, cookies == null ? new JSONObject() : cookies, activeAccountId);
        return added;
    }

    synchronized long activeAccountId() {
        return loggedIn() ? activeAccountId : 0L;
    }

    synchronized String activeAccountNickname() {
        if (!loggedIn() || activeAccountId <= 0) return "";
        try {
            JSONArray saved = readAccounts();
            for (int i = 0; i < saved.length(); i++) {
                JSONObject entry = saved.getJSONObject(i);
                if (entry.getLong("id") == activeAccountId) return entry.optString("nickname", "").trim();
            }
        } catch (Exception ignored) {}
        return "";
    }

    synchronized void deactivateForSwitch() throws Exception {
        if (loggedIn() || activeAccountId > 0) {
            JSONArray accounts = readAccounts();
            if (activeAccountId > 0 && loggedIn()) {
                for (int i = 0; i < accounts.length(); i++) {
                    JSONObject entry = accounts.getJSONObject(i);
                    if (entry.getLong("id") == activeAccountId) {
                        entry.put("auth", cookies);
                        break;
                    }
                }
            }
            commitAccounts(accounts, new JSONObject(), 0);
            loginAttempt = null;
            loginCandidate = null;
            epoch++;
        }
    }

    private void commitAccounts(JSONArray accounts, JSONObject authentication, long id) throws Exception {
        if (!prefs.edit().putString("saved-accounts", seal(accounts.toString()))
                .putString("auth", seal(authentication.toString())).putLong("active-account", id).commit()) {
            throw new IOException("登录状态保存失败");
        }
        cookies = authentication;
        activeAccountId = id;
    }

    synchronized JSONArray listAccounts() throws Exception {
        JSONArray saved = readAccounts(), result = new JSONArray();
        for (int i = 0; i < saved.length(); i++) {
            JSONObject entry = saved.getJSONObject(i);
            long id = entry.getLong("id");
            // 保存的 cookies 里没有 MUSIC_U 就是凭证已经失效，只能在列表里提示，账号本身仍可切换。
            boolean expired = entry.optJSONObject("auth") == null
                || entry.optJSONObject("auth").optString("MUSIC_U").isEmpty();
            if (expired) AccountSessionHealth.markExpired(appContext, "netease", String.valueOf(id));
            else AccountSessionHealth.clearExpired(appContext, "netease", String.valueOf(id));
            result.put(new JSONObject()
                .put("id", id)
                .put("nickname", entry.optString("nickname"))
                .put("avatarUrl", entry.optString("avatarUrl", ""))
                .put("active", loggedIn() && id == activeAccountId)
                .put("sessionExpired", expired)
                .put("platform", "netease"));
        }
        return result;
    }

    private static JSONArray withoutAccount(JSONArray accounts, long id) throws JSONException {
        JSONArray result = new JSONArray();
        for (int i = 0; i < accounts.length(); i++) {
            JSONObject entry = accounts.getJSONObject(i);
            if (entry.getLong("id") != id) result.put(entry);
        }
        return result;
    }

    synchronized void removeAccount(long id, long submittedSession) throws Exception {
        requireSession(submittedSession);
        if (id <= 0 || id == activeAccountId) throw new IOException("请先切换或退出当前账号");
        commitAccounts(withoutAccount(readAccounts(), id), cookies, activeAccountId);
    }

    private void requireSession(long submittedSession) throws IOException {
        if (submittedSession != epoch) throw new IOException("登录状态已改变，请重试");
    }

    synchronized void logout(long submittedSession) throws Exception {
        requireSession(submittedSession);
        commitAccounts(withoutAccount(readAccounts(), activeAccountId), new JSONObject(), 0);
        loginAttempt = null;
        loginCandidate = null;
        epoch++;
    }

    synchronized JSONObject status() throws JSONException {
        return new JSONObject().put("loggedIn", loggedIn()).put("accountSwitching", true);
    }

    JSONObject switchAccount(long id, long submittedSession) throws Exception {
        JSONObject result;
        try {
            JSONObject candidate = null;
            synchronized (this) {
                requireSession(submittedSession);
                JSONArray accounts = readAccounts();
                for (int i = 0; i < accounts.length(); i++) {
                    JSONObject entry = accounts.getJSONObject(i);
                    if (entry.getLong("id") == id) candidate = entry.getJSONObject("auth");
                }
            }
            if (candidate == null) throw new IOException("未找到已保存的账号");
            result = verifyAndInstall(candidate, id, submittedSession, null, 0);
        } catch (IOException e) {
            if (isAuthFailure(e.getMessage())) AccountSessionHealth.markExpired(appContext, "netease", String.valueOf(id));
            throw e;
        }
        AccountSessionHealth.clearExpired(appContext, "netease", String.valueOf(id));
        return result;
    }

    // 只有「需要重新登录」这一类失败才算凭证失效；网络错误、会话变更、找不到账号都不算。
    private static boolean isAuthFailure(String message) {
        return message != null && (message.contains("需要登录")
            || message.contains("登录已失效") || message.contains("登录尚未确认"));
    }

    private JSONObject verifyAndInstall(JSONObject candidate, long expectedId, long submittedSession, String attempt, int otherPlatformCount) throws Exception {
        if (candidate.optString("MUSIC_U").isEmpty()) throw new IOException("登录尚未确认，请重试");
        JSONObject result = transport("/nuser/account/get", new JSONObject(), candidate, -1, false, true);
        JSONObject profile = result.optJSONObject("profile");
        if (profile == null || profile.optLong("userId") <= 0
                || (expectedId > 0 && profile.optLong("userId") != expectedId)) {
            throw new IOException("登录已失效，请重新登录此账号");
        }
        synchronized (this) {
            requireSession(submittedSession);
            if (attempt != null) requireLoginAttempt(attempt);
            JSONArray accounts = readAccounts();
            boolean stillSaved = expectedId == 0;
            for (int i = 0; i < accounts.length(); i++) {
                JSONObject entry = accounts.getJSONObject(i);
                long entryId = entry.getLong("id");
                if (entryId == expectedId) stillSaved = true;
                // Keep the active slot's latest refreshed credentials before replacing it.
                if (entryId == activeAccountId && loggedIn()) entry.put("auth", cookies);
            }
            if (!stillSaved) throw new IOException("未找到已保存的账号");
            commitAccounts(updatingAccounts(accounts, profile, candidate, otherPlatformCount), candidate, profile.getLong("userId"));
            loginAttempt = null;
            loginCandidate = null;
            epoch++;
        }
        return result;
    }

    synchronized void beginLogin(String attempt, long submittedSession) throws IOException {
        requireSession(submittedSession);
        if (attempt.length() != 36) throw new IOException("无效的登录操作");
        loginAttempt = attempt;
        loginCandidate = new JSONObject();
    }

    synchronized void cancelLogin(String attempt) {
        if (attempt.equals(loginAttempt)) {
            loginAttempt = null;
            loginCandidate = null;
        }
    }

    private void requireLoginAttempt(String attempt) throws IOException {
        if (!attempt.equals(loginAttempt)) throw new IOException("登录已取消，请重试");
    }

    private synchronized JSONObject loginCredentials(String attempt, long submittedSession) throws Exception {
        requireSession(submittedSession);
        requireLoginAttempt(attempt);
        return new JSONObject(loginCandidate.toString());
    }

    JSONObject loginRequest(String path, JSONObject payload, String attempt, long submittedSession) throws Exception {
        if (!Compat.setOf("/login/qrcode/unikey", "/login/qrcode/client/login", "/sms/captcha/sent", "/w/login/cellphone").contains(path)) {
            throw new IOException("无效的登录操作");
        }
        JSONObject candidate = loginCredentials(attempt, submittedSession);
        JSONObject result = transport(path, payload, candidate, -1, false, true);
        if ("/w/login/cellphone".equals(path)) {
            int code = result.optInt("code", 200);
            String msg = result.optString("message", result.optString("msg", ""));
            boolean shouldFallback = code != 200 && (code == -460 || code == -462 || code == 8821 || code == 502
                || msg.contains("升级新版本") || msg.contains("切换其他登录方式"));
            if (shouldFallback) {
                result = transport(path, payload, candidate, -1, true, true);
            }
        }
        synchronized (this) {
            requireSession(submittedSession);
            requireLoginAttempt(attempt);
            loginCandidate = candidate;
        }
        return result;
    }

    void finishLogin(String attempt, long submittedSession, int otherPlatformCount) throws Exception {
        verifyAndInstall(loginCredentials(attempt, submittedSession), 0, submittedSession, attempt, otherPlatformCount);
    }

    JSONObject cookieLogin(String raw, String attempt, long submittedSession, int otherPlatformCount) throws Exception {
        JSONObject candidate = new JSONObject();
        for (String part : raw.split(";")) {
            String[] pair = part.trim().split("=", 2);
            if (!Compat.setOf("MUSIC_U", "__csrf").contains(pair[0])) continue;
            if (pair.length != 2 || candidate.has(pair[0]) || pair[1].isEmpty()) throw new Exception("Cookie 格式错误");
            for(char c:pair[1].toCharArray())if(c<0x21||c>0x7e||c=='"'||c==','||c=='\\')throw new Exception("Cookie 格式错误");
            candidate.put(pair[0], pair[1]);
        }
        if (candidate.optString("MUSIC_U").isEmpty()) throw new Exception("请输入包含 MUSIC_U 的有效 Cookie");
        synchronized (this) { requireSession(submittedSession); requireLoginAttempt(attempt); }
        return verifyAndInstall(candidate, 0, submittedSession, attempt, otherPlatformCount);
    }
    static boolean allowedPath(String path) {
        if (path == null) return false;
        // 查询串/片段不参与白名单比对，避免 /xxx?a=1 这类写法被误判成未知接口。
        String bare = path.split("[?#]")[0];
        return PATHS.contains(bare) || bare.matches("/(v1/(album|artist)|artist/albums)/[0-9]+") || bare.matches("/v1/resource/comments/R_SO_4_[0-9]+");
    }
    // Isolated, read-only catalog queries. Never attach or update the user's login cookies.
    JSONObject styleCatalog(String path, JSONObject payload) throws Exception {
        if (!Compat.setOf("/cloudsearch/pc","/v1/discovery/simiSong","/v3/song/detail",
                "/discovery/simiPlaylist","/v6/playlist/detail").contains(path))
            throw new IOException("不支持的相似歌曲查询");
        return transport(path, payload, new JSONObject(), -1);
    }

    JSONObject request(String path, JSONObject payload) throws Exception {
        return request(path, payload, sessionEpoch());
    }
    JSONObject request(String path, JSONObject payload, long submittedSession) throws Exception {
        if (!allowedPath(path)) {
            Log.w("AntunesApi", "未识别的接口: " + path + " payload=" + payload);
            // 把路径带进提示，出错时一眼能看出是哪个接口，而不是只有一句「未识别的接口」。
            throw new Exception("未识别的接口: " + path);
        }
        JSONObject jar; long generation;
        synchronized (this) {
            // A queued private request must not inherit a newly logged-in account.
            String bare = path.split("[?#]")[0];
            boolean editing = bare.equals("/playlist/desc/update"), deleting = bare.equals("/playlist/remove");
            if (bare.startsWith("/login/qrcode/") || bare.equals("/w/login/cellphone") || bare.equals("/logout"))
                throw new IOException("请使用账号设置中的登录入口");
            requireSession(submittedSession);
            if ((editing || deleting) && !loggedIn()) throw new IOException("需要登录");
            if (editing) {
                if (payload.optLong("id") <= 0 || !(payload.opt("desc") instanceof String value) || value.length() > 1000)
                    throw new IOException("歌单简介无效");
            }
            jar = new JSONObject(cookies.toString());
            generation = epoch;
        }
        return transport(path, payload, jar, generation);
    }
    private synchronized JSONObject playlistCredentials(long submittedSession) throws Exception {
        if (submittedSession != epoch) throw new IOException("登录状态已改变，请重试");
        if (!loggedIn()) throw new IOException("需要登录");
        return new JSONObject(cookies.toString());
    }

    String updatePlaylistCover(long id, String encoded, long submittedSession) throws Exception {
        if (id <= 0 || encoded.length() > MAX_COVER_BYTES * 4 / 3 + 4) throw new IOException("封面图片无效");
        byte[] jpeg = Base64.decode(encoded, Base64.NO_WRAP);
        BitmapFactory.Options bounds = new BitmapFactory.Options();
        bounds.inJustDecodeBounds = true;
        BitmapFactory.decodeByteArray(jpeg, 0, jpeg.length, bounds);
        if (jpeg.length > MAX_COVER_BYTES || !"image/jpeg".equals(bounds.outMimeType)
                || bounds.outWidth < 1 || bounds.outWidth != bounds.outHeight || bounds.outWidth > 640)
            throw new IOException("封面图片无效");

        String key, token;
        Object coverId;
        try {
            JSONObject allocPayload = new JSONObject()
                    .put("bucket", "yyimgs").put("ext", "jpg").put("filename", "playlist.jpg")
                    .put("local", false).put("nos_product", 0).put("type", "other")
                    .put("return_body", "{\"code\":200,\"size\":\"$(ObjectSize)\"}");
            // eapi 优先：token 与 App 通道的登录态同源；拿不到再走 weapi。
            // eapi 与 weapi 都可能下发 token；只认纯 ASCII、非空的，哪条能给就用哪条。
            JSONObject slot = null;
            String slotToken = null;
            Object slotId = null;
            String[][] attempts = {{"eapi", "1"}, {"weapi", "0"}};
            for (String[] attempt : attempts) {
                boolean asEapi = "1".equals(attempt[1]);
                try {
                    JSONObject raw = asEapi
                            ? transport("/nos/token/alloc", allocPayload, playlistCredentials(submittedSession), submittedSession, true)
                            : transport("/nos/token/alloc", allocPayload, playlistCredentials(submittedSession), submittedSession);
                    JSONObject candidate = raw.getJSONObject("result");
                    String candidateToken = candidate.optString("token", "").replaceAll("[\\r\\n]", "").trim();
                    Object candidateId = candidate.opt("docId");
                    // NOS token 是「两段用空格连起来」的形态，允许中间出现空格，但首尾不行。
                    boolean tokenOk = candidateToken.matches("[!-~](?:[ -~]{0,4094}[!-~])?");
                    boolean idOk = candidateId != null && candidateId.toString().matches("[0-9]{1,24}");
                    Log.i("MusicApi", "cover alloc " + attempt[0] + " ok=" + (tokenOk && idOk));
                    if (tokenOk && idOk) { slot = candidate; slotToken = candidateToken; slotId = candidateId; break; }
                } catch (Exception attemptFailure) {
                    Log.w("MusicApi", "cover alloc " + attempt[0] + " failed: " + attemptFailure);
                }
            }
            if (slot == null) throw new IOException("封面上传凭证无效");
            key = playlistCoverPath(slot.getString("objectKey"));
            token = slotToken;
            coverId = slotId;
        } catch (Exception e) {
            Log.w("MusicApi", "cover alloc failed: " + e, e);
            playlistCredentials(submittedSession);
            throw new IOException("获取封面上传凭证失败，请重试", e);
        }
        playlistCredentials(submittedSession);
        String uploadHost = nosUploadHost("yyimgs");
        Log.i("MusicApi", "cover upload host=" + uploadHost + " bytes=" + jpeg.length);
        HttpURLConnection upload = (HttpURLConnection) new URL(uploadHost + "/yyimgs/" + key + "?offset=0&complete=true&version=1.0").openConnection();
        try {
            // 上传机常把请求转到真正的存储节点，禁跳转会被判成失败。
            upload.setInstanceFollowRedirects(true);
            upload.setConnectTimeout(15000);
            upload.setReadTimeout(20000);
            upload.setRequestMethod("POST");
            upload.setDoOutput(true);
            upload.setFixedLengthStreamingMode(jpeg.length);
            upload.setRequestProperty("x-nos-token", token);
            upload.setRequestProperty("Content-Type", "image/jpeg");
            try (OutputStream out = upload.getOutputStream()) { out.write(jpeg); }
            int uploadStatus = upload.getResponseCode();
            Log.i("MusicApi", "cover upload status=" + uploadStatus);
            if (uploadStatus < 200 || uploadStatus >= 400) throw new IOException("NOS response " + uploadStatus);
        } catch (IOException e) {
            Log.w("MusicApi", "cover upload failed: " + e.getMessage(), e);
            playlistCredentials(submittedSession);
            throw new IOException("图片上传失败，请重试", e);
        } finally { upload.disconnect(); }
        JSONObject result;
        try {
            result = transport("/playlist/cover/update", new JSONObject().put("id", id).put("coverImgId", coverId),
                    playlistCredentials(submittedSession), submittedSession);
        } catch (Exception e) {
            playlistCredentials(submittedSession);
            throw new IOException("更新歌单封面失败，请重试", e);
        }
        String url = result.optString("url").replaceFirst("^http:", "https:");
        if (url.matches("https://[A-Za-z0-9-]+\\.music\\.126\\.net/[^\\s]+")) return url;
        return "https://p1.music.126.net/" + key;
    }

    // NOS 上传域名由 LBS 下发，nosup-hz1 只是兜底。
    private static String nosUploadHost(String bucket) {
        String fallback = "https://nosup-hz1.127.net";
        HttpURLConnection con = null;
        try {
            con = (HttpURLConnection) new URL("https://wanproxy.127.net/lbs?version=1.0&bucketname=" + bucket).openConnection();
            con.setConnectTimeout(5000);
            con.setReadTimeout(5000);
            if (con.getResponseCode() != 200) return fallback;
            java.io.ByteArrayOutputStream buffer = new java.io.ByteArrayOutputStream();
            try (java.io.InputStream in = con.getInputStream()) {
                byte[] chunk = new byte[4096];
                int read;
                while ((read = in.read(chunk)) > 0) buffer.write(chunk, 0, read);
            }
            JSONArray hosts = new JSONObject(buffer.toString("UTF-8")).optJSONArray("upload");
            if (hosts == null || hosts.length() == 0) return fallback;
            String host = hosts.optString(0, "").trim().replaceAll("/+$", "");
            if (host.isEmpty()) return fallback;
            // LBS 常下发 http://，Android 默认拦明文；统一升到 https（同一台机器 443 可用）。
            host = host.replaceFirst("^http://", "https://");
            return host.startsWith("https://") ? host : "https://" + host;
        } catch (Exception e) {
            return fallback;
        } finally {
            if (con != null) con.disconnect();
        }
    }

    private static String playlistCoverPath(String key) throws IOException {
        if (key.isEmpty() || key.getBytes(StandardCharsets.UTF_8).length > 512) throw new IOException("无效图片路径");
        String relative = key.startsWith("/") ? key.substring(1) : key;
        StringJoiner path = new StringJoiner("/");
        for (String part : relative.split("/", -1)) {
            if (part.isEmpty() || part.equals(".") || part.equals("..")) throw new IOException("无效图片路径");
            path.add(URLEncoder.encode(part, "UTF-8").replace("+", "%20").replace("*", "%2A").replace("%7E", "~"));
        }
        return path.toString();
    }

    private JSONObject transport(String path, JSONObject payload, JSONObject jar, long generation) throws Exception {
        return transport(path, payload, jar, generation, false);
    }

    private JSONObject transport(String path, JSONObject payload, JSONObject jar, long generation, boolean forceEapi) throws Exception {
        return transport(path, payload, jar, generation, forceEapi, false);
    }

    private JSONObject transport(String path, JSONObject payload, JSONObject jar, long generation, boolean forceEapi, boolean captureLogin) throws Exception {
        return transport(path, payload, jar, generation, forceEapi, captureLogin, false);
    }

    private JSONObject transport(String path, JSONObject payload, JSONObject jar, long generation,
                                 boolean forceEapi, boolean captureLogin, boolean webDetail) throws Exception {
        return transport(path, payload, jar, generation, forceEapi, captureLogin, webDetail, false);
    }

    private JSONObject transport(String path, JSONObject payload, JSONObject jar, long generation,
                                 boolean forceEapi, boolean captureLogin, boolean webDetail, boolean fallbackPcMedia) throws Exception {
        JSONObject payloadCopy = new JSONObject(payload.toString());
        boolean retryDetail = !webDetail && !captureLogin && path.matches("/v1/(album|artist)/[0-9]+");
        boolean plain = webDetail || Compat.setOf("/artist/sub", "/artist/unsub").contains(path);
        boolean webEncrypted = !forceEapi && (path.equals("/nos/token/alloc") || path.equals("/playlist/cover/update")
            || path.equals("/sms/captcha/sent") || path.equals("/w/login/cellphone"));
        boolean web = plain || webEncrypted;
        String host = web ? "music.163.com" : "interface.music.163.com";
        boolean media = path.startsWith("/song/enhance/");
        boolean useIosMediaProfile = (media && !fallbackPcMedia) || (forceEapi && path.equals("/w/login/cellphone"));
        JSONObject header = new JSONObject()
            .put("osver", useIosMediaProfile ? "16.2" : "Microsoft-Windows-10-Professional-build-19045-64bit")
            .put("deviceId", prefs.getString("device", ""))
            .put("os", useIosMediaProfile ? "ios" : "pc")
            .put("appver", useIosMediaProfile ? "9.0.90" : (media ? "2.9.7" : "3.1.17.204416"))
            .put("versioncode", useIosMediaProfile ? "140" : (media ? "100" : "140"))
            .put("mobilename", "")
            .put("buildver", "" + System.currentTimeMillis()/1000)
            .put("resolution", "1920x1080")
            .put("channel", useIosMediaProfile ? "distribution" : "netease")
            .put("requestId", System.currentTimeMillis()+"_"+RANDOM.nextInt(10000))
            .put("__csrf", jar.optString("__csrf"));
        for (Iterator<String> keys = jar.keys(); keys.hasNext();) { String k = keys.next(); header.put(k, jar.get(k)); }
        String body;
        if (webEncrypted) {
            payloadCopy.put("csrf_token", jar.optString("__csrf")).put("e_r", false);
            Map<String, String> form = RequestCrypto.weapi(payloadCopy.toString());
            body = "params=" + URLEncoder.encode(form.get("params"), "UTF-8") + "&encSecKey=" + form.get("encSecKey");
        } else if (plain) {
            StringJoiner fields = new StringJoiner("&");
            for (Iterator<String> keys = payloadCopy.keys(); keys.hasNext();) { String k = keys.next(); fields.add(URLEncoder.encode(k, "UTF-8")+"="+URLEncoder.encode(payloadCopy.get(k).toString(), "UTF-8")); }
            body = fields.toString();
        } else {
            payloadCopy.put("header", header).put("e_r", false);
            body = "params=" + RequestCrypto.encrypt("/api" + path, payloadCopy.toString());
        }
        HttpURLConnection con = (HttpURLConnection) new URL("https://"+host+(webEncrypted?"/weapi":plain?"/api":"/eapi")+path).openConnection();
        con.setInstanceFollowRedirects(false); con.setConnectTimeout(15000); con.setReadTimeout(20000); con.setRequestMethod("POST"); con.setDoOutput(true);
        con.setRequestProperty("Content-Type", "application/x-www-form-urlencoded");
        con.setRequestProperty("Referer", "https://music.163.com");
        con.setRequestProperty("User-Agent", web ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/17.0 Safari/605.1.15" : "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)");
        StringJoiner cookieHeader = new StringJoiner("; ");
        for (Iterator<String> keys = header.keys(); keys.hasNext();) { String k = keys.next(); cookieHeader.add(k+"="+header.get(k)); }
        con.setRequestProperty("Cookie", cookieHeader.toString());
        try {
            try (OutputStream out = con.getOutputStream()) { out.write(body.getBytes(StandardCharsets.UTF_8)); }
            if (retryDetail && con.getResponseCode() == 404)
                return transport(path, new JSONObject(), jar, generation, false, false, true, false);
            if (con.getResponseCode() != 200) throw new IOException("网络错误 ("+con.getResponseCode()+")");
            byte[] data;
            try (InputStream in = con.getInputStream()) { data = Compat.readNBytes(in, 12 * 1024 * 1024 + 1); }
            if (data.length > 12*1024*1024) throw new IOException("接口响应过大");
            JSONObject result = new JSONObject(new String(data, StandardCharsets.UTF_8));
            int code = result.optInt("code", 200);
            if (useIosMediaProfile && code == -460) {
                return transport(path, payload, jar, generation, forceEapi, captureLogin, webDetail, true);
            }
            synchronized (this) {
                if (generation >= 0 && generation != epoch) throw new IOException("登录状态已改变，请重试");
                boolean identify = generation >= 0 && code == 200 && "/nuser/account/get".equals(path);
                if ((!webEncrypted || captureLogin) && (generation >= 0 || captureLogin) && (code == 200 || code == 803)) {
                    JSONObject next = captureLogin ? jar : new JSONObject(cookies.toString());
                    boolean changed = false;
                    for (Map.Entry<String, List<String>> field : con.getHeaderFields().entrySet()) if ("Set-Cookie".equalsIgnoreCase(field.getKey())) {
                        for (String value : field.getValue()) for (HttpCookie c : HttpCookie.parse(value)) {
                            if (Compat.setOf("MUSIC_U", "__csrf", "NMTID").contains(c.getName()) && !c.getValue().isEmpty()) {
                                next.put(c.getName(), c.getValue());
                                changed = true;
                            }
                        }
                    }
                    if (!captureLogin) {
                        JSONObject profile = identify ? result.optJSONObject("profile") : null;
                        boolean loginChanged = !next.optString("MUSIC_U").equals(cookies.optString("MUSIC_U"));
                        if (profile != null && profile.optLong("userId") > 0 && !next.optString("MUSIC_U").isEmpty()) {
                            JSONArray saved = readAccounts();
                            String previous = saved.toString();
                            JSONArray updated = updatingAccounts(saved, profile, next);
                            if (changed || !previous.equals(updated.toString()) || activeAccountId != profile.optLong("userId")
                                    || !prefs.contains("saved-accounts")) {
                                commitAccounts(updated, next, profile.getLong("userId"));
                            }
                        } else if (changed) { saveCookies(next); }
                        if (loginChanged) epoch++;
                    }
                }
            }
            if (retryDetail && code == 404)
                return transport(path, new JSONObject(), jar, generation, false, false, true);
            if (code != 200 && !(path.startsWith("/login/qrcode/") && code >= 800 && code <= 803)) throw new IOException(code == 301 ? "需要登录" : result.optString("message", result.optString("msg", "接口错误 ("+code+")")));
            return result;
        } finally { con.disconnect(); }
    }
    /** 音质档位，从高到低；与 /song/enhance/player/url/v1 的 level 取值一致。 */
    static final java.util.List<String> QUALITY_LEVELS =
            Compat.listOf("jymaster", "sky", "jyeffect", "hires", "lossless", "exhigh", "standard");

    static String normalizeQuality(String value) {
        if (value == null) return "exhigh";
        String trimmed = value.trim();
        if (trimmed.isEmpty() || "higher".equals(trimmed)) return "exhigh";
        return QUALITY_LEVELS.contains(trimmed) ? trimmed : "exhigh";
    }

    /** 从请求档位开始往下降，直到标准档。 */
    static java.util.List<String> qualityFallbacks(String requested) {
        int start = QUALITY_LEVELS.indexOf(normalizeQuality(requested));
        return QUALITY_LEVELS.subList(start < 0 ? QUALITY_LEVELS.size() - 2 : start, QUALITY_LEVELS.size());
    }

    /** 上一次 audioURL 实际拿到的档位（阶梯降档后会变），供播放服务展示。 */
    private final ThreadLocal<String> lastResolvedLevel = ThreadLocal.withInitial(() -> "");
    String lastResolvedLevel() { return lastResolvedLevel.get(); }
    private final ThreadLocal<Boolean> lastResolvedPreview = ThreadLocal.withInitial(() -> false);
    boolean lastResolvedWasPreview() { return lastResolvedPreview.get(); }

    /** 上一次 audioURL 实际拿到的文件类型（mp3 / flac），用来决定要不要走本地整曲播放。 */
    private final ThreadLocal<String> lastResolvedType = ThreadLocal.withInitial(() -> "");
    String lastResolvedType() { return lastResolvedType.get(); }

    String audioURL(long id, String requestedQuality) throws Exception {
        return audioURL(id, requestedQuality, sessionEpoch());
    }

    String audioURL(long id, String requestedQuality, long submittedSession) throws Exception {
        return audioURLFromLevels(id, qualityFallbacks(requestedQuality), submittedSession, true);
    }

    // 下载权限与播放权限分开，先查下载接口，明确返回母带才采用。
    String offlineDownloadURL(long id, String quality, long submittedSession) throws Exception {
        if ("jymaster".equals(quality)) {
            JSONObject data = null;
            try {
                data = request("/song/enhance/download/url/v1", new JSONObject()
                        .put("id", id).put("level", quality).put("encodeType", "flac"), submittedSession)
                        .optJSONObject("data");
            } catch (IOException ignored) {
                // 与原有完整音源路径共用降档逻辑。
            }
            if (submittedSession != sessionEpoch()) throw new IOException("账号已切换");
            if (data != null && data.optLong("id") == id && data.optInt("code") == 200
                    && quality.equals(data.optString("level")) && data.isNull("freeTrialInfo")
                    && !data.isNull("url") && !data.optString("url").isEmpty()) {
                String url = checkedMediaURL(data.getString("url"));
                lastResolvedLevel.set(quality);
                lastResolvedType.set(data.optString("type", ""));
                lastResolvedPreview.set(false);
                return url;
            }
        }
        return downloadAudioURL(id, quality, submittedSession);
    }

    String downloadAudioURL(long id, String quality, long submittedSession) throws Exception {
        return audioURLFromLevels(id, qualityFallbacks(quality), submittedSession, false);
    }

    /// 音质优先：只请求这一档，且不允许退回试听——拿不到就抛，交给外层降档。
    String audioURLAtLevel(long id, String level, long submittedSession) throws Exception {
        return audioURLFromLevels(id, Compat.listOf(normalizeQuality(level)), submittedSession, false);
    }

    private String audioURLFromLevels(long id, java.util.List<String> levels, long submittedSession, boolean allowPreview) throws Exception {
        lastResolvedLevel.set("");
        lastResolvedType.set("");
        lastResolvedPreview.set(false);
        JSONObject preview = null, best = null;
        String previewTier = "", bestTier = "";
        IOException firstError = null;
        for (String quality : levels) {
            if (submittedSession != sessionEpoch()) throw new IOException("账号已切换");
            if (best != null && qualityTierRank(quality) <= qualityTierRank(bestTier)) break;
            JSONObject payload = new JSONObject()
                    .put("ids", "["+id+"]").put("level", quality).put("encodeType", "flac");
            if ("sky".equals(quality)) payload.put("immerseType", "c51");
            JSONObject found;
            try {
                JSONArray entries = request("/song/enhance/player/url/v1", payload, submittedSession).optJSONArray("data");
                found = entries == null ? null : entries.optJSONObject(0);
            } catch (IOException e) { if (firstError == null) firstError = e; continue; }
            if (found == null) continue;
            String url = found.optString("url", "");
            if (url.isEmpty() || "null".equals(url)) continue;
            String tier = servedLevel(found.optInt("br", 0), found.optString("type", ""), found.optString("level", ""), quality);
            if (!found.isNull("freeTrialInfo")) {
                if (preview == null) { preview = found; previewTier = tier; }
                continue;
            }
            if (best == null || qualityTierRank(tier) > qualityTierRank(bestTier)) { best = found; bestTier = tier; }
        }
        if (best == null && allowPreview && preview != null) { best = preview; bestTier = previewTier; }
        if (best == null && allowPreview) {
            String legacyTier = "standard".equals(levels.get(0)) ? "standard" : "exhigh";
            int bitrate = "standard".equals(legacyTier) ? 128000 : 320000;
            JSONObject legacy = request("/song/enhance/player/url", new JSONObject().put("ids", "["+id+"]").put("br", bitrate), submittedSession);
            best = legacy.getJSONArray("data").optJSONObject(0);
            if (best != null) bestTier = servedLevel(best.optInt("br", 0), best.optString("type", ""), best.optString("level", ""), legacyTier);
        }
        if (best == null || best.isNull("url") || best.optString("url").isEmpty()) {
            if (firstError != null) throw firstError;
            throw new IOException("当前歌曲暂无完整音源");
        }
        lastResolvedLevel.set(bestTier);
        lastResolvedType.set(best.optString("type", ""));
        lastResolvedPreview.set(!best.isNull("freeTrialInfo"));
        return checkedMediaURL(best.getString("url"));
    }

    static int qualityTierRank(String q) {
        if (q == null) return 3;
        switch (q.toLowerCase()) {
            case "standard": return 0;
            case "higher": return 1;
            case "exhigh": return 2;
            case "lossless": return 3;
            case "hires": return 4;
            case "jyeffect":
            case "sky": return 5;
            case "jymaster": return 6;
            default: return 3;
        }
    }

    /**
     * 取封面缩略图的像素样本（size×size 的 RGBA），供网页端算主色/渐变配色。
     * 汽水封面 CDN（p3-luna.douyinpic.com 等）不返回 CORS 头，WebView 里 canvas 一读就被
     * 安全策略拦掉（getImageData 抛 SecurityError），只能由原生下载后这边解码取色。
     */
    static JSONObject imageSamples(String url, int size) throws Exception {
        if (url == null || url.isEmpty()) throw new IOException("缺少封面地址");
        int edge = Math.max(2, Math.min(32, size));
        java.net.HttpURLConnection conn = (java.net.HttpURLConnection) new java.net.URL(url).openConnection();
        conn.setConnectTimeout(10000);
        conn.setReadTimeout(15000);
        conn.setRequestProperty("Referer", "https://music.163.com/");
        byte[] bytes;
        try (java.io.InputStream in = conn.getInputStream()) { bytes = readAllBytes(in); }
        finally { conn.disconnect(); }
        android.graphics.BitmapFactory.Options options = new android.graphics.BitmapFactory.Options();
        options.inPreferredConfig = android.graphics.Bitmap.Config.ARGB_8888;
        android.graphics.Bitmap bitmap = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.length, options);
        if (bitmap == null) throw new IOException("封面无法解码");
        android.graphics.Bitmap scaled = android.graphics.Bitmap.createScaledBitmap(bitmap, edge, edge, true);
        int[] pixels = new int[edge * edge];
        scaled.getPixels(pixels, 0, edge, 0, 0, edge, edge);
        JSONArray data = new JSONArray();
        for (int pixel : pixels) {
            data.put((pixel >> 16) & 0xff);
            data.put((pixel >> 8) & 0xff);
            data.put(pixel & 0xff);
            data.put((pixel >>> 24) & 0xff);
        }
        JSONObject out = new JSONObject();
        out.put("w", edge);
        out.put("h", edge);
        out.put("data", data);
        if (scaled != bitmap) scaled.recycle();
        bitmap.recycle();
        return out;
    }

    private static byte[] readAllBytes(java.io.InputStream in) throws IOException {
        java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
        byte[] buf = new byte[16 * 1024];
        int n;
        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        return out.toByteArray();
    }

    /** 按服务端返回 level（缺失时回落到格式与请求档位）确定实际拿到的档位。 */
    static String servedLevel(int br, String type, String serverLevel, String requestedQuality) {
        String req = normalizeQuality(requestedQuality);
        String rawLevel = serverLevel == null ? "" : serverLevel.trim().toLowerCase(Locale.ROOT);
        switch (rawLevel) {
            case "standard":
            case "higher":
            case "exhigh":
            case "lossless":
            case "hires":
            case "jyeffect":
            case "sky":
            case "jymaster":
                return rawLevel;
            default:
                break;
        }
        String format = type == null ? "" : type.toLowerCase(Locale.ROOT);
        if ("flac".equals(format) || "ape".equals(format) || "wav".equals(format)) {
            return qualityTierRank(req) >= qualityTierRank("hires") ? req : "lossless";
        }
        if (br >= 256_000) return "exhigh";
        if (br >= 160_000) return "higher";
        return req.isEmpty() ? "standard" : req;
    }

    static String checkedMediaURL(String value) throws Exception {
        URI uri = URI.create(value); String host = uri.getHost();
        if (host == null || !host.endsWith(".music.126.net") || uri.getUserInfo() != null || (uri.getPort() != -1 && uri.getPort() != 443 && uri.getPort() != 80) || !Compat.setOf("http", "https").contains(uri.getScheme())) throw new IOException("音频地址无效");
        return value.replaceFirst("^http:", "https:");
    }
}

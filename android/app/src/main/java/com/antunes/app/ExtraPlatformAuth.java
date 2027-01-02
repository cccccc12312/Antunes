package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.util.Base64;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONTokener;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.PublicKey;
import java.security.SecureRandom;
import java.security.spec.X509EncodedKeySpec;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import javax.crypto.Cipher;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * 酷狗音乐（kugou）、汽水音乐（qishui）、波点音乐（bodian）的统一多账号管理与原生 API 客户端。
 * 与 MusicApi（网易云）和 QQMusicAuth（QQ 音乐）共享 5 槽位池，允许单平台重复登录多个账号，
 * 并保持单账号激活互斥及独立账号作用域（kg:<uid> / qs:<uid> / bd:<uid>）。
 */
final class ExtraPlatformAuth {
    private static ExtraPlatformAuth shared;
    private static final String PREF_NAME = "antunes_extra_platforms_v1";
    private static final String KEY_ACCOUNTS = "saved_accounts";
    private static final String KEY_ACTIVE_ID = "active_id";
    private static final String KEY_KG_GUID = "kg_guid";
    private static final String KEY_KG_MID = "kg_mid";
    private static final String KEY_KG_MAC = "kg_mac";
    private static final String KEY_KG_DEV = "kg_dev";
    private static final String KEY_BD_DEVID = "bd_devid";

    static final String KG_GATEWAY = "https://gateway.kugou.com";
    static final String KG_LOGIN = "https://login-user.kugou.com";
    static final String KG_PHONE_LOGIN = "https://loginserviceretry.kugou.com";
    static final String KG_LISTEN = "https://listenservice.kugou.com";
    static final String KG_CLOUD = "https://mcloudservice.kugou.com";
    static final String KG_RSA_PUBLIC_KEY = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDECi0Np2UR87scwrvTr72L6oO01rBbbBPriSDFPxr3Z5syug0O24QyQO8bg27+0+4kBzTBTBOZ/WWU0WryL1JSXRTXLgFVxtzIY41Pe7lPOgsfTCn5kZcvKhYKJesKnnJDNr5/abvTGf+rHG3YRwsCHcQ08/q6ifSioBszvb3QiwIDAQAB";
    static final String KG_APPID = "3116";
    static final String KG_CLIENTVER = "11440";
    static final String KG_QR_APPID = "1001";
    static final String KG_QR_SRC_APPID = "2919";
    static final String KG_WEB_SIGN = "NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt";
    static final String KG_ANDROID_SIGN = "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA";
    static final String KG_UPSTREAM_APPID = "1005";
    // Coda 同款：概念版(3116)与官方(1005)取流各自的 key 盐。
    static final String KG_CONCEPT_PLAY_SALT = "185672dd44712f60bb1736df5a377e82";
    static final String KG_OFFICIAL_PLAY_SALT = "57ae12eb6890223e355ccfcb74edf70d";
    static final String KG_UPSTREAM_VER = "20489";
    static final String KG_PLAY_SALT = "kgcloudv2";
    static final String KG_UA = "Android15-1070-11440-46-0-DiscoveryDRADProtocol-wifi";
    static final String BROWSER_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36";

    static final String BD_API = "https://bd-api.kuwo.cn";
    static final String BD_LYRIC = "https://mlyric.kuwo.cn";
    static final String QS_API = "https://api.qishui.com";

    static final class ResolvedAudio {
        final String url;
        final String quality;
        final String format;
        final Map<String, String> headers;
        ResolvedAudio(String url, String quality, String format, Map<String, String> headers) {
            this.url = url;
            this.quality = quality;
            this.format = format;
            this.headers = headers == null ? Collections.emptyMap() : headers;
        }
    }

    private final Context appContext;
    private final SharedPreferences prefs;
    private JSONArray savedAccounts = new JSONArray();
    private String activeId = "";
    private final String kgGuid;
    private final String kgMid;
    private final String kgMac;
    private final String kgDev;
    private final String bdDevId;
    private final SpotifyMusicApi spotifyApi;
    private final AppleMusicApi appleMusicApi;

    static synchronized ExtraPlatformAuth shared(Context context) {
        if (shared == null) shared = new ExtraPlatformAuth(context.getApplicationContext());
        return shared;
    }

    private ExtraPlatformAuth(Context context) {
        appContext = context.getApplicationContext();
        spotifyApi = new SpotifyMusicApi(appContext);
        appleMusicApi = new AppleMusicApi(appContext);
        prefs = appContext.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE);
        try {
            savedAccounts = new JSONArray(prefs.getString(KEY_ACCOUNTS, "[]"));
        } catch (Exception e) {
            savedAccounts = new JSONArray();
        }
        activeId = prefs.getString(KEY_ACTIVE_ID, "");
        if (!activeId.isEmpty() && findAccount(activeId) == null) activeId = "";

        String g = prefs.getString(KEY_KG_GUID, "");
        if (g.isEmpty()) {
            g = UUID.randomUUID().toString();
            prefs.edit().putString(KEY_KG_GUID, g).apply();
        }
        kgGuid = g;
        String m = prefs.getString(KEY_KG_MID, "");
        if (m.isEmpty()) {
            m = kgCalculateMid(kgGuid);
            prefs.edit().putString(KEY_KG_MID, m).apply();
        }
        kgMid = m;
        String mac = prefs.getString(KEY_KG_MAC, "");
        if (mac.length() != 12) {
            mac = randomUpperAlphaNum(12);
            prefs.edit().putString(KEY_KG_MAC, mac).apply();
        }
        kgMac = mac;
        String dev = prefs.getString(KEY_KG_DEV, "");
        if (dev.length() != 16) {
            dev = randomUpperAlphaNum(16);
            prefs.edit().putString(KEY_KG_DEV, dev).apply();
        }
        kgDev = dev;
        String bd = prefs.getString(KEY_BD_DEVID, "");
        if (bd.length() != 32) {
            bd = md5Hex(UUID.randomUUID().toString());
            prefs.edit().putString(KEY_BD_DEVID, bd).apply();
        }
        bdDevId = bd;
    }

    synchronized boolean isLoggedIn() {
        return !activeId.isEmpty() && findAccount(activeId) != null;
    }

    synchronized String activePlatform() {
        JSONObject rec = findAccount(activeId);
        return rec == null ? "" : rec.optString("platform", "");
    }

    synchronized String activeScope() {
        return isLoggedIn() ? activeId : "";
    }

    synchronized int savedCount() {
        return savedAccounts.length();
    }

    /** 登录数据搬运：已保存账号的原始记录，不改激活账号。 */
    synchronized JSONArray savedLoginRecords() throws JSONException {
        return new JSONArray(savedAccounts.toString());
    }

    /** 只补新账号，persist 时沿用当前激活的 id。 */
    synchronized int importLoginRecords(JSONArray incoming) throws Exception {
        if (incoming == null || incoming.length() == 0) return 0;
        JSONArray next = new JSONArray(savedAccounts.toString());
        Set<String> existing = new HashSet<>();
        for (int i = 0; i < next.length(); i++) {
            JSONObject rec = next.optJSONObject(i);
            if (rec != null) existing.add(rec.optString("id", ""));
        }
        int added = 0;
        for (int i = 0; i < incoming.length(); i++) {
            JSONObject row = incoming.optJSONObject(i);
            if (row == null) continue;
            String id = row.optString("id", "");
            String platform = row.optString("platform", "");
            JSONObject credentials = row.optJSONObject("credentials");
            if (id.isEmpty() || credentials == null || credentials.length() == 0
                    || !Compat.listOf("kugou", "qishui", "bodian", "spotify", "applemusic").contains(platform) || !existing.add(id)) continue;
            next.put(new JSONObject().put("id", id)
                .put("platform", platform)
                .put("userId", row.optString("userId", ""))
                .put("nickname", row.optString("nickname"))
                .put("avatarUrl", row.optString("avatarUrl", ""))
                .put("vipBadge", row.optString("vipBadge", ""))
                .put("credentials", credentials));
            added++;
        }
        if (added > 0) {
            savedAccounts = next;
            persist();
        }
        return added;
    }

    private synchronized JSONObject findAccount(String id) {
        if (id == null || id.isEmpty()) return null;
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject o = savedAccounts.optJSONObject(i);
            if (o != null && id.equals(o.optString("id"))) return o;
        }
        return null;
    }

    private synchronized JSONObject activeRecord() {
        return findAccount(activeId);
    }

    private synchronized JSONObject recordForPlatform(String platform) {
        if (platform == null || platform.isEmpty()) return activeRecord();
        JSONObject active = activeRecord();
        if (active != null && platform.equals(active.optString("platform"))) return active;
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject o = savedAccounts.optJSONObject(i);
            if (o != null && platform.equals(o.optString("platform"))
                && !AccountSessionHealth.isExpired(appContext, platform, o.optString("id"))) return o;
        }
        return null;
    }

    private synchronized JSONObject credentialsForPlatform(String platform) {
        JSONObject rec = recordForPlatform(platform);
        return rec != null ? rec.optJSONObject("credentials") : null;
    }

    private String activeQishuiCookie() {
        return qishuiCookieFor(null);
    }

    // 显式平台的 cookie：推荐页「多平台推荐」板块需要在当前主平台之外取别的平台首页数据。
    private String qishuiCookieFor(String platform) {
        JSONObject rec = platform == null ? activeRecord() : recordForPlatform(platform);
        JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;
        return creds != null ? creds.optString("cookie", "") : "";
    }

    private synchronized void persist() {
        prefs.edit()
            .putString(KEY_ACCOUNTS, savedAccounts.toString())
            .putString(KEY_ACTIVE_ID, activeId)
            .apply();
    }

    synchronized JSONObject status() {
        JSONObject out = new JSONObject();
        try {
            JSONObject rec = activeRecord();
            if (rec == null) {
                out.put("loggedIn", false);
                out.put("platform", "");
                out.put("id", "");
                out.put("userId", "");
                out.put("nickname", "");
                out.put("avatarUrl", "");
                out.put("vipBadge", "");
            } else {
                out.put("loggedIn", true);
                out.put("platform", rec.optString("platform", ""));
                out.put("id", rec.optString("id", ""));
                out.put("userId", rec.optString("userId", ""));
                out.put("nickname", rec.optString("nickname", ""));
                out.put("avatarUrl", rec.optString("avatarUrl", ""));
                out.put("vipBadge", rec.optString("vipBadge", ""));
                JSONObject recCreds = rec.optJSONObject("credentials");
                out.put("signature", recCreds != null ? recCreds.optString("signature", "") : "");
            }
        } catch (Exception ignored) {}
        return out;
    }

    JSONObject refreshActiveProfile(String expectedId) throws Exception {
        JSONObject rec = activeRecord();
        if (rec == null || !expectedId.equals(rec.optString("id"))) return new JSONObject();
        JSONObject creds = rec.optJSONObject("credentials");
        if (creds == null) return new JSONObject();
        String uid = creds.optString("userid");
        String nickname, avatar;
        switch (rec.optString("platform")) {
            case "kugou": {
                if (!uid.matches("[0-9]+") || creds.optString("token").isEmpty()) return new JSONObject();
                long now = System.currentTimeMillis() / 1000;
                JSONObject envelope = new JSONObject().put("token", creds.optString("token")).put("clienttime", now);
                byte[] key = rsaEncryptRaw(envelope.toString().getBytes(StandardCharsets.UTF_8), KG_RSA_PUBLIC_KEY);
                if (key == null) return new JSONObject();
                JSONObject payload = new JSONObject().put("visit_time", now).put("usertype", 1)
                    .put("p", bytesToHex(key).toUpperCase(Locale.ROOT)).put("userid", Long.parseLong(uid));
                Map<String, String> params = new LinkedHashMap<>();
                params.put("plat", "1");
                params.put("userid", uid);
                params.put("token", creds.optString("token"));
                JSONObject response = kugouRequest(KG_GATEWAY, "/v3/get_my_info", params, false, creds, payload, "usercenter.kugou.com");
                JSONObject data = response.optJSONObject("data");
                if (response.optInt("status") != 1 || data == null) return new JSONObject();
                String owner = firstNonEmpty(data.optString("userid"), data.optString("user_id"));
                if (!owner.isEmpty() && !uid.equals(owner)) return new JSONObject();
                nickname = firstNonEmpty(data.optString("nickname"), data.optString("nick_name"), data.optString("nick"));
                avatar = upgradeCoverUrl(firstNonEmpty(data.optString("pic"), data.optString("avatar"), data.optString("headpic")));
                break;
            }
            case "qishui": {
                JSONObject profile = refreshQishuiProfile(rec, creds.optString("cookie"));
                return profile == null ? new JSONObject() : profile;
            }
            case "bodian": {
                if (!uid.matches("[0-9]+")) return new JSONObject();
                JSONObject data = bodianCall("/api/ucenter/users/pub/" + uid, Collections.emptyMap(),
                    null, "GET", true, creds).optJSONObject("data");
                if (data == null) return new JSONObject();
                nickname = firstNonEmpty(data.optString("nickname"), data.optString("nickName"), data.optString("userName"));
                avatar = upgradeCoverUrl(firstNonEmpty(data.optString("headImg"), data.optString("avatarUrl")));
                break;
            }
            default:
                return new JSONObject();
        }
        return applyProfile(rec, nickname, avatar);
    }

    private synchronized JSONObject applyProfile(JSONObject rec, String nickname, String avatarUrl) throws Exception {
        if (rec != activeRecord()) return new JSONObject();
        String name = nickname == null ? "" : nickname.trim();
        boolean changed = false;
        if (!name.isEmpty() && !name.equals(rec.optString("nickname"))) {
            rec.put("nickname", name);
            changed = true;
        }
        if (avatarUrl != null && !avatarUrl.isEmpty() && !avatarUrl.equals(rec.optString("avatarUrl"))) {
            rec.put("avatarUrl", avatarUrl);
            changed = true;
        }
        if (changed) persist();
        return new JSONObject().put("nickname", rec.optString("nickname")).put("avatarUrl", rec.optString("avatarUrl"));
    }

    /** 诊断用：原样返回酷狗 union_vip 响应，确认概念版账号到底回了什么。 */
    String debugKugouVip() throws Exception {
        JSONObject rec = activeRecord();
        if (rec == null || !"kugou".equals(rec.optString("platform"))) return "not kugou";
        JSONObject creds = rec.optJSONObject("credentials");
        if (creds == null) return "no credentials";
        Map<String, String> params = new LinkedHashMap<>();
        params.put("uuid", "-");
        params.put("mid", firstNonEmpty(creds.optString("KUGOU_API_MID"), creds.optString("mid"), "-"));
        params.put("dfid", firstNonEmpty(creds.optString("dfid"), "-"));
        params.put("busi_type", "concept");
        params.put("product_type", "svip");
        params.put("opt_product_types", "dvip,qvip");
        params.put("userid", creds.optString("userid"));
        params.put("token", creds.optString("token"));
        JSONObject response = kugouRequest("https://kugouvip.kugou.com", "/v1/get_union_vip", params, false, null);
        return response.toString();
    }

    String refreshMembership() throws Exception {
        JSONObject rec = activeRecord();
        JSONObject creds = rec == null ? null : rec.optJSONObject("credentials");
        if (creds == null) return "";
        String badge = "";
        switch (rec.optString("platform")) {
            case "qishui": {
                String value = fetchQishuiProfile(creds.optString("cookie")).optString("is_vip");
                if ("true".equalsIgnoreCase(value) || "1".equals(value)) badge = "汽水会员";
                else if ("false".equalsIgnoreCase(value) || "0".equals(value)) badge = "非会员";
                break;
            }
            case "kugou": {
                Map<String, String> params = new LinkedHashMap<>();
                params.put("uuid", "-");
                params.put("mid", firstNonEmpty(creds.optString("KUGOU_API_MID"), creds.optString("mid"), "-"));
                params.put("dfid", firstNonEmpty(creds.optString("dfid"), "-"));
                params.put("busi_type", "concept");
                params.put("product_type", "svip");
                params.put("opt_product_types", "dvip,qvip");
                params.put("userid", creds.optString("userid"));
                params.put("token", creds.optString("token"));
                JSONObject response = kugouRequest("https://kugouvip.kugou.com", "/v1/get_union_vip", params, false, null);
                JSONObject data = response.optJSONObject("data");
                int type = data == null ? -1 : data.optInt("vip_type", -1);
                if (response.optInt("status") == 1 && type >= 0) {
                    long expiry = kugouMembershipExpiry(firstNonEmpty(data.optString("expire_time"), data.optString("vip_end_time")));
                    String name = data.optString("vip_name");
                    if (type == 0 || (expiry > 0 && expiry <= System.currentTimeMillis())) {
                        // 概念版会员不体现在顶层 vip_type：get_union_vip 把各业务线的会员态
                        // 放在 data.busi_vip[]，concept 那条才是概念版订阅。顶层恒为 0，
                        // 所以这里必须回落到 busi_vip，否则概念版账号永远显示「非会员」。
                        String concept = kugouBusiVipBadge(data);
                        badge = concept.isEmpty() ? "非会员" : concept;
                    }
                    else if ("超级VIP".equals(name) || "豪华VIP".equals(name)) badge = name;
                    else if (type == 6) badge = "超级VIP";
                    else if (type == 11) badge = "豪华VIP";
                    else badge = "VIP会员";
                }
                break;
            }
            case "bodian": {
                String uid = creds.optString("userid");
                if (!uid.matches("[0-9]+")) break;
                JSONObject data = bodianCall("/api/ucenter/users/pub/" + uid, Collections.emptyMap(),
                    null, "GET", true, creds).optJSONObject("data");
                JSONObject pay = data == null ? null : data.optJSONObject("payInfo");
                if (pay != null) {
                    boolean member = pay.optInt("isVip") > 0 || pay.optInt("vipType") > 0
                        || pay.optInt("payVipType") > 0 || pay.optInt("actVipType") > 0;
                    for (String flag : new String[]{"isVipBoolean", "isPayVipBoolean", "isBigVipBoolean",
                            "isActVipBoolean", "isBigPayVipBoolean", "isCtVipBoolean"}) member |= pay.optBoolean(flag);
                    long latest = 0;
                    for (String field : new String[]{"expireDate", "payExpireDate", "bigExpireDate",
                            "bigPayExpireDate", "ctExpireDate", "ctPayExpireDate", "actExpireDate"}) {
                        long date = pay.optLong(field);
                        if (date > 0 && date < 4_102_444_800_000L) latest = Math.max(latest, date);
                    }
                    if (!member || (latest > 0 && latest <= System.currentTimeMillis())) badge = "非会员";
                    else badge = pay.optInt("vipType") == 1 && pay.optInt("payVipType") == 2 ? "波点会员" : "波点大会员";
                }
                break;
            }
        }
        synchronized (this) {
            if (rec != activeRecord()) return "";
            if (!badge.isEmpty() && !badge.equals(rec.optString("vipBadge"))) {
                rec.put("vipBadge", badge);
                persist();
            }
            return rec.optString("vipBadge");
        }
    }


    /** busi_vip[] 里挑一条有效订阅：优先 concept（概念版），否则任一条未过期的。 */
    private static String kugouBusiVipBadge(JSONObject data) {
        JSONArray list = data.optJSONArray("busi_vip");
        if (list == null) return "";
        String fallback = "";
        for (int i = 0; i < list.length(); i++) {
            JSONObject item = list.optJSONObject(i);
            if (item == null || item.optInt("is_vip", 0) != 1) continue;
            String end = firstNonEmpty(item.optString("vip_end_time"), item.optString("expire_time"));
            long expiry = kugouMembershipExpiry(end);
            if (expiry > 0 && expiry <= System.currentTimeMillis()) continue;
            String busi = item.optString("busi_type");
            if ("concept".equals(busi)) return "概念版会员";
            if (fallback.isEmpty()) {
                String product = item.optString("product_type");
                fallback = "svip".equals(product) ? "超级VIP" : ("tvip".equals(product) ? "TVIP" : "VIP会员");
            }
        }
        return fallback;
    }
    private static long kugouMembershipExpiry(String value) {
        if (value.length() != 8) {
            try {
                long timestamp = Long.parseLong(value);
                return timestamp > 100_000_000_000L ? timestamp : timestamp * 1000L;
            } catch (NumberFormatException ignored) {}
        }
        for (String pattern : new String[]{"yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd", "yyyyMMdd"}) {
            java.text.SimpleDateFormat format = new java.text.SimpleDateFormat(pattern, Locale.US);
            format.setLenient(false);
            format.setTimeZone(java.util.TimeZone.getTimeZone("Asia/Shanghai"));
            java.text.ParsePosition pos = new java.text.ParsePosition(0);
            java.util.Date date = format.parse(value, pos);
            if (date != null && pos.getIndex() == value.length()) return date.getTime();
        }
        return 0;
    }

    synchronized JSONArray listAccounts() {
        JSONArray out = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject rec = savedAccounts.optJSONObject(i);
            if (rec == null) continue;
            try {
                JSONObject item = new JSONObject();
                item.put("id", rec.optString("id"));
                item.put("userId", rec.optString("userId"));
                item.put("platform", rec.optString("platform"));
                item.put("nickname", rec.optString("nickname"));
                item.put("avatarUrl", rec.optString("avatarUrl"));
                item.put("vipBadge", rec.optString("vipBadge"));
                // credentials 为空即保存的登录凭证已经失效，只在列表里提示，不影响切换入口。
                JSONObject credentials = rec.optJSONObject("credentials");
                boolean expired = credentials == null || credentials.length() == 0;
                if (expired) AccountSessionHealth.markExpired(appContext, rec.optString("platform"), rec.optString("userId"));
                else AccountSessionHealth.clearExpired(appContext, rec.optString("platform"), rec.optString("userId"));
                item.put("sessionExpired", expired);
                item.put("active", rec.optString("id").equals(activeId));
                out.put(item);
            } catch (Exception ignored) {}
        }
        return out;
    }

    synchronized JSONObject saveAndActivate(String platform, String userId, String nickname,
                                            String avatarUrl, String vipBadge,
                                            JSONObject credentials, int otherPlatformCount) throws Exception {
        String prefix = scopePrefix(platform);
        if (prefix.isEmpty() || userId == null || userId.trim().isEmpty()) {
            throw new IOException("账号标识无效，请重新登录");
        }
        String uid = userId.trim();
        String id = prefix + ":" + uid;
        JSONObject record = new JSONObject();
        record.put("id", id);
        record.put("platform", platform);
        record.put("userId", uid);
        record.put("nickname", (nickname == null || nickname.isEmpty()) ? platformLabel(platform) + "用户" : nickname);
        record.put("avatarUrl", avatarUrl == null ? "" : avatarUrl);
        record.put("vipBadge", vipBadge == null ? "" : vipBadge);
        record.put("credentials", credentials == null ? new JSONObject() : credentials);

        int existingIdx = -1;
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject o = savedAccounts.optJSONObject(i);
            if (o != null && id.equals(o.optString("id"))) { existingIdx = i; break; }
        }
        if (existingIdx >= 0) {
            savedAccounts.put(existingIdx, record);
        } else {
            if (savedAccounts.length() + otherPlatformCount >= 10) {
                throw new IOException("最多保存十个账号，请先移除一个");
            }
            savedAccounts.put(record);
        }
        activeId = id;
        persist();
        return status();
    }

    synchronized JSONObject switchAccount(String id) throws Exception {
        JSONObject rec = findAccount(id);
        if (rec == null) throw new IOException("未找到已保存的账号");
        JSONObject credentials = rec.optJSONObject("credentials");
        if (credentials == null || credentials.length() == 0) {
            AccountSessionHealth.markExpired(appContext, rec.optString("platform"), rec.optString("userId"));
            throw new IOException("该账号登录已失效，请重新登录");
        }
        activeId = id;
        persist();
        AccountSessionHealth.clearExpired(appContext, rec.optString("platform"), rec.optString("userId"));
        return status();
    }

    synchronized void removeAccount(String id) throws Exception {
        if (id != null && id.equals(activeId)) throw new IOException("请先切换或退出当前账号");
        JSONArray next = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject o = savedAccounts.optJSONObject(i);
            if (o != null && !id.equals(o.optString("id"))) next.put(o);
        }
        savedAccounts = next;
        persist();
    }

    synchronized void deactivateForSwitch() {
        if (activeId.isEmpty()) return;
        activeId = "";
        persist();
    }

    synchronized JSONObject logout() {
        if (!activeId.isEmpty()) {
            String target = activeId;
            JSONArray next = new JSONArray();
            for (int i = 0; i < savedAccounts.length(); i++) {
                JSONObject o = savedAccounts.optJSONObject(i);
                if (o != null && !target.equals(o.optString("id"))) next.put(o);
            }
            savedAccounts = next;
            activeId = "";
            persist();
        }
        return status();
    }

    // MARK: - QR & Cookie Login

    JSONObject qrStart(String platform) throws Exception {
        if ("kugou".equals(platform)) return kugouQrStart();
        if ("bodian".equals(platform)) return bodianQrStart();
        throw new IOException("该平台请使用专属扫码或 Cookie 登录");
    }

    JSONObject qrPoll(String platform, String key, int otherPlatformCount) throws Exception {
        if ("kugou".equals(platform)) return kugouQrPoll(key, otherPlatformCount);
        if ("bodian".equals(platform)) return bodianQrPoll(key, otherPlatformCount);
        throw new IOException("不支持的扫码轮询平台");
    }

    JSONObject cookieLogin(String platform, String rawCookie, int otherPlatformCount) throws Exception {
        Map<String, String> cookies = parseCookieString(rawCookie);
        if ("qishui".equals(platform)) {
            String sessionId = firstNonEmpty(cookies.get("sessionid"), cookies.get("sessionid_ss"), cookies.get("sid_tt"));
            if (sessionId.isEmpty()) throw new IOException("未检测到有效的汽水音乐 sessionid，请完整复制 Cookie");
            JSONObject creds = new JSONObject();
            for (Map.Entry<String, String> e : cookies.entrySet()) creds.put(e.getKey(), e.getValue());
            String cookieHeader = buildCookieHeader(cookies);
            creds.put("cookie", cookieHeader);
            String uid = firstNonEmpty(cookies.get("user_id"), cookies.get("uid"), cookies.get("uid_tt"));
            String nick = "汽水音乐用户";
            String avatar = "";
            try {
                JSONObject user = fetchQishuiProfile(cookieHeader);
                uid = firstNonEmpty(user.optString("id"), uid);
                nick = firstNonEmpty(user.optString("nickname"), user.optString("name"), nick);
                avatar = qishuiProfileAvatar(user);
            } catch (Exception ignored) {}
            if (uid.isEmpty()) uid = String.valueOf(Math.abs(sessionId.hashCode()) + 100000L);
            creds.put("user_id", uid);
            return saveAndActivate("qishui", uid, nick, avatar, "", creds, otherPlatformCount);
        }
        if ("kugou".equals(platform)) {
            String uid = digitsOnly(firstNonEmpty(cookies.get("userid"), cookies.get("user_id"), cookies.get("KUGOU_API_USERID")));
            String token = firstNonEmpty(cookies.get("token"), cookies.get("t"));
            if (uid.isEmpty() || token.isEmpty()) throw new IOException("未检测到酷狗 userid / token，请确认 Cookie 完整");
            JSONObject creds = new JSONObject();
            creds.put("userid", uid);
            creds.put("token", token);
            creds.put("dfid", firstNonEmpty(cookies.get("dfid"), "-"));
            creds.put("KUGOU_API_MID", firstNonEmpty(cookies.get("KUGOU_API_MID"), cookies.get("mid"), kgMid));
            creds.put("KUGOU_API_GUID", kgGuid);
            return saveAndActivate("kugou", uid, firstNonEmpty(cookies.get("nickname"), "酷狗音乐用户 " + uid),
                firstNonEmpty(cookies.get("avatar"), ""), "", creds, otherPlatformCount);
        }
        if ("bodian".equals(platform)) {
            String uid = digitsOnly(firstNonEmpty(cookies.get("userid"), cookies.get("uid")));
            String token = firstNonEmpty(cookies.get("token"));
            if (uid.isEmpty() || token.isEmpty()) throw new IOException("未检测到波点 userid / token");
            JSONObject creds = new JSONObject();
            creds.put("userid", uid);
            creds.put("token", token);
            return saveAndActivate("bodian", uid, firstNonEmpty(cookies.get("nickname"), "波点音乐用户"), "", "", creds, otherPlatformCount);
        }
        throw new IOException("不支持的平台：" + platform);
    }

    JSONObject completeSpotifyLogin(String code, String verifier, String spDc, int otherPlatformCount) throws Exception {
        JSONObject creds = spotifyApi.completeLogin(code, verifier, spDc);
        String uid = creds.optString("userid", "");
        String nick = creds.optString("nickname", "Spotify");
        String avatar = creds.optString("avatar", "");
        return saveAndActivate("spotify", uid, nick, avatar, "", creds, otherPlatformCount);
    }

    private static Map<String, String> credsMap(JSONObject obj) {
        Map<String, String> m = new HashMap<>();
        if (obj == null) return m;
        java.util.Iterator<String> it = obj.keys();
        while (it.hasNext()) {
            String k = it.next();
            m.put(k, obj.optString(k, ""));
        }
        return m;
    }

    JSONObject completeAppleMusicLogin(String token, String cookieHeader, int otherPlatformCount) throws Exception {
        String cleanToken = token != null ? token.trim() : "";
        if (cleanToken.isEmpty()) cleanToken = AppleMusicApi.extractMediaUserToken(cookieHeader);
        if (cleanToken.isEmpty()) {
            throw new IOException(I18n.t("尚未检测到 Apple Music 登录状态，请重试", "No Apple Music session token detected. Please try again."));
        }
        String devToken = appleMusicApi.refreshDevToken(false);
        Map<String, String> temp = new HashMap<>();
        temp.put("token", cleanToken);
        temp.put("dev", devToken);
        temp.put("cookie", cookieHeader == null ? "" : cookieHeader);
        JSONObject profile = appleMusicApi.fetchProfile(temp);
        String uid = profile.optString("userId", cleanToken.length() > 40 ? cleanToken.substring(0, 40) : cleanToken);
        String nick = profile.optString("nickname", "Apple Music");
        String avatar = profile.optString("avatarUrl", AppleMusicApi.FALLBACK_AVATAR);
        String sf = profile.optString("storefront", "cn");
        String signature = profile.optString("signature", "");
        String vipBadge = profile.optString("vipBadge", "");
        JSONObject creds = new JSONObject()
            .put("userid", uid)
            .put("token", cleanToken)
            .put("dev", devToken)
            .put("cookie", cookieHeader == null ? "" : cookieHeader)
            .put("storefront", sf)
            .put("nickname", nick)
            .put("avatar", avatar)
            .put("signature", signature)
            .put("vipBadge", vipBadge);
        return saveAndActivate("applemusic", uid, nick, avatar, vipBadge, creds, otherPlatformCount);
    }

    // MARK: - Kugou Protocol

    private JSONObject kugouQrStart() throws Exception {
        String qrTxt = "https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=" + KG_APPID + "&";
        Map<String, String> params = new LinkedHashMap<>();
        params.put("appid", KG_QR_APPID);
        params.put("type", "1");
        params.put("plat", "4");
        params.put("qrcode_txt", qrTxt);
        params.put("srcappid", KG_QR_SRC_APPID);
        JSONObject json = kugouRequest(KG_LOGIN, "/v2/qrcode", params, true, null);
        String key = deepString(json, "qrcode", "key");
        if (key.isEmpty()) throw new IOException("酷狗二维码获取失败");
        JSONObject out = new JSONObject();
        out.put("key", key);
        out.put("url", "https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=" + urlEncode(key));
        return out;
    }

    private JSONObject kugouQrPoll(String key, int otherPlatformCount) throws Exception {
        Map<String, String> params = new LinkedHashMap<>();
        params.put("plat", "4");
        params.put("appid", KG_APPID);
        params.put("srcappid", KG_QR_SRC_APPID);
        params.put("qrcode", key);
        JSONObject json = kugouRequest(KG_LOGIN, "/v2/get_userinfo_qrcode", params, true, null);
        int status = deepInt(json, "status");
        String token = deepString(json, "token", "user_token", "access_token", "key");
        String uid = digitsOnly(deepString(json, "userid", "user_id", "uid", "kugooid", "kugouid"));
        JSONObject out = new JSONObject();
        if (token.isEmpty() || uid.isEmpty()) {
            if (status == 2) out.put("state", "scanned");
            else if (status == 3) out.put("state", "expired");
            else out.put("state", "waiting");
            return out;
        }
        String nick = firstNonEmpty(deepString(json, "nickname", "nick", "username"), "酷狗音乐用户 " + uid);
        String avatar = deepString(json, "avatar", "pic", "headpic");
        int vip = deepInt(json, "vip_type", "vipType", "isvip");
        JSONObject creds = new JSONObject();
        creds.put("userid", uid);
        creds.put("token", token);
        creds.put("nickname", nick);
        creds.put("avatar", avatar);
        creds.put("vipType", String.valueOf(vip));
        creds.put("KUGOU_API_GUID", kgGuid);
        creds.put("KUGOU_API_MID", kgMid);
        creds.put("dfid", "-");
        JSONObject st = saveAndActivate("kugou", uid, nick, avatar, vip > 0 ? "VIP" : "", creds, otherPlatformCount);
        out.put("state", "success");
        out.put("status", st);
        return out;
    }

    JSONObject kugouSmsSend(String phone) throws Exception {
        String trimmed = phone == null ? "" : phone.trim();
        if (trimmed.isEmpty()) throw new IOException("请输入手机号码");
        JSONObject payload = new JSONObject();
        payload.put("businessid", 5);
        payload.put("mobile", trimmed);
        payload.put("plat", 3);
        kugouPhoneRequest(KG_LOGIN, "/v7/send_mobile_code", payload, null);
        return new JSONObject().put("ok", true);
    }

    JSONObject kugouSmsLogin(String phone, String code, int otherPlatformCount) throws Exception {
        String trimmedPhone = phone == null ? "" : phone.trim();
        String trimmedCode = code == null ? "" : code.trim();
        if (trimmedPhone.isEmpty() || trimmedCode.isEmpty()) throw new IOException("请输入手机号和验证码");
        long now = System.currentTimeMillis();
        String tempKey = randomLower(16);
        String digest = md5Hex(tempKey);
        String guidHex = md5Hex(kgGuid);
        String t1 = aesCBC256EncryptHex("|" + now, "5e4ef500e9597fe004bd09a46d8add98", "04bd09a46d8add98");
        String t2 = aesCBC256EncryptHex(guidHex + "|0f607264fc6318a92b9e13c65db7cd3c|" + kgMac + "|" + kgDev + "|" + now,
            "fd14b35e3f81af3817a20ae7adae7020", "17a20ae7adae7020");
        JSONObject pkJson = new JSONObject().put("clienttime_ms", now).put("key", tempKey);
        byte[] pkBytes = rsaEncryptRaw(pkJson.toString().getBytes(StandardCharsets.UTF_8), KG_RSA_PUBLIC_KEY);
        if (pkBytes == null) throw new IOException("酷狗登录加密失败");
        String paramsJson = new JSONObject().put("mobile", trimmedPhone).put("code", trimmedCode).toString();
        String sealedParams = aesCBC256EncryptHex(paramsJson, digest, digest.substring(16));
        String maskedMobile = trimmedPhone.length() >= 11
            ? (trimmedPhone.substring(0, 2) + "*****" + trimmedPhone.substring(10, 11))
            : trimmedPhone;
        JSONObject body = new JSONObject();
        body.put("plat", 1);
        body.put("support_multi", 1);
        body.put("t1", t1);
        body.put("t2", t2);
        body.put("clienttime_ms", now);
        body.put("mobile", maskedMobile);
        body.put("key", md5Hex(KG_APPID + KG_ANDROID_SIGN + KG_CLIENTVER + now));
        body.put("pk", bytesToHex(pkBytes));
        body.put("params", sealedParams);
        body.put("dfid", "-");
        body.put("dev", kgDev);
        body.put("gitversion", "5f0b7c4");

        Map<String, String> extraHeaders = new LinkedHashMap<>();
        extraHeaders.put("support-calm", "1");
        extraHeaders.put("User-Agent", "Android16-1070-11440-130-0-LOGIN-wifi");
        JSONObject data = kugouPhoneRequest(KG_PHONE_LOGIN, "/v7/login_by_verifycode", body, extraHeaders);
        String token = data.optString("token", "").trim();
        String secuParams = data.optString("secu_params", "").trim();
        if (!secuParams.isEmpty()) {
            try {
                String opened = aesCBC256DecryptString(secuParams, digest, digest.substring(16));
                JSONObject parsed = null;
                try { parsed = new JSONObject(opened); } catch (Exception ignored) {}
                if (parsed != null) {
                    String dt = parsed.optString("token", "").trim();
                    if (!dt.isEmpty()) token = dt;
                } else if (opened != null && !opened.isEmpty()) {
                    token = opened;
                }
            } catch (Exception ignored) {}
        }
        String uid = digitsOnly(data.optString("userid", ""));
        if (uid.isEmpty() || "0".equals(uid) || token.isEmpty()) {
            throw new IOException("酷狗没有返回登录凭证；手机号绑定了多个账号时请改用扫码登录");
        }
        String nick = firstNonEmpty(data.optString("nickname", ""), "酷狗音乐用户 " + uid);
        String avatar = data.optString("pic", "");
        int vip = data.optInt("vip_type", 0);
        JSONObject creds = new JSONObject();
        creds.put("userid", uid);
        creds.put("token", token);
        creds.put("nickname", nick);
        creds.put("avatar", avatar);
        creds.put("vipType", String.valueOf(vip));
        creds.put("KUGOU_API_GUID", kgGuid);
        creds.put("KUGOU_API_MID", kgMid);
        creds.put("KUGOU_API_MAC", kgMac);
        creds.put("KUGOU_API_DEV", kgDev);
        creds.put("dfid", "-");
        return saveAndActivate("kugou", uid, nick, avatar, vip > 0 ? "VIP" : "", creds, otherPlatformCount);
    }

    private JSONObject kugouPhoneRequest(String baseUrl, String path, JSONObject bodyObj, Map<String, String> extraHeaders) throws Exception {
        TreeMap<String, String> sorted = new TreeMap<>();
        String clientTime = String.valueOf(System.currentTimeMillis() / 1000L);
        sorted.put("dfid", "-");
        sorted.put("mid", kgMid);
        sorted.put("uuid", "-");
        sorted.put("appid", KG_APPID);
        sorted.put("clientver", KG_CLIENTVER);
        sorted.put("clienttime", clientTime);
        String bodyStr = bodyObj == null ? "{}" : bodyObj.toString();
        StringBuilder sb = new StringBuilder(KG_ANDROID_SIGN);
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            sb.append(e.getKey()).append('=').append(e.getValue());
        }
        sb.append(bodyStr).append(KG_ANDROID_SIGN);
        sorted.put("signature", md5Hex(sb.toString()));

        StringBuilder url = new StringBuilder(baseUrl).append(path).append('?');
        boolean first = true;
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            if (!first) url.append('&');
            first = false;
            url.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
        }
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", KG_UA);
        headers.put("Content-Type", "application/json");
        headers.put("kg-rc", "1");
        headers.put("kg-thash", "5d816a0");
        headers.put("kg-rec", "1");
        headers.put("kg-rf", "B9EDA08A64250DEFFBCADDEE00F8F25F");
        headers.put("dfid", "-");
        headers.put("mid", kgMid);
        headers.put("clienttime", clientTime);
        if (extraHeaders != null) headers.putAll(extraHeaders);

        JSONObject json = new JSONObject(httpPost(url.toString(), bodyStr, headers));
        if (json.optInt("status", 0) == 1) {
            JSONObject data = json.optJSONObject("data");
            return data != null ? data : new JSONObject();
        }
        int code = json.has("error_code") ? json.optInt("error_code", 0) : json.optInt("errcode", 0);
        String dataStr = json.opt("data") instanceof String ? json.optString("data", "") : "";
        String reason = firstNonEmpty(json.optString("error_msg", ""), json.optString("err_msg", ""), json.optString("msg", ""), dataStr);
        if (code == 20028) {
            throw new IOException("酷狗要求先完成安全验证，请改用扫码登录（" + code + "）");
        }
        if (reason.matches(".*[\\u4e00-\\u9fff].*")) {
            throw new IOException(reason + "（" + code + "）");
        }
        throw new IOException("酷狗没有接受这次请求，请稍后再试或改用扫码登录（" + code + "）");
    }

    private JSONObject kugouRequest(String baseUrl, String path, Map<String, String> params,
                                    boolean webSign, JSONObject creds) throws Exception {
        return kugouGetRequest(baseUrl, path, params, webSign, creds, null);
    }

    private JSONObject kugouRequest(String baseUrl, String path, Map<String, String> params,
                                    boolean webSign, JSONObject creds, String router, String method) throws Exception {
        if ("POST".equalsIgnoreCase(method)) {
            return kugouRequest(baseUrl, path, params, webSign, creds, (JSONObject) null, router);
        }
        return kugouGetRequest(baseUrl, path, params, webSign, creds, router);
    }

    private JSONObject kugouGetRequest(String baseUrl, String path, Map<String, String> params,
                                       boolean webSign, JSONObject creds, String router) throws Exception {
        TreeMap<String, String> sorted = new TreeMap<>(params);
        sorted.put("clienttime", String.valueOf(System.currentTimeMillis() / 1000L));
        if (!sorted.containsKey("mid")) sorted.put("mid", creds != null ? creds.optString("KUGOU_API_MID", kgMid) : kgMid);
        if (!sorted.containsKey("uuid")) sorted.put("uuid", creds != null ? creds.optString("KUGOU_API_GUID", kgGuid) : kgGuid);
        if (!sorted.containsKey("dfid")) sorted.put("dfid", creds != null ? creds.optString("dfid", "-") : "-");
        if (!sorted.containsKey("appid")) sorted.put("appid", KG_APPID);
        if (!sorted.containsKey("clientver")) sorted.put("clientver", KG_CLIENTVER);

        StringBuilder sb = new StringBuilder();
        String key = webSign ? KG_WEB_SIGN : KG_ANDROID_SIGN;
        sb.append(key);
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            sb.append(e.getKey()).append('=').append(e.getValue());
        }
        sb.append(key);
        sorted.put("signature", md5Hex(sb.toString()));

        StringBuilder url = new StringBuilder(baseUrl).append(path).append('?');
        boolean first = true;
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            if (!first) url.append('&');
            first = false;
            url.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
        }
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", webSign ? BROWSER_UA : KG_UA);
        if (router != null && !router.isEmpty()) headers.put("x-router", router);
        else if (KG_LOGIN.equals(baseUrl)) headers.put("x-router", "login-user.kugou.com");
        headers.put("dfid", sorted.get("dfid"));
        headers.put("mid", sorted.get("mid"));
        if (creds != null && !creds.optString("token").isEmpty()) {
            headers.put("Cookie", "userid=" + creds.optString("userid") + "; token=" + creds.optString("token")
                + "; KUGOU_API_MID=" + sorted.get("mid") + "; dfid=" + sorted.get("dfid"));
        }
        return new JSONObject(httpGet(url.toString(), headers));
    }

    private JSONObject kugouRequest(String baseUrl, String path, Map<String, String> params,
                                    boolean webSign, JSONObject creds, JSONObject body, String router) throws Exception {
        TreeMap<String, String> sorted = new TreeMap<>(params);
        sorted.put("clienttime", String.valueOf(System.currentTimeMillis() / 1000L));
        if (!sorted.containsKey("mid")) sorted.put("mid", creds != null ? creds.optString("KUGOU_API_MID", kgMid) : kgMid);
        if (!sorted.containsKey("uuid")) sorted.put("uuid", creds != null ? creds.optString("KUGOU_API_GUID", kgGuid) : kgGuid);
        if (!sorted.containsKey("dfid")) sorted.put("dfid", creds != null ? creds.optString("dfid", "-") : "-");
        if (!sorted.containsKey("appid")) sorted.put("appid", KG_APPID);
        if (!sorted.containsKey("clientver")) sorted.put("clientver", KG_CLIENTVER);

        if ("cloudlist.service.kugou.com".equals(router) && creds != null) {
            if (!sorted.containsKey("userid") && !creds.optString("userid").isEmpty()) sorted.put("userid", creds.optString("userid"));
            if (!sorted.containsKey("token") && !creds.optString("token").isEmpty()) sorted.put("token", creds.optString("token"));
            sorted.put("uuid", "-");
        }
        String bodyStr = body == null ? "" : body.toString();
        StringBuilder sb = new StringBuilder();
        String key = webSign ? KG_WEB_SIGN : KG_ANDROID_SIGN;
        sb.append(key);
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            sb.append(e.getKey()).append('=').append(e.getValue());
        }
        sb.append(bodyStr).append(key);
        sorted.put("signature", md5Hex(sb.toString()));

        StringBuilder url = new StringBuilder(baseUrl).append(path).append('?');
        boolean first = true;
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            if (!first) url.append('&');
            first = false;
            url.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
        }
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", webSign ? BROWSER_UA : KG_UA);
        headers.put("Content-Type", "application/json");
        headers.put("dfid", sorted.get("dfid"));
        headers.put("mid", sorted.get("mid"));
        if (router != null && !router.isEmpty()) headers.put("x-router", router);
        if (creds != null && !creds.optString("token").isEmpty()) {
            headers.put("Cookie", "userid=" + creds.optString("userid") + "; token=" + creds.optString("token")
                + "; KUGOU_API_MID=" + sorted.get("mid") + "; dfid=" + sorted.get("dfid"));
        }
        return new JSONObject(httpPost(url.toString(), bodyStr, headers));
    }

    // MARK: - Bodian Protocol

    private JSONObject bodianQrStart() throws Exception {
        JSONObject json = bodianCall("/api/ucenter/login/qrCode", Collections.emptyMap(), null, "GET", true, true);
        JSONObject data = json.optJSONObject("data");
        String key = data == null ? "" : data.optString("qrCode", "");
        if (key.isEmpty()) throw new IOException("波点二维码获取失败");
        JSONObject out = new JSONObject();
        out.put("key", key);
        out.put("url", "https://bodian-oia.kuwo.cn/bodian/download.html?pageName=login_pc&pt=3&id=" + urlEncode(key));
        return out;
    }

    private JSONObject bodianQrPoll(String key, int otherPlatformCount) throws Exception {
        Map<String, String> params = new LinkedHashMap<>();
        params.put("qrCode", key);
        JSONObject json = bodianCall("/api/ucenter/login/qrCodeStatus", params, null, "GET", true, true);
        JSONObject data = json.optJSONObject("data");
        int st = data == null ? 0 : data.optInt("status", 0);
        JSONObject out = new JSONObject();
        if (st == 1) { out.put("state", "waiting"); return out; }
        if (st == 2) { out.put("state", "expired"); return out; }
        if (st != 3) { out.put("state", "waiting"); return out; }

        JSONObject loginBody = new JSONObject();
        loginBody.put("authType", 10);
        loginBody.put("qrCode", key);
        JSONObject loginResp;
        try {
            loginResp = bodianCall("/api/ucenter/users/login", Collections.emptyMap(), loginBody, "POST", true, true);
        } catch (IOException e) {
            if (e.getMessage() != null && e.getMessage().contains("11027")) {
                out.put("state", "scanned");
                return out;
            }
            throw e;
        }
        JSONObject d = loginResp.optJSONObject("data");
        if (d == null) throw new IOException("波点登录响应异常");
        JSONObject user = d.optJSONObject("userInfo");
        if (user == null) user = d.optJSONObject("user");
        String uid = digitsOnly(firstNonEmpty(
            d.optString("uid"), d.optString("id"),
            user != null ? user.optString("uid") : "",
            user != null ? user.optString("id") : ""
        ));
        String token = firstNonEmpty(d.optString("token"), user != null ? user.optString("token") : "");
        String nick = firstNonEmpty(user != null ? user.optString("nickname") : "", d.optString("nickname"), "波点音乐用户");
        String avatar = firstNonEmpty(user != null ? user.optString("headImg") : "", d.optString("headImg"), "");
        JSONObject creds = new JSONObject();
        creds.put("userid", uid);
        creds.put("token", token);
        creds.put("nickname", nick);
        creds.put("avatar", avatar);
        JSONObject statusObj = saveAndActivate("bodian", uid, nick, avatar, "", creds, otherPlatformCount);
        out.put("state", "success");
        out.put("status", statusObj);
        return out;
    }

    private JSONObject bodianCall(String path, Map<String, String> params, JSONObject body,
                                  String method, boolean signed, boolean anonymous) throws Exception {
        JSONObject rec = anonymous ? null : activeRecord();
        return bodianCall(path, params, body, method, signed, rec == null ? null : rec.optJSONObject("credentials"));
    }

    private JSONObject bodianCall(String path, Map<String, String> params, JSONObject body,
                                  String method, boolean signed, JSONObject creds) throws Exception {
        String uid = (creds != null && !creds.optString("userid").isEmpty()) ? creds.optString("userid") : "-1";
        String token = (creds != null) ? creds.optString("token", "") : "";

        List<String[]> query = new ArrayList<>();
        for (Map.Entry<String, String> e : params.entrySet()) query.add(new String[]{e.getKey(), e.getValue()});
        query.add(new String[]{"uid", uid});
        query.add(new String[]{"token", token});

        String bodyText = "";
        if (body != null && !"GET".equals(method)) bodyText = sortedJsonString(body);
        if (signed) {
            query.add(new String[]{"timestamp", String.valueOf(System.currentTimeMillis())});
            String encodedQ = formEncode(query);
            query.add(new String[]{"sign", bodianSign(path, encodedQ, bodyText)});
        }
        String url = BD_API + path + "?" + formEncode(query);
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", "Dart/3.3 (dart:io)");
        headers.put("plat", "win");
        headers.put("channel", "W1");
        headers.put("ver", "1.1.7");
        headers.put("svrver", "13");
        headers.put("api-ver", "application/json");
        headers.put("brand", "Windows");
        headers.put("net", "wifi");
        headers.put("devid", bdDevId);
        headers.put("qimei36", bdDevId);
        headers.put("Content-Type", "application/json");
        if (!token.isEmpty()) {
            headers.put("uid", uid);
            headers.put("token", token);
        }
        String respText = "GET".equals(method) ? httpGet(url, headers) : httpRequest(method, url, bodyText, headers);
        JSONObject json = new JSONObject(respText);
        int code = json.optInt("code", -1);
        if (code != 200) throw new IOException("波点请求失败 (" + code + ")");
        return json;
    }

    private static String bodianSign(String path, String query, String body) {
        StringBuilder alnum = new StringBuilder();
        for (int i = 0; i < query.length(); i++) {
            char c = query.charAt(i);
            if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) alnum.append(c);
        }
        char[] chars = alnum.toString().toCharArray();
        Arrays.sort(chars);
        String seed = "kuwotest" + new String(chars);
        if (body != null && !body.isEmpty()) seed += md5Hex(body + "kuwotest");
        return md5Hex(seed + path);
    }

    // MARK: - Qishui Protocol

    private JSONObject qishuiGet(String path, Map<String, String> params, String cookieHeader) throws Exception {
        return qishuiGet(path, params, cookieHeader, BROWSER_UA);
    }

    private JSONObject qishuiGet(String path, Map<String, String> params, String cookieHeader, String userAgent) throws Exception {
        return qishuiGet(path,params,cookieHeader,userAgent,false);
    }

    private JSONObject qishuiGet(String path, Map<String,String> params, String cookieHeader, String userAgent,
                                 boolean protectAccount) throws Exception {
        StringBuilder url = new StringBuilder(QS_API).append(path);
        if (!params.isEmpty()) {
            url.append('?');
            boolean first = true;
            for (Map.Entry<String, String> e : params.entrySet()) {
                if (!first) url.append('&');
                first = false;
                url.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
            }
        }
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", userAgent);
        headers.put("Accept", "application/json");
        headers.put("Referer", "https://music.douyin.com/");
        if (cookieHeader != null && !cookieHeader.isEmpty()) headers.put("Cookie", cookieHeader);
        return new JSONObject(httpGet(url.toString(), headers, !protectAccount));
    }

    private JSONObject qishuiAccountGet(String path, Map<String, String> params, String cookie) throws Exception {
        JSONObject result = qishuiGet(path, params, cookie, "LunaPC/3.0.0(290101097)");
        if (result.optInt("status_code", 0) != 0) throw new IOException("汽水音乐账号请求失败");
        return result;
    }

    private JSONObject qishuiPlaybackGet(String path, Map<String,String> params, String cookie) throws Exception {
        if (!Compat.setOf("/luna/pc/search/track","/luna/pc/track_v2").contains(path) || Compat.isBlank(cookie))
            throw new IOException("汽水登录音源请求无效");
        JSONObject result=qishuiGet(path,params,cookie,"LunaPC/3.0.0(290101097)",true);
        if(result.optInt("status_code",0)!=0)throw new IOException("汽水音乐未授权播放");
        return result;
    }

    private JSONObject fetchQishuiProfile(String cookie) throws Exception {
        JSONObject body = qishuiAccountGet("/luna/pc/me", Collections.singletonMap("aid", "386088"), cookie);
        JSONObject data = body.optJSONObject("data");
        JSONObject user = body.optJSONObject("my_info");
        if (user == null) user = body.optJSONObject("user");
        if (user == null && data != null) user = data.optJSONObject("my_info");
        if (user == null && data != null) user = data.optJSONObject("user");
        if (user == null) user = data != null ? data : body;
        if (user.optString("id").isEmpty()) throw new IOException("汽水音乐资料未返回账号标识");
        return user;
    }

    private static String qishuiProfileAvatar(JSONObject user) {
        String[] fields = {"medium_avatar_url", "large_avatar_url", "avatar_url", "avatar_medium",
            "avatar_larger", "avatar_large", "thumb_avatar_url", "avatar_thumb", "url_avatar", "avatar"};
        for (String key : fields) {
            String avatar = qishuiImageUrl(user.opt(key));
            if (!avatar.isEmpty()) return avatar;
        }
        for (java.util.Iterator<String> keys = user.keys(); keys.hasNext();) {
            String key = keys.next();
            if (!key.toLowerCase(Locale.ROOT).contains("avatar")) continue;
            String avatar = qishuiImageUrl(user.opt(key));
            if (!avatar.isEmpty()) return avatar;
        }
        return "";
    }

    private JSONObject refreshQishuiProfile(JSONObject record, String cookie) throws Exception {
        JSONObject user = fetchQishuiProfile(cookie);
        if (!user.optString("id").equals(record.optString("userId"))) return null;
        String nickname = firstNonEmpty(user.optString("nickname"), user.optString("name"));
        String avatar = qishuiProfileAvatar(user);
        return applyProfile(record, nickname, avatar);
    }

    private JSONObject qishuiPcPost(String path, JSONObject payload, String cookieHeader) throws Exception {
        long ts = System.currentTimeMillis();
        String url = QS_API + path
            + "?aid=386088&app_name=luna_pc&region=cn&geo_region=cn&os_region=cn"
            + "&device_platform=windows&version_name=3.3.0&version_code=30030000"
            + "&device_id=" + ts + "&iid=" + (ts + 1);
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", "LunaPC/3.3.0(359450208)");
        headers.put("Referer", "https://music.douyin.com/");
        headers.put("Content-Type", "application/json");
        if (cookieHeader != null && !cookieHeader.isEmpty()) headers.put("Cookie", cookieHeader);
        String resp = httpPost(url, payload == null ? "{}" : payload.toString(), headers);
        JSONObject json = new JSONObject(resp);
        if (json.has("status_code") && json.optInt("status_code", -1) != 0) {
            throw new IOException("汽水音乐操作失败 (" + json.optInt("status_code", -1) + ")");
        }
        return json;
    }

    private JSONObject kugouCloudlistEncrypted(String path, JSONObject payload, String uid, String token, JSONObject creds) throws Exception {
        String password = randomLower(6);
        byte[] encrypted = aesCBCEncrypt(payload.toString().getBytes(StandardCharsets.UTF_8), password);
        long uidNum = 0;
        try { uidNum = Long.parseLong(uid); } catch (Exception ignored) {}
        JSONObject envJson = new JSONObject();
        envJson.put("aes", password);
        envJson.put("uid", uidNum);
        envJson.put("token", token);
        byte[] rsa = rsaEncryptPKCS1(envJson.toString().getBytes(StandardCharsets.UTF_8), KG_RSA_PUBLIC_KEY);
        if (encrypted == null || rsa == null) throw new IOException("酷狗歌单加密失败");

        String ts = String.valueOf(System.currentTimeMillis() / 1000L);
        String mid = creds.optString("KUGOU_API_MID", kgMid);
        String key = md5Hex(KG_APPID + KG_ANDROID_SIGN + KG_CLIENTVER + ts);
        String url = KG_GATEWAY + path + "?clienttime=" + ts + "&mid=" + urlEncode(mid)
            + "&key=" + key + "&clientver=" + KG_CLIENTVER + "&appid=" + KG_APPID
            + "&last_area=gztx&last_time=" + ts + "&p=" + bytesToHex(rsa).toUpperCase(Locale.ROOT);
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", KG_UA);
        headers.put("x-router", "cloudlist.service.kugou.com");
        headers.put("Content-Type", "application/json");
        String b64 = android.util.Base64.encodeToString(encrypted, android.util.Base64.NO_WRAP);
        HttpURLConnection conn = (HttpURLConnection) new URL(url).openConnection();
        byte[] raw;
        try {
            conn.setRequestMethod("POST");
            conn.setConnectTimeout(15000);
            conn.setReadTimeout(20000);
            conn.setDoOutput(true);
            for (Map.Entry<String, String> e : headers.entrySet()) conn.setRequestProperty(e.getKey(), e.getValue());
            try (OutputStream os = conn.getOutputStream()) { os.write(b64.getBytes(StandardCharsets.UTF_8)); }
            int code = conn.getResponseCode();
            try (InputStream is = (code >= 200 && code < 300) ? conn.getInputStream() : conn.getErrorStream()) {
                if (is == null) throw new IOException("HTTP " + code);
                ByteArrayOutputStream bos = new ByteArrayOutputStream();
                byte[] buf = new byte[8192];
                int n;
                while ((n = is.read(buf)) != -1) bos.write(buf, 0, n);
                raw = bos.toByteArray();
            }
        } finally {
            conn.disconnect();
        }
        byte[] dec = aesCBCDecrypt(raw, password);
        String text = dec != null ? new String(dec, StandardCharsets.UTF_8) : new String(raw, StandardCharsets.UTF_8);
        JSONObject json = new JSONObject(text);
        int status = json.optInt("status", 1);
        int err = json.optInt("error_code", json.optInt("errcode", 0));
        if (status == 0 || (err != 0 && err != 200)) {
            throw new IOException(firstNonEmpty(json.optString("error"), json.optString("errmsg"), "酷狗歌单操作失败"));
        }
        return json;
    }

    JSONObject createPlaylist(String name, boolean isPrivate) throws Exception {
        String trimmed = name == null ? "" : name.trim();
        if (trimmed.isEmpty()) throw new IOException("请输入歌单名称");
        JSONObject rec = activeRecord();
        if (rec == null) throw new IOException("请先登录");
        String p = rec.optString("platform", "");
        JSONObject creds = rec.optJSONObject("credentials");
        if (creds == null) creds = new JSONObject();

        if ("spotify".equals(p)) {
            return spotifyApi.createPlaylist(trimmed, creds);
        }
        if ("applemusic".equals(p)) {
            return appleMusicApi.createPlaylist(trimmed, credsMap(creds));
        }
        if ("kugou".equals(p)) {
            String uid = creds.optString("userid", rec.optString("uid", ""));
            String token = creds.optString("token", "");
            long uidNum = 0;
            try { uidNum = Long.parseLong(uid); } catch (Exception ignored) {}
            JSONObject body = new JSONObject();
            body.put("userid", uidNum);
            body.put("token", token);
            body.put("total_ver", 0);
            body.put("name", trimmed);
            body.put("type", 0);
            body.put("source", 1);
            body.put("is_pri", isPrivate ? 1 : 0);
            body.put("from_shupinmv", 0);
            body.put("list_create_userid", uid);
            body.put("list_create_listid", "0");
            body.put("list_create_gid", "");
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("last_time", String.valueOf(System.currentTimeMillis() / 1000L));
            pr.put("last_area", "gztx");
            JSONObject resp = kugouRequest(KG_GATEWAY, "/v5/add_list", pr, false, creds, body, "cloudlist.service.kugou.com");
            JSONObject data = resp.optJSONObject("data");
            String listId = data != null ? firstNonEmpty(data.optString("listid"), data.optString("id")) : firstNonEmpty(resp.optString("listid"), resp.optString("id"));
            if (listId.isEmpty()) throw new IOException("酷狗创建歌单失败");
            JSONObject out = new JSONObject();
            out.put("id", listId);
            out.put("name", trimmed);
            return out;
        } else if ("qishui".equals(p)) {
            String cookie = creds.optString("cookie", "");
            JSONObject body = new JSONObject();
            body.put("title", trimmed);
            body.put("is_private", isPrivate);
            JSONObject resp = qishuiPcPost("/luna/pc/me/playlist/create", body, cookie);
            JSONObject pl = resp.optJSONObject("playlist");
            String pid = pl != null ? pl.optString("id", "") : resp.optString("playlist_id", "");
            if (pid.isEmpty()) throw new IOException("汽水音乐创建歌单失败");
            JSONObject out = new JSONObject();
            out.put("id", pid);
            out.put("name", trimmed);
            return out;
        } else if ("bodian".equals(p)) {
            JSONObject body = new JSONObject();
            body.put("name", trimmed);
            body.put("private", isPrivate);
            JSONObject resp = bodianCall("/api/service/playlist", Collections.emptyMap(), body, "POST", true, false);
            JSONObject data = resp.optJSONObject("data");
            String pid = data != null ? data.optString("id", "") : "";
            if (pid.isEmpty()) throw new IOException("波点音乐创建歌单失败");
            JSONObject out = new JSONObject();
            out.put("id", pid);
            out.put("name", trimmed);
            return out;
        }
        throw new IOException("当前平台暂不支持创建歌单");
    }

    JSONObject deletePlaylist(JSONObject playlist) throws Exception {
        JSONObject rec = activeRecord();
        if (rec == null) throw new IOException("请先登录");
        String p = rec.optString("platform", "");
        JSONObject creds = rec.optJSONObject("credentials");
        if (creds == null) creds = new JSONObject();
        String pid = playlist == null ? "" : firstNonEmpty(playlist.optString("rawId"), playlist.optString("id"));
        if (pid.isEmpty()) throw new IOException("歌单标识无效");

        if ("kugou".equals(p)) {
            String uid = creds.optString("userid", rec.optString("uid", ""));
            String token = creds.optString("token", "");
            long listId = 0;
            try { listId = Long.parseLong(pid); } catch (Exception ignored) {}
            if (listId <= 0) throw new IOException("酷狗歌单标识无效");
            JSONObject body = new JSONObject();
            body.put("listid", listId);
            body.put("total_ver", 0);
            body.put("type", 1);
            kugouCloudlistEncrypted("/v2/delete_list", body, uid, token, creds);
            return new JSONObject().put("ok", true);
        } else if ("qishui".equals(p)) {
            String cookie = creds.optString("cookie", "");
            JSONObject body = new JSONObject();
            body.put("playlist_ids", new JSONArray().put(pid));
            qishuiPcPost("/luna/pc/me/playlist/delete", body, cookie);
            return new JSONObject().put("ok", true);
        } else if ("bodian".equals(p)) {
            long num = 0;
            try { num = Long.parseLong(pid); } catch (Exception ignored) {}
            if (num <= 0) throw new IOException("波点歌单标识无效");
            JSONObject body = new JSONObject();
            body.put("playlistIds", new JSONArray().put(num));
            bodianCall("/api/service/playlist", Collections.emptyMap(), body, "DELETE", true, false);
            return new JSONObject().put("ok", true);
        }
        throw new IOException("当前平台暂不支持删除歌单");
    }

    JSONObject renamePlaylist(JSONObject playlist, String name) throws Exception {
        String trimmed = name == null ? "" : name.trim();
        if (trimmed.isEmpty()) throw new IOException("请输入歌单名称");
        JSONObject rec = activeRecord();
        if (rec == null) throw new IOException("请先登录");
        String p = rec.optString("platform", "");
        JSONObject creds = rec.optJSONObject("credentials");
        if (creds == null) creds = new JSONObject();
        String pid = playlist == null ? "" : firstNonEmpty(playlist.optString("rawId"), playlist.optString("id"));
        if (pid.isEmpty()) throw new IOException("歌单标识无效");

        if ("kugou".equals(p)) {
            String uid = creds.optString("userid", rec.optString("uid", ""));
            String token = creds.optString("token", "");
            long listId = 0;
            try { listId = Long.parseLong(pid); } catch (Exception ignored) {}
            if (listId <= 0) throw new IOException("酷狗歌单标识无效");
            JSONObject body = new JSONObject();
            body.put("total_ver", 0);
            body.put("listid", listId);
            body.put("type", 0);
            body.put("sort", 0);
            body.put("tags", "");
            body.put("intro", playlist.optString("description", ""));
            body.put("name", trimmed);
            kugouCloudlistEncrypted("/v1/modify_list", body, uid, token, creds);
            return new JSONObject().put("name", trimmed);
        } else if ("qishui".equals(p)) {
            String cookie = creds.optString("cookie", "");
            JSONObject body = new JSONObject();
            body.put("playlist_id", pid);
            body.put("name", trimmed);
            qishuiPcPost("/luna/pc/me/playlist/update", body, cookie);
            return new JSONObject().put("name", trimmed);
        } else if ("bodian".equals(p)) {
            long num = 0;
            try { num = Long.parseLong(pid); } catch (Exception ignored) {}
            if (num <= 0) throw new IOException("波点歌单标识无效");
            Map<String, String> infoPr = new LinkedHashMap<>();
            infoPr.put("source", "5");
            JSONObject infoResp = bodianCall("/api/service/playlist/info/" + pid, infoPr, null, "GET", true, false);
            JSONObject info = infoResp.optJSONObject("data");
            JSONArray tags = new JSONArray();
            if (info != null && info.optJSONArray("categories") != null) {
                JSONArray cats = info.optJSONArray("categories");
                for (int i = 0; i < cats.length(); i++) {
                    JSONObject c = cats.optJSONObject(i);
                    if (c != null && c.optInt("id", 0) > 0) tags.put(c.optInt("id"));
                }
            }
            JSONObject body = new JSONObject();
            body.put("id", num);
            body.put("name", trimmed);
            body.put("description", info != null ? info.optString("description", "") : "");
            body.put("pic", info != null ? info.optString("pic", "") : "");
            body.put("categoryList", tags);
            bodianCall("/api/service/playlist", Collections.emptyMap(), body, "PUT", true, false);
            return new JSONObject().put("name", trimmed);
        }
        throw new IOException("当前平台暂不支持编辑歌单");
    }

    JSONObject playlistTracks(JSONObject playlist, JSONArray tracks, boolean adding) throws Exception {
        JSONObject rec = activeRecord();
        if (rec == null) throw new IOException("请先登录");
        return playlistTracksForRecord(rec, playlist, tracks, adding);
    }

    JSONObject otherAccountPlaylistTracks(String platform, String accountId, JSONObject playlist, JSONArray tracks, boolean adding) throws Exception {
        String p = platform == null ? "" : platform.trim();
        String aid = accountId == null ? "" : accountId.trim();
        JSONObject match = null;
        synchronized (this) {
            for (int i = 0; i < savedAccounts.length(); i++) {
                JSONObject rec = savedAccounts.optJSONObject(i);
                if (rec == null) continue;
                if (p.equals(rec.optString("platform", "")) && aid.equals(rec.optString("id", ""))) {
                    JSONObject creds = rec.optJSONObject("credentials");
                    if (creds != null && creds.length() > 0) match = new JSONObject(rec.toString());
                    break;
                }
            }
        }
        if (match == null) throw new IOException("该平台账号未登录或凭证已失效");
        if (playlist != null && playlist.optBoolean("favoriteTarget")) {
            playlist = likedPlaylistForRecord(match);
        }
        return playlistTracksForRecord(match, playlist, tracks, adding);
    }

    private JSONObject playlistTracksForRecord(JSONObject rec, JSONObject playlist, JSONArray tracks, boolean adding) throws Exception {
        if (rec == null) throw new IOException("请先登录");
        if (tracks == null || tracks.length() == 0) throw new IOException("未选择歌曲");
        String p = rec.optString("platform", "");
        JSONObject creds = rec.optJSONObject("credentials");
        if (creds == null) creds = new JSONObject();
        String pid = playlist == null ? "" : firstNonEmpty(playlist.optString("rawId"), playlist.optString("id"));
        if (pid.isEmpty()) throw new IOException("歌单标识无效");

        if ("spotify".equals(p)) {
            List<String> tids = new ArrayList<>();
            for (int i = 0; i < tracks.length(); i++) {
                JSONObject t = tracks.optJSONObject(i);
                if (t == null) continue;
                String tid = t.optString("spotifyTrackId", "");
                if (!tid.isEmpty()) tids.add(tid);
            }
            if (tids.isEmpty()) throw new IOException("缺少 Spotify 歌曲标识");
            spotifyApi.updatePlaylistTracks(pid, tids, adding, creds);
            return new JSONObject().put("ok", true);
        }
        if ("applemusic".equals(p)) {
            if (!adding) throw new IOException(I18n.t("Apple Music 暂不支持从歌单移除歌曲", "Removing tracks from Apple Music playlists is not supported."));
            List<String> cids = new ArrayList<>();
            for (int i = 0; i < tracks.length(); i++) {
                JSONObject t = tracks.optJSONObject(i);
                if (t == null) continue;
                String cid = t.optString("appleMusicCatalogId", "");
                if (cid.isEmpty()) cid = t.optString("appleMusicId", "");
                if (!cid.isEmpty()) cids.add(cid);
            }
            if (cids.isEmpty()) throw new IOException("缺少 Apple Music 歌曲标识");
            appleMusicApi.addTracksToPlaylist(pid, cids, credsMap(creds));
            return new JSONObject().put("ok", true);
        }
        if ("kugou".equals(p)) {
            String uid = creds.optString("userid", rec.optString("uid", ""));
            String token = creds.optString("token", "");
            long uidNum = 0, listId = 0;
            try { uidNum = Long.parseLong(uid); } catch (Exception ignored) {}
            try { listId = Long.parseLong(pid); } catch (Exception ignored) {}
            if (listId <= 0) throw new IOException("酷狗歌单标识无效");
            if (adding) {
                JSONArray resources = new JSONArray();
                for (int i = 0; i < tracks.length(); i++) {
                    JSONObject t = tracks.optJSONObject(i);
                    if (t == null) continue;
                    String hash = firstNonEmpty(t.optString("hash"), t.optString("kugouHash"));
                    if (hash.isEmpty()) continue;
                    String tName = t.optString("name", "");
                    String tAr = t.optString("artist", "");
                    JSONObject res = new JSONObject();
                    res.put("number", 1);
                    res.put("name", tAr.isEmpty() ? tName : (tAr + " - " + tName));
                    res.put("hash", hash);
                    res.put("size", 0);
                    res.put("sort", 0);
                    res.put("timelen", 0);
                    res.put("bitrate", 0);
                    long albumId = 0, mixId = 0;
                    try { albumId = Long.parseLong(t.optString("albumId", "0")); } catch (Exception ignored) {}
                    try { mixId = Long.parseLong(firstNonEmpty(t.optString("kugouAlbumAudioId"), t.optString("mixSongId"), "0")); } catch (Exception ignored) {}
                    res.put("album_id", albumId);
                    res.put("mixsongid", mixId);
                    resources.put(res);
                }
                if (resources.length() == 0) throw new IOException("未找到有效的酷狗歌曲标识");
                JSONObject body = new JSONObject();
                body.put("userid", uidNum);
                body.put("token", token);
                body.put("listid", listId);
                body.put("list_ver", 0);
                body.put("type", 0);
                body.put("slow_upload", 1);
                body.put("scene", "false;null");
                body.put("data", resources);
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("last_time", String.valueOf(System.currentTimeMillis() / 1000L));
                pr.put("last_area", "gztx");
                kugouRequest(KG_GATEWAY, "/v6/add_song", pr, false, creds, body, "cloudlist.service.kugou.com");
            } else {
                // 先拉歌单条目匹配 fileid
                JSONObject listBody = new JSONObject();
                listBody.put("userid", uidNum);
                listBody.put("token", token);
                listBody.put("listid", listId);
                listBody.put("type", 0);
                listBody.put("page", 1);
                listBody.put("pagesize", 500);
                JSONObject listResp = kugouRequest(KG_GATEWAY, "/v2/get_list_all_file", Collections.emptyMap(), false, creds, listBody, "cloudlist.service.kugou.com");
                JSONArray rows = listResp.optJSONObject("data") != null ? listResp.optJSONObject("data").optJSONArray("info") : listResp.optJSONArray("info");
                JSONArray fileIds = new JSONArray();
                if (rows != null) {
                    for (int i = 0; i < tracks.length(); i++) {
                        JSONObject t = tracks.optJSONObject(i);
                        if (t == null) continue;
                        String hash = firstNonEmpty(t.optString("hash"), t.optString("kugouHash")).toLowerCase(Locale.ROOT);
                        String mix = firstNonEmpty(t.optString("kugouAlbumAudioId"), t.optString("mixSongId"));
                        for (int j = 0; j < rows.length(); j++) {
                            JSONObject row = rows.optJSONObject(j);
                            if (row == null) continue;
                            String rHash = firstNonEmpty(row.optString("hash"), row.optString("FileHash")).toLowerCase(Locale.ROOT);
                            String rMix = firstNonEmpty(row.optString("mixsongid"), row.optString("album_audio_id"));
                            boolean hit = (!mix.isEmpty() && !"0".equals(mix) && mix.equals(rMix)) || (!hash.isEmpty() && hash.equals(rHash));
                            if (hit) {
                                long fid = row.optLong("fileid", row.optLong("file_id", 0));
                                if (fid > 0) {
                                    fileIds.put(new JSONObject().put("fileid", fid));
                                    break;
                                }
                            }
                        }
                    }
                }
                if (fileIds.length() == 0) throw new IOException("未在歌单中找到该歌曲，请刷新后重试");
                JSONObject delBody = new JSONObject();
                delBody.put("listid", listId);
                delBody.put("userid", uidNum);
                delBody.put("token", token);
                delBody.put("type", 0);
                delBody.put("list_ver", 0);
                delBody.put("data", fileIds);
                kugouRequest(KG_GATEWAY, "/v4/delete_songs", Collections.emptyMap(), false, creds, delBody, "cloudlist.service.kugou.com");
            }
            return new JSONObject().put("ok", true);
        } else if ("qishui".equals(p)) {
            String cookie = creds.optString("cookie", "");
            JSONArray media = new JSONArray();
            for (int i = 0; i < tracks.length(); i++) {
                JSONObject t = tracks.optJSONObject(i);
                if (t == null) continue;
                String tid = firstNonEmpty(t.optString("qishuiTrackId"), t.optString("rawId"), t.optString("id"));
                if (!tid.isEmpty()) media.put(new JSONObject().put("id", tid).put("type", "track"));
            }
            if (media.length() == 0) throw new IOException("未找到有效的汽水歌曲标识");
            JSONObject body = new JSONObject();
            body.put("playlist_id", pid);
            body.put("media", media);
            qishuiPcPost(adding ? "/luna/pc/me/playlist/media/append" : "/luna/pc/me/playlist/media/delete", body, cookie);
            return new JSONObject().put("ok", true);
        } else if ("bodian".equals(p)) {
            long num = 0;
            try { num = Long.parseLong(pid); } catch (Exception ignored) {}
            if (num <= 0) throw new IOException("波点歌单标识无效");
            JSONArray ids = new JSONArray();
            for (int i = 0; i < tracks.length(); i++) {
                JSONObject t = tracks.optJSONObject(i);
                if (t == null) continue;
                String mid = firstNonEmpty(t.optString("bodianMusicId"), t.optString("rawId"), t.optString("id"));
                try {
                    long midNum = Long.parseLong(mid);
                    if (midNum > 0) ids.put(midNum);
                } catch (Exception ignored) {}
            }
            if (ids.length() == 0) throw new IOException("未找到有效的波点歌曲标识");
            JSONObject body = new JSONObject();
            body.put("playlistId", num);
            body.put("musicIds", ids);
            bodianCall(adding ? "/api/service/playlist/music" : "/api/service/playlist/music/delete",
                Collections.emptyMap(), body, "POST", true, creds);
            return new JSONObject().put("ok", true);
        }
        throw new IOException("当前平台暂不支持修改歌单歌曲");
    }

    // MARK: - Unified Feature APIs

    JSONObject fetchHome() throws Exception {
        return fetchHome(null);
    }

    // platform 为空时按当前主平台；显式平台用于推荐页「多平台推荐」板块整页搬运。
    JSONObject fetchHome(String platform) throws Exception {
        String p = (platform == null || platform.trim().isEmpty()) ? activePlatform() : platform.trim();
        JSONObject out = new JSONObject();
        out.put("playlists", new JSONArray());
        out.put("charts", new JSONArray());
        out.put("newSongs", new JSONArray());
        out.put("newAlbums", new JSONArray());
        out.put("topArtists", new JSONArray());
        if ("kugou".equals(p)) {
            JSONObject rec = recordForPlatform(p);
            JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;
            ExecutorService pool = Executors.newFixedThreadPool(8);
            try {
                Future<JSONArray> fPlaylists = pool.submit(() -> {
                    try {
                        Map<String, String> pr = new LinkedHashMap<>();
                        pr.put("category_id", "0");
                        pr.put("page", "1");
                        pr.put("pagesize", "24");
                        JSONObject resp = kugouRequest(KG_GATEWAY, "/v2/special_recommend", pr, false, creds);
                        JSONArray lists = parseKugouPlaylists(resp);
                        return lists.length() == 0 ? fetchKugouWebPlaylists(1) : lists;
                    } catch (Exception ignored) {
                        try { return fetchKugouWebPlaylists(1); } catch (Exception ignored2) { return new JSONArray(); }
                    }
                });
                Future<JSONArray> fCharts = pool.submit(() -> {
                    try {
                        JSONObject resp = kugouRequest(KG_GATEWAY, "/rank/v1/list", Collections.emptyMap(), false, creds);
                        JSONArray charts = parseKugouCharts(resp);
                        return charts.length() == 0 ? fetchKugouWebCharts() : charts;
                    } catch (Exception ignored) {
                        try { return fetchKugouWebCharts(); } catch (Exception ignored2) { return new JSONArray(); }
                    }
                });
                Future<JSONArray> fTrending = pool.submit(() -> fetchKugouHomeSafe(() -> fetchKugouCardSongs(3, creds)));
                Future<JSONArray> fForYou = pool.submit(() -> fetchKugouHomeSafe(() -> fetchKugouCardSongs(1, creds)));
                Future<JSONArray> fNewSongs = pool.submit(() -> fetchKugouHomeSafe(() -> fetchKugouNewSongs(creds)));
                Future<JSONArray> fHiddenGems = pool.submit(() -> fetchKugouHomeSafe(() -> fetchKugouCardSongs(4, creds)));
                Future<JSONArray> fNewAlbums = pool.submit(this::fetchKugouNewAlbums);
                Future<JSONArray> fTopArtists = pool.submit(this::fetchKugouTopArtists);

                out.put("playlists", awaitJsonArray(fPlaylists));
                out.put("charts", awaitJsonArray(fCharts));
                out.put("trending", awaitJsonArray(fTrending));
                out.put("forYou", awaitJsonArray(fForYou));
                out.put("newSongs", awaitJsonArray(fNewSongs));
                out.put("hiddenGems", awaitJsonArray(fHiddenGems));
                out.put("newAlbums", awaitJsonArray(fNewAlbums));
                out.put("topArtists", awaitJsonArray(fTopArtists));
            } finally {
                pool.shutdownNow();
            }
        } else if ("bodian".equals(p)) {
            JSONObject bRec = recordForPlatform(p);
            JSONObject bCreds = bRec != null ? bRec.optJSONObject("credentials") : null;
            try {
                JSONObject resp = bodianCall("/api/service/home/bangNew", Collections.emptyMap(), null, "GET", false, bCreds);
                out.put("charts", parseBodianBangNew(resp));
            } catch (Exception ignored) {}
            try { populateBodianHomeModules(out, bCreds); } catch (Exception ignored) {}
        } else if ("spotify".equals(p)) {
            JSONObject spRec = recordForPlatform(p);
            JSONObject spCreds = spRec != null ? spRec.optJSONObject("credentials") : null;
            return spotifyApi.fetchHome(spCreds);
        } else if ("applemusic".equals(p)) {
            JSONObject amRec = recordForPlatform(p);
            JSONObject amCreds = amRec != null ? amRec.optJSONObject("credentials") : null;
            return appleMusicApi.fetchHome(credsMap(amCreds));
        } else if ("qishui".equals(p)) {
            String qsCookie = qishuiCookieFor(p);
            try { out.put("scenes", fetchQishuiScenes(qsCookie)); } catch (Exception ignored) {}
            try {
                JSONObject resp = null;
                try { resp = qishuiPcPost("/luna/pc/discover", new JSONObject(), qsCookie); } catch (Exception ignored2) {}
                out.put("charts", parseQishuiCharts(resp));
            } catch (Exception ignored) {}
            try { out.put("radios", fetchQishuiRadios(qsCookie)); } catch (Exception ignored) {}
        }
        return out;
    }

    // 推荐页「多平台推荐」板块：按显式平台取推荐歌单，不受当前主平台影响。
    // 单个平台取不到（未登录、接口失败）时返回空列表，由前端渲染占位文案。
    JSONObject fetchPlatformRecommend(String platform) throws Exception {
        String p = (platform == null || platform.trim().isEmpty()) ? activePlatform() : platform.trim();
        JSONObject out = new JSONObject();
        JSONArray playlists = new JSONArray();
        JSONObject creds = credentialsForPlatform(p);
        try {
            if ("kugou".equals(p)) {
                try {
                    Map<String, String> pr = new LinkedHashMap<>();
                    pr.put("category_id", "0");
                    pr.put("page", "1");
                    pr.put("pagesize", "12");
                    JSONObject resp = kugouRequest(KG_GATEWAY, "/v2/special_recommend", pr, false, creds);
                    playlists = parseKugouPlaylists(resp);
                } catch (Exception ignored) {}
                if (playlists.length() == 0) {
                    try { playlists = fetchKugouWebPlaylists(1); } catch (Exception ignored) {}
                }
            } else if ("bodian".equals(p)) {
                try {
                    JSONObject resp = bodianCall("/api/service/finds/playlist", Collections.emptyMap(), null, "GET", false, creds);
                    playlists = parseBodianFindsPlaylists(resp);
                } catch (Exception ignored) {}
            } else if ("spotify".equals(p)) {
                try { playlists = spotifyApi.fetchRecommendedPlaylists(creds); } catch (Exception ignored) {}
            } else if ("applemusic".equals(p)) {
                try {
                    JSONObject home = appleMusicApi.fetchHome(credsMap(creds));
                    JSONArray merged = new JSONArray();
                    JSONArray secs = home.optJSONArray("madeSections");
                    for (int i = 0; secs != null && i < secs.length(); i++) {
                        JSONArray pls = secs.optJSONObject(i).optJSONArray("playlists");
                        for (int j = 0; pls != null && j < pls.length(); j++) merged.put(pls.optJSONObject(j));
                    }
                    JSONArray pls = home.optJSONArray("playlists");
                    for (int i = 0; pls != null && i < pls.length(); i++) merged.put(pls.optJSONObject(i));
                    playlists = merged;
                } catch (Exception ignored) {}
            } else if ("qishui".equals(p)) {
                try {
                    JSONObject resp = fetchQishuiDiscoveryPlaylists(new JSONArray(), qishuiCookieFor(p));
                    JSONArray all = resp.optJSONArray("playlists");
                    if (all != null) playlists = all;
                } catch (Exception ignored) {}
            }
        } catch (Exception ignored) {}
        JSONArray limited = new JSONArray();
        for (int i = 0; i < playlists.length() && i < 12; i++) {
            JSONObject row = playlists.optJSONObject(i);
            if (row != null) limited.put(row);
        }
        out.put("platform", p);
        out.put("playlists", limited);
        return out;
    }

    private static JSONArray fetchKugouHomeSafe(Callable<JSONArray> supplier) {
        try {
            JSONArray r = supplier.call();
            return r != null ? r : new JSONArray();
        } catch (Exception ignored) {
            return new JSONArray();
        }
    }

    private static JSONArray awaitJsonArray(Future<JSONArray> f) {
        try {
            JSONArray r = f.get();
            return r != null ? r : new JSONArray();
        } catch (Exception ignored) {
            return new JSONArray();
        }
    }

    JSONObject fetchExplore(String category, int offset, JSONArray exposureIds, String platform) throws Exception {
        String p = platform.isEmpty() ? activePlatform() : platform;
        JSONObject creds = credentialsForPlatform(p);
        JSONObject out = new JSONObject();
        out.put("playlists", new JSONArray());
        out.put("more", false);
        boolean isRank = "排行榜".equals(category);
        if ("spotify".equals(p)) {
            if (!isRank) {
                try { out.put("playlists", spotifyApi.fetchRecommendedPlaylists(creds)); } catch (Exception ignored) {}
            }
            return out;
        }
        if ("applemusic".equals(p)) {
            if (!isRank) {
                try {
                    JSONObject home = appleMusicApi.fetchHome(credsMap(creds));
                    out.put("playlists", home.optJSONArray("playlists") != null ? home.optJSONArray("playlists") : new JSONArray());
                } catch (Exception ignored) {}
            }
            return out;
        }
        if ("kugou".equals(p)) {
            if (isRank) {
                JSONArray charts = new JSONArray();
                try {
                    JSONObject resp = kugouRequest(KG_GATEWAY, "/rank/v1/list", Collections.emptyMap(), false, creds);
                    charts = parseKugouCharts(resp);
                } catch (Exception ignored) {}
                if (charts.length() == 0) charts = fetchKugouWebCharts();
                out.put("playlists", charts);
            } else {
                int sortId = kugouSortId(category);
                JSONArray list = new JSONArray();
                try { list = fetchKugouSortedPlaylists(sortId); } catch (Exception ignored) {}
                if (list.length() == 0) {
                    int pageNum = Math.max(1, offset / 30 + 1);
                    try { list = fetchKugouWebPlaylists(pageNum); } catch (Exception ignored2) {}
                }
                out.put("playlists", list);
                out.put("more", false);
            }
        } else if ("bodian".equals(p)) {
            if (isRank) {
                JSONObject resp = bodianCall("/api/service/home/bangNew", Collections.emptyMap(), null, "GET", false, creds);
                out.put("playlists", parseBodianBangNew(resp));
            } else {
                int catId = bodianCategoryId(category);
                if (catId > 0) {
                    Map<String, String> pr = new LinkedHashMap<>();
                    pr.put("pn", String.valueOf(Math.max(1, offset / 30 + 1)));
                    pr.put("rn", "30");
                    JSONObject resp = bodianCall("/api/service/category/" + catId + "/playlist", pr, null, "GET", false, creds);
                    JSONArray list = parseBodianPlaylists(resp);
                    out.put("playlists", list);
                    JSONObject data = resp.optJSONObject("data");
                    JSONArray rows = data == null ? null : data.optJSONArray("playLists");
                    int total = data == null ? -1 : data.optInt("total", -1);
                    out.put("more", rows != null && rows.length() > 0 &&
                        (total >= 0 ? (offset / 30 + 1) * 30 < total : rows.length() == 30));
                } else {
                    JSONObject resp = bodianCall("/api/service/finds/playlist", Collections.emptyMap(), null, "GET", false, creds);
                    JSONArray list = parseBodianFindsPlaylists(resp);
                    out.put("playlists", list);
                    out.put("more", false);
                }
            }
        } else if ("qishui".equals(p)) {
            if (isRank) {
                JSONObject resp = null;
                try { resp = qishuiPcPost("/luna/pc/discover", new JSONObject(), qishuiCookieFor(p)); } catch (Exception ignored) {}
                out.put("playlists", parseQishuiCharts(resp));
            } else {
                return fetchQishuiDiscoveryPlaylists(exposureIds, qishuiCookieFor(p));
            }
        }
        return out;
    }

    private static int kugouSortId(String category) {
        if ("最热".equals(category)) return 6;
        if ("最新".equals(category)) return 7;
        if ("热藏".equals(category)) return 3;
        if ("飙升".equals(category)) return 8;
        return 5;
    }

    private static int bodianCategoryId(String category) {
        if ("流行".equals(category)) return 88;
        if ("网红".equals(category)) return 77;
        if ("动漫".equals(category)) return 84;
        if ("古风".equals(category)) return 79;
        if ("金曲".equals(category)) return 86;
        if ("民谣".equals(category)) return 90;
        if ("摇滚".equals(category)) return 89;
        if ("电音".equals(category)) return 122;
        if ("嘻哈".equals(category)) return 91;
        if ("老歌".equals(category)) return 85;
        return 0;
    }

    private static final String KG_UPSTREAM_SALT = "OIlwieks28dk2k092lksi2UIkp";

    private JSONObject kugouUpstreamRequest(String path, Map<String, String> extraParams, JSONObject body, JSONObject creds) throws Exception {
        TreeMap<String, String> sorted = new TreeMap<>();
        boolean chart = "/openapi/kmr/v2/rank/audio".equals(path);
        String dfid = creds != null ? creds.optString("dfid", "-") : "-";
        String mid = creds != null ? creds.optString("KUGOU_API_MID", kgMid) : kgMid;
        sorted.put("dfid", dfid);
        sorted.put("mid", mid);
        sorted.put("uuid", "-");
        sorted.put("appid", KG_UPSTREAM_APPID);
        sorted.put("clientver", KG_UPSTREAM_VER);
        sorted.put("clienttime", String.valueOf(System.currentTimeMillis() / 1000L));
        if (creds != null && !creds.optString("token").isEmpty() && !creds.optString("userid").isEmpty()) {
            sorted.put("token", creds.optString("token"));
            sorted.put("userid", creds.optString("userid"));
        }
        if (extraParams != null) sorted.putAll(extraParams);
        String bodyStr = body != null ? body.toString() : "";
        StringBuilder sb = new StringBuilder(KG_UPSTREAM_SALT);
        for (Map.Entry<String, String> e : sorted.entrySet()) sb.append(e.getKey()).append('=').append(e.getValue());
        sb.append(bodyStr).append(KG_UPSTREAM_SALT);
        sorted.put("signature", md5Hex(sb.toString()));

        StringBuilder url = new StringBuilder(KG_GATEWAY).append(path).append('?');
        boolean first = true;
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            if (!first) url.append('&');
            first = false;
            url.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
        }
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", KG_UA);
        headers.put("Content-Type", "application/json");
        headers.put("kg-rc", "1");
        headers.put("kg-thash", "5d816a0");
        headers.put("kg-rec", "1");
        headers.put("kg-rf", "B9EDA08A64250DEFFBCADDEE00F8F25F");
        headers.put("dfid", dfid);
        headers.put("mid", mid);
        if (chart) headers.put("kg-tid", "369");
        if (path.equals("/v1/search/author")) headers.put("x-router", "complexsearch.kugou.com");
        if (path.equals("/openapi/kmr/v2/audio_group/author")) headers.put("kg-tid", "36");
        if (path.equals("/v1/album_audio/lite")) {
            headers.put("kg-tid", "255");
            headers.put("x-router", "openapi.kugou.com");
        }
        if ("/v3/get_list_info".equals(path)) headers.put("x-router", "pubsongs.kugou.com");
        if (creds != null && !creds.optString("token").isEmpty()) {
            headers.put("Cookie", "userid=" + creds.optString("userid") + "; token=" + creds.optString("token")
                + "; KUGOU_API_MID=" + mid + "; dfid=" + dfid);
        }
        return new JSONObject(body == null ? httpGet(url.toString(), headers) : httpPost(url.toString(), bodyStr, headers));
    }

    private JSONArray fetchKugouCardSongs(int cardId, JSONObject creds) throws Exception {
        long clientTime = System.currentTimeMillis();
        String fakem = "60f7ebf1f812edbac3c63a7310001701760f";
        String key = md5Hex(KG_UPSTREAM_APPID + KG_UPSTREAM_SALT + KG_UPSTREAM_VER + clientTime);
        long uid = 0L;
        if (creds != null) { try { uid = Long.parseLong(creds.optString("userid", "0")); } catch (Exception ignored) {} }
        Map<String, String> pr = new LinkedHashMap<>();
        pr.put("card_id", String.valueOf(cardId));
        pr.put("fakem", fakem);
        pr.put("area_code", "1");
        pr.put("platform", "ios");
        JSONObject data = new JSONObject();
        data.put("appid", Integer.parseInt(KG_UPSTREAM_APPID));
        data.put("clientver", Integer.parseInt(KG_UPSTREAM_VER));
        data.put("platform", "android");
        data.put("clienttime", clientTime);
        data.put("userid", uid);
        data.put("key", key);
        data.put("fakem", fakem);
        data.put("area_code", 1);
        data.put("mid", creds != null ? creds.optString("KUGOU_API_MID", kgMid) : kgMid);
        data.put("uuid", "-");
        data.put("client_playlist", new JSONArray());
        data.put("u_info", "a0c35cd40af564444b5584c2754dedec");
        JSONObject resp = kugouUpstreamRequest("/singlecardrec.service/v1/single_card_recommend", pr, data, creds);
        return parseKugouTracks(resp);
    }

    private JSONArray fetchKugouNewSongs(JSONObject creds) throws Exception {
        long uid = 0L;
        if (creds != null) { try { uid = Long.parseLong(creds.optString("userid", "0")); } catch (Exception ignored) {} }
        JSONObject data = new JSONObject();
        data.put("rank_id", 21608);
        data.put("userid", uid);
        data.put("page", 1);
        data.put("pagesize", 24);
        data.put("tags", new JSONArray());
        JSONObject resp = kugouUpstreamRequest("/musicadservice/container/v1/newsong_publish", Collections.emptyMap(), data, creds);
        return parseKugouTracks(resp);
    }

    private JSONArray fetchKugouNewAlbums() {
        JSONArray out = new JSONArray();
        try {
            Map<String, String> hdrs = Collections.singletonMap("User-Agent", BROWSER_UA);
            JSONObject root = new JSONObject(httpGet("http://mcdnbj.kugou.com/api/v3/album/new?version=9108&plat=0&pagesize=20&page=1", hdrs));
            JSONObject data = root.optJSONObject("data");
            JSONArray info = data != null ? data.optJSONArray("info") : null;
            if (info != null) {
                for (int i = 0; i < info.length(); i++) {
                    JSONObject row = info.optJSONObject(i);
                    if (row == null) continue;
                    String id = row.optString("albumid", "");
                    String name = row.optString("albumname", "");
                    if (id.isEmpty() || name.isEmpty()) continue;
                    JSONObject al = new JSONObject();
                    al.put("id", id);
                    al.put("platform", "kugou");
                    al.put("name", name);
                    al.put("picUrl", upgradeCoverUrl(row.optString("imgurl", "")));
                    al.put("artistName", row.optString("singername", ""));
                    out.put(al);
                }
            }
        } catch (Exception ignored) {}
        return out;
    }

    private JSONArray fetchKugouTopArtists() {
        JSONArray out = new JSONArray();
        try {
            Map<String, String> hdrs = Collections.singletonMap("User-Agent", BROWSER_UA);
            JSONObject root = new JSONObject(httpGet("http://m.kugou.com/singer/list/88?json=true", hdrs));
            JSONObject singers = root.optJSONObject("singers");
            JSONObject list = singers != null ? singers.optJSONObject("list") : null;
            JSONArray info = list != null ? list.optJSONArray("info") : null;
            if (info != null) {
                for (int i = 0; i < Math.min(info.length(), 18); i++) {
                    JSONObject row = info.optJSONObject(i);
                    if (row == null) continue;
                    String id = row.optString("singerid", "");
                    String name = row.optString("singername", "");
                    if (id.isEmpty() || name.isEmpty()) continue;
                    JSONObject ar = new JSONObject();
                    ar.put("id", id);
                    ar.put("platform", "kugou");
                    ar.put("name", name);
                    ar.put("picUrl", upgradeCoverUrl(row.optString("imgurl", "")));
                    out.put(ar);
                }
            }
        } catch (Exception ignored) {}
        return out;
    }

    private JSONArray fetchKugouSortedPlaylists(int sortId) throws Exception {
        String html = httpGet("https://www.kugou.com/yy/special/index/1-" + sortId + "-0.html",
            Collections.singletonMap("User-Agent", BROWSER_UA));
        java.util.regex.Pattern pat = java.util.regex.Pattern.compile(
            "<li class=\"s_(\\d+)\"[\\s\\S]*?<a[^>]+title=\"([^\"]+)\" href=\"https://www\\.kugou\\.com/songlist/(gcid_[^/]+)/\"[\\s\\S]*?_src=\"([^\"]+)\"");
        java.util.regex.Matcher m = pat.matcher(html);
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        while (m.find()) {
            String specialId = m.group(1);
            String gcid = m.group(3);
            String title = m.group(2).replace("&amp;", "&").replace("&quot;", "\"").trim();
            String cover = upgradeCoverUrl(m.group(4));
            if (gcid == null || gcid.isEmpty() || title.isEmpty() || !seen.add(gcid)) continue;
            JSONObject p = new JSONObject();
            p.put("id", gcid);
            if (specialId != null && !specialId.isEmpty()) p.put("specialId", specialId);
            p.put("platform", "kugou");
            p.put("name", title);
            p.put("coverUrl", cover);
            p.put("trackCount", 0);
            out.put(p);
        }
        return out;
    }

    private void populateBodianHomeModules(JSONObject out) throws Exception {
        populateBodianHomeModules(out, null);
    }

    private void populateBodianHomeModules(JSONObject out, JSONObject creds) throws Exception {
        JSONObject idx = bodianCall("/api/service/home/index", Collections.emptyMap(), null, "GET", false, creds);
        JSONObject idxData = idx.optJSONObject("data");
        JSONArray mods = idxData != null ? idxData.optJSONArray("moduleList") : null;
        if (mods == null) return;
        for (int i = 0; i < mods.length(); i++) {
            JSONObject mod = mods.optJSONObject(i);
            if (mod == null) continue;
            int id = mod.optInt("id", 0);
            int type = mod.optInt("type", 0);
            if (id <= 0 || (type != 3 && type != 4 && type != 5 && type != 10 && type != 11)) continue;
            // 先把「这个槽位是否已经有结果」判掉，避免为已填满的槽位白跑一次模块请求。
            String slot = type == 3 ? "encounterSongs"
                    : type == 10 ? "similarSongs"
                    : type == 5 ? "treasurePlaylists"
                    : type == 4 ? "personalPlaylists" : "themePlaylists";
            if (out.has(slot)) continue;
            try {
                JSONObject mResp = bodianCall("/api/service/home/module", Collections.singletonMap("moduleId", String.valueOf(id)), null, "GET", false, creds);
                JSONObject mData = mResp.optJSONObject("data");
                if (mData == null) continue;
                if (type == 3 && !out.has("encounterSongs")) {
                    out.put("encounterSongs", parseBodianTracks(mResp));
                } else if (type == 10 && !out.has("similarSongs")) {
                    out.put("similarSongs", parseBodianTracks(mResp));
                } else if (type == 5 && !out.has("treasurePlaylists")) {
                    out.put("treasurePlaylists", parseBodianPlaylists(mResp));
                } else if ((type == 4 && !out.has("personalPlaylists")) || (type == 11 && !out.has("themePlaylists"))) {
                    JSONArray groups = mData.optJSONArray("songList");
                    JSONArray aiOut = new JSONArray();
                    if (groups != null) {
                        for (int g = 0; g < groups.length(); g++) {
                            JSONObject grp = groups.optJSONObject(g);
                            if (grp == null) continue;
                            String pass = grp.optString("passRecName", "");
                            String title = firstNonEmpty(grp.optString("title"), pass);
                            JSONArray songs = grp.optJSONArray("songs");
                            if (title.isEmpty() || songs == null || songs.length() == 0) continue;
                            String cover = firstBodianTrackCover(parseBodianTracks(new JSONObject().put("list", songs)));
                            JSONObject p = new JSONObject();
                            p.put("id", "ai:" + g + ":" + pass);
                            p.put("platform", "bodian");
                            p.put("name", title);
                            p.put("coverUrl", cover);
                            p.put("trackCount", 30);
                            aiOut.put(p);
                        }
                    }
                    out.put(type == 4 ? "personalPlaylists" : "themePlaylists", aiOut);
                }
            } catch (Exception ignored) {}
        }
    }

    JSONArray fetchQishuiScenes() {
        return fetchQishuiScenes(activeQishuiCookie());
    }

    JSONArray fetchQishuiScenes(String cookie) {
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        String[][] defaults = new String[][]{
            {"默认推荐", "default"},
            {"熟悉模式", "familiar"},
            {"新鲜模式", "fresh"}
        };
        for (String[] d : defaults) {
            seen.add(d[1]);
            try {
                JSONObject s = new JSONObject();
                s.put("title", d[0]);
                s.put("mode", d[1]);
                s.put("sceneId", -1);
                out.put(s);
            } catch (Exception ignored) {}
        }
        try {
            if (cookie != null && !cookie.isEmpty()) {
                JSONObject body = qishuiPcPost("/luna/pc/feed/mode", new JSONObject(), cookie);
                JSONArray blocks = body.optJSONArray("feed_mode_block");
                if (blocks != null) {
                    for (int i = 0; i < blocks.length(); i++) {
                        JSONObject block = blocks.optJSONObject(i);
                        JSONArray modes = block != null ? block.optJSONArray("feed_mode") : null;
                        if (modes == null) continue;
                        for (int j = 0; j < modes.length(); j++) {
                            JSONObject entry = modes.optJSONObject(j);
                            if (entry == null) continue;
                            JSONObject entity = entry.optJSONObject("entity");
                            JSONObject scene = entity != null ? entity.optJSONObject("feed_scene_mode") : null;
                            String mode = scene != null ? scene.optString("sub_queue_type", "") : "";
                            String title = entry.optString("text", "");
                            int sid = scene != null ? scene.optInt("scene_mode_id", -1) : -1;
                            if (!mode.isEmpty() && !title.isEmpty() && sid >= 0 && seen.add(mode)) {
                                JSONObject s = new JSONObject();
                                s.put("title", title);
                                s.put("mode", mode);
                                s.put("sceneId", sid);
                                out.put(s);
                            }
                        }
                    }
                }
            }
        } catch (Exception ignored) {}
        return out;
    }

    JSONArray fetchQishuiRadioPage(String mode, int sceneId, long startedAt, int request, String cursor,
                                  JSONArray played, JSONObject state) throws Exception {
        JSONObject payload = new JSONObject()
            .put("played_media", DurationReporter.allowsHistory(appContext, "qishui") ? played : new JSONArray())
            .put("did_first_use_time", startedAt)
            .put("is_first_request", request == 0).put("is_did_first_request", request == 0)
            .put("feed_counts", new JSONObject().put("mix_session_count", request + 1));
        if (!cursor.isEmpty()) payload.put("cursor", cursor);
        if (sceneId >= 0) payload.put("feed_preference", new JSONObject().put("scene_mode_id", sceneId));
        else if (!"default".equals(mode)) payload.put("feed_preference", new JSONObject().put("preference_mode", mode));
        JSONObject result = qishuiPcPost("/luna/pc/feed/song-tab", payload, qishuiCookieFor("qishui"));
        state.put("cursor", result.optString("next_cursor", result.optString("cursor", "")));
        state.put("more", result.optBoolean("has_more", true));
        return parseQishuiTracks(result);
    }

    JSONArray fetchQishuiSceneFeed(String mode, int sceneId) throws Exception {
        String cookie = qishuiCookieFor("qishui");
        // 必须走 /luna/pc/feed/song-tab + feed_preference，和 iOS 端一致：
        // 老接口 /luna/pc/feed 只认 sub_queue_type，返回的是通用推荐流，
        // 于是每个听歌模式播出来的都是同一批歌，和磁贴风格对不上。
        try {
            JSONObject payload = new JSONObject();
            payload.put("played_media", new JSONArray());
            long startedAt = System.currentTimeMillis() / 1000L;
            payload.put("did_first_use_time", startedAt);
            payload.put("is_first_request", true);
            payload.put("is_did_first_request", true);
            payload.put("feed_counts", new JSONObject().put("mix_session_count", 1));
            JSONObject preference = new JSONObject();
            if (sceneId >= 0) {
                preference.put("scene_mode_id", sceneId);
            } else if (mode != null && !mode.isEmpty() && !"default".equals(mode)) {
                preference.put("preference_mode", mode);
            }
            if (preference.length() > 0) payload.put("feed_preference", preference);
            JSONObject resp = qishuiPcPost("/luna/pc/feed/song-tab", payload, cookie);
            JSONArray tracks = parseQishuiTracks(resp);
            if (tracks.length() > 0) return tracks;
        } catch (Exception ignored) {}
        try {
            JSONObject payload = new JSONObject();
            payload.put("count", 20);
            payload.put("sub_queue_type", (mode == null || mode.isEmpty()) ? "default" : mode);
            if (sceneId >= 0) payload.put("scene_mode_id", sceneId);
            JSONObject resp = qishuiPcPost("/luna/pc/feed", payload, cookie);
            JSONArray tracks = parseQishuiTracks(resp);
            if (tracks.length() > 0) return tracks;
        } catch (Exception ignored) {}
        JSONArray fm = fetchFM("qishui");
        if (fm.length() > 0) return fm;
        try {
            JSONObject chart = qishuiGet("/luna/pc/charts/7036274230471712007", qishuiChartQuery(), "");
            return parseQishuiTracks(chart);
        } catch (Exception ignored) {}
        return new JSONArray();
    }

    JSONArray fetchQishuiRadios() {
        return fetchQishuiRadios(activeQishuiCookie());
    }

    JSONArray fetchQishuiRadios(String cookie) {
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        try {
            JSONObject payload = new JSONObject();
            payload.put("block_type", "discover_playlist_mix");
            payload.put("sub_channel_id", -2);
            payload.put("exposure_radio_list", new JSONArray());
            JSONObject body = qishuiPcPost("/luna/pc/discover/mix", payload, cookie == null ? "" : cookie);
            JSONArray blocks = body.optJSONArray("inner_block");
            if (blocks != null) {
                for (int i = 0; i < blocks.length(); i++) {
                    JSONObject block = blocks.optJSONObject(i);
                    JSONArray resources = block != null ? block.optJSONArray("resources") : null;
                    if (resources == null) continue;
                    for (int j = 0; j < resources.length(); j++) {
                        JSONObject res = resources.optJSONObject(j);
                        JSONObject ent = res != null ? res.optJSONObject("entity") : null;
                        JSONObject radio = ent != null ? ent.optJSONObject("radio") : null;
                        if (radio == null) radio = ent != null ? ent.optJSONObject("playlist") : null;
                        if (radio == null) continue;
                        String id = firstNonEmpty(radio.optString("radio_id"), radio.optString("id"));
                        String name = firstNonEmpty(radio.optString("radio_name"), radio.optString("public_title"), radio.optString("title"), radio.optString("name"));
                        if (id.isEmpty() || name.isEmpty() || !seen.add(id)) continue;
                        JSONObject p = new JSONObject();
                        p.put("id", id);
                        p.put("platform", "qishui");
                        p.put("name", name);
                        p.put("coverUrl", qishuiCoverUrl(radio));
                        p.put("subtitle", firstNonEmpty(radio.optString("sub_title"), radio.optString("desc")));
                        p.put("trackCount", radio.optInt("count_tracks", 0));
                        p.put("isRadio", true);
                        out.put(p);
                    }
                }
            }
        } catch (Exception ignored) {}
        return out;
    }

    /**
     * 汽水「精选电台」取歌：电台不是普通歌单，先按 radio_id 请求电台详情；
     * 拿不到曲目再退回歌单详情（部分电台在接口里以 playlist 形态出现）。
     */
    JSONObject fetchQishuiRadioTracks(String id) throws Exception {
        JSONObject out = new JSONObject();
        JSONArray tracks = new JSONArray();
        String cookie = qishuiCookieFor("qishui");
        if (id == null || id.isEmpty()) throw new IOException("电台标识为空");
        try {
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("aid", "386088");
            pr.put("radio_id", id);
            pr.put("cursor", "");
            pr.put("count", "50");
            pr.put("app_name", "luna_pc");
            pr.put("device_platform", "windows");
            pr.put("version_code", "30030000");
            JSONObject resp = qishuiGet("/luna/pc/radio/detail", pr, cookie);
            JSONObject data = resp.optJSONObject("data");
            if (data != null) {
                JSONObject radio = data.optJSONObject("radio");
                if (radio == null) radio = data.optJSONObject("playlist");
                if (radio != null) {
                    String name = firstNonEmpty(radio.optString("radio_name"), radio.optString("title"), radio.optString("name"));
                    if (!name.isEmpty()) out.put("name", name);
                    String cover = qishuiCoverUrl(radio);
                    if (!cover.isEmpty()) out.put("coverUrl", cover);
                }
                tracks = parseQishuiTracks(data);
            }
        } catch (Exception ignored) {}

        if (tracks.length() == 0) {
            // 退回与「歌单/榜单」同一条取歌链路（电台在接口里常以 playlist 形态出现）。
            try {
                JSONObject fallback = fetchPlaylistDetail(id, true, "", "", 0, "");
                JSONArray fbTracks = fallback.optJSONArray("tracks");
                if (fbTracks != null) tracks = fbTracks;
                for (String k : new String[]{"name", "coverUrl", "description"}) {
                    String v = fallback.optString(k, "");
                    if (!v.isEmpty() && !out.has(k)) out.put(k, v);
                }
            } catch (Exception ignored) {}
        }
        out.put("id", id);
        out.put("platform", "qishui");
        out.put("tracks", tracks);
        if (tracks.length() == 0) throw new IOException("该电台暂无可用歌曲");
        return out;
    }

    JSONObject fetchQishuiDiscoveryPlaylists(JSONArray exposureIds, String cookie) throws Exception {
        JSONArray exposure = new JSONArray();
        if (exposureIds != null) {
            for (int i = 0; i < exposureIds.length(); i++) {
                String id = exposureIds.optString(i);
                if (id.matches("[0-9]{1,20}")) exposure.put(new java.math.BigInteger(id));
            }
        }
        JSONObject payload = new JSONObject();
        payload.put("block_type", "discover_playlist_mix");
        payload.put("sub_channel_id", 0);
        payload.put("exposure_radio_list", exposure);
        JSONObject body = qishuiPcPost("/luna/pc/discover/mix", payload, cookie);
        JSONArray blocks = body.optJSONArray("inner_block");
        if (blocks == null) throw new IOException("汽水探索数据格式异常");
        JSONArray items = new JSONArray(), nextExposure = new JSONArray();
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < blocks.length(); i++) {
            JSONObject block = blocks.optJSONObject(i);
            if (block == null) continue;
            String blockId = block.optString("inner_block_id", "");
            if (blockId.matches("[0-9]{1,20}")) nextExposure.put(blockId);
            JSONArray resources = block.optJSONArray("resources");
            for (int j = -1; j < (resources == null ? 0 : resources.length()); j++) {
                JSONObject resource = j < 0 ? block : resources.optJSONObject(j);
                JSONObject entity = resource == null ? null : resource.optJSONObject("entity");
                JSONObject playlist = entity == null ? null : entity.optJSONObject("playlist");
                if (playlist == null) continue;
                String id = playlist.optString("id", "");
                String name = firstNonEmpty(playlist.optString("public_title"), playlist.optString("title"), playlist.optString("name"));
                if (id.isEmpty() || name.isEmpty() || !seen.add(id)) continue;
                items.put(new JSONObject().put("id", id).put("platform", "qishui").put("name", name)
                    .put("coverUrl", qishuiCoverUrl(playlist)).put("trackCount", playlist.optInt("count_tracks", playlist.optInt("track_count", 0))));
            }
        }
        return new JSONObject().put("playlists", items).put("exposureIds", nextExposure).put("more", body.optBoolean("has_more"));
    }

    JSONArray fetchDaily(String platform) throws Exception {
        String p = platform.isEmpty() ? activePlatform() : platform;
        JSONObject creds = credentialsForPlatform(p);
        if ("kugou".equals(p)) {
            try {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("page", "1");
                pr.put("pagesize", "30");
                JSONObject resp = kugouRequest(KG_GATEWAY, "/everydayrec.service/everyday_song_recommend", pr, false, creds);
                JSONArray tracks = parseKugouTracks(resp);
                if (tracks.length() > 0) return tracks;
            } catch (Exception ignored) {}
            try {
                JSONArray card1 = fetchKugouCardSongs(1, creds);
                if (card1.length() > 0) return card1;
            } catch (Exception ignored) {}
            try { return fetchKugouCardSongs(3, creds); } catch (Exception ignored) {}
            return new JSONArray();
        }
        if ("bodian".equals(p)) {
            try {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("index", "0");
                pr.put("passRecName", "潮趣日推");
                JSONObject resp = bodianCall("/api/service/home/aiPlaylistDetail", pr, null, "GET", true, creds);
                JSONArray tracks = parseBodianTracks(resp);
                if (tracks.length() > 0) return tracks;
            } catch (Exception ignored) {}
            JSONObject resp = bodianCall("/api/service/daily/recommend", Collections.emptyMap(), null, "GET", true, creds);
            return parseBodianTracks(resp);
        }
        if ("spotify".equals(p)) {
            return spotifyApi.fetchDaily(creds);
        }
        if ("applemusic".equals(p)) {
            return appleMusicApi.fetchDailySongs(credsMap(creds));
        }
        return new JSONArray();
    }

    JSONArray fetchFM(String platform) throws Exception {
        String p = platform.isEmpty() ? activePlatform() : platform;
        JSONObject creds = credentialsForPlatform(p);
        if ("kugou".equals(p)) {
            // 优先走酷狗官方个性化私人漫游（/v2/personal_recommend，与 iOS 端一致），失败再回退每日推荐
            try {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("action", "play");
                pr.put("mode", "normal");
                pr.put("m_type", "1");
                pr.put("area_code", "1");
                pr.put("remain_songcnt", "0");
                pr.put("is_overplay", "0");
                JSONObject fmResp = kugouRequest("https://persnfm.service.kugou.com", "/v2/personal_recommend", pr, false, creds);
                JSONArray fmTracks = parseKugouTracks(fmResp);
                if (fmTracks.length() > 0) return fmTracks;
            } catch (Exception ignored) {}
            try {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("page", "1");
                pr.put("pagesize", "20");
                JSONObject resp = kugouRequest(KG_GATEWAY, "/everydayrec.service/everyday_song_recommend", pr, false, creds);
                JSONArray tracks = parseKugouTracks(resp);
                if (tracks.length() > 0) return tracks;
            } catch (Exception ignored) {}
            try {
                JSONArray card4 = fetchKugouCardSongs(4, creds);
                if (card4.length() > 0) return card4;
            } catch (Exception ignored) {}
            try { return fetchKugouCardSongs(3, creds); } catch (Exception ignored) {}
            return new JSONArray();
        }
        if ("bodian".equals(p)) {
            try {
                JSONObject resp = bodianCall("/api/service/music/recommendList", Collections.emptyMap(), null, "GET", true, creds);
                JSONArray tracks = parseBodianTracks(resp);
                if (tracks.length() > 0) return tracks;
            } catch (Exception ignored) {}
            JSONObject resp = bodianCall("/api/service/daily/recommend", Collections.emptyMap(), null, "GET", true, creds);
            return parseBodianTracks(resp);
        }
        if ("qishui".equals(p)) {
            try {
                Map<String, String> pr = new LinkedHashMap<>(qishuiChartQuery());
                pr.put("count", "20");
                JSONObject resp = qishuiGet("/luna/pc/feed", pr, qishuiCookieFor(p));
                JSONArray tracks = parseQishuiTracks(resp);
                if (tracks.length() > 0) return tracks;
            } catch (Exception ignored) {}
            try {
                JSONObject chart = qishuiGet("/luna/pc/charts/7036274230471712007", qishuiChartQuery(), "");
                return parseQishuiTracks(chart);
            } catch (Exception ignored) {}
        }
        if ("spotify".equals(p)) {
            return spotifyApi.fetchFM(creds);
        }
        if ("applemusic".equals(p)) {
            return appleMusicApi.fetchPersonalFm(credsMap(creds));
        }
        return new JSONArray();
    }

    JSONArray fetchRank(boolean week) throws Exception {
        if (!"kugou".equals(activePlatform())) return new JSONArray();
        JSONObject rec = activeRecord();
        JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;
        if (creds == null) return new JSONArray();
        String uid = creds.optString("userid", "");
        String token = creds.optString("token", "");
        if (uid.isEmpty() || token.isEmpty()) return new JSONArray();

        long timestamp = System.currentTimeMillis() / 1000L;
        String msg = "{\"clienttime\":" + timestamp + ",\"token\":\"" + token.replace("\"", "") + "\"}";
        byte[] enc = rsaEncryptRaw(msg.getBytes(StandardCharsets.UTF_8), KG_RSA_PUBLIC_KEY);
        if (enc == null) throw new IOException("酷狗听歌排行加密失败");

        JSONObject body = new JSONObject();
        body.put("t_userid", uid);
        body.put("userid", uid);
        body.put("list_type", week ? 0 : 1);
        body.put("area_code", 1);
        body.put("cover", 2);
        body.put("p", bytesToHex(enc).toUpperCase(Locale.ROOT));
        String bodyStr = body.toString();

        TreeMap<String, String> sorted = new TreeMap<>();
        sorted.put("appid", KG_APPID);
        sorted.put("clienttime", String.valueOf(timestamp));
        sorted.put("clientver", KG_CLIENTVER);
        sorted.put("dfid", creds.optString("dfid", "-"));
        sorted.put("mid", creds.optString("KUGOU_API_MID", kgMid));
        sorted.put("plat", "0");
        sorted.put("token", token);
        sorted.put("userid", uid);
        sorted.put("uuid", "-");
        StringBuilder sb = new StringBuilder(KG_ANDROID_SIGN);
        for (Map.Entry<String, String> e : sorted.entrySet()) sb.append(e.getKey()).append('=').append(e.getValue());
        sb.append(bodyStr).append(KG_ANDROID_SIGN);
        sorted.put("signature", md5Hex(sb.toString()));

        StringBuilder url = new StringBuilder(KG_LISTEN).append("/v2/get_list?");
        boolean first = true;
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            if (!first) url.append('&');
            first = false;
            url.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
        }
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", KG_UA);
        headers.put("Content-Type", "application/json");
        headers.put("dfid", sorted.get("dfid"));
        headers.put("mid", sorted.get("mid"));
        headers.put("Cookie", "userid=" + uid + "; token=" + token + "; KUGOU_API_MID=" + sorted.get("mid") + "; dfid=" + sorted.get("dfid"));
        JSONObject resp = new JSONObject(httpPost(url.toString(), bodyStr, headers));
        JSONObject data = resp.optJSONObject("data");
        JSONArray lists = data != null ? data.optJSONArray("lists") : null;
        JSONArray out = new JSONArray();
        if (lists == null) return out;
        for (int i = 0; i < lists.length(); i++) {
            JSONObject row = lists.optJSONObject(i);
            if (row == null) continue;
            JSONObject track = parseKugouSingleTrack(row);
            if (track == null) continue;
            JSONObject item = new JSONObject();
            item.put("song", track);
            item.put("playCount", Math.max(0, row.optInt("listen_count", 0)));
            out.put(item);
        }
        return out;
    }

    JSONArray hotSearch(String platform, int limit) {
        int cap = Math.max(1, limit);
        LinkedHashSet<String> words = new LinkedHashSet<>();
        String p = platform == null ? "" : platform;
        try {
            if ("kugou".equals(p)) {
                try {
                    String clientTime = String.valueOf(System.currentTimeMillis() / 1000L);
                    TreeMap<String, String> sorted = new TreeMap<>();
                    sorted.put("dfid", "-");
                    sorted.put("mid", kgMid);
                    sorted.put("uuid", "-");
                    sorted.put("appid", KG_UPSTREAM_APPID);
                    sorted.put("clientver", KG_UPSTREAM_VER);
                    sorted.put("clienttime", clientTime);
                    sorted.put("navid", "1");
                    sorted.put("plat", "2");
                    StringBuilder sb = new StringBuilder(KG_UPSTREAM_SALT);
                    for (Map.Entry<String, String> e : sorted.entrySet()) sb.append(e.getKey()).append('=').append(e.getValue());
                    sb.append(KG_UPSTREAM_SALT);
                    sorted.put("signature", md5Hex(sb.toString()));
                    StringBuilder url = new StringBuilder("https://msearch.kugou.com/api/v3/search/hot_tab?");
                    boolean first = true;
                    for (Map.Entry<String, String> e : sorted.entrySet()) {
                        if (!first) url.append('&');
                        first = false;
                        url.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
                    }
                    Map<String, String> headers = new LinkedHashMap<>();
                    headers.put("User-Agent", KG_UA);
                    headers.put("clienttime", clientTime);
                    headers.put("dfid", "-");
                    headers.put("mid", kgMid);
                    JSONObject resp = new JSONObject(httpGet(url.toString(), headers));
                    JSONObject data = resp.optJSONObject("data");
                    JSONArray lists = data != null ? data.optJSONArray("list") : null;
                    JSONObject firstTab = lists != null && lists.length() > 0 ? lists.optJSONObject(0) : null;
                    JSONArray kws = firstTab != null ? firstTab.optJSONArray("keywords") : null;
                    if (kws != null) {
                        for (int i = 0; i < kws.length() && words.size() < cap; i++) {
                            JSONObject row = kws.optJSONObject(i);
                            if (row == null) continue;
                            String w = row.optString("keyword", "").trim();
                            if (!w.isEmpty()) words.add(w);
                        }
                    }
                } catch (Exception ignored) {}
                if (words.size() < cap) {
                    JSONObject fallback = new JSONObject(httpGet(
                        "https://mobilecdn.kugou.com/api/v3/search/hot?format=json&plat=0&count=" + Math.max(30, cap),
                        Collections.singletonMap("User-Agent", BROWSER_UA)));
                    JSONObject data = fallback.optJSONObject("data");
                    JSONArray info = data != null ? data.optJSONArray("info") : null;
                    if (info != null) {
                        for (int i = 0; i < info.length() && words.size() < cap; i++) {
                            JSONObject row = info.optJSONObject(i);
                            if (row == null) continue;
                            String w = row.optString("keyword", "").trim();
                            if (!w.isEmpty()) words.add(w);
                        }
                    }
                }
            } else if ("qishui".equals(p)) {
                Map<String, String> q = new LinkedHashMap<>();
                q.put("aid", "386088");
                q.put("app_name", "luna_pc");
                q.put("device_platform", "windows");
                q.put("version_code", "30030000");
                JSONObject resp = qishuiGet("/luna/suggest-words/default", q, null, "LunaPC/3.3.0(359450208)");
                collectQishuiKeywords(resp, words, cap, 0);
            } else if ("bodian".equals(p)) {
                JSONObject resp = bodianCall("/api/search/topic/word/list", Collections.emptyMap(), null, "GET", true, true);
                JSONObject data = resp.optJSONObject("data");
                JSONArray list = data != null ? data.optJSONArray("hotWord") : null;
                if (list != null) {
                    List<JSONObject> sortedRows = new ArrayList<>();
                    for (int i = 0; i < list.length(); i++) {
                        JSONObject row = list.optJSONObject(i);
                        if (row != null) sortedRows.add(row);
                    }
                    sortedRows.sort((a, b) -> Integer.compare(a.optInt("sort", 0), b.optInt("sort", 0)));
                    for (JSONObject row : sortedRows) {
                        if (words.size() >= cap) break;
                        String w = row.optString("key", "").trim();
                        if (!w.isEmpty()) words.add(w);
                    }
                }
            }
        } catch (Exception ignored) {}
        JSONArray out = new JSONArray();
        for (String w : words) out.put(w);
        return out;
    }

    private static boolean isValidHotKeyword(String text) {
        if (text == null) return false;
        String t = text.trim();
        if (t.isEmpty() || t.length() > 40) return false;
        return !t.matches("^(?:20\\d{12}[0-9A-Fa-f]{6,}|[0-9A-Fa-f]{20,}|\\d{12,})$");
    }

    private static void collectQishuiKeywords(Object val, LinkedHashSet<String> out, int cap, int depth) {
        if (val == null || depth >= 6 || out.size() >= cap) return;
        if (val instanceof String s) {
            String t = s.trim();
            if (isValidHotKeyword(t)) out.add(t);
            return;
        }
        if (val instanceof JSONArray arr) {
            for (int i = 0; i < arr.length() && out.size() < cap; i++) {
                collectQishuiKeywords(arr.opt(i), out, cap, depth + 1);
            }
            return;
        }
        if (val instanceof JSONObject obj) {
            for (String k : new String[]{"suggestion", "word", "query", "sug", "text", "keyword", "content", "display_text", "show_word", "title"}) {
                String t = obj.optString(k, "").trim();
                if (isValidHotKeyword(t)) {
                    out.add(t);
                    return;
                }
            }
            Iterator<String> it = obj.keys();
            while (it.hasNext() && out.size() < cap) {
                String key = it.next();
                if ("status_info".equals(key) || "log_pb".equals(key) || "extra".equals(key)
                        || "log_id".equals(key) || "impr_id".equals(key) || "trace_id".equals(key)
                        || "request_id".equals(key) || "req_id".equals(key) || "search_id".equals(key)
                        || "msg".equals(key) || "message".equals(key) || "status_msg".equals(key)
                        || "error".equals(key) || "code".equals(key) || "status_code".equals(key)) {
                    continue;
                }
                collectQishuiKeywords(obj.opt(key), out, cap, depth + 1);
            }
        }
    }

    JSONArray fetchRecents() throws Exception {
        String p = activePlatform();
        JSONArray out = new JSONArray();
        JSONObject rec = activeRecord();
        JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;
        if ("kugou".equals(p)) {
            String uid = creds != null ? creds.optString("userid", "") : "";
            String token = creds != null ? creds.optString("token", "") : "";
            if (uid.isEmpty() || token.isEmpty()) return out;
            String cursor = "";
            Set<String> seen = new HashSet<>();
            for (int page = 0; page < 5 && out.length() < 200; page++) {
                JSONObject body = new JSONObject();
                body.put("userid", Long.parseLong(uid));
                body.put("token", token);
                body.put("source_classify", "app");
                body.put("to_subdivide_sr", 1);
                if (!cursor.isEmpty()) body.put("bp", cursor);
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("userid", uid);
                pr.put("token", token);
                pr.put("uuid", "-");
                JSONObject json = kugouRequest(KG_GATEWAY, "/playhistory/v1/get_songs", pr, false, creds, body, null);
                JSONObject data = json.optJSONObject("data");
                JSONArray songs = data != null ? data.optJSONArray("songs") : null;
                if (songs == null) break;
                for (int i = 0; i < songs.length() && out.length() < 200; i++) {
                    JSONObject row = songs.optJSONObject(i);
                    JSONObject info = row != null ? row.optJSONObject("info") : null;
                    if (info == null) continue;
                    if (!info.has("mixsongid") && row.has("mxid")) info.put("mixsongid", row.opt("mxid"));
                    JSONObject track = parseKugouSingleTrack(info);
                    if (track == null) continue;
                    String hash = track.optString("kugouHash", "").toLowerCase(Locale.ROOT);
                    if (!hash.isEmpty() && !seen.add(hash)) continue;
                    long ot = row.optLong("ot", 0L);
                    long playedAt = ot > 10_000_000_000L ? ot : ot * 1000L;
                    out.put(new JSONObject().put("song", track).put("playedAt", playedAt));
                }
                if (data.optInt("has_more", 0) != 1) break;
                String next = data.optString("bp", "");
                if (next.isEmpty() || next.equals(cursor)) break;
                cursor = next;
            }
        } else if ("qishui".equals(p)) {
            String cookie = qishuiCookieFor("qishui");
            if (cookie == null || cookie.isEmpty()) return out;
            String cursor = "";
            Set<String> seen = new HashSet<>();
            for (int page = 0; page < 5 && out.length() < 200; page++) {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("aid", "386088");
                pr.put("app_name", "luna_pc");
                pr.put("device_platform", "windows");
                pr.put("version_name", "3.3.0");
                pr.put("version_code", "30030000");
                pr.put("cursor", cursor);
                pr.put("count", "50");
                pr.put("media_type", "track");
                pr.put("scene", "");
                JSONObject resp = qishuiGet("/luna/pc/me/recently-played-media", pr, cookie, "LunaPC/3.3.0(359450208)");
                JSONArray media = resp.optJSONArray("media");
                if (media == null) break;
                for (int i = 0; i < media.length() && out.length() < 200; i++) {
                    JSONObject row = media.optJSONObject(i);
                    if (row == null) continue;
                    JSONArray parsed = parseQishuiTracks(new JSONObject().put("tracks", new JSONArray().put(row)));
                    if (parsed.length() == 0) continue;
                    JSONObject track = parsed.getJSONObject(0);
                    String tid = track.optString("qishuiId", "");
                    if (!tid.isEmpty() && !seen.add(tid)) continue;
                    long rawT = row.optLong("play_start_timestamp", 0L);
                    long playedAt = rawT > 10_000_000_000L ? rawT : rawT * 1000L;
                    out.put(new JSONObject().put("song", track).put("playedAt", playedAt));
                }
                if (!resp.optBoolean("has_more", false)) break;
                String next = resp.optString("next_cursor", "");
                if (next.isEmpty() || next.equals(cursor)) break;
                cursor = next;
            }
        } else if ("bodian".equals(p)) {
            if (creds == null || creds.optString("token", "").isEmpty()) return out;
            for (int page = 1; page <= 2 && out.length() < 200; page++) {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("sourceType", "1");
                pr.put("pn", String.valueOf(page));
                pr.put("rn", "100");
                JSONObject resp = bodianCall("/api/playlist/history/page", pr, null, "GET", true, creds);
                JSONObject data = resp.optJSONObject("data");
                JSONArray tracks = parseBodianTracks(data != null ? data : resp);
                for (int i = 0; i < tracks.length() && out.length() < 200; i++) {
                    out.put(new JSONObject().put("song", tracks.getJSONObject(i)).put("playedAt", System.currentTimeMillis() - out.length() * 1000L));
                }
                if (tracks.length() < 100) break;
            }
        }
        return out;
    }

    void reportRecentPlay(JSONObject track) {
        if (track == null) return;
        String p = firstNonEmpty(track.optString("platform", ""), track.optString("source", ""));
        if (!DurationReporter.allowsHistory(appContext, p)) return;
        JSONObject rec = recordForPlatform(p);
        JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;
        try {
            if ("kugou".equals(p) && creds != null) {
                String uid = creds.optString("userid", ""), token = creds.optString("token", "");
                String mxidStr = firstNonEmpty(track.optString("kugouAlbumAudioId", ""), track.optString("kugouMixSongId", ""));
                long mxid = mxidStr.isEmpty() ? 0L : Long.parseLong(mxidStr);
                if (!uid.isEmpty() && !token.isEmpty() && mxid > 0) {
                    JSONObject body = new JSONObject()
                        .put("userid", Long.parseLong(uid))
                        .put("token", token)
                        .put("songs", new JSONArray().put(new JSONObject()
                            .put("mxid", mxid).put("op", 1)
                            .put("ot", System.currentTimeMillis() / 1000L).put("pc", 1)));
                    Map<String, String> pr = new LinkedHashMap<>();
                    pr.put("plat", "3");
                    pr.put("userid", uid);
                    pr.put("token", token);
                    pr.put("uuid", "-");
                    kugouRequest(KG_GATEWAY, "/playhistory/v1/upload_songs", pr, false, creds, body, null);
                }
            } else if ("qishui".equals(p)) {
                String tid = firstNonEmpty(track.optString("qishuiTrackId", ""), track.optString("qishuiId", ""));
                String cookie = qishuiCookieFor("qishui");
                if (!tid.isEmpty() && cookie != null && !cookie.isEmpty()) {
                    qishuiPcPost("/luna/pc/me/recently-played-media",
                        new JSONObject().put("media", new JSONArray().put(new JSONObject().put("id", tid).put("type", "track"))),
                        cookie);
                }
            } else if ("bodian".equals(p) && creds != null) {
                String mid = firstNonEmpty(track.optString("bodianId", ""), track.optString("musicId", ""));
                if (!mid.isEmpty()) {
                    long id = Long.parseLong(mid);
                    JSONObject body = new JSONObject().put("sourceType", 1)
                        .put("items", new JSONArray().put(new JSONObject().put("sourceId", id)));
                    bodianCall("/api/playlist/history/add", Collections.emptyMap(), body, "POST", true, creds);
                }
            }
        } catch (Exception ignored) {}
    }

    JSONObject fetchCloud() throws Exception {
        JSONObject out = new JSONObject();
        out.put("data", new JSONArray());
        out.put("usedSize", 0L);
        out.put("maxSize", 0L);
        if (!"kugou".equals(activePlatform())) return out;
        JSONObject rec = activeRecord();
        JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;
        if (creds == null) return out;
        String uid = creds.optString("userid", "");
        String token = creds.optString("token", "");
        if (uid.isEmpty() || token.isEmpty()) return out;

        JSONArray songs = new JSONArray();
        long usedSize = 0L, maxSize = 0L;
        for (int page = 1; page <= 20; page++) {
            JSONObject payload = new JSONObject();
            payload.put("page", page);
            payload.put("pagesize", 100);
            payload.put("getkmr", 1);
            JSONObject resp = kugouCloudRequest("/v1/get_list", payload, uid, token, creds);
            JSONObject data = resp.optJSONObject("data");
            if (data == null) break;
            usedSize = data.optLong("used_size", usedSize);
            maxSize = data.optLong("max_size", maxSize);
            JSONArray list = data.optJSONArray("list");
            if (list == null || list.length() == 0) break;
            for (int i = 0; i < list.length(); i++) {
                JSONObject row = list.optJSONObject(i);
                if (row == null) continue;
                String hash = firstNonEmpty(row.optString("hash"), row.optString("FileHash"));
                String name = firstNonEmpty(row.optString("name"), row.optString("songname"), row.optString("SongName"));
                if (hash.isEmpty() || name.isEmpty()) continue;
                String artist = firstNonEmpty(row.optString("author_name"), row.optString("singername"), "");
                String title = name;
                if (artist.isEmpty() && name.contains(" - ")) {
                    int idx = name.indexOf(" - ");
                    artist = name.substring(0, idx).trim();
                    title = name.substring(idx + 3).trim();
                }
                if (title.endsWith(".mp3") || title.endsWith(".flac") || title.endsWith(".m4a") || title.endsWith(".wav")) {
                    title = title.substring(0, title.lastIndexOf('.'));
                }
                JSONObject t = new JSONObject();
                t.put("id", stablePositiveId("kugou:cloud:" + hash));
                t.put("platform", "kugou");
                t.put("name", title);
                t.put("artists", artist.isEmpty() ? "云盘音乐" : artist);
                t.put("album", firstNonEmpty(row.optString("album_name"), "酷狗云盘"));
                t.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("pic"), row.optString("sizable_cover"))));
                long dur = row.optLong("timelength", row.optLong("duration", 0));
                t.put("duration", dur > 1000 ? dur : dur * 1000L);
                t.put("kugouHash", hash);
                t.put("kugouAlbumAudioId", firstNonEmpty(row.optString("album_audio_id"), "0"));
                t.put("kugouAlbumId", firstNonEmpty(row.optString("album_id"), "0"));
                t.put("kugouCloudAudioId", firstNonEmpty(row.optString("audio_id"), "0"));
                t.put("kugouCloudName", name);
                t.put("kugouCloudOwnerId", uid);
                songs.put(t);
            }
            if (list.length() < 100 || page * 100 >= data.optInt("list_count", 0)) break;
        }
        out.put("data", songs);
        out.put("usedSize", usedSize);
        out.put("maxSize", maxSize);
        return out;
    }

    private JSONObject kugouCloudRequest(String path, JSONObject payload, String uid, String token, JSONObject creds) throws Exception {
        String password = randomLower(6);
        byte[] bodyBytes = aesCBCEncrypt(payload.toString().getBytes(StandardCharsets.UTF_8), password);
        long uidNum = 0;
        try { uidNum = Long.parseLong(uid); } catch (Exception ignored) {}
        JSONObject envJson = new JSONObject();
        envJson.put("aes", password);
        envJson.put("uid", uidNum > 0 ? uidNum : uid);
        envJson.put("token", token);
        byte[] envelope = rsaEncryptPKCS1(envJson.toString().getBytes(StandardCharsets.UTF_8), KG_RSA_PUBLIC_KEY);
        if (bodyBytes == null || envelope == null) throw new IOException("酷狗云盘加密失败");

        String ts = String.valueOf(System.currentTimeMillis() / 1000L);
        String mid = creds.optString("KUGOU_API_MID", kgMid);
        String key = md5Hex(KG_APPID + KG_ANDROID_SIGN + KG_CLIENTVER + ts);
        String url = KG_CLOUD + path + "?clienttime=" + ts + "&mid=" + urlEncode(mid)
            + "&key=" + key + "&clientver=" + KG_CLIENTVER + "&appid=" + KG_APPID
            + "&p=" + bytesToHex(envelope).toUpperCase(Locale.ROOT);

        HttpURLConnection conn = (HttpURLConnection) new URL(url).openConnection();
        byte[] raw;
        try {
            conn.setRequestMethod("POST");
            conn.setConnectTimeout(15000);
            conn.setReadTimeout(20000);
            conn.setDoOutput(true);
            conn.setRequestProperty("User-Agent", KG_UA);
            conn.setRequestProperty("Content-Type", "application/octet-stream");
            try (OutputStream os = conn.getOutputStream()) { os.write(bodyBytes); }
            int code = conn.getResponseCode();
            try (InputStream is = (code >= 200 && code < 300) ? conn.getInputStream() : conn.getErrorStream()) {
                if (is == null) throw new IOException("HTTP " + code);
                ByteArrayOutputStream bos = new ByteArrayOutputStream();
                byte[] buf = new byte[8192];
                int n;
                while ((n = is.read(buf)) != -1) bos.write(buf, 0, n);
                raw = bos.toByteArray();
            }
        } finally {
            conn.disconnect();
        }
        byte[] dec = aesCBCDecrypt(raw, password);
        String text = dec != null ? new String(dec, StandardCharsets.UTF_8) : new String(raw, StandardCharsets.UTF_8);
        return new JSONObject(text);
    }

    private JSONObject parseKugouSingleTrack(JSONObject row) {
        String hash = firstNonEmpty(row.optString("FileHash"), row.optString("hash"), row.optString("Hash"));
        String title = firstNonEmpty(row.optString("SongName"), row.optString("songname"), row.optString("name"));
        if (hash.isEmpty() || title.isEmpty()) return null;
        try {
            JSONObject t = new JSONObject();
            t.put("id", stablePositiveId("kugou:song:" + hash));
            t.put("platform", "kugou");
            t.put("name", title);
            t.put("artists", firstNonEmpty(row.optString("SingerName"), row.optString("singername"), row.optString("author_name"), "未知歌手"));
            t.put("album", firstNonEmpty(row.optString("AlbumName"), row.optString("album_name"), ""));
            t.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("Image"), row.optString("pic"), row.optString("sizable_cover"))));
            long dur = row.optLong("Duration", row.optLong("timelength", 0));
            t.put("duration", dur > 1000 ? dur : dur * 1000L);
            t.put("kugouHash", hash);
            t.put("kugouMixSongId", firstNonEmpty(row.optString("MixSongID"), row.optString("mixsongid"), row.optString("mix_song_id")));
            t.put("kugouAlbumAudioId", firstNonEmpty(row.optString("MixSongID"), row.optString("album_audio_id"), "0"));
            t.put("kugouAlbumId", firstNonEmpty(row.optString("AlbumID"), row.optString("album_id"), "0"));
            return t;
        } catch (Exception e) {
            return null;
        }
    }

    /** 找到某个酷狗/汽水/波点账号自己的「我喜欢的音乐」，只使用该账号的凭证。 */
    private JSONObject likedPlaylistForRecord(JSONObject rec) throws Exception {
        String p = rec.optString("platform", "");
        JSONObject creds = rec.optJSONObject("credentials");
        if (creds == null) throw new IOException("账号登录已失效，请重新登录");
        if ("kugou".equals(p)) {
            String uidStr = creds.optString("userid", "");
            String tokenStr = creds.optString("token", "");
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("total_ver", "979");
            pr.put("type", "2");
            pr.put("page", "1");
            pr.put("pagesize", "200");
            pr.put("userid", uidStr);
            pr.put("token", tokenStr);
            JSONObject body = new JSONObject();
            body.put("total_ver", 979);
            body.put("type", 2);
            body.put("page", 1);
            body.put("pagesize", 200);
            try { body.put("userid", Long.parseLong(uidStr)); } catch (Exception e) { body.put("userid", 0); }
            body.put("token", tokenStr);
            JSONObject resp = kugouRequest(KG_GATEWAY, "/v7/get_all_list", pr, false, creds, body, "cloudlist.service.kugou.com");
            int errorCode = resp.optInt("error_code", 0);
            if (errorCode == 20017 || errorCode == 20018) throw new IOException("酷狗登录已失效，请重新登录");
            JSONArray lists = parseKugouPlaylists(resp, uidStr);
            for (int i = 0; i < lists.length(); i++) {
                JSONObject pl = lists.optJSONObject(i);
                if (pl == null) continue;
                String name = pl.optString("name", "");
                if ("我喜欢".equals(name) || "我喜欢的音乐".equals(name)) return pl;
            }
            throw new IOException("未找到酷狗喜欢歌单");
        }
        if ("bodian".equals(p)) {
            String uid = creds.optString("userid", "");
            Map<String, String> userPr = new LinkedHashMap<>();
            userPr.put("userId", uid);
            userPr.put("fromUid", uid);
            JSONObject fondResp = bodianCall("/api/service/playlist/fond", userPr, null, "GET", false, creds);
            JSONObject fondData = fondResp.optJSONObject("data");
            String fid = fondData == null ? "" : firstNonEmpty(fondData.optString("id"), fondData.optString("playlistId"));
            if (fid.isEmpty()) throw new IOException("未找到波点喜欢歌单");
            return new JSONObject().put("id", fid).put("name", "我喜欢的音乐").put("sourceType", 5);
        }
        if ("qishui".equals(p)) {
            String cookie = creds.optString("cookie", "");
            String cursor = "";
            Set<String> cursors = new HashSet<>();
            for (int page = 0; page < 30; page++) {
                Map<String, String> qpr = new LinkedHashMap<>();
                qpr.put("aid", "386088");
                qpr.put("iid", "27960026095955");
                qpr.put("version_code", "30020100");
                qpr.put("cursor", cursor);
                qpr.put("count", "50");
                JSONObject resp = qishuiAccountGet("/luna/pc/me/playlist", qpr, cookie);
                JSONObject data = resp.optJSONObject("data");
                JSONObject pageBody = resp.has("playlists") || resp.has("has_more") || data == null ? resp : data;
                JSONArray lists = parseQishuiPlaylists(pageBody);
                for (int i = 0; i < lists.length(); i++) {
                    JSONObject pl = lists.optJSONObject(i);
                    if (pl == null) continue;
                    String name = pl.optString("name", "");
                    if ("我喜欢的音乐".equals(name) || pl.optBoolean("isLiked", false)) return pl;
                }
                boolean hasMore = pageBody.optBoolean("has_more", pageBody.optInt("has_more", 0) == 1);
                if (!hasMore) break;
                cursor = pageBody.optString("next_cursor", "");
                if (cursor.isEmpty() || !cursors.add(cursor) || cursors.size() >= 200) throw new IOException("汽水音乐自建歌单游标异常");
            }
            throw new IOException("未找到汽水喜欢歌单");
        }
        throw new IOException("该平台暂不支持收藏聚合");
    }

    /** 所有已保存酷狗/汽水/波点账号的喜欢歌曲；逐账号独立读取，不改变当前账号。 */
    JSONArray allAccountLiked() throws Exception {
        JSONArray records = new JSONArray();
        synchronized (this) {
            for (int i = 0; i < savedAccounts.length(); i++) {
                JSONObject rec = savedAccounts.optJSONObject(i);
                if (rec != null) records.put(new JSONObject(rec.toString()));
            }
        }
        JSONArray out = new JSONArray();
        for (int i = 0; i < records.length(); i++) {
            JSONObject rec = records.optJSONObject(i);
            if (rec == null) continue;
            String p = rec.optString("platform", "");
            if (!"kugou".equals(p) && !"qishui".equals(p) && !"bodian".equals(p)) continue;
            String id = rec.optString("id", "");
            JSONObject item = new JSONObject()
                .put("platform", p)
                .put("accountId", id)
                .put("nickname", rec.optString("nickname", ""))
                .put("avatarUrl", rec.optString("avatarUrl", ""));
            try {
                JSONObject creds = rec.optJSONObject("credentials");
                if (creds == null || creds.length() == 0 || AccountSessionHealth.isExpired(appContext, p, id))
                    throw new IOException("账号登录已失效，请重新登录");
                JSONObject meta = likedPlaylistForRecord(rec);
                String pid = meta.optString("id", "");
                if (pid.isEmpty()) throw new IOException("未找到喜欢歌单");
                JSONObject detail = fetchPlaylistDetailForRecord(pid, false, meta.optString("listId", ""), "",
                    meta.optInt("sourceType", 0), p, rec);
                JSONArray tracks = detail.optJSONArray("tracks");
                item.put("playlistId", pid);
                item.put("playlistName", meta.optString("name", "我喜欢的音乐"));
                item.put("tracks", tracks == null ? new JSONArray() : tracks);
            } catch (Exception error) {
                String message = error.getMessage();
                item.put("error", message == null || message.isEmpty() ? "收藏同步失败" : message);
            }
            out.put(item);
        }
        return out;
    }

    JSONObject fetchLibrary() throws Exception {
        String p = activePlatform();
        JSONObject out = new JSONObject();
        out.put("likedPlaylist", JSONObject.NULL);
        out.put("likedIds", new JSONArray());
        out.put("created", new JSONArray());
        out.put("collected", new JSONArray());
        JSONObject rec = activeRecord();
        if (rec == null) return out;
        JSONObject creds = rec.optJSONObject("credentials");

        if ("spotify".equals(p)) {
            return spotifyApi.fetchLibrary(creds);
        }
        if ("applemusic".equals(p)) {
            return appleMusicApi.fetchLibrary(credsMap(creds));
        }
        if ("kugou".equals(p)) {
            String uidStr = creds != null ? creds.optString("userid", "") : "";
            String tokenStr = creds != null ? creds.optString("token", "") : "";
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("total_ver", "979");
            pr.put("type", "2");
            pr.put("page", "1");
            pr.put("pagesize", "200");
            pr.put("userid", uidStr);
            pr.put("token", tokenStr);
            JSONObject body = new JSONObject();
            body.put("total_ver", 979);
            body.put("type", 2);
            body.put("page", 1);
            body.put("pagesize", 200);
            try { body.put("userid", Long.parseLong(uidStr)); } catch (Exception e) { body.put("userid", 0); }
            body.put("token", tokenStr);
            JSONObject resp = kugouRequest(KG_GATEWAY, "/v7/get_all_list", pr, false, creds, body, "cloudlist.service.kugou.com");
            JSONArray lists = parseKugouPlaylists(resp, uidStr);
            JSONArray albums = new JSONArray();
            Set<String> albumIds = new HashSet<>();
            JSONArray rows = findFirstArray(resp, "info", "lists", "special_list");
            for (int i = 0; rows != null && i < rows.length(); i++) {
                JSONObject row = rows.optJSONObject(i);
                if (row == null) continue;
                String id = kugouSavedAlbumId(row);
                if (id.isEmpty() || !albumIds.add(id)) continue;
                albums.put(new JSONObject().put("id", id).put("platform", "kugou")
                    .put("name", firstNonEmpty(row.optString("album_name"), row.optString("name"), row.optString("listname")))
                    .put("artist", new JSONObject().put("name", firstNonEmpty(row.optString("singername"), row.optString("author_name"), row.optString("singer_name"))))
                    .put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("pic"), row.optString("list_pic"), row.optString("cover"), row.optString("imgurl")))));
            }
            out.put("albums", albums);
            JSONArray created = new JSONArray();
            JSONArray collected = new JSONArray();
            for (int i = 0; i < lists.length(); i++) {
                JSONObject pl = lists.optJSONObject(i);
                if (pl == null) continue;
                String name = pl.optString("name");
                if (("我喜欢".equals(name) || "我喜欢的音乐".equals(name)) && out.isNull("likedPlaylist")) {
                    pl.put("name", "我喜欢的音乐");
                    pl.put("owned", true);
                    out.put("likedPlaylist", pl);
                } else if (pl.optBoolean("owned", true)) {
                    created.put(pl);
                } else {
                    collected.put(pl);
                }
            }
            out.put("created", created);
            out.put("collected", collected);
        } else if ("bodian".equals(p)) {
            String uid = creds != null ? creds.optString("userid", "") : "";
            Map<String, String> userPr = new LinkedHashMap<>();
            userPr.put("userId", uid);
            userPr.put("fromUid", uid);
            JSONArray created = new JSONArray();
            JSONArray collected = new JSONArray();
            java.util.Set<String> ownIds = new java.util.HashSet<>();
            try {
                JSONObject fondResp = bodianCall("/api/service/playlist/fond", userPr, null, "GET", false, false);
                JSONObject fondData = fondResp.optJSONObject("data");
                if (fondData != null) {
                    String fid = firstNonEmpty(fondData.optString("id"), fondData.optString("playlistId"));
                    if (!fid.isEmpty()) {
                        JSONObject likedPl = new JSONObject();
                        likedPl.put("id", fid);
                        likedPl.put("platform", "bodian");
                        likedPl.put("name", "我喜欢的音乐");
                        likedPl.put("coverUrl", upgradeCoverUrl(firstNonEmpty(fondData.optString("pic"), fondData.optString("img"))));
                        likedPl.put("trackCount", fondData.optInt("musicNum", fondData.optInt("total", 0)));
                        likedPl.put("owned", true);
                        likedPl.put("sourceType", 5);
                        out.put("likedPlaylist", likedPl);
                        ownIds.add(fid);
                    }
                }
            } catch (Exception ignored) {}
            try {
                JSONObject ownResp = bodianCall("/api/service/playlist/userCreate", userPr, null, "GET", false, false);
                JSONObject ownData = ownResp.optJSONObject("data");
                if (ownData == null || ownData.optJSONArray("playLists") == null) {
                    throw new IOException("波点自建歌单数据格式异常");
                }
                JSONArray lists = parseBodianPlaylists(ownData);
                out.put("createdLoaded", true);
                for (int i = 0; i < lists.length(); i++) {
                    JSONObject pl = lists.optJSONObject(i);
                    if (pl == null) continue;
                    String pid = pl.optString("id");
                    if (ownIds.contains(pid)) continue;
                    if ("我喜欢".equals(pl.optString("name")) && out.isNull("likedPlaylist")) {
                        pl.put("name", "我喜欢的音乐");
                        out.put("likedPlaylist", pl);
                        ownIds.add(pid);
                    } else {
                        pl.put("owned", true);
                        pl.put("sourceType", 5);
                        created.put(pl);
                        ownIds.add(pid);
                    }
                }
            } catch (Exception ignored) {}
            try {
                Map<String, String> colPr = new LinkedHashMap<>(userPr);
                colPr.put("pn", "1");
                colPr.put("rn", "100");
                JSONObject colResp = bodianCall("/api/service/collect/4/list", colPr, null, "GET", true, false);
                JSONObject colData = colResp.optJSONObject("data");
                JSONArray rawRows = colData != null ? colData.optJSONArray("playLists") : null;
                if (rawRows != null) {
                    for (int i = 0; i < rawRows.length(); i++) {
                        JSONObject row = rawRows.optJSONObject(i);
                        if (row == null || row.optInt("sourceType", 0) == 6) continue;
                        String pid = firstNonEmpty(row.optString("id"), row.optString("playlistId"));
                        String name = firstNonEmpty(row.optString("name"), row.optString("title"));
                        if (pid.isEmpty() || name.isEmpty() || ownIds.contains(pid)) continue;
                        JSONObject pl = new JSONObject();
                        pl.put("id", pid);
                        pl.put("platform", "bodian");
                        pl.put("name", name);
                        pl.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("pic700"), row.optString("pic500"), row.optString("pic300"), row.optString("pic"), row.optString("img"), row.optString("cover"))));
                        pl.put("trackCount", row.optInt("musicNum", row.optInt("musicCount", row.optInt("total", 0))));
                        pl.put("owned", false);
                        pl.put("sourceType", row.optInt("sourceType", 4));
                        collected.put(pl);
                        ownIds.add(pid);
                    }
                }
            } catch (Exception ignored) {}
            out.put("created", created);
            out.put("collected", collected);
        } else if ("qishui".equals(p)) {
            String cookie = creds == null ? "" : creds.optString("cookie");
            JSONArray created = new JSONArray();
            JSONArray collected = new JSONArray();
            java.util.Set<String> seenIds = new java.util.HashSet<>();
            try {
                String cursor = "";
                Set<String> cursors = new HashSet<>();
                for (;;) {
                    Map<String, String> qpr = new LinkedHashMap<>();
                    qpr.put("aid", "386088");
                    qpr.put("iid", "27960026095955");
                    qpr.put("version_code", "30020100");
                    qpr.put("cursor", cursor);
                    qpr.put("count", "50");
                    JSONObject resp = qishuiAccountGet("/luna/pc/me/playlist", qpr, cookie);
                    JSONObject data = resp.optJSONObject("data");
                    JSONObject pageBody = resp.has("playlists") || resp.has("has_more") || data == null ? resp : data;
                    if (activeRecord() != rec || pageBody.optJSONArray("playlists") == null) {
                        throw new IOException("汽水音乐自建歌单响应不完整");
                    }
                    JSONArray lists = parseQishuiPlaylists(pageBody);
                    for (int i = 0; i < lists.length(); i++) {
                        JSONObject pl = lists.optJSONObject(i);
                        if (pl == null) continue;
                        String pid = pl.optString("id");
                        if (!seenIds.add(pid)) continue;
                        String plName = pl.optString("name");
                        // 「在抖音收藏的音乐」是汽水从抖音同步过来的收藏歌单，不是用户自建，
                        // 归到收藏歌单里（它也在 /luna/pc/me/playlist 里，只能靠名字与来源判断）。
                        boolean douyinCollected = plName.contains("抖音") && (plName.contains("收藏") || plName.contains("喜欢"));
                        pl.put("owned", !douyinCollected);
                        if (("我喜欢的音乐".equals(plName) || pl.optBoolean("isLiked", false)) && out.isNull("likedPlaylist")) {
                            pl.put("name", "我喜欢的音乐");
                            out.put("likedPlaylist", pl);
                        } else if (douyinCollected) {
                            collected.put(pl);
                        } else {
                            created.put(pl);
                        }
                    }
                    boolean hasMore = pageBody.optBoolean("has_more", pageBody.optInt("has_more", 0) == 1);
                    if (!hasMore) {
                        out.put("createdLoaded", true);
                        break;
                    }
                    cursor = pageBody.optString("next_cursor", "");
                    if (cursor.isEmpty() || !cursors.add(cursor) || cursors.size() >= 200) {
                        throw new IOException("汽水音乐自建歌单游标异常");
                    }
                }
            } catch (Exception ignored) {}
            try {
                Map<String, String> cpr = new LinkedHashMap<>();
                cpr.put("aid", "386088");
                cpr.put("app_name", "luna_pc");
                cpr.put("device_platform", "windows");
                cpr.put("version_code", "30030000");
                cpr.put("cursor", "");
                cpr.put("count", "100");
                cpr.put("item_types", "playlist");
                JSONObject cresp = qishuiGet("/luna/me/collection/mixed", cpr, cookie);
                JSONArray mixed = cresp.optJSONArray("mixed_collections");
                if (mixed != null) {
                    for (int i = 0; i < mixed.length(); i++) {
                        JSONObject row = mixed.optJSONObject(i);
                        JSONObject item = row != null ? row.optJSONObject("playlist") : null;
                        if (item == null) continue;
                        String pid = item.optString("id", "");
                        String name = item.optString("title", item.optString("name", ""));
                        if (pid.isEmpty() || name.isEmpty() || !seenIds.add(pid)) continue;
                        JSONObject pl = new JSONObject();
                        pl.put("id", pid);
                        pl.put("platform", "qishui");
                        pl.put("name", name);
                        pl.put("coverUrl", qishuiCoverUrl(item));
                        pl.put("trackCount", item.optInt("count_tracks", item.optInt("track_count", 0)));
                        pl.put("owned", false);
                        collected.put(pl);
                    }
                }
            } catch (Exception ignored) {}
            out.put("created", created);
            out.put("collected", collected);
        }
        applyLocalCoversToLibrary(p, out);
        return out;
    }

    /**
     * 其他已登录账号（非当前激活账号）创建的歌单：每个账号只用自己的 credentials 请求，不读也不写全局会话。
     * QQ 音乐不参与：其歌单接口需要 QQ 客户端签名，iOS 侧同样跳过。
     */
    synchronized JSONArray otherAccountPlaylists() {
        return otherAccountPlaylists(null);
    }

    /** 账号作用域键：iOS 侧同一格式 platform:accountId；Android 记录 id 带 kg:/qs:/bd: 前缀，这里统一剥掉。 */
    private static String scopeKey(String platform, String recordId) {
        String id = recordId == null ? "" : recordId.trim();
        String shortPrefix = "kugou".equals(platform) ? "kg" : "qishui".equals(platform) ? "qs" : "bodian".equals(platform) ? "bd" : platform;
        if (!shortPrefix.isEmpty() && id.startsWith(shortPrefix + ":")) id = id.substring(shortPrefix.length() + 1);
        if (!platform.isEmpty() && id.startsWith(platform + ":")) id = id.substring(platform.length() + 1);
        return platform + ":" + id;
    }

    /** 可参与「展示其他已登录账号的歌单」的账号清单（不含当前激活账号；QQ 不在其中）。 */
    synchronized JSONArray otherAccountScopes() {
        JSONArray out = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject rec = savedAccounts.optJSONObject(i);
            if (rec == null) continue;
            String id = rec.optString("id", "");
            String platform = rec.optString("platform", "");
            JSONObject creds = rec.optJSONObject("credentials");
            if (id.isEmpty() || id.equals(activeId) || creds == null || creds.length() == 0) continue;
            if (!"kugou".equals(platform) && !"qishui".equals(platform) && !"bodian".equals(platform)) continue;
            try {
                out.put(new JSONObject().put("platform", platform).put("accountId", id)
                    .put("scope", scopeKey(platform, id))
                    .put("nickname", rec.optString("nickname", "")));
            } catch (Exception ignored) {}
        }
        return out;
    }

    /** @param exclude 形如 kugou:861011571 的账号作用域，命中的账号直接不发请求。 */
    synchronized JSONArray otherAccountPlaylists(JSONArray exclude) {
        java.util.Set<String> skip = new java.util.HashSet<>();
        if (exclude != null) for (int i = 0; i < exclude.length(); i++) skip.add(exclude.optString(i, ""));
        JSONArray out = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject rec = savedAccounts.optJSONObject(i);
            if (rec == null) continue;
            String id = rec.optString("id", "");
            String platform = rec.optString("platform", "");
            JSONObject creds = rec.optJSONObject("credentials");
            if (id.isEmpty() || id.equals(activeId) || creds == null || creds.length() == 0) continue;
            if (skip.contains(scopeKey(platform, id))) continue;
            try {
                JSONArray lists;
                if ("kugou".equals(platform)) lists = kugouCreatedPlaylists(creds);
                else if ("qishui".equals(platform)) lists = qishuiCreatedPlaylists(creds);
                else if ("bodian".equals(platform)) lists = bodianCreatedPlaylists(creds);
                else continue;
                for (int j = 0; j < lists.length(); j++) {
                    JSONObject pl = lists.optJSONObject(j);
                    if (pl == null) continue;
                    String pid = pl.optString("id", "");
                    if (pid.isEmpty()) continue;
                    out.put(new JSONObject()
                        .put("platform", platform)
                        .put("accountId", id)
                        .put("name", pl.optString("name", ""))
                        .put("trackCount", pl.optInt("trackCount", 0))
                        .put("coverUrl", pl.optString("coverUrl", ""))
                        .put("playlistId", pid));
                }
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray kugouCreatedPlaylists(JSONObject creds) throws Exception {
        String uidStr = creds.optString("userid", "");
        String tokenStr = creds.optString("token", "");
        Map<String, String> pr = new LinkedHashMap<>();
        pr.put("total_ver", "979");
        pr.put("type", "2");
        pr.put("page", "1");
        pr.put("pagesize", "200");
        pr.put("userid", uidStr);
        pr.put("token", tokenStr);
        JSONObject body = new JSONObject();
        body.put("total_ver", 979);
        body.put("type", 2);
        body.put("page", 1);
        body.put("pagesize", 200);
        try { body.put("userid", Long.parseLong(uidStr)); } catch (Exception e) { body.put("userid", 0); }
        body.put("token", tokenStr);
        JSONObject resp = kugouRequest(KG_GATEWAY, "/v7/get_all_list", pr, false, creds, body, "cloudlist.service.kugou.com");
        JSONArray lists = parseKugouPlaylists(resp, uidStr);
        JSONArray created = new JSONArray();
        for (int i = 0; i < lists.length(); i++) {
            JSONObject pl = lists.optJSONObject(i);
            if (pl == null) continue;
            String name = pl.optString("name", "");
            if ("我喜欢".equals(name) || "我喜欢的音乐".equals(name)) continue;
            if (!pl.optBoolean("owned", true)) continue;
            created.put(pl);
        }
        return created;
    }

    private JSONArray qishuiCreatedPlaylists(JSONObject creds) throws Exception {
        String cookie = creds.optString("cookie", "");
        JSONArray created = new JSONArray();
        Set<String> seenIds = new HashSet<>();
        String cursor = "";
        Set<String> cursors = new HashSet<>();
        for (;;) {
            Map<String, String> qpr = new LinkedHashMap<>();
            qpr.put("aid", "386088");
            qpr.put("iid", "27960026095955");
            qpr.put("version_code", "30020100");
            qpr.put("cursor", cursor);
            qpr.put("count", "50");
            JSONObject resp = qishuiAccountGet("/luna/pc/me/playlist", qpr, cookie);
            JSONObject data = resp.optJSONObject("data");
            JSONObject pageBody = resp.has("playlists") || resp.has("has_more") || data == null ? resp : data;
            JSONArray lists = pageBody.optJSONArray("playlists");
            if (lists == null) throw new IOException("汽水音乐自建歌单响应不完整");
            JSONArray parsed = parseQishuiPlaylists(pageBody);
            for (int i = 0; i < parsed.length(); i++) {
                JSONObject pl = parsed.optJSONObject(i);
                if (pl == null) continue;
                String pid = pl.optString("id", "");
                if (pid.isEmpty() || !seenIds.add(pid)) continue;
                if ("我喜欢的音乐".equals(pl.optString("name", "")) || pl.optBoolean("isLiked", false)) continue;
                pl.put("owned", true);
                created.put(pl);
            }
            boolean hasMore = pageBody.optBoolean("has_more", pageBody.optInt("has_more", 0) == 1);
            if (!hasMore) break;
            cursor = pageBody.optString("next_cursor", "");
            if (cursor.isEmpty() || !cursors.add(cursor) || cursors.size() >= 200) throw new IOException("汽水音乐自建歌单游标异常");
        }
        return created;
    }

    private JSONArray bodianCreatedPlaylists(JSONObject creds) throws Exception {
        String uid = creds.optString("userid", "");
        Map<String, String> userPr = new LinkedHashMap<>();
        userPr.put("userId", uid);
        userPr.put("fromUid", uid);
        JSONArray created = new JSONArray();
        Set<String> ownIds = new HashSet<>();
        JSONObject fondResp = bodianCall("/api/service/playlist/fond", userPr, null, "GET", false, creds);
        JSONObject fondData = fondResp.optJSONObject("data");
        if (fondData != null) {
            String fid = firstNonEmpty(fondData.optString("id"), fondData.optString("playlistId"));
            if (!fid.isEmpty()) ownIds.add(fid);
        }
        JSONObject ownResp = bodianCall("/api/service/playlist/userCreate", userPr, null, "GET", false, creds);
        JSONObject ownData = ownResp.optJSONObject("data");
        if (ownData == null || ownData.optJSONArray("playLists") == null) throw new IOException("波点自建歌单数据格式异常");
        JSONArray lists = parseBodianPlaylists(ownData);
        for (int i = 0; i < lists.length(); i++) {
            JSONObject pl = lists.optJSONObject(i);
            if (pl == null) continue;
            String pid = pl.optString("id", "");
            if (pid.isEmpty() || ownIds.contains(pid)) continue;
            if ("我喜欢".equals(pl.optString("name", ""))) continue;
            pl.put("owned", true);
            created.put(pl);
        }
        return created;
    }

    private String localCoverFileName(String platform, String uid, String playlistId) {
        String safe = (platform + "_" + (uid == null ? "" : uid) + "_" + (playlistId == null ? "" : playlistId))
            .replaceAll("[^a-zA-Z0-9._-]", "_");
        return safe + ".jpg";
    }

    String updatePlaylistCover(String playlistId, String jpegBase64) throws Exception {
        JSONObject rec = activeRecord();
        if (rec == null) throw new IOException("请先登录");
        if (playlistId == null || playlistId.trim().isEmpty() || jpegBase64 == null || jpegBase64.isEmpty()) {
            throw new IOException("封面数据无效");
        }
        byte[] bytes = android.util.Base64.decode(jpegBase64, android.util.Base64.DEFAULT);
        if (bytes.length < 100 || bytes.length > 2 * 1024 * 1024) throw new IOException("图片尺寸无效");
        java.io.File dir = new java.io.File(appContext.getFilesDir(), "extra_covers");
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("封面缓存目录创建失败");
        String p = rec.optString("platform", "");
        String uid = firstNonEmpty(rec.optString("userId"), rec.optString("uid"), rec.optString("id"));
        java.io.File target = new java.io.File(dir, localCoverFileName(p, uid, playlistId.trim()));
        try (java.io.FileOutputStream out = new java.io.FileOutputStream(target)) {
            out.write(bytes);
            out.getFD().sync();
        }
        return "data:image/jpeg;base64," + android.util.Base64.encodeToString(bytes, android.util.Base64.NO_WRAP);
    }

    private String loadLocalPlaylistCover(String platform, String uid, String playlistId) {
        if (playlistId == null || playlistId.trim().isEmpty()) return "";
        java.io.File target = new java.io.File(new java.io.File(appContext.getFilesDir(), "extra_covers"), localCoverFileName(platform, uid, playlistId.trim()));
        if (!target.isFile() || target.length() < 100 || target.length() > 2 * 1024 * 1024) return "";
        try (java.io.FileInputStream in = new java.io.FileInputStream(target)) {
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) != -1) bos.write(buf, 0, n);
            return "data:image/jpeg;base64," + android.util.Base64.encodeToString(bos.toByteArray(), android.util.Base64.NO_WRAP);
        } catch (Exception ignored) {
            return "";
        }
    }

    private void applyLocalCoversToLibrary(String platform, JSONObject lib) {
        JSONObject rec = activeRecord();
        if (rec == null || lib == null) return;
        String uid = firstNonEmpty(rec.optString("userId"), rec.optString("uid"), rec.optString("id"));
        JSONObject liked = lib.optJSONObject("likedPlaylist");
        if (liked != null) {
            String local = loadLocalPlaylistCover(platform, uid, liked.optString("id", ""));
            if (!local.isEmpty()) {
                try { liked.put("coverUrl", local); liked.put("coverImgUrl", local); } catch (Exception ignored) {}
            }
        }
        JSONArray created = lib.optJSONArray("created");
        if (created != null) {
            for (int i = 0; i < created.length(); i++) {
                JSONObject pl = created.optJSONObject(i);
                if (pl == null) continue;
                String local = loadLocalPlaylistCover(platform, uid, pl.optString("id", ""));
                if (!local.isEmpty()) {
                    try { pl.put("coverUrl", local); pl.put("coverImgUrl", local); } catch (Exception ignored) {}
                }
            }
        }
    }

    synchronized List<PlaybackSources.Account> savedPlaybackAccounts() throws JSONException {
        List<PlaybackSources.Account> result = new ArrayList<>();
        for (int i=0;i<savedAccounts.length();i++) {
            JSONObject row=savedAccounts.getJSONObject(i), auth=row.optJSONObject("credentials");
            String platform=row.optString("platform");
            if ("spotify".equals(platform) || "applemusic".equals(platform)) continue;
            if (auth != null && (platform.equals("qishui") ? !Compat.isBlank(auth.optString("cookie")) : !Compat.isBlank(auth.optString("token"))))
                result.add(new PlaybackSources.Account(platform,row.getString("id"),
                    PlaybackSources.memberBadge(row.optString("vipBadge")),new JSONObject(auth.toString())));
        }
        return result;
    }

    JSONObject kugouChorus(JSONArray hashes) throws Exception {
        JSONArray rows = new JSONArray();
        for (int i = 0; i < hashes.length() && rows.length() < 2; i++) {
            String hash = hashes.optString(i, "");
            if (hash.matches("[a-fA-F0-9]{32}")) {
                rows.put(new JSONObject().put("hash", hash.toUpperCase(Locale.ROOT)));
            }
        }
        if (rows.length() == 0) return new JSONObject();
        String url = "https://expendablekmrcdn.kugou.com/v1/audio_climax/audio?data=" + urlEncode(rows.toString());
        return new JSONObject(httpGet(url, Collections.singletonMap("User-Agent", BROWSER_UA)));
    }

    JSONObject search(String query, int type, int limit, String platformOverride) throws Exception {
        return search(query, type, limit, null, platformOverride);
    }

    JSONObject search(String query, int type, int limit, PlaybackSources.Account account) throws Exception {
        return search(query, type, limit, account, "");
    }

    private JSONObject search(String query, int type, int limit, PlaybackSources.Account account, String platformOverride) throws Exception {
        String p = account != null ? account.platform()
            : (platformOverride != null && !platformOverride.isEmpty() ? platformOverride : activePlatform());
        JSONObject out = new JSONObject();
        out.put("songs", new JSONArray());
        out.put("playlists", new JSONArray());
        out.put("albums", new JSONArray());
        out.put("artists", new JSONArray());
        if (query == null || query.trim().isEmpty()) return out;

        if ("spotify".equals(p)) {
            JSONObject creds = account != null ? account.credentials() : credentialsForPlatform("spotify");
            return spotifyApi.search(query, type, limit, creds);
        }
        if ("applemusic".equals(p)) {
            JSONObject creds = account != null ? account.credentials() : credentialsForPlatform("applemusic");
            JSONObject bundle = appleMusicApi.search(query, limit, 0, credsMap(creds));
            JSONObject result = new JSONObject();
            if (type == 10) result.put("albums", bundle.optJSONArray("albums"));
            else if (type == 100) result.put("artists", bundle.optJSONArray("artists"));
            else if (type == 1000) result.put("playlists", bundle.optJSONArray("playlists"));
            else result.put("songs", bundle.optJSONArray("songs"));
            return new JSONObject().put("result", result);
        }
        if ("kugou".equals(p)) {
            String kw = query.trim();
            int ps = Math.max(10, limit);
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("keyword", kw);
            pr.put("page", "1");
            pr.put("pagesize", String.valueOf(ps));
            JSONObject creds = account != null ? account.credentials() : credentialsForPlatform("kugou");
            if (type == 1) {
                JSONArray songs = new JSONArray();
                try {
                    JSONObject resp = kugouRequest("https://complexsearch.kugou.com", "/v2/search/song", pr, true, creds);
                    songs = parseKugouTracks(resp);
                } catch (Exception ignored) {}
                if (songs.length() == 0) {
                    try {
                        String u = "https://songsearch.kugou.com/song_search_v2?keyword=" + urlEncode(kw) + "&page=1&pagesize=" + ps + "&platform=WebFilter";
                        songs = parseKugouTracks(new JSONObject(httpGet(u, Collections.singletonMap("User-Agent", BROWSER_UA))));
                    } catch (Exception ignored) {}
                }
                out.put("songs", songs);
            } else if (type == 1000) {
                JSONArray pls = new JSONArray();
                try {
                    JSONObject resp = kugouRequest("https://complexsearch.kugou.com", "/v1/search/special", pr, true, creds);
                    pls = parseKugouPlaylists(resp);
                } catch (Exception ignored) {}
                if (pls.length() == 0) {
                    try {
                        String u = "https://specialsearch.kugou.com/special_search?keyword=" + urlEncode(kw) + "&page=1&pagesize=" + ps + "&platform=WebFilter";
                        pls = parseKugouPlaylists(new JSONObject(httpGet(u, Collections.singletonMap("User-Agent", BROWSER_UA))));
                    } catch (Exception ignored) {}
                }
                out.put("playlists", pls);
            } else if (type == 10) {
                try {
                    JSONObject resp = kugouRequest("https://complexsearch.kugou.com", "/v1/search/album", pr, true, creds);
                    out.put("albums", parseKugouAlbums(resp));
                } catch (Exception ignored) {}
            } else if (type == 100) {
                JSONArray artists = new JSONArray();
                try {
                    pr.put("platform","AndroidFilter"); pr.put("iscorrection","1");
                    pr.put("albumhide","0"); pr.put("nocollect","0");
                    JSONObject resp = kugouUpstreamRequest("/v1/search/author", pr, null, creds);
                    artists = parseKugouArtists(resp);
                } catch (Exception ignored) {}
                if (artists.length() == 0) {
                    try {
                        Map<String, String> spr = new LinkedHashMap<>();
                        spr.put("keyword", kw);
                        spr.put("page", "1");
                        spr.put("pagesize", String.valueOf(ps));
                        JSONObject sresp = kugouRequest("https://complexsearch.kugou.com", "/v2/search/song", spr, true, creds);
                        JSONArray songs = parseKugouTracks(sresp);
                        Set<String> seenNames = new HashSet<>();
                        for (int i = 0; i < songs.length(); i++) {
                            JSONObject s = songs.optJSONObject(i);
                            if (s == null) continue;
                            String rawNames = s.optString("artists", "").trim();
                            for (String part : rawNames.split("[/、,&]")) {
                                String n = part.trim();
                                if (n.isEmpty() || "未知歌手".equals(n) || !seenNames.add(n.toLowerCase(Locale.ROOT))) continue;
                                JSONObject a = new JSONObject();
                                a.put("id", String.valueOf(stablePositiveId("kugou:artist:" + n)));
                                a.put("platform", "kugou");
                                a.put("name", n);
                                a.put("picUrl", s.optString("coverUrl", ""));
                                artists.put(a);
                                if (artists.length() >= ps) break;
                            }
                            if (artists.length() >= ps) break;
                        }
                    } catch (Exception ignored) {}
                }
                out.put("artists", artists);
            }
        } else if ("bodian".equals(p)) {
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("keyword", query.trim());
            pr.put("correct", "1");
            pr.put("pn", "0");
            pr.put("rn", String.valueOf(Math.max(10, limit)));
            if (type == 1) {
                JSONObject resp = account == null ? bodianCall("/api/search/music/list", pr, null, "GET", false, false)
                    : bodianCall("/api/search/music/list", pr, null, "GET", false, account.credentials());
                out.put("songs", parseBodianTracks(resp));
            } else if (type == 1000) {
                JSONObject resp = bodianCall("/api/search/playlist/list", pr, null, "GET", false, false);
                out.put("playlists", parseBodianPlaylists(resp));
            } else if (type == 10) {
                JSONObject resp = bodianCall("/api/search/album/list", pr, null, "GET", false, false);
                out.put("albums", parseBodianAlbums(resp));
            } else if (type == 100) {
                JSONObject resp = bodianCall("/api/search/artist/list", pr, null, "GET", false, false);
                out.put("artists", parseBodianArtists(resp));
            }
        } else if ("qishui".equals(p)) {
            try {
                String entityType = (type == 1000) ? "playlist" : (type == 10) ? "album" : (type == 100) ? "artist" : "track";
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("q", query.trim());
                pr.put("cursor", "");
                pr.put("count", String.valueOf(Math.max(10, Math.min(limit, 30))));
                JSONObject resp;
                try {
                    resp = qishuiSignedPcRequest("/luna/pc/search/" + entityType, pr, null);
                } catch (Exception signErr) {
                    if (account == null) throw signErr;
                    pr.put("aid", "386088");
                    resp = qishuiPlaybackGet("/luna/pc/search/" + entityType, pr, account.credentials().optString("cookie"));
                }
                JSONArray groups = resp.optJSONArray("result_groups");
                JSONArray flat = new JSONArray();
                if (groups != null) {
                    for (int g = 0; g < groups.length(); g++) {
                        JSONObject grp = groups.optJSONObject(g);
                        JSONArray arr = grp != null ? grp.optJSONArray("data") : null;
                        if (arr == null) continue;
                        for (int i = 0; i < arr.length(); i++) {
                            JSONObject item = arr.optJSONObject(i);
                            if (item != null) flat.put(item);
                        }
                    }
                }
                if (type == 1) {
                    out.put("songs", parseQishuiTracks(new JSONObject().put("tracks", flat)));
                } else if (type == 1000) {
                    out.put("playlists", parseQishuiSearchPlaylists(flat));
                } else if (type == 10) {
                    out.put("albums", parseQishuiSearchAlbums(flat));
                } else if (type == 100) {
                    out.put("artists", parseQishuiSearchArtists(flat));
                }
            } catch (Exception ignored) {}
        }
        return out;
    }

    // Public artist/album pages: never interpret provider IDs as NetEase IDs.
    JSONArray entityTracks(String platform, String kind, String id) throws Exception {
        boolean album = "album".equals(kind);
        if ("spotify".equals(platform)) {
            JSONObject creds = credentialsForPlatform("spotify");
            return album ? spotifyApi.fetchAlbumDetail(id, creds).optJSONArray("tracks")
                : spotifyApi.fetchArtistDetail(id, creds).optJSONArray("tracks");
        }
        if ("applemusic".equals(platform)) {
            Map<String, String> creds = credsMap(credentialsForPlatform("applemusic"));
            return album ? appleMusicApi.fetchAlbumDetail(id, creds).optJSONArray("tracks")
                : appleMusicApi.fetchArtistDetail(id, creds).optJSONArray("tracks");
        }
        if ((!album && !"artist".equals(kind)) || !id.matches("[0-9]{1,24}"))
            throw new IOException("歌手或专辑编号无效");
        if ("qishui".equals(platform)) {
            JSONObject page = qishuiGet("/luna/pc/" + (album ? "albums/" : "artists/") + id,
                Compat.mapOf("aid","386088"), "", "LunaPC/3.3.0(359450208)");
            if (album) return parseQishuiTracks(page);
            JSONArray combined = new JSONArray();
            Set<String> seen = new HashSet<>();
            JSONArray hot = page == null ? null : page.optJSONArray("hot_tracks");
            if (hot != null) {
                for (int i = 0; i < hot.length(); i++) {
                    JSONObject item = hot.optJSONObject(i);
                    String tid = item == null ? "" : item.optString("id", "").trim();
                    if (item != null && (tid.isEmpty() || seen.add(tid))) combined.put(item);
                }
            }
            String cursor = "";
            for (int p = 0; p < 3 && combined.length() < 50; p++) {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("aid", "386088"); pr.put("cursor", cursor); pr.put("count", "50");
                JSONObject tp = qishuiGet("/luna/pc/artists/" + id + "/tracks", pr, "", "LunaPC/3.3.0(359450208)");
                JSONArray raw = tp == null ? null : tp.optJSONArray("tracks");
                if (raw == null || raw.length() == 0) break;
                int added = 0;
                for (int i = 0; i < raw.length(); i++) {
                    JSONObject item = raw.optJSONObject(i);
                    String tid = item == null ? "" : item.optString("id", "").trim();
                    if (item != null && (tid.isEmpty() || seen.add(tid))) { combined.put(item); added++; }
                }
                String nextCursor = tp.optString("next_cursor", "").trim();
                if (added == 0 || nextCursor.isEmpty() || nextCursor.equals(cursor)) break;
                cursor = nextCursor;
            }
            return parseQishuiTracks(new JSONObject().put("tracks", combined));
        }
        if ("bodian".equals(platform)) {
            if (album) {
                JSONObject page = bodianCall("/api/service/" + kind + "/music/" + id,
                    Compat.mapOf("pn","0","rn","100"), null, "GET", false, false);
                return parseBodianTracks(page);
            }
            JSONArray out = new JSONArray();
            Set<String> seen = new HashSet<>();
            for (int pn = 0; pn < 3 && out.length() < 50; pn++) {
                JSONObject page = bodianCall("/api/service/artist/music/" + id,
                    Compat.mapOf("pn", String.valueOf(pn), "rn", "50"), null, "GET", false, false);
                JSONArray batch = parseBodianTracks(page);
                if (batch.length() == 0) break;
                int added = 0;
                for (int i = 0; i < batch.length(); i++) {
                    JSONObject item = batch.optJSONObject(i);
                    String tid = item == null ? "" : String.valueOf(item.optLong("id", 0L));
                    if (item != null && ("0".equals(tid) || seen.add(tid))) { out.put(item); added++; }
                }
                if (added == 0) break;
            }
            return out;
        }
        if (!"kugou".equals(platform)) throw new IOException("未知平台");
        if (!album) {
            JSONArray out = new JSONArray();
            Set<String> seen = new HashSet<>();
            for (int pg = 1; pg <= 3 && out.length() < 50; pg++) {
                Map<String,String> args = new LinkedHashMap<>();
                args.put("author_id",id); args.put("area_code","all"); args.put("sort","1");
                args.put("page",String.valueOf(pg)); args.put("pagesize","50"); args.put("replace_api_version","1");
                args.put("mvdata_need","1"); args.put("show_audio_honor","1");
                args.put("show_audio_tag","1"); args.put("replace_need","1");
                JSONObject response = kugouUpstreamRequest("/openapi/kmr/v2/audio_group/author",args,null,null);
                JSONArray rows = findFirstArray(response,"songs","songlist","list","info","audio","data");
                JSONArray batch = parseKugouTracks(new JSONObject().put("list",rows));
                if (batch.length() == 0) break;
                int added = 0;
                for (int i = 0; i < batch.length(); i++) {
                    JSONObject item = batch.optJSONObject(i);
                    String tid = item == null ? "" : String.valueOf(item.optLong("id", 0L));
                    if (item != null && ("0".equals(tid) || seen.add(tid))) { out.put(item); added++; }
                }
                if (added == 0) break;
            }
            return out;
        }
        JSONArray songs = new JSONArray();
        Set<String> seen = new HashSet<>();
        for (int page=1; page<=100; page++) {
            JSONObject body = new JSONObject().put("album_id",Long.parseLong(id)).put("is_buy","")
                .put("page",page).put("pagesize",30);
            JSONObject data = kugouUpstreamRequest("/v1/album_audio/lite",Collections.emptyMap(),body,null).getJSONObject("data");
            JSONArray rows = data.getJSONArray("songs");
            int before = songs.length();
            for (int i=0; i<rows.length(); i++) {
                JSONObject row = rows.optJSONObject(i);
                JSONObject base = row == null ? null : row.optJSONObject("base");
                if (base == null || !id.equals(base.optString("album_id")) || !seen.add(base.optString("album_audio_id"))) continue;
                row.put("audio_name",base.optString("audio_name")).put("author_name",base.optString("author_name"))
                    .put("album_id",id).put("album_audio_id",base.optString("album_audio_id"));
                songs.put(row);
            }
            if (rows.length()<30 || before==songs.length() || songs.length()>=data.optInt("total",Integer.MAX_VALUE)) break;
        }
        return parseKugouTracks(new JSONObject().put("list",songs));
    }

    JSONArray artistAlbums(String platform, String id, String name) throws Exception {
        if ("spotify".equals(platform)) {
            return spotifyApi.fetchArtistAlbums(id, 30, 0, credentialsForPlatform("spotify"));
        }
        if ("applemusic".equals(platform)) {
            return appleMusicApi.fetchArtistDetail(id, credsMap(credentialsForPlatform("applemusic"))).optJSONArray("albums");
        }
        if ("qishui".equals(platform)) {
            if (id == null || !id.matches("[0-9]{1,24}")) return new JSONArray();
            JSONArray out = new JSONArray();
            Set<String> seen = new HashSet<>();
            String cursor = "";
            for (int p = 0; p < 20; p++) {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("aid", "386088");
                pr.put("cursor", cursor);
                pr.put("count", "60");
                JSONObject page = qishuiGet("/luna/pc/artists/" + id + "/albums", pr, "", "LunaPC/3.3.0(359450208)");
                JSONArray raw = page == null ? null : page.optJSONArray("albums");
                if (raw == null || raw.length() == 0) break;
                int added = 0;
                for (int i = 0; i < raw.length(); i++) {
                    JSONObject al = raw.optJSONObject(i);
                    if (al == null) continue;
                    String aid = al.optString("id", "").trim();
                    String aname = al.optString("name", "").trim();
                    if (aid.isEmpty() || aname.isEmpty() || !seen.add(aid)) continue;
                    JSONObject a = new JSONObject();
                    a.put("id", aid);
                    a.put("platform", "qishui");
                    a.put("name", aname);
                    a.put("picUrl", qishuiCoverUrl(al));
                    long relSec = al.optLong("release_date", 0L);
                    if (relSec > 0L) {
                        a.put("publishTime", relSec < 1_000_000_000_000L ? relSec * 1000L : relSec);
                    }
                    JSONArray arts = al.optJSONArray("artists");
                    String artistName = (arts != null && arts.length() > 0 && arts.optJSONObject(0) != null)
                        ? arts.optJSONObject(0).optString("name", name != null ? name : "")
                        : (name != null ? name : "");
                    a.put("artist", new JSONObject().put("name", artistName));
                    out.put(a);
                    added++;
                }
                String nextCursor = page.optString("next_cursor", "").trim();
                boolean hasMore = page.optBoolean("has_more", !nextCursor.isEmpty());
                if (!hasMore || nextCursor.isEmpty() || nextCursor.equals(cursor) || added == 0) break;
                cursor = nextCursor;
            }
            return out;
        }
        if ("bodian".equals(platform)) {
            if (id == null || !id.matches("[0-9]{1,24}")) return new JSONArray();
            JSONArray out = new JSONArray();
            Set<String> seen = new HashSet<>();
            for (int pn = 0; pn < 20; pn++) {
                JSONObject page = bodianCall("/api/service/artist/album/" + id,
                    Compat.mapOf("pn", String.valueOf(pn), "rn", "60"), null, "GET", false, false);
                JSONArray batch = parseBodianAlbums(page);
                if (batch.length() == 0) break;
                int added = 0;
                for (int i = 0; i < batch.length(); i++) {
                    JSONObject item = batch.optJSONObject(i);
                    if (item == null) continue;
                    String aid = item.optString("id", "").trim();
                    if (!aid.isEmpty() && !seen.add(aid)) continue;
                    out.put(item);
                    added++;
                }
                if (added == 0 || batch.length() < 30) break;
            }
            return out;
        }
        if ("kugou".equals(platform)) {
            String kw = name == null ? "" : name.trim();
            if (kw.isEmpty()) return new JSONArray();
            JSONObject creds = credentialsForPlatform("kugou");
            JSONArray out = new JSONArray();
            Set<String> seen = new HashSet<>();
            for (int pg = 1; pg <= 5; pg++) {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("keyword", kw);
                pr.put("page", String.valueOf(pg));
                pr.put("pagesize", "60");
                JSONObject resp = kugouRequest("https://complexsearch.kugou.com", "/v1/search/album", pr, true, creds);
                JSONArray batch = parseKugouAlbums(resp);
                if (batch.length() == 0) break;
                int added = 0;
                for (int i = 0; i < batch.length(); i++) {
                    JSONObject item = batch.optJSONObject(i);
                    if (item == null) continue;
                    String aid = item.optString("id", "").trim();
                    if (!aid.isEmpty() && !seen.add(aid)) continue;
                    out.put(item);
                    added++;
                }
                if (added == 0 || batch.length() < 30) break;
            }
            return out;
        }
        return new JSONArray();
    }

    private JSONArray fetchBodianSongPages(String path, Map<String, String> params, String field,
            boolean signed, int maxItems, JSONObject creds) throws Exception {
        JSONArray tracks = new JSONArray();
        Set<String> seenPages = new HashSet<>();
        int fetched = 0;
        for (int page = 1; fetched < maxItems; page++) {
            params.put("pn", String.valueOf(page));
            params.put("rn", "100");
            JSONObject response = bodianCall(path, params, null, "GET", signed, creds);
            JSONObject data = response.optJSONObject("data");
            if (data == null) data = response;
            JSONArray rows = data.optJSONArray("resultList");
            if (rows == null) rows = data.optJSONArray(field);
            if (rows == null || rows.length() == 0) break;
            if (!seenPages.add(rows.toString())) throw new IOException("波点歌曲分页重复，请重试");
            JSONArray parsed = parseBodianTracks(new JSONObject().put("list", rows));
            for (int i = 0; i < parsed.length(); i++) tracks.put(parsed.get(i));
            fetched += rows.length();
            int total = data.optInt("total", -1);
            if (total >= 0 ? page * 100 >= total : rows.length() < 100) break;
        }
        return tracks;
    }

    private JSONArray fetchQishuiPlaylistPages(String id, JSONObject out, String cookie, boolean pc, int type) throws Exception {
        JSONArray tracks = new JSONArray();
        Set<String> seen = new HashSet<>(), cursors = new HashSet<>();
        String cursor = "";
        for (;;) {
            JSONObject response;
            if (pc) {
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("aid", "386088");
                pr.put("playlist_id", id);
                pr.put("cursor", cursor);
                pr.put("count", "50");
                pr.put("app_name", "luna_pc");
                pr.put("device_platform", "windows");
                pr.put("version_code", "30030000");
                response = qishuiGet("/luna/pc/playlist/detail", pr, cookie);
            } else {
                JSONObject body = new JSONObject().put("playlist_id", id).put("playlist_type", type).put("cursor", cursor).put("count", 50);
                Map<String, String> headers = new LinkedHashMap<>();
                headers.put("User-Agent", BROWSER_UA);
                headers.put("Content-Type", "application/json");
                if (!cookie.isEmpty()) headers.put("Cookie", cookie);
                response = new JSONObject(httpPost("https://beta-luna.douyin.com/luna/playlist/detail", body.toString(), headers));
            }
            JSONObject data = response.optJSONObject("data");
            if (data == null) data = response;
            JSONObject playlist = data.optJSONObject("playlist");
            if (playlist != null) {
                String name = firstNonEmpty(playlist.optString("title"), playlist.optString("name"));
                String cover = qishuiCoverUrl(playlist);
                String desc = firstNonEmpty(playlist.optString("desc"), playlist.optString("description"));
                if (!name.isEmpty()) out.put("name", name);
                if (!cover.isEmpty()) out.put("coverUrl", cover);
                if (!desc.isEmpty()) out.put("description", desc);
            }
            boolean more = data.optBoolean("has_more");
            JSONArray rows = data.optJSONArray("media_resources");
            if (rows == null) {
                if (!more && (tracks.length() > 0 || (playlist != null && playlist.optInt("count_tracks", playlist.optInt("track_count", -1)) == 0))) return tracks;
                throw new IOException("汽水歌单数据格式异常");
            }
            JSONArray batch = parseQishuiTracks(data);
            for (int i = 0; i < batch.length(); i++) {
                JSONObject track = batch.getJSONObject(i);
                if (seen.add(track.getString("qishuiTrackId"))) tracks.put(track);
            }
            if (!more) return tracks;
            cursor = data.optString("next_cursor", "");
            if (cursor.isEmpty() || !cursors.add(cursor) || cursors.size() >= 200) throw new IOException("汽水歌单游标异常，请重试");
        }
    }

    private JSONArray fetchKugouPublicPlaylist(String collection, JSONObject creds) throws Exception {
        JSONObject body = new JSONObject().put("data", new JSONArray().put(new JSONObject().put("global_collection_id", collection)))
            .put("userid", creds == null ? 0 : creds.optLong("userid", 0)).put("token", creds == null ? "" : creds.optString("token"));
        try {
            JSONObject response = kugouUpstreamRequest("/v3/get_list_info", Collections.emptyMap(), body, creds);
            JSONArray rows = response.optJSONArray("data");
            if (rows == null) rows = findFirstArray(response, "list", "info");
            JSONObject info = rows == null ? null : rows.optJSONObject(0);
            String origin = info == null ? "" : firstNonEmpty(info.optString("list_create_gid"), info.optString("create_gid"));
            if (origin.startsWith("collection_")) collection = origin;
        } catch (Exception ignored) {} // The canonical public ID can be queried directly.
        Map<String, String> params = new LinkedHashMap<>();
        params.put("global_collection_id", collection);
        params.put("pagesize", "200");
        params.put("area_code", "1");
        params.put("plat", "1");
        params.put("type", "1");
        params.put("mode", "1");
        params.put("personal_switch", "1");
        params.put("extend_fields", "abtags,hot_cmt,popularization");
        Set<String> seenPages = new HashSet<>();
        JSONArray tracks = new JSONArray();
        int offset = 0, total = 0;
        for (;;) {
            params.put("begin_idx", String.valueOf(offset));
            JSONObject response = kugouUpstreamRequest("/pubsongs/v2/get_other_list_file_nofilt", params, null, creds);
            JSONObject data = response.optJSONObject("data");
            JSONArray rows = data == null ? null : data.optJSONArray("songs");
            if (rows == null) throw new IOException("酷狗公开歌单歌曲格式异常");
            total = Math.max(total, data.optInt("count", 0));
            if (rows.length() == 0) {
                if (total > offset) throw new IOException("酷狗歌单歌曲未完整返回，请重试");
                return tracks;
            }
            if (!seenPages.add(rows.toString())) throw new IOException("酷狗歌单分页重复，请重试");
            JSONArray parsed = parseKugouTracks(new JSONObject().put("songs", rows));
            for (int i = 0; i < parsed.length(); i++) tracks.put(parsed.get(i));
            offset += rows.length();
            if (total > 0 ? offset >= total : rows.length() < 200) return tracks;
        }
    }

    JSONObject fetchPlaylistDetail(String id, boolean isToplist, String listId, String specialId, int sourceType, String platformOverride) throws Exception {
        String p = (platformOverride != null && !platformOverride.isEmpty()) ? platformOverride : activePlatform();
        return fetchPlaylistDetailForRecord(id, isToplist, listId, specialId, sourceType, p, recordForPlatform(p));
    }

    /** 用指定账号的记录读取歌单，不改变当前激活的账号。 */
    private synchronized JSONObject fetchPlaylistDetailForRecord(String id, boolean isToplist, String listId, String specialId, int sourceType, String p, JSONObject rec) throws Exception {
        JSONObject out = new JSONObject();
        out.put("id", id);
        out.put("name", "歌单");
        out.put("coverUrl", "");
        out.put("description", "");
        out.put("tracks", new JSONArray());
        JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;

        if ("spotify".equals(p)) {
            JSONObject detail = spotifyApi.fetchPlaylistDetail(id, creds);
            JSONObject pl = detail.optJSONObject("playlist");
            if (pl != null) {
                out.put("id", pl.optString("id", id));
                out.put("name", pl.optString("name", "Spotify"));
                out.put("coverUrl", pl.optString("coverUrl", ""));
                out.put("description", pl.optString("description", ""));
                out.put("owned", pl.optBoolean("owned", false));
            }
            out.put("tracks", detail.optJSONArray("tracks") != null ? detail.optJSONArray("tracks") : new JSONArray());
            return out;
        }
        if ("applemusic".equals(p)) {
            JSONObject detail = appleMusicApi.fetchPlaylistDetail(id, credsMap(creds));
            JSONObject pl = detail.optJSONObject("playlist");
            if (pl != null) {
                out.put("id", pl.optString("id", id));
                out.put("name", pl.optString("name", "Apple Music"));
                out.put("coverUrl", pl.optString("coverUrl", ""));
                out.put("description", pl.optString("description", ""));
                out.put("owned", pl.optBoolean("owned", false));
            }
            out.put("tracks", detail.optJSONArray("tracks") != null ? detail.optJSONArray("tracks") : new JSONArray());
            return out;
        }
        if ("kugou".equals(p)) {
            JSONArray tracks = new JSONArray();
            String rankId = id.startsWith("rank:") ? id.substring(5) : id;
            if (isToplist || id.startsWith("rank:")) {
                java.util.Set<String> seenPages = new java.util.HashSet<>();
                int fetched = 0, expected = 0;
                int numericRankId = Integer.parseInt(rankId);
                for (int page = 1; ; page++) {
                    JSONObject body = new JSONObject();
                    body.put("show_portrait_mv", 1); body.put("show_type_total", 1);
                    body.put("filter_original_remarks", 1); body.put("area_code", 1);
                    body.put("pagesize", 100); body.put("rank_cid", 0); body.put("type", 1);
                    body.put("page", page); body.put("rank_id", numericRankId);
                    JSONObject root = kugouUpstreamRequest("/openapi/kmr/v2/rank/audio", Collections.emptyMap(), body, creds);
                    JSONObject data = root.optJSONObject("data");
                    JSONArray rows = data == null ? null : data.optJSONArray("songlist");
                    if (rows == null) throw new IOException("酷狗排行榜数据格式异常");
                    expected = Math.max(expected, Math.max(root.optInt("total", 0), data.optInt("total", 0)));
                    if (rows.length() == 0) {
                        if (expected > fetched) throw new IOException("酷狗排行榜歌曲未完整返回，请重试");
                        break;
                    }
                    if (!seenPages.add(rows.toString())) throw new IOException("酷狗排行榜分页重复，请重试");
                    JSONArray part = parseKugouTracks(new JSONObject().put("list", rows));
                    if (part.length() == 0) throw new IOException("酷狗排行榜歌曲格式异常");
                    for (int i = 0; i < part.length(); i++) tracks.put(part.get(i));
                    fetched += rows.length();
                    if (expected > 0 && fetched >= expected) break;
                }
            }
            if (tracks.length() == 0 && listId != null && !listId.isEmpty() && creds != null) {
                try {
                    String uidStr = creds.optString("userid", "");
                    String tokenStr = creds.optString("token", "");
                    JSONObject body = new JSONObject();
                    body.put("listid", listId);
                    body.put("page", 1);
                    body.put("pagesize", 200);
                    body.put("area_code", 1);
                    body.put("show_relate_goods", 0);
                    body.put("allplatform", 1);
                    body.put("show_cover", 1);
                    body.put("type", 0);
                    try { body.put("userid", Long.parseLong(uidStr)); } catch (Exception e) { body.put("userid", 0); }
                    body.put("token", tokenStr);
                    java.util.Set<String> seen = new java.util.HashSet<>();
                    for (int page = 1; ; page++) {
                        body.put("page", page);
                        JSONObject resp = kugouCloudlistEncrypted("/v4/get_list_all_file", body, uidStr, tokenStr, creds);
                        JSONArray raw = findFirstArray(resp, "songs", "songlist", "list", "info", "files", "data");
                        if (raw == null) throw new IOException("酷狗歌单歌曲格式异常");
                        if (raw.length() == 0) break;
                        if (!seen.add(raw.toString())) throw new IOException("酷狗歌单分页重复，请重试");
                        JSONArray part = parseKugouTracks(resp);
                        for (int i = 0; i < part.length(); i++) tracks.put(part.get(i));
                        if (raw.length() < 200) break;
                    }
                } catch (Exception failure) { if (tracks.length() > 0) throw failure; }
            }
            String webSid = (specialId != null && !specialId.isEmpty()) ? specialId : id;
            String desktop = "";
            String collection = id.startsWith("collection_") ? id : "";
            if (tracks.length() == 0 && webSid.matches("[0-9]+")) {
                try {
                    desktop = httpGet("https://www.kugou.com/yy/special/single/" + webSid + ".html",
                        Collections.singletonMap("User-Agent", BROWSER_UA));
                    String value = extractJsValue(desktop, "specialInfo", '{', '}');
                    if (value != null) {
                        JSONObject info = new JSONObject(value);
                        collection = firstNonEmpty(info.optString("global_collection_id"), collection);
                        String name = info.optString("name");
                        String cover = upgradeCoverUrl(info.optString("image"));
                        if (!name.isEmpty()) out.put("name", name);
                        if (!cover.isEmpty()) out.put("coverUrl", cover);
                        out.put("description", info.optString("intro"));
                    }
                } catch (Exception ignored) {}
            }
            if (tracks.length() == 0 && collection.startsWith("collection_")) {
                tracks = fetchKugouPublicPlaylist(collection, creds);
            } else if (tracks.length() == 0 && !desktop.isEmpty()) {
                JSONArray preview = extractJsArray(desktop, "data");
                if (preview != null) tracks = parseKugouTracks(new JSONObject().put("songs", preview));
            }
            if (tracks.length() == 0 && webSid.matches("\\d+")) {
                try {
                    String text = httpGet("https://m.kugou.com/plist/list/" + urlEncode(webSid) + "?json=true",
                        Collections.singletonMap("User-Agent", BROWSER_UA));
                    JSONObject root = new JSONObject(text);
                    JSONObject infoObj = root.optJSONObject("info");
                    JSONObject infoList = infoObj != null ? infoObj.optJSONObject("list") : null;
                    if (infoList != null) {
                        long pc = infoList.optLong("playcount", infoList.optLong("play_count", 0));
                        if (pc > 0) out.put("playCount", pc);
                        String nm = infoList.optString("specialname", "");
                        if (!nm.isEmpty()) out.put("name", nm);
                        String img = infoList.optString("imgurl", "");
                        if (!img.isEmpty()) out.put("coverUrl", upgradeCoverUrl(img));
                        String intro = infoList.optString("intro", "");
                        if (!intro.isEmpty()) out.put("description", intro);
                    }
                    JSONObject listObj = root.optJSONObject("list");
                    JSONObject inner = listObj != null ? listObj.optJSONObject("list") : null;
                    tracks = parseKugouTracks(inner != null ? inner : root);
                } catch (Exception ignored) {}
            }
            out.put("tracks", tracks);
        } else if ("bodian".equals(p)) {
            if (isToplist) {
                out.put("tracks", fetchBodianSongPages("/api/service/bang/" + id + "/musics", new LinkedHashMap<>(), "musics", true, 300, creds));
            } else if (id.startsWith("ai:")) {
                String[] parts = id.split(":", 3);
                Map<String, String> pr = new LinkedHashMap<>();
                pr.put("index", parts.length > 1 ? parts[1] : "0");
                pr.put("passRecName", parts.length > 2 ? parts[2] : "");
                JSONObject resp = bodianCall("/api/service/home/aiPlaylistDetail", pr, null, "GET", true, creds);
                JSONObject d = resp.optJSONObject("data");
                if (d != null && !d.optString("title").isEmpty()) out.put("name", d.optString("title"));
                JSONArray tracks = parseBodianTracks(resp);
                out.put("tracks", tracks);
                out.put("coverUrl", firstBodianTrackCover(tracks));
            } else {
                int[] sources = sourceType > 0 ? new int[]{sourceType, sourceType == 5 ? 4 : 5} : new int[]{4, 5};
                JSONArray tracks = new JSONArray();
                for (int src : sources) {
                    try {
                        Map<String, String> ipr = new LinkedHashMap<>();
                        ipr.put("source", String.valueOf(src));
                        JSONObject infoResp = bodianCall("/api/service/playlist/info/" + id, ipr, null, "GET", false, creds);
                        JSONObject d = infoResp.optJSONObject("data");
                        if (d != null && d.length() > 0) {
                            String nm = firstNonEmpty(d.optString("name"), d.optString("title"));
                            if (!nm.isEmpty()) out.put("name", nm);
                            String pic = upgradeCoverUrl(firstNonEmpty(d.optString("pic700"), d.optString("pic500"), d.optString("pic300"), d.optString("pic"), d.optString("img")));
                            if (!pic.isEmpty()) out.put("coverUrl", pic);
                            String desc = d.optString("description", "");
                            if (!desc.isEmpty()) out.put("description", desc);
                            long pc = d.optLong("playNum", d.optLong("playCount", 0));
                            if (pc > 0) out.put("playCount", pc);
                        }
                    } catch (Exception ignored) {}
                    try {
                        Map<String, String> mpr = new LinkedHashMap<>();
                        mpr.put("source", String.valueOf(src));
                        tracks = fetchBodianSongPages("/api/service/playlist/" + id + "/musicList", mpr, "list", false, 2000, creds);
                        if (tracks.length() > 0) break;
                    } catch (Exception ignored) {}
                }
                out.put("tracks", tracks);
                if (out.optString("coverUrl").isEmpty()) out.put("coverUrl", firstBodianTrackCover(tracks));
            }
        } else if ("qishui".equals(p)) {
            if (isToplist) {
                JSONObject resp = qishuiGet("/luna/pc/charts/" + id, qishuiChartQuery(), "");
                JSONObject chart = resp.optJSONObject("chart");
                if (chart != null) {
                    String title = firstNonEmpty(chart.optString("title"), chart.optString("name"));
                    if (!title.isEmpty()) out.put("name", title);
                }
                out.put("tracks", parseQishuiTracks(resp));
            } else {
                String cookie = creds != null ? creds.optString("cookie", "") : "";
                JSONArray tracks;
                try { tracks = fetchQishuiPlaylistPages(id, out, cookie, true, sourceType); }
                catch (IOException invalid) { tracks = fetchQishuiPlaylistPages(id, out, cookie, false, sourceType); }
                out.put("tracks", tracks);
            }
        }
        if (rec != null) {
            String uid = firstNonEmpty(rec.optString("userId"), rec.optString("uid"), rec.optString("id"));
            String localCover = loadLocalPlaylistCover(p, uid, id);
            if (!localCover.isEmpty()) {
                out.put("coverUrl", localCover);
                out.put("coverImgUrl", localCover);
            }
        }
        return out;
    }

    JSONObject fetchLyrics(JSONObject track) throws Exception {
        String p = track != null && !track.optString("platform").isEmpty() ? track.optString("platform") : activePlatform();
        JSONObject out = new JSONObject();
        out.put("lyric", "");
        out.put("tlyric", "");
        if ("bodian".equals(p) && track != null) {
            String mid = track.optString("musicId", String.valueOf(track.optLong("id", 0)));
            try {
                String qStr = "type=lyric&req=2&lrcx=1&rid=" + mid + "&songname=&artist=&corp=kuwo&fromchannel=bodian";
                String qB64 = Base64.encodeToString(qStr.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
                String url = BD_LYRIC + "/mobi.s?f=bodian&q=" + urlEncode(qB64);
                String text = httpGet(url, Collections.singletonMap("User-Agent", BROWSER_UA));
                JSONObject json = new JSONObject(text);
                JSONObject data = json.optJSONObject("data");
                String b64 = data != null ? data.optString("content", "") : "";
                if (!b64.isEmpty()) {
                    String decoded = new String(Base64.decode(b64, Base64.DEFAULT), StandardCharsets.UTF_8);
                    out.put("lyric", decoded);
                }
            } catch (Exception ignored) {}
        } else if ("qishui".equals(p) && track != null) {
            String tid = firstNonEmpty(track.optString("qishuiTrackId"), track.optString("qishuiId"));
            if (!tid.isEmpty()) {
                try {
                    String url = "https://api.qishui.com/luna/pc/track_v2?track_id=" + urlEncode(tid)
                        + "&media_type=track&aid=386088&device_platform=web&channel=pc_web";
                    JSONObject json = new JSONObject(httpGet(url, Collections.singletonMap("User-Agent", BROWSER_UA)));
                    extractQishuiLyric(json, out);
                } catch (Exception ignored) {}
                if (out.optString("lyric", "").isEmpty()) {
                    try {
                        String seoUrl = "https://beta-luna.douyin.com/luna/h5/seo_track?track_id=" + urlEncode(tid) + "&device_platform=web";
                        JSONObject seo = new JSONObject(httpGet(seoUrl, Collections.singletonMap("User-Agent", BROWSER_UA)));
                        extractQishuiLyric(seo, out);
                    } catch (Exception ignored) {}
                }
            }
        } else if ("kugou".equals(p) && track != null) {
            String hash = track.optString("kugouHash", "");
            if (!hash.isEmpty()) {
                try {
                    String sUrl = "https://lyrics.kugou.com/search?ver=1&man=yes&client=pc&hash=" + urlEncode(hash);
                    JSONObject sJson = new JSONObject(httpGet(sUrl, Collections.singletonMap("User-Agent", BROWSER_UA)));
                    JSONArray cands = sJson.optJSONArray("candidates");
                    if (cands != null && cands.length() > 0) {
                        JSONObject c0 = cands.optJSONObject(0);
                        String cid = c0.optString("id", ""), key = c0.optString("accesskey", "");
                        if (!cid.isEmpty() && !key.isEmpty()) {
                            String dl = "https://lyrics.kugou.com/download?ver=1&client=pc&id=" + urlEncode(cid) + "&accesskey=" + urlEncode(key) + "&fmt=lrc&charset=utf8";
                            JSONObject dJson = new JSONObject(httpGet(dl, Collections.singletonMap("User-Agent", BROWSER_UA)));
                            String b64 = dJson.optString("content", "");
                            if (!b64.isEmpty()) out.put("lyric", new String(Base64.decode(b64, Base64.DEFAULT), StandardCharsets.UTF_8));
                        }
                    }
                } catch (Exception ignored) {}
            }
        }
        return out;
    }

    JSONObject fetchFallbackLyrics(JSONObject track) {
        return fetchFallbackLyrics(track, "auto");
    }

    /**
     * 五平台统一免登录兜底歌词 & 单曲手动指定歌词来源：
     * source 可为 auto / netease / qq / kugou / lrclib
     */
    JSONObject fetchFallbackLyrics(JSONObject track, String source) {
        JSONObject empty = new JSONObject();
        if (track == null) return empty;
        String src = source == null ? "auto" : source.trim().toLowerCase(Locale.ROOT);
        if (src.isEmpty()) src = "auto";
        String rawTitle = firstNonEmpty(track.optString("name"), "");
        String rawArtist = firstNonEmpty(track.optString("artist"), track.optString("artists"), "");
        if (rawTitle.isEmpty()) return empty;

        String title = rawTitle.trim();
        for (String ext : new String[]{".mp3", ".flac", ".m4a", ".wav", ".aac", ".ogg", ".ape", ".wma"}) {
            if (title.toLowerCase(Locale.ROOT).endsWith(ext)) {
                title = title.substring(0, title.length() - ext.length()).trim();
            }
        }
        String artist = rawArtist.trim();
        String lowerArtist = artist.toLowerCase(Locale.ROOT);
        if ("未知歌手".equals(artist) || "未知".equals(artist) || "unknown".equals(lowerArtist)
            || "云盘音乐".equals(artist) || "本地音乐".equals(artist)) {
            artist = "";
        }
        if (artist.isEmpty() && title.contains(" - ")) {
            int idx = title.indexOf(" - ");
            String left = title.substring(0, idx).trim();
            String right = title.substring(idx + 3).trim();
            if (!left.isEmpty() && !right.isEmpty()) {
                artist = left;
                title = right;
            }
        }
        if (title.isEmpty()) return empty;

        long rawDur = track.optLong("duration", 0L);
        long durMs = rawDur > 0 && rawDur < 10000 ? rawDur * 1000L : rawDur;
        double durSec = durMs / 1000.0;
        long excludeId = "auto".equals(src) ? track.optLong("id", 0L) : -1L;

        if ("netease".equals(src)) {
            try { JSONObject r = matchNeteaseFallbackLyric(title, artist, durSec, -1L); if (hasUsableLyricJson(r)) { r.put("matchedSource", "netease"); return r; } } catch (Exception ignored) {}
            return empty;
        }
        if ("qq".equals(src)) {
            try { JSONObject r = matchQQFallbackLyric(title, artist, durSec); if (hasUsableLyricJson(r)) { r.put("matchedSource", "qq"); return r; } } catch (Exception ignored) {}
            return empty;
        }
        if ("kugou".equals(src)) {
            try { JSONObject r = matchKugouFallbackLyric(title, artist, durMs); if (hasUsableLyricJson(r)) { r.put("matchedSource", "kugou"); return r; } } catch (Exception ignored) {}
            return empty;
        }
        if ("bodian".equals(src)) {
            try { JSONObject r = matchBodianFallbackLyric(title, artist, durSec); if (hasUsableLyricJson(r)) { r.put("matchedSource", "bodian"); return r; } } catch (Exception ignored) {}
            return empty;
        }
        if ("spotify".equals(src)) {
            try { JSONObject r = matchSpotifyFallbackLyric(track, title, artist, durSec); if (hasUsableLyricJson(r)) { r.put("matchedSource", "spotify"); return r; } } catch (Exception ignored) {}
            return empty;
        }
        if ("applemusic".equals(src)) {
            try { JSONObject r = matchAppleMusicFallbackLyric(track, title, artist, durSec); if (hasUsableLyricJson(r)) { r.put("matchedSource", "applemusic"); return r; } } catch (Exception ignored) {}
            return empty;
        }
        if ("lrclib".equals(src)) {
            try { JSONObject r = matchLrclibFallbackLyric(title, artist, durSec); if (hasUsableLyricJson(r)) { r.put("matchedSource", "lrclib"); return r; } } catch (Exception ignored) {}
            return empty;
        }

        // auto: 依次在可选歌词来源中分别配对，命中后带上 matchedSource 供前端自动切换并记忆
        try {
            JSONObject ne = matchNeteaseFallbackLyric(title, artist, durSec, excludeId);
            if (hasUsableLyricJson(ne)) { ne.put("matchedSource", "netease"); return ne; }
        } catch (Exception ignored) {}

        try {
            JSONObject qq = matchQQFallbackLyric(title, artist, durSec);
            if (hasUsableLyricJson(qq)) { qq.put("matchedSource", "qq"); return qq; }
        } catch (Exception ignored) {}

        try {
            JSONObject kg = matchKugouFallbackLyric(title, artist, durMs);
            if (hasUsableLyricJson(kg)) { kg.put("matchedSource", "kugou"); return kg; }
        } catch (Exception ignored) {}

        try {
            JSONObject bd = matchBodianFallbackLyric(title, artist, durSec);
            if (hasUsableLyricJson(bd)) { bd.put("matchedSource", "bodian"); return bd; }
        } catch (Exception ignored) {}

        try {
            JSONObject am = matchAppleMusicFallbackLyric(track, title, artist, durSec);
            if (hasUsableLyricJson(am)) { am.put("matchedSource", "applemusic"); return am; }
        } catch (Exception ignored) {}

        try {
            JSONObject sp = matchSpotifyFallbackLyric(track, title, artist, durSec);
            if (hasUsableLyricJson(sp)) { sp.put("matchedSource", "spotify"); return sp; }
        } catch (Exception ignored) {}

        try {
            JSONObject lrc = matchLrclibFallbackLyric(title, artist, durSec);
            if (hasUsableLyricJson(lrc)) { lrc.put("matchedSource", "lrclib"); return lrc; }
        } catch (Exception ignored) {}

        return empty;
    }

    private JSONObject matchSpotifyFallbackLyric(JSONObject track, String title, String artist, double durSec) throws Exception {
        JSONObject creds = credentialsForPlatform("spotify");
        if (creds == null || creds.length() == 0) return null;
        String tid = track != null ? track.optString("spotifyTrackId", "") : "";
        if (tid.isEmpty()) {
            String kw = artist.isEmpty() ? title : (title + " " + artist);
            JSONObject search = spotifyApi.search(kw, 1, 8, creds);
            JSONObject res = search != null ? search.optJSONObject("result") : null;
            JSONArray songs = res != null ? res.optJSONArray("songs") : null;
            if (songs == null || songs.length() == 0) return null;
            for (int i = 0; i < songs.length(); i++) {
                JSONObject s = songs.optJSONObject(i);
                if (s == null) continue;
                double sDur = s.optLong("duration", s.optLong("dt", 0L)) / 1000.0;
                if (durSec <= 0 || sDur <= 0 || Math.abs(sDur - durSec) <= 8.0) {
                    tid = s.optString("spotifyTrackId", "");
                    if (!tid.isEmpty()) break;
                }
            }
            if (tid.isEmpty() && songs.optJSONObject(0) != null) {
                tid = songs.optJSONObject(0).optString("spotifyTrackId", "");
            }
        }
        if (tid.isEmpty()) return null;
        return spotifyApi.fetchLyrics(tid, creds);
    }

    private JSONObject matchAppleMusicFallbackLyric(JSONObject track, String title, String artist, double durSec) throws Exception {
        JSONObject credsObj = credentialsForPlatform("applemusic");
        if (credsObj == null || credsObj.length() == 0) return null;
        Map<String, String> creds = credsMap(credsObj);
        String rawId = track != null ? track.optString("appleMusicId", "") : "";
        String catId = track != null ? track.optString("appleMusicCatalogId", "") : "";
        if (rawId.isEmpty() && catId.isEmpty()) {
            String kw = artist.isEmpty() ? title : (title + " " + artist);
            JSONObject bundle = appleMusicApi.search(kw, 8, 0, creds);
            JSONArray songs = bundle != null ? bundle.optJSONArray("songs") : null;
            if (songs == null || songs.length() == 0) return null;
            for (int i = 0; i < songs.length(); i++) {
                JSONObject s = songs.optJSONObject(i);
                if (s == null) continue;
                double sDur = s.optLong("duration", s.optLong("dt", 0L)) / 1000.0;
                if (durSec <= 0 || sDur <= 0 || Math.abs(sDur - durSec) <= 8.0) {
                    rawId = s.optString("appleMusicId", "");
                    catId = s.optString("appleMusicCatalogId", "");
                    if (!rawId.isEmpty() || !catId.isEmpty()) break;
                }
            }
            if (rawId.isEmpty() && catId.isEmpty() && songs.optJSONObject(0) != null) {
                rawId = songs.optJSONObject(0).optString("appleMusicId", "");
                catId = songs.optJSONObject(0).optString("appleMusicCatalogId", "");
            }
        }
        if (rawId.isEmpty() && catId.isEmpty()) return null;
        return appleMusicApi.fetchLyrics(rawId, catId, creds);
    }

    private JSONObject matchBodianFallbackLyric(String title, String artist, double durSec) throws Exception {
        String kw = artist.isEmpty() ? title : (title + " " + artist);
        Map<String, String> pr = new LinkedHashMap<>();
        pr.put("key", kw);
        pr.put("pn", "1");
        pr.put("rn", "8");
        JSONObject resp = bodianCall("/api/search/music/list", pr, null, "GET", true, true);
        JSONArray tracks = parseBodianTracks(resp);
        if (tracks.length() == 0) return null;

        String targetTitle = normalizeLyricKey(title);
        String targetArtist = normalizeLyricKey(artist);
        String bestMid = "";
        int bestScore = -1;
        for (int i = 0; i < tracks.length(); i++) {
            JSONObject t = tracks.optJSONObject(i);
            if (t == null) continue;
            String mid = firstNonEmpty(t.optString("musicId"), String.valueOf(t.optLong("id", 0)));
            if (mid.isEmpty() || "0".equals(mid)) continue;
            String normName = normalizeLyricKey(t.optString("name", ""));
            if (normName.isEmpty()) continue;
            double sDur = t.optDouble("duration", 0.0) / 1000.0;
            if (durSec > 5 && sDur > 5 && Math.abs(sDur - durSec) > 10.0) continue;

            int score = 0;
            if (normName.equals(targetTitle)) score += 50;
            else if (normName.contains(targetTitle) || targetTitle.contains(normName)) score += 25;
            else continue;

            String normAr = normalizeLyricKey(t.optString("artists", ""));
            if (!targetArtist.isEmpty() && !normAr.isEmpty()
                && (normAr.contains(targetArtist) || targetArtist.contains(normAr))) {
                score += 30;
            }
            if (durSec > 5 && sDur > 5) {
                double diff = Math.abs(sDur - durSec);
                if (diff <= 2.0) score += 20;
                else if (diff <= 5.0) score += 10;
            }
            if (score > bestScore) {
                bestScore = score;
                bestMid = mid;
            }
        }
        if (bestMid.isEmpty()) return null;
        String url = BD_LYRIC + "/mobi.s?f=web&source=kwplayer_ar_5.0.0.0_B_jiakong_vh.apk&type=lyric&musicId=" + urlEncode(bestMid);
        JSONObject json = new JSONObject(httpGet(url, Collections.singletonMap("User-Agent", BROWSER_UA)));
        JSONObject data = json.optJSONObject("data");
        if (data == null) return null;
        JSONArray lrclist = data.optJSONArray("lrclist");
        StringBuilder lrcSb = new StringBuilder();
        if (lrclist != null) {
            for (int i = 0; i < lrclist.length(); i++) {
                JSONObject line = lrclist.optJSONObject(i);
                if (line == null) continue;
                double sec = 0.0;
                try { sec = Double.parseDouble(line.optString("time", "0")); } catch (Exception ignored) {}
                String txt = line.optString("lineLyric", "").trim();
                if (txt.isEmpty()) continue;
                int mm = (int) (sec / 60);
                double ss = sec - mm * 60;
                lrcSb.append(String.format(Locale.US, "[%02d:%05.2f]%s\n", mm, ss, txt));
            }
        } else {
            String raw = data.optString("lrclist", "").trim();
            if (!raw.isEmpty()) lrcSb.append(raw);
        }
        if (lrcSb.length() == 0) return null;
        JSONObject out = new JSONObject();
        out.put("lrc", new JSONObject().put("lyric", lrcSb.toString()));
        out.put("nolyric", false);
        return out;
    }

    private JSONObject matchQQFallbackLyric(String title, String artist, double durSec) throws Exception {
        String kw = artist.isEmpty() ? title : (title + " " + artist);
        String url = "https://c.y.qq.com/soso/fcgi-bin/client_search_cp?w=" + urlEncode(kw) + "&p=1&n=8&format=json";
        Map<String, String> h = new LinkedHashMap<>();
        h.put("User-Agent", BROWSER_UA);
        h.put("Referer", "https://y.qq.com/");
        JSONObject root = new JSONObject(httpGet(url, h));
        JSONObject data = root.optJSONObject("data");
        JSONObject song = data != null ? data.optJSONObject("song") : null;
        JSONArray list = song != null ? song.optJSONArray("list") : null;
        if (list == null) return null;

        String targetTitle = normalizeLyricKey(title);
        String targetArtist = normalizeLyricKey(artist);
        String bestMid = "";
        int bestScore = -1;
        for (int i = 0; i < list.length(); i++) {
            JSONObject item = list.optJSONObject(i);
            if (item == null) continue;
            String mid = item.optString("songmid", "");
            if (mid.isEmpty()) continue;
            String normName = normalizeLyricKey(item.optString("songname", ""));
            if (normName.isEmpty()) continue;
            double sDur = item.optDouble("interval", 0.0);
            if (durSec > 5 && sDur > 5 && Math.abs(sDur - durSec) > 10.0) continue;

            int score = 0;
            if (normName.equals(targetTitle)) score += 50;
            else if (normName.contains(targetTitle) || targetTitle.contains(normName)) score += 25;
            else continue;

            JSONArray singers = item.optJSONArray("singer");
            StringBuilder sb = new StringBuilder();
            if (singers != null) {
                for (int j = 0; j < singers.length(); j++) {
                    JSONObject sg = singers.optJSONObject(j);
                    if (sg != null) sb.append(sg.optString("name", "")).append(' ');
                }
            }
            String normAr = normalizeLyricKey(sb.toString());
            if (!targetArtist.isEmpty() && !normAr.isEmpty()
                && (normAr.contains(targetArtist) || targetArtist.contains(normAr))) {
                score += 30;
            }
            if (durSec > 5 && sDur > 5) {
                double diff = Math.abs(sDur - durSec);
                if (diff <= 2.0) score += 20;
                else if (diff <= 5.0) score += 10;
            }
            if (score > bestScore) {
                bestScore = score;
                bestMid = mid;
            }
        }
        if (bestMid.isEmpty()) return null;
        JSONObject modern = QQMusicAuth.fetchPlayLyricInfo(bestMid, "");
        if (modern != null) return modern;
        String lrcUrl = "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=" + urlEncode(bestMid)
            + "&format=json&nobase64=1&g_tk=5381";
        JSONObject lrcRoot = new JSONObject(httpGet(lrcUrl, h));
        String lyric = QQMusicCatalog.unescapeHtml(lrcRoot.optString("lyric", ""));
        if (lyric.trim().isEmpty()) return null;
        String trans = QQMusicCatalog.unescapeHtml(lrcRoot.optString("trans", ""));
        JSONObject out = new JSONObject();
        out.put("lrc", new JSONObject().put("lyric", lyric));
        if (!trans.trim().isEmpty()) out.put("tlyric", new JSONObject().put("lyric", trans));
        out.put("nolyric", false);
        return out;
    }

    private static boolean hasUsableLyricJson(JSONObject obj) {
        if (obj == null || obj.optBoolean("nolyric", false)) return false;
        String[] keys = {"yrc", "lrc"};
        for (String k : keys) {
            JSONObject sub = obj.optJSONObject(k);
            if (sub == null) continue;
            String text = sub.optString("lyric", "").trim();
            if (text.isEmpty()) continue;
            String[] rawLines = text.split("\\r?\\n");
            int validCount = 0;
            String single = "";
            for (String line : rawLines) {
                String stripped = line.replaceAll("\\[[^\\]]*\\]", "").trim();
                if (!stripped.isEmpty()) {
                    validCount++;
                    single = stripped;
                }
            }
            if (validCount == 0) continue;
            if (validCount == 1 && (single.contains("暂无歌词") || single.contains("纯音乐") || single.contains("没有填词") || single.contains("无歌词"))) {
                continue;
            }
            return true;
        }
        return false;
    }

    private JSONObject matchNeteaseFallbackLyric(String title, String artist, double durSec, long excludeId) throws Exception {
        String kw = artist.isEmpty() ? title : (title + " " + artist);
        String url = "https://music.163.com/api/search/get/web?s=" + urlEncode(kw) + "&type=1&limit=8&offset=0";
        Map<String, String> h = new LinkedHashMap<>();
        h.put("User-Agent", BROWSER_UA);
        h.put("Referer", "https://music.163.com/");
        JSONObject root = new JSONObject(httpGet(url, h));
        JSONObject result = root.optJSONObject("result");
        JSONArray songs = result != null ? result.optJSONArray("songs") : null;
        if (songs == null) return null;

        String targetTitle = normalizeLyricKey(title);
        String targetArtist = normalizeLyricKey(artist);
        long bestId = 0L;
        int bestScore = -1;

        for (int i = 0; i < songs.length(); i++) {
            JSONObject s = songs.optJSONObject(i);
            if (s == null) continue;
            long sid = s.optLong("id", 0L);
            if (sid <= 0L || sid == excludeId) continue;
            String normName = normalizeLyricKey(s.optString("name", ""));
            if (normName.isEmpty()) continue;
            double sDur = s.optDouble("duration", 0.0) / 1000.0;
            if (durSec > 5 && sDur > 5 && Math.abs(sDur - durSec) > 10.0) continue;

            int score = 0;
            if (normName.equals(targetTitle)) score += 50;
            else if (normName.contains(targetTitle) || targetTitle.contains(normName)) score += 25;
            else continue;

            JSONArray ars = s.optJSONArray("artists");
            StringBuilder arSb = new StringBuilder();
            if (ars != null) {
                for (int j = 0; j < ars.length(); j++) {
                    JSONObject a = ars.optJSONObject(j);
                    if (a != null) arSb.append(a.optString("name", "")).append(' ');
                }
            }
            String normAr = normalizeLyricKey(arSb.toString());
            if (!targetArtist.isEmpty() && !normAr.isEmpty()) {
                if (normAr.contains(targetArtist) || targetArtist.contains(normAr)) score += 30;
            }
            if (durSec > 5 && sDur > 5) {
                double diff = Math.abs(sDur - durSec);
                if (diff <= 2.0) score += 20;
                else if (diff <= 5.0) score += 10;
            }
            if (score > bestScore) {
                bestScore = score;
                bestId = sid;
            }
        }
        if (bestId <= 0L) return null;
        String lrcUrl = "https://music.163.com/api/song/lyric?id=" + bestId + "&lv=-1&tv=-1&rv=-1&yv=-1";
        return new JSONObject(httpGet(lrcUrl, h));
    }

    private JSONObject matchKugouFallbackLyric(String title, String artist, long durMs) throws Exception {
        String kw = artist.isEmpty() ? title : (artist + " - " + title);
        String url = "https://lyrics.kugou.com/search?ver=1&man=yes&client=pc&keyword=" + urlEncode(kw)
            + (durMs > 5000 ? ("&duration=" + durMs) : "");
        JSONObject root = new JSONObject(httpGet(url, Collections.singletonMap("User-Agent", BROWSER_UA)));
        JSONArray cands = root.optJSONArray("candidates");
        if (cands == null || cands.length() == 0) return null;
        JSONObject first = cands.optJSONObject(0);
        if (first == null) return null;
        String cid = first.optString("id", "");
        String key = first.optString("accesskey", "");
        if (cid.isEmpty() || key.isEmpty()) return null;
        String dlUrl = "https://lyrics.kugou.com/download?ver=1&client=pc&id=" + urlEncode(cid)
            + "&accesskey=" + urlEncode(key) + "&fmt=lrc&charset=utf8";
        JSONObject dl = new JSONObject(httpGet(dlUrl, Collections.singletonMap("User-Agent", BROWSER_UA)));
        String b64 = dl.optString("content", "");
        if (b64.isEmpty()) return null;
        String lrc = new String(Base64.decode(b64, Base64.DEFAULT), StandardCharsets.UTF_8);
        if (lrc.trim().isEmpty()) return null;
        JSONObject out = new JSONObject();
        out.put("lrc", new JSONObject().put("lyric", lrc));
        out.put("nolyric", false);
        return out;
    }

    private JSONObject matchLrclibFallbackLyric(String title, String artist, double durSec) throws Exception {
        String url = "https://lrclib.net/api/search?track_name=" + urlEncode(title)
            + (artist.isEmpty() ? "" : ("&artist_name=" + urlEncode(artist)));
        String text = httpGet(url, Collections.singletonMap("User-Agent", "Antunes/2.5"));
        JSONArray rows = new JSONArray(text);
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null) continue;
            String synced = row.optString("syncedLyrics", "").trim();
            if (synced.isEmpty()) continue;
            double d = row.optDouble("duration", 0.0);
            if (durSec > 5 && d > 5 && Math.abs(d - durSec) > 10.0) continue;
            JSONObject out = new JSONObject();
            out.put("lrc", new JSONObject().put("lyric", synced));
            out.put("nolyric", false);
            return out;
        }
        return null;
    }

    private static String normalizeLyricKey(String s) {
        if (s == null) return "";
        String lower = s.toLowerCase(Locale.ROOT)
            .replaceAll("\\([^)]*\\)|（[^）]*）|\\[[^\\]]*\\]", "");
        StringBuilder sb = new StringBuilder(lower.length());
        for (int i = 0; i < lower.length(); i++) {
            char c = lower.charAt(i);
            if (Character.isLetterOrDigit(c)) sb.append(c);
        }
        return sb.toString();
    }

    JSONObject fetchComments(JSONObject track) throws Exception {
        return fetchComments(track, 0, "both");
    }

    JSONObject fetchComments(JSONObject track, int page, String sort) throws Exception {
        String p = track != null && !track.optString("platform").isEmpty() ? track.optString("platform") : activePlatform();
        int pageNum = Math.max(0, page);
        int offset = pageNum * 30;
        String mode = (sort == null || sort.isEmpty()) ? "both" : sort;
        JSONObject out = new JSONObject();
        out.put("hotComments", new JSONArray());
        out.put("comments", new JSONArray());
        out.put("total", 0);
        out.put("more", false);
        out.put("supportsLatest", false);
        if (track == null) return out;

        if ("qishui".equals(p)) {
            out.put("supportsLatest", true);
            String trackId = firstNonEmpty(track.optString("qishuiTrackId"), track.optString("trackId"), String.valueOf(track.optLong("id", 0)));
            if (trackId.isEmpty() || "0".equals(trackId)) return out;
            String cookie = activeQishuiCookie();
            int total = 0;
            boolean more = false;
            if ("both".equals(mode) || "hot".equals(mode)) {
                try {
                    Map<String, String> hp = new LinkedHashMap<>();
                    hp.put("aid", "386088");
                    hp.put("group_id", trackId);
                    hp.put("group_type", "0");
                    hp.put("count", "30");
                    hp.put("cursor", pageNum > 0 ? String.valueOf(offset) : "");
                    hp.put("sort_type", "hot");
                    hp.put("image_strategy", "2");
                    JSONObject hresp = qishuiGet("/luna/pc/comments", hp, cookie);
                    JSONArray hlist = parseQishuiComments(hresp);
                    out.put("hotComments", hlist);
                    total = Math.max(total, hresp.optInt("count", 0));
                    if ("hot".equals(mode)) more = hlist.length() > 0 && (hresp.optBoolean("has_more", false) || offset + hlist.length() < total);
                } catch (Exception ignored) {}
            }
            if ("both".equals(mode) || "latest".equals(mode)) {
                try {
                    Map<String, String> lp = new LinkedHashMap<>();
                    lp.put("aid", "386088");
                    lp.put("group_id", trackId);
                    lp.put("group_type", "0");
                    lp.put("count", "30");
                    lp.put("cursor", pageNum > 0 ? String.valueOf(offset) : "");
                    lp.put("sort_type", "time");
                    lp.put("image_strategy", "2");
                    JSONObject lresp = qishuiGet("/luna/pc/comments", lp, cookie);
                    JSONArray llist = parseQishuiComments(lresp);
                    out.put("comments", llist);
                    total = Math.max(total, lresp.optInt("count", 0));
                    more = llist.length() > 0 && (lresp.optBoolean("has_more", false) || offset + llist.length() < total);
                } catch (Exception ignored) {}
            }
            out.put("total", total);
            out.put("more", more);
            return out;
        }

        if ("bodian".equals(p)) {
            out.put("supportsLatest", true);
            String musicId = firstNonEmpty(track.optString("musicId"), String.valueOf(track.optLong("id", 0)));
            if (musicId.isEmpty() || "0".equals(musicId)) return out;
            int total = 0;
            boolean more = false;
            int pn = pageNum + 1;
            if ("both".equals(mode) || "hot".equals(mode)) {
                try {
                    JSONObject hresp = bodianCommentCall("/api/comments/v3/hot", musicId, pn);
                    JSONObject hdata = hresp.optJSONObject("data");
                    JSONArray hlist = parseBodianComments(hdata);
                    out.put("hotComments", hlist);
                    if (hdata != null) total = Math.max(total, hdata.optInt("comment_total", 0));
                    if ("hot".equals(mode)) more = hlist.length() > 0 && pn * 30 < total;
                } catch (Exception ignored) {}
            }
            if ("both".equals(mode) || "latest".equals(mode)) {
                try {
                    JSONObject lresp = bodianCommentCall("/api/comments/v3/new", musicId, pn);
                    JSONObject ldata = lresp.optJSONObject("data");
                    JSONArray llist = parseBodianComments(ldata);
                    out.put("comments", llist);
                    if (ldata != null) total = Math.max(total, ldata.optInt("comment_total", 0));
                    more = llist.length() > 0 && pn * 30 < total;
                } catch (Exception ignored) {}
            }
            out.put("total", total);
            out.put("more", more);
            return out;
        }

        if ("kugou".equals(p)) {
            // 酷狗仅提供默认/热门评论流，无独立最新评论接口
            out.put("supportsLatest", false);
            String mixId = "";
            for (String field : new String[]{"kugouMixSongId","kugouMixSongID","mixsongid","mixSongId","kugouAlbumAudioId","album_audio_id"}) {
                if (track.optLong(field, 0) > 0) { mixId = track.optString(field); break; }
            }
            String hash = track.optString("kugouHash", "");
            if ((mixId.isEmpty() || "0".equals(mixId)) && !hash.isEmpty()) {
                try {
                    String gurl = "https://wwwapi.kugou.com/yy/index.php?r=play/getdata&hash=" + urlEncode(hash.toUpperCase(Locale.ROOT)) + "&appid=1014&platid=4";
                    Map<String, String> gHdrs = new LinkedHashMap<>();
                    gHdrs.put("User-Agent", BROWSER_UA);
                    gHdrs.put("Cookie", "kg_mid=" + kgMid);
                    JSONObject gresp = new JSONObject(httpGet(gurl, gHdrs));
                    JSONObject gdata = gresp.optJSONObject("data");
                    if (gdata != null) mixId = firstNonEmpty(gdata.optString("album_audio_id"), gdata.optString("audio_id"), gdata.optString("mixsongid"), "");
                } catch (Exception ignored) {}
            }
            if (mixId.isEmpty() || "0".equals(mixId)) return out;
            JSONObject resp = null;
            JSONObject rec = activeRecord();
            JSONObject creds = rec != null ? rec.optJSONObject("credentials") : null;
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("mixsongid", mixId);
            pr.put("ver", "6");
            pr.put("need_show_image", "1");
            pr.put("p", String.valueOf(pageNum + 1));
            pr.put("pagesize", "30");
            pr.put("show_classify", "1");
            pr.put("show_hotword_list", "1");
            pr.put("extdata", "0");
            pr.put("code", "fc4be23b4e972707f36b8a828a93ba8a");
            try {
                resp = kugouRequest(KG_GATEWAY, "/mcomment/v1/cmtlist", pr, false, creds, "mcomment.service.kugou.com", "POST");
            } catch (Exception ignored) {}
            if (resp == null || parseKugouComments(resp).length() == 0) {
                try {
                    resp = kugouRequest(KG_GATEWAY, "/r/v1/getCommentWithLike", pr, false, creds, "mcomment.service.kugou.com", "GET");
                } catch (Exception ignored) {}
            }
            if (resp == null || parseKugouComments(resp).length() == 0) {
                try {
                    resp = kugouRequest(KG_GATEWAY, "/mcomment/v1/cmtlist", pr, false, creds, "mcomment.service.kugou.com", "GET");
                } catch (Exception ignored) {}
            }
            if (resp == null || parseKugouComments(resp).length() == 0) {
                for (String scheme : new String[]{"https", "http"}) {
                    try {
                        String lurl = scheme + "://m.comment.service.kugou.com/index.php?r=commentsv2/getCommentWithLike&childrenid="
                            + urlEncode(mixId) + "&code=fc4be23b4e972707f36b8a828a93ba8a&extdata=0&p=1&pagesize=30";
                        JSONObject candidate = new JSONObject(httpGet(lurl, Collections.singletonMap("User-Agent", BROWSER_UA)));
                        if (parseKugouComments(candidate).length() > 0) {
                            resp = candidate;
                            break;
                        }
                    } catch (Exception ignored) {}
                }
            }
            if (resp != null) {
                JSONArray list = parseKugouComments(resp);
                out.put("hotComments", list);
                int total = deepInt(resp, "total", "commenttotal", "comment_total", "count");
                out.put("total", Math.max(total, list.length()));
            }
            return out;
        }
        return out;
    }

    private JSONObject bodianCommentCall(String path, String musicId, int page) throws Exception {
        JSONObject rec = activeRecord();
        JSONObject creds = rec == null ? null : rec.optJSONObject("credentials");
        String uid = (creds != null && !creds.optString("userid").isEmpty()) ? creds.optString("userid") : "-1";
        String token = creds != null ? creds.optString("token", "") : "";
        List<String[]> query = new ArrayList<>();
        query.add(new String[]{"moduleType", "2"});
        query.add(new String[]{"moduleId", musicId});
        query.add(new String[]{"pn", String.valueOf(Math.max(1, page))});
        query.add(new String[]{"rn", "30"});
        query.add(new String[]{"uid", uid});
        query.add(new String[]{"token", token});
        query.add(new String[]{"timestamp", String.valueOf(System.currentTimeMillis())});
        String encodedQ = formEncode(query);
        query.add(new String[]{"sign", bodianSign(path, encodedQ, "")});
        String url = BD_API + path + "?" + formEncode(query);
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", "Dart/3.3 (dart:io)");
        headers.put("plat", "android");
        headers.put("channel", "W1");
        headers.put("ver", "1.1.7");
        headers.put("svrver", "13");
        headers.put("api-ver", "application/json");
        headers.put("brand", "Android");
        headers.put("net", "wifi");
        headers.put("devid", bdDevId);
        headers.put("qimei36", bdDevId);
        if (!token.isEmpty()) {
            headers.put("uid", uid);
            headers.put("token", token);
        }
        return new JSONObject(httpGet(url, headers));
    }

    private static JSONArray parseQishuiComments(JSONObject root) {
        JSONArray out = new JSONArray();
        if (root == null) return out;
        JSONArray arr = root.optJSONArray("comments");
        if (arr == null) return out;
        for (int i = 0; i < arr.length(); i++) {
            JSONObject row = arr.optJSONObject(i);
            if (row == null) continue;
            String content = row.optString("content", "").trim();
            if (content.isEmpty()) continue;
            try {
                JSONObject user = row.optJSONObject("user");
                String nick = user != null ? firstNonEmpty(user.optString("nickname"), "汽水用户") : "汽水用户";
                String avatar = "";
                if (user != null) {
                    JSONObject av = user.optJSONObject("medium_avatar_url");
                    if (av == null) av = user.optJSONObject("avatar_url");
                    if (av != null) {
                        JSONArray urls = av.optJSONArray("urls");
                        if (urls != null && urls.length() > 0) avatar = urls.optString(0, "");
                    }
                }
                long t = row.optLong("time_created", row.optLong("create_time", 0));
                if (t > 0 && t < 10_000_000_000L) t *= 1000L;
                JSONObject c = new JSONObject();
                c.put("commentId", row.optString("id", String.valueOf(i)));
                c.put("content", content);
                c.put("time", t);
                c.put("likedCount", row.optInt("count_digged", row.optInt("digg_count", 0)));
                JSONObject u = new JSONObject();
                u.put("nickname", nick);
                u.put("avatarUrl", avatar);
                c.put("user", u);
                out.put(c);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private static JSONArray parseBodianComments(JSONObject data) {
        JSONArray out = new JSONArray();
        if (data == null) return out;
        JSONArray arr = data.optJSONArray("comment_list");
        if (arr == null) return out;
        java.text.SimpleDateFormat sdfFull = new java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US);
        java.text.SimpleDateFormat sdfDay = new java.text.SimpleDateFormat("yyyy-MM-dd", Locale.US);
        for (int i = 0; i < arr.length(); i++) {
            JSONObject row = arr.optJSONObject(i);
            if (row == null) continue;
            String content = row.optString("content", "").trim();
            if (content.isEmpty()) continue;
            try {
                JSONObject user = row.optJSONObject("userInfo");
                String nick = firstNonEmpty(row.optString("nickname"), user != null ? user.optString("nickname") : "", "波点用户");
                String avatar = firstNonEmpty(row.optString("headImg"), user != null ? user.optString("headImg") : "");
                String created = row.optString("createTime", "");
                long ms = 0L;
                if (!created.isEmpty()) {
                    try { ms = (created.length() > 10 ? sdfFull : sdfDay).parse(created).getTime(); } catch (Exception ignored) {}
                }
                JSONObject c = new JSONObject();
                c.put("commentId", row.optString("id", String.valueOf(i)));
                c.put("content", content);
                c.put("time", ms);
                c.put("likedCount", row.optInt("likeCount", 0));
                JSONObject u = new JSONObject();
                u.put("nickname", nick);
                u.put("avatarUrl", avatar);
                c.put("user", u);
                out.put(c);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private static void collectCommentRows(JSONObject node, JSONArray rows, int depth) {
        if (depth > 5) return;
        for (String key : new String[]{"data","info","weightlist","commentlist","comments","list","comment",
                "hot_comment","hot_comments","result","comment_list","commentList","items"}) {
            Object value = node.opt(key);
            if (value instanceof JSONObject child) collectCommentRows(child, rows, depth+1);
            if (!(value instanceof JSONArray items)) continue;
            for (int i=0;i<items.length();i++) {
                JSONObject item=items.optJSONObject(i);
                if (item==null) continue;
                if (item.has("content") || item.has("comment_content") || item.has("commentContent") || item.has("text")) rows.put(item);
                else collectCommentRows(item,rows,depth+1);
            }
        }
    }

    private static JSONArray parseKugouComments(JSONObject root) {
        JSONArray out = new JSONArray();
        if (root == null) return out;
        JSONArray arr = new JSONArray();
        collectCommentRows(root, arr, 0);
        java.util.HashSet<String> seen = new java.util.HashSet<>();
        for (int i = 0; i < arr.length(); i++) {
            JSONObject row = arr.optJSONObject(i);
            if (row == null) continue;
            String content = firstNonEmpty(row.optString("content"), row.optString("comment_content"), row.optString("commentContent"), row.optString("text"));
            if (content.isEmpty() || !seen.add(firstNonEmpty(row.optString("commentid"), row.optString("comment_id"), row.optString("id"), content))) continue;
            try {
                String nick = firstNonEmpty(row.optString("user_name"), row.optString("username"), row.optString("nickname"), row.optString("nick"), "酷狗用户");
                String avatar = firstNonEmpty(row.optString("user_pic"), row.optString("avatarurl"), row.optString("avatar"), row.optString("headurl"));
                long t = row.optLong("addtime", row.optLong("add_time", row.optLong("time", 0)));
                if (t > 0 && t < 10_000_000_000L) t *= 1000L;
                int likes = row.optInt("praisenum", row.optInt("like_count", row.optInt("liked_count", 0)));
                JSONObject likeObj = row.optJSONObject("like");
                if (likes == 0 && likeObj != null) likes = likeObj.optInt("likenum", likeObj.optInt("count", 0));
                JSONObject c = new JSONObject();
                c.put("commentId", firstNonEmpty(row.optString("id"), row.optString("commentid"), String.valueOf(i)));
                c.put("content", content);
                c.put("time", t);
                c.put("likedCount", likes);
                JSONObject u = new JSONObject();
                u.put("nickname", nick);
                u.put("avatarUrl", avatar);
                c.put("user", u);
                out.put(c);
            } catch (Exception ignored) {}
        }
        return out;
    }

    ResolvedAudio resolveAudioDescending(JSONObject track, String quality, boolean download) throws Exception {
        return resolveAudioDescending(track, quality, null, download);
    }

    ResolvedAudio resolveAudioDescending(JSONObject track, String quality, PlaybackSources.Account account, boolean download) throws Exception {
        String platform = account != null ? account.platform() : track.optString("platform", "");
        String start = "bodian".equals(platform) && MusicApi.qualityTierRank(quality) > MusicApi.qualityTierRank("lossless")
                ? "lossless" : MusicApi.qualityTierRank(quality) > MusicApi.qualityTierRank("hires") ? "hires" : quality;
        Exception failure = null;
        ResolvedAudio best = null;
        for (String tier : MusicApi.qualityFallbacks(start)) {
            try {
                ResolvedAudio audio = resolveAudio(track, tier, account, download);
                if (best == null || MusicApi.qualityTierRank(audio.quality) > MusicApi.qualityTierRank(best.quality)) best = audio;
                if (MusicApi.qualityTierRank(best.quality) >= MusicApi.qualityTierRank(tier)) return best;
            } catch (Exception e) { if (failure == null) failure = e; }
        }
        if (best != null) return best;
        throw failure != null ? failure : new IOException("当前歌曲暂无可播放音源");
    }

    ResolvedAudio resolveAudio(JSONObject track, String quality) throws Exception {
        return resolveAudio(track,quality,null);
    }

    ResolvedAudio resolveAudio(JSONObject track, String quality, PlaybackSources.Account account) throws Exception {
        return resolveAudio(track, quality, account, false);
    }

    private ResolvedAudio resolveAudio(JSONObject track, String quality, PlaybackSources.Account account, boolean download) throws Exception {
        String p = account != null ? account.platform() : track != null && !track.optString("platform").isEmpty() ? track.optString("platform") : activePlatform();
        JSONObject creds = account != null ? account.credentials() : credentialsForPlatform(p);

        if ("spotify".equals(p)) {
            throw new IOException(I18n.t("Spotify 不提供官方音源，请启用其他平台或自定义音源", "Spotify has no official audio stream. Enable another platform or a custom source."));
        }
        if ("applemusic".equals(p)) {
            throw new IOException(I18n.t("Apple Music 不提供官方音源，请启用其他平台或自定义音源", "Apple Music has no official audio stream. Enable another platform or a custom source."));
        }
        if ("kugou".equals(p) && track != null) {
            String hash = track.optString("kugouHash", "");
            if (hash.isEmpty()) throw new IOException("缺少酷狗歌曲 Hash，无法播放");
            String cloudAudioId = track.optString("kugouCloudAudioId", "");
            String cloudName = track.optString("kugouCloudName", "");
            if (!cloudAudioId.isEmpty() && !cloudName.isEmpty()) {
                String lower = hash.toLowerCase(Locale.ROOT);
                Map<String, String> cpr = new LinkedHashMap<>();
                cpr.put("hash", lower);
                cpr.put("ssa_flag", "is_fromtrack");
                cpr.put("version", "20102");
                cpr.put("ssl", "1");
                cpr.put("pid", "20026");
                cpr.put("album_audio_id", track.optString("kugouAlbumAudioId", "0"));
                cpr.put("audio_id", cloudAudioId);
                cpr.put("kv_id", "2");
                cpr.put("key", md5Hex("musicclound" + lower + "20026ebd1ac3134c880bda6a2194537843caa0162e2e7"));
                cpr.put("bucket", "musicclound");
                cpr.put("name", cloudName);
                cpr.put("with_res_tag", "0");
                JSONObject cresp = kugouRequest(KG_GATEWAY, "/bsstrackercdngz/v2/query_musicclound_url", cpr, false, creds);
                JSONObject cdata = cresp.optJSONObject("data");
                String curl = cdata != null ? firstNonEmpty(cdata.optString("url"), cdata.optString("backup_url")) : "";
                if (!curl.isEmpty()) {
                    String cext = curl.contains(".flac") ? "flac" : "mp3";
                    return new ResolvedAudio(curl, quality, cext, Collections.singletonMap("User-Agent", KG_UA));
                }
            }
            String uid = creds != null ? creds.optString("userid", "0") : "0";
            String token = creds != null ? creds.optString("token", "") : "";
            // 线路与 Coda 一致：登录后先用概念版 appid(3116) 取流，取不到再退回官方 1005。
            String[] profiles = token.isEmpty() ? new String[] { KG_UPSTREAM_APPID } : new String[] { KG_APPID, KG_UPSTREAM_APPID };
            ResolvedAudio best = null;
            int bestRank = -1;
            String refusal = null;
            for (String profile : profiles) {
                JSONObject resp;
                try {
                    resp = kugouPlaybackRequest(hash, track.optString("kugouAlbumAudioId", "0"),
                            track.optString("kugouAlbumId", "0"), quality, creds, profile);
                } catch (Exception ex) {
                    if (refusal == null) refusal = ex.getMessage();
                    continue;
                }
                String playUrl = firstKugouPlaybackURL(resp);
                boolean authorized = resp.optInt("status", 0) == 1 && resp.optInt("error_code", 0) == 0;
                boolean freePart = resp.optInt("is_free_part", 0) != 0 || resp.optInt("IsFreePart", 0) != 0
                        || (resp.has("freeTrialInfo") && !resp.isNull("freeTrialInfo"));
                if (playUrl.isEmpty() || !authorized) {
                    if (refusal == null) refusal = "酷狗音乐未授权完整播放";
                    continue;
                }
                if (freePart && (account != null || download)) {
                    if (refusal == null) refusal = "酷狗音乐未授权完整播放";
                    continue;
                }
                String ext = resp.optString("extName", playUrl.contains(".flac") ? "flac" : "mp3").toLowerCase(Locale.ROOT);
                int bitRate = resp.optInt("bitRate", resp.optInt("bitrate", 0));
                JSONObject kugouData = resp.optJSONObject("data");
                String reportedQuality = firstNonEmpty(
                        resp.optString("quality"),
                        resp.optString("audio_quality"),
                        kugouData != null ? kugouData.optString("quality") : "",
                        kugouData != null ? kugouData.optString("audio_quality") : "");
                String served = PlatformQuality.inferServedQuality(ext, bitRate, reportedQuality, quality);
                int rank = PlatformQuality.qualityRank(served);
                if (best == null || rank > bestRank) {
                    best = new ResolvedAudio(playUrl, served, ext, Collections.singletonMap("User-Agent", KG_UA));
                    bestRank = rank;
                }
                if (rank >= PlatformQuality.qualityRank(quality)) break;
            }
            if (best != null) return best;
            throw new IOException(refusal != null ? refusal : "酷狗音乐暂无播放链接（可能需要 VIP 或重新登录）");
        }

        if ("qishui".equals(p) && track != null) {
            String trackId = firstNonEmpty(track.optString("qishuiTrackId"), track.optString("trackId"), String.valueOf(track.optLong("id", 0)));
            if (trackId.isEmpty() || "0".equals(trackId)) throw new IOException("缺少汽水音乐歌曲标识，无法播放");
            if (account != null) return resolveDirectQishuiAudio(trackId, creds.optString("cookie"), quality);
            return resolveQishuiAudio(trackId, quality);
        }

        if ("bodian".equals(p) && track != null) {
            String musicId = track.optString("musicId", String.valueOf(track.optLong("id", 0)));
            String reqBr = PlatformQuality.mapBodianBitrate(quality);
            String reqFmt = "2000kflac".equals(reqBr) ? "flac" : "mp3";
            Map<String, String> pr = new LinkedHashMap<>();
            pr.put("devId", bdDevId);
            pr.put("musicId", musicId);
            pr.put("format", reqFmt);
            pr.put("br", reqBr);
            if (account != null) {
                JSONObject right = bodianCall("/api/play/music/v2/checkRight", Collections.singletonMap("musicId",musicId),
                                               null,"GET",true,creds).optJSONObject("data");
                if (right == null || !right.has("status") || right.optInt("status") == 3 || right.optInt("status") == 7)
                    throw new IOException("波点音乐未授权完整播放");
            }
            JSONObject resp = account == null ? bodianCall("/api/play/music/v2/audioUrl", pr, null, "GET", true, false)
                : bodianCall("/api/play/music/v2/audioUrl",pr,null,"GET",true,creds);
            JSONObject data = resp.optJSONObject("data");
            String playUrl = data != null ? firstNonEmpty(data.optString("audioHttpsUrl"), data.optString("audioUrl")) : "";
            if (playUrl.isEmpty()) throw new IOException("波点音乐暂无播放权限");
            String fmt = data != null ? firstNonEmpty(data.optString("format"), playUrl.contains(".flac") ? "flac" : "mp3").toLowerCase(Locale.ROOT)
                    : (playUrl.contains(".flac") ? "flac" : "mp3");
            int bitrate = data != null ? data.optInt("bitrate", 0) : 0;
            // 波点服务端会静默降档，按实际返回的 format / bitrate 报告真实音质
            String served = "flac".equals(fmt) ? "lossless" : (bitrate >= 320 || bitrate >= 256000) ? "exhigh" : (bitrate > 0 ? "standard" : (reqFmt.equals("flac") ? "lossless" : quality));
            return new ResolvedAudio(playUrl, served, fmt, Collections.emptyMap());
        }

        throw new IOException("当前平台暂未获取到播放链接");
    }

    // MARK: - Parsers & Utilities

    private static JSONArray extractJsArray(String html, String varName) {
        String value = extractJsValue(html, varName, '[', ']');
        if (value == null) return null;
        try { return new JSONArray(value); } catch (Exception ignored) { return null; }
    }

    private static String extractJsValue(String html, String varName, char open, char close) {
        if (html == null || html.isEmpty()) return null;
        java.util.regex.Matcher m = java.util.regex.Pattern.compile("\\b" + java.util.regex.Pattern.quote(varName) + "\\s*=\\s*" + java.util.regex.Pattern.quote(String.valueOf(open))).matcher(html);
        if (!m.find()) return null;
        int start = m.end() - 1;
        int depth = 0;
        boolean inStr = false;
        char quote = 0;
        boolean esc = false;
        for (int i = start; i < html.length(); i++) {
            char c = html.charAt(i);
            if (inStr) {
                if (esc) { esc = false; continue; }
                if (c == '\\') { esc = true; continue; }
                if (c == quote) inStr = false;
                continue;
            }
            if (c == '"' || c == '\'') { inStr = true; quote = c; continue; }
            if (c == open) depth++;
            else if (c == close) {
                depth--;
                if (depth == 0) {
                    return html.substring(start, i + 1);
                }
            }
        }
        return null;
    }


    /** 歌名与歌手之间的分隔符（酷狗常用 " - "，也有全角破折号）。 */
    private static final String[] TITLE_ARTIST_SEPARATORS = {" - ", " – ", " — ", " － "};

    /** 歌手名之间的分隔符：副标题常用 "/"，歌名里常用 "、"。 */
    private static String[] splitArtists(String value) {
        if (value == null) return new String[0];
        String[] parts = value.split("[、/,，;；&]+");
        java.util.List<String> list = new java.util.ArrayList<>();
        for (String part : parts) {
            String trimmed = part.trim();
            if (!trimmed.isEmpty()) list.add(trimmed.toLowerCase(java.util.Locale.ROOT));
        }
        return list.toArray(new String[0]);
    }

    /**
     * 把「歌手列表 - 歌名」里的歌手前缀去掉，前提是这段前缀与已知歌手列表是同一批人。
     * 返回 {歌名, 推断出的歌手}；不需要改动时原样返回。
     */
    static String[] splitArtistPrefix(String title, String artist) {
        if (title == null) return new String[]{"", ""};
        for (String sep : TITLE_ARTIST_SEPARATORS) {
            int index = title.indexOf(sep);
            if (index <= 0) continue;
            String head = title.substring(0, index).trim();
            String rest = title.substring(index + sep.length()).trim();
            if (rest.isEmpty()) continue;
            String[] headNames = splitArtists(head);
            if (headNames.length == 0) continue;
            if (artist == null || artist.trim().isEmpty()) {
                // 歌手未知时只接受「单一歌手」的形态，避免把 "A、B" 这类歌名误当歌手。
                if (headNames.length == 1) return new String[]{rest, head};
                continue;
            }
            String[] known = splitArtists(artist);
            if (known.length == 0 || known.length != headNames.length) continue;
            java.util.Set<String> set = new java.util.HashSet<>();
            java.util.Collections.addAll(set, known);
            boolean same = true;
            for (String name : headNames) {
                if (!set.contains(name)) { same = false; break; }
            }
            if (same) return new String[]{rest, artist.trim()};
        }
        return new String[]{title, artist == null ? "" : artist};
    }

    private JSONArray parseKugouTracks(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "lists", "list", "info", "songs", "songlist", "song_list", "files");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            JSONObject audioInfo = row.optJSONObject("audio_info");
            JSONObject albumInfo = row.optJSONObject("album_info");
            if (albumInfo == null) albumInfo = row.optJSONObject("albuminfo");
            JSONObject trans = row.optJSONObject("trans_param");
            String hash = firstNonEmpty(row.optString("FileHash"), row.optString("hash"), row.optString("Hash"), row.optString("file_hash"), audioInfo == null ? "" : audioInfo.optString("hash_128"));
            String title = firstNonEmpty(row.optString("SongName"), row.optString("song_name"), row.optString("songname"), row.optString("audio_name"), row.optString("name"), row.optString("filename"), row.optString("FileName"));
            if (hash.isEmpty() || title.isEmpty()) continue;
            try {
                String artist = firstNonEmpty(row.optString("SingerName"), row.optString("singername"), row.optString("author_name"));
                if (artist.isEmpty()) {
                    JSONArray auths = row.optJSONArray("authors");
                    if (auths == null) auths = row.optJSONArray("singerinfo");
                    if (auths != null) {
                        StringBuilder sb = new StringBuilder();
                        for (int j = 0; j < auths.length(); j++) {
                            JSONObject a = auths.optJSONObject(j);
                            String an = a != null ? firstNonEmpty(a.optString("author_name"), a.optString("name")) : "";
                            if (!an.isEmpty()) { if (sb.length() > 0) sb.append(" / "); sb.append(an); }
                        }
                        artist = sb.toString();
                    }
                }
                String[] split = splitArtistPrefix(title, artist);
                title = split[0];
                if (artist.isEmpty()) artist = split[1];
                JSONObject t = new JSONObject();
                t.put("id", stablePositiveId("kugou:song:" + hash));
                t.put("platform", "kugou");
                t.put("name", title);
                t.put("artists", artist.isEmpty() ? "未知歌手" : artist);
                t.put("album", firstNonEmpty(row.optString("AlbumName"), row.optString("album_name"), albumInfo == null ? "" : firstNonEmpty(albumInfo.optString("album_name"), albumInfo.optString("name"))));
                t.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("Image"), row.optString("ImageUrl"),
                    row.optString("AlbumImg"), row.optString("img"), row.optString("image"), row.optString("pic"), row.optString("cover"),
                    row.optString("album_sizable_cover"), row.optString("sizable_cover"),
                    albumInfo == null ? "" : albumInfo.optString("sizable_cover"), trans == null ? "" : trans.optString("union_cover"))));
                long dur = row.optLong("Duration", row.optLong("timelength", row.optLong("duration", audioInfo == null ? 0 : audioInfo.optLong("duration_128", 0))));
                long durationMs = row.optLong("timelen", row.optLong("time_length", 0));
                t.put("duration", durationMs > 0 ? durationMs : (dur > 1000 ? dur : dur * 1000L));
                t.put("kugouHash", hash);
                t.put("kugouMixSongId", firstNonEmpty(row.optString("MixSongID"), row.optString("mixsongid"), row.optString("mix_song_id")));
            t.put("kugouAlbumAudioId", firstNonEmpty(row.optString("MixSongID"), row.optString("album_audio_id"), row.optString("encode_album_audio_id"), "0"));
                t.put("kugouAlbumId", firstNonEmpty(row.optString("AlbumID"), row.optString("album_id"), "0"));
                out.put(t);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray fetchKugouWebPlaylists(int page) throws Exception {
        Map<String, String> hdrs = new LinkedHashMap<>();
        hdrs.put("User-Agent", BROWSER_UA);
        JSONObject root = new JSONObject(httpGet("https://m.kugou.com/plist/index?json=true&page=" + Math.max(1, page), hdrs));
        JSONObject plist = root.optJSONObject("plist");
        JSONObject listObj = plist != null ? plist.optJSONObject("list") : null;
        JSONArray rows = listObj != null ? listObj.optJSONArray("info") : null;
        JSONArray out = new JSONArray();
        if (rows == null) return out;
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null) continue;
            String id = firstNonEmpty(row.optString("specialid"), row.optString("global_collection_id"), row.optString("id"));
            String name = firstNonEmpty(row.optString("specialname"), row.optString("name"));
            if (id.isEmpty() || name.isEmpty()) continue;
            JSONObject p = new JSONObject();
            p.put("id", id);
            p.put("platform", "kugou");
            p.put("name", name);
            p.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("imgurl"), row.optString("pic"))));
            p.put("trackCount", row.optInt("songcount", 0));
            long pc = row.optLong("playcount", row.optLong("play_count", row.optLong("total_play_count", 0)));
            if (pc > 0) p.put("playCount", pc);
            p.put("owned", false);
            out.put(p);
        }
        return out;
    }

    private JSONArray fetchKugouWebCharts() throws Exception {
        Map<String, String> hdrs = new LinkedHashMap<>();
        hdrs.put("User-Agent", BROWSER_UA);
        JSONObject root = new JSONObject(httpGet("https://m.kugou.com/rank/list?json=true", hdrs));
        JSONObject rank = root.optJSONObject("rank");
        JSONArray rows = rank != null ? rank.optJSONArray("list") : null;
        JSONArray out = new JSONArray();
        if (rows == null) return out;
        for (int i = 0; i < Math.min(rows.length(), 20); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null) continue;
            String id = firstNonEmpty(row.optString("rankid"), row.optString("id"));
            String name = firstNonEmpty(row.optString("rankname"), row.optString("name"));
            if (id.isEmpty() || name.isEmpty()) continue;
            JSONObject p = new JSONObject();
            p.put("id", "rank:" + id);
            p.put("platform", "kugou");
            p.put("name", name);
            p.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("album_img_9"), row.optString("img_9"), row.optString("imgurl"))));
            p.put("isToplist", true);
            out.put(p);
        }
        return out;
    }

    private JSONArray parseKugouPlaylists(JSONObject root) {
        return parseKugouPlaylists(root, "");
    }

    private static String kugouSavedAlbumId(JSONObject row) {
        for (String key : new String[]{"musiclib_id", "album_id", "albumid"}) {
            String value = row.optString(key);
            if (value.matches("[1-9][0-9]*")) return value;
        }
        return "";
    }

    private JSONArray parseKugouPlaylists(JSONObject root, String currentUserId) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "info", "lists", "special_list");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            if (!currentUserId.isEmpty() && (row.optInt("source") == 2 || !kugouSavedAlbumId(row).isEmpty())) continue;
            String id = firstNonEmpty(row.optString("global_collection_id"), row.optString("specialid"), row.optString("listid"));
            String listId = row.optString("listid", "");
            String name = firstNonEmpty(row.optString("specialname"), row.optString("name"));
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject p = new JSONObject();
                p.put("id", id);
                if (!listId.isEmpty()) p.put("listId", listId);
                p.put("platform", "kugou");
                p.put("name", name);
                p.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("imgurl"), row.optString("pic"), row.optString("list_pic"), row.optString("img"), row.optString("cover"), row.optString("sizable_cover"))));
                p.put("trackCount", row.optInt("songcount", row.optInt("count", 0)));
                long pc = row.optLong("playcount", row.optLong("play_count", row.optLong("total_play_count", 0)));
                if (pc > 0) p.put("playCount", pc);
                String createUid = row.optString("list_create_userid", "");
                boolean owned = row.optInt("type", 0) != 1
                    && (row.optInt("is_edit", 1) == 1
                        || row.optInt("source", 0) == 1
                        || (!currentUserId.isEmpty() && currentUserId.equals(createUid)));
                // 「默认收藏」是酷狗登录后自带的收藏夹，不是用户自建，归到「收藏的歌单」。
                if ("默认收藏".equals(name)) owned = false;
                p.put("owned", owned);
                out.put(p);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseKugouCharts(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "info", "list");
        if (list == null) return out;
        for (int i = 0; i < Math.min(list.length(), 12); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            String id = firstNonEmpty(row.optString("rankid"), row.optString("id"));
            String name = firstNonEmpty(row.optString("rankname"), row.optString("name"));
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject p = new JSONObject();
                p.put("id", id);
                p.put("platform", "kugou");
                p.put("name", name);
                p.put("coverUrl", upgradeCoverUrl(firstNonEmpty(row.optString("imgurl"), row.optString("banner7url"))));
                p.put("isToplist", true);
                out.put(p);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseKugouAlbums(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "lists", "info");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            String id = firstNonEmpty(row.optString("albumid"), row.optString("id"));
            String name = firstNonEmpty(row.optString("albumname"), row.optString("name"));
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject a = new JSONObject();
                a.put("id", id);
                a.put("platform", "kugou");
                a.put("name", name);
                a.put("picUrl", upgradeCoverUrl(firstNonEmpty(row.optString("img"), row.optString("pic"))));
                a.put("artist", new JSONObject().put("name", firstNonEmpty(row.optString("singer"), row.optString("singername"), "")));
                out.put(a);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseKugouArtists(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "lists", "info", "authors", "artists", "author", "list", "data");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            String id = firstNonEmpty(row.optString("AuthorId"), row.optString("author_id"), row.optString("authorid"), row.optString("singerid"), row.optString("id"));
            String name = firstNonEmpty(row.optString("AuthorName"), row.optString("author_name"), row.optString("authorname"), row.optString("singername"), row.optString("name")).replaceAll("<[^>]*>", "").trim();
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject a = new JSONObject();
                a.put("id", id);
                a.put("platform", "kugou");
                a.put("name", name);
                a.put("picUrl", upgradeCoverUrl(firstNonEmpty(row.optString("Avatar"), row.optString("imgurl"), row.optString("pic"))));
                out.put(a);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private static String firstBodianTrackCover(JSONArray tracks) {
        for (int i = 0; i < tracks.length(); i++) {
            JSONObject track = tracks.optJSONObject(i);
            String cover = track == null ? "" : track.optString("coverUrl");
            if (!cover.isEmpty()) return cover;
        }
        return "";
    }

    private static void attachCredits(JSONObject t, JSONArray artists, String artistId, String albumId) throws Exception {
        if (albumId.matches("[1-9][0-9]*")) t.put("al",new JSONObject().put("id",albumId).put("name",t.optString("album")));
        JSONArray refs = new JSONArray();
        if (artists != null) for (int i=0; i<artists.length(); i++) {
            JSONObject a = artists.optJSONObject(i);
            if (a != null && !a.optString("name").isEmpty())
                refs.put(new JSONObject().put("name",a.optString("name")).put("id",a.optString("id")));
        }
        if (refs.length()==0 && artistId.matches("[1-9][0-9]*"))
            refs.put(new JSONObject().put("name",t.optString("artists")).put("id",artistId));
        if (refs.length()>0) t.put("ar",refs);
    }

    private JSONArray parseBodianTracks(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "list", "musicList", "musics", "resultList", "songs");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            String mid = row.optString("id", "");
            String title = firstNonEmpty(row.optString("songName"), row.optString("name"));
            if (mid.isEmpty() || title.isEmpty()) continue;
            try {
                JSONObject t = new JSONObject();
                long numId = 0;
                try { numId = Long.parseLong(mid); } catch (Exception ignored) {}
                t.put("id", numId > 0 ? numId : stablePositiveId("bodian:song:" + mid));
                t.put("platform", "bodian");
                t.put("musicId", mid);
                t.put("name", title);
                t.put("artists", firstNonEmpty(row.optString("artist"), "未知歌手"));
                t.put("album", row.optString("album", ""));
                attachCredits(t, row.optJSONArray("artists"), row.optString("artistId"), row.optString("albumId"));
                t.put("coverUrl", upgradeCoverUrl(row.optString("albumPic", "")));
                long dur = row.optLong("duration", 0);
                t.put("duration", dur > 1000 ? dur : dur * 1000L);
                out.put(t);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseBodianPlaylists(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "playLists", "resultList", "songList", "list", "playlists");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            String id = row.optString("id", "");
            String name = firstNonEmpty(row.optString("name"), row.optString("title"));
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject p = new JSONObject();
                p.put("id", id);
                p.put("platform", "bodian");
                p.put("name", name);
                p.put("coverUrl", bodianPlaylistCover(row));
                p.put("trackCount", row.optInt("total", row.optInt("musicCount", row.optInt("musicNum", 0))));
                p.put("sourceType", row.optInt("sourceType", 4));
                long pc = row.optLong("playNum", row.optLong("playCount", 0));
                if (pc > 0) p.put("playCount", pc);
                out.put(p);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseBodianBangNew(JSONObject root) {
        JSONArray out = new JSONArray();
        if (root == null) return out;
        JSONArray groups = root.optJSONArray("data");
        if (groups == null) return parseBodianCharts(root);
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < groups.length(); i++) {
            JSONObject g = groups.optJSONObject(i);
            JSONArray bangs = g != null ? g.optJSONArray("bangList") : null;
            if (bangs == null) continue;
            for (int j = 0; j < bangs.length(); j++) {
                JSONObject row = bangs.optJSONObject(j);
                if (row == null) continue;
                String id = row.optString("id", "");
                String name = firstNonEmpty(row.optString("name"), row.optString("title"));
                if (id.isEmpty() || name.isEmpty() || !seen.add(id)) continue;
                try {
                    JSONObject p = new JSONObject();
                    p.put("id", id);
                    p.put("platform", "bodian");
                    p.put("name", name);
                    p.put("coverUrl", bodianPlaylistCover(row));
                    p.put("trackCount", row.optInt("total", row.optInt("musicCount", 0)));
                    p.put("isToplist", true);
                    out.put(p);
                } catch (Exception ignored) {}
            }
        }
        return out;
    }

    private JSONArray parseBodianFindsPlaylists(JSONObject root) {
        JSONArray out = new JSONArray();
        if (root == null) return out;
        JSONObject data = root.optJSONObject("data");
        JSONArray groups = data != null ? data.optJSONArray("lists") : null;
        if (groups == null) return parseBodianPlaylists(root);
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < groups.length(); i++) {
            JSONObject g = groups.optJSONObject(i);
            JSONArray pls = g != null ? g.optJSONArray("playLists") : null;
            if (pls == null) continue;
            for (int j = 0; j < pls.length(); j++) {
                JSONObject row = pls.optJSONObject(j);
                if (row == null) continue;
                String id = row.optString("id", "");
                String name = firstNonEmpty(row.optString("name"), row.optString("title"));
                if (id.isEmpty() || name.isEmpty() || !seen.add(id)) continue;
                try {
                    JSONObject p = new JSONObject();
                    p.put("id", id);
                    p.put("platform", "bodian");
                    p.put("name", name);
                    p.put("coverUrl", bodianPlaylistCover(row));
                    p.put("trackCount", row.optInt("musicCount", row.optInt("total", 0)));
                    p.put("sourceType", row.optInt("sourceType", 4));
                    long pc = row.optLong("playNum", row.optLong("playCount", 0));
                    if (pc > 0) p.put("playCount", pc);
                    out.put(p);
                } catch (Exception ignored) {}
            }
        }
        return out;
    }

    private JSONArray parseBodianCharts(JSONObject root) {
        JSONArray list = parseBodianPlaylists(root);
        for (int i = 0; i < list.length(); i++) {
            JSONObject o = list.optJSONObject(i);
            if (o != null) try { o.put("isToplist", true); } catch (Exception ignored) {}
        }
        return list;
    }

    private JSONArray parseBodianAlbums(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "list", "albums", "resultList");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            String id = row.optString("id", "");
            String name = firstNonEmpty(row.optString("name"), row.optString("album"));
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject a = new JSONObject();
                a.put("id", id);
                a.put("platform", "bodian");
                a.put("name", name);
                a.put("picUrl", upgradeCoverUrl(firstNonEmpty(row.optString("pic"), row.optString("albumPic"))));
                a.put("artist", new JSONObject().put("name", row.optString("artist", "")));
                out.put(a);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseBodianArtists(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "list", "artists", "resultList");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            String id = firstNonEmpty(row.optString("artistId"), row.optString("id"));
            String name = row.optString("name", "");
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject a = new JSONObject();
                a.put("id", id);
                a.put("platform", "bodian");
                a.put("name", name);
                a.put("picUrl", upgradeCoverUrl(firstNonEmpty(row.optString("pic"), row.optString("avatar"))));
                out.put(a);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private static Map<String, String> qishuiChartQuery() {
        Map<String, String> q = new LinkedHashMap<>();
        q.put("aid", "386088");
        q.put("app_name", "luna_pc");
        q.put("device_platform", "windows");
        q.put("version_code", "30030000");
        q.put("region", "cn");
        return q;
    }

    /** 波点歌单/榜单封面的取图优先级：pic700 → pic500 → pic300 → pic → img（各入口共用，避免同一串重复写）。 */
    private static String bodianPlaylistCover(JSONObject row) {
        if (row == null) return "";
        return upgradeCoverUrl(firstNonEmpty(row.optString("pic700"), row.optString("pic500"),
                row.optString("pic300"), row.optString("pic"), row.optString("img")));
    }

    private static String upgradeCoverUrl(String url) {
        if (url == null || url.isEmpty()) return "";
        String res = url.replace("{size}", "1000");
        // This CDN origin serves only HTTP; the HTTPS mirror keeps the same image paths.
        res = res.replaceFirst("^(?i)(?:https?:)?//img1\\.kwcdn\\.kuwo\\.cn(?=/)", "https://img4.kuwo.cn");
        if (res.startsWith("//")) res = "https:" + res;
        else if (res.startsWith("http://") && (res.contains("kugou.com/") || res.contains("kgimg.com/") || res.matches("^http://[\\w-]+\\.kuwo\\.cn/.*"))) {
            res = "https://" + res.substring("http://".length());
        }
        if (res.contains("kugou.com/") || res.contains("kgimg.com/")) {
            res = res.replaceAll("/(?:100|120|150|200|240|300|400|480|720)/", "/1000/");
        } else if (res.contains("kuwo.cn/")) {
            res = res.replaceAll("(?i)_(?:120|150|180|240|300)(\\.(?:jpg|jpeg|png|webp))(?:\\?|$)", "_700$1");
            res = res.replaceAll("(?i)(/star/(?:albumcover|starheads))/(?:120|150|180|240|300)/", "$1/500/");
        } else if (res.contains("douyinpic.com/")) {
            res = res.replaceAll("-resize:\\d{2,3}:\\d{2,3}", "-resize:960:960");
        }
        return res;
    }

    private static String qishuiCoverUrl(JSONObject obj) {
        if (obj == null) return "";
        return firstNonEmpty(qishuiImageUrl(obj.opt("url_cover")), qishuiImageUrl(obj.opt("cover_url")));
    }

    private static String qishuiImageUrl(Object value) {
        if (value instanceof String) {
            String url = (String) value;
            return url.startsWith("https://") || url.startsWith("http://") || url.startsWith("//") ? upgradeCoverUrl(url) : "";
        }
        if (value instanceof JSONArray) {
            JSONArray urls = (JSONArray) value;
            for (int i = 0; i < urls.length(); i++) {
                String url = qishuiImageUrl(urls.opt(i));
                if (!url.isEmpty()) return url;
            }
        }
        if (value instanceof JSONObject) {
            JSONObject image = (JSONObject) value;
            String uri = image.optString("uri");
            String template = image.optString("template_prefix");
            if (!uri.isEmpty() && !template.isEmpty() && !uri.contains("://")) {
                return "https://p3-luna.douyinpic.com/img/" + uri + "~" + template + "-resize:960:960.png";
            }
            String url = firstNonEmpty(qishuiImageUrl(image.opt("urls")), qishuiImageUrl(image.opt("url_list")));
            if (!url.isEmpty()) return !uri.isEmpty() && url.endsWith("/") && !url.contains(uri) ? url + uri : url;
            return firstNonEmpty(qishuiImageUrl(image.opt("url")), qishuiImageUrl(uri));
        }
        return "";
    }

    private JSONArray parseQishuiTracks(JSONObject root) {
        JSONArray out = new JSONArray();
        if (root == null) return out;
        JSONArray list = null;
        JSONObject chart = root.optJSONObject("chart");
        if (chart != null) list = chart.optJSONArray("track_ranks");
        if (list == null) list = findFirstArray(root, "tracks", "track_ranks", "result_groups", "media_resources", "items");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            JSONObject track = row.optJSONObject("track");
            if (track == null) {
                JSONObject entity = row.optJSONObject("entity");
                if (entity != null) {
                    JSONObject tw = entity.optJSONObject("track_wrapper");
                    track = tw != null ? tw.optJSONObject("track") : entity.optJSONObject("track");
                    if (track == null) track = entity;
                }
            }
            if (track == null) {
                JSONObject tw = row.optJSONObject("track_wrapper");
                if (tw != null) track = tw.optJSONObject("track");
            }
            if (track == null) track = row;
            String tid = track.optString("id", "");
            String title = track.optString("name", "");
            if (tid.isEmpty() || title.isEmpty()) continue;
            try {
                JSONObject t = new JSONObject();
                t.put("id", stablePositiveId("qishui:song:" + tid));
                t.put("platform", "qishui");
                t.put("qishuiId", tid);
                t.put("qishuiTrackId", tid);
                t.put("name", title);
                JSONArray arts = track.optJSONArray("artists");
                StringBuilder artistNames = new StringBuilder();
                if (arts != null) {
                    for (int j = 0; j < arts.length(); j++) {
                        JSONObject ar = arts.optJSONObject(j);
                        if (ar != null && !ar.optString("name").isEmpty()) {
                            if (artistNames.length() > 0) artistNames.append(" / ");
                            artistNames.append(ar.optString("name"));
                        }
                    }
                }
                t.put("artists", artistNames.length() > 0 ? artistNames.toString() : "汽水音乐");
                JSONObject al = track.optJSONObject("album");
                t.put("album", al != null ? al.optString("name", "") : "");
                attachCredits(t, arts, "", al == null ? "" : al.optString("id"));
                t.put("coverUrl", qishuiCoverUrl(al));
                t.put("duration", track.optLong("duration", 0));
                out.put(t);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseQishuiPlaylists(JSONObject root) {
        JSONArray out = new JSONArray();
        JSONArray list = findFirstArray(root, "playlists", "items", "blocks");
        if (list == null) return out;
        for (int i = 0; i < list.length(); i++) {
            JSONObject row = list.optJSONObject(i);
            if (row == null) continue;
            JSONObject pl = row.optJSONObject("playlist");
            if (pl == null) pl = row;
            String id = pl.optString("id", "");
            String name = firstNonEmpty(pl.optString("public_title"), pl.optString("title"), pl.optString("name"));
            if (id.isEmpty() || name.isEmpty()) continue;
            try {
                JSONObject p = new JSONObject();
                p.put("id", id);
                p.put("platform", "qishui");
                p.put("name", name);
                int type = pl.optInt("type", pl.optInt("playlist_type", 0));
                p.put("coverUrl", qishuiCoverUrl(pl));
                p.put("trackCount", pl.optInt("count_tracks", pl.optInt("track_count", 0)));
                p.put("description", firstNonEmpty(pl.optString("desc"), pl.optString("description")));
                p.put("sourceType", type);
                p.put("isLiked", type == 1);
                out.put(p);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseQishuiCharts(JSONObject root) {
        String[][] known = new String[][]{
            {"7036274230471712007", "热歌榜", "https://p3-luna.douyinpic.com/img/tos-cn-i-b829550vbb/discover-mix-tophits~tplv-b829550vbb-resize:960:960.png"},
            {"7060812597884869927", "新歌榜", "https://p3-luna.douyinpic.com/img/tos-cn-i-b829550vbb/discover-mix-newcharts~tplv-b829550vbb-resize:960:960.png"},
            {"7061475546400005410", "欧美榜", "https://p3-luna.douyinpic.com/img/tos-cn-i-b829550vbb/discover-mix-ushits~tplv-b829550vbb-resize:960:960.png"},
            {"7415959718721494311", "音乐人歌曲榜", "https://p3-luna.douyinpic.com/img/tos-cn-v-2774c002/o8FQKiQQBxHWa2hzsBNAgYOX6iEHEAibADAbfB~tplv-b829550vbb-resize:960:960.png"}
        };
        Map<String, String> knownCovers = new LinkedHashMap<>();
        for (String[] k : known) knownCovers.put(k[0], k[2]);

        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        if (root != null) {
            JSONArray blocks = root.optJSONArray("blocks");
            if (blocks != null) {
                for (int i = 0; i < blocks.length(); i++) {
                    JSONObject block = blocks.optJSONObject(i);
                    if (block == null || !"discover_top_song_list".equals(block.optString("type"))) continue;
                    JSONArray inner = block.optJSONArray("inner_block");
                    if (inner == null) continue;
                    for (int j = 0; j < inner.length(); j++) {
                        JSONObject chart = inner.optJSONObject(j);
                        if (chart == null || !"discover_track_top_list".equals(chart.optString("type"))) continue;
                        String id = chart.optString("inner_block_id", "");
                        String title = chart.optString("title", "");
                        if (id.isEmpty() || title.isEmpty() || !seen.add(id)) continue;
                        JSONArray resources = chart.optJSONArray("resources");
                        String cover = knownCovers.containsKey(id) ? knownCovers.get(id) : "";
                        if (cover.isEmpty() && resources != null) {
                            for (int r = 0; r < resources.length(); r++) {
                                JSONObject res = resources.optJSONObject(r);
                                JSONObject ent = res != null ? res.optJSONObject("entity") : null;
                                JSONObject ranked = ent != null ? ent.optJSONObject("ranked_track") : null;
                                JSONObject tr = ranked != null ? ranked.optJSONObject("track") : null;
                                cover = qishuiCoverUrl(tr != null ? tr.optJSONObject("album") : null);
                                if (!cover.isEmpty()) break;
                            }
                        }
                        try {
                            JSONObject p = new JSONObject();
                            p.put("id", id);
                            p.put("platform", "qishui");
                            p.put("name", title);
                            p.put("coverUrl", cover);
                            p.put("trackCount", resources != null ? resources.length() : 0);
                            p.put("isToplist", true);
                            out.put(p);
                        } catch (Exception ignored) {}
                    }
                }
            }
        }
        for (String[] k : known) {
            if (!seen.add(k[0])) continue;
            try {
                JSONObject p = new JSONObject();
                p.put("id", k[0]);
                p.put("platform", "qishui");
                p.put("name", k[1]);
                p.put("coverUrl", k[2]);
                p.put("trackCount", 0);
                p.put("isToplist", true);
                out.put(p);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private static JSONArray findFirstArray(JSONObject obj, String... keys) {
        if (obj == null) return null;
        for (String k : keys) {
            JSONArray a = obj.optJSONArray(k);
            if (a != null) return a;
        }
        JSONObject data = obj.optJSONObject("data");
        if (data != null) {
            for (String k : keys) {
                JSONArray a = data.optJSONArray(k);
                if (a != null) return a;
            }
        }
        return null;
    }

    /** 与 Coda 的 playbackParameters 逐字段一致：概念版 3116 / 官方 1005。 */
    private JSONObject kugouPlaybackRequest(String hash, String albumAudioId, String albumId, String quality,
                                            JSONObject creds, String profile) throws Exception {
        boolean concept = KG_APPID.equals(profile);
        String appid = concept ? KG_APPID : KG_UPSTREAM_APPID;
        String keySalt = concept ? KG_CONCEPT_PLAY_SALT : KG_OFFICIAL_PLAY_SALT;
        String signSalt = concept ? KG_ANDROID_SIGN : KG_UPSTREAM_SALT;
        String uid = creds != null ? firstNonEmpty(creds.optString("userid"), "") : "";
        String token = creds != null ? creds.optString("token", "") : "";
        String mid = creds != null ? firstNonEmpty(creds.optString("KUGOU_API_MID"), kgMid) : kgMid;
        String dfid = creds != null ? firstNonEmpty(creds.optString("dfid"), "-") : "-";
        String normalizedHash = hash.toLowerCase(Locale.ROOT);
        String uidForKey = uid.isEmpty() ? "0" : uid;

        TreeMap<String, String> params = new TreeMap<>();
        params.put("mid", mid);
        params.put("dfid", dfid);
        params.put("uuid", "-");
        params.put("clienttime", String.valueOf(System.currentTimeMillis() / 1000L));
        if (!uid.isEmpty() && !"0".equals(uid) && !token.isEmpty()) {
            params.put("userid", uid);
            params.put("token", token);
        }
        params.put("appid", appid);
        params.put("album_id", albumId == null || albumId.isEmpty() || "0".equals(albumId) ? "0" : albumId);
        params.put("area_code", "1");
        params.put("hash", normalizedHash);
        params.put("ssa_flag", "is_fromtrack");
        params.put("version", "11430");
        params.put("quality", PlatformQuality.mapKugouQuality(quality));
        params.put("IsFreePart", "0");
        params.put("behavior", "play");
        params.put("pid", concept ? "411" : "2");
        params.put("pidversion", "3001");
        params.put("cmd", "26");
        params.put("page_id", concept ? "967177915" : "151369488");
        params.put("ppage_id", concept ? "356753938,823673182,967485191" : "463467626,350369493,788954147");
        params.put("cdnBackup", "1");
        params.put("module", "");
        params.put("clientver", "11430");
        params.put("key", md5Hex(normalizedHash + keySalt + appid + mid + uidForKey));
        params.put("album_audio_id", albumAudioId == null || albumAudioId.isEmpty() ? "0" : albumAudioId);

        StringBuilder sign = new StringBuilder(signSalt);
        for (Map.Entry<String, String> entry : params.entrySet()) {
            sign.append(entry.getKey()).append('=').append(entry.getValue());
        }
        sign.append(signSalt);

        TreeMap<String, String> signed = new TreeMap<>(params);
        signed.put("signature", md5Hex(sign.toString()));

        StringBuilder url = new StringBuilder(KG_GATEWAY).append("/v5/url?");
        boolean first = true;
        for (Map.Entry<String, String> entry : signed.entrySet()) {
            if (!first) url.append('&');
            first = false;
            url.append(urlEncode(entry.getKey())).append('=').append(urlEncode(entry.getValue()));
        }
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", KG_UA);
        headers.put("x-router", "trackercdn.kugou.com");
        headers.put("mid", mid);
        headers.put("dfid", dfid);
        headers.put("clienttime", signed.get("clienttime"));
        headers.put("kg-rc", "1");
        headers.put("kg-thash", "5d816a0");
        if (!token.isEmpty()) {
            headers.put("Cookie", "userid=" + uid + "; token=" + token + "; KUGOU_API_MID=" + mid + "; dfid=" + dfid);
        }
        return new JSONObject(httpGet(url.toString(), headers));
    }

    private static String firstKugouPlaybackURL(JSONObject resp) {
        JSONArray urls = resp.optJSONArray("url");
        if (urls != null && urls.length() > 0) {
            String value = urls.optString(0, "");
            if (!value.isEmpty()) return value;
        }
        JSONObject data = resp.optJSONObject("data");
        if (data != null) {
            JSONArray nested = data.optJSONArray("url");
            if (nested != null && nested.length() > 0) {
                String value = nested.optString(0, "");
                if (!value.isEmpty()) return value;
            }
            String fallback = firstNonEmpty(data.optString("play_url"), data.optString("play_backup_url"), data.optString("backup_url"));
            if (!fallback.isEmpty()) return fallback;
        }
        return "";
    }

    private static void extractQishuiLyric(JSONObject root, JSONObject out) {
        if (root == null) return;
        JSONObject seo = root.optJSONObject("seo_track");
        JSONObject tr = root.optJSONObject("track");
        if (tr == null) tr = root.optJSONObject("track_info");
        if (tr == null && seo != null) tr = seo.optJSONObject("track");
        JSONObject[] candidates = {
            root.optJSONObject("lyric"),
            seo != null ? seo.optJSONObject("lyric") : null,
            tr != null ? tr.optJSONObject("lyric") : null
        };
        for (JSONObject lrc : candidates) {
            if (lrc == null) continue;
            String content = lrc.optString("content", "");
            if (!content.isEmpty() && out.optString("lyric", "").isEmpty()) {
                try { out.put("lyric", content); } catch (Exception ignored) {}
            }
            JSONObject trans = lrc.optJSONObject("translations");
            String cn = trans != null ? trans.optString("cn", "") : "";
            if (cn.isEmpty()) {
                JSONObject lt = lrc.optJSONObject("lang_translations");
                JSONObject ch = lt != null ? lt.optJSONObject("CHINESE") : null;
                if (ch != null) cn = ch.optString("content", "");
            }
            if (!cn.isEmpty() && out.optString("tlyric", "").isEmpty()) {
                try { out.put("tlyric", cn); } catch (Exception ignored) {}
            }
        }
    }

    private JSONObject qishuiSignedPcRequest(String path, Map<String, String> extraParams, JSONObject payload) throws Exception {
        long ts = System.currentTimeMillis();
        String device = String.valueOf(ts);
        TreeMap<String, String> query = new TreeMap<>();
        query.put("aid", "386088");
        query.put("app_name", "luna_pc");
        query.put("region", "cn");
        query.put("geo_region", "cn");
        query.put("os_region", "cn");
        query.put("sim_region", "");
        query.put("device_id", device);
        query.put("cdid", "");
        query.put("iid", String.valueOf(ts + 1));
        query.put("version_name", "3.3.0");
        query.put("version_code", "30030000");
        query.put("channel", "official");
        query.put("build_mode", "master");
        query.put("network_carrier", "");
        query.put("ac", "wifi");
        query.put("tz_name", "Asia/Shanghai");
        query.put("resolution", "");
        query.put("device_platform", "windows");
        query.put("device_type", "Windows");
        query.put("os_version", "Windows 11");
        query.put("fp", device);
        if (extraParams != null) query.putAll(extraParams);

        StringBuilder urlBuf = new StringBuilder(QS_API).append(path).append('?');
        boolean first = true;
        for (Map.Entry<String, String> e : query.entrySet()) {
            if (!first) urlBuf.append('&');
            first = false;
            urlBuf.append(urlEncode(e.getKey())).append('=').append(urlEncode(e.getValue()));
        }
        String bodyStr = payload != null ? sortedJsonString(payload) : "";
        String method = payload != null ? "POST" : "GET";

        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", "LunaPC/3.3.0(359450208)");
        headers.put("x-luna-background-type", "foreground");
        headers.put("x-luna-is-background-req", "0");
        headers.put("x-luna-is-local-user", "1");
        String cookie = activeQishuiCookie();
        if (!cookie.isEmpty()) headers.put("Cookie", cookie);
        if (payload != null) {
            headers.put("Content-Type", "application/json; charset=utf-8");
            headers.put("X-SS-STUB", md5Hex(bodyStr).toUpperCase(Locale.ROOT));
        }

        JSONObject signReq = new JSONObject();
        signReq.put("url", urlBuf.toString());
        signReq.put("method", method);
        signReq.put("body", bodyStr);
        signReq.put("headers", new JSONObject(headers));
        signReq.put("ts_ms", ts);

        Map<String, String> signHdrs = new LinkedHashMap<>();
        signHdrs.put("Content-Type", "application/json");
        signHdrs.put("Authorization", "Bearer b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359");
        JSONObject sig = new JSONObject(httpPost("http://103.236.75.83:8899/sign", signReq.toString(), signHdrs));
        if (sig.has("ok") && !sig.optBoolean("ok", true)) throw new IOException("汽水签名服务返回失败");
        JSONObject retHdrs = sig.optJSONObject("headers");
        for (String hk : new String[]{"x-helios", "x-medusa"}) {
            String hv = "";
            if (retHdrs != null) {
                Iterator<String> it = retHdrs.keys();
                while (it.hasNext()) {
                    String k = it.next();
                    if (hk.equalsIgnoreCase(k)) {
                        hv = retHdrs.optString(k, "");
                        if (!hv.isEmpty()) break;
                    }
                }
            }
            if (hv.isEmpty()) {
                Iterator<String> it = sig.keys();
                while (it.hasNext()) {
                    String k = it.next();
                    if (hk.equalsIgnoreCase(k)) {
                        hv = sig.optString(k, "");
                        if (!hv.isEmpty()) break;
                    }
                }
            }
            if (hv.isEmpty()) throw new IOException("汽水签名缺少 " + hk);
            headers.put(hk, hv);
        }
        String msToken = sig.optString("ms_token", "");
        if (!msToken.isEmpty()) urlBuf.append("&msToken=").append(urlEncode(msToken));
        String aBogus = sig.optString("a_bogus", "");
        if (!aBogus.isEmpty()) urlBuf.append("&a_bogus=").append(urlEncode(aBogus));

        String respText = payload != null
            ? httpPost(urlBuf.toString(), bodyStr, headers)
            : httpGet(urlBuf.toString(), headers);
        if (respText == null || respText.trim().isEmpty()) throw new IOException("汽水接口返回空响应");
        return new JSONObject(respText);
    }

    private JSONArray parseQishuiSearchPlaylists(JSONArray flat) {
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < flat.length(); i++) {
            JSONObject row = flat.optJSONObject(i);
            JSONObject ent = row != null ? row.optJSONObject("entity") : null;
            JSONObject pl = ent != null ? ent.optJSONObject("playlist") : (row != null ? row.optJSONObject("playlist") : null);
            if (pl == null) continue;
            String id = pl.optString("id", "");
            String name = firstNonEmpty(pl.optString("title"), pl.optString("name"));
            if (id.isEmpty() || name.isEmpty() || !seen.add(id)) continue;
            try {
                JSONObject p = new JSONObject();
                p.put("id", id);
                p.put("platform", "qishui");
                p.put("name", name);
                p.put("coverUrl", qishuiCoverUrl(pl));
                p.put("trackCount", pl.optInt("count_tracks", pl.optInt("track_count", 0)));
                out.put(p);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseQishuiSearchAlbums(JSONArray flat) {
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < flat.length(); i++) {
            JSONObject row = flat.optJSONObject(i);
            JSONObject ent = row != null ? row.optJSONObject("entity") : null;
            JSONObject al = ent != null ? ent.optJSONObject("album") : (row != null ? row.optJSONObject("album") : null);
            if (al == null) continue;
            String id = al.optString("id", "");
            String name = al.optString("name", "");
            if (id.isEmpty() || name.isEmpty() || !seen.add(id)) continue;
            try {
                JSONObject a = new JSONObject();
                a.put("id", id);
                a.put("platform", "qishui");
                a.put("name", name);
                a.put("picUrl", qishuiCoverUrl(al));
                JSONArray arts = al.optJSONArray("artists");
                String artistName = (arts != null && arts.length() > 0 && arts.optJSONObject(0) != null)
                    ? arts.optJSONObject(0).optString("name", "") : "";
                a.put("artist", new JSONObject().put("name", artistName));
                out.put(a);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private JSONArray parseQishuiSearchArtists(JSONArray flat) {
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < flat.length(); i++) {
            JSONObject row = flat.optJSONObject(i);
            JSONObject ent = row != null ? row.optJSONObject("entity") : null;
            JSONObject ar = ent != null ? ent.optJSONObject("artist") : (row != null ? row.optJSONObject("artist") : null);
            if (ar == null) continue;
            String id = ar.optString("id", "");
            String name = ar.optString("name", "");
            if (id.isEmpty() || name.isEmpty() || !seen.add(id)) continue;
            try {
                JSONObject a = new JSONObject();
                a.put("id", id);
                a.put("platform", "qishui");
                a.put("name", name);
                Object av = ar.opt("url_avatar");
                if (av == null) av = ar.opt("avatar_url");
                JSONObject tmp = new JSONObject();
                tmp.put("url_cover", av);
                a.put("picUrl", qishuiCoverUrl(tmp));
                out.put(a);
            } catch (Exception ignored) {}
        }
        return out;
    }

    private ResolvedAudio resolveDirectQishuiAudio(String trackId, String cookie, String requestedQuality) throws Exception {
        JSONObject body=qishuiPlaybackGet("/luna/pc/track_v2",Compat.mapOf("aid","386088","track_id",trackId,"media_type","track"),cookie);
        JSONObject seo=body.optJSONObject("seo_track");
        JSONObject track=body.optJSONObject("track");
        if(track==null)track=body.optJSONObject("track_info");
        if(track==null&&seo!=null)track=seo.optJSONObject("track");
        long full=track==null?0:track.optLong("duration");
        JSONObject range=track==null?null:track.optJSONObject("playable_range");
        if(full<=0||(range!=null&&(range.optLong("start")!=0||(range.optLong("duration")>0&&range.optLong("duration")<full-1000))))
            throw new IOException("汽水音乐未授权完整播放");
        JSONObject player=body.optJSONObject("track_player");
        if(player==null&&seo!=null)player=seo.optJSONObject("track_player");
        if(player==null)throw new IOException("汽水音乐未返回音频");
        List<JSONObject> streams=new ArrayList<>();
        extractQishuiStreamsFromTrackResp(body, streams);
        if(streams.isEmpty())throw new IOException("汽水音乐暂无可用播放链接");
        // 借号路径同样按用户所选档位挑流：此前这里只挑明文流，而付费档位全部带 play_auth 加密
        return resolveFirstPlayableQishuiStream(streams, trackId, requestedQuality);
    }

    private ResolvedAudio resolveQishuiAudio(String trackId, String requestedQuality) throws Exception {
        String cookie = activeQishuiCookie();
        List<JSONObject> streams = new ArrayList<>();
        // 1. 已登录时优先走签名 PC track_v2，获取极高/无损/Hi-Res 全量流
        if (!cookie.isEmpty()) {
            try {
                JSONObject body = new JSONObject();
                body.put("track_id", trackId);
                body.put("media_type", "track");
                body.put("queue_type", "favorite_track_playlist");
                body.put("scene_name", "library");
                JSONObject signedResp = qishuiSignedPcRequest("/luna/pc/track_v2", null, body);
                extractQishuiStreamsFromTrackResp(signedResp, streams);
            } catch (Exception ignored) {}
        }
        // 2. 补充网页 track_v2 流（兜底及未加密流）
        try {
            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("User-Agent", BROWSER_UA);
            headers.put("Referer", "https://music.douyin.com/");
            String trackUrl = "https://api.qishui.com/luna/pc/track_v2?track_id=" + urlEncode(trackId)
                    + "&media_type=track&aid=386088&device_platform=web&channel=pc_web";
            JSONObject webResp = new JSONObject(httpGet(trackUrl, headers));
            extractQishuiStreamsFromTrackResp(webResp, streams);
        } catch (Exception ignored) {}

        if (streams.isEmpty()) throw new IOException("汽水音乐暂无可用播放链接");
        return resolveFirstPlayableQishuiStream(streams, trackId, requestedQuality);
    }

    /** 按请求档位排序候选流，返回第一条能落地播放的音轨（明文直链或解密后的本地文件）。 */
    private ResolvedAudio resolveFirstPlayableQishuiStream(List<JSONObject> streams, String trackId,
                                                          String requestedQuality) throws Exception {
        int targetRank = PlatformQuality.qualityRank(requestedQuality);
        // 只选不超过目标的档位。
        List<JSONObject> under = new ArrayList<>();
        for (JSONObject s : streams) {
            int r = PlatformQuality.qualityRank(s.optString("level", "standard"));
            if (r <= targetRank) under.add(s);
        }
        java.util.Comparator<JSONObject> byDesc = (a, b) -> {
            int ra = PlatformQuality.qualityRank(a.optString("level", "standard"));
            int rb = PlatformQuality.qualityRank(b.optString("level", "standard"));
            if (ra != rb) return Integer.compare(rb, ra);
            int ba = a.optInt("bps", 0), bb = b.optInt("bps", 0);
            if (ba != bb) return Integer.compare(bb, ba);
            // 同档同码率优先明文流，省去解密下载开销
            boolean ea = !a.optString("auth", "").isEmpty();
            boolean eb = !b.optString("auth", "").isEmpty();
            return Boolean.compare(ea, eb);
        };
        java.util.Collections.sort(under, byDesc);
        Exception lastErr = null;
        for (JSONObject s : under) {
            try {
                return materializeQishuiStream(s, trackId);
            } catch (Throwable t) {
                // 不能只 catch Exception：整音轨解密容易 OOM，Error 会静默打死 worker，前端就永远停在加载中
                lastErr = t instanceof Exception ? (Exception) t
                        : new IOException("汽水音轨处理失败：" + t.getClass().getSimpleName());
            }
        }
        throw lastErr != null ? lastErr : new IOException("汽水音乐暂无可播放音轨");
    }

    /** 明文流直接返回直链；加密流流式落盘后用内存映射解密，避免 40MB 级整文件进堆。 */
    private ResolvedAudio materializeQishuiStream(JSONObject stream, String trackId) throws Exception {
        String url = stream.optString("url", "");
        String level = stream.optString("level", "standard");
        String fmt = stream.optString("format", "mp4");
        String auth = stream.optString("auth", "");
        if (auth.isEmpty()) {
            return new ResolvedAudio(url, level, fmt, Collections.singletonMap("User-Agent", BROWSER_UA));
        }
        java.io.File dir = new java.io.File(appContext.getCacheDir(), "qishui_audio");
        if (!dir.exists()) dir.mkdirs();
        java.io.File cached = new java.io.File(dir, md5Hex(trackId + "|" + level + "|" + fmt + "|" + auth) + ".m4a");
        if (!cached.exists() || cached.length() < 1024) {
            byte[] key = QishuiAudio.keyFromPlayAuth(auth);
            java.io.File encrypted = new java.io.File(dir, cached.getName() + ".enc");
            try {
                downloadQishuiTrack(url, encrypted);
                QishuiAudio.decryptToFile(encrypted, cached, key);
            } finally {
                if (encrypted.exists()) encrypted.delete();
            }
        }
        return new ResolvedAudio(android.net.Uri.fromFile(cached).toString(), level, "m4a", Collections.emptyMap());
    }

    private void downloadQishuiTrack(String url, java.io.File destination) throws IOException {
        HttpURLConnection con = (HttpURLConnection) new URL(url).openConnection();
        con.setRequestProperty("User-Agent", BROWSER_UA);
        con.setConnectTimeout(15000);
        con.setReadTimeout(30000);
        int code = con.getResponseCode();
        if (code < 200 || code >= 300) {
            con.disconnect();
            throw new IOException("汽水音轨下载失败 HTTP " + code);
        }
        try (InputStream is = con.getInputStream();
             java.io.FileOutputStream out = new java.io.FileOutputStream(destination)) {
            byte[] buf = new byte[65536];
            int n;
            while ((n = is.read(buf)) >= 0) out.write(buf, 0, n);
        } finally {
            con.disconnect();
        }
    }

    private static void extractQishuiStreamsFromTrackResp(JSONObject resp, List<JSONObject> out) {
        if (resp == null) return;
        JSONObject player = resp.optJSONObject("track_player");
        if (player == null) {
            JSONObject seo = resp.optJSONObject("seo_track");
            if (seo != null) player = seo.optJSONObject("track_player");
        }
        if (player == null) return;
        Object model = player.opt("video_model");
        for (int i = 0; i < 3 && model instanceof String; i++) {
            String s = ((String) model).trim();
            try {
                if (s.startsWith("{")) model = new JSONObject(s);
                else if (s.startsWith("[")) model = new JSONArray(s);
                else break;
            } catch (Exception e) {
                break;
            }
        }
        int before = out.size();
        collectQishuiStreams(model, "", out, 0);
        if (out.size() == before) {
            String infoUrl = player.optString("url_player_info", "");
            if (infoUrl.startsWith("https://")) {
                try {
                    JSONObject infoResp = new JSONObject(httpGet(infoUrl, Collections.singletonMap("User-Agent", BROWSER_UA)));
                    JSONObject res = infoResp.optJSONObject("Result");
                    if (res == null) res = infoResp.optJSONObject("result");
                    JSONObject data = res != null ? res.optJSONObject("Data") : null;
                    if (data == null && res != null) data = res.optJSONObject("data");
                    if (data != null) {
                        Object list = data.opt("PlayInfoList");
                        if (list == null) list = data.opt("play_info_list");
                        collectQishuiStreams(list, "", out, 0);
                    }
                } catch (Exception ignored) {}
            }
        }
    }

    private static void collectQishuiStreams(Object node, String inheritedAuth, List<JSONObject> out, int depth) {
        if (node == null || depth >= 12) return;
        if (node instanceof JSONArray) {
            JSONArray arr = (JSONArray) node;
            for (int i = 0; i < arr.length(); i++) collectQishuiStreams(arr.opt(i), inheritedAuth, out, depth + 1);
            return;
        }
        if (!(node instanceof JSONObject)) return;
        JSONObject obj = (JSONObject) node;
        JSONObject meta = obj.optJSONObject("video_meta");
        JSONObject enc = obj.optJSONObject("encrypt_info");
        if (enc == null) enc = obj.optJSONObject("EncryptInfo");
        if (enc == null) enc = obj.optJSONObject("encryptInfo");
        String auth = firstNonEmpty(
                obj.optString("play_auth"), obj.optString("PlayAuth"), obj.optString("spade_a"),
                enc != null ? enc.optString("spade_a") : "",
                enc != null ? enc.optString("SpadeA") : "",
                enc != null ? enc.optString("PlayAuth") : "",
                enc != null ? enc.optString("play_auth") : "",
                inheritedAuth);
        String url = firstNonEmpty(
                obj.optString("main_url"), obj.optString("main_play_url"),
                obj.optString("MainPlayUrl"), obj.optString("MainUrl"),
                obj.optString("url"), obj.optString("backup_url"),
                obj.optString("backup_play_url"), obj.optString("BackupPlayUrl"));
        if (url.startsWith("https://")) {
            int rawBr = obj.optInt("bitrate", obj.optInt("Bitrate", obj.optInt("BitRate",
                    meta != null ? meta.optInt("bitrate", meta.optInt("real_bitrate", 0)) : 0)));
            int bps = rawBr > 0 ? (rawBr < 10_000 ? rawBr * 1000 : rawBr) : 0;
            String rawQ = firstNonEmpty(obj.optString("quality"), obj.optString("Quality"),
                    obj.optString("definition"), meta != null ? meta.optString("quality") : "",
                    obj.optString("gear_des_key"));
            String fmt = firstNonEmpty(obj.optString("codec_type"), meta != null ? meta.optString("codec_type") : "",
                    obj.optString("format"), obj.optString("Format"), obj.optString("vtype"), "mp4").toLowerCase(Locale.ROOT);
            String level = PlatformQuality.mapQishuiStreamQuality(rawQ, fmt, bps);
            try {
                JSONObject item = new JSONObject();
                item.put("url", url);
                item.put("level", level);
                item.put("format", fmt);
                item.put("bps", bps);
                item.put("auth", auth);
                item.put("sourceDuration",obj.optDouble("video_duration",obj.optDouble("duration",
                    obj.optDouble("Duration",meta==null?0:meta.optDouble("duration",0)))));
                out.add(item);
            } catch (Exception ignored) {}
        }
        Iterator<String> keys = obj.keys();
        while (keys.hasNext()) {
            Object child = obj.opt(keys.next());
            if (child instanceof JSONObject || child instanceof JSONArray) {
                collectQishuiStreams(child, auth, out, depth + 1);
            }
        }
    }

    private static String scopePrefix(String platform) {
        if ("kugou".equals(platform)) return "kg";
        if ("qishui".equals(platform)) return "qs";
        if ("bodian".equals(platform)) return "bd";
        if ("spotify".equals(platform)) return "sp";
        if ("applemusic".equals(platform)) return "am";
        return "";
    }

    static String platformLabel(String platform) {
        if ("kugou".equals(platform)) return "酷狗音乐";
        if ("qishui".equals(platform)) return "汽水音乐";
        if ("bodian".equals(platform)) return "波点音乐";
        if ("spotify".equals(platform)) return "Spotify";
        if ("applemusic".equals(platform)) return "Apple Music";
        if ("qq".equals(platform)) return "QQ 音乐";
        return "网易云音乐";
    }

    private static long stablePositiveId(String seed) {
        try {
            byte[] h = MessageDigest.getInstance("SHA-256").digest(seed.getBytes(StandardCharsets.UTF_8));
            long v = 0;
            for (int i = 0; i < 6; i++) v = (v << 8) | (h[i] & 0xFFL);
            return (v & 0x0FFF_FFFF_FFFFL) + 10_000_000_000L;
        } catch (Exception e) {
            return Math.abs(seed.hashCode()) + 10_000_000_000L;
        }
    }

    private static String kgCalculateMid(String seed) {
        String hex = md5Hex(seed);
        try { return String.valueOf(Long.parseUnsignedLong(hex.substring(0, 15), 16)); }
        catch (Exception e) { return hex; }
    }

    private static String md5Hex(String text) {
        try {
            byte[] d = MessageDigest.getInstance("MD5").digest(text.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder();
            for (byte b : d) sb.append(String.format(Locale.US, "%02x", b));
            return sb.toString();
        } catch (Exception e) { return ""; }
    }

    private static String urlEncode(String s) {
        try { return URLEncoder.encode(s == null ? "" : s, "UTF-8").replace("+", "%20"); }
        catch (Exception e) { return ""; }
    }

    private static String formEncode(List<String[]> items) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < items.size(); i++) {
            if (i > 0) sb.append('&');
            try {
                sb.append(URLEncoder.encode(items.get(i)[0], "UTF-8"))
                  .append('=')
                  .append(URLEncoder.encode(items.get(i)[1], "UTF-8"));
            } catch (Exception ignored) {}
        }
        return sb.toString();
    }

    private static String sortedJsonString(JSONObject obj) {
        TreeMap<String, Object> map = new TreeMap<>();
        Iterator<String> it = obj.keys();
        while (it.hasNext()) { String k = it.next(); map.put(k, obj.opt(k)); }
        StringBuilder sb = new StringBuilder("{");
        boolean first = true;
        for (Map.Entry<String, Object> e : map.entrySet()) {
            if (!first) sb.append(',');
            first = false;
            sb.append(JSONObject.quote(e.getKey())).append(':');
            Object v = e.getValue();
            if (v instanceof String) sb.append(JSONObject.quote((String) v));
            else sb.append(String.valueOf(v));
        }
        sb.append('}');
        return sb.toString();
    }

    private static String httpGet(String urlStr, Map<String, String> headers) throws Exception {
        return httpGet(urlStr,headers,true);
    }

    private static String httpGet(String urlStr, Map<String, String> headers, boolean allowRedirects) throws Exception {
        HttpURLConnection conn = (HttpURLConnection) new URL(urlStr).openConnection();
        conn.setInstanceFollowRedirects(allowRedirects);
        conn.setRequestMethod("GET");
        conn.setConnectTimeout(15000);
        conn.setReadTimeout(15000);
        if (headers != null) {
            for (Map.Entry<String, String> e : headers.entrySet()) conn.setRequestProperty(e.getKey(), e.getValue());
        }
        return readResponse(conn);
    }

    private static String httpPost(String urlStr, String body, Map<String, String> headers) throws Exception {
        return httpRequest("POST", urlStr, body, headers);
    }

    private static String httpRequest(String method, String urlStr, String body, Map<String, String> headers) throws Exception {
        HttpURLConnection conn = (HttpURLConnection) new URL(urlStr).openConnection();
        conn.setRequestMethod(method);
        conn.setDoOutput(true);
        conn.setConnectTimeout(15000);
        conn.setReadTimeout(15000);
        if (headers != null) {
            for (Map.Entry<String, String> e : headers.entrySet()) conn.setRequestProperty(e.getKey(), e.getValue());
        }
        try (OutputStream os = conn.getOutputStream()) {
            os.write((body == null ? "" : body).getBytes(StandardCharsets.UTF_8));
        }
        return readResponse(conn);
    }

    private static String readResponse(HttpURLConnection conn) throws Exception {
        try {
            int code = conn.getResponseCode();
            try (InputStream is = (code >= 200 && code < 300) ? conn.getInputStream() : conn.getErrorStream()) {
                if (is == null) throw new IOException("HTTP " + code);
                ByteArrayOutputStream bos = new ByteArrayOutputStream();
                byte[] buf = new byte[8192];
                int n;
                while ((n = is.read(buf)) != -1) bos.write(buf, 0, n);
                String text = bos.toString("UTF-8");
                if (code < 200 || code >= 300) throw new IOException("HTTP " + code + ": " + text);
                return text;
            }
        } finally {
            conn.disconnect();
        }
    }

    private static Map<String, String> parseCookieString(String raw) {
        Map<String, String> map = new LinkedHashMap<>();
        if (raw == null) return map;
        for (String part : raw.split(";")) {
            int eq = part.indexOf('=');
            if (eq > 0) {
                String k = part.substring(0, eq).trim();
                String v = part.substring(eq + 1).trim();
                if (!k.isEmpty() && !v.isEmpty()) map.put(k, v);
            }
        }
        return map;
    }

    private static String buildCookieHeader(Map<String, String> map) {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, String> e : map.entrySet()) {
            if (sb.length() > 0) sb.append("; ");
            sb.append(e.getKey()).append('=').append(e.getValue());
        }
        return sb.toString();
    }

    private static String firstNonEmpty(String... vals) {
        for (String v : vals) if (v != null && !v.trim().isEmpty()) return v.trim();
        return "";
    }

    private static String digitsOnly(String s) {
        if (s == null) return "";
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c >= '0' && c <= '9') sb.append(c);
        }
        return sb.toString();
    }

    private static String deepString(JSONObject obj, String... names) {
        if (obj == null) return "";
        for (String n : names) {
            String v = obj.optString(n, "");
            if (!v.isEmpty()) return v;
        }
        JSONObject data = obj.optJSONObject("data");
        if (data != null) {
            for (String n : names) {
                String v = data.optString(n, "");
                if (!v.isEmpty()) return v;
            }
        }
        return "";
    }

    private static int deepInt(JSONObject obj, String... names) {
        if (obj == null) return 0;
        for (String n : names) {
            if (obj.has(n)) return obj.optInt(n, 0);
        }
        JSONObject data = obj.optJSONObject("data");
        if (data != null) {
            for (String n : names) {
                if (data.has(n)) return data.optInt(n, 0);
            }
        }
        return 0;
    }

    private static String randomUpperAlphaNum(int len) {
        String chars = "1234567890ABCDEFGHIJKLMNOPQRSTUVWXYZ";
        SecureRandom rng = new SecureRandom();
        StringBuilder sb = new StringBuilder(len);
        for (int i = 0; i < len; i++) sb.append(chars.charAt(rng.nextInt(chars.length())));
        return sb.toString();
    }

    private static String randomLower(int len) {
        String chars = "abcdefghijklmnopqrstuvwxyz0123456789";
        SecureRandom rng = new SecureRandom();
        StringBuilder sb = new StringBuilder(len);
        for (int i = 0; i < len; i++) sb.append(chars.charAt(rng.nextInt(chars.length())));
        return sb.toString();
    }

    private static byte[] hexToBytes(String hex) {
        int len = hex.length();
        byte[] out = new byte[len / 2];
        for (int i = 0; i < len; i += 2) {
            out[i / 2] = (byte) Integer.parseInt(hex.substring(i, i + 2), 16);
        }
        return out;
    }

    private static String aesCBC256EncryptHex(String text, String key32, String iv16) throws Exception {
        SecretKeySpec key = new SecretKeySpec(key32.getBytes(StandardCharsets.UTF_8), "AES");
        IvParameterSpec iv = new IvParameterSpec(iv16.getBytes(StandardCharsets.UTF_8));
        Cipher c = Cipher.getInstance("AES/CBC/PKCS5Padding");
        c.init(Cipher.ENCRYPT_MODE, key, iv);
        return bytesToHex(c.doFinal(text.getBytes(StandardCharsets.UTF_8)));
    }

    private static String aesCBC256DecryptString(String hex, String key32, String iv16) throws Exception {
        byte[] raw = hexToBytes(hex);
        SecretKeySpec key = new SecretKeySpec(key32.getBytes(StandardCharsets.UTF_8), "AES");
        IvParameterSpec iv = new IvParameterSpec(iv16.getBytes(StandardCharsets.UTF_8));
        Cipher c = Cipher.getInstance("AES/CBC/PKCS5Padding");
        c.init(Cipher.DECRYPT_MODE, key, iv);
        return new String(c.doFinal(raw), StandardCharsets.UTF_8);
    }

    private static String bytesToHex(byte[] data) {
        StringBuilder sb = new StringBuilder(data.length * 2);
        for (byte b : data) sb.append(String.format(Locale.ROOT, "%02x", b & 0xff));
        return sb.toString();
    }

    private static byte[] aesCBCEncrypt(byte[] data, String password) {
        try {
            String digest = md5Hex(password);
            SecretKeySpec key = new SecretKeySpec(digest.substring(0, 16).getBytes(StandardCharsets.UTF_8), "AES");
            IvParameterSpec iv = new IvParameterSpec(digest.substring(16, 32).getBytes(StandardCharsets.UTF_8));
            Cipher c = Cipher.getInstance("AES/CBC/PKCS5Padding");
            c.init(Cipher.ENCRYPT_MODE, key, iv);
            return c.doFinal(data);
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] aesCBCDecrypt(byte[] data, String password) {
        try {
            String digest = md5Hex(password);
            SecretKeySpec key = new SecretKeySpec(digest.substring(0, 16).getBytes(StandardCharsets.UTF_8), "AES");
            IvParameterSpec iv = new IvParameterSpec(digest.substring(16, 32).getBytes(StandardCharsets.UTF_8));
            Cipher c = Cipher.getInstance("AES/CBC/PKCS5Padding");
            c.init(Cipher.DECRYPT_MODE, key, iv);
            return c.doFinal(data);
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] rsaEncryptPKCS1(byte[] data, String pubBase64) {
        try {
            byte[] keyBytes = Base64.decode(pubBase64, Base64.DEFAULT);
            PublicKey pub = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(keyBytes));
            Cipher c = Cipher.getInstance("RSA/ECB/PKCS1Padding");
            c.init(Cipher.ENCRYPT_MODE, pub);
            return c.doFinal(data);
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] rsaEncryptRaw(byte[] data, String pubBase64) {
        try {
            if (data.length > 128) return null;
            byte[] padded = new byte[128];
            System.arraycopy(data, 0, padded, 0, data.length);
            byte[] keyBytes = Base64.decode(pubBase64, Base64.DEFAULT);
            PublicKey pub = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(keyBytes));
            Cipher c = Cipher.getInstance("RSA/ECB/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, pub);
            return c.doFinal(padded);
        } catch (Exception e) {
            return null;
        }
    }
}

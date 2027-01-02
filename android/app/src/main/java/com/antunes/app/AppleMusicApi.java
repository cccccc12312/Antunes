package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.util.Base64;
import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLDecoder;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.json.JSONArray;
import org.json.JSONObject;

/**
 * Apple Music MusicKit Web API client for Android.
 * Handles web login (media-user-token + AMPWebPlay devToken), library, playlists, albums,
 * artists, search, home/explore recommendations, personal FM, TTML word-level lyrics, and mutations.
 * Does not expose official audio streams (FairPlay DRM); playback uses alternate platforms / custom sources.
 */
final class AppleMusicApi {
    static final String BASE_URL = "https://amp-api.music.apple.com";
    static final String EDGE_BASE_URL = "https://amp-api-edge.music.apple.com";
    static final String WEB_LOGIN_URL = "https://music.apple.com/";
    static final String WEB_UA = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Mobile Safari/537.36";
    static final String FALLBACK_AVATAR = "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/ef/cf/1e/efcf1ef2-c20a-0363-c9eb-4f1de6bad7ec/musicValkyrie-0-0-1x_U007epad-0-1-0-85-220.png/512x512bb.jpg";

    private static final String FALLBACK_DEV_TOKEN = "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiIsImtpZCI6IldlYlBsYXlLaWQifQ.eyJpc3MiOiJBTVBXZWJQbGF5IiwiaWF0IjoxNzk2MTY0Mzc4LCJleHAiOjE4MDIyMTIzNzgsInJvb3RfaHR0cHNfb3JpZ2luIjpbImFwcGxlLmNvbSJdfQ.ZGvTwzo5y9urc1EO5ZC6RXtMNVwvVW7M9VC76YnRKir4C6jz5D_ZCY5xbRY8cRxDWL6TfNNtdYQtXbHYJM8o3w";
    private static final long FALLBACK_DEV_EXP_MS = 1_802_212_378_000L;
    private static final long DEV_KEEP_MARGIN_MS = 7L * 24L * 3600L * 1000L;
    private static final String PREFS_NAME = "applemusic_dev_cache";
    private static final String KEY_DEV_TOKEN = "dev_token";

    private static final Pattern BUNDLE_PATH_RE = Pattern.compile("/assets/index~[A-Za-z0-9_-]+\\.js");
    private static final Pattern DEV_JWT_RE = Pattern.compile("\\$a=\"(eyJ[A-Za-z0-9_-]+\\.eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+)\"");
    private static final Pattern P_TAG_RE = Pattern.compile("<p\\b([^>]*)>([\\s\\S]*?)</p>");
    private static final Pattern SPAN_TAG_RE = Pattern.compile("<span\\b([^>]*)>([\\s\\S]*?)</span>");

    private final Context appContext;
    private final Map<String, String> storefrontCache = new ConcurrentHashMap<>();
    private volatile long edgeDownUntil = 0L;
    private volatile String devTokenOverride = null;

    AppleMusicApi(Context context) {
        this.appContext = context.getApplicationContext();
    }

    static String extractMediaUserToken(String cookieHeader) {
        if (cookieHeader == null || cookieHeader.trim().isEmpty()) return "";
        String trimmed = cookieHeader.trim();
        for (String part : trimmed.split(";")) {
            String kv = part.trim();
            if (kv.toLowerCase(Locale.US).startsWith("media-user-token=")) {
                String raw = kv.substring("media-user-token=".length());
                try { return URLDecoder.decode(raw, "UTF-8"); } catch (Exception e) { return raw; }
            }
        }
        if (!trimmed.contains("=") && !trimmed.contains(";") && trimmed.length() >= 40) {
            return trimmed;
        }
        return "";
    }

    private static boolean looksLikeJwt(String v) {
        if (v == null) return false;
        String[] parts = v.split("\\.");
        return parts.length == 3 && parts[0].startsWith("eyJ") && parts[1].startsWith("eyJ");
    }

    private static long jwtExpMs(String token) {
        try {
            String[] parts = token.split("\\.");
            if (parts.length < 2) return 0L;
            byte[] decoded = Base64.decode(parts[1], Base64.URL_SAFE | Base64.NO_PADDING);
            JSONObject obj = new JSONObject(new String(decoded, StandardCharsets.UTF_8));
            long exp = obj.optLong("exp", 0L);
            return exp > 0 ? exp * 1000L : 0L;
        } catch (Exception e) {
            return 0L;
        }
    }

    private static boolean devTokenUsable(String token) {
        if (token == null || token.isEmpty()) return false;
        long exp = FALLBACK_DEV_TOKEN.equals(token) ? FALLBACK_DEV_EXP_MS : jwtExpMs(token);
        if (exp <= 0) return true;
        return System.currentTimeMillis() < exp - DEV_KEEP_MARGIN_MS;
    }

    private String currentDevToken(Map<String, String> creds) {
        if (devTokenOverride != null && !devTokenOverride.isEmpty()) return devTokenOverride;
        if (creds != null) {
            String d = creds.get("dev");
            if (devTokenUsable(d)) return d;
        }
        SharedPreferences prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        String saved = prefs.getString(KEY_DEV_TOKEN, "");
        if (devTokenUsable(saved)) return saved;
        return FALLBACK_DEV_TOKEN;
    }

    String refreshDevToken(boolean force) {
        String existing = currentDevToken(null);
        if (!force && devTokenUsable(existing)) return existing;
        try {
            Map<String, String> h = new HashMap<>();
            h.put("User-Agent", WEB_UA);
            HttpResult home = httpRequest(WEB_LOGIN_URL, "GET", null, h, 10_000);
            Matcher bm = BUNDLE_PATH_RE.matcher(home.body);
            if (!bm.find()) return existing;
            HttpResult bundle = httpRequest("https://music.apple.com" + bm.group(0), "GET", null, h, 15_000);
            Matcher tm = DEV_JWT_RE.matcher(bundle.body);
            if (tm.find()) {
                String tok = tm.group(1);
                if (looksLikeJwt(tok)) {
                    devTokenOverride = tok;
                    appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                        .edit().putString(KEY_DEV_TOKEN, tok).apply();
                    return tok;
                }
            }
        } catch (Exception ignored) {
        }
        return existing;
    }

    private static String userToken(Map<String, String> creds) {
        if (creds == null) return "";
        String t = creds.get("token");
        if (t != null && !t.isEmpty()) return t;
        return extractMediaUserToken(creds.get("cookie"));
    }

    private JSONObject requestJson(String path, String method, Map<String, String> query, JSONObject body, Map<String, String> creds, boolean useEdge, boolean allowRefresh) throws Exception {
        String base = useEdge ? EDGE_BASE_URL : BASE_URL;
        StringBuilder urlSb = new StringBuilder(path.startsWith("http") ? path : (base + path));
        if (query != null && !query.isEmpty()) {
            urlSb.append(urlSb.indexOf("?") >= 0 ? "&" : "?");
            boolean first = true;
            for (Map.Entry<String, String> e : query.entrySet()) {
                if (!first) urlSb.append('&');
                first = false;
                urlSb.append(enc(e.getKey())).append('=').append(enc(e.getValue()));
            }
        }
        Map<String, String> headers = new HashMap<>();
        headers.put("Origin", "https://music.apple.com");
        headers.put("Referer", "https://music.apple.com/");
        headers.put("User-Agent", WEB_UA);
        headers.put("Accept", "application/json");
        headers.put("Authorization", "Bearer " + currentDevToken(creds));
        String ut = userToken(creds);
        if (!ut.isEmpty()) headers.put("Music-User-Token", ut);
        if (creds != null && creds.get("cookie") != null && !creds.get("cookie").isEmpty()) {
            headers.put("Cookie", creds.get("cookie"));
        }
        byte[] payload = null;
        if (body != null) {
            headers.put("Content-Type", "application/json");
            payload = body.toString().getBytes(StandardCharsets.UTF_8);
        }
        HttpResult res = httpRequest(urlSb.toString(), method, payload, headers, 18_000);
        if (res.status == 401 && allowRefresh) {
            String renewed = refreshDevToken(true);
            if (!renewed.isEmpty()) {
                devTokenOverride = renewed;
                return requestJson(path, method, query, body, creds, useEdge, false);
            }
        }
        if (res.status == 429 && !useEdge && path.startsWith("/v1/catalog/") && System.currentTimeMillis() >= edgeDownUntil) {
            try {
                return requestJson(path, method, query, body, creds, true, allowRefresh);
            } catch (Exception e) {
                edgeDownUntil = System.currentTimeMillis() + 60_000L;
            }
        }
        if (res.status == 204 || (res.status >= 200 && res.status < 300 && res.body.isEmpty())) {
            return new JSONObject();
        }
        if (res.status == 401) throw new IOException(I18n.t("Apple Music 登录已失效，请重新登录", "Apple Music session expired. Please sign in again."));
        if (res.status == 403) throw new IOException(I18n.t("Apple Music 拒绝了请求（HTTP 403）", "Apple Music refused the request (HTTP 403)."));
        if (res.status == 429) throw new IOException(I18n.t("Apple Music 请求过于频繁，请稍后再试", "Apple Music rate limit reached. Please try again later."));
        if (res.status < 200 || res.status >= 300) {
            throw new IOException(I18n.t("Apple Music 请求失败（HTTP " + res.status + "）", "Apple Music request failed (HTTP " + res.status + ")"));
        }
        return safeJson(res.body);
    }

    String storefront(Map<String, String> creds) {
        String ut = userToken(creds);
        String key = ut.length() > 24 ? ut.substring(0, 24) : ut;
        if (!key.isEmpty() && storefrontCache.containsKey(key)) return storefrontCache.get(key);
        if (creds != null && creds.get("storefront") != null && !creds.get("storefront").isEmpty()) {
            String sf = creds.get("storefront").toLowerCase(Locale.US);
            if (!key.isEmpty()) storefrontCache.put(key, sf);
            return sf;
        }
        try {
            if (!ut.isEmpty()) {
                JSONObject r = requestJson("/v1/me/storefront", "GET", null, null, creds, false, true);
                JSONArray data = r.optJSONArray("data");
                if (data != null && data.length() > 0) {
                    String sf = data.optJSONObject(0).optString("id", "cn").toLowerCase(Locale.US);
                    if (!key.isEmpty()) storefrontCache.put(key, sf);
                    return sf;
                }
            }
        } catch (Exception ignored) {
        }
        return "cn";
    }

    JSONObject fetchProfile(Map<String, String> creds) throws Exception {
        String ut = userToken(creds);
        if (ut.isEmpty()) throw new IOException(I18n.t("缺少 Apple Music 会话凭证，请重新登录", "Missing Apple Music session token."));
        JSONObject sfJson = requestJson("/v1/me/storefront", "GET", null, null, creds, false, true);
        JSONArray sfData = sfJson.optJSONArray("data");
        JSONObject sfFirst = (sfData != null && sfData.length() > 0) ? sfData.optJSONObject(0) : null;
        String sfId = sfFirst != null ? sfFirst.optString("id", "cn").toLowerCase(Locale.US) : "cn";
        String sfName = (sfFirst != null && sfFirst.optJSONObject("attributes") != null)
            ? sfFirst.optJSONObject("attributes").optString("name", "") : "";

        JSONObject accAttr = new JSONObject();
        JSONObject socAttr = new JSONObject();
        String accId = "";
        try {
            JSONObject a = requestJson("/v1/me/account", "GET", null, null, creds, false, true);
            JSONArray ad = a.optJSONArray("data");
            if (ad != null && ad.length() > 0) {
                JSONObject f = ad.optJSONObject(0);
                accId = f.optString("id", "");
                if (f.optJSONObject("attributes") != null) accAttr = f.optJSONObject("attributes");
            }
        } catch (Exception ignored) {}
        try {
            JSONObject s = requestJson("/v1/me/social/profile", "GET", null, null, creds, false, true);
            JSONArray sd = s.optJSONArray("data");
            if (sd != null && sd.length() > 0) {
                JSONObject f = sd.optJSONObject(0);
                if (accId.isEmpty()) accId = f.optString("id", "");
                if (f.optJSONObject("attributes") != null) socAttr = f.optJSONObject("attributes");
            }
        } catch (Exception ignored) {}

        String[] icloud = fetchICloudAccountInfo(creds);
        String[] member = detectMembership(creds);

        String nickname = firstNonEmpty(
            icloud[0],
            accAttr.optString("name", ""),
            accAttr.optString("displayName", ""),
            accAttr.optString("nickname", ""),
            socAttr.optString("displayName", ""),
            socAttr.optString("name", ""),
            socAttr.optString("handle", ""),
            sfName,
            "Apple Music"
        );
        String avatar = firstNonEmpty(
            icloud[1],
            artworkUrl(accAttr.optJSONObject("avatarArtwork"), 512),
            artworkUrl(accAttr.optJSONObject("artwork"), 512),
            artworkUrl(socAttr.optJSONObject("avatarArtwork"), 512),
            artworkUrl(socAttr.optJSONObject("artwork"), 512)
        );
        if (avatar.isEmpty()) {
            avatar = fetchAvatarFromProfilePage(socAttr, accId, creds);
        }
        if (avatar.isEmpty()) avatar = FALLBACK_AVATAR;

        String regionTag = regionLabel(sfId);
        String signature;
        if (!regionTag.isEmpty() && !member[0].isEmpty()) {
            signature = regionTag + " · " + member[0];
        } else if (!regionTag.isEmpty()) {
            signature = regionTag;
        } else {
            signature = member[0];
        }
        String userId = !accId.isEmpty() ? accId : (ut.length() > 40 ? ut.substring(0, 40) : ut);
        storefrontCache.put(ut.length() > 24 ? ut.substring(0, 24) : ut, sfId);

        return new JSONObject()
            .put("userId", userId)
            .put("nickname", nickname)
            .put("avatarUrl", avatar)
            .put("storefront", sfId)
            .put("signature", signature)
            .put("vipBadge", member[1]);
    }

    private JSONObject fetchCommerceJson(String url, Map<String, String> creds) {
        try {
            Map<String, String> h = new HashMap<>();
            h.put("Origin", "https://music.apple.com/");
            h.put("Referer", "https://music.apple.com/");
            h.put("Accept", "application/json");
            h.put("User-Agent", WEB_UA);
            h.put("Authorization", "Bearer " + currentDevToken(creds));
            String ut = userToken(creds);
            if (!ut.isEmpty()) h.put("Music-User-Token", ut);
            if (creds != null && creds.get("cookie") != null && !creds.get("cookie").isEmpty()) {
                h.put("Cookie", creds.get("cookie"));
            }
            HttpResult r = httpRequest(url, "GET", null, h, 6_000);
            if (r.status >= 200 && r.status < 300 && !r.body.isEmpty()) {
                JSONObject j = safeJson(r.body);
                if (j.length() > 0) return j;
            }
        } catch (Exception ignored) {
        }
        return null;
    }

    private static String composeName(String first, String last) {
        String f = first == null ? "" : first.trim();
        String l = last == null ? "" : last.trim();
        if (f.isEmpty() && l.isEmpty()) return "";
        if (!f.isEmpty() && !l.isEmpty()) {
            boolean cjk = (f + l).matches(".*[\\u4e00-\\u9fff].*");
            return cjk ? (l + f) : (f + " " + l);
        }
        return f.isEmpty() ? l : f;
    }

    private String[] fetchICloudAccountInfo(Map<String, String> creds) {
        String name = "";
        String avatar = "";
        JSONObject info = fetchCommerceJson("https://buy.music.apple.com/account/web/info", creds);
        if (info != null) {
            name = firstNonEmpty(composeName(info.optString("firstName", ""), info.optString("lastName", "")), info.optString("email", ""));
            if (!name.isEmpty()) return new String[]{name, avatar};
        }
        JSONObject simple = fetchCommerceJson("https://amp-account.itunes.apple.com/account/v1/simpleProfile/info", creds);
        if (simple != null) {
            JSONObject sp = simple.optJSONObject("sponsor");
            if (sp == null && simple.optJSONObject("data") != null) sp = simple.optJSONObject("data").optJSONObject("sponsor");
            if (sp != null) {
                name = firstNonEmpty(composeName(sp.optString("firstName", ""), sp.optString("lastName", "")), sp.optString("appleId", ""));
                if (!name.isEmpty()) return new String[]{name, avatar};
            }
        }
        for (String url : new String[]{
            "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/accountSummary",
            "https://finance-app.itunes.apple.com/WebObjects/MZFinance.woa/wa/accountSummary"
        }) {
            JSONObject j = fetchCommerceJson(url, creds);
            if (j != null && !j.has("errorNumber")) {
                JSONObject attr = j.optJSONObject("attributes");
                if (attr == null) attr = j;
                name = firstNonEmpty(
                    attr.optString("accountName", ""),
                    attr.optString("displayName", ""),
                    attr.optString("nickname", ""),
                    composeName(attr.optString("firstName", ""), attr.optString("lastName", "")),
                    attr.optString("email", "")
                );
                avatar = firstNonEmpty(
                    artworkUrl(attr.optJSONObject("avatarArtwork"), 512),
                    artworkUrl(attr.optJSONObject("avatar"), 512),
                    attr.optString("avatarUrl", "")
                );
                if (!name.isEmpty() || !avatar.isEmpty()) return new String[]{name, avatar};
            }
        }
        return new String[]{name, avatar};
    }

    private String fetchAvatarFromProfilePage(JSONObject socAttr, String socId, Map<String, String> creds) {
        List<String> pages = new ArrayList<>();
        String[] rawUrls = new String[]{
            socAttr.optString("url", ""),
            socAttr.optString("href", ""),
            socAttr.optString("shareUrl", ""),
            socAttr.optString("handle", "").isEmpty() ? "" : ("/profile/" + enc(socAttr.optString("handle", ""))),
            (socId != null && !socId.isEmpty() && !socId.startsWith("http") && !socId.startsWith("/")) ? ("/profile/" + enc(socId)) : ""
        };
        for (String raw : rawUrls) {
            if (raw == null || raw.trim().isEmpty()) continue;
            String u = raw.trim();
            if (u.startsWith("//")) u = "https:" + u;
            if (!u.startsWith("http")) u = "https://music.apple.com" + (u.startsWith("/") ? u : ("/" + u));
            if (u.contains("music.apple.com") && u.contains("/profile/") && !pages.contains(u)) pages.add(u);
        }
        Pattern[] pats = new Pattern[]{
            Pattern.compile("\"avatar\"\\s*:\\s*\\{\\s*\"url\"\\s*:\\s*\"([^\"]+)\"", Pattern.CASE_INSENSITIVE),
            Pattern.compile("\"artwork\"\\s*:\\s*\\{\\s*\"url\"\\s*:\\s*\"([^\"]+)\"", Pattern.CASE_INSENSITIVE),
            Pattern.compile("<meta[^>]+property=[\"']og:image[\"'][^>]*content=[\"']([^\"']+)[\"']", Pattern.CASE_INSENSITIVE),
            Pattern.compile("<meta[^>]+content=[\"']([^\"']+)[\"'][^>]*property=[\"']og:image[\"']", Pattern.CASE_INSENSITIVE)
        };
        Map<String, String> h = new HashMap<>();
        h.put("User-Agent", WEB_UA);
        h.put("Referer", "https://music.apple.com/");
        if (creds != null && creds.get("cookie") != null && !creds.get("cookie").isEmpty()) {
            h.put("Cookie", creds.get("cookie"));
        }
        for (int i = 0; i < pages.size() && i < 2; i++) {
            try {
                HttpResult r = httpRequest(pages.get(i), "GET", null, h, 5_000);
                if (r.status < 200 || r.status >= 300 || r.body.isEmpty()) continue;
                for (Pattern p : pats) {
                    Matcher m = p.matcher(r.body);
                    if (!m.find()) continue;
                    String u = m.group(1).replace("&amp;", "&").replace("\\/", "/").replace("\\u002F", "/");
                    if (u.startsWith("//")) u = "https:" + u;
                    if (!u.startsWith("http")) continue;
                    String lower = u.toLowerCase(Locale.US);
                    if (lower.contains("apple-music-og") || lower.contains("og-image") || lower.contains("social-profile-default") || lower.contains("defaultartwork")) continue;
                    return u.replace("{w}", "512").replace("{h}", "512").replace("{f}", "jpg");
                }
            } catch (Exception ignored) {
            }
        }
        return "";
    }

    private String[] detectMembership(Map<String, String> creds) {
        for (String url : new String[]{
            "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/getSubscriptionInfoSrv?detail=lite&subscriptionType=music",
            "https://finance-app.itunes.apple.com/WebObjects/MZFinance.woa/wa/getSubscriptionInfoSrv?detail=lite&subscriptionType=music"
        }) {
            JSONObject j = fetchCommerceJson(url, creds);
            if (j != null && !j.has("errorNumber")) {
                JSONObject sub = j.optJSONObject("subscription");
                if (sub == null) sub = j.optJSONObject("attributes");
                if (sub == null) sub = j;
                String st = firstNonEmpty(sub.optString("subscriberType", ""), sub.optString("subscriptionType", "")).toLowerCase(Locale.US);
                boolean active = sub.optBoolean("active", false) || sub.optBoolean("isSubscribed", false)
                    || "premium".equals(st) || "family".equals(st) || "voice".equals(st) || "individual".equals(st) || "student".equals(st);
                if (active) {
                    String badge = I18n.t("Apple Music 会员", "Apple Music Member");
                    if ("family".equals(st)) return new String[]{I18n.t("Apple Music 家庭会员", "Apple Music Family"), badge};
                    if ("student".equals(st)) return new String[]{I18n.t("Apple Music 学生会员", "Apple Music Student"), badge};
                    return new String[]{badge, badge};
                }
            }
        }
        try {
            Map<String, String> h = new HashMap<>();
            h.put("Origin", "https://music.apple.com");
            h.put("Authorization", "Bearer " + currentDevToken(creds));
            String ut = userToken(creds);
            if (!ut.isEmpty()) h.put("Music-User-Token", ut);
            if (creds != null && creds.get("cookie") != null && !creds.get("cookie").isEmpty()) h.put("Cookie", creds.get("cookie"));
            HttpResult r = httpRequest(BASE_URL + "/v1/me/library/playlists?limit=1", "GET", null, h, 8_000);
            if (r.status >= 200 && r.status < 300) {
                String badge = I18n.t("Apple Music 会员", "Apple Music Member");
                return new String[]{badge, badge};
            }
            if (r.status == 400 && (r.body.contains("40015") || r.body.toLowerCase(Locale.US).contains("cloudlibrary"))) {
                return new String[]{I18n.t("未订阅", "Not Subscribed"), ""};
            }
        } catch (Exception ignored) {
        }
        return new String[]{"", ""};
    }

    // -------------------------------------------------------------------------
    // Home / Explore / Daily / Personal FM

    JSONObject fetchHome(Map<String, String> creds) throws Exception {
        String sf = storefront(creds);
        JSONArray madeSections = new JSONArray();
        JSONArray playlists = new JSONArray();
        JSONArray songs = new JSONArray();
        JSONArray albums = new JSONArray();
        Set<String> seenPl = new HashSet<>();
        Set<String> seenAlb = new HashSet<>();
        Set<String> seenSong = new HashSet<>();

        try {
            JSONObject recs = requestJson("/v1/me/recommendations", "GET", null, null, creds, false, true);
            JSONArray groups = recs.optJSONArray("data");
            for (int i = 0; groups != null && i < groups.length(); i++) {
                JSONObject g = groups.optJSONObject(i);
                if (g == null) continue;
                JSONObject attrs = g.optJSONObject("attributes");
                String title = "";
                if (attrs != null) {
                    JSONObject tObj = attrs.optJSONObject("title");
                    if (tObj != null) title = tObj.optString("stringForDisplay", "");
                    if (title.isEmpty() && attrs.optJSONObject("reason") != null) {
                        title = attrs.optJSONObject("reason").optString("stringForDisplay", "");
                    }
                }
                if (title.isEmpty()) title = I18n.t("为你推荐", "Made For You");
                JSONObject rels = g.optJSONObject("relationships");
                JSONArray items = (rels != null && rels.optJSONObject("contents") != null)
                    ? rels.optJSONObject("contents").optJSONArray("data") : null;
                JSONArray secPls = new JSONArray();
                for (int j = 0; items != null && j < items.length(); j++) {
                    JSONObject it = items.optJSONObject(j);
                    if (it == null) continue;
                    String type = it.optString("type", "");
                    if ("playlists".equals(type) || "library-playlists".equals(type)) {
                        JSONObject pl = parsePlaylist(it);
                        if (pl != null && seenPl.add(pl.optString("id"))) secPls.put(pl);
                    } else if ("albums".equals(type) || "library-albums".equals(type)) {
                        JSONObject alb = parseAlbum(it);
                        if (alb != null && seenAlb.add(alb.optString("id"))) albums.put(alb);
                    }
                }
                if (secPls.length() > 0) {
                    madeSections.put(new JSONObject().put("title", title).put("playlists", secPls));
                }
            }
        } catch (Exception ignored) {
        }

        JSONArray playlistSections = new JSONArray();
        try {
            Map<String, String> q = new HashMap<>();
            q.put("types", "songs,albums,playlists");
            q.put("limit", "24");
            JSONObject charts = requestJson("/v1/catalog/" + sf + "/charts", "GET", q, null, creds, false, true);
            JSONObject results = charts.optJSONObject("results");
            if (results != null) {
                JSONArray plGroups = results.optJSONArray("playlists");
                for (int i = 0; plGroups != null && i < plGroups.length(); i++) {
                    JSONObject gObj = plGroups.optJSONObject(i);
                    String gName = gObj != null ? gObj.optString("name", "").trim() : "";
                    JSONArray data = gObj != null ? gObj.optJSONArray("data") : null;
                    List<JSONObject> groupPls = new ArrayList<>();
                    for (int j = 0; data != null && j < data.length(); j++) {
                        JSONObject pl = parsePlaylist(data.optJSONObject(j));
                        if (pl != null && seenPl.add(pl.optString("id"))) {
                            playlists.put(pl);
                            groupPls.add(pl);
                        }
                    }
                    if (groupPls.size() > 10) {
                        JSONArray top100 = new JSONArray();
                        JSONArray city = new JSONArray();
                        JSONArray curated = new JSONArray();
                        for (JSONObject pl : groupPls) {
                            String n = pl.optString("name", "");
                            String ln = n.toLowerCase(Locale.US);
                            if (ln.contains("top 100") || ln.contains("top100") || n.contains("前 100") || n.contains("百大")) top100.put(pl);
                            else if (ln.contains("top 25") || n.contains("前 25") || n.contains("城市")) city.put(pl);
                            else curated.put(pl);
                        }
                        if (top100.length() > 0) playlistSections.put(new JSONObject().put("title", I18n.t("每日 Top 100", "Daily Top 100")).put("playlists", top100));
                        if (city.length() > 0) playlistSections.put(new JSONObject().put("title", I18n.t("城市排行榜", "City Charts")).put("playlists", city));
                        if (curated.length() > 0) playlistSections.put(new JSONObject().put("title", gName.isEmpty() ? I18n.t("热门歌单", "Top Playlists") : gName).put("playlists", curated));
                    } else if (!groupPls.isEmpty()) {
                        JSONArray arr = new JSONArray();
                        for (JSONObject pl : groupPls) arr.put(pl);
                        playlistSections.put(new JSONObject().put("title", gName.isEmpty() ? I18n.t("热门歌单", "Top Playlists") : gName).put("playlists", arr));
                    }
                }
                JSONArray sGroups = results.optJSONArray("songs");
                for (int i = 0; sGroups != null && i < sGroups.length(); i++) {
                    JSONArray data = sGroups.optJSONObject(i).optJSONArray("data");
                    for (int j = 0; data != null && j < data.length(); j++) {
                        JSONObject s = parseSong(data.optJSONObject(j), null);
                        if (s != null && seenSong.add(s.optString("appleMusicId"))) songs.put(s);
                    }
                }
                JSONArray aGroups = results.optJSONArray("albums");
                for (int i = 0; aGroups != null && i < aGroups.length(); i++) {
                    JSONArray data = aGroups.optJSONObject(i).optJSONArray("data");
                    for (int j = 0; data != null && j < data.length(); j++) {
                        JSONObject alb = parseAlbum(data.optJSONObject(j));
                        if (alb != null && seenAlb.add(alb.optString("id"))) albums.put(alb);
                    }
                }
            }
        } catch (Exception ignored) {
        }

        try {
            Map<String, String> gq = new HashMap<>();
            gq.put("limit", "20");
            JSONObject gj = requestJson("/v1/catalog/" + sf + "/genres", "GET", gq, null, creds, false, true);
            JSONArray grows = gj.optJSONArray("data");
            int count = 0;
            for (int i = 0; grows != null && i < grows.length() && count < 8; i++) {
                JSONObject gr = grows.optJSONObject(i);
                if (gr == null) continue;
                String gid = gr.optString("id", "");
                String gname = gr.optJSONObject("attributes") != null ? gr.optJSONObject("attributes").optString("name", "") : "";
                if (gid.isEmpty() || gname.isEmpty()) continue;
                count++;
                try {
                    Map<String, String> cq = new HashMap<>();
                    cq.put("types", "playlists");
                    cq.put("limit", "12");
                    cq.put("genre", gid);
                    JSONObject cj = requestJson("/v1/catalog/" + sf + "/charts", "GET", cq, null, creds, false, true);
                    JSONObject cr = cj.optJSONObject("results");
                    JSONArray pg = cr != null ? cr.optJSONArray("playlists") : null;
                    JSONArray gPls = new JSONArray();
                    for (int j = 0; pg != null && j < pg.length(); j++) {
                        JSONArray data = pg.optJSONObject(j).optJSONArray("data");
                        for (int k = 0; data != null && k < data.length(); k++) {
                            JSONObject pl = parsePlaylist(data.optJSONObject(k));
                            if (pl != null && seenPl.add(pl.optString("id"))) gPls.put(pl);
                        }
                    }
                    if (gPls.length() > 0) {
                        playlistSections.put(new JSONObject().put("title", gname + " · " + I18n.t("热门歌单", "Top Playlists")).put("playlists", gPls));
                    }
                } catch (Exception ignored) {
                }
            }
        } catch (Exception ignored) {
        }

        return new JSONObject()
            .put("madeSections", madeSections)
            .put("playlistSections", playlistSections)
            .put("playlists", playlists)
            .put("songs", songs)
            .put("albums", albums);
    }

    JSONArray fetchDailySongs(Map<String, String> creds) throws Exception {
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        try {
            Map<String, String> q = new HashMap<>();
            q.put("limit", "30");
            JSONObject recent = requestJson("/v1/me/recent/played/tracks", "GET", q, null, creds, false, true);
            JSONArray data = recent.optJSONArray("data");
            for (int i = 0; data != null && i < data.length(); i++) {
                JSONObject s = parseSong(data.optJSONObject(i), null);
                if (s != null && seen.add(s.optString("appleMusicId"))) out.put(s);
            }
        } catch (Exception ignored) {
        }
        if (out.length() < 20) {
            try {
                String sf = storefront(creds);
                Map<String, String> q = new HashMap<>();
                q.put("types", "songs");
                q.put("limit", "30");
                JSONObject charts = requestJson("/v1/catalog/" + sf + "/charts", "GET", q, null, creds, false, true);
                JSONObject results = charts.optJSONObject("results");
                JSONArray sGroups = results != null ? results.optJSONArray("songs") : null;
                for (int i = 0; sGroups != null && i < sGroups.length(); i++) {
                    JSONArray data = sGroups.optJSONObject(i).optJSONArray("data");
                    for (int j = 0; data != null && j < data.length(); j++) {
                        JSONObject s = parseSong(data.optJSONObject(j), null);
                        if (s != null && seen.add(s.optString("appleMusicId"))) out.put(s);
                    }
                }
            } catch (Exception ignored) {
            }
        }
        return out;
    }

    JSONArray fetchPersonalFm(Map<String, String> creds) throws Exception {
        List<JSONObject> list = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        // 1) 优先从账号个性化推荐歌单（/v1/me/recommendations）抽取曲目
        try {
            JSONObject recs = requestJson("/v1/me/recommendations", "GET", null, null, creds, false, true);
            JSONArray groups = recs.optJSONArray("data");
            List<String> pids = new ArrayList<>();
            for (int i = 0; groups != null && i < groups.length(); i++) {
                JSONObject rels = groups.optJSONObject(i).optJSONObject("relationships");
                JSONArray items = (rels != null && rels.optJSONObject("contents") != null)
                    ? rels.optJSONObject("contents").optJSONArray("data") : null;
                for (int j = 0; items != null && j < items.length(); j++) {
                    JSONObject it = items.optJSONObject(j);
                    if (it == null) continue;
                    String type = it.optString("type", "");
                    if ("playlists".equals(type) || "library-playlists".equals(type)) {
                        String pid = it.optString("id", "");
                        if (!pid.isEmpty()) pids.add(pid);
                    }
                }
            }
            Collections.shuffle(pids);
            for (int i = 0; i < pids.size() && i < 2; i++) {
                try {
                    JSONObject detail = fetchPlaylistDetail(pids.get(i), creds);
                    JSONArray trs = detail.optJSONArray("tracks");
                    List<JSONObject> sub = new ArrayList<>();
                    for (int k = 0; trs != null && k < trs.length(); k++) {
                        JSONObject s = trs.optJSONObject(k);
                        if (s != null) sub.add(s);
                    }
                    Collections.shuffle(sub);
                    for (int k = 0; k < sub.size() && k < 12; k++) {
                        JSONObject s = sub.get(k);
                        if (seen.add(s.optString("appleMusicId"))) list.add(s);
                    }
                } catch (Exception ignored) {}
            }
        } catch (Exception ignored) {}
        // 2) 补充近期播放与个人资料库歌曲
        if (list.size() < 15) {
            try {
                Map<String, String> q = new HashMap<>();
                q.put("limit", "20");
                JSONObject recent = requestJson("/v1/me/recent/played/tracks", "GET", q, null, creds, false, true);
                JSONArray data = recent.optJSONArray("data");
                for (int i = 0; data != null && i < data.length(); i++) {
                    JSONObject s = parseSong(data.optJSONObject(i), null);
                    if (s != null && seen.add(s.optString("appleMusicId"))) list.add(s);
                }
            } catch (Exception ignored) {}
        }
        if (list.size() < 15) {
            try {
                JSONArray liked = fetchLikedSongs(creds);
                for (int i = 0; i < liked.length() && i < 30; i++) {
                    JSONObject s = liked.optJSONObject(i);
                    if (s != null && seen.add(s.optString("appleMusicId"))) list.add(s);
                }
            } catch (Exception ignored) {}
        }
        if (list.isEmpty()) {
            JSONArray daily = fetchDailySongs(creds);
            for (int i = 0; i < daily.length(); i++) {
                JSONObject s = daily.optJSONObject(i);
                if (s != null && seen.add(s.optString("appleMusicId"))) list.add(s);
            }
        }
        Collections.shuffle(list);
        JSONArray out = new JSONArray();
        for (JSONObject s : list) out.put(s);
        return out;
    }

    // -------------------------------------------------------------------------
    // Library

    JSONArray fetchLikedSongs(Map<String, String> creds) throws Exception {
        JSONArray out = new JSONArray();
        int offset = 0;
        for (int page = 0; page < 6; page++) {
            Map<String, String> q = new HashMap<>();
            q.put("limit", "100");
            q.put("offset", String.valueOf(offset));
            q.put("include", "catalog");
            JSONObject json = requestJson("/v1/me/library/songs", "GET", q, null, creds, false, true);
            JSONArray rows = json.optJSONArray("data");
            if (rows == null || rows.length() == 0) break;
            for (int i = 0; i < rows.length(); i++) {
                JSONObject s = parseSong(rows.optJSONObject(i), null);
                if (s != null) out.put(s);
            }
            if (rows.length() < 100 || !json.has("next")) break;
            offset += rows.length();
        }
        return out;
    }

    private static boolean isFavoritePlaylistName(String name) {
        if (name == null) return false;
        String n = name.trim().toLowerCase(Locale.US);
        return "喜爱歌曲".equals(n) || "喜愛歌曲".equals(n) || "favorite songs".equals(n)
            || "favourite songs".equals(n) || "我喜欢的音乐".equals(n) || "我喜欢".equals(n);
    }

    JSONObject fetchLibrary(Map<String, String> creds) throws Exception {
        JSONArray created = new JSONArray();
        JSONArray collected = new JSONArray();
        JSONArray albums = new JSONArray();
        JSONArray artists = new JSONArray();
        JSONArray likedIds = new JSONArray();
        JSONObject likedPlaylist = null;
        try {
            int offset = 0;
            for (int page = 0; page < 4; page++) {
                Map<String, String> q = new HashMap<>();
                q.put("limit", "100");
                q.put("offset", String.valueOf(offset));
                JSONObject json = requestJson("/v1/me/library/playlists", "GET", q, null, creds, false, true);
                JSONArray rows = json.optJSONArray("data");
                if (rows == null || rows.length() == 0) break;
                for (int i = 0; i < rows.length(); i++) {
                    JSONObject row = rows.optJSONObject(i);
                    JSONObject pl = parsePlaylist(row);
                    if (pl == null) continue;
                    JSONObject attrs = row.optJSONObject("attributes");
                    boolean canEdit = attrs != null && attrs.optBoolean("canEdit", false);
                    if (likedPlaylist == null && isFavoritePlaylistName(pl.optString("name", ""))) {
                        pl.put("owned", true);
                        pl.put("name", I18n.t("我喜欢的音乐", "Liked Songs"));
                        likedPlaylist = pl;
                    } else {
                        pl.put("owned", canEdit);
                        if (canEdit) created.put(pl);
                        else collected.put(pl);
                    }
                }
                if (rows.length() < 100 || !json.has("next")) break;
                offset += rows.length();
            }
        } catch (Exception ignored) {
        }
        if (likedPlaylist == null) {
            String likedCover = "";
            int likedTotal = 0;
            try {
                Map<String, String> lq = new HashMap<>();
                lq.put("limit", "1");
                JSONObject lj = requestJson("/v1/me/library/songs", "GET", lq, null, creds, false, true);
                JSONArray ld = lj.optJSONArray("data");
                if (ld != null && ld.length() > 0) {
                    JSONObject first = parseSong(ld.optJSONObject(0), null);
                    if (first != null) likedCover = first.optString("coverUrl", "");
                }
                if (lj.optJSONObject("meta") != null) likedTotal = lj.optJSONObject("meta").optInt("total", 0);
            } catch (Exception ignored) {
            }
            likedPlaylist = new JSONObject()
                .put("id", "liked")
                .put("platform", "applemusic")
                .put("name", I18n.t("我喜欢的音乐", "Liked Songs"))
                .put("coverUrl", likedCover)
                .put("trackCount", likedTotal)
                .put("owned", true);
        }
        try {
            Map<String, String> q = new HashMap<>();
            q.put("limit", "100");
            JSONObject json = requestJson("/v1/me/library/albums", "GET", q, null, creds, false, true);
            JSONArray rows = json.optJSONArray("data");
            for (int i = 0; rows != null && i < rows.length(); i++) {
                JSONObject alb = parseAlbum(rows.optJSONObject(i));
                if (alb != null) albums.put(alb);
            }
        } catch (Exception ignored) {
        }
        try {
            Map<String, String> q = new HashMap<>();
            q.put("limit", "100");
            q.put("include", "catalog");
            JSONObject json = requestJson("/v1/me/library/artists", "GET", q, null, creds, false, true);
            JSONArray rows = json.optJSONArray("data");
            for (int i = 0; rows != null && i < rows.length(); i++) {
                JSONObject ar = parseArtist(rows.optJSONObject(i));
                if (ar != null) artists.put(ar);
            }
        } catch (Exception ignored) {
        }
        return new JSONObject()
            .put("likedPlaylist", likedPlaylist)
            .put("likedIds", likedIds)
            .put("created", created)
            .put("collected", collected)
            .put("subscribed", collected)
            .put("albums", albums)
            .put("artists", artists);
    }

    // -------------------------------------------------------------------------
    // Catalog Details & Search

    JSONObject fetchPlaylistDetail(String playlistId, Map<String, String> creds) throws Exception {
        if ("liked".equals(playlistId)) {
            JSONArray tracks = fetchLikedSongs(creds);
            String cover = tracks.length() > 0 ? tracks.optJSONObject(0).optString("coverUrl", "") : "";
            JSONObject pl = new JSONObject()
                .put("id", "liked")
                .put("platform", "applemusic")
                .put("name", I18n.t("我喜欢的音乐", "Liked Songs"))
                .put("coverUrl", cover)
                .put("trackCount", tracks.length())
                .put("owned", true);
            return new JSONObject().put("playlist", pl).put("tracks", tracks);
        }
        String sf = storefront(creds);
        boolean isLib = playlistId != null && playlistId.startsWith("p.");
        String path = isLib ? ("/v1/me/library/playlists/" + playlistId) : ("/v1/catalog/" + sf + "/playlists/" + playlistId);
        Map<String, String> q = new HashMap<>();
        q.put("include", "tracks");
        JSONObject json = requestJson(path, "GET", q, null, creds, false, true);
        JSONArray data = json.optJSONArray("data");
        if (data == null || data.length() == 0) throw new IOException(I18n.t("未能读取该 Apple Music 歌单", "Failed to load Apple Music playlist."));
        JSONObject first = data.optJSONObject(0);
        JSONObject pl = parsePlaylist(first);
        JSONObject rels = first.optJSONObject("relationships");
        JSONObject tracksRel = rels != null ? rels.optJSONObject("tracks") : null;
        JSONArray tracks = new JSONArray();
        if (tracksRel != null) {
            JSONArray rows = tracksRel.optJSONArray("data");
            for (int i = 0; rows != null && i < rows.length(); i++) {
                JSONObject s = parseSong(rows.optJSONObject(i), null);
                if (s != null) tracks.put(s);
            }
            String nextHref = tracksRel.optString("next", "");
            int pages = 0;
            while (!nextHref.isEmpty() && pages < 5) {
                pages++;
                try {
                    JSONObject more = requestJson(nextHref, "GET", null, null, creds, false, true);
                    JSONArray mr = more.optJSONArray("data");
                    if (mr == null || mr.length() == 0) break;
                    for (int i = 0; i < mr.length(); i++) {
                        JSONObject s = parseSong(mr.optJSONObject(i), null);
                        if (s != null) tracks.put(s);
                    }
                    nextHref = more.optString("next", "");
                } catch (Exception e) {
                    break;
                }
            }
        }
        if (pl != null) pl.put("trackCount", tracks.length());
        return new JSONObject()
            .put("playlist", pl != null ? pl : new JSONObject().put("id", playlistId).put("name", "Apple Music"))
            .put("tracks", tracks);
    }

    JSONObject fetchAlbumDetail(String albumId, Map<String, String> creds) throws Exception {
        String sf = storefront(creds);
        boolean isLib = albumId != null && albumId.startsWith("l.");
        String path = isLib ? ("/v1/me/library/albums/" + albumId) : ("/v1/catalog/" + sf + "/albums/" + albumId);
        Map<String, String> q = new HashMap<>();
        q.put("include", "tracks");
        JSONObject json = requestJson(path, "GET", q, null, creds, false, true);
        JSONArray data = json.optJSONArray("data");
        if (data == null || data.length() == 0) throw new IOException(I18n.t("未能读取该 Apple Music 专辑", "Failed to load Apple Music album."));
        JSONObject first = data.optJSONObject(0);
        JSONObject alb = parseAlbum(first);
        JSONObject rels = first.optJSONObject("relationships");
        JSONArray rows = (rels != null && rels.optJSONObject("tracks") != null)
            ? rels.optJSONObject("tracks").optJSONArray("data") : null;
        JSONArray tracks = new JSONArray();
        for (int i = 0; rows != null && i < rows.length(); i++) {
            JSONObject s = parseSong(rows.optJSONObject(i), alb);
            if (s != null) tracks.put(s);
        }
        return new JSONObject()
            .put("album", alb != null ? alb : new JSONObject().put("id", albumId))
            .put("tracks", tracks);
    }

    JSONObject fetchArtistDetail(String artistId, Map<String, String> creds) throws Exception {
        String sf = storefront(creds);
        String catId = artistId;
        if (artistId != null && artistId.startsWith("r.")) {
            Map<String, String> lq = new HashMap<>();
            lq.put("include", "catalog");
            JSONObject lib = requestJson("/v1/me/library/artists/" + artistId, "GET", lq, null, creds, false, true);
            JSONArray ld = lib.optJSONArray("data");
            if (ld != null && ld.length() > 0) {
                JSONObject rel = ld.optJSONObject(0).optJSONObject("relationships");
                JSONArray cd = (rel != null && rel.optJSONObject("catalog") != null) ? rel.optJSONObject("catalog").optJSONArray("data") : null;
                if (cd != null && cd.length() > 0) catId = cd.optJSONObject(0).optString("id", artistId);
            }
        }
        Map<String, String> q = new HashMap<>();
        q.put("views", "top-songs,featured-albums,full-albums,singles");
        JSONObject json = requestJson("/v1/catalog/" + sf + "/artists/" + catId, "GET", q, null, creds, false, true);
        JSONArray data = json.optJSONArray("data");
        if (data == null || data.length() == 0) throw new IOException(I18n.t("未能读取该 Apple Music 歌手", "Failed to load Apple Music artist."));
        JSONObject first = data.optJSONObject(0);
        JSONObject artist = parseArtist(first);
        JSONObject views = first.optJSONObject("views");
        JSONArray tracks = new JSONArray();
        JSONArray albums = new JSONArray();
        if (views != null) {
            JSONArray songRows = views.optJSONObject("top-songs") != null ? views.optJSONObject("top-songs").optJSONArray("data") : null;
            for (int i = 0; songRows != null && i < songRows.length(); i++) {
                JSONObject s = parseSong(songRows.optJSONObject(i), null);
                if (s != null) tracks.put(s);
            }
            Set<String> seen = new HashSet<>();
            for (String key : new String[]{"featured-albums", "full-albums", "singles"}) {
                JSONArray albRows = views.optJSONObject(key) != null ? views.optJSONObject(key).optJSONArray("data") : null;
                for (int i = 0; albRows != null && i < albRows.length(); i++) {
                    JSONObject alb = parseAlbum(albRows.optJSONObject(i));
                    if (alb != null && seen.add(alb.optString("id"))) albums.put(alb);
                }
            }
        }
        return new JSONObject()
            .put("artist", artist != null ? artist : new JSONObject().put("id", catId))
            .put("tracks", tracks)
            .put("albums", albums);
    }

    JSONObject search(String keyword, int limit, int offset, Map<String, String> creds) throws Exception {
        String trimmed = keyword == null ? "" : keyword.trim();
        if (trimmed.isEmpty()) {
            return new JSONObject()
                .put("songs", new JSONArray())
                .put("albums", new JSONArray())
                .put("playlists", new JSONArray())
                .put("artists", new JSONArray());
        }
        String sf = storefront(creds);
        Map<String, String> q = new HashMap<>();
        q.put("term", trimmed);
        q.put("types", "songs,albums,playlists,artists");
        q.put("limit", String.valueOf(Math.max(1, Math.min(limit, 25))));
        q.put("offset", String.valueOf(Math.max(0, offset)));
        JSONObject json = requestJson("/v1/catalog/" + sf + "/search", "GET", q, null, creds, false, true);
        JSONObject res = json.optJSONObject("results");
        JSONArray songs = new JSONArray();
        JSONArray albums = new JSONArray();
        JSONArray playlists = new JSONArray();
        JSONArray artists = new JSONArray();
        if (res != null) {
            JSONArray sr = res.optJSONObject("songs") != null ? res.optJSONObject("songs").optJSONArray("data") : null;
            for (int i = 0; sr != null && i < sr.length(); i++) {
                JSONObject s = parseSong(sr.optJSONObject(i), null);
                if (s != null) songs.put(s);
            }
            JSONArray ar = res.optJSONObject("albums") != null ? res.optJSONObject("albums").optJSONArray("data") : null;
            for (int i = 0; ar != null && i < ar.length(); i++) {
                JSONObject a = parseAlbum(ar.optJSONObject(i));
                if (a != null) albums.put(a);
            }
            JSONArray pr = res.optJSONObject("playlists") != null ? res.optJSONObject("playlists").optJSONArray("data") : null;
            for (int i = 0; pr != null && i < pr.length(); i++) {
                JSONObject p = parsePlaylist(pr.optJSONObject(i));
                if (p != null) playlists.put(p);
            }
            JSONArray art = res.optJSONObject("artists") != null ? res.optJSONObject("artists").optJSONArray("data") : null;
            for (int i = 0; art != null && i < art.length(); i++) {
                JSONObject r = parseArtist(art.optJSONObject(i));
                if (r != null) artists.put(r);
            }
        }
        return new JSONObject()
            .put("songs", songs)
            .put("albums", albums)
            .put("playlists", playlists)
            .put("artists", artists);
    }

    // -------------------------------------------------------------------------
    // Lyrics (TTML -> LRC + YRC)

    JSONObject fetchLyrics(String rawId, String catalogId, Map<String, String> creds) {
        JSONObject empty = new JSONObject();
        try {
            empty.put("lrc", "").put("yrc", "");
            String sf = storefront(creds);
            String target = catalogId != null ? catalogId.trim() : "";
            if (target.isEmpty() && rawId != null) {
                String clean = rawId.trim();
                if (clean.startsWith("i.")) {
                    Map<String, String> q = new HashMap<>();
                    q.put("include", "catalog");
                    JSONObject lib = requestJson("/v1/me/library/songs/" + clean, "GET", q, null, creds, false, true);
                    JSONArray ld = lib.optJSONArray("data");
                    if (ld != null && ld.length() > 0) {
                        JSONObject f = ld.optJSONObject(0);
                        JSONObject attrs = f.optJSONObject("attributes");
                        JSONObject pp = attrs != null ? attrs.optJSONObject("playParams") : null;
                        if (pp != null) target = pp.optString("catalogId", "");
                        if (target.isEmpty()) {
                            JSONObject rel = f.optJSONObject("relationships");
                            JSONArray cd = (rel != null && rel.optJSONObject("catalog") != null) ? rel.optJSONObject("catalog").optJSONArray("data") : null;
                            if (cd != null && cd.length() > 0) target = cd.optJSONObject(0).optString("id", "");
                        }
                    }
                } else {
                    target = clean;
                }
            }
            if (target.isEmpty()) return empty;
            Map<String, String> q = new HashMap<>();
            q.put("extend", "ttmlLocalizations");
            for (String ep : new String[]{"syllable-lyrics", "lyrics"}) {
                try {
                    JSONObject json = requestJson("/v1/catalog/" + sf + "/songs/" + target + "/" + ep, "GET", q, null, creds, false, true);
                    JSONArray d = json.optJSONArray("data");
                    if (d != null && d.length() > 0) {
                        JSONObject attrs = d.optJSONObject(0).optJSONObject("attributes");
                        String ttml = attrs != null ? attrs.optString("ttml", "") : "";
                        if (!ttml.isEmpty()) {
                            JSONObject parsed = parseTtml(ttml);
                            if (!parsed.optString("lrc", "").isEmpty()) return parsed;
                        }
                    }
                } catch (Exception ignored) {
                }
            }
        } catch (Exception ignored) {
        }
        return empty;
    }

    // -------------------------------------------------------------------------
    // Mutations

    void likeSong(String catalogId, boolean liked, Map<String, String> creds) throws Exception {
        if (catalogId == null || catalogId.isEmpty()) return;
        Map<String, String> q = new HashMap<>();
        q.put("ids[songs]", catalogId);
        if (liked) {
            try { requestJson("/v1/me/favorites", "POST", q, null, creds, false, true); } catch (Exception ignored) {}
            try {
                JSONObject body = new JSONObject().put("type", "rating").put("attributes", new JSONObject().put("value", 1));
                requestJson("/v1/me/ratings/songs/" + catalogId, "PUT", null, body, creds, false, true);
            } catch (Exception ignored) {}
        } else {
            try { requestJson("/v1/me/favorites", "DELETE", q, null, creds, false, true); } catch (Exception ignored) {}
            try { requestJson("/v1/me/ratings/songs/" + catalogId, "DELETE", null, null, creds, false, true); } catch (Exception ignored) {}
        }
    }

    JSONObject createPlaylist(String name, Map<String, String> creds) throws Exception {
        JSONObject body = new JSONObject().put("attributes", new JSONObject().put("name", name));
        JSONObject json = requestJson("/v1/me/library/playlists", "POST", null, body, creds, false, true);
        JSONArray data = json.optJSONArray("data");
        if (data != null && data.length() > 0) {
            JSONObject pl = parsePlaylist(data.optJSONObject(0));
            if (pl != null) {
                pl.put("owned", true);
                return pl;
            }
        }
        return new JSONObject().put("id", "p." + stableId("am-pl-" + name)).put("platform", "applemusic").put("name", name).put("owned", true);
    }

    void addTracksToPlaylist(String playlistId, List<String> catalogIds, Map<String, String> creds) throws Exception {
        JSONArray data = new JSONArray();
        for (String cid : catalogIds) {
            if (cid != null && !cid.isEmpty()) {
                data.put(new JSONObject().put("id", cid).put("type", "songs"));
            }
        }
        if (data.length() == 0) return;
        requestJson("/v1/me/library/playlists/" + playlistId + "/tracks", "POST", null, new JSONObject().put("data", data), creds, false, true);
    }

    // -------------------------------------------------------------------------
    // Parsers

    private static JSONObject parseSong(JSONObject item, JSONObject albumOverride) {
        if (item == null) return null;
        String rawId = item.optString("id", "");
        JSONObject attrs = item.optJSONObject("attributes");
        if (rawId.isEmpty() || attrs == null) return null;
        String title = attrs.optString("name", "");
        if (title.isEmpty()) return null;

        JSONObject pp = attrs.optJSONObject("playParams");
        String catalogId = pp != null ? pp.optString("catalogId", "") : "";
        if (catalogId.isEmpty()) {
            JSONObject rel = item.optJSONObject("relationships");
            JSONArray cd = (rel != null && rel.optJSONObject("catalog") != null) ? rel.optJSONObject("catalog").optJSONArray("data") : null;
            if (cd != null && cd.length() > 0) catalogId = cd.optJSONObject(0).optString("id", "");
        }
        if (catalogId.isEmpty() && !rawId.startsWith("i.")) catalogId = rawId;
        String primaryId = !catalogId.isEmpty() ? catalogId : rawId;

        String artistName = attrs.optString("artistName", "");
        JSONArray artists = new JSONArray();
        try {
            JSONObject rel = item.optJSONObject("relationships");
            JSONArray arData = (rel != null && rel.optJSONObject("artists") != null) ? rel.optJSONObject("artists").optJSONArray("data") : null;
            if (arData != null && arData.length() > 0) {
                for (int i = 0; i < arData.length(); i++) {
                    JSONObject ar = parseArtist(arData.optJSONObject(i));
                    if (ar != null) artists.put(ar);
                }
            } else if (!artistName.isEmpty()) {
                artists.put(new JSONObject().put("id", String.valueOf(stableId("am-ar-" + artistName))).put("name", artistName).put("platform", "applemusic"));
            }

            String cover = artworkUrl(attrs.optJSONObject("artwork"), 600);
            if (cover.isEmpty() && albumOverride != null) cover = albumOverride.optString("coverUrl", "");
            String albumName = attrs.optString("albumName", albumOverride != null ? albumOverride.optString("name", "") : "");
            String albumId = albumOverride != null ? albumOverride.optString("id", "") : "";
            if (albumId.isEmpty() && rel != null && rel.optJSONObject("albums") != null) {
                JSONArray ad = rel.optJSONObject("albums").optJSONArray("data");
                if (ad != null && ad.length() > 0) albumId = ad.optJSONObject(0).optString("id", "");
            }
            long dt = Math.max(0L, attrs.optLong("durationInMillis", 0L));

            return new JSONObject()
                .put("id", stableId("am-song-" + primaryId))
                .put("platform", "applemusic")
                .put("appleMusicId", rawId)
                .put("appleMusicCatalogId", catalogId)
                .put("name", title)
                .put("artists", artists)
                .put("artist", artistName)
                .put("album", new JSONObject().put("id", albumId).put("name", albumName).put("picUrl", cover).put("platform", "applemusic"))
                .put("coverUrl", cover)
                .put("dt", dt)
                .put("duration", dt);
        } catch (Exception e) {
            return null;
        }
    }

    private static JSONObject parsePlaylist(JSONObject item) {
        if (item == null) return null;
        String pid = item.optString("id", "");
        JSONObject attrs = item.optJSONObject("attributes");
        if (pid.isEmpty() || attrs == null) return null;
        String name = attrs.optString("name", "");
        if (name.isEmpty()) return null;
        JSONObject descObj = attrs.optJSONObject("description");
        String desc = descObj != null ? firstNonEmpty(descObj.optString("standard", ""), descObj.optString("short", "")) : "";
        try {
            return new JSONObject()
                .put("id", pid)
                .put("platform", "applemusic")
                .put("name", name)
                .put("coverUrl", artworkUrl(attrs.optJSONObject("artwork"), 600))
                .put("description", desc)
                .put("creatorName", attrs.optString("curatorName", "Apple Music"))
                .put("trackCount", 0)
                .put("owned", attrs.optBoolean("canEdit", false));
        } catch (Exception e) {
            return null;
        }
    }

    private static JSONObject parseAlbum(JSONObject item) {
        if (item == null) return null;
        String aid = item.optString("id", "");
        JSONObject attrs = item.optJSONObject("attributes");
        if (aid.isEmpty() || attrs == null) return null;
        String name = attrs.optString("name", "");
        if (name.isEmpty()) return null;
        try {
            return new JSONObject()
                .put("id", aid)
                .put("platform", "applemusic")
                .put("name", name)
                .put("coverUrl", artworkUrl(attrs.optJSONObject("artwork"), 600))
                .put("artist", new JSONObject().put("name", attrs.optString("artistName", "")))
                .put("trackCount", attrs.optInt("trackCount", 0));
        } catch (Exception e) {
            return null;
        }
    }

    private static JSONObject parseArtist(JSONObject item) {
        if (item == null) return null;
        String id = item.optString("id", "");
        JSONObject attrs = item.optJSONObject("attributes");
        if (id.isEmpty() || attrs == null) return null;
        String name = attrs.optString("name", "");
        if (name.isEmpty()) return null;
        try {
            return new JSONObject()
                .put("id", id)
                .put("platform", "applemusic")
                .put("name", name)
                .put("coverUrl", artworkUrl(attrs.optJSONObject("artwork"), 400));
        } catch (Exception e) {
            return null;
        }
    }

    private static String artworkUrl(JSONObject artwork, int size) {
        if (artwork == null) return "";
        String url = artwork.optString("url", "");
        if (url.isEmpty()) return "";
        url = url.replace("{w}", String.valueOf(size))
            .replace("{h}", String.valueOf(size))
            .replace("{f}", "jpg");
        if (url.startsWith("//")) url = "https:" + url;
        return url;
    }

    private static JSONObject parseTtml(String ttml) throws Exception {
        Matcher pm = P_TAG_RE.matcher(ttml);
        List<long[]> lineTimes = new ArrayList<>();
        List<String> lineTexts = new ArrayList<>();
        List<List<Object[]>> lineTokens = new ArrayList<>();

        while (pm.find()) {
            String head = pm.group(1);
            String body = pm.group(2);
            String role = firstNonEmpty(xmlAttr(head, "ttm:role"), xmlAttr(head, "itunes:role"));
            if (role.startsWith("x-")) continue;
            long begin = parseTtmlMs(xmlAttr(head, "begin"));
            if (begin < 0) continue;
            long end = parseTtmlMs(xmlAttr(head, "end"));

            Matcher sm = SPAN_TAG_RE.matcher(body);
            List<Object[]> tokens = new ArrayList<>();
            int spanCount = 0;
            while (sm.find()) {
                spanCount++;
                String sh = sm.group(1);
                String sb = sm.group(2);
                String sr = firstNonEmpty(xmlAttr(sh, "ttm:role"), xmlAttr(sh, "itunes:role"));
                if (sr.startsWith("x-")) continue;
                String st = cleanXml(sb);
                if (!st.isEmpty()) {
                    tokens.add(new Object[]{st, parseTtmlMs(xmlAttr(sh, "begin")), parseTtmlMs(xmlAttr(sh, "end"))});
                }
            }
            String text;
            if (tokens.isEmpty()) {
                if (spanCount > 0) continue;
                text = cleanXml(body).trim();
                if (text.isEmpty()) continue;
                tokens.add(new Object[]{text, -1L, -1L});
            } else {
                StringBuilder sb = new StringBuilder();
                for (Object[] tk : tokens) sb.append((String) tk[0]);
                text = sb.toString().trim();
                if (text.isEmpty()) continue;
            }
            lineTimes.add(new long[]{begin, end});
            lineTexts.add(text);
            lineTokens.add(tokens);
        }

        StringBuilder lrc = new StringBuilder();
        StringBuilder yrc = new StringBuilder();
        int wordLevel = 0;
        for (int i = 0; i < lineTimes.size(); i++) {
            long begin = lineTimes.get(i)[0];
            long end = lineTimes.get(i)[1];
            long nextBegin = (i + 1 < lineTimes.size()) ? lineTimes.get(i + 1)[0] : (begin + 4000L);
            long lineEnd = Math.max(begin + 500L, end >= 0 ? end : nextBegin);
            if (lrc.length() > 0) lrc.append('\n');
            lrc.append(formatTimestamp(begin)).append(lineTexts.get(i));

            List<Object[]> tokens = lineTokens.get(i);
            boolean allTimed = !tokens.isEmpty();
            for (Object[] tk : tokens) {
                if ((Long) tk[1] < 0) { allTimed = false; break; }
            }
            if (allTimed) {
                wordLevel++;
                if (yrc.length() > 0) yrc.append('\n');
                yrc.append('[').append(begin).append(',').append(lineEnd - begin).append(']');
                for (int k = 0; k < tokens.size(); k++) {
                    Object[] tk = tokens.get(k);
                    long tStart = (Long) tk[1];
                    long tEnd = (Long) tk[2];
                    long nextTok = (k + 1 < tokens.size()) ? (Long) tokens.get(k + 1)[1] : lineEnd;
                    long finalEnd = Math.max(tStart + 80L, tEnd >= 0 ? tEnd : (nextTok >= 0 ? nextTok : lineEnd));
                    String safe = ((String) tk[0]).replace("(", "（").replace(")", "）");
                    yrc.append('(').append(tStart).append(',').append(finalEnd - tStart).append(')').append(safe);
                }
            }
        }
        boolean useYrc = wordLevel >= 2 && wordLevel * 2 >= lineTimes.size();
        return new JSONObject().put("lrc", lrc.toString()).put("yrc", useYrc ? yrc.toString() : "");
    }

    private static String xmlAttr(String head, String name) {
        if (head == null) return "";
        Matcher m = Pattern.compile("\\b" + Pattern.quote(name) + "\\s*=\\s*\"([^\"]*)\"").matcher(head);
        return m.find() ? m.group(1) : "";
    }

    private static long parseTtmlMs(String raw) {
        if (raw == null || raw.trim().isEmpty()) return -1L;
        String s = raw.trim();
        try {
            if (s.endsWith("ms")) return Math.round(Double.parseDouble(s.substring(0, s.length() - 2)));
            if (s.endsWith("s")) return Math.round(Double.parseDouble(s.substring(0, s.length() - 1)) * 1000.0);
            String[] p = s.split(":");
            if (p.length == 3) return Math.round((Double.parseDouble(p[0]) * 3600 + Double.parseDouble(p[1]) * 60 + Double.parseDouble(p[2])) * 1000.0);
            if (p.length == 2) return Math.round((Double.parseDouble(p[0]) * 60 + Double.parseDouble(p[1])) * 1000.0);
            return Math.round(Double.parseDouble(s) * 1000.0);
        } catch (Exception e) {
            return -1L;
        }
    }

    private static String cleanXml(String raw) {
        return raw.replaceAll("<[^>]+>", "")
            .replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")
            .replace("&quot;", "\"").replace("&#39;", "'").replace("&apos;", "'");
    }

    private static String formatTimestamp(long ms) {
        long clamped = Math.max(0L, ms);
        long mins = clamped / 60_000L;
        long secs = (clamped / 1000L) % 60L;
        long cs = (clamped / 10L) % 100L;
        return String.format(Locale.US, "[%02d:%02d.%02d]", mins, secs, cs);
    }

    private static String regionLabel(String sf) {
        if (sf == null) return "";
        String k = sf.toLowerCase(Locale.US);
        Map<String, String> zh = new HashMap<>();
        zh.put("cn", "国区"); zh.put("us", "美区"); zh.put("hk", "港区"); zh.put("mo", "澳门"); zh.put("tw", "台湾");
        zh.put("jp", "日区"); zh.put("kr", "韩区"); zh.put("sg", "新加坡"); zh.put("au", "澳区"); zh.put("gb", "英区");
        String label = zh.get(k);
        return label != null ? I18n.t(label, k.toUpperCase(Locale.US)) : k.toUpperCase(Locale.US);
    }

    private static String firstNonEmpty(String... values) {
        for (String v : values) {
            if (v != null && !v.trim().isEmpty()) return v.trim();
        }
        return "";
    }

    private static long stableId(String seed) {
        try {
            byte[] h = MessageDigest.getInstance("SHA-256").digest(seed.getBytes(StandardCharsets.UTF_8));
            long v = 0;
            for (int i = 0; i < 6; i++) v = (v << 8) | (h[i] & 0xFFL);
            return (v & 0x0FFF_FFFF_FFFFL) + 12_000_000_000L;
        } catch (Exception e) {
            return Math.abs((long) seed.hashCode()) + 12_000_000_000L;
        }
    }

    private static String enc(String s) {
        try { return URLEncoder.encode(s == null ? "" : s, "UTF-8").replace("+", "%20"); }
        catch (Exception e) { return ""; }
    }

    private static JSONObject safeJson(String text) {
        if (text == null || text.trim().isEmpty()) return new JSONObject();
        try { return new JSONObject(text); } catch (Exception e) { return new JSONObject(); }
    }

    private static final class HttpResult {
        final int status;
        final String body;
        HttpResult(int status, String body) { this.status = status; this.body = body; }
    }

    private static HttpResult httpRequest(String url, String method, byte[] body, Map<String, String> headers, int timeoutMs) throws Exception {
        HttpURLConnection conn = (HttpURLConnection) new URL(url).openConnection();
        conn.setRequestMethod(method);
        conn.setConnectTimeout(timeoutMs);
        conn.setReadTimeout(timeoutMs);
        if (headers != null) {
            for (Map.Entry<String, String> e : headers.entrySet()) {
                conn.setRequestProperty(e.getKey(), e.getValue());
            }
        }
        if (body != null) {
            conn.setDoOutput(true);
            try (OutputStream os = conn.getOutputStream()) { os.write(body); }
        }
        int status = conn.getResponseCode();
        InputStream is = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
        StringBuilder sb = new StringBuilder();
        if (is != null) {
            try (BufferedReader br = new BufferedReader(new InputStreamReader(is, StandardCharsets.UTF_8))) {
                String line;
                while ((line = br.readLine()) != null) sb.append(line).append('\n');
            }
        }
        conn.disconnect();
        return new HttpResult(status, sb.toString().trim());
    }
}

package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;
import android.util.Base64;
import java.io.BufferedReader;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Random;
import java.util.Set;
import java.util.TimeZone;
import java.util.UUID;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import org.json.JSONArray;
import org.json.JSONObject;

/**
 * Spotify protocol client for Android: OAuth PKCE + Web Player (sp_dc + TOTP) auth,
 * Pathfinder GraphQL queries with dual-hash fallback, library/playlists/albums/artists/search,
 * home recommendations, personal FM, color-lyrics, and playlist/like mutations.
 * Note: Spotify does not expose direct audio streams; playback uses alternate logged-in
 * platforms or custom sources via PlaybackService.
 */
final class SpotifyMusicApi {
    static final String CLIENT_ID = "65b708073fc0480ea92a077233ca87bd";
    static final String REDIRECT_URI = "http://127.0.0.1:5588/login";
    static final String WEB_LOGIN_URL = "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F";
    static final String AUTHORIZE_URL = "https://accounts.spotify.com/authorize";
    static final String TOKEN_URL = "https://accounts.spotify.com/api/token";
    static final String QUERY_URL = "https://api-partner.spotify.com/pathfinder/v2/query";
    static final String SPCLIENT_BASE = "https://spclient.wg.spotify.com";
    static final String WEB_TOKEN_URL = "https://open.spotify.com/api/token";
    static final String CLIENT_TOKEN_URL = "https://clienttoken.spotify.com/v1/clienttoken";
    static final String SERVER_TIME_URL = "https://open.spotify.com/api/server-time";
    static final String WEB_APP_VERSION = "1.2.52.442.g04c75e96";
    static final String WEB_PREFIX = "spdc:";
    static final String LIKED_ID = "liked";
    static final String WEB_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36";
    static final String SCOPES = "playlist-read playlist-read-private playlist-read-collaborative playlist-modify playlist-modify-private playlist-modify-public user-library-read user-library-modify user-read-private";

    private static final String MADE_FOR_ACCOUNT = "spotify:page:0JQ5DAt0tbjZptfcdMSKl3";
    private static final String TOTP_PREFS = "spotify_totp_cache";
    private static final String TOTP_KEY = "dict_json";
    private static final long RENEW_AHEAD_MS = 60_000L;
    private static final int PAGE_ROWS = 500;
    private static final int LIBRARY_ROWS = 100;
    private static final int MAX_ROWS = 20_000;
    private static final int SEARCH_ROWS = 50;
    private static final int SEARCH_MAX_ROWS = 300;
    private static final int SONGS_PER_CHANGE = 100;

    private static final Pattern ID_PATTERN = Pattern.compile("^[0-9A-Za-z]{22}$");
    private static final Pattern LINKED_PLAYLIST = Pattern.compile("(?:open\\.spotify\\.com/(?:intl-[\\w-]+/)?(?:embed/)?playlist/|spotify:(?:user:[^:\\s]+:)?playlist:)([0-9A-Za-z]{22})(?![0-9A-Za-z])");
    private static final Pattern NEXT_DATA = Pattern.compile("<script id=\"__NEXT_DATA__\"[^>]*>([\\s\\S]*?)</script>");

    private static final String[] SECRETS_URLS = new String[]{
        "https://raw.githubusercontent.com/xyloflake/spot-secrets-go/refs/heads/main/secrets/secretDict.json",
        "https://cdn.jsdelivr.net/gh/xyloflake/spot-secrets-go@main/secrets/secretDict.json",
        "https://fastly.jsdelivr.net/gh/xyloflake/spot-secrets-go@main/secrets/secretDict.json",
        "https://gcore.jsdelivr.net/gh/xyloflake/spot-secrets-go@main/secrets/secretDict.json"
    };

    private static final Map<String, int[]> BUILTIN_TOTP = new LinkedHashMap<>();
    private static final Map<String, String> QUERIES = new HashMap<>();
    private static final Map<String, String> QUERIES_WEB = new HashMap<>();

    static {
        BUILTIN_TOTP.put("59", new int[]{123,105,79,70,110,59,52,125,60,49,80,70,89,75,80,86,63,53,123,37,117,49,52,93,77,62,47,86,48,104,68,72});
        BUILTIN_TOTP.put("60", new int[]{79,109,69,123,90,65,46,74,94,34,58,48,70,71,92,85,122,63,91,64,87,87});
        BUILTIN_TOTP.put("61", new int[]{44,55,47,42,70,40,34,114,76,74,50,111,120,97,75,76,94,102,43,69,49,120,118,80,64,78});

        QUERIES.put("profileAttributes", "53bcb064f6cd18c23f752bc324a791194d20df612d8e1239c735144ab0399ced");
        QUERIES.put("libraryV3", "390c78e5b951029bad359785e69b07b536a509c581cbcd0aded5e5067f187455");
        QUERIES.put("fetchLibraryTracks", "087278b20b743578a6262c2b0b4bcd20d879c503cc359a2285baf083ef944240");
        QUERIES.put("fetchPlaylist", "cd2275433b29f7316176e7b5b5e098ae7744724e1a52d63549c76636b3257749");
        QUERIES.put("getAlbum", "b9bfabef66ed756e5e13f68a942deb60bd4125ec1f1be8cc42769dc0259b4b10");
        QUERIES.put("queryArtistOverview", "7f86ff63e38c24973a2842b672abe44c910c1973978dc8a4a0cb648edef34527");
        QUERIES.put("queryArtistDiscographyAll", "5e07d323febb57b4a56a42abbf781490e58764aa45feb6e3dc0591564fc56599");
        QUERIES.put("searchTracks", "bc1ca2fcd0ba1013a0fc88e6cc4f190af501851e3dafd3e1ef85840297694428");
        QUERIES.put("getTrack", "612585ae06ba435ad26369870deaae23b5c8800a256cd8a57e08eddc25a37294");
        QUERIES.put("areEntitiesInLibrary", "134337999233cc6fdd6b1e6dbf94841409f04a946c5c7b744b09ba0dfe5a85ed");
        QUERIES.put("home", "3357ffed7961629ba92b4e0a41514e4d5004a14355c964c23ce442205c9e44a1");
        QUERIES.put("homeSection", "d62af2714f2623c923cc9eeca4b9545b4363abaa9188a9e94e2b63b823419a2c");
        QUERIES.put("browsePage", "f5c4e6d668f5716464a231c1cc8b22c1cbf6ad68b09929fd7de813a30581298b");
        QUERIES.put("queryWhatsNewFeed", "3b53dede3c6054e8b7c962dd280eb6761c5d1c82b06b039f4110d76a62b4966b");
        QUERIES.put("addToLibrary", "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148");
        QUERIES.put("removeFromLibrary", "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148");
        QUERIES.put("addItemsToRootlist", "bd9c5cae1ee80ebca05d7ed12fd394216f49a20ce72d9dc762868df0f14522ea");
        QUERIES.put("removeItemsFromRootlist", "3422f1866532820a1d8d0560f88542dbdbd35d0377ee5ecd49593590f5f1e86b");
        QUERIES.put("addToPlaylist", "47b2a1234b17748d332dd0431534f22450e9ecbb3d5ddcdacbd83368636a0990");
        QUERIES.put("removeFromPlaylist", "47b2a1234b17748d332dd0431534f22450e9ecbb3d5ddcdacbd83368636a0990");

        QUERIES_WEB.put("profileAttributes", "08ffb4730af3746e04a8301396f20875dbbce10c75243803091a9274eacc8ac0");
        QUERIES_WEB.put("libraryV3", "83c39c86ce0bd2f045ba068154ef1bf7a75483951fa1c7f1bf28a77b9540f38c");
        QUERIES_WEB.put("fetchPlaylist", "9d10e82a075b6d371a5a8161fc8b1b802ca55971d52bb79d127a0251a432c57e");
        QUERIES_WEB.put("getAlbum", "0b6ce3511e1b02e4a40fa95440f992acbe85080eb308af9194322d708fc1914f");
        QUERIES_WEB.put("queryArtistOverview", "eafb1620d783ece118e72fbfede2b0064483e029d3c1aafafa1c2de0e25a89e7");
        QUERIES_WEB.put("searchTracks", "b02683192a98dde7966b5e6655a79eeb62713eab703eda9902c932818dd52751");
        QUERIES_WEB.put("getTrack", "e7b1bf4e95cb3d733d48b442f93006e9712fd504e8b88d7a82e6e3bac9306a6b");
        QUERIES_WEB.put("areEntitiesInLibrary", "134337999233cc6fdd6b1e6dbf94841409f04a946c5c7b744b09ba0dfe5a85ed");
        QUERIES_WEB.put("home", "b15801631eddd11480e2ffff75f2e7e68678c3f2fa4e9893829ee6b7dff1ff0b");
        QUERIES_WEB.put("homeSection", "b15801631eddd11480e2ffff75f2e7e68678c3f2fa4e9893829ee6b7dff1ff0b");
        QUERIES_WEB.put("queryWhatsNewFeed", "d889c8c936ab192af8ced595427f5ba2acdf63478fdc0a181c8d477f8322630e");
        QUERIES_WEB.put("addToLibrary", "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148");
        QUERIES_WEB.put("removeFromLibrary", "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148");
        QUERIES_WEB.put("addToPlaylist", "b907ad6b088d5bf7680fa81198996d58398c2d55dfcdf59fcc959e0be98a418a");
        QUERIES_WEB.put("removeFromPlaylist", "b907ad6b088d5bf7680fa81198996d58398c2d55dfcdf59fcc959e0be98a418a");
    }

    private final Context ctx;
    private final Map<String, TokenBundle> tokenCache = new HashMap<>();
    private final String deviceId = UUID.randomUUID().toString().replace("-", "");
    private String cachedClientToken = "";
    private String cachedClientTokenId = "";
    private long cachedClientTokenExpires = 0L;
    private final Set<String> fmAsked = new HashSet<>();
    private final Set<String> fmGone = new HashSet<>();
    private final List<JSONObject> fmQueue = new ArrayList<>();
    private final Random random = new Random();

    static final class TokenBundle {
        final String access;
        final String refresh;
        final long expiresAtMs;
        final String clientId;
        TokenBundle(String access, String refresh, long expiresAtMs, String clientId) {
            this.access = access;
            this.refresh = refresh;
            this.expiresAtMs = expiresAtMs;
            this.clientId = clientId == null ? "" : clientId;
        }
    }

    static final class AuthRequest {
        final String url;
        final String verifier;
        final String state;
        AuthRequest(String url, String verifier, String state) {
            this.url = url;
            this.verifier = verifier;
            this.state = state;
        }
    }

    SpotifyMusicApi(Context ctx) {
        this.ctx = ctx.getApplicationContext();
    }

    // -------------------------------------------------------------------------
    // Auth & Token Helpers

    static AuthRequest createAuthorizeRequest() {
        String verifier = randomBase64Url(64);
        String state = randomBase64Url(16);
        String challenge = sha256Base64Url(verifier);
        String url = AUTHORIZE_URL
            + "?response_type=code"
            + "&client_id=" + enc(CLIENT_ID)
            + "&redirect_uri=" + enc(REDIRECT_URI)
            + "&scope=" + enc(SCOPES)
            + "&code_challenge_method=S256"
            + "&code_challenge=" + enc(challenge)
            + "&state=" + enc(state);
        return new AuthRequest(url, verifier, state);
    }

    synchronized JSONObject completeLogin(String code, String verifier, String spDc) throws Exception {
        TokenBundle bundle;
        if (code != null && !code.isEmpty()) {
            Map<String, String> fields = new LinkedHashMap<>();
            fields.put("grant_type", "authorization_code");
            fields.put("code", code);
            fields.put("redirect_uri", REDIRECT_URI);
            fields.put("code_verifier", verifier);
            bundle = requestOAuthTokens(fields, "");
        } else if (spDc != null && !spDc.isEmpty()) {
            bundle = requestWebToken(spDc);
        } else {
            throw new IllegalStateException(I18n.t("尚未检测到 Spotify 登录状态，请先完成登录", "Spotify sign-in not detected yet. Please finish signing in first."));
        }
        String grant = UUID.randomUUID().toString();
        tokenCache.put(grant, bundle);
        JSONObject tmpCreds = new JSONObject()
            .put("grant", grant)
            .put("refresh_token", bundle.refresh)
            .put("access_token", bundle.access)
            .put("expires_at", bundle.expiresAtMs)
            .put("client_id", bundle.clientId);
        JSONObject profile = readProfile(tmpCreds);
        String uid = profile.optString("userid", "");
        if (uid.isEmpty()) {
            throw new IllegalStateException(I18n.t("Spotify 没有返回账号信息", "Spotify did not return account info"));
        }
        JSONObject creds = new JSONObject()
            .put("userid", uid)
            .put("grant", grant)
            .put("refresh_token", bundle.refresh)
            .put("access_token", bundle.access)
            .put("expires_at", bundle.expiresAtMs)
            .put("client_id", bundle.clientId)
            .put("nickname", profile.optString("nickname", "Spotify"))
            .put("avatar", profile.optString("avatar", ""));
        return creds;
    }

    synchronized TokenBundle accessTokenBundle(JSONObject creds, String stale) throws Exception {
        if (creds == null) throw new IllegalStateException(I18n.t("请先登录 Spotify", "Please sign in to Spotify"));
        String grant = creds.optString("grant", creds.optString("userid", "default"));
        long now = System.currentTimeMillis();
        TokenBundle cached = tokenCache.get(grant);
        if (cached == null && !creds.optString("access_token", "").isEmpty()) {
            cached = new TokenBundle(
                creds.optString("access_token"),
                creds.optString("refresh_token"),
                creds.optLong("expires_at", 0),
                creds.optString("client_id", "")
            );
            tokenCache.put(grant, cached);
        }
        if (cached != null && !cached.access.isEmpty() && !cached.access.equals(stale)
            && cached.expiresAtMs - now > RENEW_AHEAD_MS) {
            return cached;
        }
        String refresh = cached != null && !cached.refresh.isEmpty() ? cached.refresh : creds.optString("refresh_token", "");
        if (refresh.isEmpty()) throw new IllegalStateException(I18n.t("Spotify 登录已失效，请重新登录", "Spotify session expired. Please sign in again."));
        TokenBundle next;
        if (refresh.startsWith(WEB_PREFIX)) {
            next = requestWebToken(refresh.substring(WEB_PREFIX.length()));
        } else {
            Map<String, String> fields = new LinkedHashMap<>();
            fields.put("grant_type", "refresh_token");
            fields.put("refresh_token", refresh);
            next = requestOAuthTokens(fields, refresh);
        }
        tokenCache.put(grant, next);
        return next;
    }

    private synchronized String getClientToken(String clientId, boolean forceRefresh) {
        String resolvedId = (clientId == null || clientId.isEmpty()) ? "d8a5ed958d274c2e8ee717e6a4b0971d" : clientId;
        long now = System.currentTimeMillis();
        if (!forceRefresh && !cachedClientToken.isEmpty()
            && resolvedId.equals(cachedClientTokenId)
            && cachedClientTokenExpires - now > RENEW_AHEAD_MS) {
            return cachedClientToken;
        }
        try {
            JSONObject jsSdk = new JSONObject()
                .put("device_brand", "unknown")
                .put("device_model", "unknown")
                .put("os", "windows")
                .put("os_version", "NT 10.0")
                .put("device_id", deviceId)
                .put("device_type", "computer");
            JSONObject payload = new JSONObject().put("client_data", new JSONObject()
                .put("client_version", WEB_APP_VERSION)
                .put("client_id", resolvedId)
                .put("js_sdk_data", jsSdk));
            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("Accept", "application/json");
            headers.put("Content-Type", "application/json");
            headers.put("User-Agent", WEB_UA);
            headers.put("Origin", "https://open.spotify.com");
            headers.put("Referer", "https://open.spotify.com/");
            HttpResult res = httpRequest(CLIENT_TOKEN_URL, "POST", payload.toString().getBytes(StandardCharsets.UTF_8), headers, 12000);
            if (res.status >= 200 && res.status < 300) {
                JSONObject granted = safeJson(res.body).optJSONObject("granted_token");
                String tok = granted != null ? granted.optString("token", "") : "";
                if (!tok.isEmpty()) {
                    long ttl = Math.max(300L, Math.min(granted.optLong("refresh_after_seconds", 3600L), granted.optLong("expires_after_seconds", 3600L)));
                    cachedClientToken = tok;
                    cachedClientTokenId = resolvedId;
                    cachedClientTokenExpires = now + ttl * 1000L;
                    return tok;
                }
            }
        } catch (Exception ignored) {}
        return "";
    }

    private TokenBundle requestOAuthTokens(Map<String, String> fields, String keptRefresh) throws Exception {
        StringBuilder sb = new StringBuilder();
        fields.put("client_id", CLIENT_ID);
        boolean first = true;
        for (Map.Entry<String, String> e : fields.entrySet()) {
            if (!first) sb.append('&');
            first = false;
            sb.append(enc(e.getKey())).append('=').append(enc(e.getValue()));
        }
        HttpResult res = httpRequest(TOKEN_URL, "POST", sb.toString().getBytes(StandardCharsets.UTF_8),
            Collections.singletonMap("Content-Type", "application/x-www-form-urlencoded"), 15000);
        JSONObject body = safeJson(res.body);
        if ("invalid_grant".equals(body.optString("error"))) {
            throw new IllegalStateException(I18n.t("Spotify 登录已失效，请重新登录", "Spotify session expired. Please sign in again."));
        }
        String access = body.optString("access_token", "");
        String refresh = body.optString("refresh_token", "");
        if (refresh.isEmpty()) refresh = keptRefresh;
        if (res.status < 200 || res.status >= 300 || access.isEmpty() || refresh.isEmpty()) {
            throw new IllegalStateException("Spotify token error HTTP " + res.status);
        }
        long expiresIn = Math.max(60L, body.optLong("expires_in", 3600L));
        return new TokenBundle(access, refresh, System.currentTimeMillis() + expiresIn * 1000L, "");
    }

    private TokenBundle requestWebToken(String spDc) throws Exception {
        if (spDc == null || spDc.isEmpty()) {
            throw new IllegalStateException(I18n.t("Spotify 登录已失效，请重新登录", "Spotify session expired. Please sign in again."));
        }
        TotpSecret secret = latestTotpSecret();
        if (secret == null) {
            refreshTotpSecrets();
            secret = latestTotpSecret();
        }
        if (secret == null) throw new IllegalStateException("Missing Spotify TOTP secret");

        int lastHttp = 0;
        for (int attempt = 0; attempt < 3; attempt++) {
            long serverNow = fetchServerTimeMs();
            long localNow = System.currentTimeMillis();
            String url = WEB_TOKEN_URL
                + "?reason=init&productType=web-player"
                + "&totp=" + totpCode(secret.bytes, localNow)
                + "&totpServer=" + totpCode(secret.bytes, serverNow)
                + "&totpVer=" + enc(secret.version);
            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("User-Agent", WEB_UA);
            headers.put("Accept", "application/json");
            headers.put("Accept-Language", "en-US,en;q=0.9");
            headers.put("App-Platform", "WebPlayer");
            headers.put("Origin", "https://open.spotify.com/");
            headers.put("Referer", "https://open.spotify.com/");
            headers.put("Cookie", "sp_dc=" + spDc);

            HttpResult res = httpRequest(url, "GET", null, headers, 12000);
            lastHttp = res.status;
            JSONObject body = safeJson(res.body);
            if (res.status >= 200 && res.status < 300) {
                if (body.optBoolean("isAnonymous", false)) {
                    throw new IllegalStateException(I18n.t("Spotify 尚未完成登录，请先在页面完成验证", "Spotify sign-in not finished yet. Please complete verification."));
                }
                String access = body.optString("accessToken", "");
                if (!access.isEmpty()) {
                    long exp = body.optLong("accessTokenExpirationTimestampMs", 0L);
                    if (exp <= localNow) exp = localNow + 30L * 60_000L;
                    return new TokenBundle(access, WEB_PREFIX + spDc, exp, body.optString("clientId", ""));
                }
            }
            if (res.status == 401 || res.status == 403) {
                throw new IllegalStateException(I18n.t("Spotify 登录已失效，请重新登录", "Spotify session expired. Please sign in again."));
            }
            if (res.status == 400 || body.optBoolean("totpVerExpired", false)) {
                if (refreshTotpSecrets()) {
                    TotpSecret updated = latestTotpSecret();
                    if (updated != null && !updated.version.equals(secret.version)) {
                        secret = updated;
                        continue;
                    }
                }
                if (attempt == 0) continue;
            }
            break;
        }
        throw new IllegalStateException("Spotify web token failed (HTTP " + lastHttp + ")");
    }

    private static final class TotpSecret {
        final String version;
        final byte[] bytes;
        TotpSecret(String version, byte[] bytes) {
            this.version = version;
            this.bytes = bytes;
        }
    }

    private TotpSecret latestTotpSecret() {
        Map<String, int[]> dict = loadTotpDict();
        String bestVer = "";
        int bestNum = -1;
        for (Map.Entry<String, int[]> e : dict.entrySet()) {
            try {
                int n = Integer.parseInt(e.getKey());
                if (n > bestNum && e.getValue() != null && e.getValue().length > 0) {
                    bestNum = n;
                    bestVer = e.getKey();
                }
            } catch (Exception ignored) {}
        }
        if (bestVer.isEmpty()) return null;
        int[] raw = dict.get(bestVer);
        StringBuilder nums = new StringBuilder();
        for (int i = 0; i < raw.length; i++) {
            int v = raw[i] ^ ((i % 33) + 9);
            if (v < 0 || v > 255) return null;
            nums.append(v);
        }
        return new TotpSecret(bestVer, nums.toString().getBytes(StandardCharsets.UTF_8));
    }

    private Map<String, int[]> loadTotpDict() {
        try {
            SharedPreferences sp = ctx.getSharedPreferences(TOTP_PREFS, Context.MODE_PRIVATE);
            String raw = sp.getString(TOTP_KEY, "");
            if (raw != null && !raw.isEmpty()) {
                JSONObject obj = new JSONObject(raw);
                Map<String, int[]> out = new LinkedHashMap<>();
                Iterator<String> it = obj.keys();
                while (it.hasNext()) {
                    String k = it.next();
                    JSONArray arr = obj.optJSONArray(k);
                    if (arr == null || arr.length() == 0) continue;
                    int[] vals = new int[arr.length()];
                    for (int i = 0; i < arr.length(); i++) vals[i] = arr.optInt(i);
                    out.put(k, vals);
                }
                if (!out.isEmpty()) return out;
            }
        } catch (Exception ignored) {}
        return BUILTIN_TOTP;
    }

    private boolean refreshTotpSecrets() {
        for (String url : SECRETS_URLS) {
            try {
                HttpResult res = httpRequest(url, "GET", null, Collections.singletonMap("Accept", "application/json"), 5000);
                if (res.status >= 200 && res.status < 300 && res.body != null && res.body.startsWith("{")) {
                    JSONObject obj = new JSONObject(res.body);
                    if (obj.length() > 0) {
                        ctx.getSharedPreferences(TOTP_PREFS, Context.MODE_PRIVATE)
                            .edit().putString(TOTP_KEY, res.body).apply();
                        return true;
                    }
                }
            } catch (Exception ignored) {}
        }
        return false;
    }

    private long fetchServerTimeMs() {
        try {
            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("User-Agent", WEB_UA);
            headers.put("Accept", "application/json");
            headers.put("Origin", "https://open.spotify.com/");
            headers.put("Referer", "https://open.spotify.com/");
            HttpResult res = httpRequest(SERVER_TIME_URL, "GET", null, headers, 6000);
            if (res.status >= 200 && res.status < 300) {
                JSONObject obj = safeJson(res.body);
                long raw = obj.optLong("serverTime", 0L);
                if (raw > 0) return raw > 1_000_000_000_000L ? raw : raw * 1000L;
            }
        } catch (Exception ignored) {}
        return System.currentTimeMillis();
    }

    private static String totpCode(byte[] key, long timeMs) throws Exception {
        long counter = Math.max(0L, timeMs / 1000L / 30L);
        byte[] msg = new byte[8];
        for (int i = 7; i >= 0; i--) {
            msg[i] = (byte) (counter & 0xFF);
            counter >>>= 8;
        }
        Mac mac = Mac.getInstance("HmacSHA1");
        mac.init(new SecretKeySpec(key, "HmacSHA1"));
        byte[] digest = mac.doFinal(msg);
        int off = digest[digest.length - 1] & 0x0F;
        int code = ((digest[off] & 0x7F) << 24)
            | ((digest[off + 1] & 0xFF) << 16)
            | ((digest[off + 2] & 0xFF) << 8)
            | (digest[off + 3] & 0xFF);
        return String.format(Locale.US, "%06d", code % 1_000_000);
    }

    // -------------------------------------------------------------------------
    // Pathfinder GraphQL & SPClient Requests

    private JSONObject sendJson(String url, String method, JSONObject jsonBody,
                                Map<String, String> extraHeaders, boolean allow404Null,
                                JSONObject creds) throws Exception {
        TokenBundle bundle = accessTokenBundle(creds, null);
        String ctok = bundle.refresh.startsWith(WEB_PREFIX) ? getClientToken(bundle.clientId, false) : "";
        HttpResult res = execAuth(url, method, jsonBody, extraHeaders, bundle.access, ctok);
        if (res.status == 401) {
            bundle = accessTokenBundle(creds, bundle.access);
            ctok = bundle.refresh.startsWith(WEB_PREFIX) ? getClientToken(bundle.clientId, false) : "";
            res = execAuth(url, method, jsonBody, extraHeaders, bundle.access, ctok);
        } else if (res.status == 403 && bundle.refresh.startsWith(WEB_PREFIX)) {
            ctok = getClientToken(bundle.clientId, true);
            res = execAuth(url, method, jsonBody, extraHeaders, bundle.access, ctok);
        }
        if (res.status == 404 && allow404Null) return null;
        if (res.status < 200 || res.status >= 300) {
            throw new IllegalStateException("Spotify HTTP " + res.status);
        }
        return safeJson(res.body);
    }

    private HttpResult execAuth(String url, String method, JSONObject jsonBody,
                                Map<String, String> extraHeaders, String token, String clientToken) throws Exception {
        Map<String, String> headers = new LinkedHashMap<>();
        headers.put("User-Agent", WEB_UA);
        headers.put("Accept", "application/json");
        headers.put("Accept-Language", I18n.isZh() ? "zh-CN" : "en");
        headers.put("Authorization", "Bearer " + token);
        headers.put("app-platform", "WebPlayer");
        headers.put("spotify-app-version", WEB_APP_VERSION);
        headers.put("Origin", "https://open.spotify.com");
        headers.put("Referer", "https://open.spotify.com/");
        if (clientToken != null && !clientToken.isEmpty()) headers.put("client-token", clientToken);
        if (extraHeaders != null) headers.putAll(extraHeaders);
        byte[] bodyBytes = null;
        if (jsonBody != null) {
            headers.put("Content-Type", "application/json");
            bodyBytes = jsonBody.toString().getBytes(StandardCharsets.UTF_8);
        }
        return httpRequest(url, method, bodyBytes, headers, 18000);
    }

    private JSONObject query(String op, JSONObject variables, JSONObject creds) throws Exception {
        String primary = QUERIES_WEB.containsKey(op) ? QUERIES_WEB.get(op) : QUERIES.get(op);
        if (primary == null) throw new IllegalStateException("Unsupported Spotify op: " + op);
        String fallback = primary.equals(QUERIES_WEB.get(op)) ? QUERIES.get(op) : QUERIES_WEB.get(op);
        JSONObject resp = runPersisted(op, primary, variables, creds);
        JSONArray errors = resp.optJSONArray("errors");
        if (hasPersistedMissing(errors)) {
            if (fallback != null && !fallback.equals(primary)) {
                JSONObject retry = runPersisted(op, fallback, variables, creds);
                if (!hasPersistedMissing(retry.optJSONArray("errors"))) {
                    resp = retry;
                    errors = resp.optJSONArray("errors");
                }
            }
        }
        if (hasPersistedMissing(errors)) {
            throw new IllegalStateException(I18n.t("Spotify 更换了接口，请更新应用", "Spotify changed its API. Please update the app."));
        }
        JSONObject data = resp.optJSONObject("data");
        if (data == null) throw new IllegalStateException(I18n.t("Spotify 没有返回内容", "Spotify returned no data"));
        return data;
    }

    private void mutate(String op, JSONObject variables, JSONObject creds) throws Exception {
        JSONObject data = query(op, variables, creds);
        if (data.length() == 0) throw new IllegalStateException(I18n.t("Spotify 没有接受这次修改", "Spotify did not accept the change"));
    }

    private JSONObject runPersisted(String op, String hash, JSONObject variables, JSONObject creds) throws Exception {
        JSONObject payload = new JSONObject()
            .put("variables", variables != null ? variables : new JSONObject())
            .put("operationName", op)
            .put("extensions", new JSONObject().put("persistedQuery", new JSONObject().put("version", 1).put("sha256Hash", hash)));
        JSONObject res = sendJson(QUERY_URL, "POST", payload, null, false, creds);
        return res != null ? res : new JSONObject();
    }

    private static boolean hasPersistedMissing(JSONArray errors) {
        if (errors == null) return false;
        for (int i = 0; i < errors.length(); i++) {
            JSONObject err = errors.optJSONObject(i);
            if (err == null) continue;
            String msg = err.optString("message", "");
            JSONObject ext = err.optJSONObject("extensions");
            String code = ext != null ? ext.optString("code", "") : "";
            if (msg.contains("PersistedQueryNotFound") || code.contains("PersistedQueryNotFound")) return true;
        }
        return false;
    }

    // -------------------------------------------------------------------------
    // Public API Methods (matching Antunes Android JSON schema)

    JSONObject readProfile(JSONObject creds) throws Exception {
        JSONObject data = query("profileAttributes", new JSONObject(), creds);
        JSONObject me = data.optJSONObject("me");
        JSONObject profile = me != null ? me.optJSONObject("profile") : null;
        String username = profile != null ? profile.optString("username", "") : "";
        if (username.isEmpty()) throw new IllegalStateException(I18n.t("Spotify 没有返回账号信息", "Spotify did not return account info"));
        String uid = sha256Hex("coda-spotify:" + username).substring(0, 24);
        String name = profile.optString("name", "");
        if (name.isEmpty()) name = "Spotify";
        JSONObject avatarObj = profile.optJSONObject("avatar");
        String avatar = bestImageUrl(avatarObj != null ? avatarObj.optJSONArray("sources") : null);
        return new JSONObject().put("userid", uid).put("nickname", name).put("avatar", avatar);
    }

    JSONObject fetchLibrary(JSONObject creds) throws Exception {
        JSONObject out = new JSONObject();
        out.put("likedIds", new JSONArray());
        out.put("created", new JSONArray());
        out.put("collected", new JSONArray());
        out.put("albums", new JSONArray());

        // Liked playlist summary
        JSONObject likedPage = readLikedPage(0, 1, creds);
        JSONArray likedRows = likedPage.optJSONArray("items");
        String likedCover = "";
        if (likedRows != null && likedRows.length() > 0) {
            JSONObject firstTrack = parseLikedRow(likedRows.optJSONObject(0));
            if (firstTrack != null) likedCover = firstTrack.optString("coverUrl", "");
        }
        JSONObject likedPl = new JSONObject()
            .put("id", LIKED_ID)
            .put("platform", "spotify")
            .put("name", I18n.t("我喜欢的音乐", "Liked Songs"))
            .put("coverUrl", likedCover)
            .put("trackCount", likedPage.optInt("totalCount", 0))
            .put("owned", true);
        out.put("likedPlaylist", likedPl);

        // Playlists
        JSONArray rawPlaylists = readLibraryItems("Playlists", creds);
        JSONArray created = new JSONArray();
        JSONArray collected = new JSONArray();
        for (int i = 0; i < rawPlaylists.length(); i++) {
            JSONObject pl = parsePlaylist(rawPlaylists.optJSONObject(i));
            if (pl == null) continue;
            if (pl.optBoolean("owned", false)) created.put(pl);
            else collected.put(pl);
        }
        out.put("created", created);
        out.put("collected", collected);

        // Albums
        try {
            JSONArray rawAlbums = readLibraryItems("Albums", creds);
            JSONArray albums = new JSONArray();
            for (int i = 0; i < rawAlbums.length(); i++) {
                JSONObject al = parseAlbum(rawAlbums.optJSONObject(i));
                if (al != null) albums.put(al);
            }
            out.put("albums", albums);
        } catch (Exception ignored) {}

        return out;
    }

    JSONArray fetchLikedSongs(JSONObject creds) throws Exception {
        JSONArray all = new JSONArray();
        JSONObject first = readLikedPage(0, PAGE_ROWS, creds);
        JSONArray items = first.optJSONArray("items");
        if (items != null) {
            for (int i = 0; i < items.length(); i++) {
                JSONObject s = parseLikedRow(items.optJSONObject(i));
                if (s != null) all.put(s);
            }
        }
        int total = Math.min(first.optInt("totalCount", all.length()), MAX_ROWS);
        int step = items != null ? items.length() : 0;
        for (int offset = step; step > 0 && offset < total; ) {
            JSONObject page = readLikedPage(offset, step, creds);
            JSONArray rows = page.optJSONArray("items");
            if (rows == null || rows.length() == 0) break;
            for (int i = 0; i < rows.length(); i++) {
                JSONObject s = parseLikedRow(rows.optJSONObject(i));
                if (s != null) all.put(s);
            }
            offset += rows.length();
        }
        return all;
    }

    JSONObject fetchPlaylistDetail(String id, JSONObject creds) throws Exception {
        JSONObject out = new JSONObject();
        if (LIKED_ID.equals(id)) {
            JSONArray tracks = fetchLikedSongs(creds);
            String cover = tracks.length() > 0 ? tracks.optJSONObject(0).optString("coverUrl", "") : "";
            out.put("playlist", new JSONObject()
                .put("id", LIKED_ID).put("platform", "spotify")
                .put("name", I18n.t("我喜欢的音乐", "Liked Songs"))
                .put("coverUrl", cover).put("trackCount", tracks.length()).put("owned", true));
            out.put("tracks", tracks);
            return out;
        }
        if (creds == null || creds.optString("refresh_token", "").isEmpty()) {
            return fetchPublicPlaylist(id);
        }
        JSONObject first = readPlaylistPage(id, 0, PAGE_ROWS, creds);
        JSONObject card = parsePlaylist(first);
        JSONArray tracks = new JSONArray();
        JSONObject content = first.optJSONObject("content");
        JSONArray items = content != null ? content.optJSONArray("items") : null;
        if (items != null) appendPlaylistRows(items, tracks);
        int total = Math.min(content != null ? content.optInt("totalCount", tracks.length()) : tracks.length(), MAX_ROWS);
        int step = items != null ? items.length() : 0;
        for (int offset = step; step > 0 && offset < total; ) {
            JSONObject page = readPlaylistPage(id, offset, step, creds);
            JSONObject pc = page.optJSONObject("content");
            JSONArray rows = pc != null ? pc.optJSONArray("items") : null;
            if (rows == null || rows.length() == 0) break;
            appendPlaylistRows(rows, tracks);
            offset += rows.length();
        }
        if (card == null) {
            card = new JSONObject().put("id", id).put("platform", "spotify").put("name", "Spotify").put("trackCount", tracks.length());
        }
        out.put("playlist", card);
        out.put("tracks", tracks);
        return out;
    }

    JSONObject fetchPublicPlaylist(String id) throws Exception {
        ensureValidId(id);
        HttpResult res = httpRequest("https://open.spotify.com/embed/playlist/" + id, "GET", null,
            Collections.singletonMap("User-Agent", WEB_UA), 15000);
        if (res.status < 200 || res.status >= 300 || res.body == null) {
            throw new IllegalStateException("Spotify public playlist HTTP " + res.status);
        }
        Matcher m = NEXT_DATA.matcher(res.body);
        if (!m.find()) throw new IllegalStateException(I18n.t("找不到这个公开歌单", "Public playlist not found"));
        JSONObject root = new JSONObject(m.group(1));
        JSONObject entity = root.optJSONObject("props").optJSONObject("pageProps")
            .optJSONObject("state").optJSONObject("data").optJSONObject("entity");
        JSONArray trackList = entity != null ? entity.optJSONArray("trackList") : null;
        if (entity == null || trackList == null) {
            throw new IllegalStateException(I18n.t("找不到这个公开歌单", "Public playlist not found"));
        }
        JSONArray tracks = new JSONArray();
        for (int i = 0; i < trackList.length(); i++) {
            JSONObject t = trackList.optJSONObject(i);
            if (t == null) continue;
            String tid = extractId(t.optString("uri", ""), "track");
            String title = t.optString("title", "");
            if (tid.isEmpty() || title.isEmpty()) continue;
            String subtitle = t.optString("subtitle", "");
            String[] parts = subtitle.split(",\u00A0");
            JSONArray artists = new JSONArray();
            StringBuilder artistJoin = new StringBuilder();
            for (String a : parts) {
                String trimmed = a.trim();
                if (trimmed.isEmpty()) continue;
                if (artistJoin.length() > 0) artistJoin.append(" / ");
                artistJoin.append(trimmed);
                artists.put(new JSONObject().put("id", "").put("name", trimmed).put("platform", "spotify"));
            }
            long dt = Math.max(0L, t.optLong("duration", 0L));
            tracks.put(new JSONObject()
                .put("id", stableId("spotify-song-" + tid))
                .put("platform", "spotify")
                .put("spotifyTrackId", tid)
                .put("name", title)
                .put("artists", artists)
                .put("artist", artistJoin.toString())
                .put("album", new JSONObject().put("id", "").put("name", "").put("picUrl", "").put("platform", "spotify"))
                .put("coverUrl", "")
                .put("dt", dt)
                .put("duration", dt));
        }
        JSONObject coverObj = entity.optJSONObject("coverArt");
        JSONObject card = new JSONObject()
            .put("id", id).put("platform", "spotify")
            .put("name", !entity.optString("name", "").isEmpty() ? entity.optString("name") : entity.optString("title", "Spotify"))
            .put("creatorName", entity.optString("subtitle", ""))
            .put("coverUrl", bestImageUrl(coverObj != null ? coverObj.optJSONArray("sources") : null))
            .put("trackCount", tracks.length())
            .put("owned", false);
        return new JSONObject().put("playlist", card).put("tracks", tracks);
    }

    JSONObject fetchAlbumDetail(String albumId, JSONObject creds) throws Exception {
        ensureValidId(albumId);
        String uri = "spotify:album:" + albumId;
        JSONObject card = null;
        JSONArray tracks = new JSONArray();
        for (int offset = 0; offset < MAX_ROWS; ) {
            JSONObject data = query("getAlbum", new JSONObject().put("uri", uri).put("locale", "").put("offset", offset).put("limit", LIBRARY_ROWS), creds);
            JSONObject union = data.optJSONObject("albumUnion");
            if (union == null) break;
            if (card == null) card = parseAlbum(union);
            JSONObject tracksV2 = union.optJSONObject("tracksV2");
            JSONArray items = tracksV2 != null ? tracksV2.optJSONArray("items") : null;
            if (items == null || items.length() == 0) break;
            for (int i = 0; i < items.length(); i++) {
                JSONObject row = items.optJSONObject(i);
                JSONObject s = parseSong(row != null ? row.optJSONObject("track") : null, null, card);
                if (s != null) tracks.put(s);
            }
            int total = tracksV2.optInt("totalCount", tracks.length());
            offset += items.length();
            if (tracks.length() >= total) break;
        }
        return new JSONObject()
            .put("album", card != null ? card : new JSONObject().put("id", albumId).put("platform", "spotify"))
            .put("tracks", tracks);
    }

    JSONObject fetchArtistDetail(String artistId, JSONObject creds) throws Exception {
        ensureValidId(artistId);
        JSONObject data = query("queryArtistOverview", new JSONObject()
            .put("uri", "spotify:artist:" + artistId).put("locale", "").put("preReleaseV2", false), creds);
        JSONObject union = data.optJSONObject("artistUnion");
        JSONObject profile = union != null ? union.optJSONObject("profile") : null;
        if (union == null || profile == null) {
            throw new IllegalStateException(I18n.t("找不到这位 Spotify 歌手", "Spotify artist not found"));
        }
        JSONObject visuals = union.optJSONObject("visuals");
        JSONObject avatar = visuals != null ? visuals.optJSONObject("avatarImage") : null;
        JSONObject artist = new JSONObject()
            .put("id", artistId).put("platform", "spotify")
            .put("name", profile.optString("name", ""))
            .put("coverUrl", bestImageUrl(avatar != null ? avatar.optJSONArray("sources") : null));
        JSONArray tracks = new JSONArray();
        JSONObject disc = union.optJSONObject("discography");
        JSONObject top = disc != null ? disc.optJSONObject("topTracks") : null;
        JSONArray items = top != null ? top.optJSONArray("items") : null;
        for (int i = 0; items != null && i < items.length(); i++) {
            JSONObject row = items.optJSONObject(i);
            JSONObject s = parseSong(row != null ? row.optJSONObject("track") : null, null, null);
            if (s != null) tracks.put(s);
        }
        return new JSONObject().put("artist", artist).put("tracks", tracks);
    }

    JSONArray fetchArtistAlbums(String artistId, int limit, int offset, JSONObject creds) throws Exception {
        ensureValidId(artistId);
        JSONObject data = query("queryArtistDiscographyAll", new JSONObject()
            .put("uri", "spotify:artist:" + artistId)
            .put("offset", offset)
            .put("limit", Math.min(Math.max(limit, 1), LIBRARY_ROWS))
            .put("order", "DATE_DESC"), creds);
        JSONObject union = data.optJSONObject("artistUnion");
        JSONObject disc = union != null ? union.optJSONObject("discography") : null;
        JSONObject all = disc != null ? disc.optJSONObject("all") : null;
        JSONArray items = all != null ? all.optJSONArray("items") : null;
        JSONArray out = new JSONArray();
        for (int i = 0; items != null && i < items.length(); i++) {
            JSONObject row = items.optJSONObject(i);
            JSONObject rel = row != null ? row.optJSONObject("releases") : null;
            JSONArray rItems = rel != null ? rel.optJSONArray("items") : null;
            if (rItems != null && rItems.length() > 0) {
                JSONObject al = parseAlbum(rItems.optJSONObject(0));
                if (al != null) out.put(al);
            }
        }
        return out;
    }

    JSONObject search(String keyword, int type, int limit, JSONObject creds) throws Exception {
        JSONObject out = new JSONObject();
        out.put("songs", new JSONArray());
        out.put("playlists", new JSONArray());
        out.put("albums", new JSONArray());
        out.put("artists", new JSONArray());
        String trimmed = keyword == null ? "" : keyword.trim();
        if (trimmed.isEmpty()) return out;

        if (type == 1000) {
            Matcher m = LINKED_PLAYLIST.matcher(trimmed);
            if (m.find()) {
                String pid = m.group(1);
                JSONObject pl;
                if (creds != null && !creds.optString("refresh_token", "").isEmpty()) {
                    pl = parsePlaylist(readPlaylistPage(pid, 0, 1, creds));
                } else {
                    pl = fetchPublicPlaylist(pid).optJSONObject("playlist");
                }
                if (pl != null) out.put("playlists", new JSONArray().put(pl));
            }
            return out;
        }
        if (type != 1 || creds == null || creds.optString("refresh_token", "").isEmpty()) return out;

        JSONArray songs = new JSONArray();
        Set<String> seen = new HashSet<>();
        int asked = 0;
        int want = Math.min(Math.max(limit, 1), SEARCH_MAX_ROWS);
        while (songs.length() < want && asked < SEARCH_MAX_ROWS) {
            JSONObject data = query("searchTracks", new JSONObject()
                .put("searchTerm", trimmed)
                .put("offset", asked)
                .put("limit", Math.min(want, SEARCH_ROWS))
                .put("includePreReleases", false)
                .put("numberOfTopResults", 20)
                .put("includeAudiobooks", true)
                .put("includeAuthors", false), creds);
            JSONObject searchV2 = data.optJSONObject("searchV2");
            JSONObject tracksV2 = searchV2 != null ? searchV2.optJSONObject("tracksV2") : null;
            JSONArray items = tracksV2 != null ? tracksV2.optJSONArray("items") : null;
            if (items == null || items.length() == 0) break;
            int fresh = 0;
            for (int i = 0; i < items.length(); i++) {
                JSONObject row = items.optJSONObject(i);
                JSONObject itemObj = row != null ? row.optJSONObject("item") : null;
                JSONObject s = parseSong(itemObj != null ? itemObj.optJSONObject("data") : null, null, null);
                if (s == null) continue;
                String tid = s.optString("spotifyTrackId", "");
                if (!tid.isEmpty() && seen.add(tid)) {
                    songs.put(s);
                    fresh++;
                }
            }
            asked += items.length();
            if (fresh == 0) break;
        }
        out.put("songs", songs);
        return out;
    }

    JSONObject fetchLyrics(String trackId, JSONObject creds) throws Exception {
        JSONObject out = new JSONObject().put("lyric", "").put("tlyric", "");
        if (trackId == null || !ID_PATTERN.matcher(trackId).matches() || creds == null) return out;
        String url = SPCLIENT_BASE + "/color-lyrics/v2/track/" + trackId + "?format=json&vocalRemoval=false&market=from_token";
        JSONObject body = sendJson(url, "GET", null, Collections.singletonMap("app-platform", "WebPlayer"), true, creds);
        JSONObject lyrics = body != null ? body.optJSONObject("lyrics") : null;
        if (lyrics == null || !"LINE_SYNCED".equals(lyrics.optString("syncType"))) return out;
        JSONArray lines = lyrics.optJSONArray("lines");
        if (lines == null) return out;
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < lines.length(); i++) {
            JSONObject line = lines.optJSONObject(i);
            if (line == null) continue;
            String words = line.optString("words", "").replaceAll("\\s*\\n\\s*", " ").trim();
            if (words.isEmpty()) continue;
            long ms = 0;
            try { ms = Long.parseLong(line.optString("startTimeMs", "0")); } catch (Exception ignored) { ms = line.optLong("startTimeMs", 0L); }
            if (sb.length() > 0) sb.append('\n');
            sb.append(formatTimestamp(ms)).append(words);
        }
        out.put("lyric", sb.toString());
        return out;
    }

    JSONObject fetchHome(JSONObject creds) throws Exception {
        JSONObject out = new JSONObject();
        out.put("madeSections", new JSONArray());
        out.put("homeSections", new JSONArray());
        out.put("madeForYou", new JSONArray());
        out.put("playlists", new JSONArray());
        out.put("similarSongs", new JSONArray());
        out.put("newAlbums", new JSONArray());
        out.put("charts", new JSONArray());
        if (creds == null || creds.optString("refresh_token", "").isEmpty()) return out;

        JSONArray homeAlbums = new JSONArray();
        try {
            JSONArray madeRaw = fetchMadeSectionsRaw(creds);
            out.put("madeSections", buildNamedPlaylistSections(madeRaw, I18n.t("为你打造", "Made For You")));
            out.put("madeForYou", extractPlaylistsFromSections(madeRaw));
            collectAlbumsFromSections(madeRaw, homeAlbums);
        } catch (Exception ignored) {}
        try {
            JSONArray homeRaw = fetchHomeSectionsRaw(creds);
            out.put("homeSections", buildNamedPlaylistSections(homeRaw, I18n.t("精选歌单", "Featured Playlists")));
            out.put("playlists", extractPlaylistsFromSections(homeRaw));
            collectAlbumsFromSections(homeRaw, homeAlbums);
        } catch (Exception ignored) {}
        try {
            JSONArray mergedAlbums = new JSONArray();
            Set<String> seenAl = new HashSet<>();
            JSONArray whatsNew = new JSONArray();
            try { whatsNew = fetchNewAlbums(20, 0, creds); } catch (Exception ignored2) {}
            for (JSONArray src : new JSONArray[]{whatsNew, homeAlbums}) {
                for (int i = 0; i < src.length(); i++) {
                    JSONObject al = src.optJSONObject(i);
                    if (al != null && seenAl.add(al.optString("id"))) mergedAlbums.put(al);
                }
            }
            out.put("newAlbums", mergedAlbums);
        } catch (Exception ignored) {}
        try {
            JSONArray seeds = fetchLikedSeeds(creds);
            if (seeds.length() > 0) {
                JSONObject pick = seeds.optJSONObject(random.nextInt(seeds.length()));
                String tid = pick != null ? pick.optString("spotifyTrackId", "") : "";
                if (!tid.isEmpty()) out.put("similarSongs", fetchRadioSongs(tid, creds));
            }
        } catch (Exception ignored) {}
        return out;
    }

    JSONArray fetchRecommendedPlaylists(JSONObject creds) throws Exception {
        if (creds == null || creds.optString("refresh_token", "").isEmpty()) return new JSONArray();
        JSONArray made = new JSONArray();
        JSONArray home = new JSONArray();
        try { made = fetchMadePlaylists(creds); } catch (Exception ignored) {}
        try { home = fetchHomePlaylists(creds); } catch (Exception ignored) {}
        JSONArray merged = new JSONArray();
        Set<String> seen = new HashSet<>();
        for (JSONArray src : new JSONArray[]{made, home}) {
            for (int i = 0; i < src.length(); i++) {
                JSONObject p = src.optJSONObject(i);
                if (p != null && seen.add(p.optString("id"))) merged.put(p);
            }
        }
        return merged;
    }

    JSONArray fetchDaily(JSONObject creds) throws Exception {
        if (creds == null || creds.optString("refresh_token", "").isEmpty()) return new JSONArray();
        JSONArray made = fetchMadePlaylists(creds);
        String targetId = "";
        for (int i = 0; i < made.length(); i++) {
            JSONObject p = made.optJSONObject(i);
            if (p != null && p.optString("id", "").startsWith("37i9dQZF1E3")) {
                targetId = p.optString("id");
                break;
            }
        }
        if (targetId.isEmpty() && made.length() > 0) targetId = made.optJSONObject(0).optString("id", "");
        if (targetId.isEmpty()) return new JSONArray();
        return fetchPlaylistDetail(targetId, creds).optJSONArray("tracks");
    }

    synchronized JSONArray fetchFM(JSONObject creds) throws Exception {
        JSONArray out = new JSONArray();
        if (creds == null || creds.optString("refresh_token", "").isEmpty()) return out;
        int radios = 0;
        while (out.length() < 3 && radios < 3) {
            while (!fmQueue.isEmpty() && out.length() < 3) {
                JSONObject s = fmQueue.remove(0);
                String tid = s.optString("spotifyTrackId", String.valueOf(s.optLong("id")));
                if (fmGone.add(tid)) out.put(s);
            }
            if (out.length() >= 3) break;
            JSONArray seeds = new JSONArray();
            try { seeds = fetchLikedSeeds(creds); } catch (Exception ignored) {}
            List<JSONObject> left = new ArrayList<>();
            for (int i = 0; i < seeds.length(); i++) {
                JSONObject s = seeds.optJSONObject(i);
                if (s != null && !fmAsked.contains(s.optString("spotifyTrackId", ""))) left.add(s);
            }
            if (left.isEmpty() && seeds.length() > 0) {
                fmAsked.clear();
                fmGone.clear();
                for (int i = 0; i < seeds.length(); i++) {
                    JSONObject s = seeds.optJSONObject(i);
                    if (s != null) left.add(s);
                }
            }
            if (left.isEmpty()) break;
            JSONObject seed = left.get(random.nextInt(left.size()));
            String tid = seed.optString("spotifyTrackId", "");
            fmAsked.add(tid);
            radios++;
            try {
                JSONArray radio = fetchRadioSongs(tid, creds);
                for (int i = 0; i < radio.length(); i++) {
                    JSONObject r = radio.optJSONObject(i);
                    if (r != null) fmQueue.add(r);
                }
            } catch (Exception ignored) {}
        }
        if (out.length() == 0) {
            try {
                JSONArray pls = fetchRecommendedPlaylists(creds);
                if (pls.length() > 0) {
                    JSONObject chosen = pls.optJSONObject(random.nextInt(pls.length()));
                    String pid = chosen != null ? chosen.optString("id", "") : "";
                    if (!pid.isEmpty()) {
                        JSONArray tracks = fetchPlaylistDetail(pid, creds).optJSONArray("tracks");
                        List<JSONObject> pool = new ArrayList<>();
                        for (int i = 0; tracks != null && i < tracks.length(); i++) {
                            JSONObject t = tracks.optJSONObject(i);
                            if (t != null) pool.add(t);
                        }
                        Collections.shuffle(pool, random);
                        for (JSONObject t : pool) {
                            String tid = t.optString("spotifyTrackId", String.valueOf(t.optLong("id")));
                            if (fmGone.add(tid)) {
                                if (out.length() < 10) out.put(t);
                                else fmQueue.add(t);
                            }
                        }
                    }
                }
            } catch (Exception ignored) {}
        }
        return out;
    }

    JSONArray fetchNewAlbums(int limit, int offset, JSONObject creds) throws Exception {
        JSONObject data = query("queryWhatsNewFeed", new JSONObject()
            .put("offset", offset).put("limit", limit)
            .put("onlyUnPlayedItems", false)
            .put("includedContentTypes", new JSONArray().put("ALBUM")), creds);
        JSONObject feed = data.optJSONObject("whatsNewFeedItems");
        JSONArray items = feed != null ? feed.optJSONArray("items") : null;
        JSONArray out = new JSONArray();
        for (int i = 0; items != null && i < items.length(); i++) {
            JSONObject row = items.optJSONObject(i);
            JSONObject c = row != null ? row.optJSONObject("content") : null;
            JSONObject al = parseAlbum(c != null ? c.optJSONObject("data") : null);
            if (al != null) out.put(al);
        }
        return out;
    }

    // -------------------------------------------------------------------------
    // Mutations

    void likeSong(String trackId, boolean liked, JSONObject creds) throws Exception {
        ensureValidId(trackId);
        mutate(liked ? "addToLibrary" : "removeFromLibrary",
            new JSONObject().put("libraryItemUris", new JSONArray().put("spotify:track:" + trackId)), creds);
    }

    JSONObject createPlaylist(String name, JSONObject creds) throws Exception {
        String title = name == null ? "" : name.trim();
        if (title.isEmpty()) throw new IllegalStateException(I18n.t("请输入歌单名称", "Please enter a playlist name"));
        JSONObject body = new JSONObject().put("ops", new JSONArray().put(
            new JSONObject().put("kind", "UPDATE_LIST_ATTRIBUTES")
                .put("updateListAttributes", new JSONObject().put("newAttributes",
                    new JSONObject().put("values", new JSONObject().put("name", title))))
        ));
        JSONObject res = sendJson(SPCLIENT_BASE + "/playlist/v2/playlist?format=json", "POST", body, null, false, creds);
        String uri = res != null ? res.optString("uri", "") : "";
        String pid = extractId(uri, "playlist");
        if (pid.isEmpty()) throw new IllegalStateException(I18n.t("Spotify 没有创建歌单", "Spotify did not create the playlist"));
        mutate("addItemsToRootlist", new JSONObject().put("uris", new JSONArray().put(uri)), creds);
        return new JSONObject().put("id", pid).put("platform", "spotify").put("name", title).put("trackCount", 0).put("owned", true);
    }

    void updatePlaylistTracks(String playlistId, List<String> trackIds, boolean adding, JSONObject creds) throws Exception {
        if (trackIds.isEmpty()) return;
        if (LIKED_ID.equals(playlistId)) {
            for (String tid : trackIds) likeSong(tid, adding, creds);
            return;
        }
        ensureValidId(playlistId);
        JSONObject head = readPlaylistPage(playlistId, 0, PAGE_ROWS, creds);
        JSONObject caps = head.optJSONObject("currentUserCapabilities");
        if (caps == null || !caps.optBoolean("canEditItems", false)) {
            throw new IllegalStateException(I18n.t("这个歌单不是你创建的，不能修改", "This playlist is not editable"));
        }
        Map<String, List<String>> held = new HashMap<>();
        JSONObject content = head.optJSONObject("content");
        JSONArray items = content != null ? content.optJSONArray("items") : null;
        for (int i = 0; items != null && i < items.length(); i++) {
            JSONObject row = items.optJSONObject(i);
            JSONObject iv2 = row != null ? row.optJSONObject("itemV2") : null;
            JSONObject d = iv2 != null ? iv2.optJSONObject("data") : null;
            String uri = d != null ? d.optString("uri", "") : "";
            String uid = row != null ? row.optString("uid", "") : "";
            if (!uri.isEmpty()) {
                List<String> list = held.get(uri);
                if (list == null) { list = new ArrayList<>(); held.put(uri, list); }
                if (!uid.isEmpty()) list.add(uid);
            }
        }
        List<String> work = new ArrayList<>();
        Set<String> dedup = new HashSet<>();
        for (String tid : trackIds) {
            if (!ID_PATTERN.matcher(tid).matches()) continue;
            String uri = "spotify:track:" + tid;
            if (!dedup.add(uri)) continue;
            if (adding) {
                if (!held.containsKey(uri)) work.add(uri);
            } else {
                List<String> uids = held.get(uri);
                if (uids != null) work.addAll(uids);
            }
        }
        String playlistUri = "spotify:playlist:" + playlistId;
        for (int i = 0; i < work.size(); i += SONGS_PER_CHANGE) {
            JSONArray part = new JSONArray();
            for (int j = i; j < Math.min(i + SONGS_PER_CHANGE, work.size()); j++) part.put(work.get(j));
            if (adding) {
                mutate("addToPlaylist", new JSONObject()
                    .put("playlistItemUris", part)
                    .put("playlistUri", playlistUri)
                    .put("newPosition", new JSONObject().put("moveType", "BOTTOM_OF_PLAYLIST").put("fromUid", JSONObject.NULL)), creds);
            } else {
                mutate("removeFromPlaylist", new JSONObject().put("playlistUri", playlistUri).put("uids", part), creds);
            }
        }
    }

    // -------------------------------------------------------------------------
    // Internal Readers & Parsers

    private JSONObject readLikedPage(int offset, int limit, JSONObject creds) throws Exception {
        JSONObject data = query("fetchLibraryTracks", new JSONObject().put("offset", offset).put("limit", limit), creds);
        JSONObject me = data.optJSONObject("me");
        JSONObject lib = me != null ? me.optJSONObject("library") : null;
        JSONObject tracks = lib != null ? lib.optJSONObject("tracks") : null;
        return tracks != null ? tracks : new JSONObject().put("items", new JSONArray()).put("totalCount", 0);
    }

    private JSONArray readLibraryItems(String kind, JSONObject creds) throws Exception {
        JSONArray out = new JSONArray();
        for (int offset = 0; offset < MAX_ROWS; ) {
            JSONObject vars = new JSONObject()
                .put("filters", new JSONArray().put(kind))
                .put("order", JSONObject.NULL)
                .put("textFilter", "")
                .put("features", new JSONArray())
                .put("limit", LIBRARY_ROWS)
                .put("offset", offset)
                .put("flatten", true)
                .put("expandedFolders", new JSONArray())
                .put("folderUri", JSONObject.NULL)
                .put("includeFoldersWhenFlattening", true);
            JSONObject data = query("libraryV3", vars, creds);
            JSONObject me = data.optJSONObject("me");
            JSONObject lib = me != null ? me.optJSONObject("libraryV3") : null;
            JSONArray items = lib != null ? lib.optJSONArray("items") : null;
            if (items == null || items.length() == 0) break;
            for (int i = 0; i < items.length(); i++) {
                JSONObject row = items.optJSONObject(i);
                JSONObject item = row != null ? row.optJSONObject("item") : null;
                JSONObject d = item != null ? item.optJSONObject("data") : null;
                if (d != null) out.put(d);
            }
            int total = lib.optInt("totalCount", out.length());
            offset += items.length();
            if (out.length() >= total) break;
        }
        return out;
    }

    private JSONObject readPlaylistPage(String id, int offset, int limit, JSONObject creds) throws Exception {
        ensureValidId(id);
        JSONObject data = query("fetchPlaylist", new JSONObject()
            .put("uri", "spotify:playlist:" + id)
            .put("offset", offset).put("limit", limit)
            .put("enableWatchFeedEntrypoint", false), creds);
        JSONObject pl = data.optJSONObject("playlistV2");
        if (pl == null || pl.optJSONObject("content") == null) {
            throw new IllegalStateException(I18n.t("找不到这个 Spotify 歌单", "Spotify playlist not found"));
        }
        return pl;
    }

    private JSONArray fetchHomeSectionsRaw(JSONObject creds) throws Exception {
        String tz = TimeZone.getDefault().getID();
        if (tz == null || tz.isEmpty()) tz = "UTC";
        JSONObject data = query("home", new JSONObject()
            .put("timeZone", tz).put("sp_t", "").put("facet", "").put("sectionItemsLimit", 10), creds);
        JSONObject home = data.optJSONObject("home");
        JSONObject sc = home != null ? home.optJSONObject("sectionContainer") : null;
        JSONObject secs = sc != null ? sc.optJSONObject("sections") : null;
        return secs != null && secs.optJSONArray("items") != null ? secs.optJSONArray("items") : new JSONArray();
    }

    private JSONArray fetchMadeSectionsRaw(JSONObject creds) throws Exception {
        JSONObject data = query("browsePage", new JSONObject()
            .put("uri", MADE_FOR_ACCOUNT)
            .put("pagePagination", new JSONObject().put("offset", 0).put("limit", 20))
            .put("sectionPagination", new JSONObject().put("offset", 0).put("limit", 20))
            .put("browseEndUserIntegration", "INTEGRATION_WEB_PLAYER")
            .put("includeEpisodeContentRatingsV2", true), creds);
        JSONObject browse = data.optJSONObject("browse");
        JSONObject secs = browse != null ? browse.optJSONObject("sections") : null;
        return secs != null && secs.optJSONArray("items") != null ? secs.optJSONArray("items") : new JSONArray();
    }

    private JSONArray fetchHomePlaylists(JSONObject creds) throws Exception {
        return extractPlaylistsFromSections(fetchHomeSectionsRaw(creds));
    }

    private JSONArray fetchMadePlaylists(JSONObject creds) throws Exception {
        return extractPlaylistsFromSections(fetchMadeSectionsRaw(creds));
    }

    private static JSONArray buildNamedPlaylistSections(JSONArray sections, String fallbackTitle) {
        JSONArray out = new JSONArray();
        for (int i = 0; sections != null && i < sections.length(); i++) {
            JSONObject sec = sections.optJSONObject(i);
            if (sec == null) continue;
            JSONObject data = sec.optJSONObject("data");
            JSONObject titleObj = data != null ? data.optJSONObject("title") : null;
            String title = titleObj != null ? titleObj.optString("transformedLabel", "").trim() : "";
            JSONObject si = sec.optJSONObject("sectionItems");
            JSONArray items = si != null ? si.optJSONArray("items") : null;
            JSONArray pls = new JSONArray();
            for (int j = 0; items != null && j < items.length(); j++) {
                JSONObject row = items.optJSONObject(j);
                JSONObject content = row != null ? row.optJSONObject("content") : null;
                JSONObject pl = parsePlaylist(content != null ? content.optJSONObject("data") : null);
                if (pl != null) pls.put(pl);
            }
            if (pls.length() > 0) {
                try {
                    out.put(new JSONObject().put("title", title.isEmpty() ? fallbackTitle : title).put("playlists", pls));
                } catch (Exception ignored) {}
            }
        }
        return out;
    }

    private static void collectAlbumsFromSections(JSONArray sections, JSONArray out) {
        for (int i = 0; sections != null && i < sections.length(); i++) {
            JSONObject sec = sections.optJSONObject(i);
            JSONObject si = sec != null ? sec.optJSONObject("sectionItems") : null;
            JSONArray items = si != null ? si.optJSONArray("items") : null;
            for (int j = 0; items != null && j < items.length(); j++) {
                JSONObject row = items.optJSONObject(j);
                JSONObject content = row != null ? row.optJSONObject("content") : null;
                JSONObject al = parseAlbum(content != null ? content.optJSONObject("data") : null);
                if (al != null) out.put(al);
            }
        }
    }

    private JSONArray fetchLikedSeeds(JSONObject creds) throws Exception {
        JSONObject page = readLikedPage(0, 50, creds);
        JSONArray items = page.optJSONArray("items");
        JSONArray out = new JSONArray();
        for (int i = 0; items != null && i < items.length(); i++) {
            JSONObject s = parseLikedRow(items.optJSONObject(i));
            if (s != null) out.put(s);
        }
        return out;
    }

    private JSONArray fetchRadioSongs(String trackId, JSONObject creds) throws Exception {
        ensureValidId(trackId);
        String url = SPCLIENT_BASE + "/inspiredby-mix/v2/seed_to_playlist/spotify:track:" + trackId + "?response-format=json";
        JSONObject body = sendJson(url, "GET", null, null, true, creds);
        JSONArray media = body != null ? body.optJSONArray("mediaItems") : null;
        if (media == null || media.length() == 0) return new JSONArray();
        String pid = extractId(media.optJSONObject(0).optString("uri", ""), "playlist");
        if (pid.isEmpty()) return new JSONArray();
        JSONArray all = fetchPlaylistDetail(pid, creds).optJSONArray("tracks");
        JSONArray out = new JSONArray();
        for (int i = 0; all != null && i < all.length(); i++) {
            JSONObject s = all.optJSONObject(i);
            if (s != null && !trackId.equals(s.optString("spotifyTrackId"))) out.put(s);
        }
        return out;
    }

    private static JSONArray extractPlaylistsFromSections(JSONArray sections) {
        JSONArray out = new JSONArray();
        Set<String> seen = new HashSet<>();
        for (int i = 0; sections != null && i < sections.length(); i++) {
            JSONObject sec = sections.optJSONObject(i);
            JSONObject si = sec != null ? sec.optJSONObject("sectionItems") : null;
            JSONArray items = si != null ? si.optJSONArray("items") : null;
            for (int j = 0; items != null && j < items.length(); j++) {
                JSONObject row = items.optJSONObject(j);
                JSONObject content = row != null ? row.optJSONObject("content") : null;
                JSONObject pl = parsePlaylist(content != null ? content.optJSONObject("data") : null);
                if (pl != null && seen.add(pl.optString("id"))) out.put(pl);
            }
        }
        return out;
    }

    private static void appendPlaylistRows(JSONArray rows, JSONArray out) {
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            JSONObject iv2 = row != null ? row.optJSONObject("itemV2") : null;
            JSONObject s = parseSong(iv2 != null ? iv2.optJSONObject("data") : null, null, null);
            if (s != null) out.put(s);
        }
    }

    private static JSONObject parseLikedRow(JSONObject row) {
        if (row == null) return null;
        JSONObject wrap = row.optJSONObject("track");
        if (wrap == null) return null;
        return parseSong(wrap.optJSONObject("data"), wrap.optString("_uri", null), null);
    }

    private static JSONObject parseSong(JSONObject track, String fallbackUri, JSONObject albumOverride) {
        if (track == null) return null;
        String title = track.optString("name", "");
        String tn = track.optString("__typename", "");
        if (title.isEmpty() || (!tn.isEmpty() && !"Track".equals(tn))) return null;
        String tid = extractId(!track.optString("uri", "").isEmpty() ? track.optString("uri") : fallbackUri, "track");
        if (tid.isEmpty()) return null;

        JSONObject artistsWrap = track.optJSONObject("artists");
        JSONArray artistItems = artistsWrap != null ? artistsWrap.optJSONArray("items") : null;
        JSONArray artists = new JSONArray();
        StringBuilder artistJoin = new StringBuilder();
        for (int i = 0; artistItems != null && i < artistItems.length(); i++) {
            JSONObject r = artistItems.optJSONObject(i);
            JSONObject p = r != null ? r.optJSONObject("profile") : null;
            String an = p != null ? p.optString("name", "") : "";
            if (an.isEmpty()) continue;
            if (artistJoin.length() > 0) artistJoin.append(" / ");
            artistJoin.append(an);
            try {
                artists.put(new JSONObject()
                    .put("id", extractId(r.optString("uri", ""), "artist"))
                    .put("name", an)
                    .put("platform", "spotify"));
            } catch (Exception ignored) {}
        }

        JSONObject ownAlbum = track.optJSONObject("albumOfTrack");
        String albumId = albumOverride != null ? albumOverride.optString("id", "") : extractId(ownAlbum != null ? ownAlbum.optString("uri", "") : "", "album");
        String albumName = albumOverride != null ? albumOverride.optString("name", "") : (ownAlbum != null ? ownAlbum.optString("name", "") : "");
        String cover = albumOverride != null ? albumOverride.optString("coverUrl", "") : bestImageUrl(ownAlbum != null && ownAlbum.optJSONObject("coverArt") != null ? ownAlbum.optJSONObject("coverArt").optJSONArray("sources") : null);

        JSONObject dur = track.optJSONObject("duration");
        if (dur == null) dur = track.optJSONObject("trackDuration");
        long dt = dur != null ? Math.max(0L, dur.optLong("totalMilliseconds", 0L)) : 0L;

        try {
            return new JSONObject()
                .put("id", stableId("spotify-song-" + tid))
                .put("platform", "spotify")
                .put("spotifyTrackId", tid)
                .put("name", title)
                .put("artists", artists)
                .put("artist", artistJoin.toString())
                .put("album", new JSONObject().put("id", albumId).put("name", albumName).put("picUrl", cover).put("platform", "spotify"))
                .put("coverUrl", cover)
                .put("dt", dt)
                .put("duration", dt);
        } catch (Exception e) {
            return null;
        }
    }

    private static JSONObject parsePlaylist(JSONObject item) {
        if (item == null) return null;
        String tn = item.optString("__typename", "");
        if (!tn.isEmpty() && !"Playlist".equals(tn)) return null;
        String pid = extractId(item.optString("uri", ""), "playlist");
        if (pid.isEmpty()) return null;
        JSONObject ownerWrap = item.optJSONObject("ownerV2");
        JSONObject owner = ownerWrap != null ? ownerWrap.optJSONObject("data") : null;
        JSONObject imgsWrap = item.optJSONObject("images");
        JSONArray imgItems = imgsWrap != null ? imgsWrap.optJSONArray("items") : null;
        JSONObject firstImg = (imgItems != null && imgItems.length() > 0) ? imgItems.optJSONObject(0) : null;
        JSONObject content = item.optJSONObject("content");
        JSONObject caps = item.optJSONObject("currentUserCapabilities");
        try {
            return new JSONObject()
                .put("id", pid)
                .put("platform", "spotify")
                .put("name", item.optString("name", ""))
                .put("coverUrl", bestImageUrl(firstImg != null ? firstImg.optJSONArray("sources") : null))
                .put("description", item.optString("description", "").replaceAll("<[^>]+>", ""))
                .put("creatorName", owner != null ? owner.optString("name", "") : "")
                .put("trackCount", content != null ? content.optInt("totalCount", 0) : 0)
                .put("owned", caps != null && caps.optBoolean("canEditItems", false));
        } catch (Exception e) {
            return null;
        }
    }

    private static JSONObject parseAlbum(JSONObject item) {
        if (item == null) return null;
        String tn = item.optString("__typename", "");
        if (!tn.isEmpty() && !"Album".equals(tn)) return null;
        String aid = extractId(item.optString("uri", ""), "album");
        if (aid.isEmpty()) return null;
        JSONObject artistsWrap = item.optJSONObject("artists");
        JSONArray aItems = artistsWrap != null ? artistsWrap.optJSONArray("items") : null;
        StringBuilder artistJoin = new StringBuilder();
        for (int i = 0; aItems != null && i < aItems.length(); i++) {
            JSONObject r = aItems.optJSONObject(i);
            JSONObject p = r != null ? r.optJSONObject("profile") : null;
            String an = p != null ? p.optString("name", "") : "";
            if (!an.isEmpty()) {
                if (artistJoin.length() > 0) artistJoin.append(" / ");
                artistJoin.append(an);
            }
        }
        JSONObject coverArt = item.optJSONObject("coverArt");
        JSONObject tracksObj = item.optJSONObject("tracksV2");
        if (tracksObj == null) tracksObj = item.optJSONObject("tracks");
        try {
            return new JSONObject()
                .put("id", aid)
                .put("platform", "spotify")
                .put("name", item.optString("name", ""))
                .put("coverUrl", bestImageUrl(coverArt != null ? coverArt.optJSONArray("sources") : null))
                .put("artist", new JSONObject().put("name", artistJoin.toString()))
                .put("trackCount", tracksObj != null ? tracksObj.optInt("totalCount", 0) : 0);
        } catch (Exception e) {
            return null;
        }
    }

    // -------------------------------------------------------------------------
    // Utility Helpers

    static String extractId(String uri, String kind) {
        if (uri == null || uri.isEmpty()) return "";
        String[] parts = uri.split(":");
        if (parts.length == 3 && "spotify".equals(parts[0]) && kind.equals(parts[1]) && ID_PATTERN.matcher(parts[2]).matches()) {
            return parts[2];
        }
        if (parts.length == 5 && "spotify".equals(parts[0]) && "user".equals(parts[1]) && kind.equals(parts[3]) && ID_PATTERN.matcher(parts[4]).matches()) {
            return parts[4];
        }
        return "";
    }

    private static void ensureValidId(String id) {
        if (id == null || !ID_PATTERN.matcher(id).matches()) {
            throw new IllegalArgumentException(I18n.t("这不是有效的 Spotify 内容", "Invalid Spotify content ID"));
        }
    }

    private static String bestImageUrl(JSONArray sources) {
        if (sources == null) return "";
        String best = "";
        int bestW = -1;
        for (int i = 0; i < sources.length(); i++) {
            JSONObject s = sources.optJSONObject(i);
            if (s == null) continue;
            String u = s.optString("url", "");
            int w = s.optInt("width", 0);
            if (!u.isEmpty() && (best.isEmpty() || w > bestW)) {
                best = u;
                bestW = w;
            }
        }
        return best;
    }

    private static String formatTimestamp(long ms) {
        long clamped = Math.max(0L, ms);
        long mins = clamped / 60_000L;
        long secs = (clamped / 1000L) % 60L;
        long cs = (clamped / 10L) % 100L;
        return String.format(Locale.US, "[%02d:%02d.%02d]", mins, secs, cs);
    }

    private static long stableId(String seed) {
        try {
            byte[] h = MessageDigest.getInstance("SHA-256").digest(seed.getBytes(StandardCharsets.UTF_8));
            long v = 0;
            for (int i = 0; i < 6; i++) v = (v << 8) | (h[i] & 0xFFL);
            return (v & 0x0FFF_FFFF_FFFFL) + 10_000_000_000L;
        } catch (Exception e) {
            return Math.abs((long) seed.hashCode()) + 10_000_000_000L;
        }
    }

    private static String randomBase64Url(int bytes) {
        byte[] b = new byte[bytes];
        new SecureRandom().nextBytes(b);
        return Base64.encodeToString(b, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING);
    }

    private static String sha256Base64Url(String text) {
        try {
            byte[] d = MessageDigest.getInstance("SHA-256").digest(text.getBytes(StandardCharsets.UTF_8));
            return Base64.encodeToString(d, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING);
        } catch (Exception e) {
            return "";
        }
    }

    private static String sha256Hex(String text) {
        try {
            byte[] d = MessageDigest.getInstance("SHA-256").digest(text.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder();
            for (byte b : d) sb.append(String.format(Locale.US, "%02x", b));
            return sb.toString();
        } catch (Exception e) {
            return "";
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
        conn.setInstanceFollowRedirects(false);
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

package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import android.webkit.CookieManager;
import org.json.*;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import java.io.*;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLDecoder;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.PublicKey;
import java.security.SecureRandom;
import java.security.spec.X509EncodedKeySpec;
import java.text.SimpleDateFormat;
import java.util.*;
import java.util.concurrent.atomic.AtomicLong;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

final class QQMusicAuth {
    private static QQMusicAuth shared;

    static final String WEB_LOGIN_URL = "https://y.qq.com/";
    static final String WEB_LOGIN_UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15";
    private static final String API_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36";

    private static final String[] IDENTITY_KEYS = {"uin", "p_uin", "wxuin", "wxopenid"};
    private static final String[] CREDENTIAL_KEYS = {
        "qm_keyst", "qqmusic_key", "music_key", "musickey",
        "wxskey", "wx_skey", "p_skey", "skey"
    };
    private static final Set<String> RETAINED_KEYS = new HashSet<>(Arrays.asList(
        "uin", "p_uin", "qqmusic_uin", "wxuin", "wxopenid", "euin", "encryptUin", "encrypt_uin", "str_musicid",
        "qm_keyst", "qqmusic_key", "music_key", "musickey",
        "wxskey", "wx_skey", "p_skey", "skey",
        "pt4_token", "pt2gguin", "pt_login_sig", "pt4_aid",
        "qmusic_st", "pgv_pvid", "pgv_info",
        "ptnick", "nick", "nickname", "logo",
        "login_type", "music_login_type", "tmeLoginType",
        "openid", "unionid", "refresh_token", "refresh_key", "musickeyCreateTime", "keyExpiresIn",
        "qqmusic_fromtag", "psrf_qqopenid", "psrf_qqaccess_token",
        "psrf_qqrefresh_token", "psrf_qqunionid", "psrf_musickey_createtime"
    ));

    private final Context appContext;
    private final SharedPreferences prefs;
    private JSONArray savedAccounts = new JSONArray();
    private String activeUin = "";
    volatile String lastResolvedType = "";
    volatile String lastResolvedLevel = "";

    static synchronized QQMusicAuth shared(Context context) {
        if (shared == null) shared = new QQMusicAuth(context.getApplicationContext());
        return shared;
    }

    private QQMusicAuth(Context context) {
        this.appContext = context.getApplicationContext();
        prefs = context.getSharedPreferences("qq_auth", Context.MODE_PRIVATE);
        try {
            String savedList = prefs.getString("saved_accounts_enc", "");
            if (!savedList.isEmpty()) {
                savedAccounts = new JSONArray(open(savedList));
                activeUin = prefs.getString("active_uin", "");
            } else {
                // Migrate legacy single-account record if present
                String legacyCookie = prefs.getString("cookie_enc", "");
                if (!legacyCookie.isEmpty()) {
                    JSONObject c = new JSONObject(open(legacyCookie));
                    String u = prefs.getString("uin", extractUin(c));
                    if (!u.isEmpty() && !extractIdentity(c).isEmpty() && hasCredential(c)) {
                        JSONObject rec = new JSONObject()
                            .put("uin", u)
                            .put("nickname", prefs.getString("nickname", defaultNickname(u)))
                            .put("vipBadge", prefs.getString("vip_badge", ""))
                            .put("avatarUrl", prefs.getString("avatar_url", ""))
                            .put("cookies", c);
                        savedAccounts.put(rec);
                        activeUin = u;
                        commit(savedAccounts, activeUin);
                    }
                }
            }
        } catch (Exception ignored) {
            savedAccounts = new JSONArray();
            activeUin = "";
        }
    }

    private SecretKey key() throws Exception {
        return MusicApi.getOrCreateAuthKey(false);
    }

    private String seal(String plain) throws Exception {
        byte[] bytes = plain.getBytes(StandardCharsets.UTF_8);
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, key());
            return Base64.encodeToString(c.getIV(), Base64.NO_WRAP) + ":" +
                Base64.encodeToString(c.doFinal(bytes), Base64.NO_WRAP);
        } catch (GeneralSecurityException e) {
            SecretKey fresh = MusicApi.getOrCreateAuthKey(true);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, fresh);
            return Base64.encodeToString(c.getIV(), Base64.NO_WRAP) + ":" +
                Base64.encodeToString(c.doFinal(bytes), Base64.NO_WRAP);
        }
    }

    private String open(String value) throws Exception {
        String[] parts = value.split(":", 2);
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, Base64.decode(parts[0], Base64.NO_WRAP)));
        return new String(c.doFinal(Base64.decode(parts[1], Base64.NO_WRAP)), StandardCharsets.UTF_8);
    }

    private void commit(JSONArray accounts, String nextActiveUin) throws Exception {
        String encoded = seal(accounts.toString());
        if (!prefs.edit()
            .putString("saved_accounts_enc", encoded)
            .putString("active_uin", nextActiveUin)
            .remove("cookie_enc")
            .remove("nickname")
            .remove("uin")
            .remove("vip_badge")
            .remove("avatar_url")
            .commit()) {
            throw new IOException("QQ 音乐登录状态保存失败");
        }
        savedAccounts = accounts;
        activeUin = nextActiveUin;
    }

    private JSONObject findRecord(String uin) {
        if (uin == null || uin.isEmpty()) return null;
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject rec = savedAccounts.optJSONObject(i);
            if (rec != null && uin.equals(rec.optString("uin"))) return rec;
        }
        return null;
    }

    synchronized int savedCount() {
        return savedAccounts.length();
    }

    /** 登录数据搬运：已保存账号的原始记录（含加密库里的凭证），不改激活账号。 */
    synchronized JSONArray savedLoginRecords() throws JSONException {
        return new JSONArray(savedAccounts.toString());
    }

    /** 只补新账号，写回时沿用当前激活的 uin。 */
    synchronized int importLoginRecords(JSONArray incoming) throws Exception {
        if (incoming == null || incoming.length() == 0) return 0;
        JSONArray next = new JSONArray(savedAccounts.toString());
        Set<String> existing = new HashSet<>();
        for (int i = 0; i < next.length(); i++) {
            JSONObject rec = next.optJSONObject(i);
            if (rec != null) existing.add(rec.optString("uin", ""));
        }
        int added = 0;
        for (int i = 0; i < incoming.length(); i++) {
            JSONObject row = incoming.optJSONObject(i);
            if (row == null) continue;
            JSONObject cookies = row.optJSONObject("cookies");
            String uin = row.optString("uin", "");
            if (uin.isEmpty() || cookies == null || !hasCredential(cookies) || !existing.add(uin)) continue;
            next.put(new JSONObject().put("uin", uin)
                .put("nickname", row.optString("nickname"))
                .put("vipBadge", row.optString("vipBadge", ""))
                .put("avatarUrl", row.optString("avatarUrl", ""))
                .put("cookies", cookies));
            added++;
        }
        if (added > 0) commit(next, activeUin);
        return added;
    }

    synchronized boolean isLoggedIn() {
        JSONObject rec = findRecord(activeUin);
        if (rec == null) return false;
        JSONObject c = rec.optJSONObject("cookies");
        return c != null && !extractIdentity(c).isEmpty() && hasCredential(c);
    }

    synchronized JSONObject status() throws JSONException {
        JSONObject rec = isLoggedIn() ? findRecord(activeUin) : null;
        if (rec == null) {
            return new JSONObject()
                .put("loggedIn", false)
                .put("nickname", "")
                .put("uin", "")
                .put("vipBadge", "")
                .put("avatarUrl", "");
        }
        String u = rec.optString("uin", "");
        String nick = rec.optString("nickname", "");
        return new JSONObject()
            .put("loggedIn", true)
            .put("nickname", nick.isEmpty() ? defaultNickname(u) : nick)
            .put("uin", u)
            .put("vipBadge", rec.optString("vipBadge", ""))
            .put("avatarUrl", rec.optString("avatarUrl", ""));
    }

    synchronized List<PlaybackSources.Account> savedPlaybackAccounts() throws JSONException {
        List<PlaybackSources.Account> result = new ArrayList<>();
        for (int i=0;i<savedAccounts.length();i++) {
            JSONObject row=savedAccounts.getJSONObject(i), auth=row.optJSONObject("cookies");
            if (auth != null && hasCredential(auth)) result.add(new PlaybackSources.Account("qq",row.getString("uin"),
                    PlaybackSources.memberBadge(row.optString("vipBadge")),new JSONObject(auth.toString())));
        }
        return result;
    }

    synchronized JSONArray listAccounts() throws JSONException {
        JSONArray out = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject rec = savedAccounts.getJSONObject(i);
            String u = rec.optString("uin", "");
            String nick = rec.optString("nickname", "");
            // cookies 里没有任何可用凭证（qm_keyst / musickey / skey…）就是登录已过期。
            JSONObject jar = rec.optJSONObject("cookies");
            boolean expired = jar == null || !hasCredential(jar);
            if (expired) AccountSessionHealth.markExpired(appContext, "qq", u);
            else AccountSessionHealth.clearExpired(appContext, "qq", u);
            out.put(new JSONObject()
                .put("id", u)
                .put("uin", u)
                .put("nickname", nick.isEmpty() ? defaultNickname(u) : nick)
                .put("vipBadge", rec.optString("vipBadge", ""))
                .put("avatarUrl", rec.optString("avatarUrl", ""))
                .put("active", !activeUin.isEmpty() && activeUin.equals(u))
                .put("sessionExpired", expired)
                .put("platform", "qq"));
        }
        return out;
    }

    synchronized String cookieHeader() {
        JSONObject rec = isLoggedIn() ? findRecord(activeUin) : null;
        if (rec == null) return "";
        JSONObject c = rec.optJSONObject("cookies");
        return c == null ? "" : buildCookieHeader(c);
    }

    /** 优先当前激活的 QQ 账号，未激活时复用任意已保存的 QQ 账号 Cookie（供跨平台搜索/详情/播放使用）。 */
    synchronized String effectiveCookieHeader() {
        String active = cookieHeader();
        if (!active.isEmpty()) return active;
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject row = savedAccounts.optJSONObject(i);
            JSONObject auth = row != null ? row.optJSONObject("cookies") : null;
            if (auth != null && hasCredential(auth)) {
                String built = buildCookieHeader(auth);
                if (!built.isEmpty()) return built;
            }
        }
        return "uin=0; qqmusic_fromtag=66";
    }

    JSONObject loginWithCookieHeader(String rawHeader, int otherPlatformCount) throws Exception {
        return completeLogin(parseCookieString(rawHeader), false, otherPlatformCount);
    }

    JSONObject loginWithMergedCookies(Map<String, String> rawMap, int otherPlatformCount) throws Exception {
        return completeLogin(rawMap, true, otherPlatformCount);
    }

    private JSONObject completeLogin(Map<String, String> rawMap, boolean fromWeb, int otherPlatformCount) throws Exception {
        JSONObject filtered = new JSONObject();
        for (Map.Entry<String, String> entry : rawMap.entrySet()) {
            String k = entry.getKey() == null ? "" : entry.getKey().trim();
            String v = entry.getValue() == null ? "" : entry.getValue().trim();
            if (k.isEmpty() || v.isEmpty()) continue;
            if (RETAINED_KEYS.contains(k) || !fromWeb) {
                filtered.put(k, v);
            }
        }
        String identity = extractIdentity(filtered);
        if (identity.isEmpty()) {
            throw new IOException(fromWeb
                ? "未读取到 QQ/微信账号标识，请确认网页登录已经完成"
                : "Cookie 格式或登录态无效，请确认已完整复制");
        }
        if (!hasCredential(filtered)) {
            throw new IOException(fromWeb
                ? "已读取到账号，但缺少 QQ 音乐登录凭证，请在网页中重新登录后再同步"
                : "Cookie 格式或登录态无效，请确认已完整复制");
        }

        String resolvedUin = extractUin(filtered);
        String header = buildCookieHeader(filtered);
        ProfileResult profile = fetchProfile(resolvedUin, header, filtered);
        String badge = !profile.vipBadge.isEmpty() ? profile.vipBadge : fetchVipBadge(resolvedUin, header, filtered);

        JSONObject record = new JSONObject()
            .put("uin", resolvedUin)
            .put("nickname", profile.nickname)
            .put("vipBadge", badge)
            .put("avatarUrl", profile.avatarUrl)
            .put("cookies", filtered);

        synchronized (this) {
            JSONArray next = new JSONArray();
            boolean replaced = false;
            for (int i = 0; i < savedAccounts.length(); i++) {
                JSONObject existing = savedAccounts.getJSONObject(i);
                if (resolvedUin.equals(existing.optString("uin"))) {
                    next.put(record);
                    replaced = true;
                } else {
                    next.put(existing);
                }
            }
            if (!replaced) {
                if (savedAccounts.length() + otherPlatformCount >= 10) {
                    throw new IOException("最多保存十个账号，请先移除一个");
                }
                next.put(record);
            }
            commit(next, resolvedUin);
        }
        return status();
    }

    String refreshActiveNickname(String expectedUin) throws Exception {
        JSONObject rec, cookie;
        String id;
        synchronized (this) {
            id = activeUin;
            if (id.isEmpty() || !id.equals(expectedUin)) return "";
            rec = findRecord(id);
            cookie = rec == null ? null : rec.optJSONObject("cookies");
            if (cookie == null || !hasCredential(cookie)) return "";
        }
        String header = buildCookieHeader(cookie);
        ProfileResult fresh = fetchProfile(id, header, cookie, false);
        String vip = !fresh.vipBadge.isEmpty() ? fresh.vipBadge : fetchVipBadge(id, header, cookie);
        synchronized (this) {
            if (!id.equals(activeUin) || rec != findRecord(id)) return "";
            boolean nickChanged = !fresh.nickname.isEmpty() && !fresh.nickname.equals(rec.optString("nickname"));
            boolean avatarChanged = !fresh.avatarUrl.isEmpty() && !fresh.avatarUrl.equals(rec.optString("avatarUrl"));
            boolean vipChanged = !vip.isEmpty() && !vip.equals(rec.optString("vipBadge"));
            if (nickChanged || avatarChanged || vipChanged) {
                JSONArray next = new JSONArray();
                for (int i = 0; i < savedAccounts.length(); i++) {
                    JSONObject record = savedAccounts.getJSONObject(i);
                    if (record == rec) {
                        JSONObject updated = new JSONObject(rec.toString());
                        if (nickChanged) updated.put("nickname", fresh.nickname);
                        if (avatarChanged) updated.put("avatarUrl", fresh.avatarUrl);
                        if (vipChanged) updated.put("vipBadge", vip);
                        next.put(updated);
                    } else {
                        next.put(record);
                    }
                }
                commit(next, id);
            }
            return fresh.nickname;
        }
    }

    JSONObject switchAccount(String targetUin) throws Exception {
        JSONObject targetCookies;
        synchronized (this) {
            JSONObject rec = findRecord(targetUin);
            if (rec == null) throw new IOException("未找到已保存的 QQ 音乐账号");
            targetCookies = rec.optJSONObject("cookies");
            if (targetCookies == null || extractIdentity(targetCookies).isEmpty() || !hasCredential(targetCookies)) {
                AccountSessionHealth.markExpired(appContext, "qq", targetUin);
                throw new IOException("该 QQ 音乐账号登录已失效，请重新登录");
            }
        }
        String header = buildCookieHeader(targetCookies);
        ProfileResult profile = fetchProfile(targetUin, header, targetCookies);
        String badge = !profile.vipBadge.isEmpty() ? profile.vipBadge : fetchVipBadge(targetUin, header, targetCookies);

        synchronized (this) {
            JSONArray next = new JSONArray();
            boolean found = false;
            for (int i = 0; i < savedAccounts.length(); i++) {
                JSONObject existing = savedAccounts.getJSONObject(i);
                if (targetUin.equals(existing.optString("uin"))) {
                    existing.put("nickname", profile.nickname);
                    existing.put("vipBadge", badge);
                    existing.put("avatarUrl", profile.avatarUrl);
                    found = true;
                }
                next.put(existing);
            }
            if (!found) throw new IOException("未找到已保存的 QQ 音乐账号");
            commit(next, targetUin);
        }
        AccountSessionHealth.clearExpired(appContext, "qq", targetUin);
        return status();
    }

    synchronized void deactivateForSwitch() throws Exception {
        if (!activeUin.isEmpty()) {
            commit(savedAccounts, "");
        }
    }

    synchronized void removeAccount(String targetUin) throws Exception {
        if (targetUin == null || targetUin.isEmpty() || targetUin.equals(activeUin)) {
            throw new IOException("请先切换或退出当前账号");
        }
        JSONArray next = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject existing = savedAccounts.getJSONObject(i);
            if (!targetUin.equals(existing.optString("uin"))) next.put(existing);
        }
        commit(next, activeUin);
    }

    synchronized JSONObject logout() throws Exception {
        String current = activeUin;
        JSONArray next = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject existing = savedAccounts.getJSONObject(i);
            if (!current.equals(existing.optString("uin"))) next.put(existing);
        }
        commit(next, "");
        clearWebViewCookies();
        return status();
    }

    private static void clearWebViewCookies() {
        try {
            CookieManager cm = CookieManager.getInstance();
            for (String domain : new String[]{"https://y.qq.com", "https://c.y.qq.com", "https://u.y.qq.com", "https://qq.com", "https://ptlogin2.qq.com"}) {
                String existing = cm.getCookie(domain);
                if (existing == null || existing.isEmpty()) continue;
                for (String part : existing.split(";")) {
                    int eq = part.indexOf('=');
                    if (eq > 0) {
                        String name = part.substring(0, eq).trim();
                        if (!name.isEmpty()) {
                            cm.setCookie(domain, name + "=; Max-Age=0; Path=/");
                        }
                    }
                }
            }
            cm.flush();
        } catch (Exception ignored) {}
    }

    static Map<String, String> parseCookieString(String raw) {
        Map<String, String> out = new LinkedHashMap<>();
        if (raw == null) return out;
        String cleaned = raw.trim();
        if (cleaned.toLowerCase(Locale.ROOT).startsWith("cookie:")) {
            cleaned = cleaned.substring(7).trim();
        }
        cleaned = cleaned.replace('\r', ';').replace('\n', ';');
        for (String part : cleaned.split(";")) {
            int eq = part.indexOf('=');
            if (eq <= 0) continue;
            String k = part.substring(0, eq).trim();
            String v = part.substring(eq + 1).trim();
            if (!k.isEmpty() && !v.isEmpty()) {
                out.put(k, v);
            }
        }
        return out;
    }

    private static String extractIdentity(JSONObject obj) {
        for (String k : IDENTITY_KEYS) {
            String v = obj.optString(k, "").trim();
            if (!v.isEmpty() && !"0".equals(v) && !"o0".equalsIgnoreCase(v)) {
                return v;
            }
        }
        return "";
    }

    private static boolean hasCredential(JSONObject obj) {
        for (String k : CREDENTIAL_KEYS) {
            if (!obj.optString(k, "").trim().isEmpty()) return true;
        }
        return false;
    }

    private static String extractUin(JSONObject obj) {
        for (String k : new String[]{"uin", "p_uin", "wxuin", "wxopenid"}) {
            String v = obj.optString(k, "").trim();
            if (v.isEmpty() || "0".equals(v)) continue;
            if (k.equals("wxopenid")) return v;
            String stripped = v.replaceFirst("^[oO]+", "").replaceFirst("^0+", "");
            if (!stripped.isEmpty()) return stripped;
        }
        return "";
    }

    private static String defaultNickname(String uin) {
        return uin == null || uin.isEmpty() ? "QQ音乐用户" : ("QQ音乐用户 " + uin);
    }

    /** 跨平台借源时要带该账号的 Cookie，否则 QQ 的 vkey 直链会 403。 */
    static String cookieHeaderFor(PlaybackSources.Account account) {
        return account == null ? "" : buildCookieHeader(account.credentials());
    }

    private static String buildCookieHeader(JSONObject obj) {
        StringBuilder sb = new StringBuilder();
        Iterator<String> it = obj.keys();
        while (it.hasNext()) {
            String k = it.next();
            String v = obj.optString(k, "");
            if (v.isEmpty()) continue;
            if (sb.length() > 0) sb.append("; ");
            sb.append(k).append("=").append(v);
        }
        return sb.toString();
    }

    private static final class ProfileResult {
        final String nickname;
        final String avatarUrl;
        final String vipBadge;
        ProfileResult(String nickname, String avatarUrl) {
            this(nickname, avatarUrl, "");
        }
        ProfileResult(String nickname, String avatarUrl, String vipBadge) {
            this.nickname = nickname;
            this.avatarUrl = avatarUrl;
            this.vipBadge = vipBadge == null ? "" : vipBadge;
        }
    }

    private static String usableNickname(String raw) {
        if (raw == null) return "";
        String nick = raw.trim();
        if (nick.isEmpty()) return "";
        String compact = nick.replace(" ", "");
        if (compact.startsWith("QQ音乐用户")) return "";
        return nick;
    }

    private static String decodedPtNickname(JSONObject cookiesObj) {
        if (cookiesObj == null) return "";
        List<String> keys = new ArrayList<>();
        Iterator<String> it = cookiesObj.keys();
        while (it.hasNext()) {
            String k = it.next();
            if ("ptnick".equals(k) || k.startsWith("ptnick_")) keys.add(k);
        }
        Collections.sort(keys);
        for (String key : keys) {
            String raw = cookiesObj.optString(key, "").trim();
            if (raw.isEmpty()) continue;
            String text = raw;
            try { text = URLDecoder.decode(raw, "UTF-8"); } catch (Exception ignored) {}
            if (text.length() >= 2 && (text.length() % 2 == 0) && text.matches("[0-9a-fA-F]+")) {
                try {
                    byte[] bytes = new byte[text.length() / 2];
                    for (int i = 0; i < bytes.length; i++) {
                        bytes[i] = (byte) Integer.parseInt(text.substring(i * 2, i * 2 + 2), 16);
                    }
                    String decoded = new String(bytes, StandardCharsets.UTF_8);
                    boolean hasControl = false;
                    for (int i = 0; i < decoded.length(); i++) {
                        if (Character.isISOControl(decoded.charAt(i))) { hasControl = true; break; }
                    }
                    if (!hasControl) {
                        String clean = usableNickname(decoded);
                        if (!clean.isEmpty()) return clean;
                    }
                } catch (Exception ignored) {}
            }
            String clean = usableNickname(text);
            if (!clean.isEmpty()) return clean;
        }
        for (String key : new String[]{"nick", "nickname"}) {
            String raw = cookiesObj.optString(key, "").trim();
            if (!raw.isEmpty()) {
                try { raw = URLDecoder.decode(raw, "UTF-8"); } catch (Exception ignored) {}
                String clean = usableNickname(raw);
                if (!clean.isEmpty()) return clean;
            }
        }
        return "";
    }

    private static boolean isWeChatCookies(JSONObject cookiesObj) {
        if (cookiesObj == null) return false;
        String explicit = cookiesObj.optString("music_login_type", cookiesObj.optString("tmeLoginType", "")).trim();
        if ("1".equals(explicit)) return true;
        if ("2".equals(explicit)) return false;
        if ("2".equals(cookiesObj.optString("login_type", "").trim())) return true;
        return !cookiesObj.optString("wxuin", "").isEmpty()
            || !cookiesObj.optString("wxopenid", "").isEmpty()
            || !cookiesObj.optString("wxskey", "").isEmpty();
    }

    private static int loginType(JSONObject cookiesObj) {
        if (cookiesObj == null) return 2;
        String explicit = cookiesObj.optString("music_login_type", cookiesObj.optString("tmeLoginType", "")).trim();
        if ("1".equals(explicit)) return 1;
        if ("2".equals(explicit)) return 2;
        return isWeChatCookies(cookiesObj) ? 1 : 2;
    }

    private static String loginKey(JSONObject cookiesObj) {
        if (cookiesObj == null) return "";
        for (String k : new String[]{"musickey", "qm_keyst", "qqmusic_key", "music_key", "wxskey", "wx_skey", "p_skey", "skey"}) {
            String v = cookiesObj.optString(k, "").trim();
            if (!v.isEmpty()) return v;
        }
        return "";
    }

    private static String encryptedUin(JSONObject cookiesObj) {
        if (cookiesObj == null) return "";
        for (String k : new String[]{"encryptUin", "euin", "encrypt_uin"}) {
            String v = cookiesObj.optString(k, "").trim();
            if (!v.isEmpty()) return v;
        }
        return "";
    }

    private static String appCookieHeader(String uin, JSONObject cookiesObj) {
        String key = loginKey(cookiesObj);
        int lt = loginType(cookiesObj);
        List<String> pairs = new ArrayList<>();
        if (uin != null && !uin.isEmpty() && !"0".equals(uin)) {
            pairs.add("uin=" + uin);
            pairs.add("qqmusic_uin=" + uin);
        }
        if (!key.isEmpty()) {
            pairs.add("qm_keyst=" + key);
            pairs.add("qqmusic_key=" + key);
            pairs.add("musickey=" + key);
        }
        pairs.add("tmeLoginType=" + lt);
        if (cookiesObj != null) {
            String wxuin = cookiesObj.optString("wxuin", "").trim();
            String wxopenid = cookiesObj.optString("wxopenid", "").trim();
            if (!wxuin.isEmpty()) pairs.add("wxuin=" + wxuin);
            if (!wxopenid.isEmpty()) pairs.add("wxopenid=" + wxopenid);
        }
        return android.text.TextUtils.join("; ", pairs);
    }

    private static String playlistCookieHeader(JSONObject cookiesObj) {
        if (cookiesObj == null) return "";
        boolean excludeUin = isWeChatCookies(cookiesObj) && !cookiesObj.optString("wxuin", "").isEmpty();
        StringBuilder sb = new StringBuilder();
        Iterator<String> it = cookiesObj.keys();
        while (it.hasNext()) {
            String k = it.next();
            if (excludeUin && "uin".equals(k)) continue;
            String v = cookiesObj.optString(k, "");
            if (v.isEmpty()) continue;
            if (sb.length() > 0) sb.append("; ");
            sb.append(k).append("=").append(v);
        }
        return sb.toString();
    }

    private static String firstNonEmptyString(JSONObject obj, String... keys) {
        if (obj == null) return "";
        for (String k : keys) {
            Object raw = obj.opt(k);
            if (raw == null || raw == JSONObject.NULL) continue;
            String s = String.valueOf(raw).trim();
            if (!s.isEmpty() && !"null".equalsIgnoreCase(s)) return s;
        }
        return "";
    }

    private static String nonZeroId(JSONObject obj, String... keys) {
        String s = firstNonEmptyString(obj, keys);
        return (s.isEmpty() || "0".equals(s)) ? "" : s;
    }

    private static JSONObject postMusicuRaw(JSONObject payload, String cookieHeader, String userAgent) {
        HttpURLConnection con = null;
        try {
            con = (HttpURLConnection) new URL("https://u.y.qq.com/cgi-bin/musicu.fcg").openConnection();
            con.setRequestMethod("POST");
            con.setDoOutput(true);
            con.setConnectTimeout(10000);
            con.setReadTimeout(15000);
            con.setRequestProperty("Content-Type", "application/json");
            if (cookieHeader != null && !cookieHeader.isEmpty()) con.setRequestProperty("Cookie", cookieHeader);
            con.setRequestProperty("Referer", "https://y.qq.com/");
            con.setRequestProperty("User-Agent", userAgent != null ? userAgent : API_UA);
            byte[] bytes = payload.toString().getBytes(StandardCharsets.UTF_8);
            try (OutputStream out = con.getOutputStream()) {
                out.write(bytes);
            }
            if (con.getResponseCode() == 200) {
                return new JSONObject(readStream(con.getInputStream()));
            }
        } catch (Exception ignored) {
        } finally {
            if (con != null) con.disconnect();
        }
        return null;
    }

    private static JSONObject postAppMusicu(String module, String method, JSONObject param, String uin, JSONObject cookiesObj) {
        try {
            String key = loginKey(cookiesObj);
            int lt = loginType(cookiesObj);
            JSONObject comm = new JSONObject()
                .put("ct", 11)
                .put("cv", 14090008)
                .put("v", 14090008)
                .put("chid", "10003505")
                .put("tmeAppID", "qqmusic")
                .put("format", "json")
                .put("inCharset", "utf-8")
                .put("outCharset", "utf-8")
                .put("tmeLoginType", lt);
            if (uin != null && !uin.isEmpty() && !"0".equals(uin)) {
                comm.put("qq", uin);
                comm.put("uin", uin);
            }
            if (!key.isEmpty()) comm.put("authst", key);
            JSONObject payload = new JSONObject()
                .put("comm", comm)
                .put("req_0", new JSONObject()
                    .put("module", module)
                    .put("method", method)
                    .put("param", param != null ? param : new JSONObject()));
            JSONObject root = postMusicuRaw(payload, appCookieHeader(uin, cookiesObj), "QQMusic 14090008(android 10)");
            if (root == null || root.optInt("code", -1) != 0) return null;
            JSONObject req0 = root.optJSONObject("req_0");
            if (req0 == null || req0.optInt("code", -1) != 0) return null;
            return req0.optJSONObject("data");
        } catch (Exception ignored) {
            return null;
        }
    }

    private static JSONArray extractPlaylistArray(JSONObject json) {
        if (json == null) return null;
        for (String reqKey : new String[]{"req_1", "req_0", "req"}) {
            JSONObject req = json.optJSONObject(reqKey);
            JSONObject data = req != null ? req.optJSONObject("data") : null;
            if (data == null) continue;
            for (String field : new String[]{"v_playlist", "playlist", "list", "v_list"}) {
                JSONArray arr = data.optJSONArray(field);
                if (arr != null && arr.length() > 0) return arr;
            }
            JSONObject body = data.optJSONObject("body");
            if (body != null) {
                JSONArray arr = body.optJSONArray("v_playlist");
                if (arr != null && arr.length() > 0) return arr;
            }
        }
        return null;
    }

    private static ProfileResult fetchProfile(String uin, String cookieHeader, JSONObject cookiesObj) {
        return fetchProfile(uin, cookieHeader, cookiesObj, true);
    }

    private static ProfileResult fetchProfile(String uin, String cookieHeader, JSONObject cookiesObj, boolean usesFallback) {
        String ptNick = decodedPtNickname(cookiesObj);
        String fallbackNick = usesFallback ? (ptNick.isEmpty() ? defaultNickname(uin) : ptNick) : ptNick;
        String fallbackAvatar = cookiesObj != null ? QQMusicCatalog.httpsUrl(cookiesObj.optString("logo", "")) : "";

        String resolvedNick = "";
        String resolvedAvatar = fallbackAvatar;
        String resolvedVip = "";

        // 1. App 会话 UnifiedHomepageSrv.GetHomepageHeader
        String euin = encryptedUin(cookiesObj);
        List<String> targets = new ArrayList<>();
        if (!euin.isEmpty()) targets.add(euin);
        if (uin != null && !uin.isEmpty() && !"0".equals(uin) && !targets.contains(uin)) targets.add(uin);
        for (String target : targets) {
            try {
                JSONObject data = postAppMusicu(
                    "music.UnifiedHomepage.UnifiedHomepageSrv",
                    "GetHomepageHeader",
                    new JSONObject().put("uin", target).put("IsQueryTabDetail", 0),
                    uin,
                    cookiesObj
                );
                JSONObject info = data != null ? data.optJSONObject("Info") : null;
                JSONObject base = info != null ? info.optJSONObject("BaseInfo") : null;
                if (base != null) {
                    String n = usableNickname(firstNonEmptyString(base, "Name", "Nick", "Nickname"));
                    String a = QQMusicCatalog.httpsUrl(firstNonEmptyString(base, "BigAvatar", "Avatar", "HeadPic", "Logo"));
                    if (resolvedNick.isEmpty() && !n.isEmpty()) resolvedNick = n;
                    if (resolvedAvatar.isEmpty() && !a.isEmpty()) resolvedAvatar = a;
                    if (!resolvedNick.isEmpty() && !resolvedAvatar.isEmpty()) break;
                }
            } catch (Exception ignored) {}
        }

        // 2. GetLoginUserInfo
        if (resolvedNick.isEmpty() || resolvedAvatar.isEmpty()) {
            try {
                JSONObject infoData = postAppMusicu(
                    "music.UserInfo.userInfoServer",
                    "GetLoginUserInfo",
                    new JSONObject(),
                    uin,
                    cookiesObj
                );
                if (infoData == null) {
                    String key = loginKey(cookiesObj);
                    int lt = loginType(cookiesObj);
                    long numUin = 0L;
                    try { if (uin != null && !uin.isEmpty()) numUin = Long.parseLong(uin); } catch (Exception ignored) {}
                    JSONObject webComm = new JSONObject()
                        .put("ct", 24).put("cv", 0).put("uin", numUin).put("format", "json").put("tmeLoginType", lt);
                    if (uin != null && !uin.isEmpty() && !"0".equals(uin)) webComm.put("qq", uin);
                    if (!key.isEmpty()) webComm.put("authst", key);
                    JSONObject root = postMusicuRaw(new JSONObject()
                        .put("comm", webComm)
                        .put("req_0", new JSONObject()
                            .put("module", "music.UserInfo.userInfoServer")
                            .put("method", "GetLoginUserInfo")
                            .put("param", new JSONObject())), cookieHeader, API_UA);
                    JSONObject req0 = root != null ? root.optJSONObject("req_0") : null;
                    if (req0 != null && req0.optInt("code", -1) == 0) infoData = req0.optJSONObject("data");
                }
                JSONObject info = infoData != null ? infoData.optJSONObject("info") : null;
                if (info != null) {
                    String n = usableNickname(firstNonEmptyString(info, "nick", "nickname"));
                    String a = QQMusicCatalog.httpsUrl(firstNonEmptyString(info, "logo", "headpic", "headurl", "avatar", "avatarUrl", "pic"));
                    if (resolvedNick.isEmpty() && !n.isEmpty()) resolvedNick = n;
                    if (resolvedAvatar.isEmpty() && !a.isEmpty()) resolvedAvatar = a;
                }
            } catch (Exception ignored) {}
        }

        // 3. Legacy fcg_get_profile_homepage with real gtk + userid=0 fallback
        if (resolvedNick.isEmpty() || resolvedAvatar.isEmpty()) {
            int gtk = calcGtk(cookiesObj != null ? cookiesObj : new JSONObject());
            String pCookie = playlistCookieHeader(cookiesObj);
            List<String> cookieCandidates = new ArrayList<>();
            if (!pCookie.isEmpty()) cookieCandidates.add(pCookie);
            if (cookieHeader != null && !cookieHeader.isEmpty() && !cookieCandidates.contains(cookieHeader)) cookieCandidates.add(cookieHeader);
            List<String> homeUrls = new ArrayList<>();
            if (uin != null && uin.matches("[0-9]+")) {
                homeUrls.add("https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid="
                    + uin + "&reqfrom=1&g_tk=" + gtk + "&loginUin=" + uin
                    + "&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0");
            }
            homeUrls.add("https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&ct=20&userid=0&reqfrom=1&reqtype=0&g_tk=" + gtk + "&format=json");
            outer: for (String url : homeUrls) {
                for (String ck : cookieCandidates) {
                    JSONObject json = httpGetJson(url, ck, "https://y.qq.com/");
                    if (json == null || json.optInt("code", -1) != 0) continue;
                    JSONObject data = json.optJSONObject("data");
                    JSONObject creator = data != null ? data.optJSONObject("creator") : null;
                    if (creator != null) {
                        String n = usableNickname(firstNonEmptyString(creator, "nick", "nickname"));
                        String a = QQMusicCatalog.httpsUrl(firstNonEmptyString(creator, "headpic", "logo", "headurl"));
                        String v = parseVipBadgeFromCreator(creator);
                        if (resolvedNick.isEmpty() && !n.isEmpty()) resolvedNick = n;
                        if (resolvedAvatar.isEmpty() && !a.isEmpty()) resolvedAvatar = a;
                        if (resolvedVip.isEmpty() && !v.isEmpty()) resolvedVip = v;
                        if (!resolvedNick.isEmpty() && !resolvedAvatar.isEmpty()) break outer;
                    }
                }
            }
        }

        if (resolvedAvatar.isEmpty() && !isWeChatCookies(cookiesObj) && uin != null && uin.matches("[0-9]+")) {
            resolvedAvatar = "https://q.qlogo.cn/headimg_dl?dst_uin=" + uin + "&spec=640";
        }

        return new ProfileResult(resolvedNick.isEmpty() ? fallbackNick : resolvedNick, resolvedAvatar, resolvedVip);
    }

    private static String parseVipBadgeFromCreator(JSONObject creator) {
        if (creator == null) return "";
        JSONArray lvinfo = creator.optJSONArray("lvinfo");
        String best = "";
        int bestRank = 0; // 200+ for SVIP, 100+ for VIP
        if (lvinfo != null) {
            for (int i = 0; i < lvinfo.length(); i++) {
                JSONObject item = lvinfo.optJSONObject(i);
                if (item == null) continue;
                String url = item.optString("iconurl", "").toLowerCase(Locale.US);
                if (url.isEmpty() || url.contains("grey") || url.contains("gray") || url.contains("off")) continue;
                // Extract filename from iconurl, e.g. svip_g8.png, svip8.png, nsvip8.png, vip_g7.png, vip7.png, g_vip7.png
                int slash = url.lastIndexOf('/');
                String file = slash >= 0 ? url.substring(slash + 1) : url;
                java.util.regex.Matcher sm = java.util.regex.Pattern.compile("svip[^0-9]*([1-9][0-9]*)").matcher(file);
                if (sm.find()) {
                    int lv = Integer.parseInt(sm.group(1));
                    int rank = 200 + lv;
                    if (rank > bestRank) { bestRank = rank; best = "SVIP" + lv; }
                    continue;
                }
                java.util.regex.Matcher vm = java.util.regex.Pattern.compile("(?:^|[_-])(?:[a-z]*?)vip[^0-9]*([1-9][0-9]*)").matcher(file);
                if (vm.find()) {
                    int lv = Integer.parseInt(vm.group(1));
                    int rank = 100 + lv;
                    if (rank > bestRank) { bestRank = rank; best = "VIP" + lv; }
                }
            }
        }
        return best;
    }

    private static String fetchVipBadge(String uin, String cookieHeader, JSONObject cookiesObj) {
        try {
            JSONObject appData = postAppMusicu(
                "VipLogin.VipLoginInter",
                "vip_login_base",
                new JSONObject(),
                uin,
                cookiesObj
            );
            JSONObject identity = appData != null ? appData.optJSONObject("identity") : null;
            if (identity != null) {
                if (identity.optInt("HugeVip", 0) > 0) return "超级会员";
                if (identity.optInt("LMFlag", 0) > 0 || identity.optInt("svip", 0) > 0) return "豪华绿钻";
                if (identity.optInt("vip", 0) > 0) return "绿钻 VIP";
            }

            String key = loginKey(cookiesObj);
            int lt = loginType(cookiesObj);
            long numUin = 0L;
            try { if (uin != null && !uin.isEmpty()) numUin = Long.parseLong(uin); } catch (Exception ignored) {}
            JSONObject comm = new JSONObject()
                .put("ct", 24).put("cv", 0).put("uin", numUin).put("format", "json").put("tmeLoginType", lt);
            if (uin != null && !uin.isEmpty() && !"0".equals(uin)) comm.put("qq", uin);
            if (!key.isEmpty()) comm.put("authst", key);
            String ck = appCookieHeader(uin, cookiesObj);
            String effectiveCk = !ck.isEmpty() ? ck : (cookieHeader == null ? "" : cookieHeader);

            JSONObject vipRoot = postMusicuRaw(new JSONObject()
                .put("comm", comm)
                .put("req_0", new JSONObject()
                    .put("module", "VipLogin.VipLoginInter")
                    .put("method", "vip_login_base")
                    .put("param", new JSONObject())), effectiveCk, API_UA);
            JSONObject vipReq0 = vipRoot != null ? vipRoot.optJSONObject("req_0") : null;
            if (vipReq0 != null && vipReq0.optInt("code", -1) == 0) {
                JSONObject vipData = vipReq0.optJSONObject("data");
                JSONObject webIdentity = vipData != null ? vipData.optJSONObject("identity") : null;
                if (webIdentity != null) {
                    if (webIdentity.optInt("HugeVip", 0) > 0) return "超级会员";
                    if (webIdentity.optInt("LMFlag", 0) > 0 || webIdentity.optInt("svip", 0) > 0) return "豪华绿钻";
                    if (webIdentity.optInt("vip", 0) > 0) return "绿钻 VIP";
                }
            }

            JSONObject res = postMusicuRaw(new JSONObject()
                .put("comm", comm)
                .put("req_0", new JSONObject()
                    .put("module", "music.member.getVipInfo")
                    .put("method", "get_vip_info")
                    .put("param", new JSONObject())), cookieHeader != null && !cookieHeader.isEmpty() ? cookieHeader : effectiveCk, API_UA);
            JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
            JSONObject data = req0 != null ? req0.optJSONObject("data") : null;
            if (data != null) {
                if (data.optInt("super_vip", 0) > 0 || data.optInt("svip", 0) > 0) return "超级会员";
                if (data.optInt("vip", 0) > 0 || data.optInt("green_vip", 0) > 0 || data.optInt("is_vip", 0) > 0) return "绿钻 VIP";
                String vipType = data.optString("vip_type", "").trim();
                if (!vipType.isEmpty() && !"0".equals(vipType)) return "VIP";
            }
        } catch (Exception ignored) {}
        return "";
    }

    private static String readStream(InputStream in) throws IOException {
        try (InputStream s = in; ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = s.read(buf)) != -1) out.write(buf, 0, n);
            return out.toString("UTF-8");
        }
    }

    private static int calcGtk(JSONObject cookiesObj) {
        String key = "";
        for (String k : new String[]{"p_skey", "skey", "qm_keyst", "qqmusic_key"}) {
            String v = cookiesObj.optString(k, "").trim();
            if (!v.isEmpty()) { key = v; break; }
        }
        int hash = 5381;
        for (int i = 0; i < key.length(); i++) {
            hash += (hash << 5) + key.charAt(i);
        }
        return hash & 0x7fffffff;
    }

    private static JSONObject httpGetJson(String url, String cookieHeader, String referer) {
        HttpURLConnection con = null;
        try {
            con = (HttpURLConnection) new URL(url).openConnection();
            con.setRequestMethod("GET");
            con.setConnectTimeout(10000);
            con.setReadTimeout(12000);
            con.setRequestProperty("Cookie", cookieHeader);
            con.setRequestProperty("Referer", referer);
            con.setRequestProperty("User-Agent", API_UA);
            if (con.getResponseCode() == 200) {
                String body = readStream(con.getInputStream()).trim();
                if (body.startsWith("{")) return new JSONObject(body);
                int l = body.indexOf('('), r = body.lastIndexOf(')');
                if (l >= 0 && r > l) return new JSONObject(body.substring(l + 1, r));
            }
        } catch (Exception ignored) {
        } finally {
            if (con != null) con.disconnect();
        }
        return null;
    }

    private static final class LibraryBuckets {
        final String currentUin;
        JSONObject likedPlaylist = null;
        final JSONArray created = new JSONArray();
        final JSONArray collected = new JSONArray();
        final Set<String> createdIds = new HashSet<>();
        final Set<String> collectedIds = new HashSet<>();
        LibraryBuckets(String currentUin) { this.currentUin = currentUin; }
    }

    private static int parseIntFlexible(JSONObject item, int fallback, String... keys) {
        if (item == null) return fallback;
        for (String k : keys) {
            if (!item.has(k) || item.isNull(k)) continue;
            Object raw = item.opt(k);
            if (raw instanceof Number) return ((Number) raw).intValue();
            try {
                String s = String.valueOf(raw).trim();
                if (!s.isEmpty()) return (int) Double.parseDouble(s);
            } catch (Exception ignored) {}
        }
        return fallback;
    }

    private void appendLibraryItem(LibraryBuckets b, JSONObject item, boolean owned) throws JSONException {
        if (item == null) return;
        int dirid = parseIntFlexible(item, 0, "dirid", "dirId");
        String dissidStr = nonZeroId(item, "dissid", "diss_id", "dissId");
        String tidStr = nonZeroId(item, "tid");
        String fallbackIdStr = nonZeroId(item, "id");
        String rawName = firstNonEmptyString(item, "dirName", "diss_name", "dissname", "name", "title", "dissName");
        String hostname = firstNonEmptyString(item, "hostname");
        String checkText = (rawName + " " + hostname).toLowerCase(Locale.US);
        if (checkText.contains("qzone") || checkText.contains("空间") || checkText.contains("背景音乐")) return;

        if (dirid == 201 || (dirid == 0 && ("我喜欢".equals(rawName) || "我的喜欢".equals(rawName) || "喜欢的音乐".equals(rawName)))) {
            String resolvedId = !dissidStr.isEmpty() ? dissidStr : (!tidStr.isEmpty() ? tidStr : (!fallbackIdStr.isEmpty() ? fallbackIdStr : "201"));
            int count = parseIntFlexible(item, 0, "songNum", "song_cnt", "songnum", "total_song_num", "num0", "song_count");
            if (b.likedPlaylist == null
                || (("201".equals(b.likedPlaylist.optString("id")) || b.likedPlaylist.optInt("trackCount", 0) == 0)
                    && ((!"201".equals(resolvedId) && !resolvedId.isEmpty()) || count > 0))) {
                b.likedPlaylist = new JSONObject()
                    .put("id", resolvedId)
                    .put("dirid", 201)
                    .put("name", rawName.isEmpty() ? "我喜欢的音乐" : rawName)
                    .put("coverImgUrl", resolvePlaylistCover(resolvedId, ""))
                    .put("trackCount", count)
                    .put("specialType", 5)
                    .put("platform", "qq");
            }
            return;
        }

        if (dissidStr.isEmpty() && tidStr.isEmpty() && dirid > 0) return;
        String id = !dissidStr.isEmpty() ? dissidStr : (!tidStr.isEmpty() ? tidStr : fallbackIdStr);
        if (id.isEmpty() || "0".equals(id)) return;
        String remoteCover = QQMusicCatalog.httpsUrl(firstNonEmptyString(
            item, "diss_cover", "dir_pic_url", "logo", "albumPicUrl", "bigpicUrl", "picUrl", "picurl", "pic_url", "cover", "cover_url", "headurl", "imgurl"
        ));
        int count = parseIntFlexible(item, 0, "songNum", "song_cnt", "songnum", "total_song_num", "song_count");
        if (count == 0) {
            String sub = item.optString("subtitle", "");
            java.util.regex.Matcher m = java.util.regex.Pattern.compile("(\\d+)").matcher(sub);
            if (m.find()) {
                try { count = Integer.parseInt(m.group(1)); } catch (Exception ignored) {}
            }
        }
        String name = rawName.isEmpty() ? "未命名歌单" : rawName;

        if (owned) {
            if (!b.createdIds.add(id)) {
                for (int j = 0; j < b.created.length(); j++) {
                    JSONObject existing = b.created.optJSONObject(j);
                    if (existing != null && id.equals(existing.optString("id"))) {
                        if (dirid > 0 && existing.optInt("dirid", 0) == 0) existing.put("dirid", dirid);
                        if (existing.optInt("trackCount", 0) == 0 && count > 0) existing.put("trackCount", count);
                        break;
                    }
                }
                return;
            }
            b.created.put(new JSONObject()
                .put("id", id)
                .put("dirid", dirid)
                .put("name", name)
                .put("coverImgUrl", resolvePlaylistCover(id, remoteCover))
                .put("trackCount", count)
                .put("platform", "qq"));
        } else {
            if (!b.collectedIds.add(id)) return;
            b.collected.put(new JSONObject()
                .put("id", id)
                .put("dirid", dirid)
                .put("name", name)
                .put("coverImgUrl", resolvePlaylistCover(id, remoteCover))
                .put("trackCount", count)
                .put("platform", "qq"));
        }
    }

    JSONObject fetchLibrary() throws Exception {
        String currentUin;
        JSONObject currentCookies;
        JSONObject currentStatus;
        synchronized (this) {
            if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
            JSONObject rec = findRecord(activeUin);
            currentUin = activeUin;
            currentCookies = new JSONObject(rec.getJSONObject("cookies").toString());
            currentStatus = status();
        }
        String cookieHeader = buildCookieHeader(currentCookies);

        boolean needsProfileHeal = usableNickname(currentStatus.optString("nickname", "")).isEmpty()
            || currentStatus.optString("avatarUrl", "").trim().isEmpty()
            || currentStatus.optString("vipBadge", "").trim().isEmpty();
        if (needsProfileHeal) {
            ProfileResult healedProfile = fetchProfile(currentUin, cookieHeader, currentCookies, false);
            String healedVip = !healedProfile.vipBadge.isEmpty() ? healedProfile.vipBadge : fetchVipBadge(currentUin, cookieHeader, currentCookies);
            boolean changed = false;
            if (!healedProfile.nickname.isEmpty() && !healedProfile.nickname.equals(currentStatus.optString("nickname"))) {
                currentStatus.put("nickname", healedProfile.nickname);
                changed = true;
            }
            if (!healedProfile.avatarUrl.isEmpty() && !healedProfile.avatarUrl.equals(currentStatus.optString("avatarUrl"))) {
                currentStatus.put("avatarUrl", healedProfile.avatarUrl);
                changed = true;
            }
            if (!healedVip.isEmpty() && !healedVip.equals(currentStatus.optString("vipBadge"))) {
                currentStatus.put("vipBadge", healedVip);
                changed = true;
            }
            if (changed) {
                synchronized (this) {
                    JSONObject rec = findRecord(currentUin);
                    if (rec != null) {
                        if (!healedProfile.nickname.isEmpty()) rec.put("nickname", healedProfile.nickname);
                        if (!healedProfile.avatarUrl.isEmpty()) rec.put("avatarUrl", healedProfile.avatarUrl);
                        if (!healedVip.isEmpty()) rec.put("vipBadge", healedVip);
                        try { commit(savedAccounts, activeUin); } catch (Exception ignored) {}
                    }
                }
            }
        }

        String playlistCookie = playlistCookieHeader(currentCookies);
        List<String> cookieCandidates = new ArrayList<>();
        if (!playlistCookie.isEmpty()) cookieCandidates.add(playlistCookie);
        if (!cookieHeader.isEmpty() && !cookieCandidates.contains(cookieHeader)) cookieCandidates.add(cookieHeader);
        int gtk = calcGtk(currentCookies);

        LibraryBuckets buckets = new LibraryBuckets(currentUin);

        // 1. Modern App channel (required for WeChat 64-bit wxuin / str_musicid accounts)
        if (currentUin.matches("[0-9]+")) {
            JSONObject baseData = postAppMusicu(
                "music.musicasset.PlaylistBaseRead",
                "GetPlaylistByUin",
                new JSONObject().put("uin", currentUin),
                currentUin,
                currentCookies
            );
            JSONArray baseRows = baseData != null ? baseData.optJSONArray("v_playlist") : null;
            if (baseRows != null) {
                for (int i = 0; i < baseRows.length(); i++) {
                    appendLibraryItem(buckets, baseRows.optJSONObject(i), true);
                }
            }
        }

        String euin = encryptedUin(currentCookies);
        if (euin.isEmpty()) {
            String discoverUrl = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&ct=20&userid=0&reqfrom=1&reqtype=0&format=json";
            for (String ck : cookieCandidates) {
                JSONObject res = httpGetJson(discoverUrl, ck, "https://y.qq.com/portal/profile.html");
                JSONObject data = res != null ? res.optJSONObject("data") : null;
                JSONObject creator = data != null ? data.optJSONObject("creator") : null;
                String discovered = firstNonEmptyString(creator, "encrypt_uin", "encryptUin");
                if (!discovered.isEmpty()) {
                    euin = discovered;
                    currentCookies.put("encryptUin", discovered);
                    currentCookies.put("euin", discovered);
                    synchronized (this) {
                        JSONObject rec = findRecord(currentUin);
                        JSONObject ckObj = rec != null ? rec.optJSONObject("cookies") : null;
                        if (ckObj != null) {
                            ckObj.put("encryptUin", discovered);
                            ckObj.put("euin", discovered);
                            try { commit(savedAccounts, activeUin); } catch (Exception ignored) {}
                        }
                    }
                    break;
                }
            }
        }
        if (!euin.isEmpty()) {
            int offset = 0;
            for (int page = 0; page < 20; page++) {
                JSONObject favData = postAppMusicu(
                    "music.musicasset.PlaylistFavRead",
                    "CgiGetPlaylistFavInfo",
                    new JSONObject().put("uin", euin).put("offset", offset).put("size", 100),
                    currentUin,
                    currentCookies
                );
                JSONArray favRows = favData != null ? favData.optJSONArray("v_list") : null;
                if (favRows == null || favRows.length() == 0) break;
                int prevCount = buckets.collected.length();
                for (int i = 0; i < favRows.length(); i++) {
                    appendLibraryItem(buckets, favRows.optJSONObject(i), false);
                }
                offset += favRows.length();
                if (favData.optInt("hasmore", 0) != 1 || buckets.collected.length() == prevCount) break;
            }
        }

        // 2. Legacy c.y.qq.com channel fallback (trying playlistCookieHeader without uin=wxuin first)
        if (currentUin.matches("[0-9]+")) {
            if (buckets.likedPlaylist == null || buckets.created.length() == 0) {
                String homeUrl = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid="
                    + currentUin + "&reqfrom=1&g_tk=" + gtk + "&loginUin=" + currentUin
                    + "&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
                for (String ck : cookieCandidates) {
                    JSONObject home = httpGetJson(homeUrl, ck, "https://y.qq.com/portal/profile.html");
                    JSONObject data = home != null && home.optInt("code", -1) == 0 ? home.optJSONObject("data") : null;
                    if (data == null) continue;
                    JSONObject creator = data.optJSONObject("creator");
                    if (creator != null) {
                        String nick = usableNickname(firstNonEmptyString(creator, "nick", "nickname"));
                        String head = QQMusicCatalog.httpsUrl(firstNonEmptyString(creator, "headpic", "logo"));
                        String vip = parseVipBadgeFromCreator(creator);
                        if (vip.isEmpty()) vip = fetchVipBadge(currentUin, cookieHeader, currentCookies);
                        if (!nick.isEmpty()) currentStatus.put("nickname", nick);
                        if (!head.isEmpty()) currentStatus.put("avatarUrl", head);
                        if (!vip.isEmpty()) currentStatus.put("vipBadge", vip);
                        synchronized (this) {
                            JSONObject rec = findRecord(currentUin);
                            if (rec != null) {
                                if (!nick.isEmpty()) rec.put("nickname", nick);
                                if (!head.isEmpty()) rec.put("avatarUrl", head);
                                if (!vip.isEmpty()) rec.put("vipBadge", vip);
                                try { commit(savedAccounts, activeUin); } catch (Exception ignored) {}
                            }
                        }
                    }
                    JSONArray mymusic = data.optJSONArray("mymusic");
                    if (mymusic != null && mymusic.length() > 0) {
                        JSONObject fav = mymusic.optJSONObject(0);
                        if (fav != null) {
                            String id = fav.optString("id", "").trim();
                            if (!id.isEmpty() && !"0".equals(id) && (buckets.likedPlaylist == null || "201".equals(buckets.likedPlaylist.optString("id")))) {
                                buckets.likedPlaylist = new JSONObject()
                                    .put("id", id)
                                    .put("dirid", 201)
                                    .put("name", "我喜欢的音乐")
                                    .put("coverImgUrl", resolvePlaylistCover(id, ""))
                                    .put("trackCount", fav.optInt("num0", 0))
                                    .put("specialType", 5)
                                    .put("platform", "qq");
                            }
                        }
                    }
                    JSONObject mydiss = data.optJSONObject("mydiss");
                    JSONArray list = mydiss != null ? mydiss.optJSONArray("list") : null;
                    if (list != null) {
                        for (int i = 0; i < list.length(); i++) {
                            appendLibraryItem(buckets, list.optJSONObject(i), true);
                        }
                    }
                    if (buckets.likedPlaylist != null || buckets.created.length() > 0) break;
                }
            }

            if (buckets.likedPlaylist == null || buckets.created.length() == 0) {
                String createdUrl = "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?hostUin=0&hostuin="
                    + currentUin + "&sin=0&size=200&g_tk=" + gtk + "&loginUin=" + currentUin
                    + "&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
                for (String ck : cookieCandidates) {
                    JSONObject createdRes = httpGetJson(createdUrl, ck, "https://y.qq.com/portal/profile.html");
                    JSONObject cData = createdRes != null ? createdRes.optJSONObject("data") : null;
                    JSONArray disslist = cData != null ? cData.optJSONArray("disslist") : null;
                    if (disslist != null && disslist.length() > 0) {
                        for (int i = 0; i < disslist.length(); i++) {
                            appendLibraryItem(buckets, disslist.optJSONObject(i), true);
                        }
                        break;
                    }
                }
            }

            if (buckets.collected.length() == 0) {
                String favUrl = "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid="
                    + currentUin + "&reqtype=3&sin=0&ein=80&g_tk=" + gtk + "&loginUin=" + currentUin
                    + "&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
                for (String ck : cookieCandidates) {
                    JSONObject favRes = httpGetJson(favUrl, ck, "https://y.qq.com/portal/profile.html");
                    JSONObject fData = favRes != null ? favRes.optJSONObject("data") : null;
                    JSONArray cdlist = fData != null ? fData.optJSONArray("cdlist") : null;
                    if (cdlist != null && cdlist.length() > 0) {
                        for (int i = 0; i < cdlist.length(); i++) {
                            appendLibraryItem(buckets, cdlist.optJSONObject(i), false);
                        }
                        break;
                    }
                }
            }
        }

        // 3. Official PlayListDataServer.GetUserPlaylist fallback (order: 1=created, 2=collected, 3=liked)
        int lt = loginType(currentCookies);
        String lk = loginKey(currentCookies);
        long numericUin = 0L;
        try { if (!currentUin.isEmpty()) numericUin = Long.parseLong(currentUin); } catch (Exception ignored) {}
        int[] orders = {1, 2, 3};
        boolean[] missing = {buckets.created.length() == 0, buckets.collected.length() == 0, buckets.likedPlaylist == null};
        for (int idx = 0; idx < orders.length; idx++) {
            if (!missing[idx]) continue;
            int order = orders[idx];
            JSONObject comm = new JSONObject()
                .put("ct", 24)
                .put("cv", 0)
                .put("uin", numericUin)
                .put("qq", currentUin)
                .put("g_tk", gtk)
                .put("platform", "yqq")
                .put("tmeLoginType", lt)
                .put("format", "json");
            if (!lk.isEmpty()) comm.put("authst", lk);
            JSONObject payload = new JSONObject()
                .put("comm", comm)
                .put("req_1", new JSONObject()
                    .put("module", "music.musichallSong.PlayListDataServer")
                    .put("method", "GetUserPlaylist")
                    .put("param", new JSONObject()
                        .put("uin", numericUin)
                        .put("sin", 0)
                        .put("size", 200)
                        .put("order", order)));
            for (String ck : cookieCandidates) {
                JSONObject res = postMusicuRaw(payload, ck, API_UA);
                JSONArray list = extractPlaylistArray(res);
                if (list != null && list.length() > 0) {
                    for (int i = 0; i < list.length(); i++) {
                        appendLibraryItem(buckets, list.optJSONObject(i), order != 2);
                    }
                    break;
                }
            }
        }

        return new JSONObject()
            .put("profile", currentStatus)
            .put("likedPlaylist", buckets.likedPlaylist == null ? JSONObject.NULL : buckets.likedPlaylist)
            .put("createdPlaylists", buckets.created)
            .put("collectedPlaylists", buckets.collected);
    }

    /** 所有已保存 QQ 账号的「我喜欢的音乐」，逐个使用账号自己的凭证读取。 */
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
            String uin = rec.optString("uin", "");
            if (uin.isEmpty()) continue;
            JSONObject item = new JSONObject()
                .put("platform", "qq")
                .put("accountId", uin)
                .put("nickname", rec.optString("nickname", ""))
                .put("avatarUrl", rec.optString("avatarUrl", ""));
            try {
                JSONObject cookies = rec.optJSONObject("cookies");
                if (cookies == null || !hasCredential(cookies)) throw new IOException("账号登录已失效，请重新登录");
                String likedId = "";
                if (uin.matches("[0-9]+")) {
                    JSONObject baseData = postAppMusicu(
                        "music.musicasset.PlaylistBaseRead", "GetPlaylistByUin",
                        new JSONObject().put("uin", uin), uin, cookies);
                    JSONArray baseRows = baseData != null ? baseData.optJSONArray("v_playlist") : null;
                    if (baseRows != null) {
                        LibraryBuckets buckets = new LibraryBuckets(uin);
                        for (int j = 0; j < baseRows.length(); j++) {
                            appendLibraryItem(buckets, baseRows.optJSONObject(j), true);
                        }
                        if (buckets.likedPlaylist != null) likedId = buckets.likedPlaylist.optString("id", "");
                    }
                }
                if (likedId.isEmpty()) likedId = "201";
                JSONObject detail = fetchPlaylistDetail(likedId, uin, false);
                JSONObject playlist = detail.optJSONObject("playlist");
                JSONArray tracks = playlist != null ? playlist.optJSONArray("tracks") : null;
                item.put("playlistId", likedId);
                item.put("playlistName", "我喜欢的音乐");
                item.put("tracks", tracks == null ? new JSONArray() : tracks);
            } catch (Exception error) {
                String message = error.getMessage();
                item.put("error", message == null || message.isEmpty() ? "QQ 音乐收藏同步失败" : message);
            }
            out.put(item);
        }
        return out;
    }

    /** 可参与「展示其他已登录账号的歌单」的 QQ 账号清单（不含当前激活 uin）。 */
    synchronized JSONArray otherAccountScopes() throws Exception {
        JSONArray out = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject rec = savedAccounts.optJSONObject(i);
            if (rec == null) continue;
            String uin = rec.optString("uin", "");
            JSONObject cookies = rec.optJSONObject("cookies");
            if (uin.isEmpty() || uin.equals(activeUin) || cookies == null || !hasCredential(cookies)) continue;
            String nick = rec.optString("nickname", "");
            out.put(new JSONObject().put("platform", "qq").put("accountId", uin)
                .put("scope", "qq:" + uin)
                .put("nickname", nick.isEmpty() ? defaultNickname(uin) : nick));
        }
        return out;
    }

    /**
     * 其他 QQ 账号「创建的歌单」：用该记录自己的 cookies 走 musicu GetUserPlaylist(order=1)，
     * 全程只读，不切换也不读取全局激活账号。
     *
     * @param skipScopes 形如 qq:12345 的作用域，命中后连请求都不发。
     */
    synchronized JSONArray otherAccountPlaylists(java.util.Set<String> skipScopes) throws Exception {
        JSONArray out = new JSONArray();
        for (int i = 0; i < savedAccounts.length(); i++) {
            JSONObject rec = savedAccounts.optJSONObject(i);
            if (rec == null) continue;
            String uin = rec.optString("uin", "");
            JSONObject cookies = rec.optJSONObject("cookies");
            if (uin.isEmpty() || uin.equals(activeUin) || cookies == null || !hasCredential(cookies)) continue;
            if (skipScopes != null && skipScopes.contains("qq:" + uin)) continue;
            try {
                for (int j = 0; j < 1; j++) {
                    JSONObject created = createdPlaylistsFor(uin, cookies);
                    JSONArray list = created.optJSONArray("playlists");
                    if (list == null) continue;
                    for (int k = 0; k < list.length(); k++) {
                        JSONObject pl = list.optJSONObject(k);
                        if (pl == null) continue;
                        String pid = pl.optString("dissid", "");
                        if (pid.isEmpty()) continue;
                        out.put(new JSONObject()
                            .put("platform", "qq")
                            .put("accountId", uin)
                            .put("name", pl.optString("dissname", ""))
                            .put("trackCount", pl.optInt("songnum", 0))
                            .put("coverUrl", pl.optString("logo", ""))
                            .put("dirid", pl.optInt("dirid", 0))
                            .put("playlistId", pid));
                    }
                }
            } catch (Exception ignored) {}
        }
        return out;
    }

    /** 单个 QQ 账号的「创建的歌单」原始条目（dissid/dissname/logo/songnum）。 */
    private JSONObject createdPlaylistsFor(String uin, JSONObject cookies) throws Exception {
        long numericUin = 0L;
        try { numericUin = Long.parseLong(uin); } catch (Exception ignored) {}
        JSONObject comm = new JSONObject()
            .put("ct", 24)
            .put("cv", 0)
            .put("uin", numericUin)
            .put("qq", uin)
            .put("platform", "yqq")
            .put("tmeLoginType", loginType(cookies))
            .put("format", "json");
        String key = loginKey(cookies);
        if (!key.isEmpty()) comm.put("authst", key);
        JSONObject payload = new JSONObject()
            .put("comm", comm)
            .put("req_1", new JSONObject()
                .put("module", "music.musichallSong.PlayListDataServer")
                .put("method", "GetUserPlaylist")
                .put("param", new JSONObject()
                    .put("uin", numericUin)
                    .put("sin", 0)
                    .put("size", 100)
                    .put("order", 1)));
        String cookieHeader = playlistCookieHeader(cookies);
        if (cookieHeader.isEmpty()) cookieHeader = buildCookieHeader(cookies);
        // 主路径：web 端「我的歌单」接口。它吃 userid + 该账号自己的 Cookie，
        // 在账号非激活（甚至当前没有 QQ 登录态）时也能取，musicu 的 GetUserPlaylist
        // 对这种「拿自己的票据查自己」会回 500003/860100001，所以只作为兜底。
        List<String> headers = new ArrayList<>();
        if (!cookieHeader.isEmpty()) headers.add(cookieHeader);
        String built = buildCookieHeader(cookies);
        if (!built.isEmpty() && !built.equals(cookieHeader)) headers.add(built);
        int gtk = calcGtk(cookies);
        JSONArray playlists = new JSONArray();
        JSONArray list = null;
        for (String header : headers) {
            String homeUrl = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid="
                + uin + "&reqfrom=1&g_tk=" + gtk + "&loginUin=" + uin
                + "&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
            JSONObject home = httpGetJson(homeUrl, header, "https://y.qq.com/portal/profile.html");
            JSONObject data = home != null && home.optInt("code", -1) == 0 ? home.optJSONObject("data") : null;
            JSONObject mydiss = data != null ? data.optJSONObject("mydiss") : null;
            list = mydiss != null ? mydiss.optJSONArray("list") : null;
            if (list != null && list.length() > 0) break;
            String createdUrl = "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?hostUin=0&hostuin="
                + uin + "&sin=0&size=200&g_tk=" + gtk + "&loginUin=" + uin
                + "&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
            JSONObject createdRes = httpGetJson(createdUrl, header, "https://y.qq.com/portal/profile.html");
            JSONObject cData = createdRes != null ? createdRes.optJSONObject("data") : null;
            list = cData != null ? cData.optJSONArray("disslist") : null;
            if (list != null && list.length() > 0) break;
        }
        if (list == null || list.length() == 0) {
            for (String header : headers) {
                list = extractPlaylistArray(postMusicuRaw(payload, header, API_UA));
                if (list != null && list.length() > 0) break;
            }
        }
        if (list != null) {
            for (int i = 0; i < list.length(); i++) {
                JSONObject row = list.optJSONObject(i);
                if (row == null) continue;
                // fcg_user_created_diss 的字段是 tid / diss_name / diss_cover / song_cnt；
                // fcg_get_profile_homepage 的 mydiss.list 才是 dissid / dissname / logo / songnum。
                // 两套都要认，否则名字和封面会是空的，列表只剩「未命名歌单」。
                String dissid = row.optString("dissid",
                    row.optString("tid", row.optString("diss_id", row.optString("id", ""))));
                if (dissid.isEmpty() || dissid.equals("0")) continue;
                int dirid = row.optInt("dirid", row.optInt("dirId", 0));
                String name = row.optString("diss_name",
                    row.optString("dissname",
                    row.optString("dir_name",
                    row.optString("dirName", row.optString("name", row.optString("title", ""))))));
                name = QQMusicCatalog.unescapeHtml(name).trim();
                // QZone 背景音乐不是歌单，web 端也会给一条 dirid=205、tid=0 的空条目。
                if (dirid == 205 || name.contains("QZone") || name.contains("空间背景音乐") || name.contains("背景音乐")) continue;
                if (name.isEmpty()) continue;
                int songnum = row.optInt("song_cnt",
                    row.optInt("songnum", row.optInt("songNum", row.optInt("num0", row.optInt("total_song_num", 0)))));
                if (songnum <= 0) {
                    // web 版把曲目数写在 subtitle 里，形如「332首    1.5万次播放」。
                    java.util.regex.Matcher m = java.util.regex.Pattern.compile("(\\d+)\\s*首").matcher(row.optString("subtitle", ""));
                    if (m.find()) try { songnum = Integer.parseInt(m.group(1)); } catch (Exception ignored) {}
                }
                String cover = row.optString("diss_cover",
                    row.optString("logo", row.optString("picurl",
                    row.optString("cover", row.optString("dir_pic_url", "")))));
                playlists.put(new JSONObject()
                    .put("dissid", dissid)
                    .put("dissname", name)
                    .put("logo", cover)
                    .put("dirid", dirid)
                    .put("songnum", songnum));
            }
        }
        return new JSONObject().put("playlists", playlists);
    }

    JSONObject fetchPlaylistDetail(String dissid) throws Exception {
        return fetchPlaylistDetail(dissid, "");
    }

    /** accountUin 非空时用那个账号自己的 cookies 只读拉取，不切会话、不改激活账号。 */
    JSONObject fetchPlaylistDetail(String dissid, String accountUin) throws Exception {
        return fetchPlaylistDetail(dissid, accountUin, false);
    }

    JSONObject fetchPlaylistDetail(String dissid, String accountUin, boolean publicRead) throws Exception {
        String currentUin;
        JSONObject activeCookies;
        String cookieHeader;
        synchronized (this) {
            String target = accountUin == null ? "" : accountUin.trim();
            JSONObject rec;
            if (!target.isEmpty()) {
                rec = findRecord(target);
                if (rec == null || !hasCredential(rec.optJSONObject("cookies"))) {
                    if (!publicRead) throw new IOException("QQ 音乐账号已失效，请重新登录");
                    rec = null;
                }
                currentUin = rec != null ? target : "";
            } else {
                if (!publicRead && !isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
                currentUin = activeUin;
                rec = findRecord(activeUin);
            }
            activeCookies = rec != null ? rec.optJSONObject("cookies") : null;
            cookieHeader = activeCookies != null ? playlistCookieHeader(activeCookies) : "";
            if (cookieHeader.isEmpty()) cookieHeader = activeCookies != null ? buildCookieHeader(activeCookies)
                : (publicRead ? "uin=0; qqmusic_fromtag=66" : cookieHeader());
        }
        String url = "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid="
            + dissid + "&loginUin=" + (currentUin.isEmpty() ? "0" : currentUin)
            + "&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0&_="
            + System.currentTimeMillis();
        JSONObject res = httpGetJson(url, cookieHeader, "https://y.qq.com/n/yqq/playlist");
        JSONArray cdlist = res != null ? res.optJSONArray("cdlist") : null;
        JSONObject cd = cdlist != null && cdlist.length() > 0 ? cdlist.optJSONObject(0) : null;
        if (cd == null) {
            return fetchPlaylistDetailViaMusicu(dissid, currentUin, activeCookies, cookieHeader);
        }

        JSONArray songs = cd.optJSONArray("songlist");
        JSONArray tracks = new JSONArray();
        if (songs != null) {
            for (int i = 0; i < songs.length(); i++) {
                JSONObject s = songs.optJSONObject(i);
                if (s == null) continue;
                tracks.put(QQMusicCatalog.normalizeQQSong(s, i));
            }
        }
        if (tracks.length() == 0) {
            try {
                JSONObject fallback = fetchPlaylistDetailViaMusicu(dissid, currentUin, activeCookies, cookieHeader);
                if (fallback != null && fallback.getJSONObject("playlist").getJSONArray("tracks").length() > 0) {
                    return fallback;
                }
            } catch (Exception ignored) {}
        }
        long playCount = cd.optLong("visitnum", cd.optLong("listennum", cd.optLong("listen_num", 0L)));
        int dirid = cd.optInt("dirid", 0);
        String creatorUin = cd.optString("uin", "").trim();
        boolean isOwn = !currentUin.isEmpty() && currentUin.equals(creatorUin);
        JSONObject playlist = new JSONObject()
            .put("id", dissid)
            .put("dirid", dirid)
            .put("specialType", dirid == 201 ? 5 : 0)
            .put("isOwn", isOwn)
            .put("name", cd.optString("dissname", "QQ 音乐歌单"))
            .put("coverImgUrl", resolvePlaylistCover(dissid, dirid == 201 ? "" : cd.optString("logo", "")))
            .put("description", QQMusicCatalog.unescapeHtml(cd.optString("desc", "")))
            .put("trackCount", cd.optInt("total_song_num", tracks.length()))
            .put("playCount", playCount)
            .put("creator", new JSONObject()
                .put("userId", creatorUin)
                .put("nickname", cd.optString("nickname", cd.optString("nick", "QQ 音乐")))
                .put("avatarUrl", QQMusicCatalog.httpsUrl(cd.optString("headurl", ""))))
            .put("tracks", tracks)
            .put("platform", "qq");
        return new JSONObject().put("playlist", playlist);
    }

    private JSONObject fetchPlaylistDetailViaMusicu(String dissid, String currentUin, JSONObject activeCookies,
                                                     String cookieHeader) throws Exception {
        long tid;
        try { tid = Long.parseLong(dissid.trim()); } catch (Exception e) { throw new IOException("QQ 音乐歌单加载失败"); }
        JSONObject param = new JSONObject()
            .put("disstid", tid)
            .put("userinfo", 1)
            .put("tag", 1)
            .put("song_begin", 0)
            .put("song_num", 500);
        JSONObject data = postAppMusicu("music.srfDissInfo.aiDissInfo", "uniform_get_Dissinfo", param, currentUin, activeCookies);
        if (data == null) {
            JSONObject payload = new JSONObject()
                .put("comm", new JSONObject().put("ct", 24).put("cv", 0))
                .put("req_0", new JSONObject()
                    .put("module", "music.srfDissInfo.aiDissInfo")
                    .put("method", "uniform_get_Dissinfo")
                    .put("param", param));
            JSONObject res = postMusicu(payload, cookieHeader);
            JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
            data = req0 != null ? req0.optJSONObject("data") : null;
        }
        if (data == null) throw new IOException("QQ 音乐歌单加载失败");
        JSONObject dirinfo = data.optJSONObject("dirinfo");
        JSONArray songs = data.optJSONArray("songlist");
        if (dirinfo == null && (songs == null || songs.length() == 0)) {
            throw new IOException("QQ 音乐歌单加载失败");
        }
        JSONArray tracks = new JSONArray();
        if (songs != null) {
            for (int i = 0; i < songs.length(); i++) {
                JSONObject s = songs.optJSONObject(i);
                if (s != null) tracks.put(QQMusicCatalog.normalizeQQSong(s, i));
            }
        }
        JSONObject creator = dirinfo != null ? dirinfo.optJSONObject("creator") : null;
        long playCount = dirinfo != null ? dirinfo.optLong("listennum", 0L) : 0L;
        int dirid = dirinfo != null ? dirinfo.optInt("dirid", 0) : 0;
        JSONObject playlist = new JSONObject()
            .put("id", dissid)
            .put("dirid", dirid)
            .put("specialType", dirid == 201 ? 5 : 0)
            .put("name", dirinfo != null ? QQMusicCatalog.unescapeHtml(dirinfo.optString("title", "QQ 音乐歌单")) : "QQ 音乐歌单")
            .put("coverImgUrl", dirinfo != null ? resolvePlaylistCover(dissid, dirid == 201 ? "" : dirinfo.optString("picurl", "")) : "")
            .put("description", dirinfo != null ? QQMusicCatalog.unescapeHtml(dirinfo.optString("desc", "")) : "")
            .put("trackCount", dirinfo != null ? dirinfo.optInt("songnum", tracks.length()) : tracks.length())
            .put("playCount", playCount)
            .put("creator", new JSONObject()
                .put("nickname", creator != null ? creator.optString("nick", "QQ 音乐") : "QQ 音乐")
                .put("avatarUrl", creator != null ? QQMusicCatalog.httpsUrl(creator.optString("headurl", "")) : ""))
            .put("tracks", tracks)
            .put("platform", "qq");
        return new JSONObject().put("playlist", playlist);
    }

    private synchronized String guid() {
        String g = prefs.getString("guid", "");
        if (g.isEmpty()) {
            long num = 1_000_000_000L + (Math.abs(new java.security.SecureRandom().nextLong()) % 8_999_999_999L);
            g = String.valueOf(num);
            prefs.edit().putString("guid", g).apply();
        }
        return g;
    }

    static final class ResolvedAudio {
        final String url;
        final String type;
        final String level;
        ResolvedAudio(String url, String type, String level) {
            this.url = url;
            this.type = type;
            this.level = level;
        }
    }

    ResolvedAudio resolveAudio(String songmid, String mediaMid, String preferredQuality) throws Exception {
        return resolveCurrent(songmid, mediaMid, preferredQuality, null);
    }

    ResolvedAudio resolveDownload(JSONObject track, String quality) throws Exception {
        return resolveCurrent(track.optString("mid"), track.optString("mediaMid"), quality, track);
    }

    private String refreshedMediaMid(JSONObject track, String songMid) {
        String query = (track.optString("name") + " " + track.optString("artist")).trim();
        if (query.isEmpty()) return null;
        try {
            JSONArray rows = search(query, 1, 15).getJSONObject("result").getJSONArray("songs");
            for (int i = 0; i < rows.length(); i++) {
                JSONObject row = rows.optJSONObject(i);
                if (row != null && songMid.equals(row.optString("mid"))) return row.optString("mediaMid", songMid);
            }
        } catch (Exception unavailable) {
            // An optional metadata refresh must not prevent ordinary fallback.
        }
        return null;
    }

    private ResolvedAudio resolveCurrent(String songmid, String mediaMid, String preferredQuality, JSONObject download) throws Exception {
        final String uin;
        final String cookie;
        final JSONObject cookiesObj;
        synchronized (this) {
            uin = isLoggedIn() && !activeUin.isEmpty() ? activeUin : "0";
            JSONObject rec = findRecord(activeUin);
            if (rec == null && savedAccounts.length() > 0) rec = savedAccounts.optJSONObject(0);
            cookiesObj = rec != null ? rec.optJSONObject("cookies") : null;
            cookie = effectiveCookieHeader();
        }
        return resolveAudioAs(songmid, mediaMid, preferredQuality, uin, cookie, cookiesObj, download);
    }

    /**
     * 以指定账号身份取地址。跨平台回退时活跃平台可能不是 QQ，不能依赖全局登录态，
     * 否则会以「未登录」身份请求 vkey，任何档位都拿不到。
     */
    ResolvedAudio resolveAudio(String songmid, String mediaMid, String preferredQuality,
                               PlaybackSources.Account account) throws Exception {
        String header = account == null ? "" : buildCookieHeader(account.credentials());
        String uin = account == null ? "" : account.credentials().optString("uin", account.id());
        if (Compat.isBlank(header) || Compat.isBlank(uin)) return resolveAudio(songmid, mediaMid, preferredQuality);
        return resolveAudioAs(songmid, mediaMid, preferredQuality, uin, header, account.credentials(), null);
    }

    private ResolvedAudio resolveAudioAs(String songmid, String mediaMid, String preferredQuality,
                                         String currentUin, String cookieHeader, JSONObject cookiesObj, JSONObject download) throws Exception {
        if (songmid == null || songmid.trim().isEmpty()) {
            throw new IOException("缺少 QQ 音乐歌曲标识");
        }
        String smid = songmid.trim();
        String mmid = (mediaMid == null || mediaMid.trim().isEmpty()) ? smid : mediaMid.trim();
        String guid = guid();

        String[][] tiers;
        if ("standard".equals(preferredQuality)) {
            tiers = new String[][]{
                {"M500", "mp3", "standard"},
                {"C400", "m4a", "standard"}
            };
        } else if ("exhigh".equals(preferredQuality) || "higher".equals(preferredQuality)) {
            tiers = new String[][]{
                {"M800", "mp3", "exhigh"},
                {"M500", "mp3", "standard"},
                {"C400", "m4a", "standard"}
            };
        } else if ("lossless".equals(preferredQuality)) {
            tiers = new String[][]{
                {"F000", "flac", "lossless"},
                {"M800", "mp3", "exhigh"},
                {"M500", "mp3", "standard"},
                {"C400", "m4a", "standard"}
            };
        } else if ("hires".equals(preferredQuality)) {
            tiers = new String[][]{
                {"RS01", "flac", "hires"},
                {"F000", "flac", "lossless"},
                {"M800", "mp3", "exhigh"},
                {"M500", "mp3", "standard"},
                {"C400", "m4a", "standard"}
            };
        } else if ("sky".equals(preferredQuality) || "jyeffect".equals(preferredQuality)) {
            tiers = new String[][]{
                {"Q000", "flac", "jyeffect".equals(preferredQuality) ? "jyeffect" : "sky"},
                {"RS01", "flac", "hires"},
                {"F000", "flac", "lossless"},
                {"M800", "mp3", "exhigh"},
                {"M500", "mp3", "standard"},
                {"C400", "m4a", "standard"}
            };
        } else if ("jymaster".equals(preferredQuality)) {
            tiers = new String[][]{
                {"AI00", "flac", "jymaster"},
                {"Q000", "flac", "sky"},
                {"RS01", "flac", "hires"},
                {"F000", "flac", "lossless"},
                {"M800", "mp3", "exhigh"},
                {"M500", "mp3", "standard"},
                {"C400", "m4a", "standard"}
            };
        } else {
            tiers = new String[][]{
                {"F000", "flac", "lossless"},
                {"M800", "mp3", "exhigh"},
                {"M500", "mp3", "standard"},
                {"C400", "m4a", "standard"}
            };
        }

        boolean refreshed = false;
        for (String[] tier : tiers) {
            boolean premium = "AI00".equals(tier[0]) || "Q000".equals(tier[0]) || "RS01".equals(tier[0]);
            boolean losslessDownload = download != null && "flac".equals(tier[1]);
            while (true) {
                String filename = tier[0] + mmid + "." + tier[1];
                String url = requestVkeyURL(smid, filename, currentUin, guid, cookieHeader, cookiesObj);
                if (url != null && !url.isEmpty() && (!losslessDownload || !isLossyDownload(url))
                        && (!premium || isReachableAudioUrl(url))) {
                    lastResolvedType = tier[1];
                    lastResolvedLevel = tier[2];
                    return new ResolvedAudio(url, tier[1], tier[2]);
                }
                if (!losslessDownload || refreshed) break;
                refreshed = true;
                String fresh = refreshedMediaMid(download, smid);
                if (fresh != null && !fresh.isEmpty()) mmid = fresh;
            }
        }
        // Fallback: try without explicit filename (let QQ return default m4a/mp3 purl)
        String fallback = requestVkeyURL(smid, null, currentUin, guid, cookieHeader, cookiesObj);
        if (fallback != null && !fallback.isEmpty()) {
            String type = fallback.contains(".flac") ? "flac" : fallback.contains(".mp3") ? "mp3" : "m4a";
            lastResolvedType = type;
            lastResolvedLevel = "standard";
            return new ResolvedAudio(fallback, type, "standard");
        }
        throw new IOException("QQ 音乐暂无可用音源（可能需要 VIP 或无版权）");
    }

    private static boolean isLossyDownload(String url) {
        if (url == null) return false;
        try {
            return new URL(url).getPath().matches("(?i).*\\.(mp3|m4a|aac)");
        } catch (java.net.MalformedURLException invalid) { return true; }
    }

    private static boolean isReachableAudioUrl(String url) {
        for (String method : new String[]{"HEAD", "GET"}) {
            HttpURLConnection con = null;
            try {
                con = (HttpURLConnection) new URL(url).openConnection();
                con.setRequestMethod(method);
                if ("GET".equals(method)) con.setRequestProperty("Range", "bytes=0-0");
                con.setConnectTimeout(6000);
                con.setReadTimeout(6000);
                con.setRequestProperty("Referer", "https://y.qq.com/");
                int code = con.getResponseCode();
                if (code == 200 || code == 206) return true;
                if (code == 404 || code == 410) return false;
            } catch (IOException ignored) {
                // 部分 CDN 只允许 GET。
            } finally {
                if (con != null) con.disconnect();
            }
        }
        return false;
    }

    private static String requestVkeyURL(String songmid, String filename, String uin, String guid, String cookieHeader, JSONObject cookiesObj) {
        HttpURLConnection con = null;
        try {
            JSONObject param = new JSONObject()
                .put("guid", guid)
                .put("songmid", new JSONArray().put(songmid))
                .put("songtype", new JSONArray().put(0))
                .put("uin", uin)
                .put("loginflag", 1)
                .put("platform", "20");
            if (filename != null && !filename.isEmpty()) {
                param.put("filename", new JSONArray().put(filename));
            }
            JSONObject comm = new JSONObject()
                .put("uin", uin)
                .put("format", "json")
                .put("ct", 20)
                .put("cv", 0);
            String requestCookie = cookieHeader;
            if (cookiesObj != null) {
                String key = loginKey(cookiesObj);
                int lt = loginType(cookiesObj);
                if (!key.isEmpty()) comm.put("authst", key);
                if (uin != null && !uin.isEmpty() && !"0".equals(uin)) {
                    comm.put("qq", uin);
                    comm.put("tmeLoginType", lt);
                }
                if (lt == 1) {
                    String appCk = appCookieHeader(uin, cookiesObj);
                    if (!appCk.isEmpty()) requestCookie = appCk;
                }
            }
            JSONObject payload = new JSONObject()
                .put("comm", comm)
                .put("req", new JSONObject()
                    .put("module", "CDN.SrfCdnDispatchServer")
                    .put("method", "GetCdnDispatch")
                    .put("param", new JSONObject()
                        .put("guid", guid)
                        .put("calltype", 0)
                        .put("userip", "")))
                .put("req_0", new JSONObject()
                    .put("module", "vkey.GetVkeyServer")
                    .put("method", "CgiGetVkey")
                    .put("param", param));

            con = (HttpURLConnection) new URL("https://u.y.qq.com/cgi-bin/musicu.fcg").openConnection();
            con.setRequestMethod("POST");
            con.setDoOutput(true);
            con.setConnectTimeout(10000);
            con.setReadTimeout(12000);
            con.setRequestProperty("Content-Type", "application/json");
            con.setRequestProperty("Referer", "https://y.qq.com");
            con.setRequestProperty("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0");
            con.setRequestProperty("Cookie", requestCookie);
            try (OutputStream out = con.getOutputStream()) {
                out.write(payload.toString().getBytes(StandardCharsets.UTF_8));
            }
            if (con.getResponseCode() != 200) return null;
            JSONObject res = new JSONObject(readStream(con.getInputStream()));
            JSONObject req0 = res.optJSONObject("req_0");
            JSONObject data = req0 != null ? req0.optJSONObject("data") : null;
            if (data == null) return null;
            JSONArray infos = data.optJSONArray("midurlinfo");
            if (infos == null || infos.length() == 0) return null;
            String purl = infos.getJSONObject(0).optString("purl", "").trim();
            if (purl.isEmpty()) return null;
            if (purl.startsWith("http://") || purl.startsWith("https://")) {
                return QQMusicCatalog.httpsUrl(purl);
            }
            String host = pickCdnHost(data.optJSONArray("sip"));
            if (host.isEmpty()) {
                JSONObject req = res.optJSONObject("req");
                JSONObject rData = req != null ? req.optJSONObject("data") : null;
                host = pickCdnHost(rData != null ? rData.optJSONArray("sip") : null);
            }
            if (host.isEmpty()) host = "https://isure.stream.qqmusic.qq.com/";
            if (!host.endsWith("/")) host += "/";
            while (purl.startsWith("/")) purl = purl.substring(1);
            return host + purl;
        } catch (Exception ignored) {
            return null;
        } finally {
            if (con != null) con.disconnect();
        }
    }

    private static String pickCdnHost(JSONArray sip) {
        if (sip == null) return "";
        for (int i = 0; i < sip.length(); i++) {
            String h = QQMusicCatalog.httpsUrl(sip.optString(i, ""));
            if (h.startsWith("https://")) return h;
        }
        return "";
    }

    JSONObject fetchLyrics(String songmid) throws Exception {
        if (songmid == null || songmid.trim().isEmpty()) {
            throw new IOException("缺少 QQ 音乐歌曲标识");
        }
        String cookieHeader = effectiveCookieHeader();
        JSONObject modern = fetchPlayLyricInfo(songmid.trim(), cookieHeader);
        if (modern != null) return modern;
        String url = "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid="
            + java.net.URLEncoder.encode(songmid.trim(), "UTF-8")
            + "&format=json&nobase64=1&g_tk=5381";
        JSONObject res = httpGetJson(url, cookieHeader, "https://y.qq.com/");
        if (res == null) throw new IOException("QQ 音乐歌词获取失败");
        String lyric = QQMusicCatalog.unescapeHtml(res.optString("lyric", ""));
        String trans = QQMusicCatalog.unescapeHtml(res.optString("trans", ""));
        return new JSONObject()
            .put("lrc", new JSONObject().put("lyric", lyric))
            .put("tlyric", new JSONObject().put("lyric", trans));
    }

    /**
     * 优先通过 musicu.fcg 的 GetPlayLyricInfo 拉取 QQ 歌词（含完整翻译 trans 与罗马音 roma），
     * 无需登录即可拿到译文，供登录态与兜底/手动切换歌词来源共用。
     */
    static JSONObject fetchPlayLyricInfo(String songmid, String cookieHeader) {
        if (songmid == null || songmid.trim().isEmpty()) return null;
        try {
            JSONObject payload = new JSONObject()
                .put("comm", new JSONObject().put("ct", 19).put("cv", 1859).put("uin", 0))
                .put("req", new JSONObject()
                    .put("module", "music.musichallSong.PlayLyricInfo")
                    .put("method", "GetPlayLyricInfo")
                    .put("param", new JSONObject()
                        .put("songMID", songmid.trim()).put("songID", 0)
                        .put("lyric", 1).put("trans", 1).put("roma", 1)
                        .put("qrc", 0).put("crypt", 0)
                        .put("lrc_t", 0).put("qrc_t", 0).put("trans_t", 0).put("roma_t", 0)));
            JSONObject root = postMusicuRaw(payload, cookieHeader, API_UA);
            if (root == null) return null;
            JSONObject reqObj = root.optJSONObject("req");
            JSONObject d = reqObj != null ? reqObj.optJSONObject("data") : null;
            if (d == null) return null;
            String lyric = decodeQQLyricField(d.optString("lyric", ""));
            if (lyric.trim().isEmpty()) return null;
            String trans = decodeQQLyricField(d.optString("trans", ""));
            String roma = decodeQQLyricField(d.optString("roma", ""));
            JSONObject out = new JSONObject();
            out.put("lrc", new JSONObject().put("lyric", lyric));
            if (!trans.trim().isEmpty()) out.put("tlyric", new JSONObject().put("lyric", trans));
            if (!roma.trim().isEmpty()) out.put("romalrc", new JSONObject().put("lyric", roma));
            out.put("nolyric", false);
            return out;
        } catch (Exception ignored) {
            return null;
        }
    }

    private static String decodeQQLyricField(String raw) {
        if (raw == null || raw.isEmpty()) return "";
        if (!raw.contains("[")) {
            try {
                byte[] decoded = android.util.Base64.decode(raw, android.util.Base64.DEFAULT);
                String text = new String(decoded, StandardCharsets.UTF_8);
                if (!text.isEmpty()) return QQMusicCatalog.unescapeHtml(text);
            } catch (Exception ignored) {}
        }
        return QQMusicCatalog.unescapeHtml(raw);
    }

    private JSONObject postMusicu(JSONObject payload) {
        return postMusicu(payload,null);
    }

    private JSONObject postMusicu(JSONObject payload, String savedCookie) {
        HttpURLConnection con = null;
        try {
            JSONObject request = payload.optJSONObject("req");
            boolean search = request != null && "DoSearchForQQMusicDesktop".equals(request.optString("method"));
            String url = "https://u.y.qq.com/cgi-bin/musicu.fcg";
            if (search) url += "?data=" + URLEncoder.encode(payload.toString(), "UTF-8").replace("+", "%20");
            con = (HttpURLConnection) new URL(url).openConnection();
            con.setRequestMethod(search ? "GET" : "POST");
            con.setDoOutput(!search);
            con.setConnectTimeout(10000);
            con.setReadTimeout(12000);
            if (!search) con.setRequestProperty("Content-Type", "application/json");
            con.setRequestProperty("Referer", "https://y.qq.com/");
            con.setRequestProperty("User-Agent", API_UA);
            String cookieHeader = savedCookie != null ? savedCookie : effectiveCookieHeader();
            con.setRequestProperty("Cookie", cookieHeader);
            if (!search) try (OutputStream out = con.getOutputStream()) {
                out.write(payload.toString().getBytes(StandardCharsets.UTF_8));
            }
            if (con.getResponseCode() == 200) {
                return new JSONObject(readStream(con.getInputStream()));
            }
        } catch (Exception ignored) {
        } finally {
            if (con != null) con.disconnect();
        }
        return null;
    }

    private JSONArray fetchDissByTag(int categoryId, int sortId, int sin, int ein) throws JSONException {
        String cookieHeader = effectiveCookieHeader();
        String url = "https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_by_tag.fcg?picmid=1&rnd="
            + Math.random() + "&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            + "&categoryId=" + categoryId + "&sortId=" + sortId + "&sin=" + sin + "&ein=" + ein;
        JSONObject res = httpGetJson(url, cookieHeader, "https://y.qq.com/");
        JSONObject data = res != null ? res.optJSONObject("data") : null;
        JSONArray list = data != null ? data.optJSONArray("list") : null;
        JSONArray out = new JSONArray();
        if (list != null) {
            for (int i = 0; i < list.length(); i++) {
                JSONObject item = list.optJSONObject(i);
                if (item == null) continue;
                String id = item.optString("dissid", "").trim();
                if (id.isEmpty()) continue;
                out.put(new JSONObject()
                    .put("id", id)
                    .put("name", QQMusicCatalog.unescapeHtml(item.optString("dissname", "QQ 音乐歌单")))
                    .put("coverImgUrl", QQMusicCatalog.httpsUrl(item.optString("imgurl", "")))
                    .put("playCount", item.optLong("listennum", 0))
                    .put("platform", "qq"));
            }
        }
        return out;
    }

    private JSONArray fetchTopLists() throws JSONException {
        String cookieHeader = effectiveCookieHeader();
        JSONObject res = httpGetJson("https://c.y.qq.com/v8/fcg-bin/fcg_myqq_toplist.fcg?format=json", cookieHeader, "https://y.qq.com/");
        JSONObject data = res != null ? res.optJSONObject("data") : null;
        JSONArray list = data != null ? data.optJSONArray("topList") : null;
        JSONArray out = new JSONArray();
        if (list != null) {
            for (int i = 0; i < list.length(); i++) {
                JSONObject item = list.optJSONObject(i);
                if (item == null) continue;
                int id = item.optInt("id", 0);
                if (id <= 0) continue;
                out.put(new JSONObject()
                    .put("id", id)
                    .put("name", item.optString("topTitle", "QQ 音乐榜单"))
                    .put("coverImgUrl", QQMusicCatalog.httpsUrl(item.optString("picUrl", "")))
                    .put("playCount", item.optLong("listenCount", 0))
                    .put("isToplist", true)
                    .put("platform", "qq"));
            }
        }
        return out;
    }

    JSONObject fetchHome() throws Exception {
        JSONArray playlists = fetchDissByTag(10000000, 5, 0, 15);
        JSONArray charts = fetchTopLists();
        JSONArray newSongs = new JSONArray();
        JSONArray newAlbums = new JSONArray();
        JSONArray topArtists = new JSONArray();

        JSONObject payload = new JSONObject()
            .put("comm", new JSONObject().put("ct", 24))
            .put("new_song", new JSONObject()
                .put("module", "newsong.NewSongServer")
                .put("method", "get_new_song_info")
                .put("param", new JSONObject().put("type", 5)))
            .put("new_album", new JSONObject()
                .put("module", "newalbum.NewAlbumServer")
                .put("method", "get_new_album_info")
                .put("param", new JSONObject().put("area", 1).put("sin", 0).put("num", 16)))
            .put("singers", new JSONObject()
                .put("module", "music.musichallSinger.SingerList")
                .put("method", "GetSingerListIndex")
                .put("param", new JSONObject().put("area", -100).put("sex", -100).put("genre", -100).put("index", -100).put("sin", 0).put("cur_page", 1)));
        JSONObject mu = postMusicu(payload);
        if (mu != null) {
            JSONObject ns = mu.optJSONObject("new_song");
            JSONArray nsList = ns != null && ns.optJSONObject("data") != null ? ns.optJSONObject("data").optJSONArray("songlist") : null;
            if (nsList != null) {
                for (int i = 0; i < Math.min(24, nsList.length()); i++) {
                    JSONObject s = nsList.optJSONObject(i);
                    if (s != null) newSongs.put(QQMusicCatalog.normalizeQQSong(s, i));
                }
            }
            JSONObject na = mu.optJSONObject("new_album");
            JSONArray naList = na != null && na.optJSONObject("data") != null ? na.optJSONObject("data").optJSONArray("albums") : null;
            if (naList != null) {
                for (int i = 0; i < naList.length(); i++) {
                    JSONObject a = naList.optJSONObject(i);
                    if (a == null) continue;
                    String mid = a.optString("mid", "").trim();
                    if (mid.isEmpty()) continue;
                    JSONArray singers = a.optJSONArray("singers");
                    String artistName = singers != null && singers.length() > 0 ? singers.optJSONObject(0).optString("name", "") : "";
                    newAlbums.put(new JSONObject()
                        .put("id", mid)
                        .put("mid", mid)
                        .put("name", a.optString("name", "未知专辑"))
                        .put("picUrl", "https://y.gtimg.cn/music/photo_new/T002R800x800M000" + mid + ".jpg")
                        .put("artist", new JSONObject().put("name", artistName))
                        .put("platform", "qq"));
                }
            }
            JSONObject sg = mu.optJSONObject("singers");
            JSONArray sgList = sg != null && sg.optJSONObject("data") != null ? sg.optJSONObject("data").optJSONArray("singerlist") : null;
            if (sgList != null) {
                for (int i = 0; i < Math.min(12, sgList.length()); i++) {
                    JSONObject item = sgList.optJSONObject(i);
                    if (item == null) continue;
                    String smid = item.optString("singer_mid", "").trim();
                    if (smid.isEmpty()) continue;
                    topArtists.put(new JSONObject()
                        .put("id", smid)
                        .put("mid", smid)
                        .put("name", item.optString("singer_name", "未知歌手"))
                        .put("picUrl", QQMusicCatalog.httpsUrl(item.optString("singer_pic", "https://y.gtimg.cn/music/photo_new/T001R800x800M000" + smid + ".jpg")))
                        .put("platform", "qq"));
                }
            }
        }
        return new JSONObject()
            .put("playlists", playlists)
            .put("charts", charts)
            .put("newSongs", newSongs)
            .put("newAlbums", newAlbums)
            .put("topArtists", topArtists);
    }

    JSONObject fetchExplore(String category, int offset) throws Exception {
        if ("排行榜".equals(category)) {
            return new JSONObject().put("playlists", fetchTopLists()).put("more", false);
        }
        int catId = QQMusicCatalog.categoryIdFor(category);
        int sortId = "精品歌单".equals(category) ? 2 : 5;
        int pageSize = 30;
        JSONArray list = fetchDissByTag(catId, sortId, offset, offset + pageSize - 1);
        return new JSONObject().put("playlists", list).put("more", list.length() >= pageSize);
    }

    JSONObject fetchToplistDetail(int topId) throws Exception {
        String cookieHeader = effectiveCookieHeader();
        String url = "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg?format=json&page=detail&type=top&topid="
            + topId + "&song_begin=0&song_num=100";
        JSONObject res = httpGetJson(url, cookieHeader, "https://y.qq.com/");
        if (res == null) throw new IOException("QQ 音乐榜单加载失败");
        JSONObject info = res.optJSONObject("topinfo");
        JSONArray songlist = res.optJSONArray("songlist");
        JSONArray tracks = new JSONArray();
        if (songlist != null) {
            for (int i = 0; i < songlist.length(); i++) {
                JSONObject item = songlist.optJSONObject(i);
                JSONObject d = item != null ? item.optJSONObject("data") : null;
                if (d != null) tracks.put(QQMusicCatalog.normalizeQQSong(d, i));
            }
        }
        JSONObject playlist = new JSONObject()
            .put("id", String.valueOf(topId))
            .put("name", info != null ? info.optString("ListName", "QQ 音乐榜单") : "QQ 音乐榜单")
            .put("coverImgUrl", info != null ? QQMusicCatalog.httpsUrl(info.optString("pic_v12", info.optString("pic_album", ""))) : "")
            .put("description", info != null ? QQMusicCatalog.unescapeHtml(info.optString("info", "")) : "")
            .put("trackCount", tracks.length())
            .put("playCount", info != null ? info.optLong("listennum", 0L) : 0L)
            .put("creator", new JSONObject().put("nickname", "QQ 音乐巅峰榜"))
            .put("tracks", tracks)
            .put("isToplist", true)
            .put("platform", "qq");
        return new JSONObject().put("playlist", playlist);
    }

    JSONObject fetchListeningRank(boolean week) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        JSONObject payload = new JSONObject()
            .put("comm", buildAndroidComm())
            .put("req_0", new JSONObject()
                .put("module", "music.musicasset.PlayRecentlyRead")
                .put("method", "GetPlayRecentlyInfo")
                .put("param", new JSONObject()
                    .put("requestCnt", 500)
                    .put("type", 2)
                    .put("updateTime", 0)
                    .put("lastTime", 0)));
        JSONObject res = postMusicu(payload);
        JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
        JSONObject data = req0 != null ? req0.optJSONObject("data") : null;
        JSONArray list = data != null ? data.optJSONArray("songList") : null;
        if (list == null && data != null) list = data.optJSONArray("songlist");
        if (list == null && data != null) list = data.optJSONArray("list");
        long weekCutoff = System.currentTimeMillis() - 7L * 24L * 60L * 60L * 1000L;
        JSONArray out = new JSONArray();
        if (list != null) {
            for (int i = 0; i < list.length(); i++) {
                JSONObject item = list.optJSONObject(i);
                if (item == null) continue;
                JSONObject rawTrack = item.optJSONObject("track");
                if (rawTrack == null) rawTrack = item.optJSONObject("songInfo");
                if (rawTrack == null) rawTrack = item.optJSONObject("song");
                if (rawTrack == null) rawTrack = item;
                JSONObject song = QQMusicCatalog.normalizeQQSong(rawTrack, i);
                if (song == null || song.optString("mid", "").isEmpty()) continue;
                long rawLast = item.optLong("lastTime", item.optLong("playTime", 0L));
                long lastMs = rawLast > 10_000_000_000L ? rawLast : rawLast * 1000L;
                int cnt = Math.max(1, item.optInt("listenCnt", item.optInt("playCnt", item.optInt("count", 1))));
                if (week && lastMs > 0 && lastMs < weekCutoff) continue;
                out.put(new JSONObject()
                    .put("song", song)
                    .put("playCount", cnt)
                    .put("lastTime", lastMs));
            }
        }
        return new JSONObject().put("data", out);
    }

    JSONObject fetchRecentPlays() throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        JSONObject payload = new JSONObject()
            .put("comm", buildAndroidComm())
            .put("req_0", new JSONObject()
                .put("module", "music.musicasset.PlayRecentlyRead")
                .put("method", "GetPlayRecentlyInfo")
                .put("param", new JSONObject()
                    .put("requestCnt", 200)
                    .put("type", 2)
                    .put("updateTime", 0)
                    .put("lastTime", 0)));
        JSONObject res = postMusicu(payload);
        JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
        JSONObject data = req0 != null ? req0.optJSONObject("data") : null;
        JSONArray list = data != null ? data.optJSONArray("songList") : null;
        if (list == null && data != null) list = data.optJSONArray("songlist");
        if (list == null && data != null) list = data.optJSONArray("list");
        List<JSONObject> items = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        if (list != null) {
            for (int i = 0; i < list.length(); i++) {
                JSONObject item = list.optJSONObject(i);
                if (item == null) continue;
                JSONObject rawTrack = item.optJSONObject("track");
                if (rawTrack == null) rawTrack = item.optJSONObject("songInfo");
                if (rawTrack == null) rawTrack = item.optJSONObject("song");
                if (rawTrack == null) rawTrack = item;
                JSONObject song = QQMusicCatalog.normalizeQQSong(rawTrack, i);
                if (song == null) continue;
                String mid = song.optString("mid", "");
                String dedupe = !mid.isEmpty() ? mid : String.valueOf(song.optLong("id", 0));
                if (!seen.add(dedupe)) continue;
                long rawLast = item.optLong("lastTime", item.optLong("playTime", 0L));
                long lastMs = rawLast > 10_000_000_000L ? rawLast : rawLast * 1000L;
                items.add(new JSONObject().put("song", song).put("lastTime", lastMs > 0 ? lastMs : (System.currentTimeMillis() - i * 1000L)));
            }
        }
        items.sort((a, b) -> Long.compare(b.optLong("lastTime", 0L), a.optLong("lastTime", 0L)));
        JSONArray out = new JSONArray();
        for (JSONObject row : items) out.put(row);
        return new JSONObject().put("data", out);
    }

    JSONObject fetchDailyTracks() throws Exception {
        JSONObject account = null;
        synchronized (this) {
            if (isLoggedIn()) {
                for (int i = 0; i < savedAccounts.length(); i++) {
                    JSONObject row = savedAccounts.optJSONObject(i);
                    if (row != null && activeUin.equals(row.optString("uin", ""))) {
                        account = row;
                        break;
                    }
                }
            }
            if (account == null) {
                for (int i = 0; i < savedAccounts.length(); i++) {
                    JSONObject row = savedAccounts.optJSONObject(i);
                    JSONObject auth = row != null ? row.optJSONObject("cookies") : null;
                    if (auth != null && hasCredential(auth)) {
                        account = row;
                        break;
                    }
                }
            }
        }
        if (account != null) {
            JSONObject authCookies = account.optJSONObject("cookies");
            String accUin = account.optString("uin", "");
            String strId = authCookies != null ? authCookies.optString("str_musicid", "").trim() : "";
            String credUin = !strId.isEmpty() ? strId : accUin;
            if (authCookies != null && hasCredential(authCookies) && !credUin.isEmpty()) {
                JSONObject param = new JSONObject()
                    .put("dirid", 202)
                    .put("optype", 3)
                    .put("tag", 1)
                    .put("userinfo", 0)
                    .put("pic_dpi", 800);
                JSONObject data = postAppMusicu("music.srfDissInfo.aiDissInfo", "uniform_get_Dissinfo", param, credUin, authCookies);
                if (data == null || data.optJSONArray("songlist") == null || data.optJSONArray("songlist").length() == 0) {
                    try {
                        JSONObject dev = readyCollectionDevice();
                        JSONObject commOverrides = new JSONObject()
                            .put("qq", credUin)
                            .put("authst", loginKey(authCookies))
                            .put("tmeLoginType", loginType(authCookies));
                        data = collectionRPC(dev, "music.srfDissInfo.aiDissInfo", "uniform_get_Dissinfo", param, commOverrides, appCookieHeader(credUin, authCookies));
                    } catch (Exception ignored) {}
                }
                JSONArray songs = data != null ? data.optJSONArray("songlist") : null;
                if (songs != null && songs.length() > 0) {
                    JSONArray out = new JSONArray();
                    for (int i = 0; i < songs.length(); i++) {
                        JSONObject s = songs.optJSONObject(i);
                        if (s != null) out.put(QQMusicCatalog.normalizeQQSong(s, i));
                    }
                    if (out.length() > 0) return new JSONObject().put("data", out);
                }
            }
        }
        return fetchFM();
    }

    private int fmRadarPage = 1;

    private JSONArray fetchPersonalizedFM() {
        try {
            JSONObject account = null;
            synchronized (this) {
                if (!activeUin.isEmpty()) {
                    for (int i = 0; i < savedAccounts.length(); i++) {
                        JSONObject row = savedAccounts.optJSONObject(i);
                        if (row != null && activeUin.equals(row.optString("uin", ""))) { account = row; break; }
                    }
                }
                if (account == null) {
                    for (int i = 0; i < savedAccounts.length(); i++) {
                        JSONObject row = savedAccounts.optJSONObject(i);
                        JSONObject auth = row != null ? row.optJSONObject("cookies") : null;
                        if (auth != null && hasCredential(auth)) { account = row; break; }
                    }
                }
            }
            if (account == null) return null;
            JSONObject authCookies = account.optJSONObject("cookies");
            String accUin = account.optString("uin", "");
            String strId = authCookies != null ? authCookies.optString("str_musicid", "").trim() : "";
            String credUin = !strId.isEmpty() ? strId : accUin;
            if (authCookies == null || !hasCredential(authCookies) || credUin.isEmpty()) return null;

            JSONObject dev = null;
            JSONObject commOverrides = null;
            String cookieHeader = appCookieHeader(credUin, authCookies);
            String key = loginKey(authCookies);
            if (!key.isEmpty()) {
                try {
                    dev = readyCollectionDevice();
                    commOverrides = new JSONObject()
                        .put("qq", credUin)
                        .put("authst", key)
                        .put("tmeLoginType", loginType(authCookies));
                } catch (Exception ignored) {}
            }

            // 1) 官方「雷达漫游」个性化接口（music.recommend.TrackRelationServer.GetRadarSong）
            int page = fmRadarPage;
            JSONObject radarParam = new JSONObject()
                .put("Page", page).put("ReqType", 0)
                .put("FavSongs", new JSONArray()).put("EntranceSongs", new JSONArray());
            JSONObject radar = null;
            if (dev != null && commOverrides != null) {
                try { radar = collectionRPC(dev, "music.recommend.TrackRelationServer", "GetRadarSong", radarParam, commOverrides, cookieHeader); } catch (Exception ignored) {}
            }
            if (radar == null) {
                try { radar = postAppMusicu("music.recommend.TrackRelationServer", "GetRadarSong", radarParam, credUin, authCookies); } catch (Exception ignored) {}
            }
            JSONArray vec = radar != null ? radar.optJSONArray("VecSongs") : null;
            if (vec != null && vec.length() > 0) {
                JSONArray out = new JSONArray();
                for (int i = 0; i < vec.length(); i++) {
                    JSONObject row = vec.optJSONObject(i);
                    JSONObject tr = row != null ? row.optJSONObject("Track") : null;
                    if (tr != null) out.put(QQMusicCatalog.normalizeQQSong(tr, i));
                }
                if (out.length() > 0) {
                    fmRadarPage = (radar.optBoolean("HasMore", false) && page < 50) ? (page + 1) : 1;
                    return out;
                }
            }

            // 2) 官方「猜你喜欢」电台（id=99，music.radioProxy.MbTrackRadioSvr.get_radio_track）
            JSONObject guessParam = new JSONObject().put("id", 99).put("firstplay", 1).put("num", 15);
            JSONObject guess = null;
            if (dev != null && commOverrides != null) {
                try { guess = collectionRPC(dev, "music.radioProxy.MbTrackRadioSvr", "get_radio_track", guessParam, commOverrides, cookieHeader); } catch (Exception ignored) {}
            }
            if (guess == null) {
                try { guess = postAppMusicu("music.radioProxy.MbTrackRadioSvr", "get_radio_track", guessParam, credUin, authCookies); } catch (Exception ignored) {}
            }
            JSONArray tracks = guess != null ? guess.optJSONArray("tracks") : null;
            if (tracks != null && tracks.length() > 0) {
                JSONArray out = new JSONArray();
                for (int i = 0; i < tracks.length(); i++) {
                    JSONObject tr = tracks.optJSONObject(i);
                    if (tr != null) out.put(QQMusicCatalog.normalizeQQSong(tr, i));
                }
                if (out.length() > 0) return out;
            }
        } catch (Exception ignored) {
        }
        return null;
    }

    JSONObject fetchFM() throws Exception {
        JSONArray personalized = fetchPersonalizedFM();
        if (personalized != null && personalized.length() > 0) {
            return new JSONObject().put("data", personalized);
        }
        int[] topIds = {26, 27, 4, 62};
        int pick = topIds[new java.security.SecureRandom().nextInt(topIds.length)];
        JSONObject detail = fetchToplistDetail(pick);
        JSONArray tracks = detail.getJSONObject("playlist").getJSONArray("tracks");
        List<JSONObject> list = new ArrayList<>();
        for (int i = 0; i < tracks.length(); i++) list.add(tracks.getJSONObject(i));
        Collections.shuffle(list);
        JSONArray out = new JSONArray();
        for (int i = 0; i < Math.min(20, list.size()); i++) out.put(list.get(i));
        return new JSONObject().put("data", out);
    }

    // 搜索建议不带专辑和时长。用原曲 MID 批量补齐，保留搜索顺序和失败项。
    private static void completeSearchSongs(JSONArray rows) throws JSONException {
        List<JSONObject> missing = new ArrayList<>();
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null || row.optString("mid", row.optString("songmid")).isEmpty()) continue;
            JSONObject album = row.optJSONObject("album");
            String albumMid = album == null ? row.optString("albummid") : album.optString("mid");
            if (row.optInt("interval") <= 0 || albumMid.isEmpty() || "0".equals(albumMid)) missing.add(row);
        }
        for (int start = 0; start < missing.size(); start += 5) {
            if (Thread.currentThread().isInterrupted()) return;
            int count = Math.min(5, missing.size() - start);
            JSONObject payload = new JSONObject().put("comm", new JSONObject().put("ct", 19).put("cv", 1859).put("uin", 0));
            for (int i = 0; i < count; i++) {
                JSONObject row = missing.get(start + i);
                payload.put("d" + i, new JSONObject().put("module", "music.pf_song_detail_svr")
                    .put("method", "get_song_detail_yqq")
                    .put("param", new JSONObject().put("song_mid", row.optString("mid", row.optString("songmid")))));
            }
            JSONObject response = postMusicuRaw(payload, "", API_UA);
            if (response == null) break;
            for (int i = 0; i < count; i++) {
                JSONObject entry = response.optJSONObject("d" + i);
                JSONObject data = entry == null ? null : entry.optJSONObject("data");
                JSONObject info = data == null ? null : data.optJSONObject("track_info");
                JSONObject row = missing.get(start + i);
                if (info == null || !row.optString("mid", row.optString("songmid")).equals(info.optString("mid"))) continue;
                if (row.optInt("interval") <= 0 && info.optInt("interval") > 0) row.put("interval", info.optInt("interval"));
                JSONObject album = info.optJSONObject("album");
                if (album != null && !album.optString("mid").isEmpty()) row.put("album", album);
                for (String key : new String[]{"file", "singer", "id"}) {
                    if (!info.isNull(key)) row.put(key, info.opt(key));
                }
            }
        }
    }

    JSONObject search(String query, int antunesType, int limit) throws Exception {
        return search(query, antunesType, limit, null);
    }

    JSONArray hotSearch(int limit) {
        int cap = Math.max(1, limit);
        LinkedHashSet<String> words = new LinkedHashSet<>();
        JSONObject payload = new JSONObject();
        try {
            payload.put("comm", new JSONObject().put("ct", 19).put("cv", 1859).put("uin", 0));
            payload.put("req", new JSONObject()
                .put("module", "tencent_musicsoso_hotkey.HotkeyService")
                .put("method", "GetHotkeyForQQMusicMobile")
                .put("param", new JSONObject().put("search_id", "").put("remoteplace", "txt.newclient.top")));
            JSONObject res = postMusicu(payload);
            JSONObject reqObj = res != null ? res.optJSONObject("req") : null;
            JSONObject data = reqObj != null ? reqObj.optJSONObject("data") : null;
            JSONArray vec = data != null ? data.optJSONArray("vec_hotkey") : null;
            if (vec != null) {
                for (int i = 0; i < vec.length() && words.size() < cap; i++) {
                    JSONObject row = vec.optJSONObject(i);
                    if (row == null) continue;
                    String w = row.optString("query", row.optString("title", "")).trim();
                    if (!w.isEmpty()) words.add(w);
                }
            }
        } catch (Exception ignored) {}
        if (words.isEmpty()) {
            HttpURLConnection con = null;
            try {
                con = (HttpURLConnection) new URL("https://c.y.qq.com/splcloud/fcgi-bin/gethotkey.fcg?format=json&inCharset=utf8&outCharset=utf-8").openConnection();
                con.setConnectTimeout(8000);
                con.setReadTimeout(10000);
                con.setRequestProperty("Referer", "https://y.qq.com/");
                con.setRequestProperty("User-Agent", API_UA);
                if (con.getResponseCode() == 200) {
                    JSONObject root = new JSONObject(readStream(con.getInputStream()));
                    JSONObject data = root.optJSONObject("data");
                    JSONArray list = data != null ? data.optJSONArray("hotkey") : null;
                    if (list != null) {
                        for (int i = 0; i < list.length() && words.size() < cap; i++) {
                            JSONObject row = list.optJSONObject(i);
                            if (row == null) continue;
                            String w = row.optString("k", "").trim();
                            if (!w.isEmpty()) words.add(w);
                        }
                    }
                }
            } catch (Exception ignored) {
            } finally {
                if (con != null) con.disconnect();
            }
        }
        JSONArray out = new JSONArray();
        for (String w : words) out.put(w);
        return out;
    }

    JSONObject search(String query, int antunesType, int limit, PlaybackSources.Account account) throws Exception {
        int searchType = antunesType == 10 ? 2 : antunesType == 1000 ? 3 : antunesType == 100 ? 9 : 0;
        JSONObject payload = new JSONObject()
            .put("comm", new JSONObject().put("ct", 19).put("cv", 1859).put("uin", 0))
            .put("req", new JSONObject()
                .put("module", "music.search.SearchCgiService")
                .put("method", "DoSearchForQQMusicDesktop")
                .put("param", new JSONObject()
                    .put("query", query)
                    .put("search_type", searchType)
                    .put("num_per_page", Math.min(Math.max(limit, 10), 50))
                    .put("page_num", 1)
                    .put("grp", 1)
                    .put("remoteplace", "txt.newclient.top")));
        JSONObject res = postMusicu(payload,account==null?null:buildCookieHeader(account.credentials()));
        JSONObject reqObj = res != null ? res.optJSONObject("req") : null;
        JSONObject body = reqObj != null && reqObj.optJSONObject("data") != null
            ? reqObj.optJSONObject("data").optJSONObject("body") : null;
        String kind = searchType == 0 ? "song" : searchType == 9 ? "singer" : "album";
        JSONObject group = body == null ? null : body.optJSONObject(kind);
        JSONArray fullList = group == null ? null : group.optJSONArray("list");
        if (searchType != 3 && (fullList == null || fullList.length() == 0)) {
            JSONObject root = httpGetJson("https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?format=json&key="
                + URLEncoder.encode(query, "UTF-8").replace("+", "%20"), "", "https://y.qq.com/");
            JSONObject data = root == null ? null : root.optJSONObject("data");
            JSONObject section = data == null ? null : data.optJSONObject(kind);
            JSONArray rows = section == null ? null : section.optJSONArray("itemlist");
            if (rows != null) {
                for (int i = 0; i < rows.length(); i++) {
                    JSONObject row = rows.optJSONObject(i);
                    if (row == null) continue;
                    String singer = row.optString("singer");
                    row.put("singerName", searchType == 9 ? row.optString("name") : singer);
                    if (searchType == 0) {
                        JSONArray artists = new JSONArray();
                        for (String name : singer.split("/")) artists.put(new JSONObject().put("name", name));
                        row.put("singer", artists);
                    }
                }
                body = new JSONObject().put(kind, new JSONObject().put("list", rows));
            }
        }
        if (body == null) throw new IOException("QQ 音乐搜索暂不可用，请稍后重试");
        JSONObject result = new JSONObject();

        if (antunesType == 1) {
            JSONArray songs = new JSONArray();
            JSONArray raw = body != null && body.optJSONObject("song") != null ? body.optJSONObject("song").optJSONArray("list") : null;
            if (raw != null) {
                completeSearchSongs(raw);
                for (int i = 0; i < raw.length(); i++) {
                    JSONObject s = raw.optJSONObject(i);
                    if (s != null) songs.put(QQMusicCatalog.normalizeQQSong(s, i));
                }
            }
            result.put("songs", songs);
        } else if (antunesType == 10) {
            JSONArray albums = new JSONArray();
            JSONArray raw = body != null && body.optJSONObject("album") != null ? body.optJSONObject("album").optJSONArray("list") : null;
            if (raw != null) {
                for (int i = 0; i < raw.length(); i++) {
                    JSONObject a = raw.optJSONObject(i);
                    if (a == null) continue;
                    String mid = a.optString("albumMID", a.optString("mid", "")).trim();
                    if (mid.isEmpty()) continue;
                    albums.put(new JSONObject()
                        .put("id", mid)
                        .put("mid", mid)
                        .put("name", a.optString("albumName", a.optString("name", "未知专辑")))
                        .put("picUrl", QQMusicCatalog.httpsUrl(a.optString("albumPic", "https://y.gtimg.cn/music/photo_new/T002R800x800M000" + mid + ".jpg")))
                        .put("artist", new JSONObject().put("name", a.optString("singerName", "")))
                        .put("platform", "qq"));
                }
            }
            result.put("albums", albums);
        } else if (antunesType == 1000) {
            JSONArray playlists = new JSONArray();
            JSONArray raw = body != null && body.optJSONObject("songlist") != null ? body.optJSONObject("songlist").optJSONArray("list") : null;
            if (raw != null) {
                for (int i = 0; i < raw.length(); i++) {
                    JSONObject p = raw.optJSONObject(i);
                    if (p == null) continue;
                    String id = p.optString("dissid", "").trim();
                    if (id.isEmpty()) continue;
                    playlists.put(new JSONObject()
                        .put("id", id)
                        .put("name", QQMusicCatalog.unescapeHtml(p.optString("dissname", "QQ 音乐歌单")))
                        .put("coverImgUrl", QQMusicCatalog.httpsUrl(p.optString("imgurl", "")))
                        .put("playCount", p.optLong("listennum", 0L))
                        .put("platform", "qq"));
                }
            }
            result.put("playlists", playlists);
        } else if (antunesType == 100) {
            JSONArray artists = new JSONArray();
            JSONArray raw = body != null && body.optJSONObject("singer") != null ? body.optJSONObject("singer").optJSONArray("list") : null;
            if (raw != null) {
                for (int i = 0; i < raw.length(); i++) {
                    JSONObject s = raw.optJSONObject(i);
                    if (s == null) continue;
                    String mid = s.optString("singerMID", "").trim();
                    if (mid.isEmpty()) mid = s.optString("mid", "").trim();
                    if (mid.isEmpty()) continue;
                    String sname = s.optString("singerName", "").trim();
                    if (sname.isEmpty()) sname = s.optString("name", "未知歌手").trim();
                    String spic = s.optString("singerPic", "").trim();
                    if (spic.isEmpty()) spic = "https://y.gtimg.cn/music/photo_new/T001R800x800M000" + mid + ".jpg";
                    artists.put(new JSONObject()
                        .put("id", mid)
                        .put("mid", mid)
                        .put("name", sname)
                        .put("picUrl", QQMusicCatalog.httpsUrl(spic))
                        .put("platform", "qq"));
                }
            }
            result.put("artists", artists);
        }
        return new JSONObject().put("result", result);
    }

    JSONObject fetchAlbumDetail(String albumMid) throws Exception {
        String cookieHeader = effectiveCookieHeader();
        String url = "https://c.y.qq.com/v8/fcg-bin/fcg_v8_album_info_cp.fcg?albummid="
            + java.net.URLEncoder.encode(albumMid, "UTF-8") + "&format=json";
        JSONObject res = httpGetJson(url, cookieHeader, "https://y.qq.com/");
        JSONObject data = res != null ? res.optJSONObject("data") : null;
        if (data == null) throw new IOException("QQ 音乐专辑加载失败");
        JSONArray list = data.optJSONArray("list");
        JSONArray songs = new JSONArray();
        if (list != null) {
            for (int i = 0; i < list.length(); i++) {
                JSONObject s = list.optJSONObject(i);
                if (s != null) songs.put(QQMusicCatalog.normalizeQQSong(s, i));
            }
        }
        JSONObject album = new JSONObject()
            .put("id", albumMid)
            .put("mid", albumMid)
            .put("name", data.optString("name", "未知专辑"))
            .put("picUrl", "https://y.gtimg.cn/music/photo_new/T002R800x800M000" + albumMid + ".jpg")
            .put("description", data.optString("desc", ""))
            .put("artist", new JSONObject().put("name", data.optString("singername", "")))
            .put("platform", "qq");
        return new JSONObject().put("album", album).put("songs", songs);
    }

    JSONObject fetchArtistDetail(String singerMid) throws Exception {
        String smid = singerMid == null ? "" : singerMid.trim();
        if (smid.isEmpty()) throw new IOException("缺少 QQ 音乐歌手标识");
        JSONObject payload = new JSONObject()
            .put("comm", new JSONObject().put("ct", 24).put("cv", 0))
            .put("songs", new JSONObject()
                .put("module", "musichall.song_list_server")
                .put("method", "GetSingerSongList")
                .put("param", new JSONObject()
                    .put("singerMid", smid)
                    .put("order", 1)
                    .put("number", 60)
                    .put("begin", 0)))
            .put("albums", new JSONObject()
                .put("module", "music.musichallAlbum.AlbumListServer")
                .put("method", "GetAlbumList")
                .put("param", new JSONObject()
                    .put("singerMid", smid)
                    .put("order", 0)
                    .put("number", 40)
                    .put("begin", 0)));
        JSONObject mu = postMusicu(payload);
        JSONObject sReq = mu != null ? mu.optJSONObject("songs") : null;
        JSONObject sData = sReq != null ? sReq.optJSONObject("data") : null;
        JSONArray sList = sData != null ? sData.optJSONArray("songList") : null;
        if (sList == null || sList.length() == 0) {
            throw new IOException("QQ 音乐歌手加载失败");
        }
        String singerName = "";
        JSONArray hotSongs = new JSONArray();
        Set<Long> seenSongIds = new HashSet<>();
        int totalSongs = sData != null ? sData.optInt("totalNum", 0) : 0;
        for (int i = 0; i < sList.length(); i++) {
            JSONObject item = sList.optJSONObject(i);
            JSONObject info = item != null ? item.optJSONObject("songInfo") : null;
            if (info == null) continue;
            if (singerName.isEmpty()) {
                JSONArray sgs = info.optJSONArray("singer");
                if (sgs != null) {
                    for (int j = 0; j < sgs.length(); j++) {
                        JSONObject sg = sgs.optJSONObject(j);
                        if (sg != null && smid.equals(sg.optString("mid", ""))) {
                            singerName = sg.optString("name", "");
                            break;
                        }
                    }
                    if (singerName.isEmpty() && sgs.length() > 0 && sgs.optJSONObject(0) != null) {
                        singerName = sgs.optJSONObject(0).optString("name", "");
                    }
                }
            }
            JSONObject normalized = QQMusicCatalog.normalizeQQSong(info, i);
            long sid = normalized.optLong("id", 0L);
            if (sid <= 0 || seenSongIds.add(sid)) hotSongs.put(normalized);
        }
        // QQ 音乐 GetSingerSongList 单页上限为 30 首，若首屏不足 50 首自动补拉下一页。
        int songBegin = sList.length();
        while (hotSongs.length() < 50 && (totalSongs <= 0 || songBegin < totalSongs)) {
            JSONObject nextPayload = new JSONObject()
                .put("comm", new JSONObject().put("ct", 24).put("cv", 0))
                .put("songs", new JSONObject()
                    .put("module", "musichall.song_list_server")
                    .put("method", "GetSingerSongList")
                    .put("param", new JSONObject()
                        .put("singerMid", smid)
                        .put("order", 1)
                        .put("number", 30)
                        .put("begin", songBegin)));
            JSONObject nextMu = postMusicu(nextPayload);
            JSONObject nReq = nextMu != null ? nextMu.optJSONObject("songs") : null;
            JSONObject nData = nReq != null ? nReq.optJSONObject("data") : null;
            JSONArray nList = nData != null ? nData.optJSONArray("songList") : null;
            if (nList == null || nList.length() == 0) break;
            int added = 0;
            for (int i = 0; i < nList.length(); i++) {
                JSONObject item = nList.optJSONObject(i);
                JSONObject info = item != null ? item.optJSONObject("songInfo") : null;
                if (info == null) continue;
                JSONObject normalized = QQMusicCatalog.normalizeQQSong(info, songBegin + i);
                long sid = normalized.optLong("id", 0L);
                if (sid <= 0 || seenSongIds.add(sid)) {
                    hotSongs.put(normalized);
                    added++;
                }
            }
            if (added == 0) break;
            songBegin += nList.length();
        }
        if (singerName.isEmpty()) singerName = "未知歌手";
        JSONObject artist = new JSONObject()
            .put("id", smid)
            .put("mid", smid)
            .put("name", singerName)
            .put("musicSize", Math.max(totalSongs, hotSongs.length()))
            .put("picUrl", "https://y.gtimg.cn/music/photo_new/T001R800x800M000" + smid + ".jpg")
            .put("platform", "qq");
        JSONArray albums = new JSONArray();
        Set<String> seenAlbumMids = new HashSet<>();
        JSONObject aReq = mu != null ? mu.optJSONObject("albums") : null;
        JSONObject aData = aReq != null ? aReq.optJSONObject("data") : null;
        JSONArray aList = aData != null ? aData.optJSONArray("albumList") : null;
        int totalAlbums = aData != null ? aData.optInt("total", 0) : 0;
        if (aList != null) {
            for (int i = 0; i < aList.length(); i++) {
                JSONObject a = aList.optJSONObject(i);
                if (a == null) continue;
                String amid = a.optString("albumMid", a.optString("mid", "")).trim();
                if (amid.isEmpty() || !seenAlbumMids.add(amid)) continue;
                String rawDate = a.optString("publishDate", a.optString("pubTime", a.optString("publicTime", ""))).trim();
                String pubYear = rawDate.length() >= 4 && rawDate.substring(0, 4).matches("[0-9]{4}") ? rawDate.substring(0, 4) : "";
                albums.put(new JSONObject()
                    .put("id", amid)
                    .put("mid", amid)
                    .put("name", a.optString("albumName", a.optString("name", "未知专辑")))
                    .put("picUrl", "https://y.gtimg.cn/music/photo_new/T002R800x800M000" + amid + ".jpg")
                    .put("publishYear", pubYear)
                    .put("artist", new JSONObject().put("name", singerName))
                    .put("platform", "qq"));
            }
        }
        int begin = aList != null ? aList.length() : 0;
        for (int page = 1; begin > 0 && page < 25 && (totalAlbums <= 0 || albums.length() < totalAlbums); page++) {
            JSONObject pagePayload = new JSONObject()
                .put("comm", new JSONObject().put("ct", 24).put("cv", 0))
                .put("albums", new JSONObject()
                    .put("module", "music.musichallAlbum.AlbumListServer")
                    .put("method", "GetAlbumList")
                    .put("param", new JSONObject()
                        .put("singerMid", smid)
                        .put("order", 0)
                        .put("number", 50)
                        .put("begin", begin)));
            JSONObject pageMu = postMusicu(pagePayload);
            JSONObject pReq = pageMu != null ? pageMu.optJSONObject("albums") : null;
            JSONObject pData = pReq != null ? pReq.optJSONObject("data") : null;
            JSONArray pList = pData != null ? pData.optJSONArray("albumList") : null;
            if (pList == null || pList.length() == 0) break;
            int added = 0;
            for (int i = 0; i < pList.length(); i++) {
                JSONObject a = pList.optJSONObject(i);
                if (a == null) continue;
                String amid = a.optString("albumMid", a.optString("mid", "")).trim();
                if (amid.isEmpty() || !seenAlbumMids.add(amid)) continue;
                String rawDate = a.optString("publishDate", a.optString("pubTime", a.optString("publicTime", ""))).trim();
                String pubYear = rawDate.length() >= 4 && rawDate.substring(0, 4).matches("[0-9]{4}") ? rawDate.substring(0, 4) : "";
                albums.put(new JSONObject()
                    .put("id", amid)
                    .put("mid", amid)
                    .put("name", a.optString("albumName", a.optString("name", "未知专辑")))
                    .put("picUrl", "https://y.gtimg.cn/music/photo_new/T002R800x800M000" + amid + ".jpg")
                    .put("publishYear", pubYear)
                    .put("artist", new JSONObject().put("name", singerName))
                    .put("platform", "qq"));
                added++;
            }
            if (added == 0) break;
            begin += pList.length();
        }
        return new JSONObject().put("artist", artist).put("hotSongs", hotSongs).put("hotAlbums", albums);
    }

    /** 分页拉取 QQ 音乐歌手热门歌曲（用于歌手页「查看全部」）。 */
    JSONObject fetchArtistSongs(String singerMid, int begin, int number) throws Exception {
        String smid = singerMid == null ? "" : singerMid.trim();
        if (smid.isEmpty()) return new JSONObject().put("songs", new JSONArray()).put("hasMore", false);
        int count = Math.max(1, Math.min(100, number));
        int offset = Math.max(0, begin);
        JSONObject payload = new JSONObject()
            .put("comm", new JSONObject().put("ct", 24).put("cv", 0))
            .put("songs", new JSONObject()
                .put("module", "musichall.song_list_server")
                .put("method", "GetSingerSongList")
                .put("param", new JSONObject()
                    .put("singerMid", smid)
                    .put("order", 1)
                    .put("number", count)
                    .put("begin", offset)));
        JSONObject mu = postMusicu(payload);
        JSONObject sReq = mu != null ? mu.optJSONObject("songs") : null;
        JSONObject sData = sReq != null ? sReq.optJSONObject("data") : null;
        JSONArray sList = sData != null ? sData.optJSONArray("songList") : null;
        int total = sData != null ? sData.optInt("totalNum", 0) : 0;
        JSONArray songs = new JSONArray();
        if (sList != null) {
            for (int i = 0; i < sList.length(); i++) {
                JSONObject item = sList.optJSONObject(i);
                JSONObject info = item != null ? item.optJSONObject("songInfo") : null;
                if (info == null) continue;
                songs.put(QQMusicCatalog.normalizeQQSong(info, offset + i));
            }
        }
        int fetched = sList != null ? sList.length() : 0;
        boolean hasMore = fetched > 0 && (total <= 0 ? fetched >= 20 : offset + fetched < total);
        return new JSONObject().put("songs", songs).put("hasMore", hasMore);
    }

    JSONObject fetchComments(long songId) throws Exception {
        return fetchComments(songId, 0, false);
    }

    JSONObject fetchComments(long songId, int pageNum) throws Exception {
        return fetchComments(songId, pageNum, false);
    }

    JSONObject fetchComments(long songId, int pageNum, boolean hotOnly) throws Exception {
        String cookieHeader = effectiveCookieHeader();
        int page = Math.max(0, pageNum);
        int pageSize = 30;
        int cmd = hotOnly ? 6 : 8;
        String url = "https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg?format=json&cid=205360772&reqtype=2&biztype=1&topid="
            + songId + "&cmd=" + cmd + "&needmusiccrit=0&pagenum=" + page + "&pagesize=" + pageSize;
        JSONObject res = httpGetJson(url, cookieHeader, "https://y.qq.com/");
        if (res == null || res.optInt("code", 0) != 0 || (!res.has("comment") && !res.has("hot_comment"))) {
            res = httpGetJson(url, "", "https://y.qq.com/");
        }
        if (res == null || res.optInt("code", 0) != 0) throw new IOException("QQ 音乐评论加载失败");
        if (res.optJSONObject("data") != null && !res.has("comment")) res = res.optJSONObject("data");
        JSONObject hotObj = res.optJSONObject("hot_comment");
        JSONObject comObj = res.optJSONObject("comment");
        JSONArray list = QQMusicCatalog.normalizeCommentList(comObj != null ? comObj.optJSONArray("commentlist") : null);
        if (hotOnly) {
            long total = comObj != null ? comObj.optLong("commenttotal", list.length()) : list.length();
            boolean more = list.length() > 0 && (long) (page + 1) * pageSize < total;
            return new JSONObject()
                .put("total", total)
                .put("more", more)
                .put("hotComments", list)
                .put("comments", new JSONArray());
        }
        JSONArray hot = page == 0 ? QQMusicCatalog.normalizeCommentList(hotObj != null ? hotObj.optJSONArray("commentlist") : null) : new JSONArray();
        long total = comObj != null ? comObj.optLong("commenttotal", list.length()) : list.length();
        boolean more = list.length() > 0 && (long) (page + 1) * pageSize < total;
        return new JSONObject()
            .put("total", total)
            .put("more", more)
            .put("hotComments", hot)
            .put("comments", list);
    }

    private JSONObject buildAndroidComm() throws JSONException {
        String uin = "";
        JSONObject ck = null;
        synchronized (this) {
            if (isLoggedIn()) {
                uin = activeUin;
                JSONObject rec = findRecord(activeUin);
                ck = rec != null ? rec.optJSONObject("cookies") : null;
            }
        }
        return buildAndroidComm(uin, ck);
    }

    private JSONObject buildAndroidComm(String uin, JSONObject cookies) throws JSONException {
        String authst = "";
        int lt = 2;
        if (cookies != null) {
            authst = loginKey(cookies);
            lt = loginType(cookies);
        }
        JSONObject comm = new JSONObject()
            .put("ct", 11)
            .put("cv", 14090008)
            .put("v", 14090008)
            .put("chid", "10003505")
            .put("tmeAppID", "qqmusic")
            .put("format", "json")
            .put("inCharset", "utf-8")
            .put("outCharset", "utf-8")
            .put("uin", uin.isEmpty() ? "0" : uin)
            .put("tmeLoginType", lt);
        if (!uin.isEmpty() && !"0".equals(uin)) comm.put("qq", uin);
        if (!authst.isEmpty()) comm.put("authst", authst);
        return comm;
    }

    JSONObject createPlaylist(String name) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        String trimmed = name == null ? "" : name.trim();
        if (trimmed.isEmpty()) throw new IOException("请输入歌单名称");
        JSONObject payload = new JSONObject()
            .put("comm", buildAndroidComm())
            .put("req_0", new JSONObject()
                .put("module", "music.musicasset.PlaylistBaseWrite")
                .put("method", "AddPlaylist")
                .put("param", new JSONObject().put("dirName", trimmed)));
        JSONObject res = postMusicu(payload);
        JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
        JSONObject data = req0 != null ? req0.optJSONObject("data") : null;
        if (req0 == null || req0.optInt("code", -1) != 0 || data == null) {
            throw new IOException("QQ 音乐创建歌单失败");
        }
        int dirid = data.optInt("dirId", 0);
        long tid = data.optLong("tid", 0L);
        return new JSONObject()
            .put("id", tid > 0 ? String.valueOf(tid) : String.valueOf(dirid))
            .put("dirid", dirid)
            .put("name", trimmed);
    }

    JSONObject deletePlaylist(int dirid) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        if (dirid <= 0 || dirid == 201) throw new IOException("无法删除该歌单");
        JSONObject payload = new JSONObject()
            .put("comm", buildAndroidComm())
            .put("req_0", new JSONObject()
                .put("module", "music.musicasset.PlaylistBaseWrite")
                .put("method", "DelPlaylist")
                .put("param", new JSONObject().put("dirId", dirid)));
        JSONObject res = postMusicu(payload);
        JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
        if (req0 == null || req0.optInt("code", -1) != 0) {
            throw new IOException("QQ 音乐删除歌单失败");
        }
        return new JSONObject().put("ok", true);
    }

    private String customCoverDataUrl(String playlistId) {
        if (playlistId == null || playlistId.trim().isEmpty()) return "";
        try {
            File f = new File(new File(appContext.getFilesDir(), "qq_covers"), playlistId.trim() + ".jpg");
            if (!f.isFile() || f.length() <= 0 || f.length() > 2 * 1024 * 1024) return "";
            byte[] bytes = java.nio.file.Files.readAllBytes(f.toPath());
            return "data:image/jpeg;base64," + Base64.encodeToString(bytes, Base64.NO_WRAP);
        } catch (Exception ignored) {
            return "";
        }
    }

    private String resolvePlaylistCover(String playlistId, String remoteUrl) {
        String custom = customCoverDataUrl(playlistId);
        return !custom.isEmpty() ? custom : QQMusicCatalog.httpsUrl(remoteUrl);
    }

    JSONObject updatePlaylistInfo(int dirid, String name, String desc) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        if (dirid <= 0) throw new IOException("歌单标识无效");
        JSONObject param = new JSONObject()
            .put("dirId", dirid)
            .put("dirDesc", desc == null ? "" : desc)
            .put("desc", desc == null ? "" : desc)
            .put("mask", 95);
        if (name != null && !name.trim().isEmpty()) param.put("dirName", name.trim());
        JSONObject payload = new JSONObject()
            .put("comm", buildAndroidComm())
            .put("req_0", new JSONObject()
                .put("module", "music.musicasset.PlaylistBaseWrite")
                .put("method", "EditPlaylist")
                .put("param", param));
        JSONObject res = postMusicu(payload);
        JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
        if (req0 == null || req0.optInt("code", -1) != 0) {
            // Fallback to ModPlaylist
            payload.getJSONObject("req_0").put("method", "ModPlaylist");
            res = postMusicu(payload);
            req0 = res != null ? res.optJSONObject("req_0") : null;
            if (req0 == null || req0.optInt("code", -1) != 0) {
                throw new IOException("QQ 音乐保存歌单信息失败");
            }
        }
        return new JSONObject().put("ok", true);
    }

    String updatePlaylistCover(String playlistId, int dirid, String jpegBase64) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        if (playlistId == null || playlistId.trim().isEmpty() || jpegBase64 == null || jpegBase64.isEmpty()) {
            throw new IOException("封面数据无效");
        }
        byte[] bytes = Base64.decode(jpegBase64, Base64.DEFAULT);
        if (bytes.length < 100 || bytes.length > 2 * 1024 * 1024) throw new IOException("图片尺寸无效");
        File dir = new File(appContext.getFilesDir(), "qq_covers");
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("封面缓存目录创建失败");
        File target = new File(dir, playlistId.trim() + ".jpg");
        try (java.io.FileOutputStream out = new java.io.FileOutputStream(target)) {
            out.write(bytes);
            out.getFD().sync();
        }
        return "data:image/jpeg;base64," + Base64.encodeToString(bytes, Base64.NO_WRAP);
    }

    JSONObject modifyPlaylistSongs(int dirid, long tid, JSONArray songIds, boolean add) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        return modifyPlaylistSongsForAccount(activeUin, null, dirid, tid, songIds, add);
    }

    JSONObject otherAccountModifyPlaylistSongs(String accountUin, int dirid, long tid, JSONArray songIds, boolean add) throws Exception {
        String uin = accountUin == null ? "" : accountUin.trim();
        JSONObject cookies;
        synchronized (this) {
            JSONObject rec = findRecord(uin);
            cookies = rec != null ? rec.optJSONObject("cookies") : null;
        }
        if (uin.isEmpty() || cookies == null || !hasCredential(cookies)) {
            throw new IOException("该 QQ 音乐账号未登录或凭证已失效");
        }
        return modifyPlaylistSongsForAccount(uin, cookies, dirid, tid, songIds, add);
    }

    private JSONObject modifyPlaylistSongsForAccount(String uin, JSONObject customCookies, int dirid, long tid, JSONArray songIds, boolean add) throws Exception {
        JSONObject cookiesObj = customCookies;
        if (cookiesObj == null) {
            synchronized (this) {
                JSONObject rec = findRecord(uin);
                cookiesObj = rec != null ? rec.optJSONObject("cookies") : null;
            }
        }
        int resolvedDirId = dirid;
        if (resolvedDirId <= 0 && tid > 0 && cookiesObj != null) {
            try {
                JSONObject created = createdPlaylistsFor(uin, cookiesObj);
                JSONArray rows = created.optJSONArray("playlists");
                if (rows != null) {
                    for (int i = 0; i < rows.length(); i++) {
                        JSONObject row = rows.optJSONObject(i);
                        if (row != null && String.valueOf(tid).equals(row.optString("dissid", ""))) {
                            resolvedDirId = row.optInt("dirid", 0);
                            break;
                        }
                    }
                }
            } catch (Exception ignored) {}
        }
        if (resolvedDirId <= 0 || songIds == null || songIds.length() == 0) throw new IOException("歌单或歌曲无效");
        JSONArray vSongInfo = new JSONArray();
        for (int i = 0; i < songIds.length(); i++) {
            long sid = songIds.optLong(i, 0L);
            if (sid > 0) vSongInfo.put(new JSONObject().put("songId", sid).put("songType", 0));
        }
        if (vSongInfo.length() == 0) throw new IOException("没有有效的歌曲 ID");
        JSONObject param = new JSONObject()
            .put("dirId", resolvedDirId)
            .put("tid", tid == resolvedDirId ? 0 : tid)
            .put("bFmtUtf8", true)
            .put("v_songInfo", vSongInfo);
        JSONObject comm = cookiesObj != null ? buildAndroidComm(uin, cookiesObj) : buildAndroidComm();
        JSONObject payload = new JSONObject()
            .put("comm", comm)
            .put("req_0", new JSONObject()
                .put("module", "music.musicasset.PlaylistDetailWrite")
                .put("method", add ? "AddSonglist" : "DelSonglist")
                .put("param", param));
        String appCk = cookiesObj != null ? appCookieHeader(uin, cookiesObj) : "";
        String webCk = customCookies != null ? buildCookieHeader(customCookies) : null;
        String lastMsg = "";
        for (int attempt = 0; attempt < 2; attempt++) {
            JSONObject res = (attempt == 0 && !appCk.isEmpty())
                ? postMusicuRaw(payload, appCk, "QQMusic 14090008(android 10)")
                : postMusicu(payload, webCk);
            JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
            JSONObject data = req0 != null ? req0.optJSONObject("data") : null;
            if (req0 != null && req0.optInt("code", -1) == 0 && (data == null || data.optInt("retCode", 0) == 0)) {
                return new JSONObject().put("ok", true);
            }
            if (data != null) {
                String m = data.optString("msg", "").trim();
                if (m.isEmpty()) m = data.optString("errMsg", "").trim();
                if (!m.isEmpty()) lastMsg = m;
            }
            if (lastMsg.isEmpty() && req0 != null) {
                String m = req0.optString("msg", "").trim();
                if (!m.isEmpty()) lastMsg = m;
            }
            if (attempt == 0 && appCk.isEmpty()) break;
        }
        throw new IOException(!lastMsg.isEmpty() ? lastMsg : (add ? "添加到 QQ 音乐歌单失败" : "从 QQ 音乐歌单移除失败"));
    }

    /** 同步 QQ 音乐自建歌单内歌曲顺序到官方服务器。 */
    JSONObject reorderPlaylistTracks(String playlistId, int dirid, JSONArray songIds) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        if (songIds == null || songIds.length() == 0) return new JSONObject().put("ok", true);
        int resolvedDirId = dirid;
        long tid = 0L;
        if (playlistId != null && !playlistId.isEmpty()) {
            try { tid = Long.parseLong(playlistId.trim()); } catch (Exception ignored) {}
        }
        if (resolvedDirId <= 0 && tid > 0 && tid <= 10000) resolvedDirId = (int) tid;
        if (resolvedDirId <= 0) throw new IOException("未获取到有效的歌单 dirId，请先刷新歌单后重试");
        JSONArray vSongInfo = new JSONArray();
        JSONArray vSongPair = new JSONArray();
        for (int i = 0; i < songIds.length(); i++) {
            long sid = songIds.optLong(i, 0L);
            if (sid > 0) {
                vSongInfo.put(new JSONObject().put("songId", sid).put("songType", 0));
                vSongPair.put(new JSONObject().put("songId", sid).put("songType", 0).put("order", vSongPair.length() + 1));
            }
        }
        if (vSongInfo.length() == 0) throw new IOException("没有有效的歌曲 ID");
        long tidParam = tid == resolvedDirId ? 0L : tid;
        String uin;
        JSONObject cookiesObj;
        synchronized (this) {
            uin = activeUin;
            JSONObject rec = findRecord(activeUin);
            cookiesObj = rec != null ? rec.optJSONObject("cookies") : null;
        }
        JSONObject comm = cookiesObj != null ? buildAndroidComm(uin, cookiesObj) : buildAndroidComm();
        String appCk = cookiesObj != null ? appCookieHeader(uin, cookiesObj) : "";
        String lastMsg = "";
        String lastCodes = "";
        Object[][] variants = new Object[][] {
            { "SeqSonglist", "v_songInfo", vSongInfo },
            { "SeqSonglist", "v_songPair", vSongPair },
            { "OrderSonglist", "v_songInfo", vSongInfo },
        };
        for (Object[] variant : variants) {
            String method = (String) variant[0];
            String field = (String) variant[1];
            JSONArray list = (JSONArray) variant[2];
            JSONObject param = new JSONObject()
                .put("dirId", resolvedDirId)
                .put("tid", tidParam)
                .put("bFmtUtf8", true)
                .put(field, list);
            JSONObject payload = new JSONObject()
                .put("comm", comm)
                .put("req_0", new JSONObject()
                    .put("module", "music.musicasset.PlaylistDetailWrite")
                    .put("method", method)
                    .put("param", param));
            for (int attempt = 0; attempt < 2; attempt++) {
                JSONObject res = (attempt == 0 && !appCk.isEmpty())
                    ? postMusicuRaw(payload, appCk, "QQMusic 14090008(android 10)")
                    : postMusicu(payload, null);
                JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
                JSONObject data = req0 != null ? req0.optJSONObject("data") : null;
                int reqCode = req0 != null ? req0.optInt("code", -1) : -1;
                int retCode = data != null ? data.optInt("retCode", 0) : 0;
                if (req0 != null && reqCode == 0 && retCode == 0) {
                    return new JSONObject().put("ok", true);
                }
                lastCodes = method + " code=" + reqCode + ", ret=" + retCode + ", dirId=" + resolvedDirId;
                if (data != null) {
                    String m = data.optString("msg", "").trim();
                    if (m.isEmpty()) m = data.optString("errMsg", "").trim();
                    if (!m.isEmpty()) lastMsg = m;
                }
                if (lastMsg.isEmpty() && req0 != null) {
                    String m = req0.optString("msg", "").trim();
                    if (!m.isEmpty()) lastMsg = m;
                }
                if (attempt == 0 && appCk.isEmpty()) break;
            }
        }
        String detail = !lastMsg.isEmpty() ? lastMsg : (!lastCodes.isEmpty() ? ("QQ 音乐接口拒绝（" + lastCodes + "）") : "QQ 音乐歌单排序同步失败");
        throw new IOException(detail);
    }

    JSONObject subscribePlaylist(String dissid, boolean subscribe) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        long tid;
        try { tid = Long.parseLong(dissid.trim()); } catch (Exception e) { throw new IOException("歌单编号无效"); }
        JSONObject payload = new JSONObject()
            .put("comm", buildAndroidComm())
            .put("req_0", new JSONObject()
                .put("module", "music.musicasset.PlaylistFavWrite")
                .put("method", subscribe ? "FavPlaylist" : "CancelFavPlaylist")
                .put("param", new JSONObject().put("v_tid", new JSONArray().put(tid))));
        JSONObject res = postMusicu(payload);
        JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
        if (req0 == null || req0.optInt("code", -1) != 0) {
            throw new IOException(subscribe ? "收藏歌单失败" : "取消收藏失败");
        }
        return new JSONObject().put("ok", true);
    }

    JSONObject fetchCollections() throws Exception {
        String currentUin;
        JSONObject currentCookies;
        synchronized (this) {
            if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
            currentUin = activeUin;
            currentCookies = findRecord(activeUin).getJSONObject("cookies");
        }
        String cookieHeader = buildCookieHeader(currentCookies);
        int gtk = calcGtk(currentCookies);
        JSONArray albums = new JSONArray();
        JSONArray artists = new JSONArray();
        if (currentUin.matches("[0-9]+")) {
            // Collected albums (reqtype=2 or 1)
            String albUrl = "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid="
                + currentUin + "&reqtype=2&sin=0&ein=80&g_tk=" + gtk + "&loginUin=" + currentUin
                + "&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
            JSONObject albRes = httpGetJson(albUrl, cookieHeader, "https://y.qq.com/portal/profile.html");
            JSONObject aData = albRes != null ? albRes.optJSONObject("data") : null;
            JSONArray aList = aData != null ? aData.optJSONArray("albumlist") : null;
            if (aList != null) {
                for (int i = 0; i < aList.length(); i++) {
                    JSONObject a = aList.optJSONObject(i);
                    if (a == null) continue;
                    String amid = a.optString("albummid", "").trim();
                    if (amid.isEmpty()) continue;
                    albums.put(new JSONObject()
                        .put("id", amid)
                        .put("mid", amid)
                        .put("name", a.optString("albumname", "未知专辑"))
                        .put("picUrl", "https://y.gtimg.cn/music/photo_new/T002R800x800M000" + amid + ".jpg")
                        .put("artist", new JSONObject().put("name", a.optString("singername", "")))
                        .put("platform", "qq"));
                }
            }
            // Followed singers
            JSONObject sgPayload = new JSONObject()
                .put("comm", buildAndroidComm())
                .put("req_0", new JSONObject()
                    .put("module", "music.concern.RelationList")
                    .put("method", "GetFollowSingerList")
                    .put("param", new JSONObject().put("From", 0).put("Size", 80).put("HostUin", currentUin)));
            JSONObject sgRes = postMusicu(sgPayload);
            JSONObject req0 = sgRes != null ? sgRes.optJSONObject("req_0") : null;
            JSONObject sData = req0 != null ? req0.optJSONObject("data") : null;
            JSONArray sList = sData != null ? sData.optJSONArray("List") : null;
            if (sList == null && sData != null) sList = sData.optJSONArray("list");
            if (sList != null) {
                for (int i = 0; i < sList.length(); i++) {
                    JSONObject s = sList.optJSONObject(i);
                    if (s == null) continue;
                    String smid = s.optString("Mid", s.optString("mid", s.optString("singer_mid", ""))).trim();
                    if (smid.isEmpty()) continue;
                    String name = s.optString("Name", s.optString("name", s.optString("nick", "未知歌手")));
                    String pic = QQMusicCatalog.httpsUrl(s.optString("Avatar", s.optString("pic", "https://y.gtimg.cn/music/photo_new/T001R800x800M000" + smid + ".jpg")));
                    artists.put(new JSONObject()
                        .put("id", smid)
                        .put("mid", smid)
                        .put("name", name)
                        .put("picUrl", pic)
                        .put("platform", "qq"));
                }
            }
        }
        return new JSONObject().put("albums", albums).put("artists", artists);
    }

    JSONObject likeComment(long songId, String commentId, boolean like) throws Exception {
        if (!isLoggedIn()) throw new IOException("请先登录 QQ 音乐");
        JSONObject payload = new JSONObject()
            .put("comm", buildAndroidComm())
            .put("req_0", new JSONObject()
                .put("module", "music.globalComment.CommentWriteServer")
                .put("method", "PraiseComment")
                .put("param", new JSONObject()
                    .put("BizType", 1)
                    .put("BizId", String.valueOf(songId))
                    .put("CmId", commentId == null ? "" : commentId)
                    .put("OpType", like ? 1 : 2)));
        JSONObject res = postMusicu(payload);
        JSONObject req0 = res != null ? res.optJSONObject("req_0") : null;
        if (req0 == null || req0.optInt("code", -1) != 0) {
            throw new IOException(like ? "评论点赞失败" : "取消点赞失败");
        }
        return new JSONObject().put("ok", true);
    }

    // MARK: - Official QR Login (QQ ptlogin2 + WeChat qrconnect)

    private static final class QrCookie {
        final String name;
        final String value;
        final String domain;
        final String path;
        final boolean secure;

        QrCookie(String name, String value, String domain, String path, boolean secure) {
            this.name = name;
            this.value = value;
            this.domain = domain;
            this.path = path;
            this.secure = secure;
        }
    }

    private final AtomicLong qrGeneration = new AtomicLong(0);
    private volatile String qrSig = "";
    private final Map<String, String> qrCookies = Collections.synchronizedMap(new LinkedHashMap<>());
    private final List<QrCookie> qrHandshakeCookies = Collections.synchronizedList(new ArrayList<>());
    private volatile String wxUUID = "";
    private volatile boolean wxScanned = false;

    void cancelQrLogin() {
        qrGeneration.incrementAndGet();
        qrSig = "";
        qrCookies.clear();
        qrHandshakeCookies.clear();
        wxUUID = "";
        wxScanned = false;
    }

    JSONObject qrStart(String channel) throws Exception {
        cancelQrLogin();
        long gen = qrGeneration.get();
        byte[] png = "wechat".equals(channel) ? fetchWeChatQrCode(gen) : fetchQqQrCode(gen);
        String b64 = Base64.encodeToString(png, Base64.NO_WRAP);
        return new JSONObject()
            .put("image", "data:image/png;base64," + b64)
            .put("channel", "wechat".equals(channel) ? "wechat" : "qq");
    }

    JSONObject qrPoll(String channel, int otherPlatformCount) throws Exception {
        long gen = qrGeneration.get();
        if ("wechat".equals(channel)) {
            return pollWeChatQr(gen, otherPlatformCount);
        }
        return pollQqQr(gen, otherPlatformCount);
    }

    private byte[] fetchQqQrCode(long gen) throws Exception {
        String url = "https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t="
            + String.format(Locale.US, "%.6f", Math.random()) + "&daid=383&pt_3rd_aid=100497308";
        HttpURLConnection conn = openQrConnection(url, "GET", "https://xui.ptlogin2.qq.com/", null, null);
        try {
            int code = conn.getResponseCode();
            collectQrCookies(conn, new URL(url));
            byte[] data = readAllBytes(code < 400 ? conn.getInputStream() : conn.getErrorStream());
            if (gen != qrGeneration.get()) throw new IOException("已取消登录");
            String sig = qrCookies.get("qrsig");
            if (code != 200 || sig == null || sig.isEmpty() || data.length == 0) {
                throw new IOException("获取 QQ 二维码失败，请检查网络后重试");
            }
            qrSig = sig;
            return data;
        } finally {
            conn.disconnect();
        }
    }

    private JSONObject pollQqQr(long gen, int otherPlatformCount) throws Exception {
        String sig = qrSig;
        if (sig == null || sig.isEmpty()) {
            return new JSONObject().put("status", "expired");
        }
        String url = "https://ssl.ptlogin2.qq.com/ptqrlogin?u1="
            + URLEncoder.encode("https://graph.qq.com/oauth2.0/login_jump", "UTF-8")
            + "&ptqrtoken=" + hash33(sig)
            + "&ptredirect=0&h=1&t=1&g=1&from_ui=1&ptlang=2052&action=0-0-" + System.currentTimeMillis()
            + "&js_ver=22080914&js_type=1&login_sig=&pt_uistyle=40&aid=716027609&daid=383"
            + "&pt_3rd_aid=100497308&o1vId=49283d5cbb01a744d46314da4608d929";
        HttpURLConnection conn = openQrConnection(url, "GET", "https://xui.ptlogin2.qq.com/", "qrsig=" + sig, null);
        String text;
        try {
            int code = conn.getResponseCode();
            collectQrCookies(conn, new URL(url));
            byte[] data = readAllBytes(code < 400 ? conn.getInputStream() : conn.getErrorStream());
            text = new String(data, StandardCharsets.UTF_8);
        } finally {
            conn.disconnect();
        }
        if (gen != qrGeneration.get()) {
            return new JSONObject().put("status", "cancelled");
        }
        List<String> parts = parsePtui(text);
        if (parts.size() < 5) {
            return new JSONObject().put("status", "error").put("message", "QQ 登录接口异常，请重试");
        }
        String ptCode = parts.get(0);
        if ("0".equals(ptCode)) {
            String redirectUrl = null;
            for (int i = 1; i < parts.size(); i++) {
                String p = parts.get(i);
                if (p.startsWith("https://") || p.startsWith("http://")) {
                    redirectUrl = p;
                    break;
                }
            }
            if (redirectUrl == null || redirectUrl.isEmpty()) {
                return new JSONObject().put("status", "error").put("message", "登录成功但凭证获取失败");
            }
            try {
                Map<String, String> creds = completeQqOAuth(redirectUrl, gen);
                if (gen != qrGeneration.get()) return new JSONObject().put("status", "cancelled");
                JSONObject account = completeLogin(creds, false, otherPlatformCount);
                return new JSONObject().put("status", "success").put("account", account);
            } catch (Exception e) {
                return new JSONObject().put("status", "error").put("message", e.getMessage() != null ? e.getMessage() : "QQ 音乐登录失败");
            }
        } else if ("65".equals(ptCode) || "68".equals(ptCode)) {
            return new JSONObject().put("status", "expired");
        } else if ("67".equals(ptCode)) {
            return new JSONObject().put("status", "scanned");
        }
        return new JSONObject().put("status", "waiting");
    }

    private Map<String, String> completeQqOAuth(String redirectUrl, long gen) throws Exception {
        String current = redirectUrl;
        for (int hop = 0; hop < 6; hop++) {
            if (gen != qrGeneration.get()) throw new IOException("已取消登录");
            URL url = new URL(current);
            if (!isQqHost(url)) throw new IOException("QQ 登录跳转地址无效，请重新扫码");
            String cookieHeader = qrHandshakeCookieHeader(url, "/check_sig".equals(url.getPath()));
            HttpURLConnection conn = openQrConnection(current, "GET", "https://xui.ptlogin2.qq.com/", cookieHeader, null);
            int status;
            String location;
            try {
                status = conn.getResponseCode();
                collectQrCookies(conn, url);
                readAllBytes(status < 400 ? conn.getInputStream() : conn.getErrorStream());
                location = conn.getHeaderField("Location");
            } finally {
                conn.disconnect();
            }
            if (status >= 400) {
                throw new IOException("QQ 扫码已确认，但登录会话建立失败，请重新扫码");
            }
            if (status >= 300 && status <= 399 && location != null && !location.isEmpty()) {
                current = new URL(url, location).toString();
            } else {
                break;
            }
        }

        URL authUrl = new URL("https://graph.qq.com/oauth2.0/authorize");
        List<QrCookie> graphCookies = matchingQrCookies(authUrl);
        String graphKey = "";
        for (QrCookie c : graphCookies) {
            if ("p_skey".equals(c.name) && !c.value.isEmpty()) { graphKey = c.value; break; }
        }
        if (graphKey.isEmpty()) {
            for (QrCookie c : graphCookies) {
                if ("skey".equals(c.name) && !c.value.isEmpty()) { graphKey = c.value; break; }
            }
        }
        if (graphKey.isEmpty()) {
            throw new IOException("QQ 扫码已确认，但未取得授权会话，请重新扫码");
        }

        Map<String, String> fields = new TreeMap<>();
        fields.put("response_type", "code");
        fields.put("client_id", "100497308");
        fields.put("redirect_uri", "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/");
        fields.put("scope", "all");
        fields.put("state", "state");
        fields.put("switch", "");
        fields.put("from_ptlogin", "1");
        fields.put("src", "1");
        fields.put("update_auth", "1");
        fields.put("openapi", "80901010_1030");
        fields.put("g_tk", String.valueOf(hash5381(graphKey)));
        fields.put("auth_time", String.valueOf(System.currentTimeMillis()));
        fields.put("ui", "DFEC5395-9E69-4D3E-96A6-300BB770874D");

        StringBuilder form = new StringBuilder();
        for (Map.Entry<String, String> entry : fields.entrySet()) {
            if (form.length() > 0) form.append('&');
            form.append(URLEncoder.encode(entry.getKey(), "UTF-8").replace("+", "%20"))
                .append('=')
                .append(URLEncoder.encode(entry.getValue(), "UTF-8").replace("+", "%20"));
        }
        HttpURLConnection authConn = openQrConnection(
            authUrl.toString(), "POST", "https://graph.qq.com/",
            qrHandshakeCookieHeader(authUrl, false), "application/x-www-form-urlencoded");
        int authStatus;
        String authLocation;
        try {
            try (OutputStream os = authConn.getOutputStream()) {
                os.write(form.toString().getBytes(StandardCharsets.UTF_8));
            }
            authStatus = authConn.getResponseCode();
            collectQrCookies(authConn, authUrl);
            readAllBytes(authStatus < 400 ? authConn.getInputStream() : authConn.getErrorStream());
            authLocation = authConn.getHeaderField("Location");
        } finally {
            authConn.disconnect();
        }
        String oauthCode = null;
        if (authStatus >= 300 && authStatus <= 399 && authLocation != null) {
            URL cb = new URL(authUrl, authLocation);
            if (isQqHost(cb)) {
                oauthCode = extractQueryParam(cb.getQuery(), "code");
            }
        }
        if (oauthCode == null || oauthCode.isEmpty()) {
            throw new IOException("QQ 授权未返回凭证（HTTP " + authStatus + "），请重新扫码");
        }

        URL loginUrl = new URL("https://u.y.qq.com/cgi-bin/musicu.fcg");
        JSONObject payload = new JSONObject()
            .put("comm", new JSONObject().put("g_tk", 5381).put("platform", "yqq").put("ct", 24).put("cv", 0))
            .put("req", new JSONObject()
                .put("module", "QQConnectLogin.LoginServer")
                .put("method", "QQLogin")
                .put("param", new JSONObject().put("code", oauthCode)));
        HttpURLConnection loginConn = openQrConnection(
            loginUrl.toString(), "POST", "https://y.qq.com/",
            qrHandshakeCookieHeader(loginUrl, false), "application/json");
        int loginStatus;
        String loginBody;
        try {
            try (OutputStream os = loginConn.getOutputStream()) {
                os.write(payload.toString().getBytes(StandardCharsets.UTF_8));
            }
            loginStatus = loginConn.getResponseCode();
            collectQrCookies(loginConn, loginUrl);
            loginBody = new String(readAllBytes(loginStatus < 400 ? loginConn.getInputStream() : loginConn.getErrorStream()), StandardCharsets.UTF_8);
        } finally {
            loginConn.disconnect();
        }
        if (loginStatus < 200 || loginStatus >= 300) {
            throw new IOException("QQ 授权已完成，但 QQ 音乐登录失败，请重试");
        }
        JSONObject json = new JSONObject(loginBody);
        if (json.optInt("code", -1) != 0) {
            throw new IOException("QQ 音乐拒绝登录（" + json.optInt("code", -1) + "），请重新扫码");
        }
        JSONObject req = json.optJSONObject("req");
        if (req == null || req.optInt("code", -1) != 0) {
            throw new IOException("QQ 音乐凭证换取失败（" + (req != null ? req.optInt("code", -1) : -1) + "），请重新扫码");
        }
        Map<String, String> merged = new LinkedHashMap<>(qrCookies);
        JSONObject data = req.optJSONObject("data");
        if (data != null) {
            mergeQrLoginData(data, merged, 2);
        }
        return merged;
    }

    private byte[] fetchWeChatQrCode(long gen) throws Exception {
        String appId = "wx48db31d50e334801";
        String entry = "https://open.weixin.qq.com/connect/qrconnect?appid=" + appId
            + "&redirect_uri=" + URLEncoder.encode("https://y.qq.com/portal/wx_redirect.html?login_type=2&surl=https://y.qq.com/", "UTF-8")
            + "&response_type=code&scope=snsapi_login&state=STATE&href="
            + URLEncoder.encode("https://y.qq.com/mediastyle/music_v17/src/css/popup_wechat.css#wechat_redirect", "UTF-8");
        HttpURLConnection pageConn = openQrConnection(entry, "GET", null, null, null);
        String html;
        try {
            int code = pageConn.getResponseCode();
            if (code != 200) throw new IOException("获取微信二维码失败，请检查网络后重试");
            html = new String(readAllBytes(pageConn.getInputStream()), StandardCharsets.UTF_8);
        } finally {
            pageConn.disconnect();
        }
        if (gen != qrGeneration.get()) throw new IOException("已取消登录");
        Matcher m = Pattern.compile("uuid=([A-Za-z0-9_-]+)\"").matcher(html);
        if (!m.find()) throw new IOException("微信二维码参数解析失败，请重试");
        String uuid = m.group(1);

        String imgUrl = "https://open.weixin.qq.com/connect/qrcode/" + uuid;
        HttpURLConnection imgConn = openQrConnection(imgUrl, "GET", "https://open.weixin.qq.com/connect/qrconnect", null, null);
        try {
            int code = imgConn.getResponseCode();
            byte[] png = readAllBytes(code < 400 ? imgConn.getInputStream() : imgConn.getErrorStream());
            if (gen != qrGeneration.get()) throw new IOException("已取消登录");
            if (code != 200 || png.length == 0) throw new IOException("微信二维码图片加载失败，请重试");
            wxUUID = uuid;
            wxScanned = false;
            return png;
        } finally {
            imgConn.disconnect();
        }
    }

    private JSONObject pollWeChatQr(long gen, int otherPlatformCount) throws Exception {
        String uuid = wxUUID;
        if (uuid == null || uuid.isEmpty()) {
            return new JSONObject().put("status", "expired");
        }
        String url = "https://lp.open.weixin.qq.com/connect/l/qrconnect?uuid=" + URLEncoder.encode(uuid, "UTF-8")
            + "&_=" + System.currentTimeMillis() + (wxScanned ? "&last=404" : "");
        HttpURLConnection conn = openQrConnection(url, "GET", "https://open.weixin.qq.com/", null, null);
        conn.setReadTimeout(25000);
        String text;
        try {
            int code = conn.getResponseCode();
            if (code != 200) return new JSONObject().put("status", wxScanned ? "scanned" : "waiting");
            text = new String(readAllBytes(conn.getInputStream()), StandardCharsets.UTF_8);
        } catch (java.net.SocketTimeoutException e) {
            return new JSONObject().put("status", wxScanned ? "scanned" : "waiting");
        } finally {
            conn.disconnect();
        }
        if (gen != qrGeneration.get()) return new JSONObject().put("status", "cancelled");
        Matcher m = Pattern.compile("window\\.wx_errcode\\s*=\\s*(\\d+);\\s*window\\.wx_code\\s*=\\s*'([^']*)'").matcher(text);
        if (!m.find()) return new JSONObject().put("status", wxScanned ? "scanned" : "waiting");
        String errCode = m.group(1);
        String wxCode = m.group(2);
        if ("408".equals(errCode)) {
            return new JSONObject().put("status", wxScanned ? "scanned" : "waiting");
        } else if ("404".equals(errCode)) {
            wxScanned = true;
            return new JSONObject().put("status", "scanned");
        } else if ("405".equals(errCode)) {
            if (wxCode == null || wxCode.isEmpty()) {
                return new JSONObject().put("status", "error").put("message", "微信授权码为空，请重新扫码");
            }
            try {
                Map<String, String> creds = exchangeWeChatCode(wxCode);
                if (gen != qrGeneration.get()) return new JSONObject().put("status", "cancelled");
                JSONObject account = completeLogin(creds, false, otherPlatformCount);
                return new JSONObject().put("status", "success").put("account", account);
            } catch (Exception e) {
                return new JSONObject().put("status", "error").put("message", e.getMessage() != null ? e.getMessage() : "微信登录失败");
            }
        } else if ("402".equals(errCode)) {
            return new JSONObject().put("status", "expired");
        } else if ("403".equals(errCode)) {
            return new JSONObject().put("status", "error").put("message", "微信已取消登录");
        }
        return new JSONObject().put("status", "error").put("message", "微信扫码失败（" + errCode + "）");
    }

    private Map<String, String> exchangeWeChatCode(String wxCode) throws Exception {
        JSONObject payload = new JSONObject()
            .put("comm", new JSONObject().put("g_tk", 5381).put("platform", "yqq").put("ct", 24).put("cv", 0).put("tmeLoginType", 1))
            .put("req", new JSONObject()
                .put("module", "music.login.LoginServer")
                .put("method", "Login")
                .put("param", new JSONObject().put("code", wxCode).put("strAppid", "wx48db31d50e334801")));
        HttpURLConnection conn = openQrConnection("https://u.y.qq.com/cgi-bin/musicu.fcg", "POST", "https://y.qq.com/", null, "application/json");
        int status;
        String body;
        try {
            try (OutputStream os = conn.getOutputStream()) {
                os.write(payload.toString().getBytes(StandardCharsets.UTF_8));
            }
            status = conn.getResponseCode();
            body = new String(readAllBytes(status < 400 ? conn.getInputStream() : conn.getErrorStream()), StandardCharsets.UTF_8);
        } finally {
            conn.disconnect();
        }
        if (status < 200 || status >= 300) throw new IOException("微信授权已完成，但 QQ 音乐登录失败，请重试");
        JSONObject json = new JSONObject(body);
        if (json.optInt("code", -1) != 0) throw new IOException("QQ 音乐拒绝登录（" + json.optInt("code", -1) + "），请重新扫码");
        JSONObject req = json.optJSONObject("req");
        if (req == null || req.optInt("code", -1) != 0) {
            throw new IOException("微信凭证换取失败（" + (req != null ? req.optInt("code", -1) : -1) + "），请重新扫码");
        }
        Map<String, String> merged = new LinkedHashMap<>();
        JSONObject data = req.optJSONObject("data");
        if (data != null) mergeQrLoginData(data, merged, 1);
        return merged;
    }

    private static void mergeQrLoginData(JSONObject data, Map<String, String> out, int defaultLoginType) {
        String musicKey = data.optString("musickey", "").trim();
        if (!musicKey.isEmpty()) {
            out.put("musickey", musicKey);
            out.put("qm_keyst", musicKey);
            out.put("qqmusic_key", musicKey);
        }
        String exactId = data.optString("str_musicid", "").trim();
        if (!exactId.isEmpty() && !"0".equals(exactId)) {
            out.put("str_musicid", exactId);
            out.put("uin", exactId);
            out.put("qqmusic_uin", exactId);
        } else {
            long numId = data.optLong("musicid", 0L);
            if (numId > 0) {
                String s = String.valueOf(numId);
                out.put("str_musicid", s);
                out.put("uin", s);
                out.put("qqmusic_uin", s);
            }
        }
        int loginType = data.optInt("loginType", defaultLoginType);
        out.put("music_login_type", String.valueOf(loginType));
        out.put("tmeLoginType", String.valueOf(loginType));
        out.put("login_type", String.valueOf(loginType));
        if (loginType == 1) {
            String uid = out.get("uin");
            if (uid != null && !uid.isEmpty()) {
                out.put("wxuin", uid.startsWith("o") ? uid : ("o" + uid));
            }
        }
        String[] extraKeys = {"encryptUin", "openid", "unionid", "refresh_token", "refresh_key", "musickeyCreateTime", "keyExpiresIn", "nick", "logo"};
        for (String k : extraKeys) {
            String v = data.optString(k, "").trim();
            if (!v.isEmpty() && !"0".equals(v)) out.put(k, v);
        }
        if (loginType == 1 && out.containsKey("openid")) {
            out.put("wxopenid", out.get("openid"));
        }
        if (out.containsKey("encryptUin")) {
            out.put("euin", out.get("encryptUin"));
        }
    }

    // MARK: - SMS Login (QIMEI + Android musicu LoginServer)

    private static final String QIMEI_RSA_DER_B64 = "MIGJAoGBAMQjGDCi61/CgnFwZB552A/sUb2poi5LSrN9HyBaSuRNkozaJYefZqNCkFFmMxKhJ/r4oka9qvY5GEF+kNfJW1kIqmotD4UuSmdwKUpUisHC/o8fJS+4JvSshquaAOfOR9ACpW58S1HriJrMYMpq28n3LoH00xsd10ZIBSZFMKsdAgMBAAE=";
    private static final String ANDROID_APP_UA = "QQMusic 14090008(android 10)";
    private static final String PREF_COLLECTION_DEVICE = "collection_device_v1";
    private static final Set<Integer> EXPIRED_RPC_CODES = new HashSet<>(Arrays.asList(1000, 4000, 104400, 104401));
    private static final Map<Integer, String> PHONE_PROBLEMS = new HashMap<>();
    static {
        PHONE_PROBLEMS.put(20271, "验证码错误");
        PHONE_PROBLEMS.put(20261, "登录参数错误");
        PHONE_PROBLEMS.put(20277, "账号受限，请到 QQ 音乐 App 处理");
        PHONE_PROBLEMS.put(20278, "账号受限，请到 QQ 音乐 App 处理");
        PHONE_PROBLEMS.put(20450, "账号受限，请到 QQ 音乐 App 处理");
        PHONE_PROBLEMS.put(20279, "这个账号登录的设备数已到上限，请到 QQ 音乐 App 移除设备");
        PHONE_PROBLEMS.put(100001, "验证码发送太频繁，请稍后再试");
        PHONE_PROBLEMS.put(104604, "操作太频繁，请稍后再试");
    }

    private static final class CollectionRpcException extends Exception {
        final boolean authExpired;
        final int code;
        final JSONObject data;
        CollectionRpcException(boolean authExpired, int code, JSONObject data, String message) {
            super(message);
            this.authExpired = authExpired;
            this.code = code;
            this.data = data;
        }
    }

    JSONObject sendSmsCode(String phone) throws Exception {
        String trimmed = phone == null ? "" : phone.trim();
        if (trimmed.isEmpty()) throw new IOException("请输入手机号码");
        try {
            JSONObject param = new JSONObject()
                .put("tmeAppid", "qqmusic")
                .put("areaCode", "86")
                .put("phoneNo", trimmed);
            JSONObject commOverrides = new JSONObject().put("tmeLoginMethod", 3);
            loginCall("SendPhoneAuthCode", param, commOverrides);
            return new JSONObject().put("ok", true);
        } catch (CollectionRpcException e) {
            if (e.code == 20276 && e.data != null) {
                String page = e.data.optString("securityURL", e.data.optString("securityUrl", "")).trim();
                String validated = validatedSecurityUrl(page);
                if (validated != null) {
                    return new JSONObject()
                        .put("needVerify", true)
                        .put("securityUrl", validated);
                }
            }
            throw mappedPhoneException(e);
        }
    }

    JSONObject smsLogin(String phone, String code, int otherPlatformCount) throws Exception {
        String trimmedPhone = phone == null ? "" : phone.trim();
        String trimmedCode = code == null ? "" : code.trim();
        if (trimmedPhone.isEmpty() || trimmedCode.isEmpty()) throw new IOException("请输入手机号和验证码");
        JSONObject data;
        try {
            JSONObject param = new JSONObject()
                .put("phoneNo", trimmedPhone)
                .put("code", trimmedCode)
                .put("loginMode", 1);
            JSONObject commOverrides = new JSONObject()
                .put("tmeLoginMethod", 3)
                .put("tmeLoginType", 0);
            data = loginCall("Login", param, commOverrides);
        } catch (CollectionRpcException e) {
            throw mappedPhoneException(e);
        }
        Map<String, String> merged = new LinkedHashMap<>();
        mergeQrLoginData(data, merged, 2);
        return completeLogin(merged, false, otherPlatformCount);
    }

    private static IOException mappedPhoneException(CollectionRpcException e) {
        if (e.authExpired) {
            return new IOException("QQ 音乐拒绝了这次请求，请核对手机号和验证码（" + e.code + "）");
        }
        if (e.code == 20276) {
            return new IOException("QQ 音乐的安全验证没有通过，请重试或改用其他登录方式（20276）");
        }
        if (e.code != 0) {
            String msg = PHONE_PROBLEMS.containsKey(e.code) ? PHONE_PROBLEMS.get(e.code) : "QQ 音乐手机号登录失败";
            return new IOException(msg + "（" + e.code + "）");
        }
        return new IOException(e.getMessage() != null ? e.getMessage() : "QQ 音乐手机号登录失败");
    }

    private static String validatedSecurityUrl(String raw) {
        if (raw == null || raw.isEmpty()) return null;
        try {
            URL u = new URL(raw);
            if (!"https".equalsIgnoreCase(u.getProtocol())) return null;
            String host = u.getHost() == null ? "" : u.getHost().toLowerCase(Locale.ROOT);
            if ("qq.com".equals(host) || host.endsWith(".qq.com")
                || "tencentmusic.com".equals(host) || host.endsWith(".tencentmusic.com")) {
                return u.toString();
            }
        } catch (Exception ignored) {}
        return null;
    }

    private synchronized JSONObject loadCollectionDevice() {
        String raw = prefs.getString(PREF_COLLECTION_DEVICE, "");
        if (raw != null && !raw.isEmpty()) {
            try {
                JSONObject dev = new JSONObject(raw);
                if (!dev.optString("openID", "").isEmpty()) return dev;
            } catch (Exception ignored) {}
        }
        SecureRandom rng = new SecureRandom();
        int[] digits = new int[15];
        for (int i = 0; i < 14; i++) digits[i] = rng.nextInt(10);
        int sum = 0;
        for (int i = 0; i < 14; i++) {
            int v = (i % 2 == 0) ? digits[i] : (digits[i] * 2);
            sum += v > 9 ? (v - 9) : v;
        }
        digits[14] = (10 - (sum % 10)) % 10;
        StringBuilder imei = new StringBuilder(15);
        for (int d : digits) imei.append(d);

        JSONObject dev = new JSONObject();
        try {
            dev.put("openID", randomHex(rng, 32));
            dev.put("androidID", randomHex(rng, 16));
            dev.put("fingerprint", "xiaomi/iarim/sagit:10/eomam.200122.001/" + (1000000 + rng.nextInt(9000000)) + ":user/release-keys");
            dev.put("imei", imei.toString());
            dev.put("kernel", "Linux 5.4.0-54-generic-" + randomHex(rng, 8) + " (android-build@google.com)");
        } catch (Exception ignored) {}
        saveCollectionDevice(dev);
        return dev;
    }

    private synchronized void saveCollectionDevice(JSONObject dev) {
        prefs.edit().putString(PREF_COLLECTION_DEVICE, dev.toString()).apply();
    }

    private JSONObject readyCollectionDevice() throws Exception {
        JSONObject dev = loadCollectionDevice();
        long nowMs = System.currentTimeMillis();
        if (dev.optString("qimei", "").isEmpty() || dev.optLong("qimeiExpiry", 0L) <= nowMs) {
            fetchQIMEI(dev, nowMs, true);
        }
        if (dev.optString("sid", "").isEmpty()) {
            JSONObject param = new JSONObject()
                .put("uid", dev.optString("uid", ""))
                .put("vkey", 0)
                .put("caller", 0);
            JSONObject data = collectionRPC(dev, "music.getSession.session", "GetSession", param, null);
            JSONObject info = data.optJSONObject("session");
            String uid = info != null ? info.optString("uid", "") : "";
            String sid = info != null ? info.optString("sid", "") : "";
            if (uid.isEmpty() || sid.isEmpty()) throw new IOException("QQ 音乐设备会话初始化失败");
            dev.put("uid", uid);
            dev.put("sid", sid);
            saveCollectionDevice(dev);
        }
        return dev;
    }

    private void fetchQIMEI(JSONObject dev, long dateMs, boolean retryOnSkew) throws Exception {
        SecureRandom rng = new SecureRandom();
        long ts = dateMs / 1000L;
        String appKey = "0AND0HD6FE4HY80F";
        String key = randomHex(rng, 16);
        String nonce = randomHex(rng, 16);
        String extra = "{\"appKey\":\"" + appKey + "\"}";

        SimpleDateFormat monthFmt = new SimpleDateFormat("yyyy-MM", Locale.US);
        monthFmt.setTimeZone(TimeZone.getTimeZone("UTC"));
        String month = monthFmt.format(new Date(dateMs));
        String beaconDate = month + "-01" + (100000 + rng.nextInt(900000)) + "." + (100000000 + rng.nextInt(900000000));
        Set<Integer> dated = new HashSet<>(Arrays.asList(1, 2, 13, 14, 17, 18, 21, 22, 25, 26, 29, 30, 33, 34, 37, 38));
        StringBuilder beacon = new StringBuilder();
        for (int i = 1; i <= 40; i++) {
            String val;
            if (i == 3) val = "0000000000000000";
            else if (i == 4) val = randomHex(rng, 16).replace('0', '1');
            else if (dated.contains(i)) val = beaconDate;
            else val = String.valueOf(rng.nextInt(10000));
            beacon.append('k').append(i).append(':').append(val).append(';');
        }
        SimpleDateFormat uptimeFmt = new SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US);
        uptimeFmt.setTimeZone(TimeZone.getTimeZone("UTC"));
        String uptime = uptimeFmt.format(new Date(dateMs - (long) rng.nextInt(14401) * 1000L));

        String reserved = new JSONObject()
            .put("harmony", "0")
            .put("clone", "0")
            .put("containe", "")
            .put("oz", "UhYmelwouA+V2nPWbOvLTgN2/m8jwGB+yUB5v9tysQg=")
            .put("oo", "Xecjt+9S1+f8Pz2VLSxgpw==")
            .put("kelong", "0")
            .put("uptimes", uptime)
            .put("multiUser", "0")
            .put("bod", "Xiaomi")
            .put("dv", "sagit")
            .put("firstLevel", "")
            .put("manufact", "Xiaomi")
            .put("name", "MI 6")
            .put("host", "se.infra")
            .put("kernel", dev.optString("kernel", ""))
            .toString();

        String payload = new JSONObject()
            .put("androidId", dev.optString("androidID", ""))
            .put("platformId", 1)
            .put("appKey", appKey)
            .put("appVersion", "14.9.0.8")
            .put("beaconIdSrc", beacon.toString())
            .put("brand", "Xiaomi")
            .put("channelId", "10003505")
            .put("cid", "")
            .put("imei", dev.optString("imei", ""))
            .put("imsi", "")
            .put("mac", "")
            .put("model", "MI 6")
            .put("networkType", "unknown")
            .put("oaid", "")
            .put("osVersion", "Android 10,level 29")
            .put("qimei", "")
            .put("qimei36", "")
            .put("sdkVersion", "1.2.13.6")
            .put("targetSdkVersion", "33")
            .put("audit", "")
            .put("userId", "{}")
            .put("packageId", "com.tencent.qqmusic")
            .put("deviceType", "Phone")
            .put("sdkName", "")
            .put("reserved", reserved)
            .toString();

        String wrappedKey = rsaEncryptPkcs1Base64(key.getBytes(StandardCharsets.UTF_8), QIMEI_RSA_DER_B64);
        String params = aes128CbcEncryptBase64(payload.getBytes(StandardCharsets.UTF_8), key, key);
        JSONObject reqBody = new JSONObject()
            .put("app", 0)
            .put("os", 1)
            .put("qimeiParams", new JSONObject()
                .put("key", wrappedKey)
                .put("params", params)
                .put("time", String.valueOf(ts))
                .put("nonce", nonce)
                .put("sign", md5Hex(wrappedKey + params + String.valueOf(ts * 1000L) + nonce + "ZdJqM15EeO2zWc08" + extra))
                .put("extra", extra));

        HttpURLConnection conn = (HttpURLConnection) new URL("https://api.tencentmusic.com/tme/trpc/proxy").openConnection();
        conn.setInstanceFollowRedirects(false);
        conn.setRequestMethod("POST");
        conn.setConnectTimeout(15000);
        conn.setReadTimeout(20000);
        conn.setDoOutput(true);
        conn.setRequestProperty("Content-Type", "application/json");
        conn.setRequestProperty("method", "GetQimei");
        conn.setRequestProperty("service", "trpc.tme_datasvr.qimeiproxy.QimeiProxy");
        conn.setRequestProperty("appid", "qimei_qq_android");
        conn.setRequestProperty("sign", md5Hex("qimei_qq_androidpzAuCmaFAaFaHrdakPjLIEqKrGnSOOvH" + ts));
        conn.setRequestProperty("User-Agent", "QQMusic");
        conn.setRequestProperty("timestamp", String.valueOf(ts));

        int status;
        String respText;
        String dateHeader;
        try {
            try (OutputStream os = conn.getOutputStream()) {
                os.write(reqBody.toString().getBytes(StandardCharsets.UTF_8));
            }
            status = conn.getResponseCode();
            dateHeader = conn.getHeaderField("Date");
            respText = new String(readAllBytes(status < 400 ? conn.getInputStream() : conn.getErrorStream()), StandardCharsets.UTF_8);
        } finally {
            conn.disconnect();
        }
        JSONObject outer = null;
        try { outer = new JSONObject(respText); } catch (Exception ignored) {}
        JSONObject inner = null;
        if (outer != null) {
            Object rawInner = outer.opt("data");
            if (rawInner instanceof String) {
                try { inner = new JSONObject((String) rawInner); } catch (Exception ignored) {}
            } else if (rawInner instanceof JSONObject) {
                inner = (JSONObject) rawInner;
            }
        }
        JSONObject data = inner != null ? inner.optJSONObject("data") : null;
        String q16 = data != null ? data.optString("q16", "") : "";
        String q36 = data != null ? data.optString("q36", "") : "";
        if (status != 200 || q16.isEmpty() || q36.isEmpty()) {
            if (retryOnSkew && dateHeader != null && !dateHeader.isEmpty()) {
                long serverMs = parseHttpDateMs(dateHeader);
                if (serverMs > 0 && Math.abs(serverMs - dateMs) > 300_000L) {
                    fetchQIMEI(dev, serverMs, false);
                    return;
                }
            }
            throw new IOException("QQ 音乐设备验证失败");
        }
        dev.put("qimei", q16);
        dev.put("qimei36", q36);
        dev.put("qimeiExpiry", System.currentTimeMillis() + 86_400_000L);
        saveCollectionDevice(dev);
    }

    private JSONObject loginCall(String method, JSONObject param, JSONObject commOverrides) throws Exception {
        JSONObject dev = readyCollectionDevice();
        return collectionRPC(dev, "music.login.LoginServer", method, param, commOverrides);
    }

    private JSONObject collectionRPC(JSONObject dev, String module, String method, JSONObject param, JSONObject commOverrides) throws Exception {
        return collectionRPC(dev, module, method, param, commOverrides, null);
    }

    private JSONObject collectionRPC(JSONObject dev, String module, String method, JSONObject param, JSONObject commOverrides, String cookieHeader) throws Exception {
        JSONObject comm = new JSONObject()
            .put("ct", 11)
            .put("cv", 14090008)
            .put("v", 14090008)
            .put("chid", "10003505")
            .put("tmeAppID", "qqmusic")
            .put("QIMEI", dev.optString("qimei", ""))
            .put("QIMEI36", dev.optString("qimei36", ""))
            .put("OpenUDID", dev.optString("openID", ""))
            .put("udid", dev.optString("openID", ""))
            .put("OpenUDID2", dev.optString("openID", ""))
            .put("aid", dev.optString("androidID", ""))
            .put("os_ver", "10")
            .put("phonetype", "MI 6")
            .put("devicelevel", "29")
            .put("newdevicelevel", "29")
            .put("rom", dev.optString("fingerprint", ""));
        if (!dev.optString("uid", "").isEmpty()) comm.put("uid", dev.optString("uid"));
        if (!dev.optString("sid", "").isEmpty()) comm.put("sid", dev.optString("sid"));
        if (commOverrides != null) {
            Iterator<String> it = commOverrides.keys();
            while (it.hasNext()) {
                String k = it.next();
                comm.put(k, commOverrides.get(k));
            }
        }
        JSONObject reqBody = new JSONObject()
            .put("comm", comm)
            .put("req_0", new JSONObject()
                .put("module", module)
                .put("method", method)
                .put("param", param));

        HttpURLConnection conn = (HttpURLConnection) new URL("https://u.y.qq.com/cgi-bin/musicu.fcg").openConnection();
        conn.setInstanceFollowRedirects(false);
        conn.setRequestMethod("POST");
        conn.setConnectTimeout(15000);
        conn.setReadTimeout(25000);
        conn.setDoOutput(true);
        conn.setRequestProperty("Content-Type", "application/json");
        conn.setRequestProperty("User-Agent", ANDROID_APP_UA);
        if (cookieHeader != null && !cookieHeader.isEmpty()) {
            conn.setRequestProperty("Cookie", cookieHeader);
        }
        int status;
        String respText;
        try {
            try (OutputStream os = conn.getOutputStream()) {
                os.write(reqBody.toString().getBytes(StandardCharsets.UTF_8));
            }
            status = conn.getResponseCode();
            respText = new String(readAllBytes(status < 400 ? conn.getInputStream() : conn.getErrorStream()), StandardCharsets.UTF_8);
        } finally {
            conn.disconnect();
        }
        if (status < 200 || status >= 300) {
            throw new CollectionRpcException(false, status, null, "HTTP " + status);
        }
        JSONObject json;
        try { json = new JSONObject(respText); } catch (Exception e) {
            throw new CollectionRpcException(false, -1, null, "QQ Music " + method);
        }
        if (!json.has("code") || !(json.optJSONObject("req_0") != null)) {
            throw new CollectionRpcException(false, -1, null, "QQ Music " + method);
        }
        JSONObject block = json.getJSONObject("req_0");
        JSONObject blockData = block.optJSONObject("data");
        int[] codes = block.has("subcode")
            ? new int[]{json.optInt("code", -1), block.optInt("code", -1), block.optInt("subcode", -1)}
            : new int[]{json.optInt("code", -1), block.optInt("code", -1)};
        for (int c : codes) {
            if (EXPIRED_RPC_CODES.contains(c)) {
                throw new CollectionRpcException(true, c, blockData, "QQ 音乐登录已过期，请重新登录");
            }
            if (c != 0) {
                throw new CollectionRpcException(false, c, blockData, "QQ 音乐 " + method + " 失败（" + c + "）");
            }
        }
        if (blockData == null) {
            throw new CollectionRpcException(false, -1, null, "QQ Music " + method);
        }
        return blockData;
    }

    private static String randomHex(SecureRandom rng, int len) {
        String chars = "0123456789abcdef";
        StringBuilder sb = new StringBuilder(len);
        for (int i = 0; i < len; i++) sb.append(chars.charAt(rng.nextInt(16)));
        return sb.toString();
    }

    private static String md5Hex(String text) throws Exception {
        byte[] d = MessageDigest.getInstance("MD5").digest(text.getBytes(StandardCharsets.UTF_8));
        StringBuilder sb = new StringBuilder(32);
        for (byte b : d) sb.append(String.format(Locale.US, "%02x", b));
        return sb.toString();
    }

    private static String rsaEncryptPkcs1Base64(byte[] data, String pkcs1DerB64) throws Exception {
        byte[] pkcs1 = Base64.decode(pkcs1DerB64, Base64.DEFAULT);
        byte[] algId = new byte[]{0x30, 0x0d, 0x06, 0x09, 0x2a, (byte) 0x86, 0x48, (byte) 0x86, (byte) 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00};
        byte[] bsLen = derEncodeLength(pkcs1.length + 1);
        byte[] bitString = new byte[1 + bsLen.length + 1 + pkcs1.length];
        bitString[0] = 0x03;
        System.arraycopy(bsLen, 0, bitString, 1, bsLen.length);
        bitString[1 + bsLen.length] = 0x00;
        System.arraycopy(pkcs1, 0, bitString, 2 + bsLen.length, pkcs1.length);

        int innerLen = algId.length + bitString.length;
        byte[] seqLen = derEncodeLength(innerLen);
        byte[] spki = new byte[1 + seqLen.length + innerLen];
        spki[0] = 0x30;
        System.arraycopy(seqLen, 0, spki, 1, seqLen.length);
        System.arraycopy(algId, 0, spki, 1 + seqLen.length, algId.length);
        System.arraycopy(bitString, 0, spki, 1 + seqLen.length + algId.length, bitString.length);

        PublicKey pub = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(spki));
        Cipher c = Cipher.getInstance("RSA/ECB/PKCS1Padding");
        c.init(Cipher.ENCRYPT_MODE, pub);
        return Base64.encodeToString(c.doFinal(data), Base64.NO_WRAP);
    }

    private static byte[] derEncodeLength(int len) {
        if (len < 128) return new byte[]{(byte) len};
        if (len < 256) return new byte[]{(byte) 0x81, (byte) len};
        return new byte[]{(byte) 0x82, (byte) ((len >> 8) & 0xff), (byte) (len & 0xff)};
    }

    private static String aes128CbcEncryptBase64(byte[] data, String keyStr, String ivStr) throws Exception {
        SecretKeySpec key = new SecretKeySpec(keyStr.getBytes(StandardCharsets.UTF_8), "AES");
        IvParameterSpec iv = new IvParameterSpec(ivStr.getBytes(StandardCharsets.UTF_8));
        Cipher c = Cipher.getInstance("AES/CBC/PKCS5Padding");
        c.init(Cipher.ENCRYPT_MODE, key, iv);
        return Base64.encodeToString(c.doFinal(data), Base64.NO_WRAP);
    }

    private static long parseHttpDateMs(String header) {
        for (String fmt : new String[]{"EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"}) {
            try {
                SimpleDateFormat sdf = new SimpleDateFormat(fmt, Locale.US);
                sdf.setTimeZone(TimeZone.getTimeZone("UTC"));
                Date d = sdf.parse(header);
                if (d != null) return d.getTime();
            } catch (Exception ignored) {}
        }
        return -1L;
    }

    private HttpURLConnection openQrConnection(String urlStr, String method, String referer, String cookie, String contentType) throws IOException {
        HttpURLConnection conn = (HttpURLConnection) new URL(urlStr).openConnection();
        conn.setInstanceFollowRedirects(false);
        conn.setRequestMethod(method);
        conn.setConnectTimeout(15000);
        conn.setReadTimeout(20000);
        conn.setRequestProperty("User-Agent", API_UA);
        if (referer != null && !referer.isEmpty()) conn.setRequestProperty("Referer", referer);
        if (cookie != null && !cookie.isEmpty()) conn.setRequestProperty("Cookie", cookie);
        if (contentType != null && !contentType.isEmpty()) {
            conn.setRequestProperty("Content-Type", contentType);
            conn.setDoOutput(true);
        }
        return conn;
    }

    private void collectQrCookies(HttpURLConnection conn, URL url) {
        Map<String, List<String>> headers = conn.getHeaderFields();
        if (headers == null) return;
        for (Map.Entry<String, List<String>> entry : headers.entrySet()) {
            if (entry.getKey() == null || !"set-cookie".equalsIgnoreCase(entry.getKey())) continue;
            if (entry.getValue() == null) continue;
            for (String raw : entry.getValue()) {
                if (raw == null || raw.isEmpty()) continue;
                String[] segs = raw.split(";");
                if (segs.length == 0) continue;
                int eq = segs[0].indexOf('=');
                if (eq <= 0) continue;
                String name = segs[0].substring(0, eq).trim();
                String value = segs[0].substring(eq + 1).trim();
                String domain = url.getHost().toLowerCase(Locale.ROOT);
                String path = "/";
                boolean secure = false;
                boolean expired = false;
                for (int i = 1; i < segs.length; i++) {
                    String s = segs[i].trim();
                    int idx = s.indexOf('=');
                    String ak = (idx > 0 ? s.substring(0, idx) : s).trim().toLowerCase(Locale.ROOT);
                    String av = idx > 0 ? s.substring(idx + 1).trim() : "";
                    if ("domain".equals(ak) && !av.isEmpty()) domain = av.toLowerCase(Locale.ROOT);
                    else if ("path".equals(ak) && !av.isEmpty()) path = av;
                    else if ("secure".equals(ak)) secure = true;
                    else if ("max-age".equals(ak)) {
                        try { if (Long.parseLong(av) <= 0) expired = true; } catch (Exception ignored) {}
                    }
                }
                synchronized (qrHandshakeCookies) {
                    Iterator<QrCookie> it = qrHandshakeCookies.iterator();
                    while (it.hasNext()) {
                        QrCookie c = it.next();
                        if (c.name.equals(name) && c.domain.equals(domain) && c.path.equals(path)) it.remove();
                    }
                    if (!expired && !value.isEmpty()) {
                        qrHandshakeCookies.add(new QrCookie(name, value, domain, path, secure));
                    }
                }
                if (!expired && !value.isEmpty()) {
                    qrCookies.put(name, value);
                }
            }
        }
    }

    private List<QrCookie> matchingQrCookies(URL url) {
        String host = url.getHost().toLowerCase(Locale.ROOT);
        String path = url.getPath() == null || url.getPath().isEmpty() ? "/" : url.getPath();
        boolean isHttps = "https".equalsIgnoreCase(url.getProtocol());
        List<QrCookie> out = new ArrayList<>();
        synchronized (qrHandshakeCookies) {
            for (QrCookie c : qrHandshakeCookies) {
                String bare = c.domain.startsWith(".") ? c.domain.substring(1) : c.domain;
                boolean hostOk = host.equals(bare) || (c.domain.startsWith(".") && host.endsWith("." + bare));
                boolean pathOk = path.equals(c.path) || (path.startsWith(c.path) && (c.path.endsWith("/") || path.substring(c.path.length()).startsWith("/")));
                if (hostOk && pathOk && (!c.secure || isHttps)) {
                    out.add(c);
                }
            }
        }
        out.sort((a, b) -> Integer.compare(b.path.length(), a.path.length()));
        return out;
    }

    private String qrHandshakeCookieHeader(URL url, boolean includeQrSig) {
        StringBuilder sb = new StringBuilder();
        for (QrCookie c : matchingQrCookies(url)) {
            if (includeQrSig && "qrsig".equals(c.name)) continue;
            if (sb.length() > 0) sb.append("; ");
            sb.append(c.name).append('=').append(c.value);
        }
        if (includeQrSig && qrSig != null && !qrSig.isEmpty()) {
            if (sb.length() > 0) sb.append("; ");
            sb.append("qrsig=").append(qrSig);
        }
        return sb.toString();
    }

    private static boolean isQqHost(URL url) {
        if (!"https".equalsIgnoreCase(url.getProtocol())) return false;
        String host = url.getHost().toLowerCase(Locale.ROOT);
        return "qq.com".equals(host) || host.endsWith(".qq.com");
    }

    private static List<String> parsePtui(String text) {
        List<String> out = new ArrayList<>();
        int open = text.indexOf('(');
        int close = text.lastIndexOf(')');
        if (open < 0 || close <= open) return out;
        String inner = text.substring(open + 1, close);
        Matcher m = Pattern.compile("'((?:\\\\.|[^'\\\\])*)'|\"((?:\\\\.|[^\"\\\\])*)\"").matcher(inner);
        while (m.find()) {
            String raw = m.group(1) != null ? m.group(1) : m.group(2);
            if (raw != null) {
                out.add(raw.replace("\\'", "'").replace("\\\"", "\"").replace("\\\\", "\\"));
            }
        }
        return out;
    }

    private static String extractQueryParam(String query, String key) {
        if (query == null || query.isEmpty()) return null;
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            if (eq <= 0) continue;
            if (key.equals(pair.substring(0, eq))) {
                try { return URLDecoder.decode(pair.substring(eq + 1), "UTF-8"); } catch (Exception e) { return pair.substring(eq + 1); }
            }
        }
        return null;
    }

    private static byte[] readAllBytes(InputStream is) throws IOException {
        if (is == null) return new byte[0];
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = is.read(buf)) >= 0) bos.write(buf, 0, n);
        return bos.toByteArray();
    }

    private static int hash33(String t) {
        double e = 0.0;
        for (int i = 0; i < t.length(); i++) {
            e = e + (double) toInt32Shift(e) + (double) t.charAt(i);
        }
        return toInt32(e) & 0x7FFFFFFF;
    }

    private static int hash5381(String t) {
        double e = 5381.0;
        for (int i = 0; i < t.length(); i++) {
            e = e + (double) toInt32Shift(e) + (double) t.charAt(i);
        }
        return toInt32(e) & 0x7FFFFFFF;
    }

    private static int toInt32Shift(double d) {
        long u = toUInt32(d);
        return (int) ((u * 32L) & 0xFFFFFFFFL);
    }

    private static int toInt32(double d) {
        return (int) (toUInt32(d) & 0xFFFFFFFFL);
    }

    private static long toUInt32(double d) {
        double r = d % 4294967296.0;
        if (r < 0) r += 4294967296.0;
        return (long) r;
    }
}

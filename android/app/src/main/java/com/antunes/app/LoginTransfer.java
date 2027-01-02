package com.antunes.app;

import android.content.Context;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * 剪贴板登录数据搬运。与 iOS 的 LoginTransferService 共用同一份交换格式：
 * {@code {"format":"antunes-login","version":1,"accounts":[...]}}，
 * 另外兼容 Coda 导出的 {@code {"format":"coda-login","version":1,...}}。
 * 导入先整包校验再按平台写入，已存在的账号跳过，不碰当前登录会话。
 */
final class LoginTransfer {
    static final String FORMAT = "antunes-login";
    static final String CODA_FORMAT = "coda-login";
    static final int VERSION = 1;
    static final int MAX_ACCOUNTS = 100;
    static final int MAX_BYTES = 5_000_000;
    static final int MAX_SLOTS = 5;

    static final String EMPTY = "没有可导出的登录数据，请先登录账号。";
    static final String INVALID = "剪贴板中没有有效的 Antunes 登录数据，或数据版本不受支持。";
    static final String LIMIT = "最多保存十个账号，请先移除一个";

    private static final Set<String> PLATFORMS = Compat.setOf("netease", "qq", "kugou", "qishui", "bodian", "spotify", "applemusic");
    private static final String[] QQ_CREDENTIAL_KEYS =
            {"qm_keyst", "qqmusic_key", "p_skey", "skey", "wxrefresh_token"};

    private LoginTransfer() {}

    private static final class Item {
        String platform;
        String userID;
        String nickname;
        String avatarURL;
        String vipBadge;
        JSONObject credentials;

        /** 与三个存储一致的账号键：netease 用 id，其余用 uin/userID。 */
        String id() { return prefix(platform) + ":" + userID; }
    }

    // MARK: - Export

    static String exportJson(Context ctx) throws Exception {
        JSONArray accounts = new JSONArray();

        JSONArray ne = MusicApi.shared(ctx).savedLoginRecords();
        for (int i = 0; i < ne.length(); i++) {
            JSONObject row = ne.optJSONObject(i);
            JSONObject auth = row == null ? null : row.optJSONObject("auth");
            if (row == null || auth == null) continue;
            JSONObject out = exportRow("netease", String.valueOf(row.optLong("id")),
                    row.optString("nickname", ""), row.optString("avatarUrl", ""));
            if (row.optInt("vipType", 0) > 0) out.put("vipBadge", "会员");
            out.put("credentials", auth);
            accounts.put(out);
        }

        JSONArray qq = QQMusicAuth.shared(ctx).savedLoginRecords();
        for (int i = 0; i < qq.length(); i++) {
            JSONObject row = qq.optJSONObject(i);
            JSONObject cookies = row == null ? null : row.optJSONObject("cookies");
            if (row == null || cookies == null) continue;
            JSONObject out = exportRow("qq", row.optString("uin", ""),
                    row.optString("nickname", ""), row.optString("avatarUrl", ""));
            String badge = row.optString("vipBadge", "");
            if (!badge.isEmpty()) out.put("vipBadge", badge);
            out.put("credentials", cookies);
            accounts.put(out);
        }

        JSONArray extra = ExtraPlatformAuth.shared(ctx).savedLoginRecords();
        for (int i = 0; i < extra.length(); i++) {
            JSONObject row = extra.optJSONObject(i);
            JSONObject credentials = row == null ? null : row.optJSONObject("credentials");
            String platform = row == null ? "" : row.optString("platform", "");
            if (row == null || credentials == null || !PLATFORMS.contains(platform)) continue;
            JSONObject out = exportRow(platform, row.optString("userId", ""),
                    row.optString("nickname", ""), row.optString("avatarUrl", ""));
            String badge = row.optString("vipBadge", "");
            if (!badge.isEmpty()) out.put("vipBadge", badge);
            out.put("credentials", credentials);
            accounts.put(out);
        }

        if (accounts.length() == 0) throw new IOException(EMPTY);
        return new JSONObject().put("format", FORMAT).put("version", VERSION)
                .put("accounts", accounts).toString();
    }

    private static JSONObject exportRow(String platform, String userID, String nickname, String avatarURL)
            throws JSONException {
        JSONObject out = new JSONObject().put("platform", platform).put("userID", userID)
                .put("nickname", nickname);
        if (avatarURL != null && !avatarURL.isEmpty()) out.put("avatarURL", avatarURL);
        return out;
    }

    // MARK: - Import

    /** 校验整包后按平台写入；返回新增条数。 */
    static int importJson(Context ctx, String text) throws Exception {
        List<Item> items = parse(text);

        // 先算导入后的总槽位数：existing 上的 add 会把新账号也算进去，写之前就判上限，避免半截写入。
        Set<String> existing = existingIDs(ctx);
        for (Item item : items) existing.add(item.id());
        if (existing.size() > MAX_SLOTS) throw new IOException(LIMIT);

        JSONArray neRows = new JSONArray(), qqRows = new JSONArray(), extraRows = new JSONArray();
        for (Item item : items) {
            JSONObject rec;
            switch (item.platform) {
                case "netease":
                    rec = new JSONObject().put("id", Long.parseLong(item.userID))
                            .put("nickname", item.nickname)
                            .put("avatarUrl", item.avatarURL == null ? "" : item.avatarURL)
                            .put("auth", item.credentials);
                    neRows.put(rec);
                    break;
                case "qq":
                    rec = new JSONObject().put("uin", item.userID)
                            .put("nickname", item.nickname)
                            .put("vipBadge", item.vipBadge == null ? "" : item.vipBadge)
                            .put("avatarUrl", item.avatarURL == null ? "" : item.avatarURL)
                            .put("cookies", item.credentials);
                    qqRows.put(rec);
                    break;
                default:
                    rec = new JSONObject().put("id", item.id())
                            .put("platform", item.platform)
                            .put("userId", item.userID)
                            .put("nickname", item.nickname)
                            .put("avatarUrl", item.avatarURL == null ? "" : item.avatarURL)
                            .put("vipBadge", item.vipBadge == null ? "" : item.vipBadge)
                            .put("credentials", item.credentials);
                    extraRows.put(rec);
                    break;
            }
        }

        int imported = 0;
        imported += MusicApi.shared(ctx).importLoginRecords(neRows);
        imported += QQMusicAuth.shared(ctx).importLoginRecords(qqRows);
        imported += ExtraPlatformAuth.shared(ctx).importLoginRecords(extraRows);
        return imported;
    }

    private static List<Item> parse(String text) throws IOException {
        if (text == null) throw new IOException(INVALID);
        if (text.getBytes(StandardCharsets.UTF_8).length > MAX_BYTES) throw new IOException(INVALID);
        JSONObject root;
        try {
            root = new JSONObject(text);
        } catch (JSONException e) {
            throw new IOException(INVALID);
        }
        String format = str(root, "format");
        boolean coda = CODA_FORMAT.equals(format);
        if (!coda && !FORMAT.equals(format)) throw new IOException(INVALID);
        if (root.optInt("version", 0) != VERSION) throw new IOException(INVALID);
        JSONArray rows = root.optJSONArray("accounts");
        if (rows == null || rows.length() == 0 || rows.length() > MAX_ACCOUNTS) throw new IOException(INVALID);

        List<Item> items = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null || !row.has("nickname")) throw new IOException(INVALID);
            Item item = new Item();
            item.platform = str(row, coda ? "provider" : "platform");
            if (!PLATFORMS.contains(item.platform)) throw new IOException(INVALID);
            item.userID = str(row, "userID").trim();
            item.nickname = str(row, "nickname");
            item.avatarURL = str(row, "avatarURL");
            item.vipBadge = str(row, "vipBadge");
            item.credentials = row.optJSONObject("credentials");
            if (item.credentials == null || item.credentials.length() == 0) throw new IOException(INVALID);

            // antunes-login 用 ne/qq/kg/qs/bd 前缀，coda-login 用平台名；带 id 时必须对得上。
            String id = str(row, "id");
            if (coda && id.isEmpty()) throw new IOException(INVALID);
            if (coda) {
                if (!id.equals(item.platform + ":" + item.userID)) throw new IOException(INVALID);
            } else if (!id.isEmpty() && !id.equals(prefix(item.platform) + ":" + item.userID)) {
                throw new IOException(INVALID);
            }

            if (!valid(item)) throw new IOException(INVALID);
            if (!seen.add(item.id())) throw new IOException(INVALID);
            items.add(item);
        }
        return items;
    }

    private static boolean valid(Item item) {
        if (item.userID.isEmpty() || "0".equals(item.userID)) return false;
        switch (item.platform) {
            case "netease": {
                long uid;
                try {
                    uid = Long.parseLong(item.userID);
                } catch (NumberFormatException e) {
                    return false;
                }
                if (uid <= 0) return false;
                item.userID = String.valueOf(uid);
                return !str(item.credentials, "MUSIC_U").isEmpty();
            }
            case "qq": {
                String uin = present(item.credentials, "uin") ? str(item.credentials, "uin")
                        : str(item.credentials, "p_uin");
                if (!uin.isEmpty() && !uin.equals(item.userID)) return false;
                for (String key : QQ_CREDENTIAL_KEYS) if (!str(item.credentials, key).isEmpty()) return true;
                return false;
            }
            default:
                return extractUserID(item.platform, item.credentials).equals(item.userID);
        }
    }

    /**
     * 三个 extra 平台从凭证里解析 userID 的既有规则（与 iOS ExtraPlatformAuthStore
     * .extractUserID 逐条对应）：酷狗/波点取数字，汽水取首个非空字段并去空白。
     */
    static String extractUserID(String platform, JSONObject credentials) {
        switch (platform) {
            case "kugou":
                return digitsOnly(present(credentials, "userid")
                        ? str(credentials, "userid") : str(credentials, "user_id"));
            case "qishui":
                return firstNonEmpty(present(credentials, "user_id") ? str(credentials, "user_id") : "",
                        str(credentials, "userid"), str(credentials, "uid"));
            case "bodian":
                return digitsOnly(present(credentials, "userid")
                        ? str(credentials, "userid") : str(credentials, "uid"));
            default:
                return "";
        }
    }

    private static Set<String> existingIDs(Context ctx) throws Exception {
        Set<String> ids = new HashSet<>();
        JSONArray ne = MusicApi.shared(ctx).savedLoginRecords();
        for (int i = 0; i < ne.length(); i++) {
            JSONObject row = ne.optJSONObject(i);
            if (row != null) ids.add("ne:" + row.optLong("id"));
        }
        JSONArray qq = QQMusicAuth.shared(ctx).savedLoginRecords();
        for (int i = 0; i < qq.length(); i++) {
            JSONObject row = qq.optJSONObject(i);
            if (row != null && !row.optString("uin", "").isEmpty()) ids.add("qq:" + row.optString("uin"));
        }
        JSONArray extra = ExtraPlatformAuth.shared(ctx).savedLoginRecords();
        for (int i = 0; i < extra.length(); i++) {
            JSONObject row = extra.optJSONObject(i);
            if (row != null && !row.optString("id", "").isEmpty()) ids.add(row.optString("id"));
        }
        return ids;
    }

    // MARK: - Helpers

    static String prefix(String platform) {
        switch (platform) {
            case "netease": return "ne";
            case "qq": return "qq";
            case "kugou": return "kg";
            case "qishui": return "qs";
            case "bodian": return "bd";
            default: return "";
        }
    }

    private static boolean present(JSONObject obj, String key) {
        return obj != null && obj.has(key) && obj.opt(key) != null && obj.opt(key) != JSONObject.NULL;
    }

    private static String str(JSONObject obj, String key) {
        if (!present(obj, key)) return "";
        return String.valueOf(obj.opt(key));
    }

    private static String firstNonEmpty(String... values) {
        for (String value : values) if (value != null && !value.trim().isEmpty()) return value.trim();
        return "";
    }

    private static String digitsOnly(String value) {
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < value.length(); i++) if (Character.isDigit(value.charAt(i))) out.append(value.charAt(i));
        return out.toString();
    }
}

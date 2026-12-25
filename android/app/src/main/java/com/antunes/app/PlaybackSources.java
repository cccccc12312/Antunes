package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import org.json.JSONArray;
import org.json.JSONObject;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.text.Normalizer;
import java.util.ArrayList;
import java.util.Locale;
import java.util.Set;

final class PlaybackSources {
    private final SharedPreferences prefs;
    /// 播放来源跟着账号走：MainActivity 在启动/切号时把当前账号写进 scope，
    /// 每个账号各自记一份选择（selection.v3 = {scope: mode}）。
    PlaybackSources(Context context) {
        prefs = context.getSharedPreferences("playback-sources", Context.MODE_PRIVATE);
        // 自定义音源已移除：把旧版本的导入记录与全局选择一次性清掉。
        if (prefs.contains("entries") || prefs.contains("selection.v2")) {
            prefs.edit().remove("entries").remove("selection.v2").apply();
        }
    }
    void setScope(String value) { prefs.edit().putString("scope", value == null ? "" : value).apply(); }
    private String scope() { return prefs.getString("scope", ""); }

    enum Mode {
        /** 路径优先：官方 → 其他已登录平台 → 自定义音源，每层各自从高到低降档。 */
        PATH,
        /** 音质优先：按档位外层循环，每档内官方 → 账号 → 自定义，只接受实际档位不低于该档的结果。 */
        QUALITY,
        OFFICIAL, ACCOUNTS, CUSTOM;
        /** 两种「自动」模式：三层都允许，靠 load 里的顺序/档位策略区分。 */
        boolean isAuto() { return this == PATH || this == QUALITY; }
        boolean allowsOfficial() { return isAuto() || this == OFFICIAL; }
        boolean allowsAccounts() { return isAuto() || this == ACCOUNTS; }
        boolean allowsCustom() { return isAuto() || this == CUSTOM; }
    }
    record Account(String platform, String id, Boolean member, JSONObject credentials) {
        String key() { return platform + ":" + id; }
    }
    static boolean memberBadge(String value) {
        return !Compat.isBlank(value) && !Compat.setOf("非会员","普通会员","会员状态未知").contains(value.trim());
    }

    private JSONObject selection() {
        try { return new JSONObject(prefs.getString("selection.v3", "{}")); }
        catch (Exception error) { return new JSONObject(); }
    }

    Mode mode() {
        String current = scope();
        return parseMode(selection().optString(current.isEmpty() ? "default" : current, "path"));
    }
    void setOptions(JSONObject input) throws Exception {
        JSONObject map = selection();
        String current = scope();
        map.put(current.isEmpty() ? "default" : current, parseMode(input.getString("mode")).name().toLowerCase(Locale.ROOT));
        prefs.edit().putString("selection.v3", map.toString()).apply();
    }

    /// 旧持久化值（automatic / auto / 空）表示「旧的自动模式」，迁移为路径优先；未知值也按路径优先。
    static Mode parseMode(String value) {
        String key = value == null ? "" : value.trim().toUpperCase(Locale.ROOT);
        if (key.isEmpty() || key.equals("AUTOMATIC") || key.equals("AUTO")) return Mode.PATH;
        try { return Mode.valueOf(key); }
        catch (IllegalArgumentException error) { return Mode.PATH; }
    }

    JSONObject settings() throws Exception {
        return new JSONObject().put("mode", mode().name().toLowerCase(Locale.ROOT)).put("scope", scope());
    }

    static java.util.List<Account> rankedAccounts(String excluded, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        var result = new ArrayList<Account>();
        try { result.addAll(api.savedPlaybackAccounts()); } catch (Exception ignored) {}
        try { result.addAll(qqAuth.savedPlaybackAccounts()); } catch (Exception ignored) {}
        try { result.addAll(extraAuth.savedPlaybackAccounts()); } catch (Exception ignored) {}
        result.removeIf(account -> account.platform().equals(excluded));
        for (int i = 0; i < result.size(); i++) {
            var account = result.get(i);
            if (!"netease".equals(account.platform()) || account.member() != null) continue;
            try {
                JSONObject profile = api.savedPlaybackRequest(account, "/nuser/account/get", new JSONObject()).optJSONObject("profile");
                if (profile != null && account.id().equals(profile.optString("userId")))
                    result.set(i, new Account(account.platform(), account.id(), profile.optInt("vipType") > 0, account.credentials()));
            } catch (Exception ignored) {}
        }
        result.sort((a, b) -> Integer.compare(memberRank(b), memberRank(a)));
        return result;
    }

    private static int memberRank(Account account) {
        return account.member() == null ? 1 : account.member() ? 2 : 0;
    }

    static String originalPlatform(JSONObject track) {
        String platform = track.optString("platform");
        return Compat.isBlank(platform) ? (Compat.isBlank(track.optString("mid")) ? "netease" : "qq") : platform;
    }

    static boolean followsActiveOfficial(JSONObject track, Mode mode, boolean signedIn) {
        return signedIn && mode.allowsOfficial() && track.optBoolean("preferActiveOfficial");
    }

    static JSONObject matchActiveOfficial(JSONObject track, String active, long session,
                                          MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) throws Exception {
        var artists = artistNames(track);
        if (track.has("pc") || track.has("kugouCloudAudioId") || artists.isEmpty() || durationMs(track) <= 0) return null;
        String query = track.optString("name") + " " + artists.get(0);
        JSONObject result = switch (active) {
            case "netease" -> api.request("/cloudsearch/pc", new JSONObject().put("s", query)
                    .put("type", 1).put("limit", 10).put("offset", 0).put("total", true), session).optJSONObject("result");
            case "qq" -> qqAuth.search(query, 1, 10).optJSONObject("result");
            default -> extraAuth.search(query, 1, 10, active);
        };
        JSONArray songs = result == null ? null : result.optJSONArray("songs");
        String title = key(track.optString("name"));
        for (int i = 0; songs != null && i < songs.length(); i++) {
            JSONObject candidate = songs.optJSONObject(i);
            if (candidate != null && candidate.optLong("id") > 0 && durationMs(candidate) > 0
                    && !artistNames(candidate).isEmpty() && matches(track, candidate)) {
                String candidateTitle = key(candidate.optString("name"));
                if (!addsVersionTag(title, candidateTitle) && !addsVersionTag(candidateTitle, title)) return candidate;
            }
        }
        return null;
    }

    record AccountStream(String url, String quality, String format, String platform, java.util.Map<String,String> headers, String playbackCookie) {}

    static AccountStream resolveAccountAudio(JSONObject track, Mode mode, String active, String original, String quality,
                                             long session, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth) {
        return resolveAccountAudio(track, mode, active, original, quality, session, api, qqAuth, extraAuth, false);
    }

    /// exactLevel=true 只请求 quality 这一档并原样返回实际档位（音质优先用），不做逐档下降。
    static AccountStream resolveAccountAudio(JSONObject track, Mode mode, String active, String original, String quality,
                                             long session, MusicApi api, QQMusicAuth qqAuth, ExtraPlatformAuth extraAuth,
                                             boolean exactLevel) {
        if (track.has("pc")) return null;
        var artists = artistNames(track);
        if (artists.isEmpty()) return null;
        String query = track.optString("name") + " " + artists.get(0);
        for (Account account : rankedAccounts(mode == Mode.ACCOUNTS ? active : original, api, qqAuth, extraAuth)) {
            if (session != api.sessionEpoch()) return null;
            if (mode == Mode.ACCOUNTS && !Boolean.TRUE.equals(account.member())) continue;
            try {
                JSONObject response = switch (account.platform()) {
                    case "netease" -> api.savedPlaybackRequest(account, "/cloudsearch/pc", new JSONObject().put("s", query)
                            .put("type", 1).put("limit", 10).put("offset", 0).put("total", true)).optJSONObject("result");
                    case "qq" -> qqAuth.search(query, 1, 10, account).optJSONObject("result");
                    default -> extraAuth.search(query, 1, 10, account);
                };
                JSONArray songs = response == null ? null : response.optJSONArray("songs");
                for (int i = 0; songs != null && i < songs.length(); i++) {
                    JSONObject candidate = songs.optJSONObject(i);
                    if (candidate == null || !matches(track, candidate)) continue;
                    if ("netease".equals(account.platform())) {
                        for (String tier : exactLevel ? Compat.listOf(MusicApi.normalizeQuality(quality))
                                : MusicApi.qualityFallbacks(quality)) {
                            try {
                                JSONObject params = new JSONObject().put("ids", "[" + candidate.getLong("id") + "]")
                                        .put("level", tier).put("encodeType", "flac");
                                if ("sky".equals(tier)) params.put("immerseType", "c51");
                                JSONArray list = api.savedPlaybackRequest(account, "/song/enhance/player/url/v1", params).optJSONArray("data");
                                JSONObject result = list == null ? null : list.optJSONObject(0);
                                if (result == null || result.optInt("code") != 200 || !result.isNull("freeTrialInfo")) continue;
                                String url = mediaURL(result.optString("url"));
                                if (url != null) return new AccountStream(url, MusicApi.servedLevel(result.optInt("br", 0),
                                        result.optString("type"), result.optString("level"), tier), result.optString("type"), "netease", Compat.mapOf(), null);
                            } catch (Exception ignored) {}
                        }
                    } else if ("qq".equals(account.platform())) {
                        var result = qqAuth.resolveAudio(candidate.optString("mid"), candidate.optString("mediaMid"), quality, account);
                        String url = mediaURL(result.url);
                        if (url != null && !URI.create(url).getPath().toLowerCase(Locale.ROOT).contains("trial"))
                            return new AccountStream(url, result.level, result.type, "qq", Compat.mapOf("Referer", "https://y.qq.com/"), QQMusicAuth.cookieHeaderFor(account));
                    } else {
                        var result = extraAuth.resolveAudioDescending(candidate, quality, account, true);
                        String url = "qishui".equals(account.platform()) && result.url.startsWith("file:")
                                ? result.url : mediaURL(result.url);
                        if (url != null) return new AccountStream(url, result.quality, result.format, account.platform(), result.headers, null);
                    }
                    break;
                }
            } catch (Exception ignored) {}
        }
        return null;
    }

    static String mediaURL(String value) {
        try {
            URI url = new URI(value);
            String host = url.getHost();
            if (value.getBytes(StandardCharsets.UTF_8).length > 2048 || !"https".equalsIgnoreCase(url.getScheme())
                || url.getRawUserInfo() != null || url.getRawFragment() != null || (url.getPort() != -1 && url.getPort() != 443)
                || host == null) return null;
            host = host.toLowerCase(Locale.ROOT);
            if (!host.matches("(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}")
                || host.endsWith(".local") || host.endsWith(".internal") || host.endsWith(".localhost")) return null;
            return url.toASCIIString();
        } catch (Exception invalid) { return null; }
    }

    static String key(String value) {
        // 结尾的省略号/间隔号有多种码位（… ⋯ ‥ ・・・ .），统一剥掉再比对，
        // 否则「ありがとう・・・」与「ありがとう…」会被当成两首歌。
        String text = Compat.strip(Compat.strip(Normalizer.normalize(value, Normalizer.Form.NFKC))
                .replaceAll("\\s+", " ")
                .replaceAll("[.．·・…⋯‥]+$", ""));
        return text.toLowerCase(Locale.ROOT);
    }

    /** 歌手列表：兼容 ["ar":[{"name":…}]]、["artists":[{"name":…}]]、["artists":"A / B"]、["artist":"A"] 四种形态。 */
    static java.util.List<String> artistNames(JSONObject track) {
        ArrayList<String> result = new ArrayList<>();
        Object raw = track.opt("ar");
        if (raw == null || (raw instanceof JSONArray && ((JSONArray) raw).length() == 0)) raw = track.opt("artists");
        if (raw instanceof JSONArray names) {
            for (int i = 0; i < names.length(); i++) {
                JSONObject entry = names.optJSONObject(i);
                if (entry != null) addArtist(result, entry.optString("name"));
                else addArtist(result, names.optString(i));
            }
        } else if (raw instanceof String text) {
            for (String part : text.split("[、/,，;；&]+")) addArtist(result, part);
        }
        if (result.isEmpty()) {
            String single = track.optString("artist");
            if (normalizeArtist(single) != null) addArtist(result, single);
        }
        return result;
    }

    private static void addArtist(ArrayList<String> target, String value) {
        String normalized = normalizeArtist(value);
        if (normalized != null && !target.contains(normalized)) target.add(normalized);
    }

    private static String normalizeArtist(String value) {
        if (value == null) return null;
        String trimmed = key(value);
        return trimmed.isEmpty() ? null : trimmed;
    }

    static String artist(JSONObject track) {
        return String.join(" / ", artistNames(track));
    }

    /**
     * 跨平台认歌：歌名必须一致，歌手按「名字集合」比较（各平台的分隔符不同：网易云用 "/"、
     * 酷狗歌名里用 "、"），时长只在两边都已知时才用来排除翻唱/现场版。
     */
    static boolean matches(JSONObject original, JSONObject candidate) {
        String title = key(original.optString("name"));
        if (title.isEmpty()) return false;
        if (candidate.has("pc") || candidate.optBoolean("noCopyright")) return false;
        if (!sameTitle(original.optString("name"), candidate.optString("name"))) return false;
        var wanted = artistNames(original);
        var found = artistNames(candidate);
        // 歌手信息可能一端缺失（搜索结果里常见），此时靠歌名+时长认；两端都有时只要有交集即可，
        // 不再要求整串一致（酷狗用「、」、QQ/网易云用「/」，跨平台拼写的歌手表几乎不可能完全相同）。
        if (!wanted.isEmpty() && !found.isEmpty() && !shareArtist(wanted, found)) return false;
        long a = durationMs(original), b = durationMs(candidate);
        return a <= 0 || b <= 0 || Math.abs((double) a - b) <= 10_000;
    }

    /**
     * 「本地文件大于一切」认歌：与 iOS `PlaybackTrackMatch` 同一套规则（离线元数据里只有歌名/歌手/时长可依）。
     * 歌名归一后整串相等，或短名（≥4）是长名子串且长名没有凭空多出 remix/dj/伴奏 这类版本标记；
     * 歌手两端都有时必须相交；时长两端都已知时差值 ≤10s。
     * 这里不剥括号后缀：`歌 (Remix)` 与 `歌` 不是同一首，避免借到别的版本。
     */
    static boolean sameSong(JSONObject original, JSONObject candidate) {
        String a = key(original.optString("name")), b = key(candidate.optString("name"));
        if (a.isEmpty() || b.isEmpty()) return false;
        if (!a.equals(b)) {
            String shorter = a.length() <= b.length() ? a : b, longer = a.length() <= b.length() ? b : a;
            if (shorter.length() < 4 || !longer.contains(shorter) || addsVersionTag(shorter, longer)) return false;
        }
        var wanted = artistNames(original);
        var found = artistNames(candidate);
        if (!wanted.isEmpty() && !found.isEmpty() && !shareArtist(wanted, found)) return false;
        long x = durationMs(original), y = durationMs(candidate);
        return x <= 0 || y <= 0 || Math.abs((double) x - y) <= 10_000;
    }

    private static boolean shareArtist(java.util.List<String> a, java.util.List<String> b) {
        for (String name : a) if (b.contains(name)) return true;
        return false;
    }

    private static long durationMs(JSONObject track) {
        long value = track.optLong("dt");
        if (value <= 0) value = track.optLong("duration");
        if (value <= 0) value = track.optLong("timelen");
        // 各平台单位不统一：网易云/QQ/汽水给毫秒，酷狗与本项目部分曲目给秒（如 285）。
        // 小于 6000 的一律按秒处理，否则「285 vs 288000」会把正确候选全部判成不匹配。
        if (value > 0 && value < 6_000) value *= 1_000;
        return value;
    }

    /**
     * 歌名比对：完整相同，或「剥掉括号片段后的基础名」相同。
     * 各平台对同一首歌的版本后缀写法不同（`(Explicit)`/`（Clean）`/`[Remix]`/`- Live` 等），
     * 直接用整串比较会把本来可用的 VIP 音源挡在门外；这里只放宽后缀，前缀与主体必须一致。
     */
    private static boolean sameTitle(String actual, String candidate) {
        String a = key(actual), b = key(candidate);
        if (a.equals(b)) return true;
        if (baseTitle(actual).equals(baseTitle(candidate))) return true;
        // 模糊：一方是另一方的前缀/包含关系（短的一方至少 4 个字），但版本关键词不能凭空多出来。
        String shorter = a.length() <= b.length() ? a : b, longer = a.length() <= b.length() ? b : a;
        if (shorter.length() >= 4 && longer.contains(shorter) && !addsVersionTag(shorter, longer)) return true;
        return false;
    }

    private static final String[] VERSION_TAGS = {
            "remix", "dj", "instrumental", "karaoke", "伴奏", "纯音乐", "cover", "翻唱", "女声版", "男声版", "片段"
    };

    private static boolean addsVersionTag(String shorter, String longer) {
        for (String tag : VERSION_TAGS) {
            if (longer.contains(tag) && !shorter.contains(tag)) return true;
        }
        return false;
    }

    /** 去掉括号片段（中英文圆括号/方括号）与结尾的「- Live/Remaster」之类注记后的基础歌名。 */
    private static String baseTitle(String value) {
        String trimmed = value == null ? "" : value.trim();
        trimmed = trimmed.replaceAll("[（(\\[【][^）)\\]】]*[）)\\]】]", " ");
        // 不使用内联标志 (‎?i)/(?U)：Android 的 ICU 正则不支持，会在 Pattern.compile 抛异常。
        trimmed = trimmed.toLowerCase(Locale.ROOT)
                .replaceAll("\\s+-\\s+(live|remaster(ed)?|demo|acoustic|version).*$", " ");
        return key(trimmed);
    }
}

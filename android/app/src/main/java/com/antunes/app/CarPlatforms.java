package com.antunes.app;

import android.support.v4.media.MediaBrowserCompat.MediaItem;
import android.support.v4.media.MediaDescriptionCompat;
import android.widget.Toast;
import java.lang.ref.WeakReference;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.json.JSONArray;
import org.json.JSONObject;

/** Android Auto 车机端快捷切换平台与账号（支持全部已登录平台）。 */
public final class CarPlatforms {
    static WeakReference<MainActivity> phone = new WeakReference<>(null);
    static void bind(MainActivity a) { phone = new WeakReference<>(a); }

    static final String MENU = "carPlatforms";
    static final String[] keys = {"qq", "netease", "kugou", "qishui", "bodian", "spotify", "applemusic"};
    static final Map<String, String> ids = new HashMap<>();
    static boolean busy;

    private static String platformName(String key) {
        return switch (key) {
            case "qq" -> I18n.tr("QQ 音乐", "QQ Music");
            case "netease" -> I18n.tr("网易云音乐", "NetEase Cloud Music");
            case "kugou" -> I18n.tr("酷狗音乐", "KuGou Music");
            case "qishui" -> I18n.tr("汽水音乐", "Soda Music");
            case "bodian" -> I18n.tr("波点音乐", "Bodian Music");
            case "spotify" -> "Spotify";
            case "applemusic" -> "Apple Music";
            default -> key;
        };
    }

    static MediaItem row(String id, String title, String hint, boolean dir) {
        return new MediaItem(
            new MediaDescriptionCompat.Builder().setMediaId(id).setTitle(title).setSubtitle(hint).build(),
            dir ? MediaItem.FLAG_BROWSABLE : MediaItem.FLAG_PLAYABLE
        );
    }

    static List<MediaItem> root(List<MediaItem> old) {
        List<MediaItem> list = new ArrayList<>(old);
        list.add(0, row(MENU, I18n.tr("切换平台", "Switch Platform"), I18n.tr("切换已登录的音乐平台账号", "Switch signed-in music accounts"), true));
        return list;
    }

    static JSONArray accounts(CarBrowserService s, String key) throws Exception {
        if ("qq".equals(key)) return s.qq.listAccounts();
        if ("netease".equals(key)) return s.api.listAccounts();
        return s.extra.listAccounts();
    }

    static boolean valid(JSONObject a, String key) {
        if (a == null || a.optString("id").isEmpty()) return false;
        if ("qq".equals(key) || "netease".equals(key)) return true;
        return key.equals(a.optString("platform"));
    }

    static synchronized String token(int k, String id) {
        String key = k + "|" + id;
        if (!ids.containsKey(key)) ids.put(key, "carPick:" + k + ":" + UUID.randomUUID());
        return ids.get(key);
    }

    static boolean menu(CarBrowserService s, String parent, List<MediaItem> out) {
        if (!MENU.equals(parent)) return false;
        for (int k = 0; k < keys.length; k++) {
            String key = keys[k];
            String name = platformName(key);
            boolean found = false;
            try {
                JSONArray list = accounts(s, key);
                for (int n = 0; n < list.length(); n++) {
                    JSONObject a = list.optJSONObject(n);
                    if (!valid(a, key)) continue;
                    found = true;
                    boolean bad = a.optBoolean("sessionExpired");
                    boolean active = a.optBoolean("active");
                    String hint = bad
                        ? I18n.tr("登录已过期，请在手机重新登录", "Session expired. Sign in on phone")
                        : (active ? I18n.tr("当前账号 · ", "Active · ") : "")
                            + a.optString("nickname")
                            + I18n.tr(" · 播放推荐", " · Play Recs");
                    out.add(row(
                        token(k, a.optString("id")),
                        name + (active ? I18n.tr("（当前）", " (Active)") : ""),
                        hint,
                        false
                    ));
                }
            } catch (Exception ignored) {
            }
            if (!found) {
                out.add(row("carPick:" + k + ":missing", name, I18n.tr("请先在手机添加账号", "Add account on phone first"), false));
            }
        }
        return true;
    }

    static boolean live(CarBrowserService s) {
        return CarBrowserService.live == s && CarBrowserService.enabled(s);
    }

    static void note(CarBrowserService s, String msg) {
        Toast.makeText(s, msg, Toast.LENGTH_SHORT).show();
    }

    static boolean select(final CarBrowserService s, final String id) {
        if (!id.startsWith("carPick:")) return false;
        if (busy) {
            note(s, I18n.tr("正在加载推荐，请稍候", "Loading recommendations…"));
            return true;
        }
        if (id.endsWith(":missing")) {
            note(s, I18n.tr("请先在手机的账号管理中登录", "Please sign in from Account Management on phone"));
            s.notifyChildrenChanged(MENU);
            return true;
        }
        int colon = id.indexOf(':', 8);
        if (colon <= 8) return true;
        final int k;
        try { k = Integer.parseInt(id.substring(8, colon)); } catch (Exception e) { return true; }
        if (k < 0 || k >= keys.length) return true;
        final String key = keys[k];

        busy = true;
        final int gen = s.generation;
        s.worker.execute(() -> {
            boolean changed = false;
            String msg = I18n.tr("请在手机检查登录状态", "Check sign-in status on phone");
            try {
                JSONArray list = accounts(s, key);
                for (int i = 0; i < list.length(); i++) {
                    JSONObject a = list.optJSONObject(i);
                    if (!valid(a, key) || !token(k, a.optString("id")).equals(id) || a.optBoolean("sessionExpired")) continue;
                    if (!live(s) || gen != s.generation) break;
                    msg = I18n.tr("切换失败，请检查网络和账号", "Switch failed. Check network and account");
                    if (!a.optBoolean("active")) {
                        String aid = a.optString("id");
                        if ("qq".equals(key)) {
                            s.qq.switchAccount(aid);
                            changed = true;
                            s.api.deactivateForSwitch();
                            s.extra.deactivateForSwitch();
                        } else if ("netease".equals(key)) {
                            s.api.switchAccount(Long.parseLong(aid), s.api.sessionEpoch());
                            changed = true;
                            s.qq.deactivateForSwitch();
                            s.extra.deactivateForSwitch();
                        } else {
                            s.extra.switchAccount(aid);
                            changed = true;
                            s.api.deactivateForSwitch();
                            s.qq.deactivateForSwitch();
                        }
                    }
                    msg = null;
                    break;
                }
            } catch (Exception ignored) {
            }
            final boolean reset = changed;
            final String error = msg;
            s.main.post(() -> {
                busy = false;
                if (reset) {
                    MainActivity a = phone.get();
                    if (a != null && !a.destroyed) {
                        a.carReset();
                        a.evaluate("window.location.reload()");
                    } else if (s.player != null && live(s)) {
                        s.player.clearForAccountChange();
                    }
                }
                if (!live(s)) return;
                if (reset && s.generation == gen) s.accountChanged();
                s.notifyChildrenChanged(MENU);
                if (error != null) {
                    note(s, error);
                    return;
                }
                load(s, k);
            });
        });
        return true;
    }

    static void load(final CarBrowserService s, final int k) {
        final String scope = s.carOwner();
        final int gen = s.generation;
        busy = true;
        note(s, platformName(keys[k]) + I18n.tr(" · 正在加载推荐", " · Loading Recs"));
        s.worker.execute(() -> {
            JSONArray data = null;
            try {
                if (live(s) && scope.equals(s.carOwner())) data = s.carDaily();
            } catch (Exception ignored) {
            }
            final JSONArray tracks = data;
            s.main.post(() -> {
                busy = false;
                if (!live(s) || gen != s.generation || !scope.equals(s.carOwner())) return;
                if (tracks == null || tracks.length() == 0) {
                    note(s, I18n.tr("暂无推荐，请稍后打开每日推荐重试", "No recommendations yet. Try again later"));
                    return;
                }
                s.carSubmit(scope, tracks);
            });
        });
    }
}

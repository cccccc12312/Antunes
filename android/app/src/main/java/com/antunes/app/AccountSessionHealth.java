package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import java.util.HashSet;
import java.util.Set;

/** 记录「已保存的登录凭证失效」的账号，只用于账号列表的过期提示，不参与鉴权。 */
final class AccountSessionHealth {
    private static final String PREFS = "com.antunes.app.preferences";
    private static final String KEY_EXPIRED = "account.session.expired.v1";

    private static SharedPreferences prefs(Context context) {
        return context.getApplicationContext().getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    // 形如 netease:599449991，与账号列表里的 platform / id 对得上。
    private static String token(String platform, String id) {
        if (platform == null || id == null) return null;
        String p = platform.trim(), i = id.trim();
        return p.isEmpty() || i.isEmpty() ? null : p + ":" + i;
    }

    static boolean isExpired(Context context, String platform, String id) {
        String token = token(platform, id);
        return token != null && prefs(context).getStringSet(KEY_EXPIRED, Compat.setOf()).contains(token);
    }

    static void markExpired(Context context, String platform, String id) {
        String token = token(platform, id);
        if (token == null) return;
        SharedPreferences p = prefs(context);
        Set<String> tokens = new HashSet<>(p.getStringSet(KEY_EXPIRED, Compat.setOf()));
        if (tokens.add(token)) p.edit().putStringSet(KEY_EXPIRED, tokens).apply();
    }

    static void clearExpired(Context context, String platform, String id) {
        String token = token(platform, id);
        if (token == null) return;
        SharedPreferences p = prefs(context);
        Set<String> tokens = new HashSet<>(p.getStringSet(KEY_EXPIRED, Compat.setOf()));
        if (tokens.remove(token)) p.edit().putStringSet(KEY_EXPIRED, tokens).apply();
    }
}

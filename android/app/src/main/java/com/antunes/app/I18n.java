package com.antunes.app;

import android.content.Context;
import java.util.Locale;

final class I18n {
    private static volatile String overrideLang = "system";

    private I18n() {}

    static void init(Context context) {
        if (context == null) return;
        String saved = context.getSharedPreferences("app-language", Context.MODE_PRIVATE)
            .getString("value", "system");
        overrideLang = normalize(saved);
    }

    static void setLanguage(Context context, String value) {
        String normalized = normalize(value);
        overrideLang = normalized;
        if (context != null) {
            context.getSharedPreferences("app-language", Context.MODE_PRIVATE)
                .edit().putString("value", normalized).apply();
        }
    }

    static String getLanguage() {
        return overrideLang;
    }

    private static String normalize(String value) {
        if ("zh-Hans".equals(value) || "en".equals(value)) return value;
        return "system";
    }

    static boolean isZh() {
        if ("zh-Hans".equals(overrideLang)) return true;
        if ("en".equals(overrideLang)) return false;
        String lang = Locale.getDefault().getLanguage();
        return lang != null && lang.toLowerCase(Locale.ROOT).startsWith("zh");
    }

    static String tr(String zh, String en) {
        return isZh() ? zh : en;
    }

    static String t(String zh, String en) {
        return tr(zh, en);
    }
}

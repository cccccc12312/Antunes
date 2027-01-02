package com.antunes.app;

import java.text.Normalizer;
import java.util.Locale;
import org.json.JSONArray;
import org.json.JSONObject;

final class SearchFilter {
    private static String clean(String s) {
        return Normalizer.normalize(s == null ? "" : s, Normalizer.Form.NFKC)
            .toLowerCase(Locale.ROOT)
            .replaceAll("[\\p{Z}\\s]+", " ")
            .trim();
    }

    static JSONArray matching(JSONArray tracks, String query) {
        JSONArray out = new JSONArray();
        if (tracks == null) return out;
        String q = clean(query);
        if (q.isEmpty()) return out;
        String[] parts = q.split(" ");
        next:
        for (int i = 0; i < tracks.length(); i++) {
            JSONObject t = tracks.optJSONObject(i);
            if (t == null) continue;
            String text = clean(t.optString("name") + " " + t.optString("artist"));
            for (String part : parts) {
                if (!text.contains(part)) continue next;
            }
            out.put(t);
        }
        return out;
    }
}

package com.antunes.app;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Android 9 (API 28) compatibility helpers replacing Java 9+/11+ standard
 * library methods (Set.of, List.of, Map.of, String.isBlank/strip, InputStream.readAllBytes)
 * that are unavailable on API 28 without core library desugaring.
 */
final class Compat {
    private Compat() {}

    @SafeVarargs
    static <T> Set<T> setOf(T... items) {
        if (items == null || items.length == 0) return Collections.emptySet();
        return Collections.unmodifiableSet(new HashSet<>(Arrays.asList(items)));
    }

    @SafeVarargs
    static <T> List<T> listOf(T... items) {
        if (items == null || items.length == 0) return Collections.emptyList();
        return Collections.unmodifiableList(Arrays.asList(items));
    }

    static <K, V> Map<K, V> mapOf() {
        return Collections.emptyMap();
    }

    static <K, V> Map<K, V> mapOf(K k1, V v1) {
        return Collections.singletonMap(k1, v1);
    }

    static <K, V> Map<K, V> mapOf(K k1, V v1, K k2, V v2) {
        Map<K, V> m = new HashMap<>(4);
        m.put(k1, v1);
        m.put(k2, v2);
        return Collections.unmodifiableMap(m);
    }

    static <K, V> Map<K, V> mapOf(K k1, V v1, K k2, V v2, K k3, V v3) {
        Map<K, V> m = new HashMap<>(6);
        m.put(k1, v1);
        m.put(k2, v2);
        m.put(k3, v3);
        return Collections.unmodifiableMap(m);
    }

    static boolean isBlank(String s) {
        if (s == null || s.isEmpty()) return true;
        for (int i = 0; i < s.length(); i++) {
            if (!Character.isWhitespace(s.charAt(i))) return false;
        }
        return true;
    }

    static String strip(String s) {
        if (s == null) return "";
        int start = 0;
        int end = s.length();
        while (start < end && Character.isWhitespace(s.charAt(start))) start++;
        while (end > start && Character.isWhitespace(s.charAt(end - 1))) end--;
        return s.substring(start, end);
    }

    static byte[] readAllBytes(InputStream in) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = in.read(buf)) != -1) {
            out.write(buf, 0, n);
        }
        return out.toByteArray();
    }

    /**
     * 读取至多 maxBytes 字节，替代 Android 13（API 33）才提供的 InputStream.readNBytes。
     * 多读 1 字节即可让调用方区分“刚好达到上限”和“响应超过上限”。
     */
    static byte[] readNBytes(InputStream in, int maxBytes) throws IOException {
        if (maxBytes <= 0) return new byte[0];
        ByteArrayOutputStream out = new ByteArrayOutputStream(Math.min(maxBytes, 8192));
        byte[] buf = new byte[8192];
        int remaining = maxBytes;
        while (remaining > 0) {
            int n = in.read(buf, 0, Math.min(buf.length, remaining));
            if (n == -1) break;
            out.write(buf, 0, n);
            remaining -= n;
        }
        return out.toByteArray();
    }
}

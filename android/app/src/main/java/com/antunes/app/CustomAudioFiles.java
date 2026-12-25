package com.antunes.app;

import java.io.File;
import java.io.IOException;
import java.util.LinkedHashMap;
import java.util.Objects;

/** Immutable, verified audio shared by playback and download, not media URLs. */
final class CustomAudioFiles {
    record Key(String account, String platform, long track, String quality, String scripts) {}
    record Audio(File file, String quality, String script, String platform, boolean flac) {}
    interface Fetch { Audio get() throws Exception; }

    private final Object[] stripes = new Object[8];
    private final LinkedHashMap<Key, Entry> recent = new LinkedHashMap<>(8, .75f, true);
    private static final long LIMIT = 600L * 1024 * 1024;
    private static final int COUNT = 6;

    CustomAudioFiles() {
        for (int i = 0; i < stripes.length; i++) stripes[i] = new Object();
    }

    private static final class Entry {
        final Audio audio;
        int leases;
        boolean kept = true;
        Entry(Audio audio) { this.audio = audio; }
        void discard() { kept = false; if (leases == 0) audio.file().delete(); }
    }

    final class Lease implements AutoCloseable {
        private Entry entry;
        private Lease(Entry entry) { this.entry = entry; entry.leases++; }
        Audio audio() { return entry.audio; }
        @Override public void close() {
            synchronized (recent) {
                if (entry == null) return;
                if (--entry.leases == 0 && !entry.kept) entry.audio.file().delete();
                entry = null;
                trim();
            }
        }
    }

    /** 只查已有文件：命中返回租约，未命中返回 null（不触发任何取链/下载）。 */
    Lease lookup(Key key) {
        synchronized (recent) {
            Entry old = recent.get(key);
            if (old == null || !old.audio.file().isFile()) return null;
            return new Lease(old);
        }
    }

    Lease acquire(Key key, boolean replace, Fetch fetch) throws Exception {
        synchronized (stripes[Math.floorMod(key.hashCode(), stripes.length)]) {
            synchronized (recent) {
                Entry old = recent.get(key);
                if (old != null && old.audio.file().isFile() && !replace) return new Lease(old);
            }
            Audio audio = Objects.requireNonNull(fetch.get());
            if (!audio.file().isFile()) throw new IOException("音频文件不完整");
            synchronized (recent) {
                Entry entry = new Entry(audio);
                Entry old = recent.put(key, entry);
                if (old != null) old.discard();
                Lease lease = new Lease(entry);
                trim();
                return lease;
            }
        }
    }

    // A playback/download lease keeps its file until the last reader closes it.
    void evictTrack(long trackId) {
        synchronized (recent) {
            var entries = recent.entrySet().iterator();
            while (entries.hasNext()) {
                var item = entries.next();
                if (item.getKey().track() != trackId) continue;
                entries.remove();
                item.getValue().discard();
            }
        }
    }

    // A playback/download lease keeps its file until the last reader closes it.
    void clearCachedAudio(String activePath) {
        synchronized (recent) {
            var entries = recent.values().iterator();
            while (entries.hasNext()) {
                Entry entry = entries.next();
                if (entry.audio.file().getAbsolutePath().equals(activePath)) continue;
                entries.remove();
                entry.discard();
            }
        }
    }

    private void trim() {
        long bytes = 0;
        for (Entry entry : recent.values()) bytes += entry.audio.file().length();
        var entries = recent.entrySet().iterator();
        while ((recent.size() > COUNT || bytes > LIMIT) && entries.hasNext()) {
            Entry entry = entries.next().getValue();
            if (entry.leases != 0) continue;
            bytes -= entry.audio.file().length();
            entries.remove();
            entry.discard();
        }
    }
}

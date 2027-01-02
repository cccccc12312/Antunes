package com.antunes.app;

import android.app.Application;
import android.content.Context;
import android.media.session.PlaybackState;
import android.os.SystemClock;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.List;

import io.github.proify.lyricon.lyric.model.LyricWord;
import io.github.proify.lyricon.lyric.model.RichLyricLine;
import io.github.proify.lyricon.lyric.model.Song;
import io.github.proify.lyricon.provider.LyriconFactory;
import io.github.proify.lyricon.provider.LyriconProvider;
import io.github.proify.lyricon.provider.ProviderConstants;
import io.github.proify.lyricon.provider.RemotePlayer;

/**
 * Lyricon（词幕）状态栏歌词 Provider 适配桥接。
 * 按官方开发者文档接入：推送结构化 Song（含逐字时间轴、翻译、罗马音）以及播放状态、进度与跳转。
 */
final class LyriconBridge {
    private static final String TAG = "LyriconBridge";
    private static volatile LyriconBridge instance;
    private final LyriconProvider provider;
    private volatile String lastSongKey = "";
    private volatile boolean lastPlaying = false;
    private volatile long lastPositionMs = 0L;
    private volatile PlaybackState lastPlaybackState = null;

    private LyriconBridge(Context context) {
        LyriconProvider created = null;
        try {
            Context app = context.getApplicationContext();
            // 从 Java 显式传入 Kotlin 默认参数，等价于 createProvider(app)。
            created = LyriconFactory.INSTANCE.createProvider(
                    app,
                    app.getPackageName(),
                    app.getPackageName(),
                    null,
                    null,
                    Application.getProcessName(),
                    null,
                    ProviderConstants.SYSTEM_UI_PACKAGE_NAME);
            if (created != null) {
                created.register();
            }
        } catch (Throwable e) {
            Log.w(TAG, "createProvider failed", e);
            created = null;
        }
        this.provider = created;
    }

    static LyriconBridge get(Context context) {
        LyriconBridge cur = instance;
        if (cur != null) return cur;
        synchronized (LyriconBridge.class) {
            cur = instance;
            if (cur == null) {
                cur = new LyriconBridge(context);
                instance = cur;
            }
            return cur;
        }
    }

    static void destroyIfInitialized() {
        LyriconBridge cur;
        synchronized (LyriconBridge.class) {
            cur = instance;
            instance = null;
        }
        if (cur != null && cur.provider != null) {
            try {
                RemotePlayer player = cur.provider.getPlayer();
                if (player != null) {
                    player.setPlaybackState(false);
                    player.setSong(null);
                }
                cur.provider.unregister();
                cur.provider.destroy();
            } catch (Throwable ignored) {}
        }
    }

    private RemotePlayer player() {
        return provider == null ? null : provider.getPlayer();
    }

    void updateSong(JSONObject data) {
        RemotePlayer p = player();
        if (p == null || data == null) return;
        try {
            String id = data.optString("id", "");
            String name = data.optString("name", "");
            if (id.isEmpty() && name.isEmpty()) {
                clear();
                return;
            }
            String artist = data.optString("artist", "");
            long duration = Math.max(0L, data.optLong("duration", 0L));
            boolean showTrans = data.optBoolean("showTranslation", true);
            boolean showRoma = data.optBoolean("showRoma", false);
            JSONArray rawLines = data.optJSONArray("lines");

            List<RichLyricLine> lines = new ArrayList<>();
            if (rawLines != null) {
                int count = rawLines.length();
                for (int i = 0; i < count; i++) {
                    JSONObject row = rawLines.optJSONObject(i);
                    if (row == null) continue;
                    String text = row.optString("text", "").trim();
                    if (text.isEmpty()) continue;
                    long begin = Math.max(0L, row.optLong("begin", 0L));
                    long end = row.optLong("end", 0L);
                    if (end <= begin) {
                        if (i + 1 < count) {
                            JSONObject next = rawLines.optJSONObject(i + 1);
                            long nextBegin = next != null ? next.optLong("begin", 0L) : 0L;
                            end = nextBegin > begin ? nextBegin : begin + 4000L;
                        } else {
                            end = duration > begin ? duration : begin + 4000L;
                        }
                    }

                    RichLyricLine line = new RichLyricLine();
                    line.setBegin(begin);
                    line.setEnd(end);
                    line.setDuration(Math.max(1L, end - begin));
                    line.setText(text);

                    String trans = row.optString("translation", "").trim();
                    if (!trans.isEmpty()) line.setTranslation(trans);
                    String roma = row.optString("roma", "").trim();
                    if (!roma.isEmpty()) line.setRoma(roma);

                    JSONArray rawWords = row.optJSONArray("words");
                    if (rawWords != null && rawWords.length() > 0) {
                        List<LyricWord> words = new ArrayList<>(rawWords.length());
                        for (int j = 0; j < rawWords.length(); j++) {
                            JSONObject w = rawWords.optJSONObject(j);
                            if (w == null) continue;
                            String wt = w.optString("text", "");
                            if (wt.isEmpty()) continue;
                            long wb = Math.max(begin, w.optLong("begin", begin));
                            long wd = Math.max(1L, w.optLong("duration", 1L));
                            long we = Math.min(end, wb + wd);
                            if (we <= wb) we = wb + 1L;
                            LyricWord word = new LyricWord();
                            word.setBegin(wb);
                            word.setEnd(we);
                            word.setDuration(we - wb);
                            word.setText(wt);
                            words.add(word);
                        }
                        if (!words.isEmpty()) line.setWords(words);
                    }
                    lines.add(line);
                }
            }

            if (duration <= 0L && !lines.isEmpty()) {
                duration = lines.get(lines.size() - 1).getEnd();
            }

            Song song = new Song();
            song.setId(id);
            song.setName(name);
            song.setArtist(artist);
            song.setDuration(duration);
            if (!lines.isEmpty()) song.setLyrics(lines);

            lastSongKey = id;
            p.setSong(song);
            p.setDisplayTranslation(showTrans);
            p.setDisplayRoma(showRoma);
            // 始终使用 PlaybackState 驱动时钟，避免 setPosition/setPlaybackState(boolean)
            // 把词幕切回手动轮询模式导致进度停在 0ms、状态栏无歌词。
            PlaybackState pb = lastPlaybackState;
            if (pb == null) {
                pb = buildPlaybackState(lastPlaying, lastPositionMs);
                lastPlaybackState = pb;
            }
            p.setPlaybackState(pb);
        } catch (Throwable e) {
            Log.w(TAG, "updateSong failed", e);
        }
    }

    private static PlaybackState buildPlaybackState(boolean playing, long positionMs) {
        return new PlaybackState.Builder()
                .setState(
                        playing ? PlaybackState.STATE_PLAYING : PlaybackState.STATE_PAUSED,
                        Math.max(0L, positionMs),
                        playing ? 1f : 0f,
                        SystemClock.elapsedRealtime())
                .build();
    }

    void updatePlayback(PlaybackState state, boolean playing, long positionMs) {
        RemotePlayer p = player();
        if (p == null) return;
        lastPlaying = playing;
        lastPositionMs = Math.max(0L, positionMs);
        PlaybackState pb = state != null ? state : buildPlaybackState(playing, lastPositionMs);
        lastPlaybackState = pb;
        try {
            p.setPlaybackState(pb);
        } catch (Throwable e) {
            Log.w(TAG, "updatePlayback failed", e);
        }
    }

    void seekTo(long positionMs) {
        RemotePlayer p = player();
        if (p == null) return;
        lastPositionMs = Math.max(0L, positionMs);
        PlaybackState pb = buildPlaybackState(lastPlaying, lastPositionMs);
        lastPlaybackState = pb;
        try {
            p.setPlaybackState(pb);
        } catch (Throwable e) {
            Log.w(TAG, "seekTo failed", e);
        }
    }

    void clear() {
        RemotePlayer p = player();
        if (p == null) return;
        lastSongKey = "";
        lastPlaying = false;
        lastPositionMs = 0L;
        lastPlaybackState = null;
        try {
            p.setPlaybackState(false);
            p.setSong(null);
        } catch (Throwable e) {
            Log.w(TAG, "clear failed", e);
        }
    }
}

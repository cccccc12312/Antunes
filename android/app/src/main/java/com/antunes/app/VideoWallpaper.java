package com.antunes.app;

import android.app.Activity;
import android.content.*;
import android.graphics.*;
import android.net.Uri;
import android.os.*;
import android.view.*;
import android.widget.FrameLayout;
import androidx.media3.common.C;
import androidx.media3.common.MediaItem;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.common.VideoSize;
import androidx.media3.exoplayer.ExoPlayer;
import org.json.JSONObject;
import java.io.*;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Original files stay in app-private storage. The WebView sees only the two slot flags. */
final class VideoWallpaper {
    static final int REQUEST = 46;
    private final MainActivity activity;
    private final SharedPreferences store;
    private final ExecutorService io = Executors.newSingleThreadExecutor();
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final File directory;
    private TextureView surface;
    private ExoPlayer player;
    private String request, target, visible = "", loaded = "";
    private File candidate;
    private boolean resumed, ready, foregroundPage = true, dark;
    private volatile boolean destroyed;
    private float aspect;
    private final Runnable releaseIfHidden = () -> {
        if (candidate == null && visible.isEmpty()) release();
    };

    VideoWallpaper(MainActivity activity) {
        this.activity = activity;
        store = activity.getSharedPreferences("video-wallpapers", Context.MODE_PRIVATE);
        directory = new File(activity.getNoBackupFilesDir(),"wallpapers");
    }

    private static boolean valid(String slot) { return "p".equals(slot) || "l".equals(slot); }

    JSONObject slots() throws org.json.JSONException {
        return new JSONObject().put("p", store.contains("p")).put("l", store.contains("l"));
    }

    void pick(String id, String slot) {
        if (destroyed) return;
        if (!valid(slot) || request != null) {
            activity.reply(id,null,"请等待当前视频导入完成");
            return;
        }
        request = id;
        target = slot;
        try {
            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                .setType("video/*").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            activity.startActivityForResult(intent, REQUEST);
        } catch (Exception e) {
            finish(false,"无法打开视频选择器");
        }
    }

    void picked(int result, Intent data) {
        if (request == null || destroyed) return;
        Uri source = data == null ? null : data.getData();
        if (result != Activity.RESULT_OK || source == null) { finish(false,null); return; }
        if (!"content".equals(source.getScheme())) { finish(false,"无法读取此视频"); return; }
        activity.evaluate("window.dispatchEvent(new Event('wallpaper-importing'))");
        io.execute(() -> {
            File copy = null;
            try {
                if (!directory.isDirectory() && !directory.mkdirs()) throw new IOException();
                copy = File.createTempFile("wall-", ".video", directory);
                try (InputStream in = activity.getContentResolver().openInputStream(source);
                     OutputStream out = new FileOutputStream(copy)) {
                    if (in == null) throw new IOException();
                    byte[] buffer = new byte[256 * 1024];
                    int count;
                    while ((count = in.read(buffer)) != -1) {
                        if (destroyed) throw new InterruptedIOException();
                        out.write(buffer,0,count);
                    }
                }
                if (copy.length() == 0) throw new IOException();
                File file = copy;
                ui.post(() -> {
                    if (destroyed) { file.delete(); return; }
                    candidate = file;
                    prepare(file);
                });
            } catch (Exception error) {
                if (copy != null) copy.delete();
                ui.post(() -> finish(false,"视频导入失败，请检查文件权限和可用空间"));
            }
        });
    }

    void clear(String id, String slot) {
        if (!valid(slot) || request != null) { activity.reply(id,null,"请等待视频导入完成"); return; }
        String previous = store.getString(slot,"");
        store.edit().remove(slot).apply();
        if (slot.equals(visible)) show("",true);
        discard(previous);
        activity.reply(id,true,null);
    }

    private void discard(String name) {
        if (name.startsWith("wall-") && !name.contains("/") && !name.equals(store.getString("p",""))
            && !name.equals(store.getString("l",""))) new File(directory,name).delete();
    }

    private void finish(boolean success, String error) {
        if (destroyed || request == null) return;
        String id = request;
        request = null;
        if (candidate != null) {
            if (success) {
                String previous = store.getString(target,"");
                store.edit().putString(target,candidate.getName()).apply();
                discard(previous);
            } else {
                release();
                candidate.delete();
            }
            candidate = null;
        }
        activity.reply(id,success,error);
        show(visible,foregroundPage);
    }

    void theme(boolean dark) {
        this.dark = dark;
        if (activity.web != null) activity.web.setBackgroundColor(ready && candidate == null && valid(visible)
            ? Color.TRANSPARENT : dark ? Color.rgb(18,18,20) : Color.WHITE);
    }

    void show(String slot, boolean foreground) {
        if (destroyed) return;
        visible = valid(slot) ? slot : "";
        foregroundPage = foreground;
        if (candidate != null) return;
        ui.removeCallbacks(releaseIfHidden);
        String name = store.getString(visible,"");
        if (name.isEmpty()) {
            if (player != null) {
                visible = "";
                player.pause();
                theme(dark);
                ui.postDelayed(releaseIfHidden, 2000);
            }
            return;
        }
        if (!name.equals(loaded)) prepare(new File(directory,name));
        else { if (ready) reveal(); updatePlay(); }
    }

    private void reveal() {
        theme(dark);
        activity.evaluate("window.dispatchEvent(new CustomEvent('wallpaper-frame',{detail:"+JSONObject.quote(visible)+"}))");
    }

    private void prepare(File file) {
        release();
        try {
            loaded = file.getName();
            surface = new TextureView(activity);
            surface.setOpaque(false);
            surface.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob) -> fit());
            activity.rootContainer.addView(surface,0,new FrameLayout.LayoutParams(-1,-1));
            ExoPlayer next = new ExoPlayer.Builder(activity).build();
            player = next;
            next.setVolume(0f);
            next.setTrackSelectionParameters(next.getTrackSelectionParameters().buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_AUDIO,true)
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT,true).build());
            next.setVideoTextureView(surface);
            next.setRepeatMode(Player.REPEAT_MODE_ONE);
            next.addListener(new Player.Listener() {
                @Override public void onVideoSizeChanged(VideoSize size) {
                    if (player != next || size.height <= 0) return;
                    aspect = size.width * size.pixelWidthHeightRatio / size.height;
                    fit();
                }
                @Override public void onTracksChanged(androidx.media3.common.Tracks tracks) {
                    if (player == next && !tracks.isEmpty() && !tracks.isTypeSelected(C.TRACK_TYPE_VIDEO)) failed(next);
                }
                @Override public void onRenderedFirstFrame() {
                    if (player != next || ready) return;
                    ready = true;
                    if (candidate != null) ui.post(() -> {
                        if (player == next && candidate != null && !destroyed) finish(true,null);
                    });
                    else reveal();
                }
                @Override public void onPlaybackStateChanged(int state) {
                    if (state == Player.STATE_ENDED && !ready) failed(next);
                    if (state == Player.STATE_READY && !next.getCurrentTracks().isTypeSelected(C.TRACK_TYPE_VIDEO)) failed(next);
                }
                @Override public void onPlayerError(PlaybackException error) { failed(next); }
            });
            next.setMediaItem(MediaItem.fromUri(Uri.fromFile(file)));
            next.prepare();
            updatePlay();
        } catch (RuntimeException unsupported) { failed(player); }
    }

    private void failed(ExoPlayer failed) {
        ui.post(() -> {
            if (destroyed || player != failed) return;
            if (candidate != null) finish(false,"设备无法解码此视频，请换一个视频");
            else {
                release();
                activity.evaluate("window.dispatchEvent(new Event('wallpaper-error'))");
            }
        });
    }

    private void fit() {
        if (aspect <= 0 || surface == null || surface.getWidth() == 0 || surface.getHeight() == 0) return;
        float w = surface.getWidth(), h = surface.getHeight(), ratio = aspect * h / w;
        Matrix matrix = new Matrix();
        matrix.setScale(Math.max(1f,ratio),Math.max(1f,1f/ratio),w/2,h/2);
        surface.setTransform(matrix);
    }

    void resumed(boolean active) { resumed = active; updatePlay(); }

    private void updatePlay() {
        if (player != null) player.setPlayWhenReady(resumed && (foregroundPage || candidate != null));
    }

    private void release() {
        ready = false;
        aspect = 0;
        loaded = "";
        if (player != null) {
            ExoPlayer old = player;
            player = null;
            old.release();
        }
        if (surface != null) { activity.rootContainer.removeView(surface); surface = null; }
        theme(dark);
    }

    void destroy() {
        destroyed = true;
        ui.removeCallbacks(releaseIfHidden);
        io.shutdownNow();
        release();
        if (candidate != null) candidate.delete();
    }
}

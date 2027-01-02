package com.antunes.app;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.provider.Settings;
import android.widget.ProgressBar;
import androidx.core.content.FileProvider;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.*;
import java.net.*;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.concurrent.Executors;
import java.util.concurrent.ExecutorService;

final class MobileUpdater {
    private static final String REPO = "shiren23333/Antunes";
    private static final String RELEASES = "https://github.com/" + REPO + "/releases/";
    private static final String API = "https://api.github.com/repos/" + REPO + "/releases/latest";
    private final Activity host;
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private AlertDialog dialog;
    private boolean checking, interactive, downloading, waitingPermission;
    private File pending;
    private volatile boolean closed;
    private boolean cancelledCheck;
    private volatile int downloadID;

    MobileUpdater(Activity host) { this.host = host; }

    private static final class Offer {
        final String version, url, notes, digest;
        final long size;
        Offer(JSONObject json) throws Exception {
            String tag = json.getString("tag_name");
            if (!tag.matches("v?[0-9]{1,9}(\\.[0-9]{1,9}){1,3}")) throw new IOException();
            version = tag.replaceFirst("^v", "");
            notes = json.isNull("body") ? "" : json.optString("body").trim();
            String name = "Antunes-" + version + ".apk";
            JSONArray assets = json.getJSONArray("assets");
            JSONObject match = null;
            for (int i = 0; i < assets.length(); i++) {
                JSONObject item = assets.getJSONObject(i);
                if (name.equals(item.optString("name")) && "uploaded".equals(item.optString("state","uploaded"))) match = item;
            }
            url = match == null ? null : RELEASES + "download/" + tag + "/" + name;
            size = match == null ? 0 : match.optLong("size", 0);
            digest = match == null || match.isNull("digest") ? "" : match.optString("digest");
        }
        boolean newer() {
            String[] local = BuildConfig.VERSION_NAME.split("\\.");
            String[] remote = version.split("\\.");
            for (int i = 0; i < Math.max(local.length, remote.length); i++) {
                int a = i < remote.length ? Integer.parseInt(remote[i]) : 0;
                int b = i < local.length ? Integer.parseInt(local[i]) : 0;
                if (a != b) return a > b;
            }
            return false;
        }
    }

    private static HttpURLConnection open(String url) throws IOException {
        HttpURLConnection c = (HttpURLConnection)new URL(url).openConnection();
        c.setRequestProperty("User-Agent", "Antunes-Android/" + BuildConfig.VERSION_NAME);
        c.setUseCaches(false);
        c.setConnectTimeout(10000);
        c.setReadTimeout(20000);
        try {
            if (c.getResponseCode() != 200 || !"https".equals(c.getURL().getProtocol())) throw new IOException();
            return c;
        } catch (IOException e) { c.disconnect(); throw e; }
    }

    private static Offer read(String url) throws Exception {
        HttpURLConnection c = open(url);
        try (InputStream in = c.getInputStream(); ByteArrayOutputStream data = new ByteArrayOutputStream()) {
            byte[] buffer = new byte[8192];
            for (int n; (n = in.read(buffer)) != -1;) {
                if (data.size() + n > 2097152) throw new IOException();
                data.write(buffer, 0, n);
            }
            return new Offer(new JSONObject(data.toString("UTF-8")));
        } finally { c.disconnect(); }
    }

    private void post(Runnable action) {
        host.runOnUiThread(() -> {
            if (!closed && !host.isFinishing() && !host.isDestroyed()) action.run();
        });
    }

    private AlertDialog.Builder panel(String title, String message) {
        if (dialog != null) dialog.dismiss();
        return new AlertDialog.Builder(host).setTitle(title).setMessage(message);
    }

    private void error(String message) {
        dialog = panel(I18n.tr("更新未完成", "Update Incomplete"), message)
            .setPositiveButton(I18n.tr("查看发布页", "View Releases"), (d,w) -> {
                try { host.startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(RELEASES+"latest"))); }
                catch (RuntimeException ignored) {}
            }).setNegativeButton(I18n.tr("关闭", "Close"), null).show();
    }

    void check(boolean manual) {
        if (closed || downloading || waitingPermission) return;
        if (manual && !interactive) {
            interactive = true;
            cancelledCheck = false;
            dialog = panel(I18n.tr("检查更新", "Check for Updates"), I18n.tr("正在获取最新版本…", "Checking for latest version…")).setOnCancelListener(d -> { interactive = false; cancelledCheck = true; }).show();
        }
        if (checking) return;
        checking = true;
        worker.execute(() -> {
            try {
                Offer offer;
                try { offer = read(API); }
                catch (Exception unavailable) { offer = read(RELEASES+"latest/download/update.json"); }
                final Offer result = offer;
                boolean newer = offer.newer();
                post(() -> finish(result, newer));
            } catch (Exception e) { post(() -> finish(null, false)); }
        });
    }

    private void finish(Offer offer, boolean newer) {
        checking = false;
        if (cancelledCheck) return;
        boolean manual = interactive;
        interactive = false;
        if (offer == null || !newer || offer.url == null || offer.size <= 0) {
            if (!manual) return;
            if (offer == null) error(I18n.tr("无法获取最新版本，请稍后重试。", "Unable to fetch the latest version. Please try again later."));
            else if (!newer) dialog = panel(I18n.tr("已是最新版本", "Up to Date"), "Antunes " + BuildConfig.VERSION_NAME)
                .setPositiveButton(I18n.tr("完成", "Done"), null).show();
            else error(I18n.tr("新版本暂未提供 Android 安装包。", "No Android package is available for this release yet."));
            return;
        }
        var prefs = host.getSharedPreferences("mobileUpdates", 0);
        if (!manual && offer.version.equals(prefs.getString("ignored", ""))) return;
        dialog = panel(I18n.tr("发现新版本 ", "New Version ") + offer.version, I18n.tr("当前版本 ", "Current version ") + BuildConfig.VERSION_NAME + "\n\n" +
            (offer.notes.isEmpty() ? I18n.tr("本次更新暂无说明", "No release notes provided.") : offer.notes))
            .setPositiveButton(I18n.tr("立即更新", "Update Now"), (d,w) -> download(offer))
            .setNegativeButton(I18n.tr("稍后", "Later"), null)
            .setNeutralButton(I18n.tr("忽略此版本", "Skip Version"), (d,w) -> prefs.edit().putString("ignored", offer.version).apply()).show();
    }

    private void download(Offer offer) {
        if (!offer.digest.matches("(?i)sha256:[0-9a-f]{64}")) {
            error(I18n.tr("新版本缺少有效的 SHA-256 校验信息，请稍后重试。", "Missing valid SHA-256 checksum for this release. Please try again later."));
            return;
        }
        downloading = true;
        int id = ++downloadID;
        ProgressBar bar = new ProgressBar(host, null, android.R.attr.progressBarStyleHorizontal);
        bar.setMax(100);
        dialog = panel(I18n.tr("正在下载", "Downloading"), "Antunes " + offer.version).setView(bar).setCancelable(false)
            .setNegativeButton(I18n.tr("取消下载", "Cancel Download"), (d,w) -> { downloadID++; downloading = false; }).show();
        worker.execute(() -> {
            File file = new File(host.getCacheDir(), "updates/Antunes-" + offer.version + ".apk");
            try {
                file.getParentFile().mkdirs();
                MessageDigest sha = MessageDigest.getInstance("SHA-256");
                HttpURLConnection c = open(offer.url);
                long count = 0;
                try (InputStream in = c.getInputStream(); OutputStream out = new FileOutputStream(file)) {
                    byte[] buffer = new byte[65536];
                    int last = -1;
                    for (int n; (n = in.read(buffer)) != -1;) {
                        count += n;
                        if (closed || id != downloadID || count > offer.size) throw new IOException();
                        out.write(buffer, 0, n);
                        sha.update(buffer, 0, n);
                        int percent = (int)(100L * count / offer.size);
                        if (last != percent) {
                            last = percent;
                            post(() -> { if (id != downloadID) return; bar.setProgress(percent); dialog.setTitle(I18n.tr("正在下载 ", "Downloading ") + percent + "%"); });
                        }
                    }
                } finally { c.disconnect(); }
                StringBuilder hash = new StringBuilder("sha256:");
                for (byte b : sha.digest()) hash.append(String.format("%02x", b & 255));
                if (count != offer.size || !offer.digest.equalsIgnoreCase(hash.toString()))
                    throw new IOException();
                PackageManager pm = host.getPackageManager();
                PackageInfo apk = pm.getPackageArchiveInfo(file.getPath(), PackageManager.GET_SIGNING_CERTIFICATES);
                PackageInfo local = pm.getPackageInfo(host.getPackageName(), PackageManager.GET_SIGNING_CERTIFICATES);
                if (apk == null || !host.getPackageName().equals(apk.packageName) || !offer.version.equals(apk.versionName)
                    || apk.getLongVersionCode() <= local.getLongVersionCode() || apk.signingInfo == null
                    || !Arrays.equals(apk.signingInfo.getApkContentsSigners(), local.signingInfo.getApkContentsSigners()))
                    throw new IOException();
                post(() -> { if (id != downloadID) return; downloading = false; dialog.dismiss(); pending = file; install(); });
            } catch (Exception e) {
                file.delete();
                post(() -> { if (id != downloadID) return; downloading = false; error(I18n.tr("下载失败或安装包校验未通过，请检查网络、版本及签名。", "Download failed or package verification failed. Please check your network, version, and signature.")); });
            }
        });
    }

    private void install() {
        try {
            if (!host.getPackageManager().canRequestPackageInstalls()) {
                dialog = panel(I18n.tr("允许安装应用", "Allow App Installs"), I18n.tr("请在系统设置允许 Antunes 安装应用，返回后继续安装。", "Please allow Antunes to install apps in System Settings, then return to continue."))
                    .setPositiveButton(I18n.tr("前往设置", "Open Settings"), (d,w) -> {
                        try {
                            waitingPermission = true;
                            host.startActivity(new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:" + host.getPackageName())));
                        } catch (RuntimeException e) { waitingPermission = false; error(I18n.tr("无法打开安装权限设置。", "Unable to open install permission settings.")); }
                    }).setNegativeButton(I18n.tr("取消", "Cancel"), null).show();
                return;
            }
            Uri uri = FileProvider.getUriForFile(host, host.getPackageName()+".updates", pending);
            host.startActivity(new Intent(Intent.ACTION_VIEW).setDataAndType(uri, "application/vnd.android.package-archive")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
        } catch (RuntimeException e) { error(I18n.tr("无法打开系统安装器。", "Unable to open the system installer.")); }
    }

    void resume() {
        if (!waitingPermission) return;
        waitingPermission = false;
        if (host.getPackageManager().canRequestPackageInstalls()) install();
        else error(I18n.tr("尚未允许安装应用。", "App installation permission has not been granted."));
    }

    void close() {
        closed = true;
        if (dialog != null) dialog.dismiss();
        worker.shutdownNow();
    }
}

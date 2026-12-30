package com.antunes.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.HttpURLConnection;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * 局域网 DLNA 投送服务（Android 端）：SSDP 组播/单播发现 + 手动 IP 多端口探测 +
 * UPnP AVTransport SOAP 播放控制 + 本地音频 HTTP Range 流服务。
 */
final class DlnaCastService {
    private static final String TAG = "AntunesDLNA";
    private static final String PREFS_NAME = "antunes_dlna";
    private static final String KEY_MANUAL = "manual_devices_v1";

    static final class Device {
        final String id;
        final String name;
        final String host;
        final int port;
        final String locationUrl;
        final String avTransportUrl;
        final String renderingControlUrl;
        final boolean manual;

        Device(String id, String name, String host, int port, String locationUrl,
               String avTransportUrl, String renderingControlUrl, boolean manual) {
            this.id = id;
            this.name = name;
            this.host = host;
            this.port = port;
            this.locationUrl = locationUrl;
            this.avTransportUrl = avTransportUrl;
            this.renderingControlUrl = renderingControlUrl;
            this.manual = manual;
        }

        JSONObject toJson() {
            JSONObject o = new JSONObject();
            try {
                o.put("id", id);
                o.put("name", name);
                o.put("host", host);
                o.put("port", port);
                o.put("locationUrl", locationUrl);
                o.put("avTransportUrl", avTransportUrl);
                o.put("renderingControlUrl", renderingControlUrl == null ? "" : renderingControlUrl);
                o.put("manual", manual);
            } catch (Exception ignored) {}
            return o;
        }

        static Device fromJson(JSONObject o) {
            if (o == null) return null;
            String id = o.optString("id", "");
            String av = o.optString("avTransportUrl", "");
            if (id.isEmpty() || av.isEmpty()) return null;
            return new Device(
                    id,
                    o.optString("name", o.optString("host", "DLNA 音箱")),
                    o.optString("host", ""),
                    o.optInt("port", 80),
                    o.optString("locationUrl", ""),
                    av,
                    o.optString("renderingControlUrl", ""),
                    o.optBoolean("manual", true)
            );
        }
    }

    private static final DlnaCastService INSTANCE = new DlnaCastService();
    static DlnaCastService get() { return INSTANCE; }

    private final ExecutorService netExec = Executors.newCachedThreadPool();
    private final List<Device> discovered = new CopyOnWriteArrayList<>();
    private final List<Device> manual = new CopyOnWriteArrayList<>();
    private final LocalHttpServer localServer = new LocalHttpServer();

    private volatile Context appContext;
    private volatile boolean manualLoaded = false;
    private volatile Device connectedDevice = null;
    private volatile boolean scanning = false;
    private volatile String statusMessage = "";
    private volatile String lastCastKey = "";

    private DlnaCastService() {}

    void init(Context ctx) {
        if (ctx != null && appContext == null) {
            appContext = ctx.getApplicationContext();
        }
        ensureManualLoaded();
    }

    boolean isCasting() {
        return connectedDevice != null;
    }

    Device getConnectedDevice() {
        return connectedDevice;
    }

    JSONObject snapshot(Context ctx) {
        init(ctx);
        JSONObject res = new JSONObject();
        JSONArray list = new JSONArray();
        Map<String, Device> merged = new LinkedHashMap<>();
        for (Device d : discovered) merged.put(d.id, d);
        for (Device d : manual) {
            if (!merged.containsKey(d.id)) merged.put(d.id, d);
        }
        for (Device d : merged.values()) list.put(d.toJson());
        try {
            res.put("devices", list);
            res.put("connectedId", connectedDevice != null ? connectedDevice.id : "");
            res.put("connectedName", connectedDevice != null ? connectedDevice.name : "");
            res.put("scanning", scanning);
            res.put("message", statusMessage == null ? "" : statusMessage);
        } catch (Exception ignored) {}
        return res;
    }

    JSONObject scanSync(Context ctx) {
        init(ctx);
        scanning = true;
        statusMessage = "";
        try {
            List<String> locations = ssdpSearch("239.255.255.250", 2200);
            List<Future<Device>> futures = new ArrayList<>();
            for (String loc : locations) {
                futures.add(netExec.submit(() -> fetchDescription(loc, false)));
            }
            Map<String, Device> found = new LinkedHashMap<>();
            for (Future<Device> f : futures) {
                try {
                    Device d = f.get();
                    if (d != null) found.put(d.id, d);
                } catch (Exception ignored) {}
            }
            List<Device> sorted = new ArrayList<>(found.values());
            Collections.sort(sorted, (a, b) -> a.name.compareToIgnoreCase(b.name));
            discovered.clear();
            discovered.addAll(sorted);
        } finally {
            scanning = false;
        }
        return snapshot(ctx);
    }

    JSONObject addManualSync(Context ctx, String rawInput) {
        init(ctx);
        String trimmed = rawInput == null ? "" : rawInput.trim();
        if (trimmed.isEmpty()) {
            statusMessage = "请输入音箱 IP 地址";
            return snapshot(ctx);
        }
        Device found = probeManualTarget(trimmed);
        if (found != null) {
            List<Device> next = new ArrayList<>();
            for (Device d : manual) {
                if (!d.id.equals(found.id) && !(d.host.equals(found.host) && d.port == found.port)) {
                    next.add(d);
                }
            }
            next.add(found);
            manual.clear();
            manual.addAll(next);
            saveManual();
            statusMessage = "已添加「" + found.name + "」";
        } else {
            statusMessage = "未在 " + trimmed + " 发现支持 DLNA 的音箱，请确认已开启 DLNA 且在同一 Wi-Fi";
        }
        return snapshot(ctx);
    }

    JSONObject removeManual(Context ctx, String id) {
        init(ctx);
        if (connectedDevice != null && connectedDevice.id.equals(id)) {
            disconnect(ctx);
        }
        List<Device> next = new ArrayList<>();
        for (Device d : manual) {
            if (!d.id.equals(id)) next.add(d);
        }
        manual.clear();
        manual.addAll(next);
        saveManual();
        return snapshot(ctx);
    }

    JSONObject connect(Context ctx, String deviceId) {
        init(ctx);
        Device target = findDeviceById(deviceId);
        if (target == null) {
            statusMessage = "未找到该 DLNA 设备";
            return snapshot(ctx);
        }
        Device prev = connectedDevice;
        if (prev != null && prev.id.equals(target.id)) {
            return disconnect(ctx);
        }
        if (prev != null) {
            final String prevUrl = prev.avTransportUrl;
            netExec.execute(() -> {
                try { sendSoap(prevUrl, "Stop", "<InstanceID>0</InstanceID>"); } catch (Exception ignored) {}
            });
        }
        connectedDevice = target;
        lastCastKey = "";
        statusMessage = "";
        notifyPlaybackMute(true);
        castCurrentTrackIfReady();
        return snapshot(ctx);
    }

    JSONObject disconnect(Context ctx) {
        init(ctx);
        Device prev = connectedDevice;
        connectedDevice = null;
        lastCastKey = "";
        statusMessage = "";
        localServer.stop();
        notifyPlaybackMute(false);
        if (prev != null) {
            final String prevUrl = prev.avTransportUrl;
            netExec.execute(() -> {
                try { sendSoap(prevUrl, "Stop", "<InstanceID>0</InstanceID>"); } catch (Exception ignored) {}
            });
        }
        return snapshot(ctx);
    }

    private void notifyPlaybackMute(boolean muted) {
        PlaybackService.Engine svc = PlaybackService.current;
        if (svc != null) {
            svc.handler.post(() -> svc.host.each(PlaybackService.Engine::refreshDlnaMute));
        }
    }

    private void castCurrentTrackIfReady() {
        PlaybackService.Engine svc = PlaybackService.current;
        if (svc == null) return;
        svc.handler.post(() -> {
            PlaybackService.Engine active = PlaybackService.current;
            if (active != null) active.pushCurrentToDlna();
        });
    }

    // MARK: - PlaybackService Hooks

    void onStreamChanged(String url, boolean isLocal, String mimeType, String title, String artist,
                         String album, String artUrl, long trackId, boolean autoPlay, long posMs) {
        Device dev = connectedDevice;
        if (dev == null || url == null || url.isEmpty()) return;
        String key = dev.id + "|" + trackId + "|" + url;
        if (key.equals(lastCastKey)) return;
        lastCastKey = key;

        netExec.execute(() -> {
            try {
                String resolvedMime = (mimeType != null && !mimeType.isEmpty()) ? mimeType : guessMime(url);
                String castUrl = url;
                if (isLocal || url.startsWith("file://") || url.startsWith("/")) {
                    String path = url.startsWith("file://") ? new URL(url).getPath() : url;
                    castUrl = localServer.serve(new File(path), resolvedMime);
                    if (castUrl == null) {
                        statusMessage = "无法为本地音频建立局域网连接，请确认已接入 Wi-Fi";
                        return;
                    }
                }
                String didl = buildDidl(trackId, title, artist, album, artUrl, castUrl, resolvedMime);
                String setUriBody = "<InstanceID>0</InstanceID>"
                        + "<CurrentURI>" + xmlEscape(castUrl) + "</CurrentURI>"
                        + "<CurrentURIMetaData>" + xmlEscape(didl) + "</CurrentURIMetaData>";
                try { sendSoap(dev.avTransportUrl, "Stop", "<InstanceID>0</InstanceID>"); } catch (Exception ignored) {}
                sendSoap(dev.avTransportUrl, "SetAVTransportURI", setUriBody);
                if (autoPlay) {
                    sendSoap(dev.avTransportUrl, "Play", "<InstanceID>0</InstanceID><Speed>1</Speed>");
                    if (posMs >= 2000) {
                        Thread.sleep(350);
                        String seekBody = "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>"
                                + formatTime(posMs / 1000) + "</Target>";
                        try { sendSoap(dev.avTransportUrl, "Seek", seekBody); } catch (Exception ignored) {}
                    }
                }
                statusMessage = "";
            } catch (Exception e) {
                Log.w(TAG, "DLNA cast failed", e);
                statusMessage = "投送到「" + dev.name + "」失败：" + e.getMessage();
            }
        });
    }

    void onPlayingChanged(boolean playing) {
        Device dev = connectedDevice;
        if (dev == null) return;
        final String action = playing ? "Play" : "Pause";
        final String body = playing ? "<InstanceID>0</InstanceID><Speed>1</Speed>" : "<InstanceID>0</InstanceID>";
        netExec.execute(() -> {
            try { sendSoap(dev.avTransportUrl, action, body); } catch (Exception ignored) {}
        });
    }

    void onSeeked(long posMs) {
        Device dev = connectedDevice;
        if (dev == null) return;
        final String body = "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>"
                + formatTime(Math.max(0, posMs / 1000)) + "</Target>";
        netExec.execute(() -> {
            try { sendSoap(dev.avTransportUrl, "Seek", body); } catch (Exception ignored) {}
        });
    }

    // MARK: - Helpers & Storage

    private Device findDeviceById(String id) {
        if (id == null || id.isEmpty()) return null;
        for (Device d : discovered) if (id.equals(d.id)) return d;
        for (Device d : manual) if (id.equals(d.id)) return d;
        return null;
    }

    private synchronized void ensureManualLoaded() {
        if (manualLoaded || appContext == null) return;
        manualLoaded = true;
        try {
            SharedPreferences sp = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
            String raw = sp.getString(KEY_MANUAL, "[]");
            JSONArray arr = new JSONArray(raw);
            manual.clear();
            for (int i = 0; i < arr.length(); i++) {
                Device d = Device.fromJson(arr.optJSONObject(i));
                if (d != null) manual.add(d);
            }
        } catch (Exception ignored) {}
    }

    private synchronized void saveManual() {
        if (appContext == null) return;
        JSONArray arr = new JSONArray();
        for (Device d : manual) arr.put(d.toJson());
        appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit().putString(KEY_MANUAL, arr.toString()).apply();
    }

    // MARK: - SSDP & XML Parsing

    private static List<String> ssdpSearch(String targetHost, int timeoutMs) {
        Set<String> locations = new LinkedHashSet<>();
        DatagramSocket socket = null;
        try {
            socket = new DatagramSocket();
            socket.setReuseAddress(true);
            socket.setSoTimeout(250);
            InetAddress addr = InetAddress.getByName(targetHost);
            String[] targets = {
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "urn:schemas-upnp-org:device:MediaRenderer:1"
            };
            for (String st : targets) {
                String msg = "M-SEARCH * HTTP/1.1\r\n"
                        + "HOST: " + targetHost + ":1900\r\n"
                        + "MAN: \"ssdp:discover\"\r\n"
                        + "MX: 2\r\n"
                        + "ST: " + st + "\r\n\r\n";
                byte[] data = msg.getBytes(StandardCharsets.UTF_8);
                socket.send(new DatagramPacket(data, data.length, addr, 1900));
            }
            long deadline = System.currentTimeMillis() + timeoutMs;
            byte[] buf = new byte[4096];
            while (System.currentTimeMillis() < deadline) {
                try {
                    DatagramPacket pkt = new DatagramPacket(buf, buf.length);
                    socket.receive(pkt);
                    String text = new String(pkt.getData(), 0, pkt.getLength(), StandardCharsets.UTF_8);
                    for (String line : text.split("\\r?\\n")) {
                        String trimmed = line.trim();
                        if (trimmed.toLowerCase(Locale.US).startsWith("location:")) {
                            String url = trimmed.substring("location:".length()).trim();
                            if (url.toLowerCase(Locale.US).startsWith("http://")) {
                                locations.add(url);
                            }
                        }
                    }
                } catch (Exception ignored) {}
            }
        } catch (Exception ignored) {
        } finally {
            if (socket != null) socket.close();
        }
        return new ArrayList<>(locations);
    }

    private Device probeManualTarget(String input) {
        if (input.toLowerCase(Locale.US).startsWith("http://")) {
            Device d = fetchDescription(input, true);
            if (d != null) return d;
        }
        String host = input;
        Integer explicitPort = null;
        int colon = input.indexOf(':');
        if (colon > 0) {
            host = input.substring(0, colon);
            try { explicitPort = Integer.parseInt(input.substring(colon + 1)); } catch (Exception ignored) {}
        }
        for (String loc : ssdpSearch(host, 1200)) {
            Device d = fetchDescription(loc, true);
            if (d != null) return d;
        }
        int[] ports = explicitPort != null
                ? new int[]{explicitPort}
                : new int[]{49152, 49153, 49154, 38400, 1400, 5200, 8080, 9197, 1990};
        String[] paths = {"/description.xml", "/desc.xml", "/upnp/desc.xml", "/xml/device_description.xml", "/dmr/description.xml", "/rootDesc.xml"};
        List<Future<Device>> futures = new ArrayList<>();
        for (int p : ports) {
            for (String path : paths) {
                final String url = "http://" + host + ":" + p + path;
                futures.add(netExec.submit(() -> fetchDescription(url, true)));
            }
        }
        for (Future<Device> f : futures) {
            try {
                Device d = f.get();
                if (d != null) return d;
            } catch (Exception ignored) {}
        }
        return null;
    }

    private static Device fetchDescription(String locationUrl, boolean isManual) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(locationUrl);
            conn = (HttpURLConnection) url.openConnection();
            conn.setConnectTimeout(2200);
            conn.setReadTimeout(2800);
            if (conn.getResponseCode() < 200 || conn.getResponseCode() >= 300) return null;
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            try (InputStream in = conn.getInputStream()) {
                byte[] buf = new byte[4096];
                int n;
                while ((n = in.read(buf)) >= 0) bos.write(buf, 0, n);
            }
            String xml = bos.toString("UTF-8");
            return parseXml(xml, url, isManual);
        } catch (Exception e) {
            return null;
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    private static String firstTag(String tag, String xml) {
        Pattern p = Pattern.compile("<(?:[a-zA-Z0-9_-]+:)?" + tag + "[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9_-]+:)?" + tag + ">", Pattern.CASE_INSENSITIVE);
        Matcher m = p.matcher(xml);
        return m.find() ? m.group(1).trim() : null;
    }

    private static Device parseXml(String xml, URL locationUrl, boolean isManual) {
        Pattern sp = Pattern.compile("<(?:[a-zA-Z0-9_-]+:)?service[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9_-]+:)?service>", Pattern.CASE_INSENSITIVE);
        Matcher sm = sp.matcher(xml);
        String avControl = null;
        String rcControl = null;
        while (sm.find()) {
            String block = sm.group(1);
            String st = firstTag("serviceType", block);
            String cu = firstTag("controlURL", block);
            if (st == null || cu == null || cu.isEmpty()) continue;
            try {
                String resolved = new URL(locationUrl, cu).toString();
                String low = st.toLowerCase(Locale.US);
                if (low.contains("avtransport")) avControl = resolved;
                else if (low.contains("renderingcontrol")) rcControl = resolved;
            } catch (Exception ignored) {}
        }
        if (avControl == null) return null;
        String name = firstTag("friendlyName", xml);
        if (name == null || name.isEmpty()) name = locationUrl.getHost();
        else name = xmlUnescape(name);
        String udn = firstTag("UDN", xml);
        if (udn == null || udn.isEmpty()) udn = avControl;
        int port = locationUrl.getPort() > 0 ? locationUrl.getPort() : 80;
        return new Device(udn, name, locationUrl.getHost(), port, locationUrl.toString(), avControl, rcControl, isManual);
    }

    private static void sendSoap(String controlUrl, String action, String body) throws IOException {
        String service = "urn:schemas-upnp-org:service:AVTransport:1";
        String envelope = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
                + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
                + "<s:Body><u:" + action + " xmlns:u=\"" + service + "\">"
                + body
                + "</u:" + action + "></s:Body></s:Envelope>";
        HttpURLConnection conn = (HttpURLConnection) new URL(controlUrl).openConnection();
        conn.setRequestMethod("POST");
        conn.setConnectTimeout(5000);
        conn.setReadTimeout(6000);
        conn.setDoOutput(true);
        conn.setRequestProperty("Content-Type", "text/xml; charset=\"utf-8\"");
        conn.setRequestProperty("SOAPACTION", "\"" + service + "#" + action + "\"");
        try {
            try (OutputStream out = conn.getOutputStream()) {
                out.write(envelope.getBytes(StandardCharsets.UTF_8));
            }
            int code = conn.getResponseCode();
            if (code < 200 || code >= 300) {
                throw new IOException("设备响应异常 (" + code + ")");
            }
        } finally {
            conn.disconnect();
        }
    }

    private static String guessMime(String url) {
        String low = url.toLowerCase(Locale.US);
        if (low.contains(".flac")) return "audio/flac";
        if (low.contains(".m4a") || low.contains(".aac")) return "audio/mp4";
        return "audio/mpeg";
    }

    private static String buildDidl(long id, String title, String artist, String album, String artUrl, String mediaUrl, String mime) {
        String artTag = (artUrl != null && !artUrl.isEmpty())
                ? "<upnp:albumArtURI>" + xmlEscape(artUrl) + "</upnp:albumArtURI>" : "";
        return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">"
                + "<item id=\"" + id + "\" parentID=\"0\" restricted=\"1\">"
                + "<dc:title>" + xmlEscape(title == null ? "" : title) + "</dc:title>"
                + "<upnp:artist>" + xmlEscape(artist == null ? "" : artist) + "</upnp:artist>"
                + "<upnp:album>" + xmlEscape(album == null ? "" : album) + "</upnp:album>"
                + artTag
                + "<upnp:class>object.item.audioItem.musicTrack</upnp:class>"
                + "<res protocolInfo=\"http-get:*:" + mime + ":*\">" + xmlEscape(mediaUrl) + "</res>"
                + "</item></DIDL-Lite>";
    }

    private static String formatTime(long totalSeconds) {
        long h = totalSeconds / 3600;
        long m = (totalSeconds % 3600) / 60;
        long s = totalSeconds % 60;
        return String.format(Locale.US, "%02d:%02d:%02d", h, m, s);
    }

    private static String xmlEscape(String s) {
        return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
                .replace("\"", "&quot;").replace("'", "&apos;");
    }

    private static String xmlUnescape(String s) {
        return s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"")
                .replace("&apos;", "'").replace("&amp;", "&");
    }

    // MARK: - Local HTTP File Server

    private static final class LocalHttpServer {
        private ServerSocket server;
        private volatile File currentFile;
        private volatile String currentToken;
        private volatile String currentMime;
        private final ExecutorService workers = Executors.newCachedThreadPool();

        synchronized String serve(File file, String mime) {
            if (file == null || !file.isFile()) return null;
            String ip = wifiIp();
            if (ip == null) return null;
            ensureStarted();
            if (server == null || server.isClosed()) return null;
            currentFile = file;
            currentMime = mime;
            currentToken = UUID.randomUUID().toString();
            String name = file.getName();
            int dot = name.lastIndexOf('.');
            String ext = dot > 0 ? name.substring(dot) : ".mp3";
            return "http://" + ip + ":" + server.getLocalPort() + "/" + currentToken + ext;
        }

        synchronized void stop() {
            currentFile = null;
            currentToken = null;
            if (server != null) {
                try { server.close(); } catch (Exception ignored) {}
                server = null;
            }
        }

        private void ensureStarted() {
            if (server != null && !server.isClosed()) return;
            try {
                server = new ServerSocket(0);
                final ServerSocket s = server;
                workers.execute(() -> {
                    while (!s.isClosed()) {
                        try {
                            Socket client = s.accept();
                            workers.execute(() -> handleClient(client));
                        } catch (Exception ignored) { break; }
                    }
                });
            } catch (Exception ignored) {}
        }

        private void handleClient(Socket client) {
            try (Socket s = client;
                 BufferedReader reader = new BufferedReader(new InputStreamReader(s.getInputStream(), StandardCharsets.UTF_8));
                 OutputStream out = s.getOutputStream()) {
                String reqLine = reader.readLine();
                if (reqLine == null) return;
                String[] parts = reqLine.split(" ");
                String method = parts.length > 0 ? parts[0] : "GET";
                String path = parts.length > 1 ? parts[1] : "/";
                String rangeHeader = null;
                String line;
                while ((line = reader.readLine()) != null && !line.isEmpty()) {
                    if (line.toLowerCase(Locale.US).startsWith("range:")) {
                        rangeHeader = line.substring("range:".length()).trim();
                    }
                }
                File f = currentFile;
                String tok = currentToken;
                String mime = currentMime;
                if (f == null || tok == null || !path.contains(tok) || !f.isFile()) {
                    out.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".getBytes(StandardCharsets.UTF_8));
                    return;
                }
                long fileSize = f.length();
                long start = 0, end = fileSize - 1;
                boolean partial = false;
                if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                    String[] b = rangeHeader.substring("bytes=".length()).split("-", -1);
                    if (b.length > 0 && !b[0].isEmpty()) {
                        start = Math.max(0, Math.min(Long.parseLong(b[0]), fileSize - 1));
                        partial = true;
                    }
                    if (b.length > 1 && !b[1].isEmpty()) {
                        end = Math.max(start, Math.min(Long.parseLong(b[1]), fileSize - 1));
                    }
                }
                long length = end - start + 1;
                StringBuilder hdr = new StringBuilder();
                hdr.append(partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n");
                hdr.append("Content-Type: ").append(mime).append("\r\n");
                hdr.append("Accept-Ranges: bytes\r\n");
                hdr.append("Content-Length: ").append(length).append("\r\n");
                if (partial) {
                    hdr.append("Content-Range: bytes ").append(start).append("-").append(end).append("/").append(fileSize).append("\r\n");
                }
                hdr.append("Connection: close\r\n\r\n");
                out.write(hdr.toString().getBytes(StandardCharsets.UTF_8));
                if ("HEAD".equalsIgnoreCase(method)) return;
                try (RandomAccessFile raf = new RandomAccessFile(f, "r")) {
                    raf.seek(start);
                    byte[] buf = new byte[65536];
                    long left = length;
                    while (left > 0) {
                        int n = raf.read(buf, 0, (int) Math.min(buf.length, left));
                        if (n <= 0) break;
                        out.write(buf, 0, n);
                        left -= n;
                    }
                }
            } catch (Exception ignored) {}
        }

        private static String wifiIp() {
            try {
                Enumeration<NetworkInterface> ifaces = NetworkInterface.getNetworkInterfaces();
                String fallback = null;
                while (ifaces != null && ifaces.hasMoreElements()) {
                    NetworkInterface nif = ifaces.nextElement();
                    if (!nif.isUp() || nif.isLoopback()) continue;
                    Enumeration<InetAddress> addrs = nif.getInetAddresses();
                    while (addrs.hasMoreElements()) {
                        InetAddress addr = addrs.nextElement();
                        if (addr instanceof Inet4Address && !addr.isLoopbackAddress()) {
                            String ip = addr.getHostAddress();
                            if (nif.getName().startsWith("wlan")) return ip;
                            if (fallback == null) fallback = ip;
                        }
                    }
                }
                return fallback;
            } catch (Exception e) {
                return null;
            }
        }
    }
}

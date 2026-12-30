package com.antunes.app;

import android.app.Activity;
import android.app.Dialog;
import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.CookieManager;
import android.webkit.JavascriptInterface;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * 汽水音乐扫码登录专用 WebView（1:1 复刻 iOS QishuiPassportSession）。
 * 在 https://api.qishui.com/ 同源环境下加载字节官方 bdms.js 并签名请求
 * /passport/web/get_qrcode/ 与 /passport/web/check_qrconnect/，
 * 遇到 2046 安全验证时弹出可见 WebView 对话框完成官方二次验证。
 */
final class QishuiPassportWeb {
    private static final String BASE64URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    private static final String PREF_PASSPORT = "antunes_qishui_passport";
    private final Activity activity;
    private final ViewGroup container;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private volatile WebView webView;
    private Dialog verifyDialog;
    private volatile boolean initialized = false;
    private volatile boolean smsSessionActive = false;
    private final AtomicInteger seq = new AtomicInteger(0);
    private final Map<String, CompletableFuture<String>> pending = new ConcurrentHashMap<>();
    private final Object flowLock = new Object();
    private volatile long flowGen = 0L;
    private final String deviceId;
    private final String installId;
    private final String portraitId;
    /** 每个 token 一份轮询状态，对应 iOS QishuiMusicAPI.QRFlow。 */
    private static final class QrFlow {
        long expiresAtMs;
        boolean scanned;
        int transientFailures;
        long nextPollAtMs;
    }
    private final Map<String, QrFlow> flows = new ConcurrentHashMap<>();

    QishuiPassportWeb(Activity activity, ViewGroup container) {
        this.activity = activity;
        this.container = container;
        SharedPreferences sp = activity.getSharedPreferences(PREF_PASSPORT, Context.MODE_PRIVATE);
        this.deviceId = loadOrCreateDigits(sp, "device_id", 16);
        this.installId = loadOrCreateDigits(sp, "install_id", 15);
        this.portraitId = loadOrCreatePortraitId(sp);
    }

    private static String loadOrCreateDigits(SharedPreferences sp, String key, int length) {
        String saved = sp.getString(key, "");
        if (saved != null && saved.length() == length) {
            boolean allDigits = true;
            for (int i = 0; i < length; i++) {
                char ch = saved.charAt(i);
                if (ch < '0' || ch > '9') { allDigits = false; break; }
            }
            if (allDigits) return saved;
        }
        SecureRandom rng = new SecureRandom();
        StringBuilder sb = new StringBuilder(length);
        sb.append((char) ('1' + rng.nextInt(9)));
        for (int i = 1; i < length; i++) sb.append((char) ('0' + rng.nextInt(10)));
        String val = sb.toString();
        sp.edit().putString(key, val).apply();
        return val;
    }

    private static String loadOrCreatePortraitId(SharedPreferences sp) {
        String saved = sp.getString("portrait_id", "");
        if (saved != null && saved.endsWith(".login") && saved.length() > 10) return saved;
        String val = UUID.randomUUID().toString().toLowerCase(Locale.ROOT) + ".login";
        sp.edit().putString("portrait_id", val).apply();
        return val;
    }

    JSONObject startQR() throws Exception {
        long gen = ++flowGen;
        cancelPending();
        synchronized (flowLock) {
            if (gen != flowGen) throw new IOException("汽水二维码请求已取消");
            flows.clear();
            smsSessionActive = false;
            closeSync();
            clearQishuiPassportCookies();
            ensureReady();
            String url = "https://api.qishui.com/passport/web/get_qrcode/"
                + "?aid=386088&passport_jssdk_version=2.4.13&passport_jssdk_type=normal"
                + "&is_from_ttaccountsdk=1&next=https%3A%2F%2Fapi.qishui.com"
                + "&need_logo=false&need_short_url=false&is_new_login=1";
            JSONObject resp = sendInPage("GET", url, null);
            JSONObject data = resp.optJSONObject("data");
            if (data == null) data = resp;
            String token = data.optString("token", "");
            String indexUrl = data.optString("qrcode_index_url", "");
            if (token.isEmpty() || indexUrl.isEmpty()) {
                throw new IOException("汽水二维码获取失败，请稍后重试");
            }
            String scanUrl = rewriteScanLoginUrl(indexUrl);
            QrFlow flow = new QrFlow();
            flow.expiresAtMs = qrExpiration(data.opt("expire_time"));
            flows.put(token, flow);
            JSONObject out = new JSONObject();
            out.put("key", token);
            out.put("url", scanUrl);
            return out;
        }
    }

    /**
     * 与 iOS QishuiMusicAPI.scanLoginURL 完全一致：
     * Passport 返回的 qrcode_index_url 指向已下线的 sdk-next 页面，汽水手机端扫码会报「系统繁忙」；
     * 必须提取其中的 scan token，改写为 PC 端扫码路由 /light/invoke/scan_login，并保留 '+' 为 '%2B'。
     */
    private static String rewriteScanLoginUrl(String indexUrl) throws IOException {
        try {
            android.net.Uri src = android.net.Uri.parse(indexUrl);
            String scheme = src.getScheme();
            String host = src.getHost();
            String scanToken = extractRawQueryParam(src.getEncodedQuery(), "token");
            if (scanToken == null || scanToken.isEmpty()) scanToken = src.getQueryParameter("token");
            if ("https".equalsIgnoreCase(scheme) && "bff-pc.qishui.com".equalsIgnoreCase(host)
                && scanToken != null && !scanToken.isEmpty()) {
                return "https://bff-pc.qishui.com/light/invoke/scan_login"
                    + "?token=" + enc(scanToken)
                    + "&os=Windows&computer_name=" + enc("Antunes");
            }
        } catch (Exception ignored) {}
        return indexUrl;
    }

    private static String extractRawQueryParam(String encodedQuery, String name) {
        if (encodedQuery == null || encodedQuery.isEmpty()) return null;
        for (String pair : encodedQuery.split("&")) {
            int eq = pair.indexOf('=');
            if (eq <= 0) continue;
            String k = pair.substring(0, eq);
            if (!name.equals(k)) continue;
            String rawVal = pair.substring(eq + 1);
            try {
                // 不把 '+' 转成空格，完整保留 token 中的 '+'
                return java.net.URLDecoder.decode(rawVal.replace("+", "%2B"), "UTF-8");
            } catch (Exception ignored) {
                return rawVal;
            }
        }
        return null;
    }

    JSONObject pollQR(String token, ExtraPlatformAuth extraAuth, int otherPlatformCount) throws Exception {
        synchronized (flowLock) {
            long gen = flowGen;
            QrFlow flow = flows.get(token);
            if (flow == null) return state("expired");
            long nowMs = System.currentTimeMillis();
            if (nowMs >= flow.expiresAtMs) {
                flows.remove(token);
                return state("expired");
            }
            // iOS 在退避窗口内统一返回 processing，由页面继续轮询同一 token。
            if (nowMs < flow.nextPollAtMs) return state("processing");
            ensureReady();
            String baseUrl = "https://api.qishui.com/passport/web/check_qrconnect/"
                + "?aid=386088&passport_jssdk_version=2.4.13&passport_jssdk_type=normal"
                + "&is_from_ttaccountsdk=1";
            String baseForm = "token=" + enc(token)
                + "&need_logo=false&need_short_url=false&is_frontier=true&is_new_login=1"
                + "&next=" + enc("https://api.qishui.com");
            JSONObject resp = sendInPage("POST", baseUrl, baseForm);
            if (gen != flowGen) throw new IOException("汽水扫码会话已更新");
            JSONObject data = resp.optJSONObject("data");
            if (data == null) data = resp;

            int err = data.optInt("error_code", resp.optInt("error_code", data.optInt("status_code", resp.optInt("status_code", 0))));
            android.util.Log.i("QishuiQR", "poll err=" + err + " status=" + data.optString("status", resp.optString("status", ""))
                + " desc=" + data.optString("description", resp.optString("description", "")));
            if (err == 2046) {
                flow.expiresAtMs = System.currentTimeMillis() + 600_000L;
                JSONObject resent = resendAfter2046(baseUrl, baseForm, resp, data, gen, new String[]{"token", "next"});
                if (resent == null) {
                    flows.remove(token);
                    JSONObject out = new JSONObject();
                    out.put("state", "expired");
                    out.put("message", "安全验证未完成，请刷新二维码后重试");
                    return out;
                }
                resp = resent;
                data = resp.optJSONObject("data");
                if (data == null) data = resp;
                err = data.optInt("error_code", resp.optInt("error_code", data.optInt("status_code", resp.optInt("status_code", 0))));
                android.util.Log.i("QishuiQR", "after2046 resend err=" + err + " status=" + data.optString("status", resp.optString("status", ""))
                    + " desc=" + data.optString("description", resp.optString("description", "")));
            }

            String status = data.optString("status", data.optString("qr_status", resp.optString("status", ""))).toLowerCase(Locale.ROOT);
            if ("expired".equals(status) || "cancelled".equals(status) || "canceled".equals(status) || "timeout".equals(status)
                || "-1".equals(status) || err == 2 || err == 10001) {
                flows.remove(token);
                return state("expired");
            }
            // 已扫码/已确认都算「扫码已发生」，1049 的可重试窗口只对这条流程开放。
            boolean observedScan = "1".equals(status) || "scanned".equals(status) || "scaned".equals(status)
                || "confirmed".equals(status) || "3".equals(status) || "success".equals(status) || "confirm".equals(status);
            flow.scanned = flow.scanned || observedScan;
            if (err != 0) {
                if (err == 7 || (err == 1049 && flow.scanned)) {
                    flow.transientFailures++;
                    if (flow.transientFailures <= 3) {
                        flow.nextPollAtMs = System.currentTimeMillis() + 5000L;
                        return state("processing");
                    }
                }
                flows.remove(token);
                String desc = data.optString("description", resp.optString("description", ""));
                JSONObject out = state("error");
                out.put("message", desc.isEmpty() ? ("汽水登录异常 (" + err + ")") : desc);
                return out;
            }
            flow.transientFailures = 0;
            flow.nextPollAtMs = 0L;
            if ("new".equals(status) || "unscanned".equals(status)) return state("waiting");
            if ("1".equals(status) || "scanned".equals(status) || "scaned".equals(status)) return state("scanned");
            if ("confirmed".equals(status) || "3".equals(status) || "success".equals(status) || "confirm".equals(status)) {
                String redirectUrl = data.optString("redirect_url", "");
                String cookieHeader = collectQishuiCookies(data);
                if (!hasQishuiSessionCookie(cookieHeader)) {
                    try { Thread.sleep(250); } catch (InterruptedException ignored) {}
                    cookieHeader = collectQishuiCookies(data);
                }
                if (!hasQishuiSessionCookie(cookieHeader) && !redirectUrl.isEmpty() && redirectUrl.startsWith("https://")) {
                    try {
                        touchRedirectInPage(redirectUrl);
                        Thread.sleep(250);
                        cookieHeader = collectQishuiCookies(data);
                    } catch (Exception ignored) {}
                }
                android.util.Log.i("QishuiQR", "confirmed hasSession=" + hasQishuiSessionCookie(cookieHeader));
                // 确认可能早于 sessionid 下发：继续轮询同一 token，绝不保存未验证账号。
                if (!hasQishuiSessionCookie(cookieHeader)) return state("processing");
                JSONObject st = extraAuth.cookieLogin("qishui", cookieHeader, otherPlatformCount);
                flows.remove(token);
                close();
                JSONObject out = state("success");
                out.put("status", st);
                return out;
            }
            flows.remove(token);
            JSONObject out = state("error");
            out.put("message", "汽水返回了无法识别的扫码状态，请刷新二维码后重试");
            return out;
        }
    }

    private JSONObject resendAfter2046(String baseUrl, String baseForm, JSONObject resp, JSONObject data,
                                     long gen, String[] omitKeys) throws Exception {
        JSONObject decision = new JSONObject();
        copyAll(resp, decision);
        copyAll(data, decision);
        decision.remove("data");
        decision = unwrapVerificationDecision(decision);
        if (decision.optString("verify_portrait_id", "").isEmpty()) {
            decision.put("verify_portrait_id", portraitId);
        }
        JSONObject general = new JSONObject()
            .put("device_id", deviceId)
            .put("install_id", installId)
            .put("did", deviceId)
            .put("iid", installId)
            .put("device_platform", "PC")
            .put("version_code", "3.5.2");

        if ("verify_center".equals(decision.optString("verify_from", ""))) {
            Map<String, String> packMap = new LinkedHashMap<>();
            flattenParams(decision, packMap);
            packMap.put("aid", "386088");
            packMap.remove("is_login");
            flattenParams(general, packMap);
            JSONObject expanded = sendInPage(
                "POST",
                "https://api.qishui.com/passport/safe/pack_verify_ways_data/?aid=386088",
                encodeForm(packMap)
            );
            if (gen != flowGen) throw new IOException("汽水登录会话已更新");
            JSONObject expData = verificationObject(expanded.opt("data"));
            copyAll(unwrapVerificationDecision(expData != null ? expData : expanded), decision);
        }

        Map<String, String> bizParams = parseBizParams(decision.opt("biz_params"));
        boolean verified = runInteractiveVerification(decision, general);
        if (gen != flowGen) throw new IOException("汽水登录会话已更新");
        if (!verified) return null;

        java.util.Set<String> omit = new java.util.HashSet<>(java.util.Arrays.asList(omitKeys));
        StringBuilder retryForm = new StringBuilder(baseForm);
        for (Map.Entry<String, String> e : bizParams.entrySet()) {
            if (omit.contains(e.getKey())) continue;
            retryForm.append('&').append(enc(e.getKey())).append('=').append(enc(e.getValue()));
        }
        JSONObject resent = sendInPage("POST", baseUrl + "&isResend=true", retryForm.toString());
        if (gen != flowGen) throw new IOException("汽水登录会话已更新");
        return resent;
    }

    private static String mixed(String text) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            sb.append(String.format(Locale.ROOT, "%02x", (b ^ 5) & 0xff));
        }
        return sb.toString();
    }

    private void ensureSmsReady() throws Exception {
        if (!smsSessionActive || !initialized || webView == null) {
            flows.clear();
            closeSync();
            clearQishuiPassportCookies();
            ensureReady();
            smsSessionActive = true;
        }
    }

    private JSONObject phoneStep(String baseUrl, String baseForm, long gen, String[] secrets) throws Exception {
        JSONObject resp = sendInPage("POST", baseUrl, baseForm);
        if (gen != flowGen) throw new IOException("汽水登录已取消");
        JSONObject data = resp.optJSONObject("data");
        if (data == null) data = resp;
        int err = data.optInt("error_code", resp.optInt("error_code", data.optInt("status_code", resp.optInt("status_code", 0))));
        if (err == 2046) {
            JSONObject resent = resendAfter2046(baseUrl, baseForm, resp, data, gen, new String[]{});
            if (resent == null) {
                throw new IOException("安全验证未完成，请重试");
            }
            resp = resent;
            data = resp.optJSONObject("data");
            if (data == null) data = resp;
            err = data.optInt("error_code", resp.optInt("error_code", data.optInt("status_code", resp.optInt("status_code", 0))));
        }
        if (err != 0) {
            String desc = data.optString("description", resp.optString("description", data.optString("status_msg", resp.optString("status_msg", "")))).trim();
            if (secrets != null) {
                for (String s : secrets) {
                    if (s != null && s.length() >= 4) desc = desc.replace(s, "[已隐藏]");
                }
            }
            desc = desc.replaceAll("https?://[^\\s]+", "[链接已隐藏]")
                .replaceAll("(?i)(sessionid(?:_ss)?|token|cookie|authorization)\\s*[=:]\\s*[^\\s;,]+", "$1=[已隐藏]");
            if (desc.isEmpty()) {
                desc = err == 7 ? "平台限制登录请求，请稍后再试"
                    : err == 1049 ? "平台未接受本次登录请求，请重试或改用扫码登录"
                    : "平台没有接受这次请求，请稍后再试或改用扫码登录";
            }
            throw new IOException(desc + "（" + err + "）");
        }
        return resp;
    }

    JSONObject sendSmsCode(String phone) throws Exception {
        String cleanPhone = phone == null ? "" : phone.trim();
        if (cleanPhone.isEmpty()) throw new IOException("请输入手机号码");
        synchronized (flowLock) {
            ensureSmsReady();
            long gen = flowGen;
            String mobile = "+86 " + cleanPhone;
            String baseUrl = "https://api.qishui.com/passport/web/send_code/?aid=386088&passport_jssdk_version=2.4.13&passport_jssdk_type=normal&is_from_ttaccountsdk=1";
            String baseForm = "is6Digits=1&mix_mode=1&mobile=" + enc(mixed(mobile)) + "&type=" + enc(mixed("24")) + "&fixed_mix_mode=1";
            phoneStep(baseUrl, baseForm, gen, new String[]{cleanPhone, mobile, mixed(cleanPhone), mixed(mobile)});
            return new JSONObject().put("ok", true);
        }
    }

    JSONObject smsLogin(String phone, String code, ExtraPlatformAuth extraAuth, int otherPlatformCount) throws Exception {
        String cleanPhone = phone == null ? "" : phone.trim();
        String cleanCode = code == null ? "" : code.trim();
        if (cleanPhone.isEmpty() || cleanCode.isEmpty()) throw new IOException("请输入手机号和验证码");
        synchronized (flowLock) {
            ensureSmsReady();
            long gen = flowGen;
            String mobile = "+86 " + cleanPhone;
            String baseUrl = "https://api.qishui.com/passport/web/sms_login/?aid=386088&passport_jssdk_version=2.4.13&passport_jssdk_type=normal&is_from_ttaccountsdk=1";
            String baseForm = "service=" + enc("https://api.qishui.com") + "&mix_mode=1&mobile=" + enc(mixed(mobile)) + "&code=" + enc(mixed(cleanCode)) + "&fixed_mix_mode=1";
            JSONObject resp = phoneStep(baseUrl, baseForm, gen, new String[]{cleanPhone, mobile, cleanCode, mixed(cleanPhone), mixed(mobile), mixed(cleanCode)});
            JSONObject data = resp.optJSONObject("data");
            if (data == null) data = resp;
            String redirectUrl = data.optString("redirect_url", "");
            String cookieHeader = collectQishuiCookies(data);
            if (!hasQishuiSessionCookie(cookieHeader)) {
                try { Thread.sleep(250); } catch (InterruptedException ignored) {}
                cookieHeader = collectQishuiCookies(data);
            }
            if (!hasQishuiSessionCookie(cookieHeader) && !redirectUrl.isEmpty() && redirectUrl.startsWith("https://")) {
                try {
                    touchRedirectInPage(redirectUrl);
                    Thread.sleep(250);
                    cookieHeader = collectQishuiCookies(data);
                } catch (Exception ignored) {}
            }
            if (!hasQishuiSessionCookie(cookieHeader)) {
                throw new IOException("汽水音乐未返回登录凭证，请稍后重试或改用扫码登录");
            }
            JSONObject st = extraAuth.cookieLogin("qishui", cookieHeader, otherPlatformCount);
            close();
            return st;
        }
    }

    private static JSONObject state(String name) throws Exception {
        return new JSONObject().put("state", name);
    }

    /** 与 iOS QishuiMusicAPI.qrExpiration 一致：>1e9 视为绝对秒，否则按剩余秒数（上限 600）。 */
    private static long qrExpiration(Object value) {
        double seconds = 0;
        if (value instanceof Number) seconds = ((Number) value).doubleValue();
        else if (value != null) {
            try { seconds = Double.parseDouble(String.valueOf(value).trim()); } catch (Exception ignored) {}
        }
        long now = System.currentTimeMillis();
        if (seconds > 1_000_000_000d) return (long) (seconds * 1000d);
        if (seconds > 0) return now + (long) (Math.min(seconds, 600d) * 1000d);
        return now + 180_000L;
    }

    private static boolean hasQishuiSessionCookie(String cookieHeader) {
        if (cookieHeader == null || cookieHeader.isEmpty()) return false;
        for (String pair : cookieHeader.split(";")) {
            int eq = pair.indexOf('=');
            if (eq <= 0) continue;
            String name = pair.substring(0, eq).trim();
            if (!"sessionid".equals(name) && !"sessionid_ss".equals(name) && !"sid_tt".equals(name)) continue;
            if (validSessionID(pair.substring(eq + 1).trim())) return true;
        }
        return false;
    }

    private static boolean validSessionID(String value) {
        if (value == null || value.isEmpty() || value.length() > 4096) return false;
        for (int i = 0; i < value.length(); i++) {
            char ch = value.charAt(i);
            if (ch <= 0x20 || ch == 0x7f || ch == ';') return false;
        }
        return true;
    }

    private String collectQishuiCookies(JSONObject data) {
        CookieManager cm = CookieManager.getInstance();
        cm.flush();
        StringBuilder merged = new StringBuilder();
        String[] domains = {
            "https://api.qishui.com/",
            "https://qishui.com/",
            "https://music.qishui.com/",
            "https://bff-pc.qishui.com/",
            "https://music.douyin.com/",
            "https://passport.qishui.com/"
        };
        for (String d : domains) {
            String c = cm.getCookie(d);
            if (c != null && !c.isEmpty()) merged.append(c).append("; ");
        }
        try {
            String docCookie = readDocumentCookieInPage();
            if (docCookie != null && !docCookie.isEmpty()) merged.append(docCookie).append("; ");
        } catch (Exception ignored) {}
        String sc = data != null ? data.optString("session_cookie", "") : "";
        if (!sc.isEmpty()) merged.append(sc);
        return merged.toString();
    }

    private String readDocumentCookieInPage() throws Exception {
        if (webView == null) return "";
        String id = String.valueOf(seq.incrementAndGet());
        CompletableFuture<String> fut = new CompletableFuture<>();
        pending.put(id, fut);
        String js = "(()=>{try{AntunesQishuiBridge.resolve(" + JSONObject.quote(id)
            + ",String(document.cookie||''));}catch(e){AntunesQishuiBridge.resolve(" + JSONObject.quote(id) + ",'');}})();";
        ui.post(() -> { if (webView != null) webView.evaluateJavascript(js, null); });
        return fut.get(5, TimeUnit.SECONDS);
    }

    private void touchRedirectInPage(String redirectUrl) throws Exception {
        String id = String.valueOf(seq.incrementAndGet());
        CompletableFuture<String> fut = new CompletableFuture<>();
        pending.put(id, fut);
        boolean sameOrigin = redirectUrl.startsWith("https://api.qishui.com/");
        String mode = sameOrigin ? "cors" : "no-cors";
        String js = "(async()=>{try{await fetch(" + JSONObject.quote(redirectUrl)
            + ",{credentials:'include',redirect:'follow',mode:" + JSONObject.quote(mode) + "});"
            + "AntunesQishuiBridge.resolve(" + JSONObject.quote(id) + ",'ok');"
            + "}catch(e){try{await fetch(" + JSONObject.quote(redirectUrl)
            + ",{credentials:'include',mode:'no-cors'});}catch(_){}"
            + "AntunesQishuiBridge.resolve(" + JSONObject.quote(id) + ",'err');}})();";
        ui.post(() -> { if (webView != null) webView.evaluateJavascript(js, null); });
        fut.get(10, TimeUnit.SECONDS);
    }

    private boolean runInteractiveVerification(JSONObject rawDecision, JSONObject general) throws Exception {
        JSONObject decision = unwrapVerificationDecision(rawDecision);
        String verifyUrl = null;
        for (String key : new String[]{"url", "verify_url", "h5_url"}) {
            verifyUrl = resolveVerificationUrl(decision.opt(key));
            if (verifyUrl != null) break;
        }
        if (verifyUrl == null || verifyUrl.isEmpty()) {
            throw new IOException("汽水安全验证组件地址无效，请重试");
        }
        decision.put("url", verifyUrl);

        String reactJs = readAssetText("qishui/react.production.min.js");
        String reactDomJs = readAssetText("qishui/react-dom.production.min.js");

        String id = String.valueOf(seq.incrementAndGet());
        CompletableFuture<String> fut = new CompletableFuture<>();
        pending.put(id, fut);

        ui.post(() -> showVerificationDialog(id));

        // 注入 React 17 UMD（若未注入）
        String reactCheckId = String.valueOf(seq.incrementAndGet());
        CompletableFuture<String> reactFut = new CompletableFuture<>();
        pending.put(reactCheckId, reactFut);
        String injectReact = "(() => { try { if (!window.React) { " + reactJs + " }\n if (!window.ReactDOM) { " + reactDomJs
            + " }\n AntunesQishuiBridge.resolve(" + JSONObject.quote(reactCheckId) + ", (window.React && window.ReactDOM) ? 'ok' : 'missing'); } catch(e) { AntunesQishuiBridge.reject("
            + JSONObject.quote(reactCheckId) + ", String(e?.message||e)); } })();";
        ui.post(() -> { if (webView != null) webView.evaluateJavascript(injectReact, null); });
        if (!"ok".equals(reactFut.get(15, TimeUnit.SECONDS))) {
            dismissVerificationDialog();
            throw new IOException("汽水安全验证组件初始化失败，请稍后重试");
        }

        String verifyJs = "(async()=>{"
            + "try{"
            + "const decision=" + decision.toString() + ";"
            + "const general=" + general.toString() + ";"
            + "window.codaVerificationCancelled=false;"
            + "const setMeta=(sel,fn)=>{document.head.querySelectorAll(sel).forEach(n=>n.remove());document.head.prepend(fn());};"
            + "setMeta('meta[name=\"viewport\"]',()=>Object.assign(document.createElement('meta'),{name:'viewport',content:'width=device-width,initial-scale=1,viewport-fit=cover'}));"
            + "setMeta('meta[charset]',()=>{const m=document.createElement('meta');m.setAttribute('charset','utf-8');return m;});"
            + "if(!document.getElementById('coda-verify-style')){const st=document.createElement('style');st.id='coda-verify-style';st.textContent='html,body{margin:0;padding:0;width:100%;height:100%;background:#fff;}';document.head.appendChild(st);}"
            + "window.ucSecondVerifyReact=window.React;window.ucSecondVerifyReactDom=window.ReactDOM;"
            + "const resource=new URL(decision.url);"
            + "let event={};"
            + "if(typeof decision.event_params==='string'){try{event=JSON.parse(decision.event_params);}catch(_){}}"
            + "else if(decision.event_params&&typeof decision.event_params==='object')event=decision.event_params;"
            + "resource.searchParams.set('aid','386088');"
            + "resource.searchParams.set('verify_reason',String(event.verify_reason||''));"
            + "resource.searchParams.set('verify_scene',String(event.verify_scene||''));"
            + "window.$$account_verify_portrait_id=String(decision.verify_portrait_id||'');"
            + "if(typeof window.ucWebSecondVerify!=='function'){"
            + "const loadScript=(useCors)=>new Promise((res,rej)=>{const s=document.createElement('script');s.charset='utf-8';if(useCors)s.crossOrigin='anonymous';s.src=resource.href;"
            + "const tm=setTimeout(()=>{s.remove();rej(new Error('component timeout'));},15000);"
            + "s.onload=()=>{clearTimeout(tm);res();};s.onerror=()=>{clearTimeout(tm);s.remove();if(useCors)loadScript(false).then(res,rej);else rej(new Error('component unavailable'));};"
            + "document.head.appendChild(s);});"
            + "await loadScript(true);"
            + "}"
            + "if(typeof window.ucWebSecondVerify!=='function')throw new Error('verification unavailable');"
            + "document.body.replaceChildren();"
            + "const result=await new Promise(resolve=>{"
            + "let finished=false;"
            + "const timer=setTimeout(()=>finish({status:false}),300000);"
            + "const finish=r=>{if(finished)return;finished=true;clearTimeout(timer);window.codaCancelVerification=null;resolve(Boolean(r&&r.status===true));};"
            + "window.codaCancelVerification=()=>finish({status:false});"
            + "window.ucWebSecondVerify({...decision,aid:386088,isNewVerifyUI:true,event_params:event,generalParams:general,"
            + "verifyFinishCallback:finish,"
            + "newSecondVerifyWebOptions:{host:'https://api.qishui.com',verifyAppName:'汽水音乐移动端'},"
            + "newSecondVerificationCall:{reportAppLog:()=>{}},"
            + "fun:decision.verify_from==='verify_center'?'verify_center':'verify',uc_account_verify_version:'1.0.29',"
            + "monitorTime:{startTime:Date.now(),fetchEndTime:Date.now(),scriptLoadStartTime:0,scriptLoadEndTime:Date.now(),renderStartTime:Date.now()}});"
            + "});"
            + "AntunesQishuiBridge.resolve(" + JSONObject.quote(id) + ", result ? 'ok' : 'cancel');"
            + "}catch(e){AntunesQishuiBridge.reject(" + JSONObject.quote(id) + ", String(e?.message||e));}"
            + "})();";
        ui.post(() -> { if (webView != null) webView.evaluateJavascript(verifyJs, null); });

        try {
            String res = fut.get(310, TimeUnit.SECONDS);
            android.util.Log.i("QishuiQR", "verify result=" + res);
            return "ok".equals(res);
        } finally {
            dismissVerificationDialog();
        }
    }

    private void showVerificationDialog(String pendingId) {
        if (webView == null || activity.isFinishing()) return;
        // 只能同步清掉上一个对话框：dismissVerificationDialog() 是 post 到 ui 队列的，
        // 在 ui 线程里调用要等本方法返回后才执行，会反手把刚显示的对话框连同 webView 一起拆掉。
        Dialog previous = verifyDialog;
        verifyDialog = null;
        if (previous != null && previous.isShowing()) {
            try { previous.dismiss(); } catch (Exception ignored) {}
        }
        ViewGroup parent = (ViewGroup) webView.getParent();
        if (parent != null) parent.removeView(webView);

        LinearLayout root = new LinearLayout(activity);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(Color.WHITE);

        LinearLayout topBar = new LinearLayout(activity);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);
        int pad = (int) (12 * activity.getResources().getDisplayMetrics().density);
        topBar.setPadding(pad, pad, pad, pad);
        topBar.setBackgroundColor(Color.parseColor("#F5F5F7"));

        TextView title = new TextView(activity);
        title.setText("完成汽水音乐安全验证");
        title.setTextSize(16);
        title.setTextColor(Color.parseColor("#171719"));
        LinearLayout.LayoutParams titleLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        topBar.addView(title, titleLp);

        Button cancelBtn = new Button(activity);
        cancelBtn.setText("取消");
        cancelBtn.setOnClickListener(v -> {
            if (webView != null) {
                webView.evaluateJavascript("window.codaVerificationCancelled=true;window.codaCancelVerification?.();", null);
            }
            CompletableFuture<String> f = pending.remove(pendingId);
            if (f != null) f.complete("cancel");
        });
        topBar.addView(cancelBtn);
        root.addView(topBar, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        webView.setAlpha(1f);
        webView.setVisibility(View.VISIBLE);
        webView.setFocusable(true);
        webView.setFocusableInTouchMode(true);
        webView.setClickable(true);
        root.addView(webView, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        Dialog dlg = new Dialog(activity, android.R.style.Theme_DeviceDefault_Light_NoActionBar_Fullscreen);
        dlg.setContentView(root);
        if (dlg.getWindow() != null) {
            dlg.getWindow().setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        }
        dlg.setCancelable(true);
        dlg.setOnCancelListener(d -> {
            if (webView != null) {
                webView.evaluateJavascript("window.codaVerificationCancelled=true;window.codaCancelVerification?.();", null);
            }
            CompletableFuture<String> f = pending.remove(pendingId);
            if (f != null) f.complete("cancel");
        });
        verifyDialog = dlg;
        dlg.show();
        android.util.Log.i("QishuiQR", "verify dialog shown=" + dlg.isShowing());
    }

    private void dismissVerificationDialog() {
        ui.post(() -> {
            Dialog dlg = verifyDialog;
            verifyDialog = null;
            if (webView != null) {
                ViewGroup parent = (ViewGroup) webView.getParent();
                if (parent != null && parent != container) {
                    parent.removeView(webView);
                }
                webView.setAlpha(0f);
                webView.setVisibility(View.VISIBLE);
                webView.setFocusable(false);
                webView.setFocusableInTouchMode(false);
                webView.setClickable(false);
                if (container != null && webView.getParent() == null) {
                    container.addView(webView, 0, new ViewGroup.LayoutParams(900, 600));
                }
            }
            if (dlg != null && dlg.isShowing()) {
                try { dlg.dismiss(); } catch (Exception ignored) {}
            }
        });
    }

    private void teardownWebViewOnUi() {
        initialized = false;
        if (webView != null) {
            try {
                ViewGroup parent = (ViewGroup) webView.getParent();
                if (parent != null) parent.removeView(webView);
                webView.stopLoading();
                webView.destroy();
            } catch (Exception ignored) {}
            webView = null;
        }
    }

    private void cancelPending() {
        IOException err = new IOException("汽水登录已取消");
        for (Map.Entry<String, CompletableFuture<String>> e : pending.entrySet()) {
            CompletableFuture<String> f = pending.remove(e.getKey());
            if (f != null) f.completeExceptionally(err);
        }
    }

    private void clearQishuiPassportCookies() {
        try {
            CookieManager cm = CookieManager.getInstance();
            String[] hosts = {
                "https://api.qishui.com/",
                "https://qishui.com/",
                "https://passport.qishui.com/",
                "https://bff-pc.qishui.com/",
                "https://music.qishui.com/"
            };
            for (String hostUrl : hosts) {
                String raw = cm.getCookie(hostUrl);
                if (raw == null || raw.isEmpty()) continue;
                for (String pair : raw.split(";")) {
                    int eq = pair.indexOf('=');
                    if (eq <= 0) continue;
                    String name = pair.substring(0, eq).trim();
                    if (name.isEmpty()) continue;
                    cm.setCookie(hostUrl, name + "=; Max-Age=0; Path=/");
                    cm.setCookie("https://qishui.com/", name + "=; Domain=.qishui.com; Max-Age=0; Path=/");
                }
            }
            cm.flush();
        } catch (Exception ignored) {}
    }

    void onHostResume() {
        ui.post(() -> {
            if (webView != null) {
                try {
                    webView.onResume();
                    webView.resumeTimers();
                } catch (Exception ignored) {}
            }
        });
    }

    void close() {
        flowGen++;
        smsSessionActive = false;
        cancelPending();
        dismissVerificationDialog();
        ui.post(this::teardownWebViewOnUi);
    }

    private void closeSync() {
        dismissVerificationDialog();
        CompletableFuture<Void> done = new CompletableFuture<>();
        ui.post(() -> {
            teardownWebViewOnUi();
            done.complete(null);
        });
        try { done.get(3, TimeUnit.SECONDS); } catch (Exception ignored) {}
    }

    private void ensureReady() throws Exception {
        if (initialized && webView != null) return;
        CompletableFuture<String> pageLoaded = new CompletableFuture<>();
        ui.post(() -> {
            try {
                if (webView != null) {
                    ViewGroup parent = (ViewGroup) webView.getParent();
                    if (parent != null) parent.removeView(webView);
                    webView.destroy();
                }
                WebView wv = new WebView(activity);
                wv.setAlpha(0f);
                wv.setVisibility(View.VISIBLE);
                wv.setFocusable(false);
                wv.setFocusableInTouchMode(false);
                wv.setClickable(false);
                WebSettings ws = wv.getSettings();
                ws.setJavaScriptEnabled(true);
                ws.setDomStorageEnabled(true);
                ws.setDatabaseEnabled(true);
                CookieManager cm = CookieManager.getInstance();
                cm.setAcceptCookie(true);
                cm.setAcceptThirdPartyCookies(wv, true);
                wv.addJavascriptInterface(new Bridge(), "AntunesQishuiBridge");
                wv.setWebViewClient(new WebViewClient() {
                    @Override public void onPageFinished(WebView view, String url) {
                        if (!pageLoaded.isDone() && url != null && url.startsWith("https://api.qishui.com")) {
                            pageLoaded.complete("ok");
                        }
                    }
                    @Override public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                        Log.w("Antunes", "QishuiPassportWeb render process gone, didCrash=" + (detail != null && detail.didCrash()));
                        initialized = false;
                        if (webView == view) {
                            try {
                                ViewGroup parent = (ViewGroup) view.getParent();
                                if (parent != null) parent.removeView(view);
                                view.destroy();
                            } catch (Exception ignored) {}
                            webView = null;
                        } else {
                            try { view.destroy(); } catch (Exception ignored) {}
                        }
                        IOException err = new IOException("汽水登录渲染进程已重置，请重试");
                        pageLoaded.completeExceptionally(err);
                        for (Map.Entry<String, CompletableFuture<String>> e : pending.entrySet()) {
                            CompletableFuture<String> f = pending.remove(e.getKey());
                            if (f != null) f.completeExceptionally(err);
                        }
                        return true;
                    }
                });
                webView = wv;
                if (container != null) {
                    container.addView(wv, 0, new ViewGroup.LayoutParams(900, 600));
                }
                String shell = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\"></head><body></body></html>";
                wv.loadDataWithBaseURL("https://api.qishui.com/", shell, "text/html", "utf-8", null);
            } catch (Exception e) {
                pageLoaded.completeExceptionally(e);
            }
        });
        pageLoaded.get(20, TimeUnit.SECONDS);

        String seed = randomSecuritySeed();
        String id = String.valueOf(seq.incrementAndGet());
        CompletableFuture<String> bootFut = new CompletableFuture<>();
        pending.put(id, bootFut);
        String js = "(async()=>{"
            + "try{"
            + "const seed=" + JSONObject.quote(seed) + ";"
            + "localStorage.setItem('xmst',seed);localStorage.setItem('xmsty',seed);"
            + "window.__qsToken=seed;"
            + "let estimate={};try{estimate=await navigator.storage.estimate();}catch(_){}"
            + "let storageSize=0;for(let i=0;i<localStorage.length;i++)storageSize+=(localStorage.getItem(localStorage.key(i))||'').length;"
            + "let permissions=[];try{const p=await navigator.permissions.query({name:'notifications'});permissions=[{name:'notifications',state:p.state}];}catch(_){}"
            + "let graphics={};try{const c=document.createElement('canvas');const gl=c.getContext('webgl');const ext=gl?.getExtension('WEBGL_debug_renderer_info');if(ext)graphics={vendor:gl.getParameter(ext.UNMASKED_VENDOR_WEBGL),renderer:gl.getParameter(ext.UNMASKED_RENDERER_WEBGL)};}catch(_){}"
            + "const timing=performance.getEntriesByType('navigation')[0]||{};"
            + "const ctx={hardwareConcurrency:navigator.hardwareConcurrency,webdriver:Boolean(navigator.webdriver),"
            + "chromedriver:typeof window.chromedriver!=='undefined',shelldriver:typeof window.shelldriver!=='undefined',"
            + "plugins:navigator.plugins?.length||0,permissions,"
            + "innerHeight:window.innerHeight,innerWidth:window.innerWidth,outerHeight:window.outerHeight,outerWidth:window.outerWidth,"
            + "stoargeStatus:{indexedDB:{idb:typeof indexedDB,open:typeof indexedDB?.open,indexedDB:typeof indexedDB,IDBKeyRange:typeof IDBKeyRange,"
            + "openDatabase:typeof window.openDatabase,isSafari:/Safari/.test(navigator.userAgent)&&!/Chrome/.test(navigator.userAgent),hasFetch:typeof fetch==='function'},"
            + "localStorage:{isSupportLStorage:true,size:storageSize,write:true},"
            + "storageQuotaStatus:{usage:estimate.usage,quota:estimate.quota,isPrivate:Boolean(estimate.quota&&estimate.quota<120000000)}},"
            + "webgl:graphics,notificationPermission:window.Notification?.permission||'none',"
            + "performance:{timeOrigin:performance.timeOrigin,usedJSHeapSize:performance.memory?.usedJSHeapSize||'unsupport',"
            + "navigationTiming:{decodedBodySize:timing.decodedBodySize,entryType:timing.entryType,initiatorType:timing.initiatorType,"
            + "name:timing.name,renderBlockingStatus:timing.renderBlockingStatus,serverTiming:(timing.serverTiming||[]).map(t=>t.name).join(','),guleStart:'none',guleDuration:'none'}},"
            + "request_host:'resources',request_pathname:'/main.asar/main.html',"
            + "browser:{t:String(Date.now()).split('').reverse().join(''),bit_protocol:'false',bit_helper:false}};"
            + "const bytes=new TextEncoder().encode(JSON.stringify(ctx));"
            + "window.__qsSourceInfo=Array.from(bytes,b=>(b^5).toString(16)).join('');"
            + "const bridgeHosts=new Set(['auth.zijieapi.com','bff-pc.qishui.com','verify.zijieapi.com','verify.snssdk.com','rmc.bytedance.com','mssdk.bytedance.com']);"
            + "const bridgeTarget=addr=>{try{const u=new URL(String(addr),location.href);return u.protocol==='https:'&&bridgeHosts.has(u.hostname)?u.href:null;}catch(_){return null;}};"
            + "const origOpen=XMLHttpRequest.prototype.open,origHdr=XMLHttpRequest.prototype.setRequestHeader,origSend=XMLHttpRequest.prototype.send;"
            + "XMLHttpRequest.prototype.open=function(m,u){this.__bt=bridgeTarget(u);this.__bm=String(m||'GET').toUpperCase();this.__bh={};return origOpen.apply(this,arguments);};"
            + "XMLHttpRequest.prototype.setRequestHeader=function(k,v){if(this.__bt)this.__bh[String(k)]=String(v);return origHdr.apply(this,arguments);};"
            + "XMLHttpRequest.prototype.send=function(body){"
            + "if(!this.__bt)return origSend.apply(this,arguments);"
            + "const x=this;const def=(k,v)=>{try{Object.defineProperty(x,k,{configurable:true,value:v});}catch(_){}};"
            + "const emit=n=>{try{x.dispatchEvent(new Event(n));}catch(_){}};"
            + "setTimeout(()=>{"
            + "try{const raw=AntunesQishuiBridge.httpProxy(x.__bm,x.__bt,JSON.stringify(x.__bh||{}),body==null?'':String(body));"
            + "const r=JSON.parse(raw);def('status',r.status||0);def('statusText','');def('responseURL',x.__bt);"
            + "def('responseText',r.text||'');def('response',x.responseType==='json'?JSON.parse(r.text||'null'):(r.text||''));"
            + "def('readyState',4);x.onreadystatechange?.();emit('readystatechange');x.onload?.();emit('load');x.onloadend?.();emit('loadend');"
            + "}catch(e){def('readyState',4);x.onerror?.();emit('error');x.onloadend?.();emit('loadend');}"
            + "},0);};"
            + "const origFetch=window.fetch;"
            + "window.fetch=function(input,init){"
            + "const addr=typeof input==='string'?input:input?.url;"
            + "const bt=bridgeTarget(addr);"
            + "if(!bt)return origFetch.apply(this,arguments);"
            + "const m=String(init?.method||(typeof input==='object'?input?.method:'GET')||'GET').toUpperCase();"
            + "const h={};if(init?.headers){try{new Headers(init.headers).forEach((v,k)=>{h[k]=v;});}catch(_){}}"
            + "const b=init?.body!=null?String(init.body):'';"
            + "return new Promise((res,rej)=>{try{const r=JSON.parse(AntunesQishuiBridge.httpProxy(m,bt,JSON.stringify(h),b));"
            + "res(new Response(r.text||'',{status:r.status||200,headers:r.contentType?{'content-type':r.contentType}:{}}));}catch(e){rej(e);}});};"
            + "if(!window.bdms){"
            + "await new Promise((res,rej)=>{const s=document.createElement('script');s.charset='utf-8';"
            + "const tm=setTimeout(()=>rej(new Error('sdk timeout')),15000);"
            + "s.src='https://lf-headquarters-speed.yhgfb-cn-static.com/obj/rc-client-security/web/stable/1.0.0.41/bdms.js';"
            + "s.onload=()=>{clearTimeout(tm);res();};s.onerror=()=>{clearTimeout(tm);rej(new Error('sdk load failed'));};"
            + "document.head.appendChild(s);});"
            + "}"
            + "if(typeof window.bdms?.init!=='function')throw new Error('bdms unavailable');"
            + "await window.bdms.init({aid:386088,paths:['/passport']});"
            + "AntunesQishuiBridge.resolve(" + JSONObject.quote(id) + ",'ok');"
            + "}catch(e){AntunesQishuiBridge.reject(" + JSONObject.quote(id) + ",String(e?.message||e));}"
            + "})();";
        ui.post(() -> { if (webView != null) webView.evaluateJavascript(js, null); });
        bootFut.get(20, TimeUnit.SECONDS);
        initialized = true;
    }

    private static String md5UpperHex(String text) {
        try {
            java.security.MessageDigest md = java.security.MessageDigest.getInstance("MD5");
            byte[] digest = md.digest(text.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder(32);
            for (byte b : digest) sb.append(String.format(Locale.ROOT, "%02X", b));
            return sb.toString();
        } catch (Exception e) {
            return "";
        }
    }

    private JSONObject sendInPage(String method, String address, String formBody) throws Exception {
        String id = String.valueOf(seq.incrementAndGet());
        CompletableFuture<String> fut = new CompletableFuture<>();
        pending.put(id, fut);
        String csrf = extractCsrf();
        String trace = UUID.randomUUID().toString().replace("-", "").toLowerCase(Locale.ROOT);
        String bizTrace = trace.substring(0, 8);
        String traceParent = "00-" + trace + "-" + trace.substring(0, 16) + "-01";
        String stub = formBody != null ? md5UpperHex(formBody) : "";

        String baseUrlOnly = address;
        Map<String, String> sortedQuery = new java.util.TreeMap<>();
        int qIdx = address.indexOf('?');
        if (qIdx >= 0) {
            baseUrlOnly = address.substring(0, qIdx);
            for (String pair : address.substring(qIdx + 1).split("&")) {
                int eq = pair.indexOf('=');
                if (eq <= 0) continue;
                try {
                    String k = java.net.URLDecoder.decode(pair.substring(0, eq), "UTF-8");
                    String v = java.net.URLDecoder.decode(pair.substring(eq + 1).replace("+", "%2B"), "UTF-8");
                    sortedQuery.put(k, v);
                } catch (Exception ignored) {}
            }
        }
        String[][] extraParams = {
            {"language", "zh"},
            {"account_sdk_source", "web"},
            {"p_js_v", "2.4.13"},
            {"p_js_t", "pro"},
            {"p_zt", "3.3.5"},
            {"p_ver", "1.0.29"},
            {"p_bd", "1.0.0.41"},
            {"is_from_iesaccountsaas", "1"},
            {"request_host", "app://resources"},
            {"is_new_login", "1"},
            {"device_platform", "PC"},
            {"version_code", "3.5.2"},
            {"device_id", deviceId},
            {"did", deviceId},
            {"install_id", installId},
            {"iid", installId},
            {"biz_trace_id", bizTrace}
        };
        for (String[] kv : extraParams) {
            if (!sortedQuery.containsKey(kv[0])) sortedQuery.put(kv[0], kv[1]);
        }
        StringBuilder fullUrl = new StringBuilder(baseUrlOnly);
        char sep = '?';
        for (Map.Entry<String, String> entry : sortedQuery.entrySet()) {
            fullUrl.append(sep).append(enc(entry.getKey())).append('=').append(enc(entry.getValue()));
            sep = '&';
        }

        String js = "(async()=>{"
            + "try{"
            + "const dest=new URL(" + JSONObject.quote(fullUrl.toString()) + ");"
            + "dest.searchParams.set('msToken',window.__qsToken);"
            + "dest.searchParams.set('account_sdk_source_info',window.__qsSourceInfo);"
            + "let aBogusLen=0;"
            + "const res=await new Promise((resolve,reject)=>{"
            + "const x=new XMLHttpRequest();"
            + "x.open(" + JSONObject.quote(method) + ",dest.href,true);"
            + "x.withCredentials=true;x.timeout=20000;"
            + "x.setRequestHeader('Accept','application/json, text/javascript');"
            + "x.setRequestHeader('X-Tt-Passport-Verify-Portrait'," + JSONObject.quote(portraitId) + ");"
            + "x.setRequestHeader('X-Tt-Passport-Trace-Id'," + JSONObject.quote(bizTrace) + ");"
            + "x.setRequestHeader('X-Tt-Trace-Id'," + JSONObject.quote(traceParent) + ");"
            + (formBody != null ? "x.setRequestHeader('Content-Type','application/x-www-form-urlencoded');" : "")
            + (!stub.isEmpty() ? "x.setRequestHeader('X-Ss-Stub'," + JSONObject.quote(stub) + ");" : "")
            + (!csrf.isEmpty() ? "x.setRequestHeader('X-Tt-Passport-Csrf-Token'," + JSONObject.quote(csrf) + ");" : "")
            + "x.onload=()=>{try{aBogusLen=(new URL(x.responseURL).searchParams.get('a_bogus')||'').length;}catch(_){}resolve(JSON.stringify({text:x.responseText||'{}',aBogusLen,status:x.status}));};"
            + "x.onerror=()=>reject(new Error('network'));"
            + "x.ontimeout=()=>reject(new Error('timeout'));"
            + "x.send(" + (formBody != null ? JSONObject.quote(formBody) : "null") + ");"
            + "});"
            + "AntunesQishuiBridge.resolve(" + JSONObject.quote(id) + ",res);"
            + "}catch(e){AntunesQishuiBridge.reject(" + JSONObject.quote(id) + ",String(e?.message||e));}"
            + "})();";
        ui.post(() -> { if (webView != null) webView.evaluateJavascript(js, null); });
        String wrapped = fut.get(25, TimeUnit.SECONDS);
        JSONObject envelope = new JSONObject(wrapped);
        int aBogusLen = envelope.optInt("aBogusLen", 0);
        int httpStatus = envelope.optInt("status", 0);
        String text = envelope.optString("text", "{}");
        if (aBogusLen != 44) {
            android.util.Log.w("QishuiQR", "unexpected a_bogus len=" + aBogusLen + " http=" + httpStatus);
        }
        return new JSONObject(text);
    }

    private String readAssetText(String path) throws IOException {
        try (InputStream is = activity.getAssets().open(path)) {
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = is.read(buf)) >= 0) bos.write(buf, 0, n);
            return new String(bos.toByteArray(), StandardCharsets.UTF_8);
        }
    }

    private static JSONObject verificationObject(Object value) {
        if (value instanceof JSONObject) return (JSONObject) value;
        if (value instanceof String && ((String) value).trim().startsWith("{")) {
            try { return new JSONObject((String) value); }
            catch (org.json.JSONException invalid) { return null; }
        }
        return null;
    }

    private static JSONObject unwrapVerificationDecision(JSONObject raw) throws Exception {
        return unwrapVerificationDecision(raw, 0);
    }

    private static JSONObject unwrapVerificationDecision(JSONObject raw, int depth) throws Exception {
        JSONObject out = new JSONObject();
        copyAll(raw, out);
        if (depth >= 4) return out;
        for (String key : new String[]{"verify_decision", "verify_center_decision_conf", "decision_conf"}) {
            JSONObject child = verificationObject(raw.opt(key));
            if (child == null) continue;
            JSONObject nested = unwrapVerificationDecision(child, depth + 1);
            Iterator<String> keys = nested.keys();
            while (keys.hasNext()) {
                String k = keys.next();
                if (out.isNull(k) || out.optString(k, "").trim().isEmpty()) out.put(k, nested.opt(k));
            }
        }
        return out;
    }

    private static String resolveVerificationUrl(Object raw) {
        String address = "";
        JSONObject parsed = verificationObject(raw);
        if (parsed != null) raw = parsed;
        if (raw instanceof String) {
            address = ((String) raw).trim();
            if (address.startsWith("{") || address.startsWith("[")) return null;
        } else if (raw instanceof JSONObject) {
            JSONObject obj = (JSONObject) raw;
            String host = obj.optString("host", "").trim();
            if (host.toLowerCase(Locale.ROOT).startsWith("https://")) host = host.substring(8);
            String path = obj.optString("path", "").trim();
            if (!host.isEmpty()) {
                if (!path.startsWith("/")) path = "/" + path;
                address = "https://" + host + path;
            }
        }
        if (address.isEmpty()) return null;
        try {
            URL u = new URL(new URL("https://api.qishui.com/"), address);
            if (!"https".equalsIgnoreCase(u.getProtocol()) || u.getUserInfo() != null) return null;
            String h = u.getHost().toLowerCase(Locale.ROOT);
            String[] allowed = {"qishui.com", "zijieapi.com", "yhgfb-cn-static.com", "bytetos.com", "bytegoofy.com", "bytegecko.com", "snssdk.com", "bytedance.com", "bytescm.com", "bytedstatic.com", "douyin.com"};
            for (String a : allowed) {
                if (h.equals(a) || h.endsWith("." + a)) return u.toString();
            }
        } catch (Exception ignored) {}
        return null;
    }

    private static void copyAll(JSONObject from, JSONObject to) {
        if (from == null || to == null) return;
        Iterator<String> it = from.keys();
        while (it.hasNext()) {
            String k = it.next();
            try { to.put(k, from.get(k)); } catch (Exception ignored) {}
        }
    }

    private static void flattenParams(JSONObject obj, Map<String, String> out) {
        if (obj == null) return;
        Iterator<String> it = obj.keys();
        while (it.hasNext()) {
            String k = it.next();
            Object v = obj.opt(k);
            if (v == null || v == JSONObject.NULL) continue;
            out.put(k, String.valueOf(v));
        }
    }

    private static Map<String, String> parseBizParams(Object raw) {
        Map<String, String> out = new LinkedHashMap<>();
        if (raw instanceof JSONObject) {
            flattenParams((JSONObject) raw, out);
        } else if (raw instanceof String) {
            String s = ((String) raw).trim();
            if (s.startsWith("{")) {
                try { flattenParams(new JSONObject(s), out); } catch (Exception ignored) {}
            } else if (s.contains("=")) {
                for (String part : s.split("&")) {
                    int eq = part.indexOf('=');
                    if (eq > 0) {
                        try {
                            String k = java.net.URLDecoder.decode(part.substring(0, eq), "UTF-8");
                            String v = java.net.URLDecoder.decode(part.substring(eq + 1), "UTF-8");
                            out.put(k, v);
                        } catch (Exception ignored) {
                            out.put(part.substring(0, eq), part.substring(eq + 1));
                        }
                    }
                }
            }
        }
        return out;
    }

    private static String encodeForm(Map<String, String> map) {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, String> e : map.entrySet()) {
            if (sb.length() > 0) sb.append('&');
            sb.append(enc(e.getKey())).append('=').append(enc(e.getValue()));
        }
        return sb.toString();
    }

    private String extractCsrf() {
        CookieManager cm = CookieManager.getInstance();
        cm.flush();
        String c = cm.getCookie("https://api.qishui.com/");
        if (c == null || c.isEmpty()) {
            try { c = readDocumentCookieInPage(); } catch (Exception ignored) {}
        }
        if (c == null) return "";
        String fallback = "";
        for (String part : c.split(";")) {
            int eq = part.indexOf('=');
            if (eq <= 0) continue;
            String k = part.substring(0, eq).trim();
            String v = part.substring(eq + 1).trim();
            if ("passport_csrf_token".equals(k)) return v;
            if ("passport_csrf_token_default".equals(k)) fallback = v;
        }
        return fallback;
    }

    private static String randomSecuritySeed() {
        SecureRandom r = new SecureRandom();
        StringBuilder sb = new StringBuilder(120);
        for (int i = 0; i < 118; i++) sb.append(BASE64URL.charAt(r.nextInt(BASE64URL.length())));
        sb.append("==");
        return sb.toString();
    }

    private static String enc(String s) {
        try { return URLEncoder.encode(s == null ? "" : s, "UTF-8"); } catch (Exception e) { return ""; }
    }

    final class Bridge {
        @JavascriptInterface
        public void resolve(String id, String payload) {
            CompletableFuture<String> f = pending.remove(id);
            if (f != null) f.complete(payload == null ? "" : payload);
        }

        @JavascriptInterface
        public void reject(String id, String err) {
            CompletableFuture<String> f = pending.remove(id);
            if (f != null) f.completeExceptionally(new IOException(err == null || err.isEmpty() ? "汽水安全组件请求失败" : err));
        }

        @JavascriptInterface
        public String httpProxy(String method, String urlStr, String headersJson, String body) {
            try {
                URL url = new URL(urlStr);
                String host = url.getHost().toLowerCase(Locale.ROOT);
                if (!"https".equalsIgnoreCase(url.getProtocol()) || (!"auth.zijieapi.com".equals(host) && !"bff-pc.qishui.com".equals(host))) {
                    return new JSONObject().put("status", 403).put("text", "").toString();
                }
                HttpURLConnection conn = (HttpURLConnection) url.openConnection();
                conn.setRequestMethod(method == null || method.isEmpty() ? "GET" : method);
                conn.setConnectTimeout(15000);
                conn.setReadTimeout(20000);
                conn.setRequestProperty("User-Agent", WebSettings.getDefaultUserAgent(activity));
                CookieManager cm = CookieManager.getInstance();
                String targetCookie = cm.getCookie(urlStr);
                String apiCookie = cm.getCookie("https://api.qishui.com/");
                StringBuilder cookieBuf = new StringBuilder();
                if (targetCookie != null && !targetCookie.isEmpty()) cookieBuf.append(targetCookie);
                if (apiCookie != null && !apiCookie.isEmpty()) {
                    if (cookieBuf.length() > 0) cookieBuf.append("; ");
                    cookieBuf.append(apiCookie);
                }
                if (cookieBuf.length() > 0) conn.setRequestProperty("Cookie", cookieBuf.toString());
                if (headersJson != null && !headersJson.isEmpty()) {
                    JSONObject hdrs = new JSONObject(headersJson);
                    Iterator<String> it = hdrs.keys();
                    while (it.hasNext()) {
                        String k = it.next();
                        if ("cookie".equalsIgnoreCase(k) || "host".equalsIgnoreCase(k)) continue;
                        conn.setRequestProperty(k, hdrs.optString(k, ""));
                    }
                }
                if (body != null && !body.isEmpty() && ("POST".equalsIgnoreCase(conn.getRequestMethod()) || "PUT".equalsIgnoreCase(conn.getRequestMethod()))) {
                    conn.setDoOutput(true);
                    try (OutputStream os = conn.getOutputStream()) {
                        os.write(body.getBytes(StandardCharsets.UTF_8));
                    }
                }
                int status = conn.getResponseCode();
                Map<String, List<String>> respHdrs = conn.getHeaderFields();
                if (respHdrs != null) {
                    for (Map.Entry<String, List<String>> e : respHdrs.entrySet()) {
                        if (e.getKey() != null && "set-cookie".equalsIgnoreCase(e.getKey()) && e.getValue() != null) {
                            for (String sc : e.getValue()) {
                                cm.setCookie(urlStr, sc);
                                cm.setCookie("https://api.qishui.com/", sc);
                            }
                        }
                    }
                    cm.flush();
                }
                String contentType = conn.getContentType();
                ByteArrayOutputStream bos = new ByteArrayOutputStream();
                try (InputStream is = status < 400 ? conn.getInputStream() : conn.getErrorStream()) {
                    if (is != null) {
                        byte[] buf = new byte[8192];
                        int n;
                        while ((n = is.read(buf)) >= 0) bos.write(buf, 0, n);
                    }
                } finally {
                    conn.disconnect();
                }
                return new JSONObject()
                    .put("status", status)
                    .put("contentType", contentType != null ? contentType : "")
                    .put("text", new String(bos.toByteArray(), StandardCharsets.UTF_8))
                    .toString();
            } catch (Exception e) {
                try {
                    return new JSONObject().put("status", 0).put("text", e.getMessage() != null ? e.getMessage() : "").toString();
                } catch (Exception ignored) {
                    return "{\"status\":0,\"text\":\"\"}";
                }
            }
        }
    }
}

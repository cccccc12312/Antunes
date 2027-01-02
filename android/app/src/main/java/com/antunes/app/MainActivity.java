package com.antunes.app;

import android.app.*;
import android.content.*;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.ImageDecoder;
import android.os.*;
import android.util.Log;
import android.view.*;
import android.webkit.*;
import org.json.*;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.concurrent.*;

public class MainActivity extends Activity {
    private final MobileUpdater mobileUpdater = new MobileUpdater(this);
    android.widget.FrameLayout rootContainer;
    WebView web;
    private int lastOrientation, webBackdrop;
    private android.widget.ImageView rotationFrame;
    WebView qqEmbeddedWeb;
    MusicApi api;
    PlaybackSources playbackSources;
    CustomSourceManager customSources;
    QQMusicAuth qqAuth;
    ExtraPlatformAuth extraAuth;
    QishuiPassportWeb qishuiPassport;
    final ExecutorService network=Executors.newFixedThreadPool(4);
    final Handler ui=new Handler(Looper.getMainLooper());
    boolean destroyed=false;
    private boolean activityForeground=false;
    private boolean pendingWebRecreate=false;
    private boolean pageLoaded=false;
    private Runnable resumeHealthWatchdog;
    private int renderCrashCount=0;
    private boolean safeNoBlur=false;

    @Override protected void attachBaseContext(Context newBase){
        // 锁定系统字体缩放为 1.0，避免部分安卓 ROM（大号/超大号系统字体）放大 WebView 排版，
        // 字体大小统一由应用内「全局字体大小」(--ui-font-scale) 调控。
        android.content.res.Configuration cfg=new android.content.res.Configuration(newBase.getResources().getConfiguration());
        if(cfg.fontScale!=1.0f){
            cfg.fontScale=1.0f;
            super.attachBaseContext(newBase.createConfigurationContext(cfg));
        }else{
            super.attachBaseContext(newBase);
        }
    }
    private Object backInvokedCallback;
    private static final int PLAYLIST_COVER_REQUEST=42;
    private static final int CUSTOM_SOURCE_PICK_REQUEST=43;
    private static final int LYRIC_FONT_REQUEST=44;
    // <input type=file> 的选图结果（壁纸等），回调对象是 WebView 给的 ValueCallback
    private static final int WEB_FILE_CHOOSER_REQUEST=45;
    private static final int CONFIG_EXPORT_REQUEST=46;
    private static final int CONFIG_IMPORT_REQUEST=47;
    private String configExportRequest,configExportContent,configImportRequest;
    private String coverPickerRequest;
    private long coverPickerSession;
    private String customSourcePickerRequest;
    private String lyricFontRequest;
    private boolean appleLyricFont;
    private final Object lyricFontLock=new Object();
    private String pendingFontToken;
    private boolean pendingFontApple;
    private File lyricFontFile(boolean apple){
        return new File(getFilesDir(),apple?"apple-lyric-font.bin":"lyric-font.bin");
    }
    private File pendingFontFile(){return new File(getFilesDir(),"lyric-font.pending");}
    final BroadcastReceiver playback=new BroadcastReceiver(){public void onReceive(Context c,Intent i){emitState();}};
    @Override public void onCreate(Bundle saved){
        I18n.init(this);
        CarPlatforms.bind(this);
        super.onCreate(saved);
        // 启动时异步清理 6 小时前的残留临时文件
        network.execute(() -> {
            try {
                File cacheDir = getCacheDir();
                File[] files = cacheDir != null ? cacheDir.listFiles() : null;
                if (files == null) return;
                long cutoff = System.currentTimeMillis() - 6L * 3600 * 1000;
                for (File f : files) {
                    if (f.isFile() && f.getName().endsWith(".tmp") && f.lastModified() < cutoff) {
                        //noinspection ResultOfMethodCallIgnored
                        f.delete();
                    }
                }
            } catch (Throwable ignored) {}
        });
        try{
            api=MusicApi.shared(this);
            playbackSources=new PlaybackSources(this);
            customSources=CustomSourceManager.shared(this);
            qqAuth=QQMusicAuth.shared(this);
            extraAuth=ExtraPlatformAuth.shared(this);
            if(extraAuth.isLoggedIn()){
                if(api.loggedIn())api.deactivateForSwitch();
                if(qqAuth.isLoggedIn())qqAuth.deactivateForSwitch();
            }else if(qqAuth.isLoggedIn()&&api.loggedIn()){
                api.deactivateForSwitch();
            }
            playbackSources.setScope(currentPlaybackScope());
        }catch(Exception e){new AlertDialog.Builder(this).setMessage(I18n.tr("登录存储读取失败，请重启后重试。原有数据已保留。","Failed to read sign-in storage. Please restart and try again. Your data has been preserved.")).setPositiveButton(I18n.tr("关闭","Close"),(d,w)->finish()).show();return;}
        safeNoBlur=getSharedPreferences("ui_guard",MODE_PRIVATE).getBoolean("no_blur",false);
        getWindow().setStatusBarColor(Color.TRANSPARENT);getWindow().setNavigationBarColor(Color.TRANSPARENT);
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE|View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN|View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION|View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR|View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
        if(Build.VERSION.SDK_INT>=Build.VERSION_CODES.Q){try{getWindow().setNavigationBarContrastEnforced(false);}catch(Throwable ignored){}}
        lastOrientation = getResources().getConfiguration().orientation;
        rootContainer=new android.widget.FrameLayout(this);
        setWebBackdrop((getResources().getConfiguration().uiMode & android.content.res.Configuration.UI_MODE_NIGHT_MASK)
            == android.content.res.Configuration.UI_MODE_NIGHT_YES);
        setContentView(rootContainer);
        rootContainer.setOnApplyWindowInsetsListener((v,wi)->{applySafeAreaInsets(wi);return wi;});
        initMainWebView();
        if(Build.VERSION.SDK_INT>=Build.VERSION_CODES.TIRAMISU){
            registerReceiver(playback,new IntentFilter(PlaybackService.EVENT),RECEIVER_NOT_EXPORTED);
        }else{
            registerReceiver(playback,new IntentFilter(PlaybackService.EVENT));
        }
        if(Build.VERSION.SDK_INT>=Build.VERSION_CODES.TIRAMISU){
            android.window.OnBackInvokedCallback cb=this::handleSystemBack;
            backInvokedCallback=cb;
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT,cb);
        }
        web.loadUrl("https://app.kumone.local/");
        if (saved == null) mobileUpdater.check(false);
        ui.post(tick);
    }
    private android.webkit.ValueCallback<android.net.Uri[]> webFileChooserCallback;

    private void initMainWebView(){
        if(destroyed||rootContainer==null)return;
        if(web!=null){
            try{
                rootContainer.removeView(web);
                web.removeJavascriptInterface("KumoneNative");
                web.destroy();
            }catch(Exception ignored){}
            web=null;
        }
        WebView w=new WebView(this);
        w.setBackgroundColor(webBackdrop);
        WebSettings settings=w.getSettings();settings.setJavaScriptEnabled(true);settings.setDomStorageEnabled(true);
        settings.setTextZoom(100);
        settings.setAllowFileAccess(false);settings.setAllowContentAccess(false);settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        settings.setMediaPlaybackRequiresUserGesture(true);settings.setSupportMultipleWindows(false);
        WebView.setWebContentsDebuggingEnabled(BuildConfig.DEBUG);
        w.addJavascriptInterface(new Bridge(),"KumoneNative");
        // 只接管 <input type=file>：WebView 默认不实现文件选择，不设这个回调时页面上选图点了没反应。
        w.setWebChromeClient(new android.webkit.WebChromeClient(){
            @Override public boolean onConsoleMessage(ConsoleMessage cm){
                if(cm!=null&&cm.messageLevel()==ConsoleMessage.MessageLevel.ERROR){
                    Log.e("AntunesWeb",cm.message()+" ("+cm.sourceId()+":"+cm.lineNumber()+")");
                }
                return super.onConsoleMessage(cm);
            }
            @Override public boolean onShowFileChooser(WebView view,android.webkit.ValueCallback<android.net.Uri[]> callback,FileChooserParams params){
                if(webFileChooserCallback!=null){webFileChooserCallback.onReceiveValue(null);}
                webFileChooserCallback=callback;
                try{
                    Intent pick=new Intent(Intent.ACTION_GET_CONTENT);
                    pick.addCategory(Intent.CATEGORY_OPENABLE);
                    pick.setType("image/*");
                    pick.putExtra(Intent.EXTRA_ALLOW_MULTIPLE,params.getMode()==FileChooserParams.MODE_OPEN_MULTIPLE);
                    startActivityForResult(Intent.createChooser(pick,I18n.tr("选择图片","Choose Image")),WEB_FILE_CHOOSER_REQUEST);
                }catch(Exception e){
                    webFileChooserCallback=null;
                    return false;
                }
                return true;
            }
        });
        w.setWebViewClient(new WebViewClient(){
            @Override public boolean shouldOverrideUrlLoading(WebView view,WebResourceRequest req){return !"app.kumone.local".equals(req.getUrl().getHost());}
            @Override public WebResourceResponse shouldInterceptRequest(WebView view,WebResourceRequest req){
                if(!"app.kumone.local".equals(req.getUrl().getHost()))return null;
                String path=req.getUrl().getPath();
                if(path==null||path.contains(".."))return empty(403);
                if(path.startsWith("/motion-cover/")){
                    return serveMotionCover(path.substring("/motion-cover/".length()),req);
                }
                if(path.startsWith("/artist-logo/")){
                    return serveArtistLogo(path.substring("/artist-logo/".length()));
                }
                if(path.equals("/"))path="/index.html";
                try{
                    String mime=(path.endsWith(".js")||path.endsWith(".mjs"))?"text/javascript":path.endsWith(".css")?"text/css":path.endsWith(".svg")?"image/svg+xml":path.endsWith(".png")?"image/png":(path.endsWith(".jpg")||path.endsWith(".jpeg"))?"image/jpeg":path.endsWith(".webp")?"image/webp":path.endsWith(".txt")?"text/plain":"text/html";
                    Map<String,String> headers=Compat.mapOf("Access-Control-Allow-Origin","https://app.kumone.local");
                    // 调试包优先读 files/hot/ 下的同名文件：改完资源 adb push 进这个目录再刷新页面即生效，不必重装
                    File hot=new File(new File(getFilesDir(),"hot"),path.substring(1));
                    if(BuildConfig.DEBUG&&hot.isFile())return new WebResourceResponse(mime,"UTF-8",200,"OK",headers,new FileInputStream(hot));
                    return new WebResourceResponse(mime,"UTF-8",200,"OK",headers,getAssets().open(path.substring(1)));
                }catch(Exception e){return empty(404);}
            }
            @Override public void onPageStarted(WebView view,String url,android.graphics.Bitmap icon){
                if (view == web) {
                    playerScreenRequested = false;
                    updatePlayerScreenOn();
                }
            }
            @Override public void onPageFinished(WebView view,String url){
                pageLoaded=true;
                renderCrashCount=0;
                applySafeAreaInsets(null);
                if(safeNoBlur&&web!=null){
                    web.evaluateJavascript("document.documentElement.classList.add('safe-no-blur');",null);
                }
                emitState();
            }
            @Override public boolean onRenderProcessGone(WebView view,RenderProcessGoneDetail detail){
                boolean didCrash=detail!=null&&detail.didCrash();
                Log.e("Antunes","Main WebView render process gone, didCrash="+didCrash+", fg="+activityForeground);
                if(destroyed)return true;
                pageLoaded=false;
                cancelResumeHealthWatchdog();
                if(didCrash){
                    renderCrashCount++;
                    safeNoBlur=true;
                    getSharedPreferences("ui_guard",MODE_PRIVATE).edit().putBoolean("no_blur",true).apply();
                }
                if(web==view){
                    playerScreenRequested = false;
                    updatePlayerScreenOn();
                    try{
                        if(rootContainer!=null)rootContainer.removeView(view);
                        view.removeJavascriptInterface("KumoneNative");
                        view.destroy();
                    }catch(Exception ignored){}
                    web=null;
                }else{
                    try{view.destroy();}catch(Exception ignored){}
                }
                closeQQWebView();
                if(qishuiPassport!=null)qishuiPassport.close();
                // 后台被系统回收渲染进程时不要在后台重建 WebView（无窗口 Surface 且容易再次被杀导致回前台白屏），
                // 标记后等 onResume() 回到前台时立刻重建加载。
                if(!activityForeground){
                    pendingWebRecreate=true;
                    return true;
                }
                if(renderCrashCount<=3){
                    ui.post(()->{
                        if(destroyed||!activityForeground)return;
                        recreateMainWebView();
                    });
                }else{
                    ui.post(()->{
                        if(destroyed||isFinishing())return;
                        new AlertDialog.Builder(MainActivity.this)
                            .setMessage(I18n.tr("页面渲染异常，请尝试重新加载。","Page rendering failed. Please try reloading."))
                            .setPositiveButton(I18n.tr("重新加载","Reload"),(d,which)->{
                                if(destroyed)return;
                                renderCrashCount=0;
                                recreateMainWebView();
                            })
                            .setNegativeButton(I18n.tr("关闭","Close"),(d,which)->finish())
                            .show();
                    });
                }
                return true;
            }
        });
        web=w;
        rootContainer.addView(w,new android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,ViewGroup.LayoutParams.MATCH_PARENT));
    }
    private void applySafeAreaInsets(WindowInsets wi){
        if(destroyed||web==null)return;
        WindowInsets insets=wi;
        if(insets==null){
            View decor=getWindow().getDecorView();
            if(decor!=null)insets=decor.getRootWindowInsets();
        }
        if(insets==null)return;
        final int top;
        final int bottom;
        if(Build.VERSION.SDK_INT>=Build.VERSION_CODES.R){
            android.graphics.Insets sys=insets.getInsets(WindowInsets.Type.systemBars());
            top=sys.top;
            bottom=sys.bottom;
        }else{
            top=insets.getSystemWindowInsetTop();
            bottom=insets.getSystemWindowInsetBottom();
        }
        float density=getResources().getDisplayMetrics().density;
        if(density<=0f)density=1f;
        String corners="";
        if(Build.VERSION.SDK_INT>=Build.VERSION_CODES.S){
            android.view.RoundedCorner left=insets.getRoundedCorner(android.view.RoundedCorner.POSITION_TOP_LEFT);
            android.view.RoundedCorner right=insets.getRoundedCorner(android.view.RoundedCorner.POSITION_TOP_RIGHT);
            if(left==null && right==null){
                corners="document.documentElement.style.removeProperty('--screen-top-left');"
                    +"document.documentElement.style.removeProperty('--screen-top-right');";
            }else{
                corners="document.documentElement.style.setProperty('--screen-top-left','"+(left==null?0:left.getRadius()/density)+"px');"
                    +"document.documentElement.style.setProperty('--screen-top-right','"+(right==null?0:right.getRadius()/density)+"px');";
            }
        }
        web.evaluateJavascript("document.documentElement.style.setProperty('--safe-top','"+(top/density)+"px');document.documentElement.style.setProperty('--safe-bottom','"+(bottom/density)+"px');"+corners,null);
    }
    private WebResourceResponse empty(int status){return new WebResourceResponse("text/plain","UTF-8",status,status==404?"Not Found":"Forbidden",Compat.mapOf(),new ByteArrayInputStream(new byte[0]));}
    private WebResourceResponse serveMotionCover(String name,WebResourceRequest req){
        File file=MotionCoverStore.shared(this).fileByName(name);
        if(file==null)return empty(404);
        long total=file.length();
        String rangeHeader=null;
        if(req!=null&&req.getRequestHeaders()!=null){
            for(Map.Entry<String,String> entry:req.getRequestHeaders().entrySet()){
                if("range".equalsIgnoreCase(entry.getKey())){rangeHeader=entry.getValue();break;}
            }
        }
        try{
            if(rangeHeader!=null&&rangeHeader.startsWith("bytes=")){
                String spec=rangeHeader.substring(6).trim();
                int comma=spec.indexOf(',');
                if(comma>=0)spec=spec.substring(0,comma).trim();
                int dash=spec.indexOf('-');
                if(dash>=0&&total>0){
                    String sPart=spec.substring(0,dash).trim();
                    String ePart=spec.substring(dash+1).trim();
                    long start=sPart.isEmpty()?Math.max(0,total-Long.parseLong(ePart)):Long.parseLong(sPart);
                    long end=ePart.isEmpty()?total-1:Math.min(total-1,Long.parseLong(ePart));
                    if(sPart.isEmpty())end=total-1;
                    if(start>=0&&start<=end&&start<total){
                        long len=end-start+1;
                        FileInputStream raw=new FileInputStream(file);
                        long skipped=0;
                        while(skipped<start){
                            long s=raw.skip(start-skipped);
                            if(s<=0){if(raw.read()<0)break;s=1;}
                            skipped+=s;
                        }
                        InputStream bounded=new InputStream(){
                            private long remaining=len;
                            @Override public int read()throws IOException{if(remaining<=0)return -1;int b=raw.read();if(b>=0)remaining--;return b;}
                            @Override public int read(byte[] b,int off,int n)throws IOException{if(remaining<=0)return -1;int got=raw.read(b,off,(int)Math.min(n,remaining));if(got>0)remaining-=got;return got;}
                            @Override public void close()throws IOException{raw.close();}
                        };
                        Map<String,String> headers=Compat.mapOf("Accept-Ranges","bytes","Content-Range","bytes "+start+"-"+end+"/"+total,"Content-Length",String.valueOf(len));
                        return new WebResourceResponse("video/mp4",null,206,"Partial Content",headers,bounded);
                    }
                }
            }
            Map<String,String> headers=Compat.mapOf("Accept-Ranges","bytes","Content-Length",String.valueOf(total));
            return new WebResourceResponse("video/mp4",null,200,"OK",headers,new FileInputStream(file));
        }catch(Exception e){
            return empty(404);
        }
    }
    /** 汇总所有已登录账号的「我喜欢的音乐」；单个平台异常时保留其他平台结果。 */
    private JSONArray allPlatformLiked(){
        JSONArray out=new JSONArray();
        try{
            JSONArray rows=api.allAccountLiked();
            if(rows!=null)for(int i=0;i<rows.length();i++)out.put(rows.get(i));
        }catch(Throwable e){try{out.put(new JSONObject().put("platform","netease").put("accountId","").put("error",e.getMessage()==null?"网易云收藏同步失败":e.getMessage()));}catch(JSONException ignored){}}
        try{
            JSONArray rows=qqAuth.allAccountLiked();
            if(rows!=null)for(int i=0;i<rows.length();i++)out.put(rows.get(i));
        }catch(Throwable e){try{out.put(new JSONObject().put("platform","qq").put("accountId","").put("error",e.getMessage()==null?"QQ 音乐收藏同步失败":e.getMessage()));}catch(JSONException ignored){}}
        try{
            JSONArray rows=extraAuth.allAccountLiked();
            if(rows!=null)for(int i=0;i<rows.length();i++)out.put(rows.get(i));
        }catch(Throwable e){try{out.put(new JSONObject().put("platform","extra").put("accountId","").put("error",e.getMessage()==null?"其他平台收藏同步失败":e.getMessage()));}catch(JSONException ignored){}}
        return out;
    }
    void reply(String id,Object data,String error){
        try{JSONObject result=new JSONObject().put("id",id).put("data",data==null?JSONObject.NULL:data).put("error",error==null?JSONObject.NULL:error);evaluate("window.dispatchEvent(new CustomEvent('native-reply',{detail:"+result+"}));");}catch(JSONException ignored){}
    }
    void evaluate(String js){ui.post(()->{if(!destroyed&&web!=null)web.evaluateJavascript(js,null);});}
    /** 剪贴板当前文本；不可读或为空时返回空串。 */
    String clipboardText(){
        ClipboardManager clipboard=(ClipboardManager)getSystemService(CLIPBOARD_SERVICE);
        if(clipboard==null||!clipboard.hasPrimaryClip())return "";
        ClipData clip=clipboard.getPrimaryClip();
        if(clip==null||clip.getItemCount()==0)return "";
        CharSequence text=clip.getItemAt(0).coerceToText(this);
        return text==null?"":text.toString().trim();
    }
    // Ordinary queues are replaced as a unit, except removal (length changes).
    // Never reuse the radio projection, which can change without replacing queue.
    private java.lang.ref.WeakReference<JSONArray> sentQueue = new java.lang.ref.WeakReference<>(null);
    private int sentLength, sentIndex;
    private long queueRevision;
    void emitState() { emitState(false); }

    private JSONObject savedDeck(int slot) throws JSONException {
        SharedPreferences p=getSharedPreferences(PlaybackService.stateName(slot),MODE_PRIVATE);
        String seed = p.getString("styleSeed", "");
        boolean isStyleRadio = !seed.isEmpty();
        return new JSONObject().put("queue",new JSONArray(p.getString("queue","[]")))
            .put("index",p.getInt("index",0)).put("mode",p.getString("mode","list")).put("repeatPassesLeft",p.getInt("repeatPassesLeft",0))
            .put("playing",false).put("savedPlaying",p.getBoolean("playing",false))
            .put("deckPlaying",false).put("level",p.getFloat("deckVolume",1f))
            .put("position",p.getInt("position",0)).put("duration",0).put("deck",slot)
            .put("loading",false).put("error","").put("live",false).put("fm",false).put("styleRadio",isStyleRadio);
    }

    private JSONObject phoneSnapshot() throws JSONException {
        PlaybackService.Engine active = PlaybackService.current;
        if (active != null) return active.phoneState();
        SharedPreferences p=getSharedPreferences("dualPlayback",MODE_PRIVATE);
        int main=p.getInt("main",0);
        boolean enabled=p.getBoolean("enabled",false);
        int focus=enabled?p.getInt("focus",main):main;
        JSONObject state=savedDeck(focus).put("dual",enabled).put("mainDeck",main);
        if(enabled){
            JSONObject peer=savedDeck(1-focus);
            JSONArray queue=(JSONArray)peer.remove("queue");
            peer.put("track",queue.optJSONObject(peer.optInt("index")));
            state.put("peer",peer);
        } else state.put("peer",JSONObject.NULL);
        return state;
    }

    private void configureDecks(String id,JSONObject args){
        try {
            SharedPreferences p=getSharedPreferences("dualPlayback",MODE_PRIVATE);
            boolean enabled=args.optBoolean("enabled",p.getBoolean("enabled",false));
            int main=p.getInt("main",0);
            if (enabled && args.optBoolean("swap")) main=1-main;
            int focus=enabled && args.optInt("focus",p.getInt("focus",main))==1 ? 1 : enabled?0:main;
            p.edit().putBoolean("enabled",enabled).putInt("main",main).putInt("focus",focus).apply();
            PlaybackService host=PlaybackService.instance;
            if(host!=null)host.configure(enabled,main,focus);
            sentQueue.clear();
            reply(id,phoneSnapshot(),null);
        }catch(Exception e){reply(id,null,"切换播放器失败");}
    }


    private boolean playerScreenRequested;
    private void updatePlayerScreenOn() {
        if (rootContainer == null) return;
        PlaybackService.Engine service = PlaybackService.current;
        boolean awake = playerScreenRequested && activityForeground && service != null && service.isPlaying();
        if (rootContainer.getKeepScreenOn() != awake) rootContainer.setKeepScreenOn(awake);
    }

    private void emitState(boolean periodic) {
        updatePlayerScreenOn();
        PlaybackService.Engine service = PlaybackService.current;
        if (service == null) return;
        JSONObject state = service.phoneState();
        JSONArray queue = state.optJSONArray("queue");
        int index = state.optInt("index");
        boolean reusable = queue != null && !state.optBoolean("fm") && !state.optBoolean("styleRadio");
        boolean unchanged = periodic && reusable && queue == sentQueue.get()
            && queue.length() == sentLength && index == sentIndex;
        if (unchanged) {
            state.remove("queue");
            state.remove("shuffleOrder");
        } else {
            sentQueue = new java.lang.ref.WeakReference<>(reusable ? queue : null);
            sentLength = queue == null ? 0 : queue.length();
            sentIndex = index;
            queueRevision++;
        }
        // Page loads and service broadcasts always supply a complete snapshot.
        evaluate("window.dispatchEvent(new CustomEvent('playback',{detail:{..."+state+
            ",queueRevision:"+queueRevision+"}}));");
    }
    final Runnable tick=new Runnable(){public void run(){if(destroyed)return;emitState(true);ui.postDelayed(this,500);}};
    class Bridge{
        private String carTransfer;
        private StringBuilder carData;
        private synchronized void carLibraryPart(JSONObject part) throws JSONException {
            if (!CarBrowserService.enabled(MainActivity.this)) return;
            int start = part.getInt("start");
            String transfer = part.getString("transfer");
            if (start == 0) { carTransfer = transfer; carData = new StringBuilder(); }
            if (!transfer.equals(carTransfer) || carData == null || start != carData.length()
                || start > 16000000) throw new JSONException("车载歌单传输中断");
            carData.append(part.getString("part"));
            if (part.getBoolean("last")) {
                StringBuilder complete = carData;
                carData = null;
                CarBrowserService.updateLibrary(MainActivity.this,new JSONObject(complete.toString()));
            }
        }
        @JavascriptInterface public void deckVolume(int slot,double volume){
            if ((slot!=0&&slot!=1)||!Double.isFinite(volume))return;
            ui.post(()->{
                float level=(float)Math.max(0,Math.min(1,volume));
                PlaybackService host=PlaybackService.instance;
                PlaybackService.Engine target=host==null?null:host.deck(slot);
                if(target!=null)target.setLevel(level);
                else getSharedPreferences(PlaybackService.stateName(slot),MODE_PRIVATE).edit().putFloat("deckVolume",level).apply();
            });
        }
        // Eight normalized meter values only; PCM never leaves the audio pipeline.
        @JavascriptInterface public String artworkLevels(){return ArtworkSpectrum.read();}
        @JavascriptInterface public String systemLanguage(){return java.util.Locale.getDefault().toLanguageTag();}
        @JavascriptInterface public void setPlayerScreenOn(boolean requested) {
            ui.post(() -> {
                if (destroyed) return;
                playerScreenRequested = requested;
                updatePlayerScreenOn();
            });
        }
        @JavascriptInterface public void call(String id,String operation,String raw){
            if(destroyed||id==null||operation==null||raw==null||id.length()>100||raw.length()>2*1024*1024)return;
            if ("touchFeedback".equals(operation)) {
                ui.post(() -> {
                    if (!destroyed && web != null) web.performHapticFeedback(android.view.HapticFeedbackConstants.VIRTUAL_KEY);
                });
                reply(id, null, null);
                return;
            }
            final long requestSession=api.sessionEpoch();
            if (Compat.setOf("switchAccount","logout","loginImport","neteaseWebSync","qqSwitchAccount","qqLogout","qqCookieLogin","qqSmsLogin",
                    "extraSwitchAccount","extraLogout","extraCookieLogin","extraSmsLogin").contains(operation)) downloadAccountRevision.incrementAndGet();
            final long requestDownloadRevision = downloadAccountRevision.get();
            final boolean isDownload = "download".equals(operation);
            final String requestDownloadOwner = (isDownload || "deleteDownload".equals(operation)) ? currentDownloadOwner() : null;
            final String requestDownloadQuality = isDownload ? getSharedPreferences("player",MODE_PRIVATE).getString("download_quality","exhigh") : null;
            final PlaybackSources.Mode requestDownloadMode = isDownload ? playbackSources.mode() : null;
            if ("beginAccountLogin".equals(operation) || "cancelAccountLogin".equals(operation)) {
                try {
                    String attempt = new JSONObject(raw).getString("attempt");
                    if ("beginAccountLogin".equals(operation)) api.beginLogin(attempt, requestSession);
                    else api.cancelLogin(attempt);
                    reply(id, new JSONObject(), null);
                } catch (Exception e) { reply(id, null, "登录状态已改变，请重试"); }
                return;
            }
            if(network.isShutdown())return;
            try{
            network.execute(()->{try{
                JSONObject a=new JSONObject(raw);Object result=new JSONObject();
                switch(operation){
                    case "status":result=api.status().put(DurationReporter.KEY_ENABLED,DurationReporter.reportingEnabled(MainActivity.this)).put("dualSupported",true).put("androidAuto",CarBrowserService.enabled(MainActivity.this));break;
                    case "androidAuto":
                        result=CarBrowserService.setEnabled(MainActivity.this,a.getBoolean("enabled"));
                        break;
                    case "carLibraryPart":carLibraryPart(a);break;
                    case "carLyrics":
                        CarBrowserService.updateLyrics(a);
                        break;
                    case "lyriconLyrics":
                        LyriconBridge.get(MainActivity.this).updateSong(a);
                        break;
                    case "toSimplified": {
                        JSONArray arr = a.optJSONArray("lines");
                        JSONArray out = new JSONArray();
                        if (arr != null) {
                            android.icu.text.Transliterator tr = null;
                            if (Build.VERSION.SDK_INT >= 29) {
                                try { tr = android.icu.text.Transliterator.getInstance("Traditional-Simplified"); } catch (Throwable ignored) {}
                            }
                            for (int i = 0; i < arr.length(); i++) {
                                String s = arr.optString(i, "");
                                if (tr != null && !s.isEmpty() && !containsJapaneseOrKorean(s)) {
                                    out.put(tr.transliterate(s));
                                } else {
                                    out.put(s);
                                }
                            }
                        }
                        result = new JSONObject().put("lines", out);
                        break;
                    }
                    case "carLibrary":
                        CarBrowserService.updateLibrary(MainActivity.this,a);
                        break;
                    case "playbackSources":result=playbackSourceSettings();break;
                    case "playbackSourceOptions":{
                        playbackSources.setOptions(a);result=playbackSourceSettings();break;
                    }
                    case "customSourcesList":
                        customSources.loadEnabledAsync();
                        result=customSources.snapshot();
                        break;
                    case "customSourceAvailableQualities":
                        result=customSources.availableQualities(a.getJSONObject("track"),api,qqAuth,extraAuth,row->{
                            if(requestSession!=api.sessionEpoch())return;
                            try{
                                JSONObject progress=new JSONObject().put("id",id).put("row",row);
                                evaluate("window.dispatchEvent(new CustomEvent('custom-quality-progress',{detail:"+progress+"}));");
                            }catch(JSONException ignored){}
                        });
                        break;
                    case "customSourceSelect": {
                        JSONObject track = a.getJSONObject("track");
                        // 取链失败不再直接报错：PlaybackService 里还有「上次同档位的整曲缓存」可用，
                        // 缓存也缺时才由播放层给出「暂无完整音源」。
                        CustomSourceManager.ResolvedStream stream = customSources.resolveCandidate(track, a.getJSONObject("candidate"), api, qqAuth, extraAuth);
                        // 服务可能没在跑（暂停久了被回收）：改成随 Intent 把音源信息一起带进去，
                        // 由服务启动后自己切档，避免「点了没反应」。
                        Intent switchIntent = new Intent(MainActivity.this, PlaybackService.class)
                                .putExtra("action", "customSource")
                                .putExtra("trackId", track.optLong("id"))
                                .putExtra("trackJson", track.toString())
                                .putExtra("customQuality", CustomSourceManager.tokenToAntunesQuality(a.optJSONObject("candidate").optString("token")));
                        if (a.has("deck")) switchIntent.putExtra("deck",a.optInt("deck"));
                        if (stream != null) {
                            switchIntent.putExtra("customUrl", stream.url)
                                    .putExtra("customServed", stream.quality)
                                    .putExtra("customScript", stream.scriptName)
                                    .putExtra("customPlatform", stream.sourcePlatform)
                                    .putExtra("customFlac", stream.isFlac);
                        }
                        try {
                            startForegroundService(switchIntent);
                            android.util.Log.d("AntunesCustom", "started service id=" + track.optLong("id") + " url=" + (stream == null ? "none" : "yes"));
                        } catch (Exception e) {
                            android.util.Log.d("AntunesCustom", "start failed: " + e);
                            evaluate("window.dispatchEvent(new CustomEvent('native-error',{detail:'播放服务启动失败'}));");
                        }
                        break;
                    }
                    case "customSourceImportUrl":
                        result=customSources.importOnline(a.getString("url"));
                        break;
                    case "pickLyricFont":
                    // 选择器是异步的，结果由 onActivityResult 单独回复；这里直接返回，
                    // 否则外层会先回一个空对象把前端的 Promise 提前结束掉。
                    ui.post(()->pickLyricFontFile(id,a.optBoolean("appleMusic")));
                    return;
                case "lyricFontLoad":{
                    org.json.JSONObject payload=new org.json.JSONObject();
                    File file=lyricFontFile(a.optBoolean("appleMusic"));
                    payload.put("data",file.isFile()?android.util.Base64.encodeToString(java.nio.file.Files.readAllBytes(file.toPath()),android.util.Base64.NO_WRAP):"");
                    result=payload;
                    break;
                }
                case "finishLyricFont":{
                    synchronized(lyricFontLock){
                        if(!a.getString("token").equals(pendingFontToken))throw new IOException("字体选择已过期，请重试");
                        File candidate=pendingFontFile();
                        if(a.optBoolean("commit")){
                            // WebView 已解码成功，同目录原子替换，写入失败保留原字体。
                            java.nio.file.Files.move(candidate.toPath(),lyricFontFile(pendingFontApple).toPath(),
                                java.nio.file.StandardCopyOption.ATOMIC_MOVE,java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                        }else candidate.delete();
                        pendingFontToken=null;
                    }
                    break;
                }
                case "lyricFontClear":{
                    File file=lyricFontFile(a.optBoolean("appleMusic"));
                    org.json.JSONObject payload=new org.json.JSONObject();
                    payload.put("cleared",file.delete()||!file.exists());
                    result=payload;
                    break;
                }
                case "customSourcePickFile":
                        ui.post(()->pickCustomSourceFiles(id));
                        return;
                    case "customSourceToggle":
                        customSources.setEnabled(a.getString("id"),a.getBoolean("enabled"));
                        result=customSources.snapshot();
                        break;
                    case "customSourceMove":
                        customSources.move(a.getString("id"),a.getInt("delta"));
                        result=customSources.snapshot();
                        break;
                    case "customSourceRemove":
                        customSources.remove(a.getString("id"));
                        result=customSources.snapshot();
                        break;
                    case "customSourceReload":
                        customSources.reload(a.getString("id"));
                        result=customSources.snapshot();
                        break;
                    case "customSourceMeasureLatency":
                        result=customSources.measureLatency(a.getString("id"));
                        break;
                    case "customSourceMeasureAll":
                        result=customSources.measureAllLatencies();
                        break;
                    case "request":result=api.request(a.getString("path"),a.optJSONObject("payload")==null?new JSONObject():a.getJSONObject("payload"),requestSession);break;
                    case "requestAs":result=api.requestAs(a.optLong("uid",0),a.getString("path"),a.optJSONObject("payload")==null?new JSONObject():a.getJSONObject("payload"));break;
                    case "pickPlaylistCover":ui.post(()->pickPlaylistCover(id,requestSession));return;
                    case "updatePlaylistCover":result=api.updatePlaylistCover(a.getLong("id"),a.getString("jpeg"),requestSession);break;
                    case "cookieLogin":api.cookieLogin(a.getString("cookie"),a.getString("attempt"),requestSession,qqAuth.savedCount()+extraAuth.savedCount());qqAuth.deactivateForSwitch();extraAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "finishAccountLogin":api.finishLogin(a.getString("attempt"),requestSession,qqAuth.savedCount()+extraAuth.savedCount());qqAuth.deactivateForSwitch();extraAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "accountLogin": {
                        String path=a.getString("path");
                        JSONObject login=api.loginRequest(path,a.getJSONObject("payload"),a.getString("attempt"),requestSession);
                        // A login result may include account details or credentials; the WebView only needs its status.
                        result=new JSONObject().put("code",login.optInt("code"));
                        if(path.equals("/login/qrcode/unikey"))((JSONObject)result).put("unikey",login.getString("unikey"));
                        break;
                    }
                    case "listAccounts": {
                        JSONArray combined=new JSONArray();
                        JSONArray ne=api.listAccounts();
                        for(int i=0;i<ne.length();i++)combined.put(ne.getJSONObject(i));
                        JSONArray qq=qqAuth.listAccounts();
                        for(int i=0;i<qq.length();i++)combined.put(qq.getJSONObject(i));
                        JSONArray extra=extraAuth.listAccounts();
                        for(int i=0;i<extra.length();i++)combined.put(extra.getJSONObject(i));
                        result=combined;
                        break;
                    }
                    case "switchAccount":api.switchAccount(a.getLong("id"),requestSession);qqAuth.deactivateForSwitch();extraAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "removeAccount":api.removeAccount(a.getLong("id"),requestSession);break;
                    case "logout":api.logout(requestSession);ui.post(()->resetPlaybackAfterAccountChange());break;
                    // 登录数据搬运：与 iOS LoginTransferService 同一份剪贴板 JSON。
                    case "loginExport": {
                        String text=LoginTransfer.exportJson(MainActivity.this);
                        ClipboardManager clipboard=(ClipboardManager)MainActivity.this.getSystemService(CLIPBOARD_SERVICE);
                        clipboard.setPrimaryClip(ClipData.newPlainText("Antunes 登录数据",text));
                        result=new JSONObject().put("ok",true).put("count",new JSONObject(text).getJSONArray("accounts").length());
                        break;
                    }
                    case "loginImport": {
                        String text=MainActivity.this.clipboardText();
                        if(text.isEmpty())throw new IOException("剪贴板是空的");
                        result=new JSONObject().put("ok",true).put("imported",LoginTransfer.importJson(MainActivity.this,text));
                        break;
                    }
                    case "configExport": {
                        final String content=a.optString("content","");
                        ui.post(()->saveSettingsConfigFile(id,content));
                        return;
                    }
                    case "configImport": {
                        ui.post(()->pickSettingsConfigFile(id));
                        return;
                    }
                    case "playbackSourceDefault": {
                        playbackSources.setImportedDefaultMode(a.optString("mode","path"));
                        result=playbackSources.settings();
                        break;
                    }
                    case "appLanguage": {
                        I18n.setLanguage(MainActivity.this, a.optString("value","system"));
                        result=new JSONObject().put("value",I18n.getLanguage());
                        break;
                    }
                    case "qqStatus":result=qqAuth.status();break;
                    case "qqRefreshNickname":result=qqAuth.refreshActiveNickname(a.optString("uin"));break;
                    case "qqWebEmbed":ui.post(()->embedQQWebView(id,a));return;
                    case "qqWebSync":ui.post(()->syncQQWebView(id));return;
                    case "neteaseWebSync":ui.post(()->syncNeteaseWebView(id,a.optString("attempt",""),requestSession));return;
                    case "qqWebClose":ui.post(()->{closeQQWebView();reply(id,new JSONObject(),null);});return;
                    case "qqQrStart":result=qqAuth.qrStart(a.optString("channel","qq"));break;
                    case "qqQrPoll": {
                        JSONObject qrRes=qqAuth.qrPoll(a.optString("channel","qq"),api.savedAccountCount()+extraAuth.savedCount());
                        result=qrRes;
                        if("success".equals(qrRes.optString("status",""))){
                            api.deactivateForSwitch();extraAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());
                        }
                        break;
                    }
                    case "qqQrCancel":qqAuth.cancelQrLogin();result=new JSONObject();break;
                    case "qqCookieLogin":result=qqAuth.loginWithCookieHeader(a.getString("cookie"),api.savedAccountCount()+extraAuth.savedCount());api.deactivateForSwitch();extraAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "qqSmsSend": {
                        String phone=a.getString("phone");
                        JSONObject sendRes=qqAuth.sendSmsCode(phone);
                        if(sendRes.optBoolean("needVerify",false)){
                            String secUrl=sendRes.optString("securityUrl","");
                            if(!showQQSecurityVerificationDialog(secUrl)){
                                throw new IOException("已取消安全验证");
                            }
                            JSONObject retryRes=qqAuth.sendSmsCode(phone);
                            if(retryRes.optBoolean("needVerify",false)){
                                throw new IOException("QQ 音乐的安全验证没有通过，请重试或改用其他登录方式（20276）");
                            }
                        }
                        result=new JSONObject().put("ok",true);
                        break;
                    }
                    case "qqSmsLogin": {
                        result=qqAuth.smsLogin(a.getString("phone"),a.getString("code"),api.savedAccountCount()+extraAuth.savedCount());
                        api.deactivateForSwitch();extraAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());
                        break;
                    }
                    case "qqSwitchAccount":result=qqAuth.switchAccount(a.getString("uin"));api.deactivateForSwitch();extraAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "qqRemoveAccount":qqAuth.removeAccount(a.getString("uin"));break;
                    case "qqLogout":result=qqAuth.logout();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "extraStatus":result=extraAuth.status();break;
                    case "extraRefreshProfile":result=extraAuth.refreshActiveProfile(a.optString("id"));break;
                    case "extraRefreshMembership":result=extraAuth.refreshMembership();break;
                    case "debugKugouVip":result=extraAuth.debugKugouVip();break;
                    case "extraQrStart": {
                        String p=a.getString("platform");
                        if("qishui".equals(p)){
                            if(qishuiPassport==null)qishuiPassport=new QishuiPassportWeb(MainActivity.this,rootContainer);
                            result=qishuiPassport.startQR();
                        }else{
                            result=extraAuth.qrStart(p);
                        }
                        break;
                    }
                    case "extraQrCancel": {
                        if(qishuiPassport!=null)qishuiPassport.close();
                        break;
                    }
                    case "extraQrPoll": {
                        String p=a.getString("platform");
                        JSONObject polled;
                        if("qishui".equals(p)){
                            if(qishuiPassport==null)qishuiPassport=new QishuiPassportWeb(MainActivity.this,rootContainer);
                            polled=qishuiPassport.pollQR(a.getString("key"),extraAuth,api.savedAccountCount()+qqAuth.savedCount());
                        }else{
                            polled=extraAuth.qrPoll(p,a.getString("key"),api.savedAccountCount()+qqAuth.savedCount());
                        }
                        if("success".equals(polled.optString("state"))){
                            api.deactivateForSwitch();qqAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());
                        }
                        result=polled;
                        break;
                    }
                    case "extraCookieLogin":result=extraAuth.cookieLogin(a.getString("platform"),a.getString("cookie"),api.savedAccountCount()+qqAuth.savedCount());api.deactivateForSwitch();qqAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "spotifyWebLogin": {
                        result=runSpotifyWebLogin();
                        api.deactivateForSwitch();qqAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());
                        break;
                    }
                    case "appleMusicWebLogin": {
                        result=runAppleMusicWebLogin();
                        api.deactivateForSwitch();qqAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());
                        break;
                    }
                    case "extraSmsSend": {
                        String p=a.getString("platform");
                        if("kugou".equals(p)){
                            result=extraAuth.kugouSmsSend(a.getString("phone"));
                        }else if("qishui".equals(p)){
                            if(qishuiPassport==null)qishuiPassport=new QishuiPassportWeb(MainActivity.this,rootContainer);
                            result=qishuiPassport.sendSmsCode(a.getString("phone"));
                        }else{
                            throw new IOException("该平台暂不支持短信验证码登录");
                        }
                        break;
                    }
                    case "extraSmsLogin": {
                        String p=a.getString("platform");
                        if("kugou".equals(p)){
                            result=extraAuth.kugouSmsLogin(a.getString("phone"),a.getString("code"),api.savedAccountCount()+qqAuth.savedCount());
                            api.deactivateForSwitch();qqAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());
                        }else if("qishui".equals(p)){
                            if(qishuiPassport==null)qishuiPassport=new QishuiPassportWeb(MainActivity.this,rootContainer);
                            result=qishuiPassport.smsLogin(a.getString("phone"),a.getString("code"),extraAuth,api.savedAccountCount()+qqAuth.savedCount());
                            api.deactivateForSwitch();qqAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());
                        }else{
                            throw new IOException("该平台暂不支持短信验证码登录");
                        }
                        break;
                    }
                    case "extraSwitchAccount":result=extraAuth.switchAccount(a.getString("id"));api.deactivateForSwitch();qqAuth.deactivateForSwitch();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "extraRemoveAccount":extraAuth.removeAccount(a.getString("id"));break;
                    case "extraLogout":result=extraAuth.logout();ui.post(()->resetPlaybackAfterAccountChange());break;
                    case "extraHome":result=extraAuth.fetchHome(a.optString("platform",""));break;
                    case "extraPlatformRecommend":result=extraAuth.fetchPlatformRecommend(a.optString("platform",""));break;
                    case "otherAccountPlaylists": {
                        // 只读别的账号凭证：任一平台失败都不影响其它平台返回。
                        // exclude = 设置里被单独关掉的账号作用域（platform:accountId），命中后连请求都不发。
                        JSONArray exclude=a.optJSONArray("exclude");
                        JSONArray accounts=new JSONArray();
                        try{
                            JSONArray extraScopes=extraAuth.otherAccountScopes();
                            for(int i=0;i<extraScopes.length();i++)accounts.put(extraScopes.opt(i));
                        }catch(Throwable ignored){}
                        try{
                            JSONArray neteaseScopes=api.otherAccountScopes(api.activeAccountId());
                            for(int i=0;i<neteaseScopes.length();i++)accounts.put(neteaseScopes.opt(i));
                        }catch(Throwable ignored){}
                        try{
                            JSONArray qqScopes=qqAuth.otherAccountScopes();
                            for(int i=0;i<qqScopes.length();i++)accounts.put(qqScopes.opt(i));
                        }catch(Throwable ignored){}
                        JSONArray other=new JSONArray();
                        StringBuilder errs=new StringBuilder();
                        if(!a.optBoolean("accountsOnly",false)){
                            try{
                                JSONArray extraRows=extraAuth.otherAccountPlaylists(exclude);
                                for(int i=0;i<extraRows.length();i++)other.put(extraRows.opt(i));
                            }catch(Throwable t){errs.append("extra:").append(t);}
                            try{
                                JSONArray neteaseRows=api.otherAccountPlaylists(api.activeAccountId(),exclude);
                                for(int i=0;i<neteaseRows.length();i++)other.put(neteaseRows.opt(i));
                            }catch(Throwable t){errs.append(errs.length()>0?" | ":"").append("netease:").append(t);}
                            try{
                                java.util.Set<String> skip=new java.util.HashSet<>();
                                if(exclude!=null)for(int i=0;i<exclude.length();i++)skip.add(exclude.optString(i,""));
                                JSONArray qqRows=qqAuth.otherAccountPlaylists(skip);
                                for(int i=0;i<qqRows.length();i++)other.put(qqRows.opt(i));
                            }catch(Throwable t){errs.append(errs.length()>0?" | ":"").append("qq:").append(t);}
                        }
                        result=new JSONObject().put("playlists",other).put("count",other.length()).put("accounts",accounts).put("errors",errs.toString());
                        break;
                    }
                    case "otherAccountPlaylistTracks": {
                        String p = a.optString("platform", "");
                        String aid = a.optString("accountId", "");
                        boolean adding = a.optBoolean("add", true);
                        if ("netease".equals(p)) {
                            long pid = 0L;
                            JSONObject pl = a.optJSONObject("playlist");
                            try { pid = Long.parseLong(pl != null ? pl.optString("id", "0") : "0"); } catch (Exception ignored) {}
                            if (pl != null && pl.optBoolean("favoriteTarget")) pid = api.likedPlaylistId(aid);
                            result = api.otherAccountModifyPlaylist(aid, pid, a.optJSONArray("songIds"), adding);
                        } else if ("qq".equals(p)) {
                            JSONObject pl = a.optJSONObject("playlist");
                            int dirid = pl != null ? pl.optInt("dirid", 0) : 0;
                            long tid = 0L;
                            try { tid = Long.parseLong(pl != null ? pl.optString("id", "0") : "0"); } catch (Exception ignored) {}
                            result = qqAuth.otherAccountModifyPlaylistSongs(aid, dirid, tid, a.optJSONArray("songIds"), adding);
                        } else {
                            result = extraAuth.otherAccountPlaylistTracks(p, aid, a.optJSONObject("playlist"), a.optJSONArray("tracks"), adding);
                        }
                        break;
                    }
                    case "extraExplore":result=extraAuth.fetchExplore(a.optString("category","推荐歌单"),a.optInt("offset",0),a.optJSONArray("exposureIds"),a.optString("platform",""));break;
                    case "extraQishuiSceneFeed":result=extraAuth.fetchQishuiSceneFeed(a.optString("mode","default"),a.optInt("sceneId",-1));break;
                    case "extraDaily":result=extraAuth.fetchDaily(a.optString("platform",""));break;
                    case "extraFm":result=extraAuth.fetchFM(a.optString("platform",""));break;
                    case "extraRank":result=extraAuth.fetchRank(a.optBoolean("week",true));break;
                    case "extraRecents":result=new JSONObject().put("data",extraAuth.fetchRecents());break;
                    case "extraRecordRecent":{final JSONObject rt=a.optJSONObject("track");if(rt!=null)new Thread(()->extraAuth.reportRecentPlay(rt)).start();result=new JSONObject().put("ok",true);break;}
                    case "extraCloud":result=extraAuth.fetchCloud();break;
                    case "extraLibrary":result=extraAuth.fetchLibrary();break;
                    case "allPlatformLiked":result=allPlatformLiked();break;
                    case "extraEntityTracks":result=extraAuth.entityTracks(a.getString("platform"),a.getString("kind"),a.getString("id"));break;
                    case "extraArtistAlbums":result=extraAuth.artistAlbums(a.getString("platform"),a.optString("id",""),a.optString("name",""));break;
                    case "kugouChorus":result=extraAuth.kugouChorus(a.getJSONArray("hashes"));break;
                    case "extraSearch":result=extraAuth.search(a.getString("query"),a.optInt("type",1),a.optInt("limit",30),a.optString("platform",""));break;
                    case "hotSearch":{
                        String p=a.optString("platform","netease");
                        int lim=a.optInt("limit",30);
                        JSONArray words=new JSONArray();
                        if("qq".equals(p)){words=qqAuth.hotSearch(lim);}
                        else if("kugou".equals(p)||"qishui".equals(p)||"bodian".equals(p)||"spotify".equals(p)||"applemusic".equals(p)){words=("spotify".equals(p)||"applemusic".equals(p))?new JSONArray():extraAuth.hotSearch(p,lim);}
                        else{
                            LinkedHashSet<String> seen=new LinkedHashSet<>();
                            try{
                                JSONObject resp=api.request("/search/hot/detail",new JSONObject());
                                JSONArray data=resp.optJSONArray("data");
                                if(data!=null)for(int i=0;i<data.length()&&seen.size()<lim;i++){
                                    JSONObject r=data.optJSONObject(i);
                                    String w=r!=null?r.optString("searchWord","").trim():"";
                                    if(!w.isEmpty())seen.add(w);
                                }
                            }catch(Exception ignored){}
                            if(seen.size()<lim){
                                JSONObject resp=api.request("/search/hot",new JSONObject().put("type","1111"));
                                JSONObject res=resp.optJSONObject("result");
                                JSONArray hots=res!=null?res.optJSONArray("hots"):null;
                                if(hots!=null)for(int i=0;i<hots.length()&&seen.size()<lim;i++){
                                    JSONObject r=hots.optJSONObject(i);
                                    String w=r!=null?r.optString("first","").trim():"";
                                    if(!w.isEmpty())seen.add(w);
                                }
                            }
                            for(String w:seen)words.put(w);
                        }
                        result=new JSONObject().put("words",words);
                        break;
                    }
                    case "extraQishuiRadioTracks":result=extraAuth.fetchQishuiRadioTracks(a.optString("id",""));break;
                    case "artworkTexture":result=ArtworkSpectrum.cover();break;
                    case "imageSamples":result=MusicApi.imageSamples(a.optString("url",""),a.optInt("size",16));break;
                    case "extraPlaylistDetail":result=extraAuth.fetchPlaylistDetail(a.getString("id"),a.optBoolean("isToplist",false),a.optString("listId",""),a.optString("specialId",""),a.optInt("sourceType",0),a.optString("platform",""));break;
                    case "extraLyric":result=extraAuth.fetchLyrics(a.optJSONObject("track"));break;
                    case "fallbackLyric":result=extraAuth.fetchFallbackLyrics(a.optJSONObject("track"),a.optString("source","auto"));break;
                    case "extraComments":result=extraAuth.fetchComments(a.optJSONObject("track"),a.optInt("page",0),a.optString("sort","both"));break;
                    case "extraCreatePlaylist":result=extraAuth.createPlaylist(a.optString("name",""),a.optBoolean("isPrivate",false));break;
                    case "extraDeletePlaylist":result=extraAuth.deletePlaylist(a.optJSONObject("playlist"));break;
                    case "extraRenamePlaylist":result=extraAuth.renamePlaylist(a.optJSONObject("playlist"),a.optString("name",""));break;
                    case "extraPlaylistTracks":result=extraAuth.playlistTracks(a.optJSONObject("playlist"),a.optJSONArray("tracks"),a.optBoolean("add",true));break;
                    case "extraUpdatePlaylistCover":result=extraAuth.updatePlaylistCover(a.getString("id"),a.getString("jpeg"));break;
                    case "qqLibrary":result=qqAuth.fetchLibrary();break;
                    case "qqPlaylistDetail":result=qqAuth.fetchPlaylistDetail(a.getString("id"),a.optString("accountUin",""),a.optBoolean("publicRead",false));break;
                    case "qqLyric":result=qqAuth.fetchLyrics(a.getString("mid"));break;
                    case "qqHome":result=qqAuth.fetchHome();break;
                    case "qqExplore":result=qqAuth.fetchExplore(a.optString("category","推荐歌单"),a.optInt("offset",0));break;
                    case "qqToplistDetail":result=qqAuth.fetchToplistDetail(Integer.parseInt(a.getString("id")));break;
                    case "qqDaily":result=qqAuth.fetchDailyTracks();break;
                    case "qqFm":result=qqAuth.fetchFM();break;
                    case "qqListenRank":result=qqAuth.fetchListeningRank(a.optBoolean("week",true));break;
                    case "qqRecents":result=qqAuth.fetchRecentPlays();break;
                    case "qqSearch":result=qqAuth.search(a.getString("query"),a.optInt("type",1),a.optInt("limit",30));break;
                    case "qqAlbumDetail":result=qqAuth.fetchAlbumDetail(a.getString("mid"));break;
                    case "qqArtistDetail":result=qqAuth.fetchArtistDetail(a.getString("mid"));break;
                    case "qqArtistSongs":result=qqAuth.fetchArtistSongs(a.getString("mid"),a.optInt("begin",0),a.optInt("number",100));break;
                    case "qqComments":result=qqAuth.fetchComments(a.getLong("id"),a.optInt("page",0),a.optBoolean("hotOnly",false));break;
                    case "qqCreatePlaylist":result=qqAuth.createPlaylist(a.getString("name"));break;
                    case "qqDeletePlaylist":result=qqAuth.deletePlaylist(a.getInt("dirid"));break;
                    case "qqUpdatePlaylist":result=qqAuth.updatePlaylistInfo(a.getInt("dirid"),a.optString("name",""),a.optString("desc",""));break;
                    case "qqUpdatePlaylistCover":result=qqAuth.updatePlaylistCover(a.getString("id"),a.getInt("dirid"),a.getString("jpeg"));break;
                    case "reorderPlaylistTracks": {
                        String rp = a.optString("platform", "netease");
                        if ("qq".equals(rp)) {
                            result = qqAuth.reorderPlaylistTracks(a.optString("id", ""), a.optInt("dirid", 0), a.getJSONArray("trackIds"));
                        } else if ("netease".equals(rp)) {
                            result = api.reorderPlaylistTracks(a.getLong("id"), a.getJSONArray("trackIds"));
                        } else {
                            throw new IOException("当前平台暂不支持同步歌单排序");
                        }
                        break;
                    }
                    case "artistLogo":
                        result = resolveArtistLogo(a.optString("name", ""), a.optJSONArray("aliases"));
                        break;
                    case "qqPlaylistSongs":result=qqAuth.modifyPlaylistSongs(a.getInt("dirid"),a.optLong("tid",0L),a.getJSONArray("songIds"),a.optBoolean("add",true));break;
                    case "qqSubscribePlaylist":result=qqAuth.subscribePlaylist(a.getString("id"),a.optBoolean("subscribe",true));break;
                    case "qqCollections":result=qqAuth.fetchCollections();break;
                    case "qqLikeComment":result=qqAuth.likeComment(a.getLong("songId"),a.getString("commentId"),a.optBoolean("like",true));break;
                    case "refreshPlaybackSnapshot":ui.post(MainActivity.this::emitState);break;
                    case "dualPlayer":ui.post(()->configureDecks(id,a));return;
                    case "state":
                        ui.post(()->{try{reply(id,phoneSnapshot(),null);}catch(Exception e){reply(id,null,"播放状态读取失败");}});
                        return;
                    case "control":ui.post(()->{if(requestSession==api.sessionEpoch())control(a);});break;
                    // 音质七档（与 MeloX 一致）：写进偏好，播放时按档位请求，
                    // 拿不到会自动往下降。
                    case "mixConfig": {
                        String mixMode = "fixed".equals(a.optString("mode", "smart")) ? "fixed" : "smart";
                        int mixSeconds = Math.max(3, Math.min(20, a.optInt("seconds", 8)));
                        String mixCurve = a.optString("curve", "equalPower");
                        if (!"smooth".equals(mixCurve) && !"linear".equals(mixCurve)) mixCurve = "equalPower";
                        int rawBars = a.optInt("bars", 8);
                        int mixBars = (rawBars == 4 || rawBars == 16) ? rawBars : 8;
                        int rawCut = a.optInt("cut", 4);
                        int mixCut = (rawCut == 0 || rawCut == 2 || rawCut == 8) ? rawCut : 4;
                        boolean mixTempo = a.has("tempo") ? a.optBoolean("tempo", true) : a.optBoolean("smart", true);
                        int mixMaxRate = Math.max(1, Math.min(8, a.optInt("maxRate", 5)));
                        boolean mixSkip = a.optBoolean("skip", true);
                        boolean mixStreams = a.optBoolean("streams", true);
                        float mixConfidence = (float) Math.max(0.2, Math.min(0.8, a.optDouble("confidence", 0.42)));
                        String mixFallback = a.optString("fallback", "crossfade");
                        if (!"shortCrossfade".equals(mixFallback) && !"normal".equals(mixFallback)) mixFallback = "crossfade";
                        getSharedPreferences("player", MODE_PRIVATE).edit()
                            .putBoolean("mixEnabled", a.optBoolean("enabled"))
                            .putString("mixMode", mixMode)
                            .putInt("mixSeconds", mixSeconds)
                            .putString("mixCurve", mixCurve)
                            .putInt("mixBars", mixBars)
                            .putInt("mixCut", mixCut)
                            .putBoolean("mixTempo", mixTempo)
                            .putBoolean("mixSmart", mixTempo)
                            .putInt("mixMaxRate", mixMaxRate)
                            .putBoolean("mixSkip", mixSkip)
                            .putBoolean("mixStreams", mixStreams)
                            .putFloat("mixConfidence", mixConfidence)
                            .putString("mixFallback", mixFallback)
                            .apply();
                        ui.post(() -> { if (PlaybackService.current != null) PlaybackService.current.host.each(PlaybackService.Engine::mixConfigChanged); });
                        break;
                    }
                    case "quality":getSharedPreferences("player",MODE_PRIVATE).edit().putString("quality",MusicApi.normalizeQuality(a.optString("value"))).apply();break;
                    case "qualityWifi":{
                        SharedPreferences p=getSharedPreferences("player",MODE_PRIVATE);
                        p.edit().putString("qualityWifi",MusicApi.normalizeQuality(a.optString("value"))).apply();
                        p.edit().putString("quality",PlaybackService.Engine.effectivePlaybackQuality(MainActivity.this)).apply();
                        result=new JSONObject().put("cellular",PlaybackService.Engine.isCellularNetwork(MainActivity.this));
                        break;
                    }
                    case "qualityCellular":{
                        SharedPreferences p=getSharedPreferences("player",MODE_PRIVATE);
                        p.edit().putString("qualityCellular",MusicApi.normalizeQuality(a.optString("value"))).apply();
                        p.edit().putString("quality",PlaybackService.Engine.effectivePlaybackQuality(MainActivity.this)).apply();
                        result=new JSONObject().put("cellular",PlaybackService.Engine.isCellularNetwork(MainActivity.this));
                        break;
                    }
                    case "downloadQuality":getSharedPreferences("player",MODE_PRIVATE).edit().putString("download_quality",MusicApi.normalizeQuality(a.optString("value"))).apply();break;
                    case "preferLocal":{
                        getSharedPreferences("player",MODE_PRIVATE).edit().putBoolean("preferLocal",a.getBoolean("value")).apply();
                        ui.post(() -> {
                            if (PlaybackService.current != null) PlaybackService.current.host.each(engine -> {
                                engine.mixConfigChanged();
                                engine.scheduleQueuePrefetch();
                            });
                        });
                        break;
                    }
                    case "durationReport":{
                        String key = a.optString("key", DurationReporter.KEY_ENABLED);
                        if (Compat.setOf(DurationReporter.KEY_ENABLED, DurationReporter.KEY_NETEASE,
                                DurationReporter.KEY_QQ, DurationReporter.KEY_QISHUI, DurationReporter.KEY_KUGOU).contains(key)) {
                            boolean val = a.getBoolean("value");
                            SharedPreferences settings = getSharedPreferences("player", MODE_PRIVATE);
                            if (settings.getBoolean(key, !DurationReporter.KEY_ENABLED.equals(key)) != val) {
                                settings.edit().putBoolean(key, val).apply();
                                ui.post(() -> {
                                    if (PlaybackService.current != null) PlaybackService.current.host.each(engine -> {
                                        if (engine.durationReporter != null) engine.durationReporter.settingsChanged(key);
                                    });
                                });
                            }
                        }
                        break;
                    }
                    case "durationReportStats":
                        result = DurationReporter.reportedSummaries(MainActivity.this);
                        break;
                    case "durationReportFlush": {
                        DurationReporter dr = PlaybackService.current != null && PlaybackService.current.host.selected != null
                                ? PlaybackService.current.host.selected.durationReporter : null;
                        if (dr != null) {
                            result = dr.manualRefreshAndFlushSync();
                        } else {
                            JSONObject fallback = new JSONObject();
                            fallback.put("uploadedSegments", 0);
                            fallback.put("uploadedSeconds", 0);
                            fallback.put("remainingSegments", 0);
                            fallback.put("remainingSeconds", 0);
                            fallback.put("summaries", DurationReporter.reportedSummaries(MainActivity.this));
                            result = fallback;
                        }
                        break;
                    }
                    case "dlnaState":
                        result = DlnaCastService.get().snapshot(MainActivity.this);
                        break;
                    case "dlnaScan":
                        result = DlnaCastService.get().scanSync(MainActivity.this);
                        break;
                    case "dlnaConnect":
                        result = DlnaCastService.get().connect(MainActivity.this, a.optString("id", ""));
                        break;
                    case "dlnaDisconnect":
                        result = DlnaCastService.get().disconnect(MainActivity.this);
                        break;
                    case "dlnaAddManual":
                        result = DlnaCastService.get().addManualSync(MainActivity.this, a.optString("ip", ""));
                        break;
                    case "dlnaRemoveManual":
                        result = DlnaCastService.get().removeManual(MainActivity.this, a.optString("id", ""));
                        break;
                    case "preloadCount":{
                        int count=Math.max(1,Math.min(10,a.optInt("value",1)));
                        getSharedPreferences("player",MODE_PRIVATE).edit().putInt("preload_count",count).apply();
                        ui.post(()->{if(PlaybackService.current!=null)PlaybackService.current.host.each(PlaybackService.Engine::scheduleQueuePrefetch);});
                        break;
                    }
                    case "preloadWifiOnly":{
                        boolean wifiOnly=a.optBoolean("value",true);
                        getSharedPreferences("player",MODE_PRIVATE).edit().putBoolean("preload_wifi_only",wifiOnly).apply();
                        ui.post(()->{if(PlaybackService.current!=null)PlaybackService.current.host.each(PlaybackService.Engine::scheduleQueuePrefetch);});
                        break;
                    }
                    case "eq":
                        JSONArray bands=a.getJSONArray("bands");if(bands.length()!=10)throw new Exception("音效参数无效");for(int n=0;n<10;n++)if(Math.abs(bands.getInt(n))>12)throw new Exception("音效参数无效");
                        getSharedPreferences("player",MODE_PRIVATE).edit().putString("eq",bands.toString()).putBoolean("eqEnabled",a.optBoolean("enabled")).apply();ui.post(()->{if(PlaybackService.current!=null)PlaybackService.current.host.each(PlaybackService.Engine::applyEQ);});break;
                    case "downloads":result=downloads();break;
                    case "saveLyric":saveLyric(a.getString("id"),a.getString("text"));break;
                    case "lyric":result=readLyric(a.getString("id"));break;
                    case "appDataStats":result=appDataStats();break;
                    case "lyricStats":result=lyricStats();break;
                    case "clearSongCache":clearSongCache();break;
                    case "clearLyrics":clearLyrics();break;
                    case "readCommentCache":result=readCommentCache(a.optString("key",""));break;
                    case "writeCommentCache":writeCommentCache(a.optString("key",""),a.optString("data",""));break;
                    case "motionCover":{
                        JSONObject track=a.optJSONObject("track");
                        boolean cachedOnly=a.optBoolean("cachedOnly",false);
                        MotionCoverStore store=MotionCoverStore.shared(MainActivity.this);
                        String targetAlbumKey=MotionCoverStore.albumKey(track);
                        File video=cachedOnly?store.cached(track):store.video(track,(phase,progress)->{
                            ui.post(()->{
                                if(web==null)return;
                                web.evaluateJavascript(
                                    "window.dispatchEvent(new CustomEvent('motion-cover-progress',{detail:{albumKey:"
                                    +JSONObject.quote(targetAlbumKey==null?"":targetAlbumKey)
                                    +",phase:"+JSONObject.quote(phase)
                                    +",progress:"+String.format(java.util.Locale.US,"%.4f",progress)
                                    +"}}))",null);
                            });
                        });
                        String url=video!=null?("https://app.kumone.local/motion-cover/"+video.getName()):"";
                        result=new JSONObject().put("url",url).put("albumKey",targetAlbumKey);
                        break;
                    }
                    case "clearMotionCoverCache":
                        MotionCoverStore.shared(MainActivity.this).clear();
                        break;
                    case "download":result=download(a.getJSONObject("track"),requestSession,requestDownloadOwner,MusicApi.normalizeQuality(a.optString("quality",requestDownloadQuality)),requestDownloadMode,requestDownloadRevision);break;
                    case "deleteDownload":
                        long songId=a.getLong("id");if(songId<=0)throw new Exception("歌曲无效");
                        String delPlatform=a.optString("platform","");
                        if(delPlatform.isEmpty()&&extraAuth!=null&&extraAuth.isLoggedIn())delPlatform=extraAuth.activePlatform();
                        boolean qqDel="qq".equals(delPlatform)||(qqAuth!=null&&qqAuth.isLoggedIn());
                        boolean extraDel="kugou".equals(delPlatform)||"qishui".equals(delPlatform)||"bodian".equals(delPlatform)||"spotify".equals(delPlatform)||"applemusic".equals(delPlatform);
                        requireDownloadOwner(requestDownloadOwner,requestSession,requestDownloadRevision);
                        File delDir=OfflineDownload.directory(MainActivity.this,requestDownloadOwner);
                        String delKey=extraDel&&OfflineDownload.read(MainActivity.this,delDir,delPlatform+"_"+songId,requestDownloadOwner)!=null
                                ?delPlatform+"_"+songId:(qqDel&&OfflineDownload.read(MainActivity.this,delDir,"qq_"+songId,requestDownloadOwner)!=null?("qq_"+songId):String.valueOf(songId));
                        OfflineDownload.delete(MainActivity.this,delDir,delKey,requestDownloadOwner);
                        File merged=new File(delDir,delKey+".txt");if(merged.exists())merged.delete();
                        File stray=new File(lyricsDir(),delKey+".txt");if(stray.exists())stray.delete();
                        break;
                    case "concurrentPlayback": {
                        boolean enabled = a.getBoolean("enabled");
                        ui.post(() -> {
                            getSharedPreferences("player", MODE_PRIVATE).edit()
                                .putBoolean("allowConcurrentPlayback", enabled).apply();
                            if (PlaybackService.current != null) PlaybackService.current.host.each(deck->deck.setConcurrentPlayback(enabled));
                        });
                        break;
                    }
                    case "checkAppUpdate":
                        ui.post(() -> mobileUpdater.check(true));
                        break;
                    case "openUrl":
                        String href=a.optString("url","");
                        if(href.startsWith("https://")||href.startsWith("http://")
                            ||href.startsWith("mqqapi://")||href.startsWith("mqqwpa://")||href.startsWith("mqq://")){
                            Intent viewIntent=new Intent(Intent.ACTION_VIEW,android.net.Uri.parse(href));
                            viewIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                            if(viewIntent.resolveActivity(getPackageManager())!=null){
                                ui.post(()->{ try{ startActivity(viewIntent); }catch(Exception ignored){} });
                            }else if(href.startsWith("mqqapi://")||href.startsWith("mqqwpa://")||href.startsWith("mqq://")){
                                throw new IOException("未检测到 QQ 客户端");
                            }
                        }
                        break;
                    case "systemVolume":{
                        android.media.AudioManager am=(android.media.AudioManager)getSystemService(AUDIO_SERVICE);
                        if(am!=null){
                            int max=Math.max(1,am.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC));
                            if(a.has("value")){
                                double v=Math.max(0.0,Math.min(1.0,a.optDouble("value",1.0)));
                                am.setStreamVolume(android.media.AudioManager.STREAM_MUSIC,(int)Math.round(v*max),0);
                            }
                            result=(double)am.getStreamVolume(android.media.AudioManager.STREAM_MUSIC)/(double)max;
                        }else{
                            result=1.0;
                        }
                        break;
                    }
                    case "theme":ui.post(()->{if(destroyed||web==null)return;boolean dark=a.optBoolean("dark");setWebBackdrop(dark);getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE|View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN|View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION|(dark?0:View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR|View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR));});break;
                    case "moveToBack":ui.post(()->moveTaskToBack(true));break;
                    // 关于页的版本号：跟着 build.gradle 的 versionName 走，不再写死在 JS 里。
                    case "appVersion":
                        result=BuildConfig.VERSION_NAME;
                        break;
                    default:throw new Exception("未识别的操作");
                }
                reply(id,result,null);
            }catch(Throwable e){String message=(operation.equals("cookieLogin"))?"Cookie 登录验证失败，请检查后重试":e instanceof SocketTimeoutException?"网络连接超时，请重试":e.getMessage();reply(id,null,message==null?"操作失败，请重试":message);}});
            }catch(RejectedExecutionException ignored){}
        }
    }
    private void pickPlaylistCover(String request, long session){
        if(coverPickerRequest!=null){reply(request,null,"正在选择封面");return;}
        if(session!=api.sessionEpoch()||(!api.loggedIn()&&!qqAuth.isLoggedIn())){reply(request,null,"登录状态已改变，请重试");return;}
        Intent picker=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("image/*");
        try{
            coverPickerRequest=request;coverPickerSession=session;
            startActivityForResult(picker,PLAYLIST_COVER_REQUEST);
        }catch(ActivityNotFoundException e){coverPickerRequest=null;reply(request,null,"找不到照片选择器");}
    }

    private void pickLyricFontFile(String request, boolean appleMusic){
        if(lyricFontRequest!=null){reply(request,null,"正在选择字体文件");return;}
        // 不设 MIME 过滤：很多设备把 .ttf 认成 application/octet-stream 或干脆不识别，
        // 过滤后文件列表会空；格式在拿到字节后用文件头校验。
        Intent picker=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*");
        try{
            appleLyricFont=appleMusic;
            lyricFontRequest=request;
            startActivityForResult(picker,LYRIC_FONT_REQUEST);
        }catch(ActivityNotFoundException e){lyricFontRequest=null;reply(request,null,"找不到文件选择器");}
    }

    private void pickCustomSourceFiles(String request){
        if(customSourcePickerRequest!=null){reply(request,null,"正在选择脚本文件");return;}
        Intent picker=new Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE,true);
        try{
            customSourcePickerRequest=request;
            startActivityForResult(picker,CUSTOM_SOURCE_PICK_REQUEST);
        }catch(ActivityNotFoundException e){customSourcePickerRequest=null;reply(request,null,"找不到文件选择器");}
    }

    private void saveSettingsConfigFile(String request,String content){
        if(configExportRequest!=null){reply(request,null,I18n.tr("正在保存配置文件","Already saving configuration file"));return;}
        Intent picker=new Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("application/json")
            .putExtra(Intent.EXTRA_TITLE,"Antunes-Config.json");
        try{
            configExportRequest=request;
            configExportContent=content!=null?content:"";
            startActivityForResult(picker,CONFIG_EXPORT_REQUEST);
        }catch(ActivityNotFoundException e){
            configExportRequest=null;configExportContent=null;
            reply(request,null,I18n.tr("找不到文件选择器","No file picker available"));
        }
    }

    private void pickSettingsConfigFile(String request){
        if(configImportRequest!=null){reply(request,null,I18n.tr("正在选择配置文件","Already choosing configuration file"));return;}
        Intent picker=new Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*");
        try{
            configImportRequest=request;
            startActivityForResult(picker,CONFIG_IMPORT_REQUEST);
        }catch(ActivityNotFoundException e){
            configImportRequest=null;
            reply(request,null,I18n.tr("找不到文件选择器","No file picker available"));
        }
    }

    @Override protected void onActivityResult(int code,int result,Intent data){
        super.onActivityResult(code,result,data);
        if(code==WEB_FILE_CHOOSER_REQUEST){
            if(webFileChooserCallback!=null){
                android.net.Uri[] picked=null;
                if(result==RESULT_OK&&data!=null){
                    android.content.ClipData images=data.getClipData();
                    if(images!=null&&images.getItemCount()>0){
                        java.util.ArrayList<android.net.Uri> urls=new java.util.ArrayList<>();
                        for(int i=0;i<images.getItemCount();i++){
                            android.net.Uri uri=images.getItemAt(i).getUri();
                            if(uri!=null)urls.add(uri);
                        }
                        picked=urls.toArray(new android.net.Uri[0]);
                    }else if(data.getData()!=null)picked=new android.net.Uri[]{data.getData()};
                }
                webFileChooserCallback.onReceiveValue(picked);
                webFileChooserCallback=null;
            }
            return;
        }
        if(code==LYRIC_FONT_REQUEST&&lyricFontRequest!=null){
            String request=lyricFontRequest;lyricFontRequest=null;
            final boolean appleMusic=appleLyricFont;
            if(result!=RESULT_OK||data==null||data.getData()==null){reply(request,null,null);return;}
            android.net.Uri uri=data.getData();
            network.execute(()->{
                try{
                    String name="lyric.ttf";
                    try(android.database.Cursor c=getContentResolver().query(uri,new String[]{android.provider.OpenableColumns.DISPLAY_NAME},null,null,null)){
                        if(c!=null&&c.moveToFirst()){String n=c.getString(0);if(n!=null&&!n.isEmpty())name=n;}
                    }catch(Exception ignored){}
                    byte[] bytes;
                    try(InputStream in=getContentResolver().openInputStream(uri)){
                        if(in==null)throw new IOException("无法读取字体文件");
                        bytes=CustomSourceManager.readBytes(in,20*1024*1024+1);
                    }
                    if(bytes==null||bytes.length<12)throw new IOException("字体文件为空或已损坏");
                    if(bytes.length>20*1024*1024)throw new IOException("字体文件超过 20MB");
                    int b0=bytes[0]&0xff,b1=bytes[1]&0xff,b2=bytes[2]&0xff,b3=bytes[3]&0xff;
                    boolean ttf=(b0==0&&b1==1&&b2==0&&b3==0)||(b0=='O'&&b1=='T'&&b2=='T'&&b3=='O');
                    if(!ttf)throw new IOException("只支持 .ttf / .otf 字体文件");
                    JSONObject payload=new JSONObject();
                    payload.put("name",name);
                    payload.put("data",android.util.Base64.encodeToString(bytes,android.util.Base64.NO_WRAP));
                    synchronized(lyricFontLock){
                        pendingFontToken=null;
                        try(FileOutputStream out=new FileOutputStream(pendingFontFile())){
                            out.write(bytes);
                            out.getFD().sync();
                        }
                        pendingFontApple=appleMusic;
                        pendingFontToken=UUID.randomUUID().toString();
                        payload.put("token",pendingFontToken);
                    }
                    reply(request,payload,null);
                }catch(Throwable e){reply(request,null,e.getMessage()==null?"字体导入失败":e.getMessage());}
            });
            return;
        }
        if(code==CUSTOM_SOURCE_PICK_REQUEST&&customSourcePickerRequest!=null){
            String request=customSourcePickerRequest;customSourcePickerRequest=null;
            if(result!=RESULT_OK||data==null){reply(request,null,null);return;}
            network.execute(()->{
                try{
                    java.util.List<android.net.Uri> uris=new java.util.ArrayList<>();
                    if(data.getClipData()!=null){
                        for(int i=0;i<data.getClipData().getItemCount();i++) uris.add(data.getClipData().getItemAt(i).getUri());
                    }else if(data.getData()!=null){
                        uris.add(data.getData());
                    }
                    int ok=0;
                    StringBuilder errs=new StringBuilder();
                    for(android.net.Uri u:uris){
                        String name="script.js";
                        try(android.database.Cursor c=getContentResolver().query(u,new String[]{android.provider.OpenableColumns.DISPLAY_NAME},null,null,null)){
                            if(c!=null&&c.moveToFirst()){String n=c.getString(0);if(n!=null&&!n.isEmpty())name=n;}
                        }catch(Exception ignored){}
                        try(InputStream in=getContentResolver().openInputStream(u)){
                            if(in==null)throw new IOException("无法读取文件");
                            byte[] bytes=CustomSourceManager.readBytes(in,5*1024*1024+1);
                            customSources.importScriptBytes(bytes,name,"");
                            ok++;
                        }catch(Throwable ex){
                            if(errs.length()>0)errs.append("\n");
                            errs.append(name).append("：").append(ex.getMessage()!=null?ex.getMessage():ex.getClass().getSimpleName());
                        }
                    }
                    if(ok==0&&errs.length()>0)throw new IOException(errs.toString());
                    reply(request,new JSONObject().put("count",ok).put("errors",errs.toString()).put("sources",customSources.snapshot()),null);
                }catch(Exception e){reply(request,null,e.getMessage()!=null?e.getMessage():"导入失败");}
            });
            return;
        }
        if(code==CONFIG_EXPORT_REQUEST&&configExportRequest!=null){
            String request=configExportRequest,content=configExportContent!=null?configExportContent:"";
            configExportRequest=null;configExportContent=null;
            if(result!=RESULT_OK||data==null||data.getData()==null){reply(request,new JSONObject(),null);return;}
            final android.net.Uri uri=data.getData();
            network.execute(()->{
                try(java.io.OutputStream out=getContentResolver().openOutputStream(uri,"wt")){
                    if(out==null)throw new IOException(I18n.tr("无法写入配置文件","Unable to write configuration file"));
                    out.write(content.getBytes(StandardCharsets.UTF_8));
                    out.flush();
                    reply(request,new JSONObject().put("saved",true),null);
                }catch(Exception e){reply(request,null,e.getMessage()!=null?e.getMessage():I18n.tr("导出失败","Export failed"));}
            });
            return;
        }
        if(code==CONFIG_IMPORT_REQUEST&&configImportRequest!=null){
            String request=configImportRequest;configImportRequest=null;
            if(result!=RESULT_OK||data==null||data.getData()==null){reply(request,new JSONObject(),null);return;}
            final android.net.Uri uri=data.getData();
            network.execute(()->{
                try(InputStream in=getContentResolver().openInputStream(uri)){
                    if(in==null)throw new IOException(I18n.tr("无法读取配置文件","Unable to read configuration file"));
                    byte[] bytes=CustomSourceManager.readBytes(in,1024*1024+1);
                    if(bytes.length>1024*1024)throw new IOException(I18n.tr("配置文件过大","Configuration file is too large"));
                    reply(request,new JSONObject().put("content",new String(bytes,StandardCharsets.UTF_8)),null);
                }catch(Exception e){reply(request,null,e.getMessage()!=null?e.getMessage():I18n.tr("导入失败","Import failed"));}
            });
            return;
        }
        if(code!=PLAYLIST_COVER_REQUEST||coverPickerRequest==null)return;
        String request=coverPickerRequest;long session=coverPickerSession;coverPickerRequest=null;
        if(result!=RESULT_OK||data==null||data.getData()==null){reply(request,null,null);return;}
        network.execute(()->{
            try{
                if(session!=api.sessionEpoch())throw new IOException("登录状态已改变，请重试");
                Bitmap bitmap=ImageDecoder.decodeBitmap(ImageDecoder.createSource(getContentResolver(),data.getData()),(decoder,info,source)->{
                    int width=info.getSize().getWidth(),height=info.getSize().getHeight();
                    double scale=Math.min(1,1280.0/Math.max(width,height));
                    decoder.setTargetSize(Math.max(1,(int)(width*scale)),Math.max(1,(int)(height*scale)));
                    decoder.setAllocator(ImageDecoder.ALLOCATOR_SOFTWARE);
                });
                int side=Math.min(bitmap.getWidth(),bitmap.getHeight());
                Bitmap square=Bitmap.createBitmap(bitmap,(bitmap.getWidth()-side)/2,(bitmap.getHeight()-side)/2,side,side);
                if(side>640)square=Bitmap.createScaledBitmap(square,640,640,true);
                ByteArrayOutputStream out=new ByteArrayOutputStream();
                if(!square.compress(Bitmap.CompressFormat.JPEG,86,out)||out.size()>MusicApi.MAX_COVER_BYTES)throw new IOException("图片过大");
                if(session!=api.sessionEpoch())throw new IOException("登录状态已改变，请重试");
                reply(request,android.util.Base64.encodeToString(out.toByteArray(),android.util.Base64.NO_WRAP),null);
            }catch(Exception e){reply(request,null,session!=api.sessionEpoch()?"登录状态已改变，请重试":"读取图片失败，请换一张照片");}
        });
    }

    /// 播放来源跟着账号走：scope = "平台:账号id"（网易云用数字 uid）。
    private JSONObject playbackSourceSettings() throws Exception {
        JSONObject settings = playbackSources.settings();
        if (playbackSources.mode() == PlaybackSources.Mode.ACCOUNTS) {
            JSONArray platforms = new JSONArray();
            String active = extraAuth.isLoggedIn() ? extraAuth.activePlatform() : qqAuth.isLoggedIn() ? "qq" : "netease";
            for (var account : PlaybackSources.rankedAccounts(active, api, qqAuth, extraAuth))
                if (Boolean.TRUE.equals(account.member())) platforms.put(account.platform());
            settings.put("memberPlatforms", platforms);
        }
        return settings;
    }

    private String currentPlaybackScope(){
        String id = extraAuth.activeScope();
        if (!id.isEmpty()) return extraAuth.activePlatform() + ":" + id;
        long uid = api.activeAccountId();
        return "netease:" + (uid > 0 ? uid : 0);
    }

    void carReset() { resetPlaybackAfterAccountChange(); }
    private void resetPlaybackAfterAccountChange() {
        downloadAccountRevision.incrementAndGet();
        playbackSources.setScope(currentPlaybackScope());
        PlaybackService.Engine playback = PlaybackService.current;
        if (playback != null) playback.clearForAccountChange();
        else if (PlaybackService.instance != null) PlaybackService.instance.clearAccount();
        else for(int slot=0;slot<2;slot++) getSharedPreferences(PlaybackService.stateName(slot), MODE_PRIVATE)
            .edit().remove("queue").remove("index").remove("position").remove("playing").apply();
    }

    private static final String QUEUE_DIR = "playback_queue";
    private static final java.util.concurrent.atomic.AtomicLong queueFileSequence = new java.util.concurrent.atomic.AtomicLong();

    /**
     * 大歌单的 queue JSON 可能超过 Binder 事务上限，直接塞进启动服务的 Intent 会抛
     * TransactionTooLargeException，被上层误报成「播放服务启动失败」。
     * 队列先落到应用私有目录，Intent 里只传文件名；服务读完后立即删除。
     */
    private String writeQueueFile(JSONArray queue) throws Exception {
        File dir = new File(getFilesDir(), QUEUE_DIR);
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("队列目录不可用");
        File target = new File(dir, "queue-" + System.currentTimeMillis() + "-" + queueFileSequence.incrementAndGet() + ".json");
        File temp = new File(dir, target.getName() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(temp)) {
            out.write(queue.toString().getBytes(java.nio.charset.StandardCharsets.UTF_8));
            out.getFD().sync();
        }
        if (!temp.renameTo(target)) {
            temp.delete();
            throw new IOException("队列写入失败");
        }
        // 极端情况下服务没被拉起，未消费的旧队列会残留；只保留最近 8 份。
        File[] stale = dir.listFiles((d, name) -> name.startsWith("queue-") && name.endsWith(".json"));
        if (stale != null && stale.length > 8) {
            Arrays.sort(stale, Comparator.comparingLong((File f) -> f.lastModified()));
            for (int i = 0; i < stale.length - 8; i++) if (!stale[i].equals(target)) stale[i].delete();
        }
        return target.getName();
    }

    void control(JSONObject a){
        String action=a.optString("action");
        if(!Compat.setOf("both","styleRadio","resumeStyle","radio","radioTrash","radioInsert","radioJump","queue","replaceQueue","toggle","pause","next","previous","seek","mode","sleep","remove","reload","resumeCached").contains(action))return;
        if (PlaybackService.current == null && a.has("deck") && ("mode".equals(action) || "seek".equals(action))) {
            int slot = a.optInt("deck") == 1 ? 1 : 0;
            SharedPreferences.Editor edit = getSharedPreferences(PlaybackService.stateName(slot),MODE_PRIVATE).edit();
            if ("mode".equals(action)) edit.putString("mode",a.optString("mode","list"))
                .putInt("repeatPassesLeft","single".equals(a.optString("mode"))?Math.max(0,a.optInt("value")):0);
            else edit.putInt("position",Math.max(0,a.optInt("value")));
            edit.apply();
            PlaybackService host = PlaybackService.instance;
            PlaybackService.Engine target = host == null ? null : host.deck(slot);
            if (target != null) {
                if ("mode".equals(action)) target.setQueueMode(a.optString("mode","list"),a.optLong("value"));
                else target.seek(a.optLong("value"));
            }
            return;
        }
        Intent intent=new Intent(this,PlaybackService.class).putExtra("action",action).putExtra("value",a.optLong("value",0)).putExtra("mode",a.optString("mode","list"));
        if(a.has("deck"))intent.putExtra("deck",a.optInt("deck"));
        if(action.equals("queue")||action.equals("replaceQueue")||action.equals("radioInsert")||action.equals("styleRadio")){
            JSONArray q=a.optJSONArray("queue");
            if(q==null||q.length()==0)return;
            try{intent.putExtra("queueFile",writeQueueFile(q));}
            catch(Exception e){evaluate("window.dispatchEvent(new CustomEvent('native-error',{detail:'播放队列准备失败'}));");return;}
            intent.putExtra("index",a.optInt("index",0));
        }
        // 手动换档位：这一次跳过本地文件，按新档位重新取网络地址。
        if(action.equals("reload")){
            intent.putExtra("force",a.optBoolean("force",true));
            if(a.has("quality"))intent.putExtra("quality",MusicApi.normalizeQuality(a.optString("quality")));
        }
        if(action.equals("resumeStyle"))intent.putExtra("advance",a.optBoolean("advance"));
        if(action.equals("radio")){
            String platform=a.optString("platform");
            if(!Compat.setOf("netease","qq","kugou","qishui","bodian","spotify","applemusic").contains(platform))return;
            intent.putExtra("radioPlatform",platform).putExtra("sceneMode",a.optString("sceneMode","default"))
                  .putExtra("sceneId",a.optInt("sceneId",-1));
        }
        if(PlaybackService.current==null&&!action.equals("queue")&&!action.equals("radio")&&!action.equals("styleRadio")&&!action.equals("resumeStyle")
            && !("both".equals(action)||(("toggle".equals(action)||"previous".equals(action)||"next".equals(action))&&getSharedPreferences("dualPlayback",MODE_PRIVATE).getBoolean("enabled",false))))return;
        if(Build.VERSION.SDK_INT>=33&&checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)!=android.content.pm.PackageManager.PERMISSION_GRANTED)requestPermissions(new String[]{android.Manifest.permission.POST_NOTIFICATIONS},11);
        try{startForegroundService(intent);}catch(Exception e){evaluate("window.dispatchEvent(new CustomEvent('native-error',{detail:'播放服务启动失败'}));");}
    }
    File lyricsDir(){File dir=new File(getFilesDir(),"lyrics");if(!dir.isDirectory())dir.mkdirs();return dir;}
    File audioDir(){return OfflineDownload.directory(this,currentDownloadOwner());}
    boolean isDownloaded(String id){
        String owner=currentDownloadOwner();
        return id!=null && OfflineDownload.read(this,OfflineDownload.directory(this,owner),id,owner)!=null;
    }
    File lyricFile(String id){return new File(isDownloaded(id)?audioDir():lyricsDir(),id+".txt");}
    synchronized void saveLyric(String id,String text)throws Exception{
        if(id==null||text==null||text.isEmpty())return;
        File f=lyricFile(id);
        try(FileOutputStream out=new FileOutputStream(f)){out.write(text.getBytes(java.nio.charset.StandardCharsets.UTF_8));}
        if(isDownloaded(id)){File stray=new File(lyricsDir(),id+".txt");if(stray.isFile()&&!stray.equals(f))stray.delete();}
    }
    synchronized String readLyric(String id)throws Exception{
        if(id==null)return null;
        File f=isDownloaded(id)?new File(audioDir(),id+".txt"):new File(lyricsDir(),id+".txt");
        if(!f.isFile())f=new File(lyricsDir(),id+".txt");
        if(!f.isFile())return null;
        try(InputStream in=new FileInputStream(f)){return new String(Compat.readAllBytes(in),java.nio.charset.StandardCharsets.UTF_8);}
    }
    // Read only; do not traverse links or count the separate download and lyric trees twice.
    private JSONObject appDataStats() throws Exception {
        JSONObject buckets = new JSONObject().put("应用本体", new File(getApplicationInfo().sourceDir).length());
        java.util.ArrayDeque<File> pending = new java.util.ArrayDeque<>();
        File root = getDataDir();
        pending.push(root);
        while (!pending.isEmpty()) {
            File f = pending.pop();
            String path = f.equals(root) ? "" : f.getPath().substring(root.getPath().length()+1);
            if (path.equals("files/audio") || path.equals("files/lyrics") || java.nio.file.Files.isSymbolicLink(f.toPath())) continue;
            if (f.isDirectory()) {
                File[] children = f.listFiles();
                if (children != null) for (File child : children) pending.push(child);
            } else if (f.isFile()) {
                String label = path.startsWith("cache/custom-audio-shared-v1/")
                    || path.equals("files/custom_cache_index.json") || path.equals("files/custom_cache_index.json.tmp")
                    ? "自定义音源音频与索引" :
                    path.startsWith("cache/exo_audio/") || path.startsWith("cache/qishui_audio/") ? "在线播放缓存" :
                    path.startsWith("cache/") || path.startsWith("code_cache/") ? "其他缓存" :
                    path.startsWith("app_webview/") ? "网页数据" : "账号、设置与其他资料";
                buckets.put(label, buckets.optLong(label) + f.length());
            }
        }
        return buckets;
    }

    private File commentCacheFile(String key) throws Exception {
        java.security.MessageDigest md = java.security.MessageDigest.getInstance("SHA-256");
        byte[] digest = md.digest((key == null ? "" : key).getBytes(java.nio.charset.StandardCharsets.UTF_8));
        StringBuilder sb = new StringBuilder("comment_");
        for (byte b : digest) sb.append(String.format("%02x", b));
        sb.append(".json");
        return new File(lyricsDir(), sb.toString());
    }

    synchronized Object readCommentCache(String key) {
        if (key == null || key.isEmpty()) return JSONObject.NULL;
        try {
            File f = commentCacheFile(key);
            if (!f.isFile()) return JSONObject.NULL;
            byte[] data = java.nio.file.Files.readAllBytes(f.toPath());
            return new JSONObject(new String(data, java.nio.charset.StandardCharsets.UTF_8));
        } catch (Exception ignored) {
            return JSONObject.NULL;
        }
    }

    synchronized void writeCommentCache(String key, String data) {
        if (key == null || key.isEmpty() || data == null || data.isEmpty()) return;
        try {
            File f = commentCacheFile(key);
            java.nio.file.Files.write(f.toPath(), data.getBytes(java.nio.charset.StandardCharsets.UTF_8));
        } catch (Exception ignored) {}
    }

    synchronized JSONObject lyricStats()throws Exception{
        File[] files=lyricsDir().listFiles();long bytes=0;int count=0;
        if(files!=null)for(File f:files){
            if(!f.isFile())continue;
            String name=f.getName();
            if(name.endsWith(".txt")){
                String id=name.substring(0,name.length()-4);
                if(isDownloaded(id))continue;
                bytes+=f.length();count++;
            }else if(name.startsWith("comment_")&&name.endsWith(".json")){
                bytes+=f.length();count++;
            }
        }
        return new JSONObject().put("count",count).put("bytes",bytes);
    }
    // Serialize with download() so its local source is never removed mid-copy.
    private synchronized void clearSongCache() throws Exception {
        PlaybackService.Engine.clearSongCache(this);
        PlaybackService.Engine service = PlaybackService.current;
        String url = service == null ? null : service.lastPlayedUrl;
        customSources.clearCachedAudio(url == null ? null : android.net.Uri.parse(url).getPath());
    }

    synchronized void clearLyrics(){
        File[] files=lyricsDir().listFiles();
        if(files!=null)for(File f:files){
            String name=f.getName();
            if(name.endsWith(".txt")){
                String id=name.substring(0,name.length()-4);
                if(isDownloaded(id))continue;
                f.delete();
            }else if(name.startsWith("comment_")&&name.endsWith(".json")){
                f.delete();
            }
        }
    }
    private final java.util.concurrent.atomic.AtomicLong downloadAccountRevision = new java.util.concurrent.atomic.AtomicLong();
    private String currentDownloadOwner(){
        return OfflineDownload.owner(api,qqAuth,extraAuth);
    }
    private String currentDownloadFolder(String owner){
        return OfflineDownload.folderName(this,owner,api,qqAuth,extraAuth);
    }
    private static boolean isExtraPlatform(String p) {
        return "kugou".equals(p) || "qishui".equals(p) || "bodian".equals(p) || "spotify".equals(p) || "applemusic".equals(p);
    }

    private android.app.Dialog showWebLoginDialog(
            String title,
            android.webkit.WebView wv,
            Runnable onFinish,
            Runnable onCancel) {
        final float dp = getResources().getDisplayMetrics().density;
        final boolean dark = (getResources().getConfiguration().uiMode
                & android.content.res.Configuration.UI_MODE_NIGHT_MASK)
                == android.content.res.Configuration.UI_MODE_NIGHT_YES;
        final int bg = dark ? 0xFF1C1C1E : 0xFFFFFFFF;
        final int fg = dark ? 0xFFF2F2F7 : 0xFF111111;
        final int sub = dark ? 0xFFAEAEB2 : 0xFF666666;
        final int div = dark ? 0xFF2C2C2E : 0xFFE5E5EA;
        final int accent = 0xFFFA2D48;

        android.app.Dialog dlg = new android.app.Dialog(
                MainActivity.this,
                dark ? android.R.style.Theme_DeviceDefault_NoActionBar
                     : android.R.style.Theme_DeviceDefault_Light_NoActionBar);

        android.widget.LinearLayout root = new android.widget.LinearLayout(MainActivity.this);
        root.setOrientation(android.widget.LinearLayout.VERTICAL);
        root.setBackgroundColor(bg);
        root.setFitsSystemWindows(true);
        root.setLayoutParams(new android.view.ViewGroup.LayoutParams(
                android.view.ViewGroup.LayoutParams.MATCH_PARENT,
                android.view.ViewGroup.LayoutParams.MATCH_PARENT));

        android.widget.LinearLayout bar = new android.widget.LinearLayout(MainActivity.this);
        bar.setOrientation(android.widget.LinearLayout.HORIZONTAL);
        bar.setGravity(android.view.Gravity.CENTER_VERTICAL);
        bar.setPadding((int) (12 * dp), 0, (int) (12 * dp), 0);
        bar.setLayoutParams(new android.widget.LinearLayout.LayoutParams(
                android.view.ViewGroup.LayoutParams.MATCH_PARENT,
                (int) (52 * dp)));

        android.widget.TextView cancelBtn = new android.widget.TextView(MainActivity.this);
        cancelBtn.setText(I18n.t("取消", "Cancel"));
        cancelBtn.setTextColor(sub);
        cancelBtn.setTextSize(15f);
        cancelBtn.setPadding((int) (8 * dp), (int) (8 * dp), (int) (8 * dp), (int) (8 * dp));
        cancelBtn.setOnClickListener(v -> {
            if (dlg.isShowing()) dlg.dismiss();
            onCancel.run();
        });

        android.widget.TextView titleView = new android.widget.TextView(MainActivity.this);
        titleView.setText(title);
        titleView.setTextColor(fg);
        titleView.setTextSize(16f);
        titleView.setTypeface(null, android.graphics.Typeface.BOLD);
        titleView.setGravity(android.view.Gravity.CENTER);
        titleView.setSingleLine(true);
        titleView.setEllipsize(android.text.TextUtils.TruncateAt.END);
        titleView.setLayoutParams(new android.widget.LinearLayout.LayoutParams(
                0, android.view.ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        android.widget.TextView doneBtn = new android.widget.TextView(MainActivity.this);
        doneBtn.setText(I18n.t("完成登录", "Finish Sign-In"));
        doneBtn.setTextColor(accent);
        doneBtn.setTextSize(15f);
        doneBtn.setTypeface(null, android.graphics.Typeface.BOLD);
        doneBtn.setPadding((int) (8 * dp), (int) (8 * dp), (int) (8 * dp), (int) (8 * dp));
        doneBtn.setOnClickListener(v -> {
            onFinish.run();
            if (dlg.isShowing()) dlg.dismiss();
        });

        bar.addView(cancelBtn);
        bar.addView(titleView);
        bar.addView(doneBtn);

        android.view.View divider = new android.view.View(MainActivity.this);
        divider.setBackgroundColor(div);
        divider.setLayoutParams(new android.widget.LinearLayout.LayoutParams(
                android.view.ViewGroup.LayoutParams.MATCH_PARENT, Math.max(1, (int) dp)));

        wv.setLayoutParams(new android.widget.LinearLayout.LayoutParams(
                android.view.ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        wv.setFocusable(true);
        wv.setFocusableInTouchMode(true);
        wv.setWebChromeClient(new android.webkit.WebChromeClient());

        root.addView(bar);
        root.addView(divider);
        root.addView(wv);

        dlg.setContentView(root);
        dlg.setOnCancelListener(d -> onCancel.run());
        dlg.setOnDismissListener(d -> {
            try {
                wv.stopLoading();
                wv.destroy();
            } catch (Throwable ignored) {}
        });
        dlg.show();
        android.view.Window win = dlg.getWindow();
        if (win != null) {
            win.setLayout(
                    android.view.ViewGroup.LayoutParams.MATCH_PARENT,
                    android.view.ViewGroup.LayoutParams.MATCH_PARENT);
            win.clearFlags(android.view.WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM
                    | android.view.WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE);
            win.setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        }
        return dlg;
    }

    private JSONObject runSpotifyWebLogin() throws Exception {
        final java.util.concurrent.CountDownLatch latch = new java.util.concurrent.CountDownLatch(1);
        final String[] capturedSpDc = new String[]{null};
        final boolean[] cancelled = new boolean[]{false};
        final android.app.Dialog[] dialogRef = new android.app.Dialog[]{null};

        ui.post(() -> {
            android.webkit.CookieManager cm = android.webkit.CookieManager.getInstance();
            cm.setAcceptCookie(true);
            android.webkit.WebView wv = new android.webkit.WebView(MainActivity.this);
            android.webkit.WebSettings ws = wv.getSettings();
            ws.setJavaScriptEnabled(true);
            ws.setDomStorageEnabled(true);
            ws.setUseWideViewPort(true);
            ws.setLoadWithOverviewMode(true);
            ws.setJavaScriptCanOpenWindowsAutomatically(true);
            ws.setSupportMultipleWindows(false);
            cm.setAcceptThirdPartyCookies(wv, true);

            Runnable readSpDc = () -> {
                try { cm.flush(); } catch (Throwable ignored) {}
                String c1 = cm.getCookie("https://open.spotify.com");
                String c2 = cm.getCookie("https://accounts.spotify.com");
                String all = (c1 == null ? "" : c1) + "; " + (c2 == null ? "" : c2);
                for (String part : all.split(";")) {
                    String kv = part.trim();
                    if (kv.startsWith("sp_dc=")) {
                        String val = kv.substring(6).trim();
                        if (!val.isEmpty()) { capturedSpDc[0] = val; break; }
                    }
                }
            };

            wv.setWebViewClient(new android.webkit.WebViewClient() {
                @Override
                public void onPageFinished(android.webkit.WebView view, String url) {
                    readSpDc.run();
                    if (capturedSpDc[0] != null && url != null && url.startsWith("https://open.spotify.com")) {
                        if (dialogRef[0] != null && dialogRef[0].isShowing()) dialogRef[0].dismiss();
                        latch.countDown();
                    }
                }
            });

            wv.loadUrl(SpotifyMusicApi.WEB_LOGIN_URL);
            dialogRef[0] = showWebLoginDialog(
                I18n.t("登录 Spotify", "Sign in to Spotify"),
                wv,
                () -> { readSpDc.run(); latch.countDown(); },
                () -> { cancelled[0] = true; latch.countDown(); });
        });

        latch.await();
        if (cancelled[0] && capturedSpDc[0] == null) {
            throw new IOException(I18n.t("已取消登录", "Sign-in cancelled"));
        }
        return extraAuth.completeSpotifyLogin(null, null, capturedSpDc[0], api.savedAccountCount() + qqAuth.savedCount());
    }

    private JSONObject runAppleMusicWebLogin() throws Exception {
        final java.util.concurrent.CountDownLatch latch = new java.util.concurrent.CountDownLatch(1);
        final String[] capturedToken = new String[]{null};
        final String[] capturedCookie = new String[]{""};
        final boolean[] cancelled = new boolean[]{false};
        final android.app.Dialog[] dialogRef = new android.app.Dialog[]{null};

        ui.post(() -> {
            android.webkit.CookieManager cm = android.webkit.CookieManager.getInstance();
            cm.setAcceptCookie(true);
            android.webkit.WebView wv = new android.webkit.WebView(MainActivity.this);
            android.webkit.WebSettings ws = wv.getSettings();
            ws.setJavaScriptEnabled(true);
            ws.setDomStorageEnabled(true);
            ws.setUseWideViewPort(true);
            ws.setLoadWithOverviewMode(true);
            ws.setJavaScriptCanOpenWindowsAutomatically(true);
            ws.setSupportMultipleWindows(false);
            cm.setAcceptThirdPartyCookies(wv, true);

            Runnable readToken = () -> {
                try { cm.flush(); } catch (Throwable ignored) {}
                String c1 = cm.getCookie("https://music.apple.com");
                String c2 = cm.getCookie("https://amp-api.music.apple.com");
                String all = (c1 == null ? "" : c1) + "; " + (c2 == null ? "" : c2);
                String tok = AppleMusicApi.extractMediaUserToken(all);
                if (!tok.isEmpty()) {
                    capturedToken[0] = tok;
                    capturedCookie[0] = all;
                }
            };

            wv.setWebViewClient(new android.webkit.WebViewClient() {
                @Override
                public void onPageFinished(android.webkit.WebView view, String url) {
                    readToken.run();
                    if (capturedToken[0] != null) {
                        if (dialogRef[0] != null && dialogRef[0].isShowing()) dialogRef[0].dismiss();
                        latch.countDown();
                    }
                }
            });

            wv.loadUrl(AppleMusicApi.WEB_LOGIN_URL);
            dialogRef[0] = showWebLoginDialog(
                I18n.t("登录 Apple Music", "Sign in to Apple Music"),
                wv,
                () -> { readToken.run(); latch.countDown(); },
                () -> { cancelled[0] = true; latch.countDown(); });
        });

        latch.await();
        if (cancelled[0] && capturedToken[0] == null) {
            throw new IOException(I18n.t("已取消登录", "Sign-in cancelled"));
        }
        return extraAuth.completeAppleMusicLogin(capturedToken[0], capturedCookie[0], api.savedAccountCount() + qqAuth.savedCount());
    }

    synchronized JSONArray downloads() throws Exception{
        String owner=currentDownloadOwner();
        OfflineDownload.migrateLegacy(this,owner,currentDownloadFolder(owner));
        JSONArray list=new JSONArray();
        File dir=OfflineDownload.directory(this,owner);
        File[] files=dir.listFiles((d,name)->name.endsWith(".json"));
        if(files!=null)for(File f:files){
            String key=f.getName().substring(0,f.getName().length()-5);
            OfflineDownload.Entry entry=OfflineDownload.read(this,dir,key,owner);
            if(entry==null)continue;
            JSONObject item=entry.metadata();
            item.put("bytes",entry.bytes());
            item.put("quality",OfflineDownload.quality(this,entry));
            if(item.optLong("downloadedAt",0L)<=0L)item.put("downloadedAt",entry.lastModified());
            list.put(item);
        }
        return owner.equals(currentDownloadOwner()) ? list : new JSONArray();
    }

    synchronized JSONObject download(JSONObject track,long session,String owner,String quality,PlaybackSources.Mode mode,long revision)throws Exception{
        requireDownloadOwner(owner,session,revision);
        OfflineDownload.migrateLegacy(this,owner,currentDownloadFolder(owner));
        IOException last = null;
        for (String tier : MusicApi.qualityFallbacks(quality)) {
            requireDownloadOwner(owner,session,revision);
            try { return downloadAt(track,session,owner,tier,mode,revision,true); }
            catch (TransferRejected error) {
                last = error;
                if (error.reusedQQ && "lossless".equals(tier)) {
                    requireDownloadOwner(owner,session,revision);
                    try { return downloadAt(track,session,owner,tier,mode,revision,false); }
                    catch (TransferRejected retry) { last = retry; }
                }
            }
        }
        throw last != null ? last : new IOException("当前歌曲暂无完整音源");
    }

    private static boolean containsJapaneseOrKorean(String s) {
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if ((c >= 0x3040 && c <= 0x30FF) || (c >= 0xAC00 && c <= 0xD7AF) || (c >= 0x1100 && c <= 0x11FF)) {
                return true;
            }
        }
        return false;
    }

    private static final class TransferRejected extends IOException {
        boolean reusedQQ;
        TransferRejected(String message) { super(message); }
        TransferRejected(IOException error) { super(error.getMessage(),error); }
    }

    /** 缓存转存本地下载成功后，自动清理原音频缓存（ExoPlayer 在线缓存、自定义音源缓存、汽水等 Caches 临时文件），避免占用双重空间。 */
    private void evictAudioCachesAfterDownload(JSONObject track, File importedCacheFile) {
        try {
            long id = track.optLong("id", 0L);
            String origin = PlaybackSources.originalPlatform(track);
            if (id > 0) {
                PlaybackService.Engine.evictTrackCache(this, ("netease".equals(origin) ? "ne" : origin) + "_" + id);
                if (customSources != null) customSources.evictTrackCache(id);
            }
            if (importedCacheFile != null && importedCacheFile.isFile()) {
                String cacheRoot = getCacheDir().getCanonicalPath() + File.separator;
                File canonical = importedCacheFile.getCanonicalFile();
                if (canonical.getPath().startsWith(cacheRoot)) {
                    canonical.delete();
                }
            }
        } catch (Exception ignored) {}
    }

    private JSONObject downloadViaCustomSource(JSONObject track, long submittedSession, String owner, String quality, long revision) throws Exception {
        if (track.has("pc") || !track.optString("kugouCloudAudioId", "").isEmpty()) {
            throw new IOException("云盘歌曲暂不支持自定义音源下载");
        }
        File cachedFile;
        try (var lease = customSources.acquireAudio(track, quality, owner, null, api, qqAuth, extraAuth)) {
            var audio = lease.audio();
            cachedFile = audio.file();
            File dir = OfflineDownload.directory(this, owner);
            if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("下载目录创建失败");
            File tmp = File.createTempFile("download-", ".part", dir);
            try {
                java.nio.file.Files.copy(audio.file().toPath(), tmp.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                if (tmp.length() != audio.file().length()) throw new IOException("音频复制不完整");
                try (var output = new FileOutputStream(tmp, true)) { output.getFD().sync(); }
                requireDownloadOwner(owner, submittedSession, revision);
                String origin = PlaybackSources.originalPlatform(track);
                long id = track.getLong("id");
                String key = "netease".equals(origin) ? String.valueOf(id) : origin + "_" + id;
                track.put("quality", audio.quality()).put("verifiedAudio", true).put("downloadedAt", System.currentTimeMillis());
                OfflineDownload.publish(this, dir, key, tmp, track, owner, currentDownloadFolder(owner));
            } finally { tmp.delete(); }
        }
        evictAudioCachesAfterDownload(track, cachedFile);
        return track;
    }

    private JSONObject downloadAt(JSONObject track,long submittedSession,String owner,String quality,PlaybackSources.Mode sourceMode,long revision,boolean allowReuse)throws Exception{
        long id=track.getLong("id");if(id<=0)throw new IOException("歌曲无效");
        String platform=track.optString("platform","");
        boolean isQQ="qq".equals(platform)||!track.optString("mid").isEmpty();
        boolean isExtra=isExtraPlatform(platform);
        String url=null;
        java.util.Map<String,String> extraHeaders=null;
        boolean usingCustom = sourceMode == PlaybackSources.Mode.CUSTOM;
        boolean usingMember = sourceMode == PlaybackSources.Mode.ACCOUNTS;
        PlaybackService.Engine.ActivePlaybackStream playing = PlaybackService.current != null ? PlaybackService.current.activeStream : null;
        boolean reusedPlaying = allowReuse && playing != null && playing.trackId == id && !playing.preview
                && playing.url != null && !playing.url.isEmpty()
                && OfflineDownload.sameLevel(playing.quality, quality)
                && !track.has("pc") && track.optString("kugouCloudAudioId","").isEmpty();
        boolean reusedPlayingCustom = reusedPlaying && playing.isCustomSource;
        String servedTier = reusedPlaying ? playing.quality : null;
        if (reusedPlaying) {
            url = playing.url;
            if (playing.referer != null && !playing.referer.isEmpty()) {
                extraHeaders = new LinkedHashMap<>();
                extraHeaders.put("Referer", playing.referer);
            }
            if (playing.cookie != null && !playing.cookie.isEmpty()) {
                if (extraHeaders == null) extraHeaders = new LinkedHashMap<>();
                extraHeaders.put("Cookie", playing.cookie);
            }
        } else if (usingCustom) {
            return downloadViaCustomSource(track, submittedSession, owner, quality, revision);
        } else if(usingMember) {
            if(!track.optString("kugouCloudAudioId","").isEmpty())throw new IOException("酷狗云盘歌曲暂不支持其他平台下载");
            String active = extraAuth.isLoggedIn() ? extraAuth.activePlatform() : qqAuth.isLoggedIn() ? "qq" : "netease";
            var stream = PlaybackSources.resolveAccountAudio(track, sourceMode, active,
                    platform.isEmpty() ? isQQ ? "qq" : "netease" : platform, quality, submittedSession, api, qqAuth, extraAuth);
            if(stream==null)throw new TransferRejected("其他会员平台未返回完整音源");
            url=stream.url();
            servedTier=stream.quality();
            extraHeaders=stream.headers();
        } else {
            try {
                if(isExtra){
                    if("kugou".equals(platform)&&!track.optString("kugouCloudAudioId","").isEmpty()){
                        throw new IOException("酷狗云盘歌曲暂不支持离线下载");
                    }
                    ExtraPlatformAuth.ResolvedAudio ra=extraAuth.resolveAudioDescending(track,quality,true);
                    url=ra.url;
                    servedTier=ra.quality;
                    extraHeaders=ra.headers;
                }else if(isQQ){
                    QQMusicAuth.ResolvedAudio ra=qqAuth.resolveDownload(track,quality);
                    url=ra.url;
                    servedTier=ra.level;
                }else{
                    url=api.offlineDownloadURL(id,quality,submittedSession);
                    servedTier=api.lastResolvedLevel();
                }
            } catch (Exception officialFailure) {
                if (sourceMode.allowsCustom() && !track.has("pc") && track.optString("kugouCloudAudioId", "").isEmpty()) {
                    try {
                        return downloadViaCustomSource(track, submittedSession, owner, quality, revision);
                    } catch (Exception ignored) {}
                }
                throw officialFailure;
            }
        }
        requireDownloadOwner(owner,submittedSession,revision);
        String fileKey=isExtra?(platform+"_"+id):(isQQ?("qq_"+id):String.valueOf(id));
        File dir=OfflineDownload.directory(this,owner);
        if(!dir.isDirectory()&&!dir.mkdirs())throw new IOException("下载目录创建失败");
        File tmp=File.createTempFile("download-", ".part",dir);
        HttpURLConnection con=null;
        File importedCacheFile=null;
        try {
            long expected;
            InputStream input;
            if (url.startsWith("content:") && reusedPlaying) {
                android.net.Uri contentUri = android.net.Uri.parse(url);
                expected = -1;
                input = getContentResolver().openInputStream(contentUri);
                if (input == null) throw new IOException("无效的本地音频");
            } else if (url.startsWith("file:")) {
                File local;
                if (reusedPlaying) {
                    String path = android.net.Uri.parse(url).getPath();
                    if (path == null) throw new IOException("无效的本地音频");
                    File candidate = new File(path).getCanonicalFile();
                    String cacheRoot = getCacheDir().getCanonicalPath() + File.separator;
                    String filesRoot = getFilesDir().getCanonicalPath() + File.separator;
                    if (!candidate.isFile() || (!candidate.getPath().startsWith(cacheRoot) && !candidate.getPath().startsWith(filesRoot))) {
                        throw new IOException("无效的本地音频");
                    }
                    local = candidate;
                } else {
                    local = OfflineDownload.qishuiLocalFile(this, url);
                }
                importedCacheFile = local;
                expected=local.length();
                input=new FileInputStream(local);
            } else {
                con=(HttpURLConnection)new URL(url).openConnection();
                con.setInstanceFollowRedirects(true);con.setConnectTimeout(15000);con.setReadTimeout(30000);
                con.setRequestProperty("Accept-Encoding","identity");
                if(reusedPlayingCustom)con.setRequestProperty("User-Agent","Mozilla/5.0");
                if(isQQ&&!usingMember&&!reusedPlaying)con.setRequestProperty("Referer","https://y.qq.com/");
                if(extraHeaders!=null)for(var h:extraHeaders.entrySet())con.setRequestProperty(h.getKey(),h.getValue());
                int code=con.getResponseCode();
                expected=con.getContentLengthLong();
                if(code!=200 && (code!=206 || !OfflineDownload.completeRange(con.getHeaderField("Content-Range"),expected)))
                    throw new TransferRejected("服务端未返回完整音频");
                input=con.getInputStream();
            }
            long total=0;
            try(InputStream in=input;FileOutputStream out=new FileOutputStream(tmp)){
                byte[] buffer=new byte[32768];int n;
                while((n=in.read(buffer))!=-1){
                    total+=n;if(total>600L*1024*1024)throw new IOException("音频文件过大");
                    out.write(buffer,0,n);
                }
                out.getFD().sync();
            }
            if(expected>0 && total!=expected)throw new TransferRejected("音频下载不完整");
            final String actualQuality;
            try { actualQuality=OfflineDownload.verify(tmp,track.optLong("duration",track.optLong("dt",0))); }
            catch (IOException invalid) { throw new TransferRejected(invalid); }
            if (reusedPlaying && isQQ && !usingCustom && !usingMember && !reusedPlayingCustom
                    && "lossless".equals(quality) && MusicApi.qualityTierRank(actualQuality) < MusicApi.qualityTierRank(quality))
                throw new TransferRejected("播放缓存低于 SQ，重新获取下载地址");
            requireDownloadOwner(owner,submittedSession,revision);
            // 官方档位来自实际响应。仅凭 FLAC 采样率无法区分 SQ、Hi-Res 与母带。
            String shownQuality = actualQuality;
            if (servedTier != null && !servedTier.isEmpty() && (reusedPlayingCustom ||
                    (MusicApi.qualityTierRank(servedTier) >= MusicApi.qualityTierRank("lossless")
                    && MusicApi.qualityTierRank(actualQuality) >= MusicApi.qualityTierRank("lossless")))) {
                shownQuality = servedTier;
            }
            track.put("quality",shownQuality).put("verifiedAudio",true).put("downloadedAt",System.currentTimeMillis());
            OfflineDownload.publish(this,dir,fileKey,tmp,track,owner,currentDownloadFolder(owner));
            evictAudioCachesAfterDownload(track, importedCacheFile);
            return track;
        } catch (TransferRejected error) {
            error.reusedQQ = reusedPlaying && isQQ && !usingCustom && !usingMember && !reusedPlayingCustom;
            throw error;
        } finally {
            if(con!=null)con.disconnect();
            tmp.delete();
        }
    }

    private void requireDownloadOwner(String owner,long session,long revision) throws IOException {
        if(revision!=downloadAccountRevision.get() || session!=api.sessionEpoch() || !owner.equals(currentDownloadOwner()))throw new IOException("账号已切换");
    }

    private void embedQQWebView(String requestId, JSONObject bounds){
        if(destroyed||rootContainer==null||web==null){reply(requestId,null,"页面已关闭");return;}
        double rx=bounds.optDouble("rx",0),ry=bounds.optDouble("ry",0),rw=bounds.optDouble("rw",1),rh=bounds.optDouble("rh",0.6);
        int baseW=web.getWidth()>0?web.getWidth():getResources().getDisplayMetrics().widthPixels;
        int baseH=web.getHeight()>0?web.getHeight():getResources().getDisplayMetrics().heightPixels;
        int left=Math.max(0,(int)Math.round(rx*baseW));
        int top=Math.max(0,(int)Math.round(ry*baseH));
        int width=Math.max(1,(int)Math.round(rw*baseW));
        int height=Math.max(1,(int)Math.round(rh*baseH));

        android.widget.FrameLayout.LayoutParams lp=new android.widget.FrameLayout.LayoutParams(width,height);
        lp.leftMargin=left;
        lp.topMargin=top;

        String targetUrl=bounds.optString("url",QQMusicAuth.WEB_LOGIN_URL);
        String targetUa=bounds.optString("userAgent",QQMusicAuth.WEB_LOGIN_UA);
        if(qqEmbeddedWeb!=null&&!targetUa.equals(qqEmbeddedWeb.getSettings().getUserAgentString())){
            closeQQWebView();
        }
        if(qqEmbeddedWeb==null){
            WebView wv=new WebView(this);
            wv.setBackgroundColor(Color.WHITE);
            WebSettings ws=wv.getSettings();
            ws.setJavaScriptEnabled(true);
            ws.setDomStorageEnabled(true);
            ws.setDatabaseEnabled(true);
            ws.setUserAgentString(targetUa);
            ws.setUseWideViewPort(true);
            ws.setLoadWithOverviewMode(true);
            ws.setSupportZoom(true);
            ws.setBuiltInZoomControls(true);
            ws.setDisplayZoomControls(false);
            android.webkit.CookieManager cm=android.webkit.CookieManager.getInstance();
            cm.setAcceptCookie(true);
            cm.setAcceptThirdPartyCookies(wv,true);
            wv.setWebViewClient(new WebViewClient(){
                @Override public boolean shouldOverrideUrlLoading(WebView view,WebResourceRequest req){
                    String scheme=req.getUrl().getScheme();
                    if("http".equalsIgnoreCase(scheme)||"https".equalsIgnoreCase(scheme))return false;
                    try{startActivity(new Intent(Intent.ACTION_VIEW,req.getUrl()));}catch(Exception ignored){}
                    return true;
                }
                @Override public boolean onRenderProcessGone(WebView view,RenderProcessGoneDetail detail){
                    Log.w("Antunes","Embedded WebView render process gone, didCrash="+(detail!=null&&detail.didCrash()));
                    closeQQWebView();
                    return true;
                }
            });
            qqEmbeddedWeb=wv;
            rootContainer.addView(wv,lp);
            wv.loadUrl(targetUrl);
        }else{
            qqEmbeddedWeb.setLayoutParams(lp);
            qqEmbeddedWeb.setVisibility(View.VISIBLE);
            if(!targetUrl.isEmpty()&&!targetUrl.equals(qqEmbeddedWeb.getUrl()))qqEmbeddedWeb.loadUrl(targetUrl);
        }
        reply(requestId,new JSONObject(),null);
    }

    private void syncQQWebView(String requestId){
        android.webkit.CookieManager cm=android.webkit.CookieManager.getInstance();
        cm.flush();
        Map<String,String> merged=new LinkedHashMap<>();
        for(String domain:new String[]{"https://y.qq.com/","https://c.y.qq.com/","https://u.y.qq.com/","https://qq.com/","https://ptlogin2.qq.com/"}){
            merged.putAll(QQMusicAuth.parseCookieString(cm.getCookie(domain)));
        }
        network.execute(()->{
            try{
                JSONObject status=qqAuth.loginWithMergedCookies(merged,api.savedAccountCount()+extraAuth.savedCount());
                api.deactivateForSwitch();extraAuth.deactivateForSwitch();
                ui.post(()->{
                    closeQQWebView();
                    resetPlaybackAfterAccountChange();
                    reply(requestId,status,null);
                });
            }catch(Exception e){
                reply(requestId,null,e.getMessage()==null?"读取登录状态失败，请重试":e.getMessage());
            }
        });
    }

    private boolean showQQSecurityVerificationDialog(String url){
        if(destroyed||isFinishing()||url==null||url.isEmpty())return false;
        CompletableFuture<Boolean> fut=new CompletableFuture<>();
        final WebView[] holder=new WebView[1];
        ui.post(()->{
            if(destroyed||isFinishing()){fut.complete(false);return;}
            try{
                android.widget.LinearLayout root=new android.widget.LinearLayout(MainActivity.this);
                root.setOrientation(android.widget.LinearLayout.VERTICAL);
                root.setBackgroundColor(Color.WHITE);

                android.widget.LinearLayout topBar=new android.widget.LinearLayout(MainActivity.this);
                topBar.setOrientation(android.widget.LinearLayout.HORIZONTAL);
                topBar.setGravity(Gravity.CENTER_VERTICAL);
                int pad=(int)(12*getResources().getDisplayMetrics().density);
                topBar.setPadding(pad,pad,pad,pad);
                topBar.setBackgroundColor(Color.parseColor("#F5F5F7"));

                android.widget.Button cancelBtn=new android.widget.Button(MainActivity.this);
                cancelBtn.setText("取消");
                topBar.addView(cancelBtn);

                android.widget.TextView title=new android.widget.TextView(MainActivity.this);
                title.setText("QQ 音乐安全验证");
                title.setTextSize(16);
                title.setGravity(Gravity.CENTER);
                title.setTextColor(Color.parseColor("#171719"));
                topBar.addView(title,new android.widget.LinearLayout.LayoutParams(0,ViewGroup.LayoutParams.WRAP_CONTENT,1f));

                android.widget.Button doneBtn=new android.widget.Button(MainActivity.this);
                doneBtn.setText("已完成验证");
                topBar.addView(doneBtn);

                root.addView(topBar,new android.widget.LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,ViewGroup.LayoutParams.WRAP_CONTENT));

                WebView wv=new WebView(MainActivity.this);
                wv.setBackgroundColor(Color.WHITE);
                WebSettings ws=wv.getSettings();
                ws.setJavaScriptEnabled(true);
                ws.setDomStorageEnabled(true);
                ws.setDatabaseEnabled(true);
                android.webkit.CookieManager cm=android.webkit.CookieManager.getInstance();
                cm.setAcceptCookie(true);
                cm.setAcceptThirdPartyCookies(wv,true);
                wv.setWebViewClient(new WebViewClient(){
                    @Override public boolean shouldOverrideUrlLoading(WebView view,WebResourceRequest req){
                        String scheme=req.getUrl().getScheme();
                        return !"http".equalsIgnoreCase(scheme)&&!"https".equalsIgnoreCase(scheme);
                    }
                    @Override public boolean onRenderProcessGone(WebView view,RenderProcessGoneDetail detail){
                        if(!fut.isDone())fut.complete(false);
                        return true;
                    }
                });
                holder[0]=wv;
                root.addView(wv,new android.widget.LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,0,1f));

                Dialog dlg=new Dialog(MainActivity.this,android.R.style.Theme_DeviceDefault_Light_NoActionBar_Fullscreen);
                dlg.setContentView(root);
                if(dlg.getWindow()!=null){
                    dlg.getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
                }
                Runnable cleanup=()->{
                    if(holder[0]!=null){
                        try{holder[0].stopLoading();holder[0].destroy();}catch(Exception ignored){}
                        holder[0]=null;
                    }
                    try{if(dlg.isShowing())dlg.dismiss();}catch(Exception ignored){}
                };
                cancelBtn.setOnClickListener(v->{cleanup.run();if(!fut.isDone())fut.complete(false);});
                doneBtn.setOnClickListener(v->{cleanup.run();if(!fut.isDone())fut.complete(true);});
                dlg.setOnCancelListener(d->{cleanup.run();if(!fut.isDone())fut.complete(false);});
                dlg.show();
                wv.loadUrl(url);
            }catch(Exception e){
                if(!fut.isDone())fut.complete(false);
            }
        });
        try{return Boolean.TRUE.equals(fut.get(310,TimeUnit.SECONDS));}
        catch(Exception e){return false;}
    }

    private void syncNeteaseWebView(String requestId, String attempt, long submittedSession){
        android.webkit.CookieManager cm=android.webkit.CookieManager.getInstance();
        cm.flush();
        Map<String,String> merged=new LinkedHashMap<>();
        for(String domain:new String[]{"https://music.163.com/","https://163.com/"}){
            merged.putAll(QQMusicAuth.parseCookieString(cm.getCookie(domain)));
        }
        String musicU=merged.get("MUSIC_U");
        String csrf=merged.get("__csrf");
        if(musicU==null||musicU.trim().isEmpty()){
            reply(requestId,null,"未检测到网易云登录状态，请先在网页中完成登录后再同步");
            return;
        }
        String header="MUSIC_U="+musicU.trim()+((csrf!=null&&!csrf.trim().isEmpty())?("; __csrf="+csrf.trim()):"");
        network.execute(()->{
            try{
                JSONObject status=api.cookieLogin(header,attempt,submittedSession,qqAuth.savedCount()+extraAuth.savedCount());
                qqAuth.deactivateForSwitch();extraAuth.deactivateForSwitch();
                ui.post(()->{
                    closeQQWebView();
                    resetPlaybackAfterAccountChange();
                    reply(requestId,status,null);
                });
            }catch(Exception e){
                reply(requestId,null,e.getMessage()==null?"读取登录状态失败，请重试":e.getMessage());
            }
        });
    }

    private void closeQQWebView(){
        if(qqEmbeddedWeb!=null){
            try{
                if(rootContainer!=null)rootContainer.removeView(qqEmbeddedWeb);
                qqEmbeddedWeb.stopLoading();
                qqEmbeddedWeb.destroy();
            }catch(Exception ignored){}
            qqEmbeddedWeb=null;
        }
    }

    private static String normalizeArtistLogoKey(String value) {
        if (value == null) return "";
        String norm = java.text.Normalizer.normalize(value.trim(), java.text.Normalizer.Form.NFKD)
            .replaceAll("\\p{M}+", "")
            .toLowerCase(java.util.Locale.ROOT);
        return norm.replaceAll("[^\\p{L}\\p{N}]+", "");
    }

    private static String artistLogoFileName(String cacheKey) {
        long hash = 0xcbf29ce484222325L;
        for (byte b : cacheKey.getBytes(java.nio.charset.StandardCharsets.UTF_8)) {
            hash = (hash ^ (b & 0xFFL)) * 0x00000100000001b3L;
        }
        return Long.toUnsignedString(hash, 16) + ".png";
    }

    private File artistLogoDir() {
        File dir = new File(getFilesDir(), "artist_logos");
        if (!dir.isDirectory()) dir.mkdirs();
        return dir;
    }

    private WebResourceResponse serveArtistLogo(String name) {
        if (name == null || !name.matches("[0-9a-f]+\\.png")) return empty(404);
        File file = new File(artistLogoDir(), name);
        if (!file.isFile()) return empty(404);
        try {
            return new WebResourceResponse("image/png", null, new FileInputStream(file));
        } catch (Exception e) {
            return empty(404);
        }
    }

    private void emitArtistLogoProgress(String artistName, double progress, boolean indeterminate, boolean active) {
        try {
            JSONObject detail = new JSONObject()
                .put("name", artistName)
                .put("progress", progress)
                .put("indeterminate", indeterminate)
                .put("active", active);
            evaluate("window.dispatchEvent(new CustomEvent('artist-logo-progress',{detail:" + detail + "}));");
        } catch (Exception ignored) {}
    }

    /** 歌手页透明 PNG 艺术字 Logo 永久缓存与下载（PNG 长期保存在 files/artist_logos/，仅未命中缓存 3 天）。 */
    private JSONObject resolveArtistLogo(String name, JSONArray aliases) throws Exception {
        String trimmedName = name == null ? "" : name.trim();
        if (trimmedName.isEmpty()) return new JSONObject().put("url", "");
        String cacheKey = normalizeArtistLogoKey(trimmedName);
        if (cacheKey.isEmpty()) return new JSONObject().put("url", "");

        String fileName = artistLogoFileName(cacheKey);
        File localFile = new File(artistLogoDir(), fileName);
        if (localFile.isFile() && localFile.length() > 64) {
            return new JSONObject().put("url", "/artist-logo/" + fileName).put("cached", true);
        }

        android.content.SharedPreferences prefs = getSharedPreferences("artist_logo_cache", MODE_PRIVATE);
        long now = System.currentTimeMillis();
        String remoteUrl = "";
        String cached = prefs.getString(cacheKey, null);
        if (cached != null) {
            try {
                JSONObject obj = new JSONObject(cached);
                String u = obj.optString("url", "");
                long at = obj.optLong("at", 0L);
                if (!u.isEmpty()) {
                    remoteUrl = u;
                } else if (now - at < 3L * 86400_000L) {
                    return new JSONObject().put("url", "");
                }
            } catch (Exception ignored) {}
        }

        if (remoteUrl.isEmpty()) {
            java.util.ArrayList<String> candidates = new java.util.ArrayList<>();
            candidates.add(trimmedName);
            if (aliases != null) {
                for (int i = 0; i < aliases.length(); i++) {
                    String a = aliases.optString(i, "").trim();
                    if (!a.isEmpty() && !candidates.contains(a)) candidates.add(a);
                }
            }
            java.util.HashSet<String> targetKeys = new java.util.HashSet<>();
            for (String c : candidates) {
                String k = normalizeArtistLogoKey(c);
                if (!k.isEmpty()) targetKeys.add(k);
            }

            int limit = Math.min(3, candidates.size());
            for (int i = 0; i < limit && remoteUrl.isEmpty(); i++) {
                String q = java.net.URLEncoder.encode(candidates.get(i), "UTF-8");
                HttpURLConnection con = null;
                try {
                    con = (HttpURLConnection) new URL("https://www.theaudiodb.com/api/v1/json/123/search.php?s=" + q).openConnection();
                    con.setConnectTimeout(8000);
                    con.setReadTimeout(8000);
                    con.setRequestProperty("User-Agent", "Antunes");
                    if (con.getResponseCode() != 200) continue;
                    byte[] bytes;
                    try (InputStream in = con.getInputStream()) { bytes = Compat.readAllBytes(in); }
                    JSONObject root = new JSONObject(new String(bytes, java.nio.charset.StandardCharsets.UTF_8));
                    JSONArray artists = root.optJSONArray("artists");
                    if (artists == null) continue;
                    for (int j = 0; j < artists.length(); j++) {
                        JSONObject item = artists.optJSONObject(j);
                        if (item == null) continue;
                        String rawLogo = item.optString("strArtistLogo", "").trim();
                        if (rawLogo.isEmpty() || "null".equalsIgnoreCase(rawLogo)) continue;
                        String strArtist = normalizeArtistLogoKey(item.optString("strArtist", ""));
                        boolean matched = !strArtist.isEmpty() && targetKeys.contains(strArtist);
                        if (!matched) {
                            String alt = item.optString("strArtistAlternate", "");
                            for (String part : alt.split("[,;/|]+")) {
                                String ak = normalizeArtistLogoKey(part);
                                if (!ak.isEmpty() && targetKeys.contains(ak)) { matched = true; break; }
                            }
                        }
                        if (matched) {
                            remoteUrl = rawLogo.startsWith("http://") ? ("https://" + rawLogo.substring(7)) : rawLogo;
                            break;
                        }
                    }
                } catch (Exception ignored) {
                } finally {
                    if (con != null) con.disconnect();
                }
            }
            try {
                prefs.edit().putString(cacheKey, new JSONObject().put("url", remoteUrl).put("at", now).toString()).apply();
            } catch (Exception ignored) {}
        }

        if (remoteUrl.isEmpty()) return new JSONObject().put("url", "");

        // 下载并长期缓存到 files/artist_logos/，同步推送下载进度给前端显示进度条。
        emitArtistLogoProgress(trimmedName, 0, false, true);
        File tmp = new File(artistLogoDir(), fileName + ".part");
        HttpURLConnection dl = null;
        try {
            dl = (HttpURLConnection) new URL(remoteUrl).openConnection();
            dl.setInstanceFollowRedirects(true);
            dl.setConnectTimeout(12000);
            dl.setReadTimeout(20000);
            dl.setRequestProperty("User-Agent", "Antunes");
            if (dl.getResponseCode() != 200) throw new IOException("下载艺术字失败");
            long expected = dl.getContentLengthLong();
            long received = 0L;
            long lastEmit = 0L;
            try (InputStream in = dl.getInputStream(); FileOutputStream out = new FileOutputStream(tmp)) {
                byte[] buf = new byte[8192];
                for (int n; (n = in.read(buf)) != -1;) {
                    out.write(buf, 0, n);
                    received += n;
                    long t = android.os.SystemClock.elapsedRealtime();
                    if (t - lastEmit >= 70) {
                        lastEmit = t;
                        if (expected > 0) {
                            emitArtistLogoProgress(trimmedName, Math.min(1.0, (double) received / expected), false, true);
                        } else {
                            emitArtistLogoProgress(trimmedName, 0, true, true);
                        }
                    }
                }
                out.getFD().sync();
            }
            if (received < 64) throw new IOException("艺术字文件无效");
            if (localFile.exists()) localFile.delete();
            if (!tmp.renameTo(localFile)) throw new IOException("艺术字保存失败");
            emitArtistLogoProgress(trimmedName, 1.0, false, false);
            return new JSONObject().put("url", "/artist-logo/" + fileName).put("cached", true);
        } catch (Exception ignored) {
            tmp.delete();
            emitArtistLogoProgress(trimmedName, 0, false, false);
            return new JSONObject().put("url", "");
        } finally {
            if (dl != null) dl.disconnect();
        }
    }

    private void handleSystemBack(){
        if(qqEmbeddedWeb!=null&&qqEmbeddedWeb.canGoBack()){qqEmbeddedWeb.goBack();return;}
        if(web!=null)evaluate("window.dispatchEvent(new Event('android-back'));");
        else moveTaskToBack(true);
    }

    @Override public void onBackPressed(){
        handleSystemBack();
    }
    @Override protected void onPause(){
        super.onPause();
    }
    private void recreateMainWebView(){
        if(destroyed||rootContainer==null)return;
        pendingWebRecreate=false;
        pageLoaded=false;
        cancelResumeHealthWatchdog();
        initMainWebView();
        if(web!=null)web.loadUrl("https://app.kumone.local/");
    }

    private void cancelResumeHealthWatchdog(){
        if(resumeHealthWatchdog!=null){
            ui.removeCallbacks(resumeHealthWatchdog);
            resumeHealthWatchdog=null;
        }
    }

    private void setWebBackdrop(boolean dark) {
        webBackdrop = dark ? 0xff121214 : 0xfff2f2f7;
        getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(webBackdrop));
        rootContainer.setBackgroundColor(webBackdrop);
        if (web != null) web.setBackgroundColor(webBackdrop);
    }

    // 只在内存保留低分辨率上一帧，覆盖 WebView 旋转时重建的空白帧。
    private void holdRotationFrame() {
        if (rotationFrame != null) {
            rotationFrame.animate().cancel();
            rootContainer.removeView(rotationFrame);
            rotationFrame = null;
        }
        if (web == null || !web.isShown() || web.getWidth() < 2 || web.getHeight() < 2
                || !android.animation.ValueAnimator.areAnimatorsEnabled()) return;
        float scale = Math.min(1f, 720f / Math.max(web.getWidth(), web.getHeight()));
        try {
            Bitmap bitmap = Bitmap.createBitmap(Math.max(1, Math.round(web.getWidth()*scale)),
                Math.max(1, Math.round(web.getHeight()*scale)), Bitmap.Config.ARGB_8888);
            android.graphics.Canvas canvas = new android.graphics.Canvas(bitmap);
            canvas.scale(scale, scale);
            web.draw(canvas);
            android.widget.ImageView frame = new android.widget.ImageView(this);
            frame.setImageBitmap(bitmap);
            frame.setScaleType(android.widget.ImageView.ScaleType.CENTER_CROP);
            frame.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            rotationFrame = frame;
            rootContainer.addView(frame, -1, -1);
            frame.postOnAnimation(() -> {
                if (rotationFrame != frame) return;
                frame.animate().alpha(0f).setStartDelay(65).setDuration(220).withEndAction(() -> {
                    rootContainer.removeView(frame);
                    if (rotationFrame == frame) rotationFrame = null;
                }).start();
            });
        } catch (RuntimeException unsupportedSurface) {
            // 无法在软件画布上绘制的硬件图层沿用主题底色。
        }
    }

    @Override public void onConfigurationChanged(android.content.res.Configuration newConfig){
        boolean turning = newConfig.orientation != lastOrientation;
        lastOrientation = newConfig.orientation;
        if (turning && web != null) {
            holdRotationFrame();
            // 用户已手动收起输入法时，WebView 内的输入框可能仍有焦点。
            // 旋转时仅释放这种残留焦点，不打断正在输入的用户。
            WindowInsets before = web.getRootWindowInsets();
            boolean keyboardHidden = before != null && (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                ? !before.isVisible(WindowInsets.Type.ime())
                : before.getSystemWindowInsetBottom() <= before.getStableInsetBottom());
            web.evaluateJavascript("window.dispatchEvent(new Event('antunes-rotate'));" +
                (keyboardHidden ? "if(document.activeElement?.matches('input,textarea,[contenteditable=true]'))document.activeElement.blur();" : ""), null);
        }
        super.onConfigurationChanged(newConfig);
        if(web!=null){
            try{web.getSettings().setTextZoom(100);}catch(Exception ignored){}
        }
    }

    @Override protected void onPause(){
        activityForeground=false;
        updatePlayerScreenOn();
        cancelResumeHealthWatchdog();
        if(web!=null){
            try{web.onPause();}catch(Exception ignored){}
        }
        super.onPause();
    }

    @Override protected void onResume(){
        super.onResume();
        activityForeground=true;
        updatePlayerScreenOn();
        mobileUpdater.resume();
        if(qishuiPassport!=null)qishuiPassport.onHostResume();
        if(pendingWebRecreate||web==null){
            renderCrashCount=0;
            recreateMainWebView();
            return;
        }
        try{
            web.getSettings().setTextZoom(100);
            web.onResume();
            web.resumeTimers();
            web.invalidate();
        }catch(Exception ignored){}
        String currentUrl=web.getUrl();
        if(currentUrl==null||currentUrl.isEmpty()){
            recreateMainWebView();
            return;
        }
        evaluate("window.dispatchEvent(new Event('app-foreground'))");
        if(pageLoaded){
            final WebView target=web;
            cancelResumeHealthWatchdog();
            Runnable watchdog=()->{
                resumeHealthWatchdog=null;
                if(destroyed||!activityForeground||web!=target)return;
                Log.w("Antunes","WebView unresponsive after resume, recreating");
                recreateMainWebView();
            };
            resumeHealthWatchdog=watchdog;
            ui.postDelayed(watchdog,1800);
            try{
                target.evaluateJavascript(
                    "(function(){var p=document.getElementById('page');return (document.body&&document.body.children.length>0&&(!p||p.innerHTML.length>0))?'ok':'empty';})()",
                    value->{
                        cancelResumeHealthWatchdog();
                        if(destroyed||!activityForeground||web!=target)return;
                        if(value==null||"null".equals(value)||"\"empty\"".equals(value)){
                            Log.w("Antunes","WebView blank DOM after resume ("+value+"), recreating");
                            recreateMainWebView();
                        }
                    }
                );
            }catch(Exception e){
                cancelResumeHealthWatchdog();
                recreateMainWebView();
            }
        }
    }
    @Override protected void onDestroy(){
        destroyed=true;
        mobileUpdater.close();
        if(Build.VERSION.SDK_INT>=Build.VERSION_CODES.TIRAMISU&&backInvokedCallback!=null){
            try{getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback((android.window.OnBackInvokedCallback)backInvokedCallback);}catch(Exception ignored){}
            backInvokedCallback=null;
        }
        ui.removeCallbacksAndMessages(null);network.shutdownNow();try{unregisterReceiver(playback);}catch(Exception ignored){}closeQQWebView();if(qishuiPassport!=null){qishuiPassport.close();qishuiPassport=null;}if(web!=null){web.removeJavascriptInterface("KumoneNative");web.destroy();}super.onDestroy();
    }
}

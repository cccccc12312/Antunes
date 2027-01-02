import {fetchKugouChorus} from './chorus.mjs';
import {suppliedReadings,fillReadings} from './pronunciation.mjs';
import {AMBIENT_FALLBACK,COLLECTION_FALLBACK,ambientArtworkURL,ambientPalette,ambientPaletteFor,collectionFlowColor,collectionPaletteKey} from './artwork-palette.mjs';
import {icon} from './icons.mjs';
import {aggNormKey,aggRawArtists,aggTrackDurationMs,aggSameSong,aggMergeRank,rankForLibrary} from './track-matching.mjs';
import {escapeHTML as e,imageURL,applyPlaylistOrder,movePlaylistTrack,track,uniqueTracks,preserveTrackCovers,time,count,parseLyrics,parseVerbatim,currentLyric,categories,navigationTabs} from './core.mjs';
import {mountFlow,updateFlow} from './artwork-flow.mjs';
const $=s=>document.querySelector(s);
function generateUUID(){
  if(typeof crypto!=='undefined'&&typeof crypto.randomUUID==='function')return crypto.randomUUID();
  const b=new Uint8Array(16);
  if(typeof crypto!=='undefined'&&typeof crypto.getRandomValues==='function')crypto.getRandomValues(b);
  else for(let i=0;i<16;i++)b[i]=Math.floor(Math.random()*256);
  b[6]=(b[6]&0x0f)|0x40;b[8]=(b[8]&0x3f)|0x80;
  const h=Array.from(b,x=>x.toString(16).padStart(2,'0')).join('');
  return `${h.slice(0,8)}-${h.slice(8,12)}-${h.slice(12,16)}-${h.slice(16,20)}-${h.slice(20)}`;
}
let callbacks=new Map(), serial=0;
function bind(fn){const id=String(++serial);callbacks.set(id,fn);return `data-call="${id}"`;}
// 每次渲染都会重建整页 DOM，旧的回调（长歌单会带着整份 tracks）必须跟着回收，否则只增不减。
function pruneCallbacks(){
  if(pendingPageRenders)return;
  const alive=new Set();
  document.querySelectorAll('[data-call],[data-change]').forEach(el=>{
    if(el.hasAttribute('data-call'))alive.add(el.dataset.call);
    if(el.hasAttribute('data-change'))alive.add(el.dataset.change);
  });
  // 缓存快照里还引用着的回调不能删，否则还原出来的页面点不动。
  for(const view of tabViewCache.values()) for(const [id] of view.bindings||[]) alive.add(id);
  for(const id of callbacks.keys()) if(!alive.has(id)) callbacks.delete(id);
}
function button(label,fn,cls='',aria=''){return `<button type="button" class="${cls}" ${bind(fn)}${aria?` aria-label="${e(aria)}"`:''}>${label}</button>`;}
function round(name,fn,label,cls=''){return button(icon(name),fn,`round ${cls}`,label);}
// 预热封面：进详情页前先把这批图的 URL 塞进 WebView 缓存，避免几十上百个
// 缩略图各自冷加载、错落糊上来（用户看到的「歌曲封面闪烁」）。
// 预解码只负责首屏：数量太大会把解码后的位图全留在内存里，低内存机容易把渲染进程撑死。
function preloadCovers(items,limit=12){const seen=new Set();let n=0;
  for(const t of items||[]){const src=imageURL(t&&(t.cover||t.album?.picUrl));if(!src||seen.has(src))continue;
    seen.add(src);const img=new Image();img.decoding='async';img.src=src;if(++n>=limit)break;}}

// 每处封面按实际显示尺寸取图：以前一律 384y384，44px 的曲目缩略图也要下 30~60KB，
// 一页 400+ 行时解码排队，就是"封面一格格闪出来"的来源。
const COVER_SIZES={'track-cover':128,'playlist-track-cover':128,'mini-cover':128,'cc-thumb':128,
  'avatar-button-img':128,'playlist-thumb':160,'sort-cover':160,'fm-cover':800,'fm-art':800,'playlist-cover':800,
  'detail-cover':800,'explore-cover':720,'collection-hero-image':1024,'np-land-art':1024,'np-cover':1024,'np-am-art-img':1024,'np-bg':640};
function coverSize(cls){for(const token of String(cls||'').split(/\s+/)){if(COVER_SIZES[token])return COVER_SIZES[token];}return 384;}
// 进详情页「之前」把可见批次的封面解码进内存：<img> 挂上去时若图已在内存，
// 第一帧就能出图，不会先露底色再糊上来。预算用完就放行，不拖慢进页面。
function preloadCoversAsync(items,limit=18,budgetMs=300){return new Promise(res=>{
  const urls=[];const seen=new Set();
  for(const t of items||[]){const src=imageURL(t&&(t.cover||t.album?.picUrl),96);if(!src||seen.has(src))continue;
    seen.add(src);urls.push(src);if(urls.length>=limit)break;}
  if(!urls.length){res();return;}
  let left=urls.length;let done=false;
  const finish=()=>{if(!done){done=true;res();}};
  const timer=setTimeout(finish,budgetMs);
  for(const src of urls){const img=new Image();
    const tick=()=>{if(--left<=0){clearTimeout(timer);finish();}};
    img.onload=()=>typeof img.decode==='function'?img.decode().then(tick,tick):tick();img.onerror=tick;img.decoding='async';img.src=src;}
});}

// 封面统一走「进视口才解码」：推荐页一次就有 300+ 张图，全部解码在低内存机上是致命的
// （渲染进程被系统杀掉 → 整页重载，用户看到的就是闪一下）。这里自己用 IntersectionObserver
// 控制，不依赖 WebView 对 loading="lazy" 的支持（老 WebView 会直接全部解码）。
const coverObserver=('IntersectionObserver'in window)?new IntersectionObserver(entries=>{
  for(const entry of entries){
    if(!entry.isIntersecting)continue;
    const img=entry.target;coverObserver.unobserve(img);
    const src=img.dataset.src;if(!src)continue;
    delete img.dataset.src;img.src=src;
  }
},{rootMargin:'600px 0px'}):null;
// Observe distant playlist blocks once instead of registering thousands of
// offscreen thumbnails. Near the viewport retain the usual per-image margin.
const playlistCoverObserver=coverObserver?new IntersectionObserver(entries=>{
  for(const {target,isIntersecting} of entries){
    if(!isIntersecting||!target.isConnected)continue;
    playlistCoverObserver.unobserve(target);
    target.querySelectorAll('img[data-src]').forEach(armOne);
  }
},{rootMargin:'1200px 0px'}):null;
const armedCovers=new WeakSet();
// 弹层和底栏的封面必须立刻出图：播放页的封面包在入场动画里，IntersectionObserver 拿不到
// 稳定的可见性，延迟解码会让它一直空着。懒解码只用于会滚动的列表页。
function loadNow(img){const src=img.dataset.src;if(!src)return;delete img.dataset.src;img.src=src;}
function armOne(img){
  if(armedCovers.has(img)||!img.dataset.src)return;
  armedCovers.add(img);
  if(!coverObserver||img.closest('#overlay,#chrome,#np-float')){loadNow(img);return;}
  coverObserver.observe(img);
}
function armCovers(node){
  if(!node||node.nodeType!==1)return;
  if(node.tagName==='IMG'){armOne(node);return;}
  if(typeof node.querySelectorAll!=='function')return;
  let lastBlock;
  node.querySelectorAll('img[data-src]').forEach(img=>{
    const block=playlistCoverObserver&&img.closest('.playlist-block');
    if(!block)armOne(img);
    else if(block!==lastBlock){playlistCoverObserver.observe(block);lastBlock=block;}
  });
}
// 被换掉的页面要把观察器摘干净，否则已移除的 img 会被 Observer 一直挂着。
function disarmCovers(node){
  if(!node||node.nodeType!==1)return;
  if(playlistCoverObserver){
    if(node.matches('.playlist-block'))playlistCoverObserver.unobserve(node);
    node.querySelectorAll('.playlist-block').forEach(block=>playlistCoverObserver.unobserve(block));
  }
  const list=node.tagName==='IMG'?[node]:Array.from((node.querySelectorAll&&node.querySelectorAll('img[data-src]'))||[]);
  for(const img of list){if(coverObserver)coverObserver.unobserve(img);armedCovers.delete(img);}
}
function cover(url,cls=''){const src=imageURL(url,coverSize(cls));return src?`<img class="${cls}" data-src="${e(src)}" alt="" decoding="async" referrerpolicy="no-referrer">`:`<span class="${cls} placeholder">${icon('music')}</span>`;}

let ambientToken=0;
function paintAmbient(colors){
  const layer=document.getElementById('ambient');
  if(!layer)return;
  const dark=document.documentElement.dataset.theme==='dark';
  const intensity=Math.min(1.5,Math.max(0.5,Number(prefs.ambientIntensity)||1));
  const gradient=(dark?0.14:0.08)*intensity;
  const glow=(dark?0.18:0.12)*intensity;
  const p=colors.primary, s2=colors.secondary;
  layer.style.setProperty('--amb-gradient-alpha',gradient.toFixed(3));
  layer.style.setProperty('--amb-primary',`rgb(${p[0]} ${p[1]} ${p[2]})`);
  layer.style.setProperty('--amb-secondary',`rgb(${s2[0]} ${s2[1]} ${s2[2]})`);
  layer.style.setProperty('--amb-glow',`rgb(${p[0]} ${p[1]} ${p[2]} / ${glow.toFixed(3)})`);
}
async function refreshAmbient(){
  const layer=document.getElementById('ambient');
  if(!layer)return;
  const enabled=!!prefs.ambient;
  layer.classList.toggle('hidden',!enabled);
  if(!enabled){ambientToken++;paintAmbient(AMBIENT_FALLBACK);return;}
  const current=player.queue[player.index];
  const url=current?ambientArtworkURL(current.cover||current.album?.picUrl):'';
  const token=++ambientToken;
  if(!url){paintAmbient(AMBIENT_FALLBACK);return;}
  try{
    const colors=await ambientPaletteFor(native,url);
    if(token===ambientToken)paintAmbient(colors);
  }catch{paintAmbient(AMBIENT_FALLBACK);}
}
const pending=new Map();let requestID=0;
function native(operation,args={},onProgress){return new Promise((resolve,reject)=>{
  // Keep delayed commands tied to the deck that initiated them, even after a focus switch.
  if((operation==='control'||operation==='customSourceSelect')&&player.dual&&args.deck==null&&args.action!=='both')args={...args,deck:player.deck};
  const id=String(++requestID);const timeout=setTimeout(()=>{pending.delete(id);reject(new Error(operation==='download'?'下载超时，请检查已下载列表':'操作超时，请重试'));},['download','pickPlaylistCover','pickLyricFont','customSourcePickFile','customSourceAvailableQualities','customSourceSelect','qqWebLogin','qqSmsSend','qqSmsLogin','extraQrPoll','extraSmsSend','extraSmsLogin','allPlatformLiked'].includes(operation)?330000:operation==='durationReportFlush'?180000:operation==='updatePlaylistCover'?90000:45000);
  pending.set(id,{resolve,reject,timeout,onProgress});
  if(window.KumoneNative)window.KumoneNative.call(id,operation,JSON.stringify(args));else{clearTimeout(timeout);pending.delete(id);reject(new Error('请在 Antunes 安卓应用中打开'));}
});}
window.addEventListener('native-reply',({detail:r})=>{const p=pending.get(r.id);if(!p)return;clearTimeout(p.timeout);pending.delete(r.id);r.error?p.reject(new Error(r.error)):p.resolve(r.data);});
window.addEventListener('custom-quality-progress',({detail:r})=>pending.get(r?.id)?.onProgress?.(r.row));
let supportsAccountSwitching=false,accountSlots=[],accountAction=false,loginAttempt=null,qqAccount={loggedIn:false,nickname:'',uin:'',vipBadge:'',avatarUrl:''},qqLibrary=null,extraAccount={loggedIn:false,platform:'',id:'',userId:'',nickname:'',vipBadge:'',avatarUrl:''},extraLibrary=null;
const isQQMode=()=>!loggedIn&&qqAccount.loggedIn;
const isExtraMode=()=>!loggedIn&&!qqAccount.loggedIn&&extraAccount.loggedIn&&!!extraAccount.platform;
const activePlatform=()=>loggedIn?'netease':(qqAccount.loggedIn?'qq':(extraAccount.loggedIn&&extraAccount.platform?extraAccount.platform:'netease'));
const PLATFORMS={netease:{short:'网易云',full:'网易云音乐',tag:'网易云'},qq:{short:'QQ 音乐',full:'QQ 音乐',tag:'QQ音乐'},kugou:{short:'酷狗',full:'酷狗音乐',tag:'酷狗'},qishui:{short:'汽水',full:'汽水音乐',tag:'汽水'},bodian:{short:'波点',full:'波点音乐',tag:'波点'},spotify:{short:'Spotify',full:'Spotify',tag:'Spotify'},applemusic:{short:'Apple',full:'Apple Music',tag:'Apple Music'}};
const PLATFORM_IDS=['netease','qq','kugou','qishui','bodian','spotify','applemusic'];
const platformShortName=p=>(PLATFORMS[p]||PLATFORMS.netease).short;
const platformFullName=p=>(PLATFORMS[p]||PLATFORMS.netease).full;
function syncPlatformTheme(){document.documentElement.dataset.platform=activePlatform();}
function accountLoginRequest(path,payload){
  return supportsAccountSwitching?native('accountLogin',{path,payload,attempt:loginAttempt}):api(path,payload);
}
function cancelAccountLogin(){
  if(loginAttempt){void native('cancelAccountLogin',{attempt:loginAttempt}).catch(()=>{});loginAttempt=null;}
  void native('qqQrCancel').catch(()=>{});
  void native('extraQrCancel').catch(()=>{});
}
const api=(path,payload={})=>{
  // 数据里缺 id 时会拼出 /v1/album/undefined 这类路径，原生白名单会直接拒绝并弹「未识别的接口」。
  // 这里先拦掉，避免把错误当成接口问题暴露给用户。
  if(!path||/\/(?:undefined|null|NaN)(?:$|[/?])/.test(path))return Promise.reject(new Error('数据缺少 id，已跳过请求'));
  return native('request',{path,payload});
};
// 借用另一个已保存账号的凭证发请求（推荐页里网易云不是当前平台时，仍要显示它自己的推荐板块）。
const apiAs=(uid,path,payload={})=>native('requestAs',{uid,path,payload});
// 本机保存的网易云账号里挑一个可用会话：多账号时取列表里的第一个（原生按最近登录排序）。
async function neteaseSavedAccount(){
  let list=accountSlots;
  if(!list.length&&supportsAccountSwitching){
    try{list=await native('listAccounts');accountSlots=list;}catch{return null;}
  }
  return list.find(x=>x?.platform==='netease'&&!x.sessionExpired&&Number(x.id||x.accountId||0)>0)||null;
}
function read(key,fallback){try{return JSON.parse(localStorage.getItem(key))??fallback;}catch{return fallback;}}
function write(key,value){try{localStorage.setItem(key,JSON.stringify(value));}catch{toast('本地存储空间不足，设置尚未保存');}}
// 关于页的版本号取自原生 BuildConfig.VERSION_NAME：启动时注入一次，渲染时读 APP_VERSION，
// 以后只改 build.gradle 的 versionName 即可，不用再手改页面。
let APP_VERSION='';
native('appVersion').then(v=>{APP_VERSION=v||'';}).catch(()=>{});


// 「创建的歌单」手动排序：顺序按平台存 prefs.playlistOrders[platform]，缺省按服务端顺序。
function createdOrderKey(platform){return platform||'netease';}
// 条目级排序：创建分组和排序面板共用条目，key 形如 self:123 / kugou:456。
// 一张顺序表覆盖「创建的歌单」里的自建和其他账号歌单，只影响本机显示。
function sortPlaylistEntries(entries,platform){
  const ids=(prefs.playlistOrders||{})[createdOrderKey(platform)]||[];
  if(!ids.length)return entries;
  const rank=new Map(ids.map((k,i)=>[String(k),i]));
  return entries.slice().sort((a,b)=>{
    const ra=rank.has(a.key)?rank.get(a.key):1e9;
    const rb=rank.has(b.key)?rank.get(b.key):1e9;
    return ra===rb?0:ra-rb;
  });
}
function setPlaylistOrder(platform,ids){
  prefs.playlistOrders=prefs.playlistOrders||{};
  const key=createdOrderKey(platform);
  const included=new Set(ids.map(String));
  prefs.playlistOrders[key]=ids.concat((prefs.playlistOrders[key]||[]).filter(id=>!included.has(String(id))));
  savePrefs();
}
function createdDestinationPlatform(){
  if(isExtraMode())return extraAccount.platform;
  if(isQQMode())return 'qq';
  if(loggedIn)return 'netease';
  return 'guest';
}
function moveCreatedEntryToFront(key,platform=createdDestinationPlatform()){
  prefs.playlistOrders=prefs.playlistOrders||{};
  const orderKey=createdOrderKey(platform);
  const current=Array.isArray(prefs.playlistOrders[orderKey])?prefs.playlistOrders[orderKey]:[];
  prefs.playlistOrders[orderKey]=[String(key)].concat(current.map(String).filter(k=>k!==String(key)));
  savePrefs();
}
function movePlaylistOrder(platform,items,from,to){
  // 条目可能是 {key,…}（合并表）或旧调用里的 {id,…}，两种都支持。
  const ids=items.map(x=>String(x.key!==undefined?x.key:x.id));
  if(to<0||to>=ids.length)return false;
  const [moved]=ids.splice(from,1);
  ids.splice(to,0,moved);
  setPlaylistOrder(platform,ids);
  return true;
}
function openPlaylistSort(platform,entries){
  const key=createdOrderKey(platform);
  const ordered=sortPlaylistEntries(entries,key);
  const move=(from,to)=>{if(movePlaylistOrder(key,ordered,from,to)){closeOverlay();openPlaylistSort(platform,entries);render();}};
  const rows=ordered.map((x,i)=>`<div class="list-row sort-row"><span class="sort-index">${i+1}</span>${cover(x.cover,'sort-cover')}<span class="list-label"><strong>${e(x.name)}</strong><small>${x.subtitle?e(x.subtitle):`${x.trackCount||0} 首 · ${e(x.kind||'自建')}`}</small></span><span class="sort-moves">`+
    (i>0?button(icon('up'),()=>move(i,i-1),'sort-move','上移'):`<span class="sort-move is-off">${icon('up')}</span>`)+
    (i<ordered.length-1?button(icon('down'),()=>move(i,i+1),'sort-move','下移'):`<span class="sort-move is-off">${icon('down')}</span>`)+
    `</span></div>`).join('');
  // 走 showOverlay 的标准标题栏（和「设置」「关于」同一套：左上标题、右上完成），
  // 不再自带 .overlay-title，标题就不会顶在屏幕上沿、和列表贴在一起。
  showOverlay('playlist-sort',`<div class="group">${rows}</div>`+
    `<div class="group-note">用箭头调整顺序，改完点右上角「完成」。只改本机显示顺序，不会动官方歌单。</div>`+
    `<div class="group"><div class="list-row">${button('恢复服务端顺序',()=>{const m=prefs.playlistOrders||{};const shown=new Set(entries.map(x=>String(x.key)));m[key]=(m[key]||[]).filter(id=>!shown.has(String(id)));savePrefs();closeOverlay();render();},'plain accent','reset')}</div></div>`,
    {title:'歌单排序',headerExtra:platform==='guest'?'':button(icon('plus'),()=>{closeOverlay();newPlaylist();},'accent','新建歌单')});
}

function readPreferences(){
  const saved=read('preferences',{});
  // One-time player white default. Switch back to reuse the untouched custom ink and flow.
  if(saved.playerCustomInkV1===undefined){
    saved.playerCustomInkV1=false;
    write('preferences',saved);
  }
  // 新默认：竖屏「渐变封面柔和」、横屏「渐变封面流光」。老安装这两个键写过值，
  // 只改默认不会生效，这里一次性摆正；回滚删掉 preferences.coverStyleGradientMigrated 再手选。
  if(!saved.coverStyleGradientMigrated){
    saved.collectionCoverStyle='gradient';
    saved.collectionCoverStyleLandscape='coverFlow';
    // 每个账号的板块快照里也存着这两项，不一起改的话切账号/重启会被旧快照覆盖回去。
    if(saved.accountSections&&typeof saved.accountSections==='object'){
      for(const key of Object.keys(saved.accountSections)){
        const snap=saved.accountSections[key];
        if(!snap||typeof snap!=='object')continue;
        if('collectionCoverStyle'in snap)snap.collectionCoverStyle='gradient';
        if('collectionCoverStyleLandscape'in snap)snap.collectionCoverStyleLandscape='coverFlow';
      }
    }
    saved.coverStyleGradientMigrated=true;
    write('preferences',saved);
  }
  // 横屏默认改成 Cover Flow：只搬运仍停在上一版强制值 gradientFlow 的安装，
  // 手动选过流光的保持不动。回滚：删掉 preferences.coverStyleCoverFlowMigrated 再手选。
  if(!saved.coverStyleCoverFlowMigrated){
    if((saved.collectionCoverStyleLandscape||'')==='gradientFlow')saved.collectionCoverStyleLandscape='coverFlow';
    if(saved.accountSections&&typeof saved.accountSections==='object'){
      for(const key of Object.keys(saved.accountSections)){
        const snap=saved.accountSections[key];
        if(!snap||typeof snap!=='object')continue;
        if(snap.collectionCoverStyleLandscape==='gradientFlow')snap.collectionCoverStyleLandscape='coverFlow';
      }
    }
    saved.coverStyleCoverFlowMigrated=true;
    write('preferences',saved);
  }
  if(!Object.prototype.hasOwnProperty.call(saved,'collectionCoverStyleLandscape')){
    saved.collectionCoverStyleLandscape='coverFlow';
  }
  // Preserve the old shared flow choice in landscape before normalizing portrait.
  if(saved.collectionCoverStyle==='gradientFlow')saved.collectionCoverStyle='gradient';
  if(Object.prototype.hasOwnProperty.call(saved,'playerMode')){delete saved.playerMode;write('preferences',saved);}
  // 「点击封面打开专辑 / 显示歌词翻译 / 逐字歌词」三个开关已从设置里移除，行为固定开启。
  // 旧安装和账号快照里可能存过 false，这里统一摆正（回滚时删掉这段即可恢复可切换）。
  let forced=false;
  for(const key of ['artworkLink','translation','karaoke']){
    if(saved[key]!==true){saved[key]=true;forced=true;}
    if(saved.accountSections&&typeof saved.accountSections==='object'){
      for(const id of Object.keys(saved.accountSections)){
        const snap=saved.accountSections[id];
        if(snap&&typeof snap==='object'&&key in snap&&snap[key]!==true){snap[key]=true;forced=true;}
      }
    }
  }
  // 用户要求「动态封面」默认开启；老安装一次性迁移为开启，后续用户仍可在设置里手动关闭。
  // 回滚：移除 motionCoverDefaultOnMigrated 迁移并将 prefs.motionCover 默认值恢复为 false。
  if(!saved.motionCoverDefaultOnMigrated){
    saved.motionCover=true;
    saved.motionCoverDefaultOnMigrated=true;
    forced=true;
  }
  // 用户要求：副歌定位默认开启「区域」，播放控制条进度条美化默认关闭、切歌按钮默认开启；老安装一次性迁移，用户后续仍可在设置中修改。
  // 回滚：移除 chorusRegionAndControlBarDefaultsMigrated 迁移并将 prefs.chorusPositioning 恢复为 'marker'。
  if(!saved.chorusRegionAndControlBarDefaultsMigrated){
    saved.chorusPositioning='region';
    saved.miniPlayerProgress=false;
    saved.miniPlayerTrackButtons=true;
    saved.chorusRegionAndControlBarDefaultsMigrated=true;
    forced=true;
  }
  if(forced)write('preferences',saved);
  return saved;
}
// 音质档位：level 值直接发给 /song/enhance/player/url/v1。
let prefs={appLanguage:'system',collectionCoverStyle:'gradient',collectionCoverStyleLandscape:'coverFlow',playlistActionHidden:[],motionCover:true,keepPlayerScreenOn:false,lyricsSimplified:true,miniPlayerProgress:false,miniPlayerTrackButtons:true,miniPlayerLyrics:false,appleMusicPlayer:false,chorusPositioning:'region',playerBottomActions:['lyrics','comments','queue'],playerBottomLiquidButtons:true,nowPlayingLyrics:false,glassStyle:'native',tabLabels:false,lyricBar:true,lyricAlignMode:'center',showLibrary:true,startTab:'library',tabOrder:['showHome','showExplore','showFM','showSearch','showLibrary'],showHome:true,showExplore:true,showSearch:true,searchAutoKeyboard:false,preloadCount:1,preloadWifiOnly:true,durationReportEnabled:false,durationReportNetease:true,durationReportQQ:true,durationReportQishui:true,durationReportKugou:true,showFM:true,librarySearch:true,libraryOrder:['liked','localPlaylists','daily','recents','collections','downloads','cloud','rank'],libLiked:true,libLocalPlaylists:true,libDaily:true,libRecents:true,libRank:true,libCollections:true,libDownloads:true,libCloud:true,appearance:'system',uiFontScale:1,quality:'exhigh',qualityWifi:'',qualityCellular:'',downloadQuality:'exhigh',downloadSort:'name',translation:true,karaoke:true,showLyricsTimeLine:false,lyricScale:1,lyricPageAlign:'left',lyricFontName:'',lyricColor:'',annotation:'none',ambient:false,ambientIntensity:1,libCreatedLists:true,libCollectedLists:true,showLikedInCreated:false,allLikedInCreated:false,libraryShowsOtherAccountsPlaylists:false,libraryHiddenOtherAccountScopes:'',avatarCache:{},autoResume:false,autoResumeSkipsPause:true,allowConcurrentPlayback:false,artworkLink:true,hideTransport:false,libraryGlass:false,libraryLayoutStyle:'list',libraryWallpaper:'',libraryWallpaperLandscape:'',libraryWallpaperAllTabs:true,eqEnabled:false,eqBands:Array(10).fill(0),losslessDefault:true,...readPreferences()};
let account=null,loggedIn=false,liked=new Set(),downloaded=new Set(),playlists=[],tab=(function(){const list=navigationTabs(prefs);const want=prefs.startTab;return (want&&want!=='auto'&&list.some(([k])=>k===want))?want:(list[0]?.[0]||'library');})(),route={kind:tab},history=[],renderID=0,overlayKind='',overlayHistory=[],overlayTimer=null;
let player={queue:[],index:0,playing:false,wantsPlaying:null,loading:false,position:0,duration:0,mode:'list',error:'',sourcePlatform:''},activeCustomSelection=null,lastTrackID=0,lastCountedTrackID=0,lyrics=[],translations=[],romaji=[],lyricID=0,activeLine=-1,showLyric=!!prefs.nowPlayingLyrics,lyricsBar=prefs.lyricBar!==false,lyricRAF=0,lyricSync=0,tabsExpanded=false;
const cache=new Map();let listTracks=[],detail=null,searchQuery='',searchType=0,searchPlatform='',queryTimer=null,pendingSearchAutoFocus=false;
const SEARCH_PLATFORMS=PLATFORM_IDS.map(id=>[id,platformShortName(id)]);
const SEARCH_ENGINES=[['aggregate','聚合'],...SEARCH_PLATFORMS];
// 默认聚合只影响当前搜索会话，热榜仍按平台展示；回滚时恢复 activePlatform()。
function currentSearchPlatform(){
  if(!searchPlatform||searchPlatform==='aggregate')return 'aggregate';
  return enabledDiscoveryPlatforms().includes(searchPlatform)?searchPlatform:'aggregate';
}
function toast(message){const node=$('#toast');node.textContent=window.__tr?window.__tr(String(message??'')):message;node.classList.add('visible');clearTimeout(toast.timer);toast.timer=setTimeout(()=>node.classList.remove('visible'),3500);}
function errorToast(error){toast(error?.message||'操作失败，请重试');}
const LYRIC_SCALE_MIN=.7,LYRIC_SCALE_MAX=1.6;
function clampLyricScale(v){const n=Number(v);return Number.isFinite(n)?Math.min(LYRIC_SCALE_MAX,Math.max(LYRIC_SCALE_MIN,n)):1;}
const UI_FONT_SCALE_MIN=.85,UI_FONT_SCALE_MAX=1.35;
function clampUiFontScale(v){const n=Number(v);return Number.isFinite(n)?Math.round(Math.min(UI_FONT_SCALE_MAX,Math.max(UI_FONT_SCALE_MIN,n))*100)/100:1;}
function applyUiFontScale(){document.documentElement.style.setProperty('--ui-font-scale',String(clampUiFontScale(prefs.uiFontScale)));}
function setUiFontScale(v){prefs.uiFontScale=clampUiFontScale(v);applyUiFontScale();savePrefs();if(overlayKind==='settings')refreshSettings();else render();}
// 歌词字号倍率走 CSS 变量，播放页/歌词页同一套规则跟着变，排版而不是拉伸，长句自己折行。
function lyricStyle(){
  if(!prefs.appleMusicPlayer)return prefs;
  if(prefs.appleLyricStyle==null)prefs.appleLyricStyle={lyricScale:1,lyricPageAlign:'left'};
  return prefs.appleLyricStyle;
}
function applyLyricScale(){document.documentElement.style.setProperty('--lyric-scale',String(clampLyricScale(lyricStyle().lyricScale)));}
// 主歌词页对齐：整行文字靠左/居中/靠右。只改歌词行，底栏歌词仍由 --lyric-align 控制。
const LYRIC_PAGE_ALIGNS=[['left','居左'],['center','居中'],['right','居右']];
function lyricPageAlign(){return LYRIC_PAGE_ALIGNS.some(x=>x[0]===lyricStyle().lyricPageAlign)?lyricStyle().lyricPageAlign:'left';}
function applyLyricPageAlign(){const a=lyricPageAlign();const root=document.documentElement.style;root.setProperty('--lyric-page-align',a);root.setProperty('--lyric-page-origin',a==='left'?'left':(a==='right'?'right':'center'));if(typeof syncLyricQuickTools==='function')syncLyricQuickTools();}
function setLyricScale(v){lyricStyle().lyricScale=clampLyricScale(v);applyLyricScale();savePrefs();}
// 自定义歌词字体：ttf/otf 由原生侧存一份二进制，这里装成 FontFace 只挂给歌词节点，
// 界面其它地方的字体仍走系统栈。
// 旧版本按外观存了两套歌词颜色，升级后把任意一份非空的迁到新键。
(function migrateLyricColor(){
  if(prefs.lyricColor)return;
  const legacy=readPreferences();
  const value=legacy.lyricColorLight||legacy.lyricColorDark||'';
  if(value){prefs.lyricColor=value;write('preferences',prefs);}
})();
// 每套歌词样式只保留一个已验证的 FontFace。刷新主题不再重复注册。
const lyricFaces=new Map();
let fontRevision=0;
async function decodeLyricFont(apple,data){
  if(!data)throw new Error('字体文件为空');
  const bin=atob(data),buf=new Uint8Array(bin.length);
  for(let i=0;i<bin.length;i++)buf[i]=bin.charCodeAt(i);
  const face=new FontFace(apple?'AntunesAppleLyric':'AntunesLyric',buf);
  try{return await face.load();}
  catch{throw new Error('无法加载该字体，请检查文件格式或完整性');}
}
function dropLyricFont(apple){
  const cached=lyricFaces.get(apple);
  lyricFaces.delete(apple);
  if(cached)cached.then(face=>document.fonts.delete(face),()=>{});
}
async function applyLyricFont(){
  const apple=!!prefs.appleMusicPlayer,revision=++fontRevision;
  const style=document.documentElement.style;
  if(!lyricStyle().lyricFontName){style.removeProperty('--lyric-font');return;}
  let job=lyricFaces.get(apple);
  if(!job){
    job=native('lyricFontLoad',{appleMusic:apple}).then(r=>decodeLyricFont(apple,r?.data));
    lyricFaces.set(apple,job);
  }
  try{
    const face=await job;
    if(revision!==fontRevision)return;
    if(!document.fonts.has(face))document.fonts.add(face);
    style.setProperty('--lyric-font',face.family);
  }catch{
    if(lyricFaces.get(apple)===job)lyricFaces.delete(apple);
    if(revision===fontRevision)style.removeProperty('--lyric-font');
  }
}
// ---- 歌词颜色：十六进制存两套（亮/深），真正生效的是 CSS 变量 --lyric-ink / --lyric-ink-dim。
// 歌词行和底栏歌词都读这两个变量，没设置时回落到各自原来的颜色。
function hexToRgba(hex){
  let text=String(hex||'').trim().replace('#','').toUpperCase();
  if(![6,8].includes(text.length)||!/^[0-9A-F]+$/.test(text))return null;
  if(text.length===6)text+='FF';
  return [parseInt(text.slice(0,2),16)/255,parseInt(text.slice(2,4),16)/255,parseInt(text.slice(4,6),16)/255,parseInt(text.slice(6,8),16)/255];
}
function rgbaToHex(r,g,b,a){
  const h=v=>Math.round(Math.max(0,Math.min(1,v))*255).toString(16).padStart(2,'0').toUpperCase();
  const av=Math.round(Math.max(0,Math.min(1,a))*255);
  return '#'+h(r)+h(g)+h(b)+(av>=255?'':h(a));
}
function rgbaCss(r,g,b,a){return `rgba(${Math.round(r*255)},${Math.round(g*255)},${Math.round(b*255)},${Math.round(a*1000)/1000})`;}
function rgbToHsv(r,g,b){
  const max=Math.max(r,g,b),min=Math.min(r,g,b),d=max-min;
  let h=0;
  if(d){if(max===r)h=((g-b)/d+6)%6;else if(max===g)h=(b-r)/d+2;else h=(r-g)/d+4;h/=6;}
  return [h,max?d/max:0,max];
}
function hsvToRgb(h,s,v){
  const i=Math.floor(h*6),f=h*6-i,p=v*(1-s),q=v*(1-f*s),t=v*(1-(1-f)*s);
  return [[v,t,p],[q,v,p],[p,v,t],[p,q,v],[t,p,v],[v,p,q]][i%6];
}
// 只有一套色，亮/深不再分开。
function lyricInkHex(){return lyricStyle().lyricColor||'';}
function applyLyricColor(){
  document.documentElement.dataset.playerInk=lyricStyle().playerCustomInkV1&&lyricStyle().lyricFlow?'custom':lyricStyle().playerCustomInkV1&&lyricInkHex()?'solid':'auto';
  document.documentElement.dataset.playerVerbatim=prefs.karaoke?'on':'off';
  const root=document.documentElement.style,rgba=hexToRgba(lyricInkHex());
  if(!rgba){root.removeProperty('--lyric-ink');root.removeProperty('--lyric-ink-dim');}
  else{
    root.setProperty('--lyric-ink',rgbaCss(rgba[0],rgba[1],rgba[2],rgba[3]));
    root.setProperty('--lyric-ink-dim',rgbaCss(rgba[0],rgba[1],rgba[2],rgba[3]*0.3));
  }
  scheduleLyricFlow();
}
// ---- 流光字体：按「当前看得见的那几句」从上到下铺色，滚动时颜色跟着走。
// 起止色只对可视范围生效（播放器上显示的第一句 → 最后一句），不是整首歌的首尾。
const LYRIC_FLOW_FROM='#FF8A5B', LYRIC_FLOW_TO='#7B61FF';
function lyricFlowRamp(){
  const a=hexToRgba(lyricStyle().lyricFlowFrom||'')||hexToRgba(LYRIC_FLOW_FROM);
  const b=hexToRgba(lyricStyle().lyricFlowTo||'')||hexToRgba(LYRIC_FLOW_TO);
  return [a,b];
}
function mixRgba(a,b,t){
  return [a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t,a[2]+(b[2]-a[2])*t,
          (a[3]??1)+((b[3]??1)-(a[3]??1))*t];
}
let lyricFlowRaf=0;
function scheduleLyricFlow(){
  if(lyricFlowRaf)return;
  lyricFlowRaf=requestAnimationFrame(()=>{lyricFlowRaf=0;paintLyricFlow();});
}
function fmtBytes(n){return n>0?(n/1e6).toFixed(n<1e7?1:0)+' MB':'';}
const paintedFlowLines=new WeakMap();
function paintLyricFlow(){
  const boxes=[...document.querySelectorAll('#np-visual.lyrics, #fm-lyrics')];
  if(!boxes.length)return;
  const [from,to]=lyricFlowRamp();
  for(const box of boxes){
    const previous=paintedFlowLines.get(box)||[];
    const shown=[];
    if(lyricStyle().lyricFlow&&(box.id!=='np-visual'||lyricStyle().playerCustomInkV1)){
      const r=(box.closest('.np-page')||box).getBoundingClientRect();
      // Lines are vertically ordered. Measure the visible range, even after a seek.
      const lines=box.getElementsByClassName('lyric-line');
      let low=0,high=lines.length;
      while(low<high){
        const mid=(low+high)>>>1;
        if(lines[mid].getBoundingClientRect().bottom<=r.top)low=mid+1;
        else high=mid;
      }
      for(let i=low;i<lines.length;i++){
        const bounds=lines[i].getBoundingClientRect();
        if(bounds.top>=r.bottom)break;
        if(bounds.bottom>r.top)shown.push(lines[i]);
      }
    }
    for(const line of previous)if(!shown.includes(line)){
      line.style.removeProperty('--lf');line.style.removeProperty('--lfd');
    }
    paintedFlowLines.set(box,shown);
    const denom=Math.max(1,shown.length-1);
    shown.forEach((l,i)=>{
      const raw=i/denom;
      const e=raw*raw*(3-2*raw);
      const c=mixRgba(from,to,e);
      l.style.setProperty('--lf',rgbaCss(c[0],c[1],c[2],c[3]));
      l.style.setProperty('--lfd',rgbaCss(c[0],c[1],c[2],c[3]*0.55));
    });

  }
}
function applyTheme(){document.documentElement.dataset.platformColors=prefs.platformColors===false?'off':'on';applyUiFontScale();applyLyricScale();applyLyricPageAlign();applyLyricColor();void applyLyricFont();if(!['off','clear','frost','native'].includes(prefs.glassStyle)){prefs.glassStyle='native';write('preferences',prefs);}document.documentElement.dataset.glass=prefs.glassStyle;if(prefs.libraryGlass)document.documentElement.dataset.libglass='on';else delete document.documentElement.dataset.libglass;const wallP=themeWall('p')||prefs.libraryWallpaper||'',wallL=themeWall('l')||prefs.libraryWallpaperLandscape||'',root=document.documentElement;
if(wallP)root.style.setProperty('--lib-wall-p',`url("${wallP}")`);else root.style.removeProperty('--lib-wall-p');
if(wallL)root.style.setProperty('--lib-wall-l',`url("${wallL}")`);else root.style.removeProperty('--lib-wall-l');
if((wallP||wallL)&&prefs.libraryGlass)root.dataset.libwall='on';else delete root.dataset.libwall;
syncWallpaperVideo();
if(prefs.libraryWallpaperAllTabs)root.dataset.libwallAll='on';else delete root.dataset.libwallAll;const dark=prefs.appearance==='dark'||prefs.appearance==='system'&&matchMedia('(prefers-color-scheme:dark)').matches;document.documentElement.dataset.tabLabels=prefs.tabLabels?'on':'off';document.documentElement.dataset.theme=dark?'dark':'light';syncPlatformTheme();native('theme',{dark:$('#page')?.classList.contains('gradient-collection-page')?$('#page').dataset.collectionTone!=='light':dark}).catch(()=>{});refreshAmbient();}
matchMedia('(prefers-color-scheme:dark)').addEventListener('change',applyTheme);
let activeSectionAccount='';
function currentSectionAccountKey(){
  if(isExtraMode()&&extraAccount.id)return extraAccount.id;
  if(isQQMode()&&qqAccount.uin)return 'qq:'+qqAccount.uin;
  if(loggedIn&&accountOwner())return 'ne:'+accountOwner();
  return '';
}
function sectionPrefKeys(){
  return [
    'startTab','tabOrder','showHome','showExplore','showFM','showLibrary','showSearch',
    'libraryOrder','libLiked','libLocalPlaylists','libDaily','libRecents','libRank','libCollections','libDownloads','libCloud',
    'libCreatedLists','libCollectedLists','showLikedInCreated',
    // 「展示其他已登录账号的歌单」是跨账号的显示开关，不进按账号快照，否则切账号会被重置成 false，
    // 表现为汽水/波点账号下「创建的歌单」里看不到任何其他账号的歌单。
    'quality','qualityWifi','qualityCellular','downloadQuality','appearance','glassStyle','collectionCoverStyle','collectionCoverStyleLandscape',
    'dockLayout','lyricBar','lyricAlignMode','tabLabels','librarySearch','translation','karaoke','lyricScale','lyricPageAlign','lyricFontName','lyricColor','annotation',
    'ambient','ambientIntensity','artworkLink',
    ...Object.keys(HOME_CARD_TITLES).map(homeSectionKey),
    ...HOME_SLOTS.map(homeSectionKey),
    ...Object.keys(HOME_EXTRA_TITLES).map(homeSectionKey),
  ];
}
function snapshotSectionPrefs(){
  const snap={};
  for(const k of sectionPrefKeys())if(k in prefs)snap[k]=Array.isArray(prefs[k])?prefs[k].slice():prefs[k];
  return snap;
}
function defaultSectionPrefs(){
  const base={
    startTab:'library',
    tabOrder:['showHome','showExplore','showFM','showSearch','showLibrary'],
    showHome:true,showExplore:true,showFM:true,showLibrary:true,showSearch:true,
    libraryOrder:['liked','localPlaylists','daily','recents','collections','downloads','cloud','rank'],
    libLiked:true,libLocalPlaylists:true,libDaily:true,libRecents:true,libRank:true,libCollections:true,libDownloads:true,libCloud:true,
    libCreatedLists:true,libCollectedLists:true,showLikedInCreated:false,libraryShowsOtherAccountsPlaylists:false,
    libraryHiddenOtherAccountScopes:'',
    quality:'exhigh',qualityWifi:'exhigh',qualityCellular:'exhigh',downloadQuality:'exhigh',appearance:'system',glassStyle:'native',
    collectionCoverStyle:'gradient',collectionCoverStyleLandscape:'coverFlow',
    dockLayout:'standard',lyricBar:true,lyricAlignMode:'center',tabLabels:false,librarySearch:true,
    translation:true,karaoke:true,lyricScale:1,lyricPageAlign:'left',lyricFontName:'',lyricColor:'',annotation:'none',ambient:false,ambientIntensity:1,artworkLink:true,
  };
  for(const k of [...Object.keys(HOME_CARD_TITLES),...HOME_SLOTS,...Object.keys(HOME_EXTRA_TITLES)]){
    base[homeSectionKey(k)]=true;
  }
  if(prefs.importedDefaultSectionPrefs&&typeof prefs.importedDefaultSectionPrefs==='object'){
    Object.assign(base,prefs.importedDefaultSectionPrefs);
  }
  return base;
}
function syncAccountSections(){
  const next=currentSectionAccountKey();
  if(next===activeSectionAccount)return;
  if(!prefs.accountSections||typeof prefs.accountSections!=='object')prefs.accountSections={};
  const previous=activeSectionAccount;
  if(previous)prefs.accountSections[previous]=snapshotSectionPrefs();
  activeSectionAccount=next;
  if(next){
    const defaults=defaultSectionPrefs();
    const saved=prefs.accountSections[next];
    if(saved&&typeof saved==='object'){
      // 冷启动（previous 为空）不做恢复：prefs 里就是上次退出时的值，
      // 从这里回灌快照会把「刚在设置里改过、还没触发账号切换」的值冲掉。
      if(previous){
        for(const k of sectionPrefKeys()){
          const v=(k in saved)?saved[k]:defaults[k];
          if(v!==undefined)prefs[k]=Array.isArray(v)?v.slice():v;
        }
        if(!('qualityWifi'in saved)&&saved.quality)prefs.qualityWifi=saved.quality;
        if(!('qualityCellular'in saved)&&saved.quality)prefs.qualityCellular=saved.quality;
        void native('qualityWifi',{value:prefs.qualityWifi||prefs.quality||'exhigh'}).catch(()=>{});
        void native('qualityCellular',{value:prefs.qualityCellular||prefs.quality||'exhigh'}).catch(()=>{});
        void native('quality',{value:prefs.qualityWifi||prefs.quality||'exhigh'}).catch(()=>{});
      }
    }else{
      const crossPlatform=!!previous&&previous.slice(0,3)!==next.slice(0,3);
      const initial=crossPlatform?defaults:snapshotSectionPrefs();
      if(crossPlatform){
        for(const k of sectionPrefKeys()){
          if(k in initial)prefs[k]=Array.isArray(initial[k])?initial[k].slice():initial[k];
        }
      }
      prefs.accountSections[next]=initial;
    }
    write('preferences',prefs);
    const visibleTabs=navigationTabs(prefs);
    if(visibleTabs.length&&!visibleTabs.some(([k])=>k===tab)){
      tab=visibleTabs[0][0];
      if(!history.length)route={kind:tab};
    }
    chromeKey='';
  }
}
function savePrefs(){
  if(activeSectionAccount){
    if(!prefs.accountSections||typeof prefs.accountSections!=='object')prefs.accountSections={};
    prefs.accountSections[activeSectionAccount]=snapshotSectionPrefs();
  }
  write('preferences',prefs);
  applyTheme();
}
function header(title,tools='',trailing=''){return `<div class="top-bar">${history.length?`<div class="back-head">${button(icon('back'),back,'back-button glass','返回上一页')}<strong>${e(title)}</strong></div>`:''}<header class="header"><h1>${e(title)}</h1>${tools?`<div class="header-tools">${tools}</div>`:''}</header>${trailing}</div>`;}
// 骨架屏不算「已渲染内容」：既不能被缓存成页面快照，也不能被当成可保留的旧页面。
function loading(title,plain=false){const page=$('#page');page.dataset.rendered='';if(plain){page.innerHTML=(history.length?`<div class="top-bar"><div class="back-head">${button(icon('back'),back,'back-button glass','返回上一页')}</div></div>`:'')+'<div class="page-loading"><span class="spinner"></span></div>';return;}page.innerHTML=(['daily','roaming'].includes(route.kind)?recommendationListHeader(title):header(title))+Array.from({length:2},()=>`<section class="section"><div class="skeleton title"></div><div class="grid">${[0,1].map(()=>'<div><div class="skeleton cover"></div><div class="skeleton text"></div></div>').join('')}</div></section>`).join('');}
function empty(title,description='',name='music',action=''){return `<div class="empty">${icon(name)}<strong>${e(title)}</strong>${description?`<p>${e(description)}</p>`:''}${action}</div>`;}
function loginPrompt(title='登录后开启你的音乐世界',description='同步我喜欢的音乐、歌单与每日推荐',name='user'){return empty(title,description,name,button('登录',()=>openLogin(),'primary pill'));}
let chromeKey='',nowPlayingLyricRAF=0;
function lyricPosition(){const raw=player.position+(player.playing?Date.now()-lyricSync:0);const dur=player.duration||player.queue[player.index]?.duration||0;return dur>0?Math.min(raw,dur):raw;}
const LYRIC_ROW_H=24;
let lyricRows=[],lyricRowsKey='',lyricCursor=-1,lyricMes=null,lyricMesFont='';
const lyricAdv=new Map();
function lyricFont(bar){return `600 15px ${getComputedStyle(bar).fontFamily||'system-ui'}`;}
// canvas 量中文会偏窄一成左右，于是长句按偏窄宽度切分、超出容器后被省略号截断。
// 改成拿真实 DOM 量：量到的就是真正渲染的那套字体，逐字缓存一次即可。
function lyricMeasure(bar,font){
  if(!lyricMes||lyricMes.parentNode!==bar){lyricMes?.remove();lyricMesFont='';lyricMes=document.createElement('i');lyricMes.className='lyric-measure';bar.append(lyricMes);}
  if(font!==lyricMesFont){lyricMesFont=font;lyricAdv.clear();lyricMes.style.font=font;}
  return lyricMes;
}
function lyricWidth(bar,font,text){
  if(!text)return 0;
  const m=lyricMeasure(bar,font);let total=0;
  for(const ch of text){
    let w=lyricAdv.get(ch);
    if(w===undefined){m.textContent=ch;w=m.getBoundingClientRect().width;lyricAdv.set(ch,w);}
    total+=w;
  }
  return total;
}
// 整句按宽度折排：yrc 按词，lrc 按字；每排各自记一个开始时间，游标据此上滑。
// 与 iOS 同一套分工：换排检测 100ms 一次，逐字擦亮 30fps 一次，
// 且只在「正在播 + 页面可见 + 底栏没在形变」时画。
const LYRIC_TICK_MS=100,LYRIC_PAINT_MS=33;
let lyricLastTick=0,lyricLastPaint=0,lyricPaintKey='',lyricBarW=0,lyricWordNodes=[],chromeMorphUntil=0;

function lyricPlan(maxWidth,bar,font,first=0,end=lyrics.length){
  const rows=[];
  for(let n=first;n<end;n++){
    const line=lyrics[n],next=lyrics[n+1],words=line.words;
    if(!words||words.length<2){
      const chunks=[];let cur='',used=0;
      for(const ch of (line.text||'')){const w=lyricWidth(bar,font,ch);if(cur&&used+w>maxWidth){chunks.push(cur);cur='';used=0;}cur+=ch;used+=w;}
      if(cur)chunks.push(cur);
      if(!chunks.length)chunks.push('');
      const span=Math.max(1,(next?next.at:line.at+4000)-line.at);
      const per=span/Math.max(1,chunks.length);
      chunks.forEach((chunk,i)=>{
        const start=line.at+per*i;
        // 未匹配到逐字时间轴时仍按常规字符均分走逐字擦亮，不再退回整行静态高亮。
        // 没有逐字时间轴（普通 lrc）时按行时长均分合成逐字数据，和播放页
        // lyricWords() 同一套思路：每个字拿 85% 的行时长依次推进，留一点停顿。
        // 不合成的话这排渲染出来是纯文本、没有 .lyric-word，底栏就永远不擦亮。
        const chars=[...chunk], usable=Math.max(1,per*0.85), step=usable/Math.max(1,chars.length);
        rows.push({text:chunk,start,words:chars.map((ch,j)=>({text:ch,at:start+step*j,duration:step}))});
      });
    }else{
      let cur=[],used=0;
      for(const w of words){const adv=lyricWidth(bar,font,w.text);if(cur.length&&used+adv>maxWidth){rows.push({words:cur,start:cur[0].at});cur=[];used=0;}cur.push(w);used+=adv;}
      if(cur.length)rows.push({words:cur,start:cur[0].at});
    }
  }
  return rows;
}
function lyricRowHTML(row){
  if(!row.words)return `<div class="lyric-line-row">${e(row.text||'…')}</div>`;
  return `<div class="lyric-line-row">${row.words.map(w=>`<span class="lyric-word" data-at="${w.at}" data-duration="${Math.max(1,w.duration||0)}">${e(w.text)}</span>`).join('')}</div>`;
}
function lyricStatic(track,text,next){
  const key=text+'|'+(next||'');
  if(track.dataset.static===key)return;
  track.dataset.static=key;lyricRowsKey='';lyricRows=[];lyricCursor=-1;lyricPaintKey='';lyricWordNodes=[];
  track.style.transform='translate3d(0,0,0)';
  track.innerHTML=`<div class="lyric-line-row is-cur">${e(text)}</div><div class="lyric-line-row">${e(next||'')}</div>`;
}
function updateLyricBar(){
  const bar=$('#chrome .lyric-bar');if(!bar)return;
  const track=bar.querySelector('.lyric-track');if(!track)return;
  const t=player.queue[player.index];
  if(!t){lyricStatic(track,'未在播放','');return;}
  if(lyricID!==t.id&&!player.loading)loadLyrics(t.id);
  if(!lyrics.length){lyricStatic(track,player.loading?'歌词加载中…':'暂无歌词',t.name);return;}
  const align=['left','center','right'].includes(prefs.lyricAlignMode)?prefs.lyricAlignMode:'center';
  if(bar.dataset.align!==align){bar.dataset.align=align;bar.style.setProperty('--lyric-align',align);}
  // clientWidth 只在尺寸变化时才需要重排；量到就缓存，避免每次 tick 都强制同步布局。
  const rawW=Math.round(bar.clientWidth);
  if(rawW!==lyricBarW){lyricBarW=rawW;lyricRowsKey='';}
  const width=Math.max(40,rawW-44),key=`${lyricID}|${lyrics.length}|${width}`;
  // 私聊会拆掉底栏；同一首歌、同一宽度的新容器也需要填入歌词行。
  if(key!==lyricRowsKey||!track.firstElementChild){lyricRowsKey=key;lyricRows=lyricPlan(width,bar,lyricFont(bar));lyricCursor=-1;lyricPaintKey='';lyricWordNodes=[];track.dataset.static='';track.innerHTML=lyricRows.map(lyricRowHTML).join('');}
  const pos=lyricPosition();let k=0;
  for(let i=0;i<lyricRows.length;i++)if(lyricRows[i].start<=pos)k=i;
  if(k!==lyricCursor){
    lyricCursor=k;track.style.transform=`translate3d(0,${-k*LYRIC_ROW_H}px,0)`;
    // 当前这一排要加深，其余保持 32% 的淡色；换排时只动这两个类。
    const prev=track.querySelector('.lyric-line-row.is-cur');if(prev)prev.classList.remove('is-cur');
    const next=track.children[k];if(next)next.classList.add('is-cur');
    // 换排时才重新收集当前排的逐字节点，帧内不再查询 DOM。
    lyricPaintKey='';lyricWordNodes=[];
  }
}

// 逐字擦亮：只碰当前排那些缓存的 span，30fps 上限。
function lyricPaint(){
  const bar=$('#chrome .lyric-bar');if(!bar)return;
  const track=bar.querySelector('.lyric-track');if(!track)return;
  const key=`${lyricID}:${lyricCursor}`;
  if(key!==lyricPaintKey){
    // 只有真的收到逐字节点才记账：刚重建 innerHTML 时行里可能还没有 span，
    // 若此时把 key 记下来，就会一直复用空数组、再也不重试（逐字擦亮永久消失）。
    const row=track.children[lyricCursor];
    const nodes=row?[...row.querySelectorAll('.lyric-word')]:[];
    if(nodes.length){lyricPaintKey=key;lyricWordNodes=nodes;}
  }
  if(!lyricWordNodes.length)return;
  const pos=lyricPosition();
  for(const node of lyricWordNodes){
    const at=Number(node.dataset.at),dur=Number(node.dataset.duration)||1;
    const progress=Math.max(0,Math.min(100,(pos-at)/dur*100)).toFixed(1)+'%';
    if(node.style.getPropertyValue('--progress')!==progress)node.style.setProperty('--progress',progress);
  }
}

let safariCaptionPlan=null;
function miniLyricsActive(){
  return !!player.queue[player.index]&&!player.dual&&(!!prefs.miniPlayerLyrics||(prefs.dockLayout==='safari'&&$('#chrome')?.classList.contains('compact-dock')));
}
function updateSafariCaption(){
  const info=prefs.miniPlayerLyrics?$('#chrome .mini .mini-swipe-cur'):$('#chrome.safari-dock.compact-dock .mini .mini-swipe-cur');
  const t=player.queue[player.index];
  if(!info||!t)return;
  const title=info.querySelector('strong'),detail=info.querySelector('small');
  if(!title||!detail)return;
  if(lyricID!==t.id&&!player.loading)loadLyrics(t.id);
  const pos=lyricPosition(),index=lyricID===t.id?currentLyric(lyrics,pos):-1;
  const line=lyrics[index],width=title.clientWidth;
  let caption='';
  if(line?.text?.trim()&&width>2){
    const prev=safariCaptionPlan;
    if(prev?.line!==line||prev.width!==width||prev.title!==title){
      const style=getComputedStyle(title),font=style.fontWeight+' '+style.fontSize+' '+style.fontFamily;
      safariCaptionPlan={line,width,title,rows:lyricPlan(width-2,info,font,index,index+1)};
    }
    const rows=safariCaptionPlan.rows;
    let row=rows[0];
    for(const item of rows)if(item.start<=pos)row=item;
    caption=row?.text??row?.words?.map(w=>w.text).join('')??'';
  }else safariCaptionPlan=null;
  const top=caption||t.name||'';
  const meta=[caption?t.name:'',t.artist,t.album?.name||t.al?.name].filter(Boolean).join(' · ');
  if(title.textContent!==top)title.textContent=top;
  if(detail.textContent!==meta)detail.textContent=meta;
}
function lyricFrame(now){
  const miniLyric=miniLyricsActive();
  if((!lyricsBar&&!miniLyric)||player.dual){lyricRAF=0;return;}
  now=now||performance.now();
  const morphing=Date.now()<chromeMorphUntil;
  // 换排检测：10Hz 足够（最短一排也有几百毫秒）。
  const tick=now-lyricLastTick>=LYRIC_TICK_MS;
  if(tick){
    lyricLastTick=now;
    if(miniLyric)updateSafariCaption();
    if(lyricsBar&&!(prefs.dockLayout==='safari'&&$('#chrome')?.classList.contains('compact-dock')))updateLyricBar();
  }
  // 逐字擦亮：只在播、可见、底栏没在形变时跑，和 iOS 的停摆条件一致。
  if(lyricsBar&&!(prefs.dockLayout==='safari'&&$('#chrome')?.classList.contains('compact-dock'))&&now-lyricLastPaint>=LYRIC_PAINT_MS&&player.playing&&!document.hidden&&!morphing){
    lyricLastPaint=now;lyricPaint();
  }
  lyricRAF=requestAnimationFrame(lyricFrame);
}
const NAV_EASE='cubic-bezier(.32,.72,0,1)';
// 底栏「头像 ⇄ 板块」用 FLIP 式过渡：歌词侧宽度做形变，新出现的一侧淡入缩放
function toggleNav(next){
  // 形变持续 0.34s（见 .lyric-track 的 transition）：这段时间不画逐字，
  // 免得和「玻璃按新宽度重采样」抢同一帧。
  chromeMorphUntil=Date.now()+380;
  const bar=document.querySelector('.bar-row');
  if(!bar){tabsExpanded=next;renderChrome();return;}
  const pick=sel=>bar.querySelector(sel);
  const before=(pick('.lyric-row')||pick('.lyric-collapsed'))?.getBoundingClientRect().width||0;
  tabsExpanded=next;renderChrome();
  const bar2=document.querySelector('.bar-row');
  if(!bar2)return;
  const lyric=bar2.querySelector('.lyric-row')||bar2.querySelector('.lyric-collapsed');
  const nav=bar2.querySelector('.tab-row')||bar2.querySelector('.avatar-button');
  if(lyric&&before){
    const to=lyric.getBoundingClientRect().width;
    if(Math.abs(to-before)>1){
      lyric.style.flex=`0 0 ${to}px`;
      lyric.animate([{flexBasis:before+'px'},{flexBasis:to+'px'}],{duration:360,easing:NAV_EASE})
        .onfinish=()=>{lyric.style.flex='';};
    }
  }
  if(nav)nav.animate([{opacity:0,transform:'scale(.92)'},{opacity:1,transform:'none'}],{duration:280,delay:70,easing:'ease-out',fill:'backwards'});
}
// 歌单页横屏要把顶部信息收进「播放控制器右边缘」以内，边界只能取 .mini 的真实右边缘，
// 因为 detail 状态下 chrome 的 left/width 由别的规则决定，用 clamp() 反推会漂。
let playerEdge=0;
function syncPlayerEdge(){
  const mini=document.querySelector('#chrome .mini,#chrome.dual-dock .deck-row'),root=document.documentElement;
  if(!mini){root.style.removeProperty('--player-edge');root.style.removeProperty('--player-left');root.style.removeProperty('--player-top');root.style.removeProperty('--player-bottom');playerEdge=0;return;}
  const r=mini.getBoundingClientRect();
  const left=Math.round(r.left),right=Math.round(r.right),top=Math.round(r.top),bottom=Math.round(r.bottom);
  // 横屏漫游的封面方框：左右取播放控制器两缘，上缘取「漫游」二字的下沿。
  const h1=document.querySelector('#page .header h1');
  const fmTop=h1?Math.round(h1.getBoundingClientRect().bottom+8):0;
  // 左右分区的分界线按设备宽度固定比例算（41.7%），不跟着播放控制器跑：
  // 播放条在横屏被拉长到中线后，两边栏位不该跟着一起挪。
  const edge=Math.round(innerWidth*0.417);
  const key=[edge,left,top,bottom,fmTop,innerWidth].join(',');
  if(key===playerEdge)return;
  playerEdge=key;
  root.style.setProperty('--player-edge',edge+'px');
  root.style.setProperty('--player-right',right+'px');
  root.style.setProperty('--player-left',left+'px');
  root.style.setProperty('--player-top',top+'px');
  root.style.setProperty('--player-bottom',bottom+'px');
  if(fmTop)root.style.setProperty('--fm-top',fmTop+'px');
  const boxW=Math.max(0,edge),boxH=Math.max(0,top-fmTop);
  if(boxW&&boxH)root.style.setProperty('--fm-cover',Math.max(48,Math.round(Math.min(boxW,boxH)*0.88))+'px');
}
addEventListener('resize',syncPlayerEdge);
$('#chrome').addEventListener('transitionend',ev=>{
  if(ev.propertyName==='transform'&&ev.target.matches('.mini'))syncPlayerEdge();
});
// 横竖屏 / 窗口宽度一变就整页重排：分栏、卡片宽度都是渲染时按当时的视口算的，
// 光靠 CSS 媒体查询只能改样式、改不了 DOM 结构（例如听歌排行横屏的两列）。
let layoutSignature=layoutSignatureNow(),rotationRevision=0,rotationUntil=0;
function beginRotation(){
  rotationRevision++;
  rotationUntil=performance.now()+550;
  pendingSearchAutoFocus=false;
}
addEventListener('antunes-rotate',beginRotation);
function layoutSignatureNow(){
  const landscape=isCollectionLandscape();
  return (landscape?'L':'P')+'|'+(landscape&&innerWidth>=640?'flow':innerWidth>=540?'wide':'narrow');
}
function relayoutOnSizeChange(){
  layoutLandscapeDock();
  relayoutCollectionLocator();
  const next=layoutSignatureNow();
  if(next===layoutSignature)return;
  if(layoutSignature[0]!==next[0])beginRotation();
  layoutSignature=next;
  if(route.kind!=='chat'||!$('#chat-form'))render();
}
// 横屏把播放控制器的右缘落到屏宽的 46%（底栏 46:54），
// 歌词条按原间距跟到右边。宽度是量出来再补差值，媒体查询里那套 clamp 只负责初始值。
function layoutLandscapeDock(){
  const chrome=$('#chrome'),mini=chrome?.querySelector(':scope > .mini');
  if(!mini)return;
  const reset=()=>{if(mini.style.flex)mini.style.flex='';};
  // 关掉底栏歌词时「底栏与播放控制器等宽」优先，横屏也不再按 46:54 切
  if(!lyricsBar){reset();return;}
  const landscape=window.matchMedia('(orientation: landscape) and (min-width: 540px)').matches;
  if(!landscape){reset();return;}
  reset();
  // 这段像素宽度只对「底栏横排」成立：media query 里的 :has() 一旦没被支持
  // （Android 11 及以下的老 WebView），#chrome 还是 flex-direction:column，
  // 同一个 flex-basis 会落到高度上，把小播放条撑成一整块灰面板。
  // 所以按实际算出来的方向判定，而不是按屏幕方向。
  if(getComputedStyle(chrome).flexDirection!=='row')return;
  const rect=mini.getBoundingClientRect(),box=chrome.getBoundingClientRect();
  if(!rect.width||!box.width)return;
  const target=Math.round(innerWidth*0.46);
  const room=Math.max(0,Math.round(box.width-200));
  const width=Math.min(Math.max(Math.round(rect.width),Math.round(rect.width+target-rect.right)),room);
  if(width>0)mini.style.flex=`0 0 ${width}px`;
}
addEventListener('resize',relayoutOnSizeChange);
addEventListener('orientationchange',()=>{beginRotation();setTimeout(relayoutOnSizeChange,150);});
const bottomStyles=[['sections','仅板块底栏'],['lyrics','歌词底栏'],['safari','Safari底栏'],['vertical','竖式底栏'],['dual','双播放器底栏'],['solid','实体底栏']];
function bottomStyle(){
  if(player.dual)return 'dual';
  if(prefs.dockLayout==='safari'||prefs.dockLayout==='vertical'||prefs.dockLayout==='solid')return prefs.dockLayout;
  return prefs.lyricBar===false?'sections':'lyrics';
}
let changingStyle=false;
async function chooseBottomStyle(value){
  if(changingStyle||value===bottomStyle())return;
  changingStyle=true;
  try{
    // 先确认原生播放服务接受双路切换，旧安装包仍维持原选择。
    if(!!player.dual!==(value==='dual')&&!await changeDeck({enabled:value==='dual'}))return;
    if(value!=='dual'){
      prefs.dockLayout=value==='safari'||value==='vertical'||value==='solid'?value:'standard';
      prefs.lyricBar=value==='lyrics';
      savePrefs();
    }
    chromeKey='';tabsExpanded=false;
    renderChrome();
    if(overlayKind==='settings')refreshSettings();
  }catch(err){errorToast(err);}
  finally{changingStyle=false;}
}
function bottomStyleRow(){
  const current=bottomStyle(),label=bottomStyles.find(([id])=>id===current)[1];
  const help={
    safari:'上滑收起，下滑或轻点左侧图标展开。收起后右侧显示最后一个板块，若为「我的」则显示账号头像。',
    vertical:'轻点右下角圆钮展开或收起板块，长按切换账号。在板块栏外轻点或滑动也可收起。板块从上到下按这里的顺序排列。',
    dual:'轻点一行选中播放器，长按右下角统一播放键可调节音量、平衡或互换主副。'
  }[current];
  const lyricAlignRow=current==='lyrics'
    ?selectRow('底栏歌词对齐','lyricAlignMode',[['left','居左'],['center','居中'],['right','居右']],()=>{chromeKey='';renderChrome();})
    :'';
  return button('<span>底栏风格</span><span class="row-value">'+label+'</span>'+icon('chevron')+
    '<span class="sr-only" aria-hidden="true">'+bottomStyles.map(([,name])=>name).join(' ')+' 实体材质底栏 非悬浮底栏 底栏歌词</span>',
    ev=>menu('底栏风格',bottomStyles.map(([id,name])=>[name,current===id?'tick':'',()=>chooseBottomStyle(id)]),ev.target.closest('button')),
    'list-row select-row','底栏风格')+lyricAlignRow+(help?'<p class="group-note is-inside">'+help+'</p>':'');
}
let safariTravel=0,safariLastTop=0,safariScrollTarget=null;
function setSafariCompact(compact){
  const chrome=$('#chrome');
  if(chrome.classList.contains('compact-dock')===compact||!chrome.classList.contains('safari-dock')||!chrome.querySelector('.safari-expand'))return;
  chrome.classList.toggle('compact-dock',compact);
  if(compact){
    updateSafariCaption();
    if(!lyricRAF)lyricRAF=requestAnimationFrame(lyricFrame);
  }else{
    safariCaptionPlan=null;
    const info=chrome.querySelector('.mini-info'),t=player.queue[player.index];
    if(info&&t){
      info.querySelector('strong').textContent=t.name||'';
      info.querySelector('small').textContent=t.artist||'';
    }
  }
  syncPlayerEdge();
}
function watchSafariScroll(ev){
  if(prefs.dockLayout!=='safari'||player.dual||overlayKind)return;
  const el=ev.target;
  if(el!==$('#page')&&el.scrollHeight<=el.clientHeight)return;
  if(el!==safariScrollTarget){
    safariScrollTarget=el;safariLastTop=0;safariTravel=0;
  }
  const y=Math.max(0,el.scrollTop),delta=y-safariLastTop;
  safariLastTop=y;
  if(!delta)return;
  if(delta*safariTravel<0)safariTravel=0;
  safariTravel+=delta;
  if(y===0||Math.abs(safariTravel)>=32){
    setSafariCompact(y>0&&safariTravel>0);
    safariTravel=0;
  }
}
$('#page').addEventListener('scroll',watchSafariScroll,{capture:true,passive:true});
// 短页面没有滚动事件，也允许上下轻扫切换。横向滑动交给歌单和轮播。
let safariTouch=null;
$('#page').addEventListener('touchstart',ev=>{
  safariTouch=prefs.dockLayout==='safari'&&!player.dual&&!overlayKind&&ev.touches.length===1
    ?{x:ev.touches[0].clientX,y:ev.touches[0].clientY,route}:null;
},{passive:true});
$('#page').addEventListener('touchend',ev=>{
  const start=safariTouch;safariTouch=null;
  if(!start||start.route!==route||overlayKind||ev.touches.length)return;
  const end=ev.changedTouches[0],dy=end.clientY-start.y;
  if(Math.abs(dy)>Math.max(30,Math.abs(end.clientX-start.x)))setSafariCompact(dy<0);
},{passive:true});
function expandRail(open){
  const chrome=$('#chrome'),trigger=chrome.querySelector('.rail-trigger');
  if(!trigger)return;
  chrome.classList.toggle('rail-open',open);
  chrome.classList.toggle('rail-enter',open);
  trigger.setAttribute('aria-expanded',String(open));
  trigger.setAttribute('aria-label',open?'收起板块':'展开板块');
}
function railPosition(chrome,style){
  if(!chrome.classList.contains(style)||!chrome.classList.contains('rail-open'))return null;
  return chrome.querySelector('.tabs')?.scrollTop??0;
}
function wireRail(trigger,position){
  if(!trigger)return;
  trigger.setAttribute('aria-description','长按切换账号');
  let hold;
  const open=position!=null;
  trigger.setAttribute('aria-expanded',String(open));
  if(open){
    const chrome=trigger.closest('#chrome');
    chrome.classList.add('rail-open');
    trigger.setAttribute('aria-label','收起板块');
    const nav=chrome.querySelector('.tabs');
    if(nav&&position)nav.scrollTop=position;
  }
  trigger.onpointerdown=ev=>{
    if(ev.button!==0)return;
    hold=setTimeout(()=>{
      if(pressMoved||!trigger.isConnected)return;
      pressMoved=true;expandRail(false);
      void openQuickAccountSwitcher(trigger).catch(errorToast);
    },420);
  };
  trigger.onpointercancel=trigger.onpointerup=trigger.onpointerleave=()=>clearTimeout(hold);
  trigger.oncontextmenu=ev=>ev.preventDefault();
}
function handleRailOutsidePointerDown(ev){
  const chrome=$('#chrome');
  if(!chrome||!chrome.classList.contains('rail-open'))return;
  const target=ev.target;
  if(target&&typeof target.closest==='function'&&target.closest('#chrome .tabs, #chrome .rail-trigger'))return;
  expandRail(false);
}
if(typeof document!=='undefined'&&typeof document.addEventListener==='function'){
  document.addEventListener('pointerdown',handleRailOutsidePointerDown,{capture:true,passive:true});
}
function dockSections(chrome,tabs,vertical){
  const current=tabs.find(([id])=>id===tab)||tabs[0];
  const nav=tabs.length?'<nav class="tabs glass" aria-label="主导航">'+tabs.map(([id,label,glyph])=>
    button(dockIcon(id,glyph)+'<span>'+e(label)+'</span>',()=>switchTab(id),'tab'+(tab===id?' active':''),label)).join('')+'</nav>':'';
  const currentIcon=current?dockIcon(current[0],current[2]):icon('user');
  if(!vertical)return {nav,currentIcon};
  const trigger=button(currentIcon,()=>expandRail(!chrome.classList.contains('rail-open')),'glass dock-circle rail-trigger','展开板块');
  return {nav,trigger};
}
function renderAlternateDock(chrome,tabs,t,style){
  const vertical=style==='vertical',solid=style==='solid',current=tabs.find(([id])=>id===tab)||tabs[0],last=tabs[tabs.length-1];
  const avatar=(isQQMode()?qqAccount.avatarUrl:isExtraMode()?extraAccount.avatarUrl:account?.avatarUrl)||prefs.avatarUrl;
  const key=JSON.stringify([style,tab,tabs,avatar,prefs.bottomBarIconWeight,!!prefs.miniPlayerTrackButtons,t?.id,t?.name,t?.artist,t?.cover,player.fm,player.styleRadio,selecting,picked.size]);
  if(chromeKey!==key){
    chromeKey=key;
    if(solid){
      const showNav=tabs.length>0&&tabs.some(([id])=>id!=='library');
      const nav=showNav?'<nav class="tabs" aria-label="主导航">'+tabs.map(([id,label,glyph])=>
        button(dockIcon(id,glyph)+'<span>'+e(label)+'</span>',()=>switchTab(id),'tab'+(tab===id?' active':''),label)).join('')+'</nav>':'';
      const mini=t?miniPlayerHTML(t).replace('<div class="mini glass"','<div class="mini"'):'';
      chrome.className='solid-dock'+((!mini&&!nav)?' is-empty':'');
      chrome.innerHTML=mini+nav;
      wireMiniSwipe(chrome.querySelector('.mini'));
      updateMiniPlayerProgress();
      if(miniLyricsActive()){updateSafariCaption();if(!lyricRAF)lyricRAF=requestAnimationFrame(lyricFrame);}
      syncPlayerEdge();
    }else{
      const compact=!vertical&&!!t&&chrome.classList.contains('compact-dock');
      const position=vertical?railPosition(chrome,'vertical-dock'):null;
      chrome.className=style+'-dock'+(compact?' compact-dock':'');
      const {nav,currentIcon,trigger}=dockSections(chrome,tabs,vertical);
      const mini=t?miniPlayerHTML(t):'';
      let html;
      if(vertical){
        html=nav+'<div class="dock-line">'+mini+trigger+'</div>';
      }else{
        const expand=t&&current?button(currentIcon,()=>setSafariCompact(false),'glass dock-circle safari-expand','展开板块'):'';
        const shortcut=t&&tabs.length>1?button(last[0]==='library'&&avatar?cover(avatar,'avatar-button-img'):dockIcon(last[0],last[2]),()=>{
          setSafariCompact(false);switchTab(last[0]);
        },'glass dock-circle safari-last',last[1]):'';
        html=(t?'<div class="dock-line">'+expand+mini+shortcut+'</div>':'')+nav;
      }
      chrome.innerHTML=html;
      if(vertical)wireRail(chrome.querySelector('.rail-trigger'),position);
      wireMiniSwipe(chrome.querySelector('.mini'));
      updateMiniPlayerProgress();
      if(miniLyricsActive()){updateSafariCaption();if(!lyricRAF)lyricRAF=requestAnimationFrame(lyricFrame);}
      safariScrollTarget=$('#page');safariLastTop=safariScrollTarget.scrollTop;safariTravel=0;
      syncPlayerEdge();
    }
  }
  const toggle=chrome.querySelector('.mini-toggle');
  if(toggle)toggle.innerHTML=icon(transportPlaying()?'pause':'play');
}
let miniSwipeTransition=null,miniVisibleCover=null;
function miniAdjacentTracks(){
  const q=Array.isArray(player.queue)?player.queue:[];
  const i=player.index|0;
  if(player.fm||player.styleRadio){
    const prev=player.radioPrev&&typeof player.radioPrev==='object'?player.radioPrev:null;
    return {prev,next:(i+1<q.length)?q[i+1]:null};
  }
  if(q.length<=1)return {prev:null,next:null};
  const order=queueDisplayOrder(player),at=order?order.indexOf(i):i;
  const adjacent=delta=>{const n=(at+delta+q.length)%q.length;return q[order?order[n]:n]||null;};
  const prev=adjacent(-1),next=adjacent(1);
  return {prev,next};
}
// 底栏会随歌曲重建，保留上一张已解码的图片，直到新图能显示。
function transitionMiniCover(mini){
  const image=mini.querySelector('.mini-cover'),old=miniVisibleCover;
  if(!image||image.tagName!=='IMG'){miniVisibleCover=null;return;}
  loadNow(image);
  if(old?.naturalWidth&&old.src===image.src){old.style.cssText='';image.replaceWith(old);return;}
  if(old?.naturalWidth){
    const box=image.parentElement;
    box.style.position='relative';
    old.style.cssText='position:absolute;inset:0;margin:auto;pointer-events:none';
    box.append(old);
  }
  const finish=ok=>{
    if(!image.isConnected)return;
    miniVisibleCover=ok?image:null;
    if(!old||old.parentElement!==image.parentElement)return;
    if(!ok||matchMedia('(prefers-reduced-motion: reduce)').matches){old.remove();return;}
    old.animate([{opacity:1},{opacity:0}],{duration:165,easing:'ease-out',fill:'forwards'})
      .onfinish=()=>old.remove();
  };
  image.decode().then(()=>finish(true),()=>finish(image.naturalWidth>0));
}
function wireMiniSwipe(mini){
  if(!mini||mini.dataset.swipeWired)return;
  mini.dataset.swipeWired='1';
  transitionMiniCover(mini);
  const info=mini.querySelector('.mini-info'),stage=info?.querySelector('.mini-swipe-stage');
  const prevEl=stage?.querySelector('.mini-swipe-prev'),nextEl=stage?.querySelector('.mini-swipe-next');
  if(!info||!stage||!prevEl||!nextEl)return;
  const reduced=matchMedia('(prefers-reduced-motion: reduce)').matches;
  let startX,startY,startAt,axis,dx,width,adj,offset=0,resetTimer,arrival;
  const fillPane=(el,tr)=>{
    el.innerHTML=tr?`<strong>${e(tr.name||'')}</strong><small>${e(tr.artist||'')}</small>`:'';
  };
  const transform=x=>'translate3d('+x+'px,0,0)';
  const pending=miniSwipeTransition,current=player.queue[player.index];
  if(pending&&pending.id===current?.id){
    miniSwipeTransition=null;
    const left=Math.max(0,1-(performance.now()-pending.at)/210);
    if(left>0&&!reduced){
      fillPane(pending.dir<0?prevEl:nextEl,pending.old);
      stage.classList.add('swiping');
      arrival=stage.animate([{transform:transform(pending.start*left*left)},{transform:transform(0)}],
        {duration:210*left,easing:'cubic-bezier(.25,.65,.35,1)'});
      arrival.onfinish=()=>stage.classList.remove('swiping');
    }
  }
  function reset(){
    stage.style.transition=reduced?'none':'transform .2s ease-out';
    stage.style.transform=transform(0);
    clearTimeout(resetTimer);
    resetTimer=setTimeout(()=>stage.classList.remove('swiping'),210);
  }
  mini.addEventListener('touchstart',ev=>{
    if(ev.touches.length!==1){axis=null;reset();return;}
    axis=null;
    if(ev.target.closest('.round,.mini-toggle,.mini-queue,[data-np-like]'))return;
    const t=ev.touches[0];
    startX=t.clientX;startY=t.clientY;startAt=performance.now();axis='pending';dx=0;
  },{passive:true});
  mini.addEventListener('touchmove',ev=>{
    if(!axis||ev.touches.length!==1)return;
    const t=ev.touches[0];
    dx=t.clientX-startX;
    const dy=t.clientY-startY;
    if(axis==='pending'){
      if(Math.max(Math.abs(dx),Math.abs(dy))<12)return;
      if(Math.abs(dx)<=Math.abs(dy)*1.25){axis=null;return;}
      axis='x';arrival?.cancel();clearTimeout(resetTimer);
      width=Math.max(80,info.clientWidth||140);adj=miniAdjacentTracks();
      fillPane(prevEl,adj.prev);fillPane(nextEl,adj.next);
      stage.classList.add('swiping');stage.style.transition='none';
    }
    if(ev.cancelable)ev.preventDefault();
    const isRadio=!!(player.fm||player.styleRadio);
    const hasTarget=dx>0?adj.prev:(adj.next||isRadio);
    offset=Math.sign(dx)*(hasTarget?Math.min(width,Math.abs(dx)):Math.min(24,Math.abs(dx)*0.22));
    stage.style.transform=transform(offset);
  },{passive:false});
  mini.addEventListener('touchend',ev=>{
    const horizontal=axis==='x';axis=null;
    if(!horizontal)return;
    // 只阻止这次拖动合成的 click，下一次轻点和所有按钮立即可用。
    if(ev.cancelable)ev.preventDefault();
    const speed=Math.abs(dx)/Math.max(1,performance.now()-startAt);
    const commit=Math.abs(dx)>=Math.min(56,Math.max(34,width*0.34))||(Math.abs(dx)>=18&&speed>.55);
    const isRadio=!!(player.fm||player.styleRadio);
    if(!commit||!dx||(dx>0&&!adj.prev)||(dx<0&&!adj.next&&!isRadio)){reset();return;}
    const target=dx<0?adj.next:adj.prev,dir=Math.sign(dx);
    const action=dx<0?'next':'previous';
    if(target&&!reduced){
      // 先平滑滑完当前动画（避免切歌导致 DOM 重建打断动画掉帧），再触发实际切歌。
      stage.style.transition='transform .18s cubic-bezier(.22,.68,.36,1)';
      stage.style.transform=transform(dir*width);
      clearTimeout(resetTimer);
      resetTimer=setTimeout(()=>{
        miniSwipeTransition=null;
        void control(action).catch(()=>{if(stage.isConnected)reset();});
      },170);
    }else{
      reset();
      void control(action).catch(()=>{if(stage.isConnected)reset();});
    }
  },{passive:false});
  mini.addEventListener('touchcancel',()=>{if(axis==='x')reset();axis=null;},{passive:true});
}
let miniProgressTrackKey='';
function updateMiniPlayerProgress(immediate=false){
  const el=document.querySelector('#chrome .mini-progress');
  if(!el)return;
  const t=player.queue&&player.queue[player.index];
  const dur=Number(player.duration||t?.duration||0);
  if(!prefs.miniPlayerProgress||!t||dur<=0){
    miniProgressTrackKey='';
    el.hidden=true;
    el.style.transform='scaleX(0)';
    return;
  }
  const key=String(t.id??'');
  const switched=immediate||key!==miniProgressTrackKey;
  miniProgressTrackKey=key;
  const pos=Math.max(0,Number(player.position||0));
  const ratio=Math.min(1,Math.max(0,pos/dur));
  if(switched){
    el.style.transition='none';
    el.hidden=ratio<=0.0005;
    el.style.transform=`scaleX(${ratio.toFixed(4)})`;
    void el.offsetWidth;
    el.style.transition='';
    return;
  }
  el.hidden=ratio<=0.0005;
  el.style.transform=`scaleX(${ratio.toFixed(4)})`;
}
function miniPlayerHTML(t){const liked=isTrackLiked(t),showSkip=!!prefs.miniPlayerTrackButtons;return `<div class="mini glass" ${bind(()=>openNowPlaying())}><div class="mini-progress" aria-hidden="true" hidden></div>${button(cover(t.cover,'mini-cover'),()=>openNowPlaying(),'','打开正在播放')}${button(`<span class="mini-swipe-stage"><span class="mini-swipe-pane mini-swipe-prev" aria-hidden="true"></span><span class="mini-swipe-pane mini-swipe-cur"><strong>${e(t.name)}</strong><small>${e(t.artist)}</small></span><span class="mini-swipe-pane mini-swipe-next" aria-hidden="true"></span></span>`,()=>openNowPlaying(),'mini-info','打开正在播放')}${showSkip?((player.fm||player.styleRadio)?round(liked?'heartFill':'heart',()=>likeTrack(player.queue[player.index]||t),liked?'取消收藏':'收藏',liked?'accent':'').replace('<button ','<button data-np-like="1" '):round('previous',()=>control('previous'),'上一首')):''}${round(transportPlaying()?'pause':'play',()=>control('toggle'),'播放或暂停','mini-toggle')}${showSkip?round('next',()=>control('next'),'下一首'):''}${round('queue',openQueue,'播放列表','mini-queue')}</div>`;}
let dualSupported=false;
const deckSong=d=>d?.track||d?.queue?.[d.index];
function orderedDecks(){
  return player.deck===player.mainDeck?[player,player.peer]:[player.peer,player];
}
async function changeDeck(options){
  if(!dualSupported){toast('双播放器需要更新 Android 安装包');return false;}
  const snapshot=await native('dualPlayer',options);
  if(!snapshot||!Array.isArray(snapshot.queue))throw new Error('播放器切换失败');
  window.dispatchEvent(new CustomEvent('playback',{detail:snapshot}));
  return true;
}
async function selectDeck(slot){
  if(slot===player.deck)return true;
  ++playbackIntent;
  return changeDeck({focus:slot});
}
async function deckAction(slot,action){
  if(!await selectDeck(slot))return;
  if(!deckSong(player)){toast('已选中'+(slot===player.mainDeck?'主':'副')+'播放器，请选择歌曲');return;}
  if(action==='open')openNowPlaying();
  else if(action==='queue')openQueue();
  else {pauseRequested=false;playbackRequestUntil=0;await native('control',{action,deck:slot});}
}
async function playOnDeck(slot,tracks,start=0){
  if(!await selectDeck(slot))return;
  await play(tracks,start);
}
function playlistDeckActions(tracks){
  if(!player.dual||!tracks?.length)return [];
  return orderedDecks().map((d,i)=>['使用'+(i?'副':'主')+'播放器播放','play',()=>playOnDeck(d.deck,tracks)]);
}
function openDeckLevels(){
  const pair=orderedDecks();
  const levels=pair.map(d=>Math.round(100*(d.level??1)));
  const balance=()=>levels[0]+levels[1]?Math.round(100*levels[1]/(levels[0]+levels[1])):50;
  const row=(label,i,value)=>`<label class="deck-level">${label}<input type="range" min="0" max="100" data-level="${i}" value="${value}"><output>${value}%</output></label>`;
  showOverlay('dualLevels',row('主播放器',0,levels[0])+row('副播放器',1,levels[1])+row('平衡 · 左主右副',2,balance())+
    button('互换主副播放器',async()=>{await changeDeck({swap:true});closeOverlay();},'muted-button'),{title:'双播放器音量',compact:true});
  const inputs=[...document.querySelectorAll('#overlay .deck-level input')];
  inputs.forEach((el,i)=>el.oninput=()=>{
    const n=Number(el.value);
    if(i<2)levels[i]=n;
    else{
      const peak=Math.max(...levels),gain=peak/Math.max(n,100-n);
      levels[0]=Math.round(gain*(100-n));levels[1]=Math.round(gain*n);
    }
    pair.forEach((d,j)=>{
      d.level=levels[j]/100;
      window.KumoneNative.deckVolume(d.deck,d.level);
    });
    inputs.forEach((input,j)=>{
      const value=j<2?levels[j]:i===2?n:balance();
      input.value=String(value);input.nextElementSibling.textContent=value+'%';
    });
  });
}
function deckBarRow(d,i){
  const t=deckSong(d),role=i?'副':'主',active=player.deck===d.deck;
  const info=cover(t?.cover||t?.coverUrl,'deck-art')+`<span class="deck-copy"><strong>${e(t?.name||role+'播放器')}</strong><small><b>${role}</b> ${e(t?.artist||'点此选择歌单')}</small><i><em data-deck-progress="${d.deck}"></em></i></span>`;
  return `<div class="deck-row glass${active?' chosen':''}">`+
    button(info,()=>deckAction(d.deck,'open'),'deck-info',role+'播放器')+
    round(d.deckPlaying?'pause':'play',()=>deckAction(d.deck,'toggle'),role+(d.deckPlaying?'暂停':'播放'))+
    round('next',()=>deckAction(d.deck,'next'),role+'下一首')+'</div>';
}
function renderDualDock(chrome,tabs){
  const pair=orderedDecks(),loaded=pair.filter(deckSong),pause=loaded.length>0&&loaded.every(d=>d.deckPlaying);
  const key=JSON.stringify(['dual',player.deck,prefs.bottomBarIconWeight,tab,tabs,selecting,picked.size,renderID,
    pair.map(d=>{const t=deckSong(d);return [d.deck,d.deckPlaying,t?.id,t?.name,t?.artist,t?.cover,t?.coverUrl];})]);
  if(chromeKey!==key){
    chromeKey=key;
    const {nav,trigger}=dockSections(chrome,tabs,true);
    const position=railPosition(chrome,'dual-dock');
    chrome.className='dual-dock';
    chrome.innerHTML=nav+deckBarRow(pair[0],0)+trigger+
      deckBarRow(pair[1],1)+round(pause?'pause':'play',()=>{pauseRequested=false;playbackRequestUntil=0;return loaded.length?native('control',{action:'both'}):toast('请先选择歌曲');},pause?'全部暂停':'全部播放','deck-side deck-both');
    wireRail(chrome.querySelector('.rail-trigger'),position);
    chrome.querySelectorAll('.deck-info').forEach((info,i)=>{
      let timer;
      info.onpointerdown=()=>{timer=setTimeout(()=>{if(info.isConnected&&!pressMoved){pressMoved=true;void deckAction(pair[i].deck,'queue').catch(errorToast);}},480);};
      info.onpointercancel=info.onpointerup=info.onpointerleave=()=>clearTimeout(timer);
      info.oncontextmenu=ev=>ev.preventDefault();
    });
    const both=chrome.querySelector('.deck-both');
    let hold;
    both.onpointerdown=()=>{hold=setTimeout(()=>{if(both.isConnected&&!pressMoved){pressMoved=true;openDeckLevels();}},480);};
    both.onpointercancel=both.onpointerup=both.onpointerleave=()=>clearTimeout(hold);
    both.oncontextmenu=ev=>ev.preventDefault();
    syncPlayerEdge();
  }
  for(const d of pair){
    const bar=chrome.querySelector('[data-deck-progress="'+d.deck+'"]');
    const ratio=Math.min(1,Math.max(0,(d.position||0)/(d.duration||deckSong(d)?.duration||1)));
    if(bar)bar.style.transform='scaleX('+ratio+')';
  }
}

function renderChrome(){
  syncPlatformTheme();
  const t=player.queue[player.index], tabs=navigationTabs(prefs,isExtraMode()?'探索':'精选'), chrome=$('#chrome');
  const style=bottomStyle();
  lyricsBar=style==='lyrics';
  const lyricSlot=lyricsBar&&!!t;
  const showNavigation=tabs.length>0&&(lyricsBar||tabs.some(([id])=>id!=='library'));
  const hasBar=lyricSlot||showNavigation;
  // 私聊页独占整屏：底栏（迷你播放条 + 导航）一起收起来。
  const inChat=route.kind==='chat';
  document.body.classList.toggle('chrome-hidden',inChat);
  document.body.classList.toggle('dual-playing',!!player.dual);
  document.body.classList.toggle('solid-dock-active',!inChat&&!player.dual&&style==='solid');
  if(style!=='safari'||inChat||!t){safariScrollTarget=null;safariCaptionPlan=null;}
  if(inChat){chrome.classList.remove('rail-open','rail-enter');if(chrome.innerHTML){chrome.innerHTML='';chromeKey='';}return;}
  $('#page').classList.toggle('library-only',!showNavigation);
  if(player.dual&&player.peer){$('#page').classList.toggle('has-track',!!t);renderDualDock(chrome,tabs);return;}
  if(style==='safari'||style==='vertical'||style==='solid'){
    $('#page').classList.toggle('has-track',!!t);
    renderAlternateDock(chrome,tabs,t,style);
    if(style==='safari'&&t&&chrome.classList.contains('compact-dock')){
      updateSafariCaption();
      if(!lyricRAF)lyricRAF=requestAnimationFrame(lyricFrame);
    }
    return;
  }
  if(chrome.matches('.dual-dock,.safari-dock,.vertical-dock,.solid-dock')){chrome.className='';chromeKey='';}
  const key=`${t?t.id:'-'}|${prefs.bottomBarIconWeight==='bold'?'bold':'thin'}|${prefs.miniPlayerTrackButtons?1:0}|${tabs.length}|${tabs.map(x=>x[0]).join('')}|${lyricsBar?1:0}${tabsExpanded?1:0}|${player.fm?1:0}${player.styleRadio?1:0}|${selecting?1:0}${picked.size}|${(account?.avatarUrl||prefs.avatarUrl)?'a':'u'}`;
  if(!t)tabsExpanded=false;
  if(key!==chromeKey){chromeKey=key;chrome.innerHTML=(t?miniPlayerHTML(t):'')+`<div class="bar-row${lyricsBar&&t?' has-lyric':''}${lyricsBar&&t&&tabsExpanded&&tabs.length>=4?' lyric-as-word':''}">`+(t&&lyricsBar?(tabsExpanded&&tabs.length>=4?button('<span class="lyric-glyph">词</span>',()=>toggleNav(false),'round lyric-collapsed glass','展开歌词'):`<div class="lyric-row"><div class="lyric-bar glass"><div class="lyric-viewport"><div class="lyric-track"></div></div></div></div>`):'')+(showNavigation?(lyricsBar&&t&&!tabsExpanded?button((tabs.length===1&&tabs[0][0]!=='library')?`<span class="avatar-button-icon">${dockIcon(tabs[0][0],tabs[0][2],true)}</span>`:(account?.avatarUrl||prefs.avatarUrl?cover(account?.avatarUrl||prefs.avatarUrl,'avatar-button-img'):`<span class="avatar-button-icon">${icon('user')}</span>`),()=>toggleNav(true),'avatar-button glass','展开导航'):`<div class="tab-row"><nav class="tabs glass" aria-label="主导航" style="--tab-count:${tabs.length}">${tabs.map(([key,label,name])=>button(dockIcon(key,name)+`<span>${label}</span>`,()=>switchTab(key),`tab ${tab===key?'active':''}`,label)).join('')}</nav></div>`):'')+`</div>`;wireMiniSwipe(chrome.querySelector('.mini'));updateMiniPlayerProgress();if(miniLyricsActive()){updateSafariCaption();if(!lyricRAF)lyricRAF=requestAnimationFrame(lyricFrame);}}
  const toggle=chrome.querySelector('.mini-toggle');
  if(toggle)toggle.innerHTML=icon(transportPlaying()?'pause':'play');
  chrome.querySelectorAll('.tab').forEach((b,i)=>b.classList.toggle('active',tabs[i][0]===tab));
  chrome.classList.toggle('detail',history.length>0);
  chrome.classList.toggle('has-bar',hasBar);
  chrome.classList.toggle('lyrics-open',lyricSlot);
  chrome.classList.toggle('player-only',!!t&&!hasBar);
  chrome.classList.toggle('nav-expanded',!!(lyricsBar&&t)&&tabsExpanded);
  const bar=chrome.querySelector('.lyric-bar');
  if(bar&&!bar.dataset.wired){bar.dataset.wired='1';bar.addEventListener('click',()=>{if(!lyricsBar||!tabsExpanded)return;toggleNav(false);});}
  if(lyricsBar)updateLyricBar();
  // 底栏歌词的逐字擦亮只在 lyricFrame 里跑；这个循环之前只有「手动切歌词」和「漫游」会启动，
  // 冷启动时 lyricsBar 默认为真却没人拉起循环，于是 --progress 永远不写、擦亮整段失效。
  if(lyricsBar&&!lyricRAF)lyricRAF=requestAnimationFrame(lyricFrame);
  layoutLandscapeDock();
  $('#page').classList.toggle('has-track',!!t);
  syncPlayerEdge();
}
async function control(action,args={}){
  let wire=action;
  // 暂停键跟随播放意图：切歌缓冲时原生isPlaying为false，但用户并未暂停。
  if(action==='toggle'&&PlaybackLive){
    if(transportPlaying()){wire='pause';setTransportWanted(false,900);}
    else setTransportWanted(true,1800);
  }else if(['next','previous','play'].includes(action)&&PlaybackLive){
    setTransportWanted(true,2200);
  }
  if(['toggle','next','previous','pause','radioTrash','play'].includes(action))playbackIntent++;
  if(!PlaybackLive&&player.styleRadio&&['toggle','next','previous'].includes(action)){
    await native('control',{action:'resumeStyle',advance:action==='next',deck:player.deck??0});
    PlaybackLive=true;return;
  }
  if(action==='toggle'&&!player.dual&&!player.fm&&!player.styleRadio&&!PlaybackLive&&player.queue.length){await native('control',{action:'queue',queue:player.queue,index:player.index,mode:player.mode,value:player.repeatPassesLeft||0});PlaybackLive=true;return;}
  await native('control',{action:wire,...args});
}
let PlaybackLive=false,playbackRequestUntil=0,pauseRequested=false,lastPauseSentAt=0,loginGeneration=0,sessionGeneration=0,playbackIntent=0;
function transportPlaying(){return !!(player.wantsPlaying??player.playing);}
function setTransportWanted(wanted,holdMs=0){
  player.wantsPlaying=!!wanted;
  pauseRequested=!wanted;
  if(pauseRequested)lastPauseSentAt=Date.now();
  playbackRequestUntil=Date.now()+(holdMs||900);
  syncTransportChrome();
}
function syncTransportChrome(){
  const active=transportPlaying(),glyph=icon(active?'pause':'play'),label=active?'暂停':'播放';
  document.querySelectorAll('.mini-toggle').forEach(b=>{b.innerHTML=glyph;});
  document.querySelectorAll('.play-main').forEach(b=>{b.innerHTML=glyph;b.setAttribute('aria-label',label);});
  document.querySelectorAll('.np-cover,.np-am-art-btn').forEach(b=>b.classList.toggle('paused',!active));
  if(overlayKind==='nowPlaying')updateFlow(active);
}
const accountOwner=()=>loggedIn?Number(account?.userId)||null:null;
let hasUnreadMessages=false,unreadRequest=0;
function setUnreadMessages(value){
  hasUnreadMessages=!!value;
  const entry=document.querySelector('#page .message-entry');
  if(entry){entry.classList.toggle('has-unread',hasUnreadMessages);entry.setAttribute('aria-label',hasUnreadMessages?'私信，有未读消息':'私信');}
}
async function refreshUnreadMessages(){
  const session=sessionGeneration,request=++unreadRequest;
  const owner=accountOwner();
  if(!owner){setUnreadMessages(false);return;}
  try{
    let offset=0;
    while(true){
      // shortcut: stop after 5,000 conversations; use a server unread total when available.
      if(offset>=5000)throw new Error('unread scan limit');
      const result=await api('/msg/private/users',{offset,limit:50,total:true});
      if(request!==unreadRequest||session!==sessionGeneration||owner!==accountOwner())return;
      const conversations=Array.isArray(result.msgs)?result.msgs:[];
      if(conversations.some(c=>Number(c?.newMsgCount)>0)){setUnreadMessages(true);return;}
      if(conversations.length!==50||result.more===false){setUnreadMessages(false);return;}
      offset+=conversations.length;
    }
  }catch{}
}
setInterval(()=>{if(!document.hidden)void refreshUnreadMessages();},30000);
document.addEventListener('visibilitychange',()=>{if(!document.hidden)void refreshUnreadMessages();});
function resetAccountSession(signedIn){
  sessionGeneration++;playbackIntent++;renderID++;unreadRequest++;searchPlatform='';setUnreadMessages(false);
  loggedIn=signedIn;account=null;liked.clear();likeTargets.clear();playlists=[];cache.clear();albumFavorites.clear();
  for(const key of Object.keys(hotMetaCache))delete hotMetaCache[key];
  for(const key of Object.keys(hotSearchCache))delete hotSearchCache[key];
  invalidateTabViews(); // 换账号后三个板块的内容都变了，缓存必须作废
}
const fromRecommendations=()=>route.kind==='home'||route.fromRecommendation===true;
const followsCurrentOfficial=()=>(fromRecommendations()&&(!route.platform||route.platform===activePlatform()))||route.createdPlaylist===true;
function markCurrentOfficial(track,preferred=followsCurrentOfficial()){
  const copy={...track};
  if(preferred)copy.preferActiveOfficial=true;
  else delete copy.preferActiveOfficial;
  return copy;
}
// 只在替换整条队列时换来源。插播、队列内选歌和移除歌曲仍沿用原歌单。
const queueOrigins=new Map();
let queueFocusRoute=null;
function playlistQueueOrigin(items){
  if(items!==listTracks||!detail||detail.kind!==route.kind)return null;
  return queueOriginForRoute(route,detail.name||route.name);
}
function queueOriginForRoute(route,name){
  if(!['playlist','localPlaylist'].includes(route.kind))return null;
  const local=route.kind==='localPlaylist',platform=route.platform||activePlatform();
  if(!name||route.id==null)return null;
  const target={...route};
  if(!local)target.platform=platform;
  return {target,label:'（'+(local?'本地聚合':platformFullName(platform))+'：'+name+'）'};
}
function queueSourceButton(){
  const origin=queueOrigins.get(player.deck??0);
  if(!origin||player.fm||!player.queue.length)return '';
  return button(e(origin.label),()=>openQueueSource(origin),'queue-source',origin.label);
}
async function openQueueSource(origin){
  closePlayPanel();
  if(overlayKind)closeOverlay(true);
  const next={...origin.target};
  const same=route.kind===next.kind&&String(route.id)===String(next.id)&&
    (route.platform||activePlatform())===(next.platform||activePlatform())&&
    !!route.isToplist===!!next.isToplist&&route.accountUin===next.accountUin;
  if(selecting){selecting=false;picked.clear();}
  ++pendingNavigateToken;
  pendingNavigateKey='';
  clearPreloadingCard();
  if(!same)history.push({route,scroll:$('#page').scrollTop});
  route=next;
  queueFocusRoute=next;
  const task=render(),ticket=renderID;
  try{await task;}
  finally{
    if(queueFocusRoute===next){
      queueFocusRoute=null;
      requestAnimationFrame(()=>{if(route===next&&ticket===renderID)locateQueueSource();});
    }
  }
}
function locateQueueSource(){
  const page=$('#page'),current=player.queue[player.index];
  const index=current?listTracks.findIndex(t=>String(t.id)===String(current.id)&&trackOriginPlatform(t)===trackOriginPlatform(current)):-1;
  const input=$('#playlist-search input');
  if(input?.value){input.value='';filterPlaylist('');}
  if(coverFlowController&&page.querySelector('.collection-gradient.has-cover-flow.cf-landscape')){
    const target=listTracks[Math.max(0,index)];
    if(target&&coverFlowController.focusId(target.id))return index>=0;
  }
  if(index>=0){
    const row=page.querySelectorAll('.playlist-track')[index];
    if(row){row.scrollIntoView({block:'center',behavior:'instant'});return true;}
  }
  page.scrollTop=0;
  page.querySelectorAll('.collection-list,.playlist-col').forEach(el=>el.scrollTop=0);
  return false;
}
async function play(items,index=0,intent=++playbackIntent,{preferCurrentOfficial=followsCurrentOfficial(),playlistOrigin}={}){
  if(intent!==playbackIntent)return false;
  const q=uniqueTracks(items).map(t=>items===player.queue?t:markCurrentOfficial(t,preferCurrentOfficial));
  if(!q.length){toast('暂无可播放歌曲');return false;}
  const deck=player.deck??0,origin=playlistOrigin??(items===player.queue?queueOrigins.get(deck):playlistQueueOrigin(items));
  await native('control',{action:'queue',queue:q,index:Math.min(index,q.length-1),mode:player.repeatPassesLeft>0?'list':player.mode});
  if(intent===playbackIntent){
    if(origin)queueOrigins.set(deck,origin);
    else queueOrigins.delete(deck);
  }
  PlaybackLive=true;
  return intent===playbackIntent;
}
let pendingNavigateToken=0,preloadingCardEl=null,lastClickedCard=null;
function clearPreloadingCard(){
  if(preloadingCardEl){preloadingCardEl.classList.remove('card-preloading');preloadingCardEl=null;}
}
function warmImageUrl(url){
  if(!url)return Promise.resolve();
  return new Promise(resolve=>{
    const img=new Image();
    const done=()=>resolve();
    img.onload=done;img.onerror=done;
    img.src=url;
  });
}
async function preloadTargetIfNeeded(next){
  if(navigator.onLine===false)return false;
  if(next.kind==='album'){
    const targetPlatform=next.platform||(next.mid?'qq':'netease');
    if(!next.id&&!next.mid&&(targetPlatform==='netease'||!next.name))return false;
    const key=JSON.stringify(['entity',targetPlatform,'album',next.mid||next.id||[next.name,next.by]]);
    if(cache.has(key))return false;
    await Promise.race([
      (async()=>{
        const data=await loadEntity(next,targetPlatform).catch(()=>null);
        if(data){
          cache.set(key,data);
          const pic=data.album?.picUrl||data.album?.coverImgUrl||next.coverUrl||'';
          if(pic)await warmImageUrl(pic);
        }
      })(),
      new Promise(r=>setTimeout(r,1500))
    ]);
    return true;
  }
  if(next.kind==='playlist'){
    const id=next.id,targetPlatform=next.platform||activePlatform(),isExtra=['kugou','qishui','bodian','spotify','applemusic'].includes(targetPlatform),isQQ=targetPlatform==='qq',isToplist=!!next.isToplist;
    const recommended=!!next.platform&&(next.fromRecommendation===true||route.kind==='explore'||history.some(x=>x.route.kind==='explore'));
    const qqPublicRead=next.publicRead===true||recommended;
    const sourceAccount=recommended?homeAccountSlot(targetPlatform):null;
    const qqUin=next.accountUin||(isQQ&&recommended&&targetPlatform!==activePlatform()?String(sourceAccount?.id||sourceAccount?.uin||''):'');
    const sourceScope=String(sourceAccount?.id||sourceAccount?.accountId||sourceAccount?.uin||'guest');
    const baseKey=(isExtra?('extra-playlist-'+targetPlatform+'-'):(isQQ?(isToplist?'qq-top-':'qq-playlist-'):'playlist-'))+id;
    const key=recommended?`recommend-playlist:${targetPlatform}:${sourceScope}:${baseKey}`:baseKey;
    const diskKey=recommended?key:(isExtra?`extraPlaylistCache:${targetPlatform}:${extraOwnerId()||'0'}:${id}`:(isQQ?`qqPlaylistCache:${qqAccount.uin||'0'}:${isToplist?'top-':''}${id}`:''));
    const storeKey=recommended||isToplist||qqUin||next.isRadio?'':playlistSnapshotKey(targetPlatform,id);
    if(cache.has(key)||(diskKey&&read(diskKey,undefined)))return false;
    await Promise.race([
      (async()=>{
        if(storeKey){
          const saved=await librarySnapshot(storeKey).catch(()=>null);
          if(saved?.playlist){
            cache.set(key,saved);
            const pic=saved.playlist.coverImgUrl||saved.playlist.coverUrl||next.coverUrl||'';
            if(pic)await warmImageUrl(pic);
            return;
          }
        }
        const isRadio=isExtra&&next.isRadio===true;
        const fresh=isExtra
          ?{playlist:await native(isRadio?'extraQishuiRadioTracks':'extraPlaylistDetail',isRadio?{id:String(id)}:{id:String(id),isToplist,listId:next.listId||'',specialId:next.specialId||'',sourceType:next.sourceType||0,platform:targetPlatform})}
          :(isQQ
            ?await native(isToplist?'qqToplistDetail':'qqPlaylistDetail',{id:String(id),accountUin:qqUin,publicRead:qqPublicRead})
            :(recommended?await loadRecommendedNeteasePlaylist(id,undefined):await loadPlaylist(id,undefined)));
        if(fresh?.playlist){
          const pl=fresh.playlist;
          if(isExtra){
            if((!pl.name||pl.name==='歌单')&&next.name)pl.name=next.name;
            if(!pl.coverImgUrl&&!pl.coverUrl&&next.coverUrl)pl.coverImgUrl=pl.coverUrl=next.coverUrl;
            if(!pl.coverImgUrl&&pl.coverUrl)pl.coverImgUrl=pl.coverUrl;
            if(!pl.playCount&&next.playCount)pl.playCount=next.playCount;
            if(!pl.creator&&targetPlatform)pl.creator={nickname:platformFullName(targetPlatform)};
          }
          cache.set(key,fresh);
          const pic=pl.coverImgUrl||pl.coverUrl||next.coverUrl||'';
          if(pic)await warmImageUrl(pic);
        }
      })().catch(()=>{}),
      new Promise(r=>setTimeout(r,1500))
    ]);
    return true;
  }
  return false;
}
let pendingNavigateKey='',lastNavigatedKey='',lastNavigatedAt=0;
function routeIdentityKey(r){
  if(!r)return '';
  return [r.kind||'',r.id??'',r.mid??'',r.platform||'',r.section||'',r.isToplist?'1':'0',r.name||''].join('|');
}
function navigate(next,opts={}){
  if(selecting){selecting=false;picked.clear();}
  if(fromRecommendations()&&next.kind!=='search')next.fromRecommendation=true;
  const replace=opts?.replace===true;
  const nextKey=routeIdentityKey(next);
  // 连点保护：当前已在目标页、正在预加载同一目标、或刚进入同一目标，忽略重复点击。
  if(nextKey&&nextKey===routeIdentityKey(route))return;
  if(nextKey&&pendingNavigateKey===nextKey)return;
  if(nextKey&&lastNavigatedKey===nextKey&&performance.now()-lastNavigatedAt<800)return;
  const commit=()=>{
    clearPreloadingCard();
    pendingNavigateKey='';
    if(nextKey&&nextKey===routeIdentityKey(route))return;
    lastNavigatedKey=nextKey;
    lastNavigatedAt=performance.now();
    if(!replace)history.push({route,scroll:$('#page').scrollTop});
    route=next;
    render().then(()=>{if(replace&&route===next)$('#page').scrollTop=0;});
  };
  if(next.kind==='playlist'||next.kind==='album'){
    const token=++pendingNavigateToken;
    const originRoute=route,originSession=sessionGeneration;
    const cardEl=lastClickedCard&&lastClickedCard.isConnected?lastClickedCard:null;
    clearPreloadingCard();
    // 先判断是否已缓存；未命中缓存时在当前页播放卡片呼吸动画并预加载后再进入。
    const targetPlatform=next.platform||(next.kind==='album'?(next.mid?'qq':'netease'):activePlatform());
    const alreadyCached=next.kind==='album'
      ?cache.has(JSON.stringify(['entity',targetPlatform,'album',next.mid||next.id||[next.name,next.by]]))
      :(()=>{
        const id=next.id,isExtra=['kugou','qishui','bodian','spotify','applemusic'].includes(targetPlatform),isQQ=targetPlatform==='qq',isToplist=!!next.isToplist;
        const recommended=!!next.platform&&(next.fromRecommendation===true||route.kind==='explore'||history.some(x=>x.route.kind==='explore'));
        const sourceAccount=recommended?homeAccountSlot(targetPlatform):null;
        const sourceScope=String(sourceAccount?.id||sourceAccount?.accountId||sourceAccount?.uin||'guest');
        const baseKey=(isExtra?('extra-playlist-'+targetPlatform+'-'):(isQQ?(isToplist?'qq-top-':'qq-playlist-'):'playlist-'))+id;
        const key=recommended?`recommend-playlist:${targetPlatform}:${sourceScope}:${baseKey}`:baseKey;
        const diskKey=recommended?key:(isExtra?`extraPlaylistCache:${targetPlatform}:${extraOwnerId()||'0'}:${id}`:(isQQ?`qqPlaylistCache:${qqAccount.uin||'0'}:${isToplist?'top-':''}${id}`:''));
        return cache.has(key)||!!(diskKey&&read(diskKey,undefined));
      })();
    if(!alreadyCached&&navigator.onLine!==false){
      pendingNavigateKey=nextKey;
      const breatheStartedAt=cardEl?performance.now():0;
      if(cardEl){preloadingCardEl=cardEl;cardEl.classList.add('card-preloading');}
      void (async()=>{
        try{await preloadTargetIfNeeded(next);}finally{
          if(breatheStartedAt&&token===pendingNavigateToken&&sessionGeneration===originSession&&route===originRoute){
            // 若已触发封面呼吸动画，等待本轮呼吸到达最大位（最小→最大为一循环）后再进入。
            const elapsed=Math.max(0,performance.now()-breatheStartedAt);
            const firstPeak=140+560,fullCycle=560*2;
            const remaining=elapsed<=firstPeak
              ?(firstPeak-elapsed)
              :Math.max(0,firstPeak+Math.ceil((elapsed-firstPeak)/fullCycle)*fullCycle-elapsed);
            if(remaining>10)await new Promise(r=>setTimeout(r,Math.round(remaining)));
          }
          if(token!==pendingNavigateToken||sessionGeneration!==originSession||route!==originRoute){
            if(pendingNavigateKey===nextKey)pendingNavigateKey='';
            if(preloadingCardEl===cardEl)clearPreloadingCard();
            return;
          }
          commit();
        }
      })();
      return;
    }
  }
  ++pendingNavigateToken;
  pendingNavigateKey='';
  commit();
}
function back(){++pendingNavigateToken;pendingNavigateKey='';clearPreloadingCard();if(overlayKind){closeOverlay();return;}if(selecting){selecting=false;picked.clear();}const previous=history.pop();if(previous){route=previous.route;render().then(()=>{if(route===previous.route)$('#page').scrollTop=previous.scroll;});}else switchTab('home');}
// 板块视图缓存：推荐/精选/我的 来回切换时复用上一次的 DOM 与滚动位置，
// 不再每次都 loading + 重新请求（TTL 内不刷新，超过 TTL 才真的重新拉）。
const TAB_VIEW_TTL=30*60*1000;
const tabViewCache=new Map();
const CACHEABLE_TABS=['home','explore','library'];
function markTabViewStale(kind){const v=tabViewCache.get(kind);if(v)v.at=0;}
function cacheTabView(kind,page){
  // Avoid serializing long song lists and search results that never enter the cache.
  if(!CACHEABLE_TABS.includes(kind)||!page.hasChildNodes())return;
  // 骨架屏或空状态/失败兜底页绝不能写入缓存，否则切回页面时会被 10 分钟 TTL 原样还原并跳过请求
  if(page.querySelector('.skeleton,.empty'))return;
  const scrollTop=page.scrollTop,html=page.innerHTML;
  // 连带把这段 HTML 里引用到的回调一起存下来：离开后 pruneCallbacks 会把它们删掉，
  // 只还原 DOM 不还原回调，回来的页面就会「点不动」。
  const bindings=[];
  for(const m of html.matchAll(/data-(?:call|change)="(\d+)"/g)){
    const fn=callbacks.get(m[1]);
    if(fn)bindings.push([m[1],fn]);
  }
  tabViewCache.set(kind,{html,scrollTop:scrollTop||0,at:Date.now(),bindings});
}
// 失效只标脏、不清空：切回该板块时先显示旧快照再后台换新，避免「切一下整页刷」。
function invalidateTabViews(){for(const view of tabViewCache.values())view.at=0;}
// 主动刷新（重试、下拉、切账号后）要绕过缓存，否则会原样还原旧 DOM。
function refreshTabView(){tabViewCache.delete(route.kind);return render();}
function dockIcon(key,name,collapsed=false){
  if(prefs.bottomBarIconWeight!=='bold'){
    if(collapsed)return icon(name);
    return icon(key==='library'?'navUser':name,(key==='search'||key==='fm')?'nav-line':'');
  }
  const glyph={
    home:'<path fill-rule="evenodd" d="M2 10 12 2l5 4V4h2v4l3 2-1.3 1.6L12 4.7l-8.7 6.9ZM4.5 12 12 6l7.5 6v9h-15Zm5.5 7h4v-5h-4Z"/>',
    explore:'<rect x="2" y="2" width="9" height="9" rx="2"/><rect x="13" y="2" width="9" height="9" rx="2"/><rect x="2" y="13" width="9" height="9" rx="2"/><rect x="13" y="13" width="9" height="9" rx="2"/>',
    fm:'<path fill-rule="evenodd" d="M23 12a11 11 0 1 1-22 0 11 11 0 0 1 22 0ZM9 9q2 3 0 6l1.4 1q2.6-4 0-8Zm3-2q3.5 5 0 10l1.4 1q4.2-6 0-12Zm3-2q5 7 0 14l1.4 1q5.7-8 0-16Z"/>',
    library:'<path fill-rule="evenodd" d="M23 12a11 11 0 1 1-22 0 11 11 0 1 1 22 0ZM16 9a4 4 0 1 0-8 0 4 4 0 1 0 8 0ZM5 18q7 7 14 0c-1-5-13-5-14 0Z"/>',
    search:'<path fill-rule="evenodd" d="M19 10.5a8.5 8.5 0 1 1-17 0 8.5 8.5 0 1 1 17 0Zm-2.2 0a6.3 6.3 0 1 0-12.6 0 6.3 6.3 0 1 0 12.6 0Z"/><path d="m15 17 2-2 5.5 5.5-2 2Z"/>'
  };
  return '<svg viewBox="0 0 24 24" aria-hidden="true" style="fill:currentColor;stroke:none">'+glyph[key]+'</svg>';
}
let tabSlide;
function clearTabSlide(){
  if(!tabSlide)return;
  const current=tabSlide;
  tabSlide=null;
  try{current.enterAnim?.cancel();}catch{}
  try{current.exitAnim?.cancel();}catch{}
  current.exit?.remove();
  current.page?.classList.remove('tab-sliding');
}
function switchTab(next){
  pendingNavigateKey='';
  if(next==='search')pendingSearchAutoFocus=true;
  const order=navigationTabs(prefs).map(([key])=>key);
  const from=order.indexOf(tab),to=order.indexOf(next);
  const change=()=>activateTab(next);
  clearTabSlide();
  if(from<0||to<0||from===to||matchMedia('(prefers-reduced-motion: reduce)').matches)return change();
  const page=$('#page'),direction=to>from?1:-1;
  // 用真实 DOM 退场快照替代 document.startViewTransition：
  // View Transition 会把 #chrome 提升到独立隔离层 (::view-transition-new(tab-chrome))，
  // 导致底栏自建玻璃的 backdrop-filter 在切页动画期间无法采样下方页面而出现透明度闪烁。
  const computed=getComputedStyle(page);
  const scrollTop=page.scrollTop;
  const exit=page.cloneNode(true);
  exit.removeAttribute('id');
  exit.setAttribute('aria-hidden','true');
  exit.className=(page.className?page.className+' ':'')+'page-exit-snapshot';
  exit.style.backgroundColor=computed.backgroundColor;
  exit.style.padding=computed.padding;
  exit.querySelectorAll('[id]').forEach(el=>el.removeAttribute('id'));
  page.before(exit);
  exit.scrollTop=scrollTop;
  change();
  page.classList.add('tab-sliding');
  const timing={duration:380,easing:'cubic-bezier(.32,.72,0,1)'};
  const exitAnim=exit.animate([{transform:'translateX(0)'},{transform:`translateX(${-direction*100}%)`}],{...timing,fill:'forwards'});
  const enterAnim=page.animate([{transform:`translateX(${direction*100}%)`},{transform:'translateX(0)'}],timing);
  const slide=tabSlide={page,exit,exitAnim,enterAnim};
  const done=()=>{if(tabSlide===slide)clearTabSlide();};
  enterAnim.onfinish=done;
  enterAnim.oncancel=done;
}
function activateTab(next){if(selecting){selecting=false;picked.clear();}closeOverlay(true);const list=navigationTabs(prefs);tab=list.some(([key])=>key===next)?next:(list[0]?.[0]||'library');if(tab!=='search')lastTab=tab;history=[];route={kind:tab};render();}
let lastTab=tab==='search'?null:tab;
// 关闭搜索时不能把用户丢在原地：上一个板块可能已经被关掉，
// 甚至只剩「搜索」一个板块，这时直接落到「我的」页。
function closeSearch(){
  clearTimeout(queryTimer);
  searchPlatform='';
  $('#query')?.blur();
  if(history.length){back();return;}
  const list=navigationTabs(prefs).map(([key])=>key);
  const fallback=(lastTab&&lastTab!=='search'&&list.includes(lastTab))?lastTab:list.find(key=>key!=='search');
  if(fallback){switchTab(fallback);return;}
  tab='library';lastTab='library';history=[];route={kind:'library'};render();
}
// 「我的」页右上角搜索按钮始终显示；搜索板块被关掉时改成栈内推一层。
function openSearchFromLibrary(){pendingSearchAutoFocus=true;if(navigationTabs(prefs).some(([k])=>k==='search')){switchTab('search');return;}navigate({kind:'search'});}
// 同页重绘时不落地「半成品首屏」：homePage 会先画一次主板块再补全，保留旧内容时
// 这个中间态会把已经画好的完整页面替换成缺板块的版本，看起来像又刷了一次。
let renderKeepsContent=false;
// 异步板块在插入 DOM 前就已分配回调。等并行渲染都结束再回收。
let pendingPageRenders=0;
async function render(){
  pendingPageRenders++;
  try{return await renderPageContent();}
  finally{if(--pendingPageRenders===0)pruneCallbacks();}
}
async function renderPageContent(){
  const ticket=++renderID,session=sessionGeneration;const page=$('#page');
  if(coverFlowController&&page.dataset.route==='daily'&&
     (route.kind!=='daily'||!matchMedia('(orientation: landscape) and (min-width: 640px)').matches)){
    coverFlowController.destroy();coverFlowController=null;
  }
  // 离开当前板块前，把它现在的 DOM 与滚动位置存起来（只存可缓存的三个板块）。
  // 「屏上真正显示的是哪一页」单独记：data-route 在内容落地前就改成新路由了，
  // 拿它当缓存键会把上一页的 DOM 存成新页的快照。
  const previousKind=page.dataset.rendered||page.dataset.route;
  if(previousKind&&previousKind!==route.kind&&CACHEABLE_TABS.includes(previousKind)&&page.children.length)
    cacheTabView(previousKind,page);
  const restored=route.kind!==previousKind?tabViewCache.get(route.kind):null;
  // 过期也先还原：宁可先显示旧内容，再在后台换成新的。以前过期就直接骨架屏，
  // 切板块时用户看到的就是「整页刷一下」。
  if(restored){
    const restoredKind=route.kind,stale=Date.now()-restored.at>=TAB_VIEW_TTL;
    page.dataset.route=route.kind;
    page.className=['library'].includes(route.kind)?'grouped':'';
    for(const [id,fn] of restored.bindings||[])callbacks.set(id,fn);
    page.innerHTML=restored.html;page.dataset.rendered=route.kind;
    if(route.kind==='home')loadHomeDailyCovers(page);
    page.classList.toggle('has-track',!!player.queue[player.index]);
    if(route.kind==='fm'){fmLyricKey='';wireFmSwipe();updateFmPlaybackLyrics();}
    renderChrome();
    pruneCallbacks();
    const targetScroll=restored.scrollTop;
    requestAnimationFrame(()=>{if(ticket===renderID)page.scrollTop=targetScroll;});
    if(stale)setTimeout(()=>{if(route.kind===restoredKind&&ticket===renderID)void render();},0);
    return;
  }
  // 同一个页面重绘（切分类、点磁贴、开关影响当前页的设置）不清屏：
  // 先把新内容准备好再一次性替换。以前先塞骨架屏，用户看到的就是「点一下整页刷一下」。
  // 只有「同一实体」才算同页重绘：歌单 A → 歌单 B、专辑 A → 专辑 B 必须重新加载，
  // 否则会把上一份内容当成新页留着。
  const sameEntity=route.id==null||String(route.id)===String(page.dataset.routeId||'');
  const keepContent=previousKind===route.kind&&sameEntity&&page.children.length>0&&!page.querySelector('.skeleton');
  renderKeepsContent=keepContent;
  if(!['playlist','album','artist','localPlaylist'].includes(route.kind))syncCollectionSystemBars();const samePlaylist=route.kind==='playlist'&&page.dataset.route==='playlist'&&detail?.id===route.id;page.dataset.route=route.kind;if(!samePlaylist&&!keepContent)page.scrollTop=0;page.className=['library'].includes(route.kind)?'grouped':'';renderChrome();watchPlaylistNavMerged();
  const title={home:'推荐',explore:isExtraMode()?'探索':'精选',fm:'漫游',search:'搜索',library:'我的',playlist:'歌单',localPlaylists:'本地聚合',localPlaylist:'本地聚合歌单',album:'专辑',artist:'歌手',daily:'每日推荐',roaming:'私人漫游',downloads:'已下载',recents:'最近播放',cloud:'音乐云盘',collections:'我的收藏',rank:'听歌排行',messages:'私信',chat:'私信'}[route.kind]||'Antunes';
  try{
    if(route.kind==='playlist'){await playlistPage(ticket);return;}
    let skeletonTimer=0;
    if(route.kind!=='search'&&!keepContent&&!['album','artist'].includes(route.kind)){
      // 延迟 180ms 再显示骨架屏：命中本地持久化缓存时毫秒级直出内容，绝不先闪空白骨架。
      skeletonTimer=setTimeout(()=>{
        if(ticket===renderID&&session===sessionGeneration&&page.dataset.rendered!==route.kind){
          loading(title,false);
        }
      },180);
    }
    let content='';
    try{
    if(['library','localPlaylists','localPlaylist'].includes(route.kind)){
      await loadLocalCovers();
      if(ticket!==renderID||session!==sessionGeneration)return;
    }
    switch(route.kind){
      case 'home':content=await homePage(ticket,session);break;
      case 'explore':content=await explorePage();break;
      case 'extraExploreCategory':content=await extraExploreCategoryPage();break;
      case 'fm':content=fmPage();break;
      case 'search':content=searchPage();break;
      case 'library':content=await libraryPage();break;
      case 'localPlaylists':content=localPlaylistsListPage();break;
      case 'localPlaylist':content=await localPlaylistPage();break;
      case 'album':case 'artist':content=await detailPage();break;
      case 'daily':case 'roaming':content=await recommendationListPage(title,route.platform||activePlatform(),route.kind==='roaming',ticket,session);break;
      case 'recents':content=await recentsPage(title);break;
      case 'downloads':content=await downloadsPage();break;
      case 'cloud':if(isExtraMode()){if(extraAccount.platform==='kugou'){const r=await native('extraCloud');listTracks=uniqueTracks(Array.isArray(r)?r:(r?.data||[]));content=header(title)+(listTracks.length?songPageTools()+tracksHTML(listTracks):empty('酷狗音乐云盘为空'));}else{content=header(title)+empty('暂不支持音乐云盘','当前平台未提供云盘功能。','cloud');}}else if(!loggedIn)content=header(title)+loginPrompt();else{const r=await api('/cloud/get',{limit:200,offset:0});listTracks=uniqueTracks((r.data||[]).map(x=>x.simpleSong||x));content=header(title)+(listTracks.length?songPageTools()+tracksHTML(listTracks):empty('音乐云盘为空'));}break;
      case 'collections':content=await collectionsPage();break;
      case 'rank':content=await rankPage();break;
      case 'messages':content=await messagesPage();break;
      case 'chat':content=await chatPage();break;
    }
    }finally{if(skeletonTimer)clearTimeout(skeletonTimer);}
    if(ticket!==renderID||session!==sessionGeneration)return;
    const keepScroll=keepContent?page.scrollTop:0;
    page.innerHTML=content;page.dataset.rendered=route.kind;page.dataset.routeId=route.id==null?'':String(route.id);page.classList.toggle('has-track',!!player.queue[player.index]);
    if(keepContent)requestAnimationFrame(()=>{if(ticket===renderID)page.scrollTop=keepScroll;});
    if(route.kind==='localPlaylist'||(route.kind==='daily'&&page.querySelector('.collection-gradient'))){setupPlaylistSearch();applyCollectionPalette(page);mountCollectionCoverFlow(page,listTracks);relayoutCollectionLocator(page);}
    if((route.kind==='album'&&usesGradientCover())||route.kind==='artist'){setupPlaylistSearch();applyCollectionPalette(page);if(route.kind==='artist')hydrateArtistWordmark(page);}
    void syncAlbumMotionCover(page);
    if(route.kind==='home')loadHomeDailyCovers(page);
    if(route.kind==='search'){setupSearch();void updateSearch(ticket);}
    if(route.kind==='chat')scrollChatToLatest(page);
    if(route.kind==='fm'){fmLyricKey='';wireFmSwipe();updateFmPlaybackLyrics();}
    if(route.kind==='library'||route.kind==='localPlaylists'){refreshAllLikedRowThumbnails();prefetchAllLikedCover();}
    cacheTabView(route.kind,page);
  }catch(err){if(ticket!==renderID||session!==sessionGeneration)return;
    // 同页刷新失败就留着旧内容，别把可用页面换成错误页。
    if(keepContent){errorToast(err);return;}
    page.innerHTML=(['daily','roaming'].includes(route.kind)?recommendationListHeader(title):header(title))+empty('加载失败',err.message,'wifi',button('重试',()=>refreshTabView(),'muted-button'));page.dataset.rendered=route.kind;}
  finally{renderKeepsContent=false;}
}
async function neteaseDiscoveryRequest(){
  if(loggedIn)return api;
  const saved=await neteaseSavedAccount();
  const uid=Number(saved?.id||saved?.accountId||0);
  return uid?(path,payload)=>apiAs(uid,path,payload):api;
}
async function recommendationTracks(platform,roaming,force=false){
  if(!roaming&&!accountSlots.length&&supportsAccountSwitching&&['qq','qishui'].includes(platform)){
    try{accountSlots=await native('listAccounts');}catch{}
  }
  const key=platform==='qq'?(qqAccount.uin||homeAccountSlot('qq')?.id):platform==='qishui'?(extraAccount.platform==='qishui'?extraAccount.id:homeAccountSlot('qishui')?.id):null;
  const load=async()=>{
    if(platform==='netease'){
      const request=await neteaseDiscoveryRequest();
      return roaming?request('/v1/radio/get'):request('/v3/discovery/recommend/songs');
    }
    if(platform==='qq')return roaming?native('qqFm'):native('qqDaily');
    if(platform==='qishui')return native('extraQishuiSceneFeed',{mode:'default',sceneId:-1});
    return native(roaming?'extraFm':'extraDaily',{platform});
  };
  let tracks=[];
  try{
    if(!roaming&&(platform==='qq'||platform==='qishui')){
      const cachePrefix=platform==='qq'?`qqDailyV2:${key||'0'}:`:`${platform}DailyCache:${key||'0'}:`;
      tracks=await dailyFeedTracks(cachePrefix,load,force);
    }else{
      const r=await load();
      tracks=uniqueTracks(Array.isArray(r)?r:(r?.data?.dailySongs||r?.data||r?.recommend||[]));
    }
  }catch{}
  if(tracks.length)return {tracks,publicList:false};
  // 没有个性化结果时只补该平台的公开榜单，不去借其他平台的数据。
  if(platform==='netease'){
    const result=await api('/v6/playlist/detail',{id:roaming?19723756:3778678,n:30,s:0});
    tracks=uniqueTracks(result?.playlist?.tracks||[]);
  }else if(platform!=='qq'&&platform!=='qishui'){
    const charts=await native('extraExplore',{platform,category:'排行榜'});
    const first=charts?.playlists?.[0];
    if(first){
      const result=await native('extraPlaylistDetail',{platform,id:String(first.id),isToplist:true});
      tracks=uniqueTracks(result?.tracks||[]);
    }
  }
  return {tracks:tracks.slice(0,30),publicList:true};
}
function recommendationListHeader(title,caption=''){
  const backButton=history.length?button(icon('back'),back,'round back-button glass','返回上一页'):'';
  return `<header class="top-bar recommendation-list-header">${backButton}<div class="recommendation-list-heading"><h1>${e(title)}</h1>${caption?`<p>${e(caption)}</p>`:''}</div></header>`;
}
let dailyPull=null,dailyRefreshing=false;
const DAILY_AUTO_REFRESH_DAY_KEY='discovery.lastDailyAutoRefreshDay';
let midnightRefreshTimer=null;
const DISK_CACHE_PREFIX='diskCache:';
const DISK_CACHE_INDEX_KEY='diskCache:__keys__';
const DISK_CACHE_MAX_ENTRIES=36;
const DISK_CACHE_MAX_BYTES=140*1024;
function isDiscoveryCacheKey(ks,want){
  return (want.has('daily')&&ks.startsWith('daily-recommendation:'))
    ||(want.has('home')&&(ks.startsWith('home')||ks.startsWith('netease-home:')||ks.includes('home-feed')||ks.startsWith('qq-home')||ks.startsWith('extra-home')||ks.includes('personalized')||ks.includes('toplist')||ks.includes('album-newest')||ks.includes('top-artists')))
    ||(want.has('explore')&&(ks.startsWith('explore')||ks.startsWith('qq-explore')||ks.startsWith('extra-explore')||ks.includes('explore:')||ks.includes('top-playlist')||ks.includes('highquality')));
}
function isPersistableCacheKey(key){
  const ks=String(key||'');
  if(!ks||ks.includes('search:')||ks.startsWith('lyric'))return false;
  return isDiscoveryCacheKey(ks,new Set(['home','explore','daily']));
}
function readDiskCache(key){
  if(!isPersistableCacheKey(key))return undefined;
  try{
    const raw=localStorage.getItem(DISK_CACHE_PREFIX+key);
    if(!raw)return undefined;
    const parsed=JSON.parse(raw);
    return parsed&&typeof parsed==='object'&&'v' in parsed?parsed.v:undefined;
  }catch{return undefined;}
}
function writeDiskCache(key,value){
  if(!isPersistableCacheKey(key)||value==null)return;
  try{
    const text=JSON.stringify({at:Date.now(),v:value});
    if(text.length>DISK_CACHE_MAX_BYTES)return;
    localStorage.setItem(DISK_CACHE_PREFIX+key,text);
    let keys=read(DISK_CACHE_INDEX_KEY,[]);
    if(!Array.isArray(keys))keys=[];
    keys=keys.filter(k=>k!==key);
    keys.push(key);
    while(keys.length>DISK_CACHE_MAX_ENTRIES){
      const oldest=keys.shift();
      if(oldest)localStorage.removeItem(DISK_CACHE_PREFIX+oldest);
    }
    write(DISK_CACHE_INDEX_KEY,keys);
  }catch{}
}
function clearDiskDiscoveryCache(want){
  try{
    let keys=read(DISK_CACHE_INDEX_KEY,[]);
    if(!Array.isArray(keys))keys=[];
    const kept=[];
    for(const k of keys){
      if(isDiscoveryCacheKey(String(k),want))localStorage.removeItem(DISK_CACHE_PREFIX+k);
      else kept.push(k);
    }
    for(const k of Object.keys(localStorage)){
      if(k.startsWith(DISK_CACHE_PREFIX)&&k!==DISK_CACHE_INDEX_KEY&&isDiscoveryCacheKey(k.slice(DISK_CACHE_PREFIX.length),want)){
        localStorage.removeItem(k);
      }
    }
    write(DISK_CACHE_INDEX_KEY,kept);
  }catch{}
}
function clearDiscoveryCacheEntries(kinds,{keepTabSnapshot=true}={}){
  const want=new Set(kinds||['home','explore','daily']);
  for(const k of Array.from(cache.keys())){
    if(isDiscoveryCacheKey(String(k),want))cache.delete(k);
  }
  clearDiskDiscoveryCache(want);
  if(keepTabSnapshot){
    if(want.has('home'))markTabViewStale('home');
    if(want.has('explore'))markTabViewStale('explore');
  }else{
    if(want.has('home'))tabViewCache.delete('home');
    if(want.has('explore'))tabViewCache.delete('explore');
  }
}
let lastForegroundLibrarySyncAt=Date.now();
function syncLibraryOnForegroundIfNeeded(){
  const now=Date.now();
  if(now-lastForegroundLibrarySyncAt<300*1000)return;
  lastForegroundLibrarySyncAt=now;
  void (async()=>{
    try{
      if(isQQMode()&&qqAccount.loggedIn)await loadQQLibrary();
      else if(isExtraMode()&&extraAccount.loggedIn)await loadExtraLibrary();
      else if(loggedIn)await loadAccount();
      markTabViewStale('library');
      if(route.kind==='library'&&!overlayKind)await render();
    }catch{}
  })();
}
async function smoothRefreshRender(expectedKind){
  if(route.kind!==expectedKind)return;
  const page=$('#page');
  if(!page){await render();return;}
  page.style.transition='opacity .18s ease';
  page.style.opacity='0.86';
  try{
    await render();
  }finally{
    requestAnimationFrame(()=>{
      page.style.opacity='1';
      setTimeout(()=>{page.style.transition='';page.style.opacity='';},200);
    });
  }
}
async function performDiscoveryRefresh(kind,silent=false){
  if(dailyRefreshing)return;
  dailyRefreshing=true;
  const label=kind==='home'?'推荐':kind==='explore'?(isExtraMode()?'探索':'精选'):'每日推荐';
  if(!silent)toast(`正在刷新${label}…`);
  try{
    if(kind==='daily'){
      const result=await dailyRecommendation(route.platform||activePlatform(),true);
      if(route.kind==='daily'){
        await smoothRefreshRender('daily');
        if(!silent)toast(result.tracks.length?'每日推荐已刷新':'暂无新推荐');
      }
    }else if(kind==='home'||kind==='explore'){
      clearDiscoveryCacheEntries([kind]);
      if(route.kind===kind)await smoothRefreshRender(kind);
      if(!silent)toast(`${label}已刷新`);
    }else{
      clearDiscoveryCacheEntries(['home','explore','daily']);
      if(['home','explore','daily'].includes(route.kind))await smoothRefreshRender(route.kind);
    }
  }catch{
    if(!silent)toast('刷新失败，请稍后再试');
  }finally{
    dailyRefreshing=false;
  }
}
function checkDailyAutoRefresh(silent=true){
  const today=recommendationDay();
  const last=read(DAILY_AUTO_REFRESH_DAY_KEY,'');
  if(last===today)return;
  write(DAILY_AUTO_REFRESH_DAY_KEY,today);
  clearDiscoveryCacheEntries(['home','explore','daily']);
  if(['home','explore','daily'].includes(route.kind)&&!overlayKind){
    void performDiscoveryRefresh(route.kind,silent);
  }
}
function scheduleMidnightDiscoveryRefresh(){
  if(midnightRefreshTimer){clearTimeout(midnightRefreshTimer);midnightRefreshTimer=null;}
  if(document.visibilityState==='hidden')return;
  const now=new Date();
  const next=new Date(now.getFullYear(),now.getMonth(),now.getDate()+1,0,0,0,200);
  const delay=Math.max(1000,next.getTime()-now.getTime());
  midnightRefreshTimer=setTimeout(()=>{
    midnightRefreshTimer=null;
    if(document.visibilityState!=='hidden'){
      checkDailyAutoRefresh(true);
      scheduleMidnightDiscoveryRefresh();
    }
  },delay);
}
document.addEventListener('visibilitychange',()=>{
  if(document.visibilityState==='visible'){
    checkDailyAutoRefresh(true);
    scheduleMidnightDiscoveryRefresh();
    syncLibraryOnForegroundIfNeeded();
  }else if(midnightRefreshTimer){
    clearTimeout(midnightRefreshTimer);
    midnightRefreshTimer=null;
  }
});
setTimeout(()=>{checkDailyAutoRefresh(true);scheduleMidnightDiscoveryRefresh();},600);
document.addEventListener('touchstart',ev=>{
  dailyPull=null;
  if(route.kind!=='daily'||overlayKind||dailyRefreshing||ev.touches.length!==1||!ev.target.closest('#page')||$('#page').scrollTop>0)return;
  dailyPull={x:ev.touches[0].clientX,y:ev.touches[0].clientY,route,kind:route.kind,session:sessionGeneration};
},{passive:true});
document.addEventListener('touchcancel',()=>{dailyPull=null;},{passive:true});
document.addEventListener('touchend',async ev=>{
  const start=dailyPull;dailyPull=null;
  if(!start||start.route!==route||start.session!==sessionGeneration||overlayKind||$('#page').scrollTop>0)return;
  const end=ev.changedTouches[0],dy=end.clientY-start.y;
  if(dy<72||dy<Math.abs(end.clientX-start.x)*1.5)return;
  await performDiscoveryRefresh(start.kind,false);
},{passive:true});
async function recommendationListPage(title,platform,roaming,ticket,session){
  const {tracks,publicList}=await (roaming?recommendationTracks(platform,true):dailyRecommendation(platform));
  if(ticket!==renderID||session!==sessionGeneration)return '';
  const qishuiDaily=platform==='qishui'&&!roaming;
  const caption=platformFullName(platform)+(publicList?' · 公开榜单':qishuiDaily?' · 根据默认推荐流生成，每天 0:00 更新':'');
  listTracks=tracks;
  if(!roaming&&tracks.length&&currentCollectionCoverStyle()==='coverFlow'&&matchMedia('(orientation: landscape) and (min-width: 640px)').matches){
    const info={name:title,creator:{nickname:caption},coverImgUrl:tracks[0].cover||'',trackCount:tracks.length};
    return gradientCollectionHTML(info,tracks,'playlist',{isLocal:true,hideMore:true});
  }
  return recommendationListHeader(title,caption)+(tracks.length?songPageTools(platform)+tracksHTML(tracks):empty('暂无歌曲','稍后可下拉重试'));
}
function recommendationDay(){
  const now=new Date();
  return [now.getFullYear(),now.getMonth()+1,now.getDate()].map(n=>String(n).padStart(2,'0')).join('-');
}
async function dailyRecommendation(platform,force=false){
  const session=sessionGeneration;
  if(!accountSlots.length&&supportsAccountSwitching&&platform!==activePlatform()){
    try{
      const slots=await native('listAccounts');
      if(session===sessionGeneration)accountSlots=slots;
    }catch{}
  }
  if(session!==sessionGeneration)throw new Error('账号已切换');
  const key='daily-recommendation:'+platform,scope=exploreScope(platform),day=recommendationDay();
  const previous=cache.get(key);
  if(!force&&previous?.scope===scope&&previous.session===session&&previous.day===day&&Date.now()<previous.expires)return previous.result;
  const entry={scope,session,day,expires:Infinity};
  entry.result=recommendationTracks(platform,false,force).then(result=>{
    if(!result.tracks.length&&cache.get(key)===entry)cache.delete(key);
    if(result.publicList)entry.expires=Date.now()+5*60*1000;
    return result;
  }).catch(error=>{
    if(cache.get(key)===entry)cache.delete(key);
    throw error;
  });
  cache.set(key,entry);
  return entry.result;
}
async function dailyFeedTracks(prefix,load,force=false){
  const key=prefix+recommendationDay();
  const cached=force?null:read(key,null);
  if(Array.isArray(cached)&&cached.length)return cached;
  const r=await load(),tracks=uniqueTracks(Array.isArray(r)?r:(r?.data||[]));
  if(tracks.length){
    write(key,tracks);
    try{for(const k of Object.keys(localStorage)){if(k.startsWith(prefix)&&k!==key)localStorage.removeItem(k);}}catch{}
  }
  return tracks;
}
function albumPublishYear(item){
  if(!item)return '';
  const py=String(item.publishYear||'').trim();
  if(/^\d{4}$/.test(py))return py;
  const rawDate=String(item.publishDate||item.releaseDate||item.pubTime||'').trim();
  if(/^\d{4}/.test(rawDate))return rawDate.slice(0,4);
  const ts=Number(item.publishTime||0);
  if(Number.isFinite(ts)&&ts>0){
    const y=new Date(ts<1e12?ts*1000:ts).getFullYear();
    if(y>=1900&&y<=2100)return String(y);
  }
  return '';
}
function card(item,kind='playlist',coverClass=''){
  const pic=item.coverImgUrl||item.picUrl||item.img1v1Url||item.coverUrl||'';
  const subtitle=kind==='album'
    ?(item.cardSubtitle!==undefined?item.cardSubtitle:(item.artist?.name||(item.artists||[]).map(x=>x.name).join(' / ')))
    :(item.copywriter||'');
  return button(`<div class="artwork">${cover(pic,coverClass)}${item.playCount?`<span class="play-count">${icon('play')}${count(item.playCount)}</span>`:''}</div><div class="card-title">${e(item.name)}</div>${subtitle?`<div class="card-subtitle">${e(subtitle)}</div>`:''}`,()=>navigate({kind,id:item.id,platform:item.platform,mid:item.mid,isToplist:item.isToplist,name:item.name,coverUrl:pic,playCount:Number(item.playCount)||0,listId:item.listId||'',specialId:item.specialId||'',sourceType:item.sourceType||0,publicRead:item.publicRead===true}),`card ${kind}`,item.name);
}
// 首页「推荐」的板块：与 /homepage/block/page 下发的 block 一一对应，顺序固定；
// 「根据你听过的热门节目推荐」（电台）不展示。
const HOME_SLOTS=['recommendedPlaylists','recentlyTrending','tailoredRecommendation','charts','personalPlaylists','radarPlaylists','regionalHits','likedSongRoaming','likedSongRecommendations'];
const HOME_SLOT_TITLES={recommendedPlaylists:'推荐歌单',recentlyTrending:'近期云村热播',tailoredRecommendation:'根据你的口味为你推荐',charts:'排行榜',personalPlaylists:'你的歌单',radarPlaylists:'雷达歌单',regionalHits:'最近的热门歌曲',likedSongRoaming:'从你喜欢的歌开始漫游',likedSongRecommendations:'根据你喜爱的歌曲推荐'};
const HOME_CARD_TITLES={daily:'每日推荐',privateFM:'私人漫游',heartbeat:'心动模式'};
const HOME_EXTRA_TITLES={newAlbums:'新碟上架',topArtists:'推荐歌手'};
// 「推荐页板块」：推荐页最前面按用户排的顺序插入已开启平台的推荐板块。
// 键名、默认值与自愈规则与 iOS 端 HomeFeedBlocks 完全一致：
// homeFeedBlocks = 逗号分隔的已开启平台，homeFeedOrder = 逗号分隔的板块顺序。
const HOME_FEED_BLOCKS=['netease','qq','kugou','qishui','bodian','spotify','applemusic'];
const HOME_FEED_PLATFORMS=HOME_FEED_BLOCKS;
const HOME_FEED_DEFAULT_ORDER='netease,qq,kugou,qishui,bodian,spotify,applemusic';
const HOME_FEED_PLATFORM_LABELS={netease:'网易云音乐',qq:'QQ音乐',kugou:'酷狗音乐',qishui:'汽水音乐',bodian:'波点音乐',spotify:'Spotify',applemusic:'Apple Music'};
const homeFeedCurrentPlatform=()=>HOME_FEED_PLATFORMS.includes(activePlatform())?activePlatform():'netease';
function homeFeedOrderList(){
  const raw=localStorage.getItem('homeFeedOrder')||'';
  const seen=new Set(),out=[];
  raw.split(',').map(x=>x.trim()).filter(Boolean).forEach(id=>{
    if(!HOME_FEED_BLOCKS.includes(id)||seen.has(id))return;
    seen.add(id);out.push(id);
  });
  HOME_FEED_BLOCKS.forEach(id=>{if(!seen.has(id))out.push(id);});
  return out;
}
// 汇总当前已登录的平台（至少包含当前主平台），供默认推荐页板块使用。
function homeFeedLoggedInPlatforms(){
  const set=new Set([homeFeedCurrentPlatform()]);
  if(loggedIn)set.add('netease');
  if(qqAccount?.loggedIn)set.add('qq');
  if(extraAccount?.loggedIn&&HOME_FEED_PLATFORMS.includes(extraAccount.platform))set.add(extraAccount.platform);
  for(const slot of accountSlots||[]){
    if(slot&&!slot.sessionExpired&&HOME_FEED_PLATFORMS.includes(slot.platform))set.add(slot.platform);
  }
  return set;
}
// 键不存在（或为空）→ 默认打开所有已登录平台；其它情况按集合语义读取并自愈。
function homeFeedEnabledSet(){
  const raw=localStorage.getItem('homeFeedBlocks');
  const set=new Set();
  if(raw==null||raw===''){return homeFeedLoggedInPlatforms();}
  raw.split(',').map(x=>x.trim()).filter(Boolean).forEach(id=>{if(HOME_FEED_BLOCKS.includes(id))set.add(id);});
  if(!HOME_FEED_PLATFORMS.some(p=>set.has(p)))set.add(homeFeedCurrentPlatform());
  return set;
}
// 新增/登录账号时默认自动打开该平台的推荐页板块；后续仍可在设置页手动关闭。
function enableHomeFeedPlatform(platform){
  if(!HOME_FEED_PLATFORMS.includes(platform))return;
  const set=homeFeedEnabledSet();
  const existed=set.has(platform);
  set.add(platform);
  if(!existed||!localStorage.getItem('homeFeedBlocks'))homeFeedPersist(set);
}
function enabledDiscoveryPlatforms(){
  const set=homeFeedEnabledSet();
  return homeFeedOrderList().filter(id=>set.has(id));
}
// 这两个键与 iOS 共用同一套「逗号分隔裸字符串」格式，不能用 JSON 序列化。
function homeFeedStore(key,value){try{localStorage.setItem(key,value);}catch{toast('本地存储空间不足，设置尚未保存');}}
function homeFeedPersist(set){
  const order=homeFeedOrderList();
  homeFeedStore('homeFeedOrder',order.join(','));
  homeFeedStore('homeFeedBlocks',order.filter(id=>set.has(id)).join(','));
}
// 设置页渲染与切账号后调用：补齐缺失顺序项、丢弃未知 id、保证至少一个平台板块。
function homeFeedSanitize(){
  const set=homeFeedEnabledSet();
  const order=homeFeedOrderList();
  const orderText=order.join(',');
  const blocksText=order.filter(id=>set.has(id)).join(',');
  if(localStorage.getItem('homeFeedOrder')!==orderText)homeFeedStore('homeFeedOrder',orderText);
  if(localStorage.getItem('homeFeedBlocks')!==blocksText)homeFeedStore('homeFeedBlocks',blocksText);
  return set;
}
function homeFeedToggleRowHTML(id,label,lastPlatform){
  const set=homeFeedEnabledSet();
  // 只剩一个平台时该行强开：显示禁用外观，避免用户关掉最后一块推荐页。
  const locked=lastPlatform;
  const note=locked?' title="至少要保留一个平台的推荐页"':'';
  return `<div class="list-row section-row${locked?' is-locked':''}" data-key="${id}"><label class="section-label"${note}><span>${e(label)}</span><input class="toggle" type="checkbox" aria-label="${e(label)}" ${set.has(id)?'checked':''} ${locked?'disabled':''} ${bindChange(ev=>{
    const current=homeFeedEnabledSet();
    if(ev.target.checked){
      current.add(id);
    }else{
      const left=HOME_FEED_PLATFORMS.filter(p=>p!==id&&current.has(p));
      if(!left.length){
        ev.target.checked=true;ev.target.disabled=true;
        toast('至少要保留一个平台的推荐页');
        refreshSettings();
        return;
      }
      current.delete(id);
    }
    homeFeedPersist(current);
    refreshSettings();
    refreshHomeFeed();
  })}></label>${renameButton('homeFeedOrder',id,label)}</div>`;
}
const HOME_FEED_GROUPING=[['fullScreen','全屏分组'],['ungrouped','不分组'],['horizontal','横屏分组']];
// 未选择过分组方式时默认横屏分组；已经保存的明确选择保持不变。回滚时把 horizontal 换回原先的默认判定。
function homeFeedGrouping(){
  const stored=prefs.homeFeedGrouping;
  return HOME_FEED_GROUPING.some(([id])=>id===stored)?stored:'horizontal';
}
function refreshHomeFeed(){
  tabViewCache.delete('home');
  tabViewCache.delete('explore');
  tabViewCache.delete('search');
  if(route.kind==='home'||route.kind==='explore')return render();
  if(route.kind==='search')return refreshSearch();
}
// 「推荐页板块」分组：只列 5 个平台的推荐板块。
function homeFeedSettingsRows(){
  homeFeedSanitize();
  invalidateOtherAccountPlaylists();
  const set=homeFeedEnabledSet();
  const enabledPlatforms=HOME_FEED_PLATFORMS.filter(p=>set.has(p));
  // 行顺序必须跟 homeFeedOrder 一致：之前按固定的平台数组渲染，用户点↑↓改的只是存储顺序，
  // 设置页看起来纹丝不动，回到推荐页却又按新顺序排 —— 表现成「推荐页不按设置里从上到下」。
  const headerRow=selectRow('分组方式','homeFeedGrouping',HOME_FEED_GROUPING,refreshHomeFeed,homeFeedGrouping());
  return headerRow+homeFeedOrderList().map(id=>homeFeedToggleRowHTML(id,HOME_FEED_PLATFORM_LABELS[id],enabledPlatforms.length===1&&enabledPlatforms[0]===id)).join('');
}
const homeSectionKey=slot=>'home.section.'+slot;
// 推荐页各板块不再提供管理开关，固定全部展示；旧版 home.section.* 与 homeSectionsEnabled 偏好不再参与过滤。
function homeSlot(block){
  const code=String(block.blockCode||'').toUpperCase();
  const title=String(block.uiElement?.subTitle?.title||block.uiElement?.mainTitle?.title||'').trim();
  if(code.includes('VOICELIST')||title.includes('热门节目推荐'))return null;
  if(code==='HOMEPAGE_BLOCK_PLAYLIST_RCMD'||title==='推荐歌单')return 'recommendedPlaylists';
  if(title.includes('近期云村热播')||code==='HOMEPAGE_BLOCK_STYLE_RCMD')return 'recentlyTrending';
  if(title.startsWith('根据')&&title.endsWith('为你推荐'))return 'tailoredRecommendation';
  if(code.includes('TOPLIST')||code.includes('RANK')||title==='排行榜')return 'charts';
  if(code==='HOMEPAGE_BLOCK_MGC_PLAYLIST'||title.includes('雷达歌单'))return 'radarPlaylists';
  if(title.includes('最近的热门歌曲'))return 'regionalHits';
  if(title.includes('从你喜欢的歌开始漫游'))return 'likedSongRoaming';
  if(title.includes('根据你喜爱的歌曲推荐'))return 'likedSongRecommendations';
  if(title.endsWith('的歌单'))return 'personalPlaylists';
  return null;
}
function homeSections(data){
  const blocks=(data&&data.blocks)||[];const found=new Map();
  for(const block of blocks){
    const slot=homeSlot(block);if(!slot||found.has(slot))continue;
    const unique=new Map();for(const creative of block.creatives||[])for(const r of creative.resources||[])unique.set(String(r.resourceType||'')+'|'+String(r.resourceId),r);
    const resources=[...unique.values()];
    const title=String(block.uiElement?.subTitle?.title||block.uiElement?.mainTitle?.title||'').trim()||HOME_SLOT_TITLES[slot];
    const songs=uniqueTracks(resources.filter(r=>r.resourceExtInfo&&r.resourceExtInfo.song).map(r=>r.resourceExtInfo.song));
    const playlistIDs=new Set();
    const playlists=resources.filter(r=>['list','playlist'].includes(String(r.resourceType||'').toLowerCase())&&Number(r.resourceId)>0&&!playlistIDs.has(Number(r.resourceId))&&playlistIDs.add(Number(r.resourceId)))
      .map(r=>({id:Number(r.resourceId),name:r.uiElement?.mainTitle?.title||'歌单',coverImgUrl:r.uiElement?.image?.imageUrl,playCount:r.resourceExtInfo?.playCount||0,copywriter:r.uiElement?.subTitle?.title||''}));
    if(songs.length)found.set(slot,{slot,title,songs});else if(playlists.length)found.set(slot,{slot,title,playlists});
  }
  return HOME_SLOTS.filter(slot=>found.has(slot)).map(slot=>found.get(slot));
}
function homeSongAction(tracks,index){
  return event=>{
    const playSong=()=>play(tracks,index);
    if(event.type==='contextmenu')trackMenu(tracks[index],index,playSong);
    else return playSong();
  };
}
function songShelf(title,list){
  const queue=uniqueTracks(list).slice(0,12);if(!queue.length)return '';
  return `<section class="section"><div class="section-head"><h2>${e(title)}</h2></div><div class="shelf">${queue.map((t,i)=>button(`<div class="artwork">${cover(t.cover)}</div><div class="card-title">${e(t.name)}</div><div class="card-subtitle">${e(t.artist)}</div>`,homeSongAction(queue,i),'card song',t.name)).join('')}</div></section>`;
}
// 服务端没下发的板块，用本地拿得到的数据补齐九个（与 iOS 侧同一套规则）。
async function homeFallbacks(sections,values,signedIn,uid,optional){
  const present=new Set(sections.map(s=>s.slot));
  const needs=slot=>!present.has(slot);
  const [hot,tailored,mine,radar,fm]=await Promise.all([
    needs('recentlyTrending')||needs('regionalHits')
      ?optional('home-hot','/v6/playlist/detail',{id:3778678,n:1000,s:0}):null,
    needs('tailoredRecommendation')?optional('home-tailored','/personalized/newsong',{type:'recommend',limit:12,areaId:0}):null,
    uid&&(needs('personalPlaylists')||needs('likedSongRecommendations'))
      ?optional('home-mine-'+uid,'/user/playlist',{uid,limit:200,offset:0}):null,
    needs('radarPlaylists')?Promise.all([3136952023,2829883282,2829816518,2829896389]
      .map(id=>optional('home-radar-'+id,'/v6/playlist/detail',{id,n:1,s:0}))):[],
    signedIn&&needs('likedSongRoaming')?optional('home-fm','/v1/radio/get',{}):null
  ]);
  const extra=[];
  const add=(slot,payload)=>{
    if(needs(slot)&&(payload.playlists||payload.songs).length)extra.push({slot,title:HOME_SLOT_TITLES[slot],...payload});
  };
  add('recommendedPlaylists',{playlists:(values[0]?.result||values[0]?.recommend||[]).slice(0,12)});
  const hotSongs=uniqueTracks(hot?.playlist?.tracks||[]);
  add('recentlyTrending',{songs:hotSongs.slice(0,12)});
  add('regionalHits',{songs:hotSongs.slice(12,24)});
  add('tailoredRecommendation',{songs:uniqueTracks((tailored?.result||[]).map(x=>x?.song).filter(Boolean))});
  add('charts',{playlists:(values[1]?.list||[]).filter(x=>[19723756,3779629,2884035,3778678,60198].includes(x.id)).slice(0,12).map(x=>({...x,isToplist:true}))});
  add('personalPlaylists',{playlists:(mine?.playlist||[]).filter(p=>Number(p.creator?.userId)===uid&&!p.subscribed).slice(0,12)});
  add('radarPlaylists',{playlists:radar.map(x=>x?.playlist).filter(Boolean)});
  add('likedSongRoaming',{songs:uniqueTracks((fm?.data||[]).map(x=>x?.song||x).filter(Boolean)).slice(0,12)});
  const likedPlaylist=(mine?.playlist||[]).find(p=>p.specialType===5);
  if(uid&&likedPlaylist&&needs('likedSongRecommendations')){
    const liked=await optional('home-liked-'+uid,'/song/like/get',{uid});
    const seed=liked?.ids?.[0];
    if(seed){
      const sim=await optional('home-sim-'+uid+'-'+seed,'/playmode/intelligence/list',
        {songId:seed,playlistId:likedPlaylist.id,startMusicId:seed,count:12,type:'fromPlayOne',modifyStamp:0});
      add('likedSongRecommendations',{songs:uniqueTracks((sim?.data||[]).map(x=>x?.songInfo).filter(Boolean)).slice(0,12)});
    }
  }
  return extra;
}
const asChartPlaylist=item=>({...item,isToplist:true});
function homeSectionHTML(section,platform){
  if(section.songs)return songShelf(section.title,section.songs);
  const playlists=section.playlists.slice(0,12).map(item=>({...item,platform}));
  return shelf(section.title,section.slot==='charts'?playlists.map(asChartPlaylist):playlists);
}
// 同一份完整网易云首页，贯穿独立页、多平台页和账号／游客缓存。
async function loadNeteaseHome(uid,call){
  const optional=(key,path,payload)=>cached(`netease-home:${uid||'guest'}:${key}`,async()=>{
    const value=await call(path,payload);
    return value?.code===200?value:null;
  }).catch(()=>null);
  const [blocks,accountPlaylists,publicPlaylists,charts,albums,artists]=await Promise.all([
    optional('blocks','/homepage/block/page',{refresh:false,cursor:''}),
    uid?optional('personal','/v1/discovery/recommend/resource',{limit:30}):null,
    optional('public','/personalized/playlist',{limit:30}),
    optional('charts','/toplist'),
    optional('albums','/album/new',{area:'ALL',limit:20,offset:0,total:true}),
    optional('artists','/toplist/artist',{type:1,offset:0,limit:20}),
  ]);
  const primary=homeSections(blocks?.data);
  const picks=[...(accountPlaylists?.recommend||[]),...(publicPlaylists?.result||[])];
  const values=[{result:[...new Map(picks.map(p=>[p.id,p])).values()]},charts,albums,artists];
  const extra=await homeFallbacks(primary,values,!!uid,uid,optional);
  const sections=[...primary,...extra].sort((a,b)=>HOME_SLOTS.indexOf(a.slot)-HOME_SLOTS.indexOf(b.slot));
  return {sections,values,signedIn:!!uid,available:sections.length>0||!!albums?.albums?.length||!!(artists?.list?.artists||artists?.artists)?.length};
}
async function neteaseHomeBody(){
  const saved=loggedIn?null:await neteaseSavedAccount();
  const savedUid=Number(saved?.id||saved?.accountId||0);
  const uid=loggedIn?accountOwner():savedUid||null;
  let data=await loadNeteaseHome(uid,savedUid?(path,payload)=>apiAs(savedUid,path,payload):api);
  // 旧 APK 不认识 requestAs，失效的网易云会话也可能查不到任何数据。此时继续请求本平台游客主页。
  if(savedUid&&!data.available)data=await loadNeteaseHome(null,api);
  return homeBodyHTML(data.sections,data.values,data.signedIn,{platform:'netease'});
}
function homeAccountSlot(platform){
  const candidates=accountSlots.filter(x=>x?.platform===platform&&!x.sessionExpired);
  return candidates.find(x=>x.active)||candidates[0];
}
async function homeFeedPlatformBody(id){
  const account=homeAccountSlot(id);
  try{
    if(id==='netease')return await neteaseHomeBody();
    if(id==='qq'){
      const data=await cached(`qq-home:${account?.id||account?.uin||(qqAccount.loggedIn&&qqAccount.uin)||'guest'}`,()=>native('qqHome'));
      if(data)return qqHomeSectionsHTML(data,qqAccount.loggedIn);
    }else{
      const data=await cached(`home-feed-home:${id}:${account?.id||'guest'}`,()=>native('extraHome',{platform:id}));
      if(data)return homeShortcutCards(id)+(id==='qishui'?qishuiHomeSectionsHTML(data):extraSectionsHTML(id==='kugou'?kugouHomeSections(data):id==='spotify'?spotifyHomeSections(data):id==='applemusic'?appleMusicHomeSections(data):bodianHomeSections(data),id));
    }
  }catch{}
  return homeShortcutCards(id)+`<p class="home-feed-empty">${e(HOME_FEED_PLATFORM_LABELS[id])} 暂未返回推荐内容</p>`;
}
// 折叠状态只放内存：切走再回来仍是同一状态；不写 localStorage，也不影响 homeFeedBlocks/homeFeedOrder。
let homeFeedCollapsed=new Set();
// 折叠动作集中在一处：箭头按钮和整行标题都调它（整行可点是避免只能戳右侧小箭头）。
function toggleHomeFeedBlock(id,sec){
  if(!sec)return;
  const now=!homeFeedCollapsed.has(id);
  if(now)homeFeedCollapsed.add(id);else homeFeedCollapsed.delete(id);
  sec.classList.toggle('is-collapsed',now);
  const btn=sec.querySelector('.home-feed-toggle');
  // 箭头固定用右向 chevron，靠 CSS 旋转 90° 表示展开，切换才会有过渡而不是换符号硬切。
  if(btn){btn.innerHTML=icon('chevron');btn.setAttribute('aria-label',now?'展开':'收起');}
}
function homeFeedToggleButton(id){
  const collapsed=homeFeedCollapsed.has(id);
  return button(icon('chevron'),ev=>toggleHomeFeedBlock(id,ev.target.closest('.home-feed-block')),'round home-feed-toggle',collapsed?'展开':'收起');
}
// 多平台形态：开启 ≥2 个平台时，推荐页就是按 homeFeedOrder 排的块列表，当前平台也是一块。
const homeFeedMulti=()=>homeFeedEnabledSet().size>1;
let homeFeedSelected='';
async function selectHomeFeedPlatform(id){
  homeFeedSelected=id;
  await render();
  requestAnimationFrame(()=>{
    const page=$('#page');
    if(route.kind==='home'&&page.querySelector('.home-feed-selection')?.dataset.platform===id){
      page.scrollTop=0;
    }
  });
}
function discoveryPlatformTabs(platforms,selected,select,label){
  const chips=platforms.map(id=>`<button type="button" class="chip${id===selected?' active':''}" aria-pressed="${id===selected}" ${bind(()=>select(id))}>${e(platformShortName(id))}</button>`).join('');
  return `<div class="chips home-feed-tabs" data-platform="${e(selected)}" role="group" aria-label="${label}">${chips}</div>`;
}
async function homeFeedPageHTML(){
  const search=()=>round('search',openSearchFromLibrary,'搜索','search-button glass');
  if(homeFeedGrouping()==='horizontal'){
    const enabled=homeFeedSanitize();
    const ordered=homeFeedOrderList().filter(id=>enabled.has(id));
    const selected=ordered.includes(homeFeedSelected)?homeFeedSelected:ordered[0];
    homeFeedSelected=selected;
    const body=await homeFeedBodyOrEmpty(selected);
    const tabs=discoveryPlatformTabs(ordered,selected,selectHomeFeedPlatform,'推荐平台');
    return header('推荐',search(),tabs)+`<div class="home-feed-page home-feed-selection" data-platform="${e(selected)}">${body}</div>`;
  }
  const body=await homeFeedSectionsHTML(null);
  return header('推荐',search())+`<div class="home-feed-page">${body}</div>`;
}
async function homeFeedBodyOrEmpty(id){
  let body='';
  try{body=await homeFeedPlatformBody(id);}catch{}
  return body.trim()?body:`<p class="home-feed-empty">${e(HOME_FEED_PLATFORM_LABELS[id])} 暂未返回推荐内容</p>`;
}
async function homeFeedBlockHTML(id){
  const label=HOME_FEED_PLATFORM_LABELS[id];
  const barHeader=homeFeedGrouping()==='fullScreen';
  const collapsed=barHeader&&homeFeedCollapsed.has(id);
  const body=await homeFeedBodyOrEmpty(id);
  // 整行标题都可折叠：点右边小箭头容易戳不中，尤其标题区在顶栏下方滚过时。
  // 样式是账号管理那种彩色卡片：平台名 + 右侧白色圆形折叠按钮。
  const head=barHeader
    ?`<div class="section-head home-feed-head" data-platform="${e(id)}" ${bind(ev=>toggleHomeFeedBlock(id,ev.target.closest('.home-feed-block')))}><h2>${e(label)}</h2>${homeFeedToggleButton(id)}</div>`
    :`<div class="section-head home-feed-title" data-platform="${e(id)}"><h2>${e(label)}</h2></div>`;
  const cls=`section home-feed-block${collapsed?' is-collapsed':''}`;
  // body 外面套一层：折叠用 grid-template-rows 0fr↔1fr 做高度过渡（display:none 是硬切）。
  const wrap=inner=>`<div class="home-feed-body"><div class="home-feed-body-inner">${inner}</div></div>`;
  return `<section class="${cls}" data-block="${e(id)}">${head}${wrap(body)}</section>`;
}
// 顺序 = homeFeedOrder 过滤掉未开启的项；板块整体插在服务端板块之前。
// excluding：当前页面自身所属的平台，不重复搬运自己的板块（iOS 同名参数）。
async function homeFeedSectionsHTML(excluding){
  const set=homeFeedSanitize();
  const blocks=homeFeedOrderList().filter(id=>set.has(id)&&id!==excluding);
  return (await Promise.all(blocks.map(homeFeedBlockHTML))).join('');
}
function shelf(title,items,kind='playlist',action=null){if(!items.length)return '';return `<section class="section"><div class="section-head"><h2>${e(title)}</h2>${action?button('查看全部 '+icon('chevron'),action):''}</div><div class="shelf">${items.map(x=>card(x,kind)).join('')}</div></section>`;}
async function cached(key,loader){
  if(cache.has(key))return cache.get(key);
  const disk=readDiskCache(key);
  if(disk!==undefined){
    cache.set(key,disk);
    return disk;
  }
  const session=sessionGeneration,value=await loader();
  if(session===sessionGeneration&&value!=null){
    cache.set(key,value);
    writeDiskCache(key,value);
  }
  return value;
}
function fmPage(){
  const head=header('漫游');
  if(!player.fm&&!loggedIn&&!isQQMode()&&!isExtraMode())return head+`<div class="fm-empty">${loginPrompt('登录后开启私人漫游','根据你的口味，发现下一首好音乐','fm')}</div>`;
  const t=player.fm?(player.queue[player.index]||null):null;
  const src=imageURL(t?.cover,coverSize('fm-cover'));
  const idleSub=isExtraMode()?(extraAccount.platform==='qishui'?'汽水场景漫游':platformFullName(extraAccount.platform)+'私人漫游'):(isQQMode()?'QQ 音乐随心漫游':'根据你的口味漫游好音乐');
  return head+`<div class="fm-content${player.fm?'':' fm-idle'}" data-fm-track="${e(t?.id??'')}">
    <div class="fm-cover" data-artwork="${e(src)}">${cover(t?.cover,'fm-art')}</div>
    <div class="stack fm-meta"><h2>${e(t?.name??'私人漫游')}</h2><p class="secondary">${e(t?.artist??idleSub)}</p></div>
    ${player.fm?`<div class="fm-controls">${round(isTrackLiked(t)?'heartFill':'heart',()=>likeTrack(player.queue[player.index]||t),isTrackLiked(t)?'取消收藏':'收藏',isTrackLiked(t)?'accent':'').replace('<button ','<button data-np-like="1" ')}${button(icon(transportPlaying()?'pause':'play'),()=>control('toggle'),'play-main',transportPlaying()?'暂停':'播放')}${round('next',()=>control('next'),'下一首')}</div><div class="fm-lyrics" id="fm-lyrics"></div>`:button(icon('fm')+' 开始漫游',()=>startFM(),'primary pill')}
    </div>`;
}
const fmMotion=()=>!matchMedia('(prefers-reduced-motion: reduce)').matches;
let fmArtworkTicket=0;
async function updateFmArtwork(host,url){
  const src=imageURL(url,coverSize('fm-cover'));
  if(host.dataset.artwork===src)return;
  host.dataset.artwork=src;
  const ticket=++fmArtworkTicket;
  const old=host.lastElementChild;
  if(src&&old?.getAttribute('src')===src)return;
  let next;
  if(src){
    next=new Image();
    next.alt='';next.referrerPolicy='no-referrer';next.src=src;
    try{await next.decode();}catch{next=null;}
  }
  if(!host.isConnected||ticket!==fmArtworkTicket)return;
  if(!next){next=document.createElement('span');next.className='placeholder';next.innerHTML=icon('music');}
  // 新图解码前不碰旧封面；淡入时旧封面保持不透明，避免露出底色。
  host.replaceChildren(...(old?[old]:[]));
  host.append(next);
  if(old&&fmMotion()){
    next.animate([{opacity:0},{opacity:1}],{duration:240,easing:'ease-out'}).finished.then(()=>old.remove(),()=>{});
  }else old?.remove();
}
function wireFmSwipe(stage=$('#page .fm-content')){
  if(!stage||stage.dataset.swipeWired)return;
  stage.dataset.swipeWired='1';
  const coverEl=stage.querySelector('.fm-cover');
  if(!coverEl)return;
  let sx=0,sy=0,st=0,axis=null,dx=0;
  const reset=()=>{
    coverEl.style.transition=fmMotion()?'transform .24s cubic-bezier(.22,1,.36,1)':'none';
    coverEl.style.transform='translate3d(0,0,0)';
  };
  stage.addEventListener('touchstart',ev=>{
    if(!player.fm||ev.touches.length!==1||ev.target.closest('button'))return;
    const t=ev.touches[0];sx=t.clientX;sy=t.clientY;st=performance.now();axis='pending';dx=0;
  },{passive:true});
  stage.addEventListener('touchmove',ev=>{
    if(!axis||!player.fm||ev.touches.length!==1)return;
    const t=ev.touches[0];dx=t.clientX-sx;const dy=t.clientY-sy;
    if(axis==='pending'){
      if(Math.max(Math.abs(dx),Math.abs(dy))<14)return;
      if(Math.abs(dx)<=Math.abs(dy)*1.15){axis=null;return;}
      axis='x';coverEl.style.transition='none';
    }
    if(ev.cancelable)ev.preventDefault();
    const hasPrev=!!(player.radioPrev&&typeof player.radioPrev==='object');
    const allowed=dx<0||hasPrev;
    const shift=allowed?Math.max(-110,Math.min(110,dx*0.55)):Math.max(-24,Math.min(24,dx*0.18));
    coverEl.style.transform=`translate3d(${shift}px,0,0)`;
  },{passive:false});
  stage.addEventListener('touchend',ev=>{
    const horiz=axis==='x';axis=null;
    if(!horiz)return;
    if(ev.cancelable)ev.preventDefault();
    const speed=Math.abs(dx)/Math.max(1,performance.now()-st);
    const commit=Math.abs(dx)>=48||(Math.abs(dx)>=18&&speed>.5);
    const hasPrev=!!(player.radioPrev&&typeof player.radioPrev==='object');
    reset();
    if(!commit||!dx)return;
    if(dx<0)void control('next');
    else if(hasPrev)void control('previous');
  },{passive:false});
  stage.addEventListener('touchcancel',()=>{if(axis==='x')reset();axis=null;},{passive:true});
}
function syncFmPage(){
  if(route.kind!=='fm')return;
  const stage=$('#page .fm-content');
  if(!stage||stage.classList.contains('fm-idle')===!!player.fm){render();return;}
  wireFmSwipe(stage);
  const t=player.queue[player.index];
  if(!player.fm||!t)return;
  if(stage.dataset.fmTrack!==String(t.id)){
    stage.dataset.fmTrack=String(t.id);
    const meta=stage.querySelector('.fm-meta');
    meta.querySelector('h2').textContent=t.name;
    meta.querySelector('p').textContent=t.artist;
    if(fmMotion())meta.animate([{opacity:.65},{opacity:1}],{duration:240,easing:'ease-out'});
    void updateFmArtwork(stage.querySelector('.fm-cover'),t.cover);
  }
  const toggle=stage.querySelector('.play-main'),label=transportPlaying()?'暂停':'播放';
  if(toggle.getAttribute('aria-label')!==label){
    toggle.setAttribute('aria-label',label);
    toggle.innerHTML=icon(transportPlaying()?'pause':'play');
  }
}
async function startStyleRadio(track){
  const seed=markCurrentOfficial(track,false),deck=player.deck??0;
  const intent=++playbackIntent;
  await native('control',{action:'styleRadio',queue:[seed],deck});
  if(intent!==playbackIntent)return;
  queueOrigins.delete(deck);
  PlaybackLive=true;
}
async function startFM(platform=activePlatform(),scene=null){
  ++playbackIntent;
  PlaybackLive=true;
  await native('control',{action:'radio',platform,sceneMode:scene?.mode||'default',sceneId:scene?.sceneId??-1});
}
function fmTrash(){return control('radioTrash');}

const QISHUI_MODE_MOODS=[
  {c:['#18a83a','#9ad03a','#0b5a2c','#22b3a0'],m:['default','chill','lying_flat']},
  {c:['#00b596','#7fe8c8','#045e5c','#2fb9de'],m:['fresh','calm','heal','clean_up']},
  {c:['#0a8bff','#5fd6ff','#00409e','#1fc9c0'],m:['beach','travel','bath','fish']},
  {c:['#2b6bff','#85b8ff','#0b2a94','#6a63ff'],m:['commute','car_mode','english']},
  {c:['#3b3fd8','#8f7bff','#140f5e','#6a35d0'],m:['night_time','bedtime','slow_motion']},
  {c:['#12799c','#55c2d6','#07324f','#2a5fb8'],m:['focus','library','non_vocal']},
  {c:['#3a5fc0','#8fa3e8','#14204f','#6a4fb0'],m:['emo','breakup','rain']},
  {c:['#8a2bff','#ff4fd8','#2a0a7a','#2296ff'],m:['electronic','game','dj','douyin_roam']},
  {c:['#c81f9e','#ff7ab8','#4a0a6b','#7a2be0'],m:['ktv','drunk','rnb']},
  {c:['#ff3f7f','#ff9eb8','#a0104f','#ff6f61'],m:['familiar','love_song','sweet_girl','kpop','jpop']},
  {c:['#ff3b1f','#ff9a3d','#9a0a14','#f0386b'],m:['sport','rock','rap']},
  {c:['#ff8a00','#ffcb3a','#b83a00','#ff5f3a'],m:['happy','get_up','lucky','child']},
  {c:['#c8662b','#f2b26a','#66280f','#b8452f'],m:['folk','country','nostalgic','classic']},
  {c:['#d6283a','#f2a65a','#6e0f1e','#c8502b'],m:['chinese_style','cantonese']}
];
const QISHUI_MOOD_INDEX=Object.fromEntries(QISHUI_MODE_MOODS.flatMap((x,i)=>x.m.map(m=>[m,i])));
const QISHUI_MODE_ICON_NAMES=new Set([
  'default','familiar','fresh','scene_mode_bath','scene_mode_beach','scene_mode_bedtime',
  'scene_mode_breakup','scene_mode_calm','scene_mode_cantonese','scene_mode_car_mode',
  'scene_mode_child','scene_mode_chill','scene_mode_chinese_style','scene_mode_classic',
  'scene_mode_clean_up','scene_mode_commute','scene_mode_country','scene_mode_dj',
  'scene_mode_douyin_roam','scene_mode_drunk','scene_mode_electronic','scene_mode_emo',
  'scene_mode_english','scene_mode_fish','scene_mode_focus','scene_mode_folk',
  'scene_mode_game','scene_mode_get_up','scene_mode_happy','scene_mode_heal',
  'scene_mode_jpop','scene_mode_kpop','scene_mode_ktv','scene_mode_library',
  'scene_mode_love_song','scene_mode_lucky','scene_mode_lying_flat','scene_mode_night_time',
  'scene_mode_non_vocal','scene_mode_nostalgic','scene_mode_rain','scene_mode_rap',
  'scene_mode_rnb','scene_mode_rock','scene_mode_slow_motion','scene_mode_sport',
  'scene_mode_sweet_girl','scene_mode_travel'
]);
function qishuiModeIconURL(mode){
  const m=String(mode||'default');
  if(QISHUI_MODE_ICON_NAMES.has(m))return `/qishui-mode-icons/${m}.png`;
  if(QISHUI_MODE_ICON_NAMES.has('scene_mode_'+m))return `/qishui-mode-icons/scene_mode_${m}.png`;
  return '/qishui-mode-icons/default.png';
}
function qishuiModeMood(mode){
  const raw=String(mode||'default');
  const name=raw.startsWith('scene_mode_')?raw.slice(11):raw;
  let hash=0;
  for(let i=0;i<name.length;i++)hash=((hash*31)+name.charCodeAt(i))&0xffff;
  const idx=name in QISHUI_MOOD_INDEX?QISHUI_MOOD_INDEX[name]:(hash%QISHUI_MODE_MOODS.length);
  return {colors:QISHUI_MODE_MOODS[idx].c,turn:(hash%8)*45};
}
function qishuiModeIndicator(mode){
  const selected=player.fm&&player.radioPlatform==='qishui'&&player.radioScene===mode;
  const pending=selected&&player.loading;
  const active=selected&&!pending;
  const ind=pending
    ?'<span class="qs-mode-ind"><span class="spinner"></span></span>'
    :(active?`<span class="qs-mode-ind">${player.playing?'<span class="qs-mode-bars"><i></i><i></i><i></i></span>':icon('pause')}</span>`:'');
  return {active,pending,ind};
}
function qishuiModeCardHTML(s){
  const {colors:[p0,p1,p2,p3],turn}=qishuiModeMood(s.mode);
  const {active,pending,ind}=qishuiModeIndicator(s.mode);
  const bg=`<span class="qs-mode-bg" style="background:linear-gradient(135deg,${p0},${p3})">`+
    `<span class="qs-mode-clouds" style="rotate:${turn}deg;background:radial-gradient(ellipse 75% 40% at 78% 26%,${p1},transparent 72%),radial-gradient(ellipse 80% 44% at 70% 72%,${p3},transparent 72%),radial-gradient(ellipse 60% 17% at 40% 54%,${p2},transparent 72%),radial-gradient(ellipse 90% 30% at 30% 24%,${p0},transparent 72%)"></span>`+
    `<span class="qs-mode-shade" style="background:radial-gradient(circle at 0% 0%,${p2}59,transparent 70%),linear-gradient(to bottom,transparent 40%,${p2}b3 100%)"></span></span>`;
  return button(`${bg}<img class="qs-mode-img" src="${qishuiModeIconURL(s.mode)}" alt="" loading="lazy" decoding="async"><span class="qs-mode-state" data-mode="${e(s.mode)}">${ind}</span><span class="qs-mode-title">${e(s.title)}</span>`,()=>playQishuiScene(s),`qs-mode-tile${active?' active':''}${pending?' pending':''}`,s.title);
}
function playQishuiScene(scene){return startFM('qishui',scene);}

function extraDiscoveryCard(item,kind='playlist'){
  const base=card({...item,playCount:0,copywriter:item.updateFrequency||''},kind,'explore-cover');
  if(kind!=='playlist')return base;
  const playAll=async()=>{
    const session=sessionGeneration,intent=++playbackIntent;
    try{
      const result=await native('extraPlaylistDetail',{id:String(item.id),isToplist:!!item.isToplist,listId:item.listId||'',specialId:item.specialId||'',sourceType:item.sourceType||0,platform:item.platform});
      if(session!==sessionGeneration||intent!==playbackIntent)return;
      const tracks=uniqueTracks(result?.tracks||[]);
      if(tracks.length)await play(tracks,0,intent,{playlistOrigin:queueOriginForRoute({
        kind:'playlist',id:item.id,platform:item.platform,isToplist:!!item.isToplist,name:item.name,
        listId:item.listId,specialId:item.specialId,sourceType:item.sourceType,fromRecommendation:true
      },item.name||result?.name)});
      else toast('暂无歌曲');
    }catch(err){if(session===sessionGeneration)errorToast(err);}
  };
  return `<div class="extra-discovery-card">${base}${round('play',playAll,`播放 ${item.name}`,'extra-shelf-play')}</div>`;
}
function extraShelf(title,items,kind='playlist'){
  if(!items.length)return '';
  return `<section class="section"><div class="section-head"><h2>${e(title)}</h2></div><div class="shelf extra-cover-shelf">${items.map(x=>x.isRadio?extraRadioCard(x):extraDiscoveryCard(x,kind)).join('')}</div></section>`;
}

// 汽水「精选电台」不是普通歌单，走 extraQishuiRadioTracks 取歌；视觉与歌单卡一致。
function extraRadioCard(item){
  const pic=item.coverUrl||item.coverImgUrl||'';
  const subtitle=item.subtitle||'';
  const open=()=>navigate({kind:'playlist',id:item.id,platform:'qishui',name:item.name,coverUrl:pic,isRadio:true,trackCount:item.trackCount||0});
  return button(`<div class="artwork">${cover(pic,'explore-cover')}${item.trackCount?`<span class="play-count">${icon('play')}${count(item.trackCount)}</span>`:''}</div><div class="card-title">${e(item.name)}</div>${subtitle?`<div class="card-subtitle">${e(subtitle)}</div>`:''}`,open,'card playlist');
}
function extraSongShelf(title,tracks){
  const columns=[];
  for(let i=0;i<Math.min(tracks.length,18);i+=3){
    columns.push(`<div class="extra-song-column">${tracks.slice(i,Math.min(i+3,18)).map((t,offset)=>button(`${cover(t.cover,'extra-song-cover')}<span><strong>${e(t.name)}</strong><small>${e(t.artist)}</small></span>`,homeSongAction(tracks,i+offset),'extra-song-row',t.name)).join('')}</div>`);
  }
  return `<section class="section"><div class="section-head"><h2>${e(title)}</h2></div><div class="shelf extra-song-shelf">${columns.join('')}</div></section>`;
}
// 扩展平台首页的板块渲染：只产 sections HTML，不带 header / 快捷入口，供首页与推荐页复用。
function extraSectionsHTML(sections,platform){
  return sections.map(({slot,title,songs,playlists,kind})=>{
    if(songs)return extraSongShelf(title,songs);
    const items=playlists.map(item=>({...item,platform}));
    return extraShelf(title,slot==='charts'?items.map(asChartPlaylist):items,kind);
  }).join('');
}
// 各扩展平台「推荐页全部板块」的数据组装（首页与推荐页的整页搬运共用）。
function kugouHomeSections(data){
  const sections=[];
  if(data?.trending?.length)sections.push({slot:'kugouTrending',title:'近期热播',songs:uniqueTracks(data.trending)});
  if(data?.forYou?.length)sections.push({slot:'kugouForYou',title:'专属好歌',songs:uniqueTracks(data.forYou)});
  if(data?.newSongs?.length)sections.push({slot:'kugouNewSongs',title:'新歌速递',songs:uniqueTracks(data.newSongs)});
  if(data?.hiddenGems?.length)sections.push({slot:'kugouHiddenGems',title:'小众宝藏',songs:uniqueTracks(data.hiddenGems)});
  if(data?.charts?.length)sections.push({slot:'charts',title:'排行榜',playlists:data.charts});
  if(data?.playlists?.length)sections.push({slot:'recommendedPlaylists',title:'推荐歌单',playlists:data.playlists});
  sections.push({slot:'newAlbums',title:'新碟上架',playlists:data?.newAlbums||[],kind:'album'},
    {slot:'topArtists',title:'推荐歌手',playlists:data?.topArtists||[],kind:'artist'});
  return sections;
}
function bodianHomeSections(data){
  const sections=[];
  if(data?.encounterSongs?.length)sections.push({slot:'bodianEncounterSongs',title:'偶遇心动单曲',songs:uniqueTracks(data.encounterSongs)});
  if(data?.similarSongs?.length)sections.push({slot:'bodianSimilarSongs',title:'心动收藏相似推荐',songs:uniqueTracks(data.similarSongs)});
  if(data?.charts?.length)sections.push({slot:'charts',title:'排行榜',playlists:data.charts});
  if(data?.personalPlaylists?.length)sections.push({slot:'bodianPersonalPlaylists',title:'个性化歌单',playlists:data.personalPlaylists});
  if(data?.treasurePlaylists?.length)sections.push({slot:'bodianTreasurePlaylists',title:'宝藏歌单库',playlists:data.treasurePlaylists});
  if(data?.themePlaylists?.length)sections.push({slot:'bodianThemePlaylists',title:'你的主题歌单',playlists:data.themePlaylists});
  return sections;
}
function spotifyHomeSections(data){
  const sections=[];
  if(data?.madeSections?.length){
    data.madeSections.forEach(s=>{if(s?.playlists?.length)sections.push({slot:'recommendedPlaylists',title:s.title||'为你打造',playlists:s.playlists});});
  }else if(data?.madeForYou?.length){
    sections.push({slot:'recommendedPlaylists',title:'为你打造',playlists:data.madeForYou});
  }else if(data?.playlists?.length){
    sections.push({slot:'recommendedPlaylists',title:'推荐歌单',playlists:data.playlists});
  }
  if(data?.similarSongs?.length)sections.push({slot:'similarSongs',title:'和你喜欢的歌相似',songs:uniqueTracks(data.similarSongs)});
  if(data?.newAlbums?.length)sections.push({slot:'newAlbums',title:'新专辑',playlists:data.newAlbums,kind:'album'});
  return sections;
}
function appleMusicHomeSections(data){
  const sections=[];
  if(data?.madeSections?.length){
    data.madeSections.forEach(s=>{if(s?.playlists?.length)sections.push({slot:'recommendedPlaylists',title:s.title||'为你推荐',playlists:s.playlists});});
    if(sections.length<2&&data?.playlistSections?.length){
      data.playlistSections.slice(0,2).forEach(s=>{if(s?.playlists?.length)sections.push({slot:'recommendedPlaylists',title:s.title||'热门歌单',playlists:s.playlists});});
    }
  }else if(data?.playlistSections?.length){
    data.playlistSections.slice(0,3).forEach(s=>{if(s?.playlists?.length)sections.push({slot:'recommendedPlaylists',title:s.title||'热门歌单',playlists:s.playlists});});
  }
  if(data?.songs?.length)sections.push({slot:'similarSongs',title:'热门歌曲',songs:uniqueTracks(data.songs)});
  if(data?.albums?.length)sections.push({slot:'newAlbums',title:'热门专辑',playlists:data.albums,kind:'album'});
  return sections;
}
function qishuiHomeSectionsHTML(data){
  const scenes=data?.scenes?.length?data.scenes:[{title:'默认推荐',mode:'default',sceneId:-1},{title:'熟悉模式',mode:'familiar',sceneId:-1},{title:'新鲜模式',mode:'fresh',sceneId:-1}];
  const modesHTML=`<section class="section"><div class="section-head"><h2>听歌模式</h2></div><div class="qs-mode-shelf">${scenes.map(qishuiModeCardHTML).join('')}</div></section>`;
  const chartsHTML=extraShelf('排行榜',(data?.charts||[]).map(item=>asChartPlaylist({...item,platform:'qishui'})));
  const radiosHTML=extraShelf('精选电台',data?.radios||[]);
  return modesHTML+chartsHTML+radiosHTML;
}
function qqHomeSections(data){
  const sections=[];
  if(data?.playlists?.length)sections.push({slot:'recommendedPlaylists',title:'推荐歌单',playlists:data.playlists});
  if(data?.newSongs?.length)sections.push({slot:'regionalHits',title:'新歌首发',songs:uniqueTracks(data.newSongs)});
  if(data?.charts?.length)sections.push({slot:'charts',title:'巅峰榜',playlists:data.charts});
  return sections;
}
function qqHomeSectionsHTML(data,signedIn){
  return homeBodyHTML(qqHomeSections(data),[null,null,{albums:data?.newAlbums||[]},{artists:data?.topArtists||[]}],signedIn,{platform:'qq'});
}

async function homePage(ticket,session){
  if(homeFeedMulti())return homeFeedPageHTML();
  const platform=activePlatform();
  const feed=await homeFeedSectionsHTML(platform);
  const body=await homeFeedPlatformBody(platform);
  if(ticket!==renderID||session!==sessionGeneration)return '';
  if(!body&&!feed)throw new Error('网络连接失败');
  return header('推荐',round('search',openSearchFromLibrary,'搜索','search-button glass'))+feed+body;
}
function loadHomeDailyCovers(page){
  const session=sessionGeneration;
  for(const card of page.querySelectorAll('.feature-daily')){
    const platform=card.closest('.feature-shelf').dataset.platform;
    void (async()=>{
      try{
        const first=(await dailyRecommendation(platform)).tracks[0];
        if(session!==sessionGeneration||!card.isConnected)return;
        const src=imageURL(first?.cover||first?.album?.picUrl,512);
        const old=card.querySelector('.feature-daily-art');
        if(old?.getAttribute('src')===src)return;
        old?.remove();
        if(!src)return;
        const image=new Image();
        image.className='feature-daily-art';
        image.alt='';
        image.referrerPolicy='no-referrer';
        image.src=src;
        await image.decode();
        if(session!==sessionGeneration||!card.isConnected)return;
        card.prepend(image);
      }catch{/* Missing artwork leaves the theme gradient visible. */}
    })();
  }
}
function homeShortcutCards(platform,heartbeat=false){
  if(platform==='qishui')return '';
  const showHeartbeat=!!(heartbeat&&platform==='netease');
  const cards=[
    ['daily','符合你口味的新鲜好歌','calendar',()=>navigate({kind:'daily',platform})],
    ['privateFM','根据你的口味漫游好音乐','fm',()=>startFM(platform)],
    ...(showHeartbeat?[['heartbeat','从喜欢的歌开始','heart',startHeart]]:[]),
  ];
  return cards.length?`<section class="section"><div class="shelf feature-shelf" data-platform="${e(platform)}">${cards.map(([slot,sub,name,fn])=>button(`${icon(name)}<strong>${HOME_CARD_TITLES[slot]}</strong><small>${sub}</small>`,fn,slot==='daily'?'feature feature-daily':slot==='privateFM'?'feature feature-roaming':'feature')).join('')}</div></section>`:'';
}
function homeBodyHTML(sections,values,signedIn,{platform=activePlatform()}={}){
  let left=homeShortcutCards(platform,signedIn&&platform==='netease'&&activePlatform()==='netease');
  let right='';
  if(sections.length){
    // 竖屏单列：按板块顺序直接排（CSS 下 .home-cols/.home-col 是 display:contents，
    // DOM 顺序就是视觉顺序）；横屏两栏时才按序号分到左右，与 iOS 侧一致。
    const wide=window.matchMedia('(min-aspect-ratio: 1/1)').matches&&window.innerWidth>=540;
    if(wide){
      left+=sections.filter((_,i)=>i%2===0).map(section=>homeSectionHTML(section,platform)).join('');
      right+=sections.filter((_,i)=>i%2===1).map(section=>homeSectionHTML(section,platform)).join('');
    }else{
      left+=sections.map(section=>homeSectionHTML(section,platform)).join('');
    }
  }
  // 新碟上架 / 推荐歌手：不在参考实现的九板块里，本项目保留，固定在九板块之后。
  right+=shelf(HOME_EXTRA_TITLES.newAlbums,values[2]?.albums||[],'album');
  right+=shelf(HOME_EXTRA_TITLES.topArtists,(values[3]?.list?.artists||values[3]?.artists||[]).slice(0,6),'artist');
  return `<div class="home-cols"><div class="home-col">${left}</div><div class="home-col">${right}</div></div>`;
}
const EXTRA_EXPLORE_CATEGORIES={
  kugou:['推荐','最热','最新','热藏','飙升'],
  qishui:['全部','推荐歌单'],
  bodian:['全部','推荐歌单','流行','网红','动漫','古风','金曲','民谣','摇滚','电音','嘻哈','老歌'],
  spotify:['推荐歌单'],
  applemusic:['热门歌单'],
};
async function extraExploreLoad(platform,category,previous){
  const request={platform,category,offset:previous?.offset||0,exposureIds:previous?.exposureIds||[]};
  const response=await native('extraExplore',request).catch(()=>{throw new Error('暂未取得歌单');});
  const incoming=response?.playlists||[],playlists=[...(previous?.playlists||[])];
  const seen=new Set(playlists.map(x=>String(x.id)));
  for(const item of incoming){const id=String(item.id);if(!seen.has(id)){seen.add(id);playlists.push(item);}}
  const exposureIds=[...new Set([...request.exposureIds,...(response?.exposureIds||[])])];
  return {playlists,exposureIds,offset:request.offset+30,
    more:!!response?.more&&playlists.length>(previous?.playlists.length||0)&&
      (platform!=='qishui'||exposureIds.length>request.exposureIds.length)};
}
function exploreScope(platform){
  if(platform===activePlatform()){
    if(loggedIn)return String(accountOwner()||'active');
    if(isQQMode())return qqAccount.uin;
    if(isExtraMode())return extraAccount.id;
  }
  const saved=homeAccountSlot(platform);
  return saved?.id||saved?.accountId||'guest';
}
function extraExploreKey(platform,category){return `explore:${platform}:${exploreScope(platform)}:${category}`;}
function extraExploreShelf(platform,category,data,error){
  const open=()=>navigate({kind:'extraExploreCategory',category,platform});
  const load=async event=>{
    const anchor=event.target.closest("button");
    if(anchor.disabled)return;
    const ticket=renderID,section=anchor.closest('section'),scroller=section?.querySelector('.shelf'),x=scroller?.scrollLeft||0;
    anchor.disabled=true;
    try{
      const next=await extraExploreLoad(platform,category,data);
      if(ticket!==renderID)return;
      cache.set(extraExploreKey(platform,category),next);
      section.outerHTML=extraExploreShelf(platform,category,next);
      const nextShelf=[...document.querySelectorAll('.extra-explore-shelf')].find(n=>n.dataset.category===category)?.querySelector('.shelf');
      if(nextShelf)nextShelf.scrollLeft=x;
    }catch(err){if(ticket===renderID)errorToast(err);}
    finally{anchor.disabled=false;}
  };
  const more=platform==='qishui'&&data?.more?button('加载更多',load,'extra-shelf-more'):'';
  const contents=data?.playlists?.length?`<div class="shelf extra-cover-shelf">${data.playlists.map(x=>extraDiscoveryCard(x)).join('')}${more}</div>`:
    `<div class="extra-shelf-empty">${error?e(error.message||'加载失败')+' '+button('重试',load,'muted-button'):'暂无歌单'}</div>`;
  return `<section class="section extra-explore-shelf" data-category="${e(category)}"><div class="section-head"><h2>${e(category)}</h2>${button('查看全部 '+icon('chevron'),open)}</div>${contents}</section>`;
}
async function extraExploreCategoryPage(){
  const current=route,key=extraExploreKey(current.platform,current.category);
  const data=await cached(key,()=>extraExploreLoad(current.platform,current.category));
  if(route!==current)return '';
  return header(current.category)+`<div class="grid extra-explore-grid">${data.playlists.map(x=>extraDiscoveryCard(x)).join('')}</div>`+
    (!data.playlists.length?empty('暂无歌单'):'')+
    (data.more?button('加载更多',async event=>{
      const anchor=event.target.closest('button'),ticket=renderID;
      anchor.disabled=true;
      try{
        const next=await extraExploreLoad(current.platform,current.category,cache.get(key)||data);
        if(route!==current||ticket!==renderID)return;
        const previous=cache.get(key)||data;
        cache.set(key,next);
        $('.extra-explore-grid').insertAdjacentHTML('beforeend',next.playlists.slice(previous.playlists.length).map(x=>extraDiscoveryCard(x)).join(''));
        if(!next.more)anchor.remove();
      }catch(err){if(ticket===renderID)errorToast(err);}
      finally{anchor.disabled=false;}
    },'load-more'):'');
}
let explorePlatform='';
const exploreCategories=new Map();
async function explorePage(){
  const platforms=enabledDiscoveryPlatforms();
  const preferred=explorePlatform||activePlatform();
  const platform=platforms.includes(preferred)?preferred:(platforms.includes(activePlatform())?activePlatform():platforms[0]),ticket=renderID;
  const extra=Object.prototype.hasOwnProperty.call(EXTRA_EXPLORE_CATEGORIES,platform),title=extra?'探索':'精选';
  const tabs=discoveryPlatformTabs(platforms,platform,id=>{explorePlatform=id;render();},'精选与探索平台');
  const head=header(title,'',tabs);
  if(platform==='spotify'||platform==='applemusic'){
    try{
      const data=await cached('extra-home:'+platform,()=>native('extraHome',{platform}));
      if(ticket!==renderID||route.kind!=='explore')return '';
      const shelves=platform==='spotify'
        ?(data?.homeSections?.length?data.homeSections:(data?.playlists?.length?[{title:'精选歌单',playlists:data.playlists}]:[]))
        :(data?.playlistSections?.length?data.playlistSections:(data?.playlists?.length?[{title:'热门歌单',playlists:data.playlists}]:[]));
      const albums=platform==='spotify'?(data?.newAlbums||[]):(data?.albums||[]);
      const parts=[];
      shelves.forEach(s=>{if(s?.playlists?.length)parts.push({slot:'recommendedPlaylists',title:s.title||'精选歌单',playlists:s.playlists});});
      if(albums.length)parts.push({slot:'newAlbums',title:platform==='spotify'?'新专辑':'热门专辑',playlists:albums,kind:'album'});
      return head+(parts.length?extraSectionsHTML(parts,platform):empty('暂无内容'));
    }catch(err){
      if(ticket!==renderID||route.kind!=='explore')return '';
      return head+empty(err?.message||'加载失败');
    }
  }
  if(extra){
    const results=await Promise.all(EXTRA_EXPLORE_CATEGORIES[platform].map(async category=>{
      try{return [category,await cached(extraExploreKey(platform,category),()=>extraExploreLoad(platform,category))];}
      catch(err){return [category,null,err];}
    }));
    if(ticket!==renderID||route.kind!=='explore')return '';
    return head+results.map(([category,data,err])=>extraExploreShelf(platform,category,data,err)).join('');
  }
  const selected=exploreCategories.get(platform)||'全部',key=extraExploreKey(platform,selected);
  const load=async offset=>{
    if(platform==='qq')return native('qqExplore',{category:selected,offset});
    const request=await neteaseDiscoveryRequest();
    const [path,payload]=selected==='排行榜'?['/toplist']:selected==='推荐歌单'
      ?['/personalized/playlist',{limit:100}]:selected==='精品歌单'
        ?['/playlist/highquality/list',{cat:'全部',limit:50,lasttime:offset}]
        :['/playlist/list',{cat:selected,order:'hot',limit:50,offset,total:true}];
    try{
      const data=await request(path,payload);
      if(request===api||data?.code===200)return data;
    }catch(err){if(request===api)throw err;}
    return api(path,payload);
  };
  const categoriesHTML=`<div class="chips" role="tablist">${categories.map(c=>button(e(c),()=>{exploreCategories.set(platform,c);render();},`chip ${selected===c?'active':''}`,c)).join('')}</div>`;
  const cards=items=>items.map(item=>card({...item,platform,isToplist:selected==='排行榜'},'playlist','explore-cover')).join('');
  try{
    const r=await cached(key,()=>load(0));
    if(ticket!==renderID)return '';
    let items=r?.playlists||r?.result||r?.list||[];
    let offset=platform==='netease'&&selected==='精品歌单'?(r?.lasttime||0):items.length;
    const more=r?.more&&selected!=='排行榜'&&(platform==='qq'||selected!=='推荐歌单');
    return head+categoriesHTML+`<div class="grid">${cards(items)}</div>`+(!items.length?empty('暂无歌单'):'')+(more?button('加载更多',async event=>{
      const anchor=event.currentTarget||event.target.closest('button');
      anchor.disabled=true;
      try{
        const page=await load(offset);
        if(ticket!==renderID)return;
        const incoming=page?.playlists||page?.result||page?.list||[],seen=new Set(items.map(x=>String(x.id)));
        const additions=incoming.filter(x=>{const id=String(x.id);if(seen.has(id))return false;seen.add(id);return true;});
        items=[...items,...additions];
        offset=platform==='netease'&&selected==='精品歌单'?(page?.lasttime||0):offset+incoming.length;
        $('#page .grid').insertAdjacentHTML('beforeend',cards(additions));
        if(!page?.more||!additions.length)anchor.remove();
      }catch(err){if(ticket===renderID)errorToast(err);}
      finally{anchor.disabled=false;}
    },'load-more'):'');
  }catch{
    return head+categoriesHTML+empty('暂未取得该平台内容','可以重试或切换其他平台','wifi',button('重试',()=>render(),'muted-button'));
  }
}
function trackRow(t,i,items,numbered=false,queue=false){
  const current=t.id===player.queue[player.index]?.id;
  return `<div class="track-row ${current?'current':''}" data-track-id="${t.id}">${button(`${numbered?`<span class="track-number">${current?icon('music'):i+1}</span>`:cover(t.cover,'track-cover')}<span class="track-info"><strong>${e(t.name)}</strong><small>${t.fee===1?'<span class="vip">VIP</span>':''}${e(t.artist)}${t.album?.name?' · '+e(t.album.name):''}${t.bytes?' · '+sizeText(t.bytes):''}${t.quality?` · ${e(trackQualityLabel(t)||t.quality)}`:''}</small></span>`,()=>queue?play(player.queue,i):play(items,i),'track-main',`播放 ${t.name}`)}${round('more',()=>trackMenu(t,i,()=>queue?play(player.queue,i):play(items,i)),'歌曲菜单')}</div>`;
}

const DOWNLOAD_SORTS=[['name','按名称'],['size','按大小'],['newest','从新到旧'],['oldest','从旧到新']];
async function downloadsPage(){
  const raw=(await native('downloads')).map(x=>({...track(x),bytes:x.bytes,quality:x.quality||'',downloadedAt:x.downloadedAt||0}));
  const order=prefs.downloadSort||'name';
  const sorted=raw.slice().sort((a,b)=>{
    if(order==='size')return (b.bytes||0)-(a.bytes||0);
    if(order==='newest')return (b.downloadedAt||0)-(a.downloadedAt||0);
    if(order==='oldest')return (a.downloadedAt||0)-(b.downloadedAt||0);
    return String(a.name).localeCompare(String(b.name),'zh-Hans-CN');
  });
  const chips=DOWNLOAD_SORTS.map(([k,label])=>button(label,()=>{prefs.downloadSort=k;savePrefs();render();},`chip ${order===k?'active':''}`)).join('');
  const body=sorted.length?songPageTools()+tracksHTML(sorted):empty('还没有下载歌曲','在歌曲菜单中选择下载，离线时也能播放。','download');
  return header(route.name||'已下载',round('gear',openStorage,'存储空间'))+`<div class="chip-row download-sort">${chips}</div>`+body;
}
function qualityOptionsForPlatform(p){
  if(p==='qq')return QQ_QUALITY_OPTIONS;
  if(p==='kugou')return KUGOU_QUALITY_OPTIONS;
  if(p==='qishui')return QISHUI_QUALITY_OPTIONS;
  if(p==='bodian')return BODIAN_QUALITY_OPTIONS;
  return QUALITY_OPTIONS;
}
function currentQualityOptions(){
  return qualityOptionsForPlatform(activePlatform());
}
function customSourceTokenToQuality(tok){
  const t=String(tok||'').toLowerCase();
  if(t==='128k')return 'standard';
  if(t==='320k')return 'exhigh';
  if(t==='flac')return 'lossless';
  if(t==='flac24bit'||t==='hires')return 'hires';
  if(['jyeffect','atmos','dolby','viper_clear'].includes(t))return 'jyeffect';
  if(['sky','atmos_plus','atmos_2','viper_atmos'].includes(t))return 'sky';
  if(['jymaster','master','viper_tape'].includes(t))return 'jymaster';
  return 'exhigh';
}
function lxKeyToPlatform(k){
  const t=String(k||'').toLowerCase();
  if(t==='wy')return 'netease';
  if(t==='tx')return 'qq';
  if(t==='kg')return 'kugou';
  if(t==='kw')return 'bodian';
  if(t==='qs'||t==='qsvip')return 'qishui';
  return '';
}
function platformToLxKey(p){
  if(p==='netease')return 'wy';
  if(p==='qq')return 'tx';
  if(p==='kugou')return 'kg';
  if(p==='bodian')return 'kw';
  if(p==='qishui')return 'qs';
  return '';
}
const CUSTOM_QQ_QUALITY_OPTIONS=[['standard','标准'],['exhigh','HQ 高品质'],['lossless','SQ 无损'],['hires','Hi-Res'],['jyeffect','臻品音质'],['sky','臻品全景声'],['jymaster','臻品母带 2.0']];
const CUSTOM_KG_QUALITY_OPTIONS=[['standard','标准'],['exhigh','高品'],['lossless','无损'],['hires','Hi-Res'],['jyeffect','蝰蛇超清'],['sky','蝰蛇全景声'],['jymaster','蝰蛇母带']];
function customSourceAllOptionsForPlatform(p){
  if(p==='qq')return CUSTOM_QQ_QUALITY_OPTIONS;
  if(p==='kugou')return CUSTOM_KG_QUALITY_OPTIONS;
  return QUALITY_OPTIONS;
}
function customSourceQualityOptions(scriptName,sourcePlatform){
  const effPlatform=lxKeyToPlatform(sourcePlatform)||activePlatform();
  const lxKey=platformToLxKey(effPlatform);
  const enabled=customSourcesList.filter(s=>s.isEnabled);
  const matched=scriptName?enabled.filter(s=>s.name===scriptName):enabled;
  const target=matched.length?matched:enabled;
  const supported=new Set();
  for(const s of target){
    if(s.capabilities&&typeof s.capabilities==='object'&&lxKey&&Array.isArray(s.capabilities[lxKey])){
      for(const tok of s.capabilities[lxKey])supported.add(customSourceTokenToQuality(tok));
    }
  }
  if(!supported.size){
    for(const s of target){
      if(s.capabilities&&typeof s.capabilities==='object'){
        for(const arr of Object.values(s.capabilities)){
          if(Array.isArray(arr))for(const tok of arr)supported.add(customSourceTokenToQuality(tok));
        }
      }
    }
  }
  const all=customSourceAllOptionsForPlatform(effPlatform);
  if(!supported.size)return all;
  const filtered=all.filter(([q])=>supported.has(q));
  return filtered.length?filtered:all;
}
function isPlayingDownloadedLocal(){
  // 原生服务已验证实际文件，列表可能尚未加载或属于另一账号。
  return !!player.local || (player.quality==='local'&&!player.sourcePlatform);
}
function activeQualityContext(){
  const mode=playbackSourcesState.mode||'path';
  const modeLabel=playbackSourceLabels[mode]||'自动（路径优先）';
  if(isPlayingDownloadedLocal()){
    const p=activePlatform();
    return {header:'本地下载 · 播放来源：'+modeLabel,options:qualityOptionsForPlatform(p),platform:p};
  }
  if(player.borrowed&&player.platform){
    if(PLATFORM_IDS.includes(player.platform)){
      return {header:'播放来源：'+modeLabel+' · '+platformFullName(player.platform),options:qualityOptionsForPlatform(player.platform),platform:player.platform};
    }
    return {header:'播放来源：'+modeLabel+' · '+player.platform,options:customSourceQualityOptions(player.platform,player.sourcePlatform),platform:'custom'};
  }
  if(mode==='custom'){
    const first=customSourcesList.find(s=>s.isEnabled)?.name;
    return {header:'播放来源：自定义音源'+(first?(' · '+first):''),options:customSourceQualityOptions(null,null),platform:'custom'};
  }
  const p=activePlatform();
  return {header:'播放来源：'+modeLabel+' · '+platformFullName(p),options:qualityOptionsForPlatform(p),platform:p};
}
function normalizeQualityPref(q){
  if(!q)return '';
  const p=activePlatform();
  if(p==='qq'&&q==='jyeffect')return 'sky';
  if((p==='kugou'||p==='qishui')&&['jyeffect','sky','jymaster'].includes(q))return 'hires';
  if(p==='bodian'&&['hires','jyeffect','sky','jymaster'].includes(q))return 'lossless';
  return q;
}
// Use the delivered tier, not the target or the account platform.
function actualQualityName(q){
  return {standard:'标准',higher:'高品质',exhigh:'高品质',lossless:'无损',hires:'Hi-Res',jyeffect:'高清环绕声',sky:'沉浸环绕声',jymaster:'超清母带'}[q]||'';
}
// 各平台官方叫法：同一个档位在网易云叫「超清母带」，在 QQ 叫「臻品母带 2.0」。
const QUALITY_TITLES_BY_PLATFORM={
  netease:{standard:'标准',exhigh:'极高',lossless:'无损',hires:'Hi-Res',jyeffect:'高清环绕声',sky:'沉浸环绕声',jymaster:'超清母带'},
  qq:{standard:'标准',exhigh:'HQ 高品质',lossless:'SQ 无损',hires:'Hi-Res',jyeffect:'臻品音质',sky:'臻品全景声',jymaster:'臻品母带 2.0'},
  kugou:{standard:'标准',exhigh:'高品',lossless:'无损',hires:'Hi-Res',jyeffect:'蝰蛇超清',sky:'蝰蛇全景声',jymaster:'蝰蛇母带'},
  qishui:{standard:'标准',exhigh:'极高',lossless:'无损',hires:'Hi-Res'},
  bodian:{standard:'标准',exhigh:'极高',lossless:'无损'}
};
const QUALITY_TITLES_GENERIC={standard:'标准',exhigh:'高品质',lossless:'无损',hires:'Hi-Res',jyeffect:'高清环绕声',sky:'沉浸环绕声',jymaster:'超清母带'};
// 一个档位在多个候选平台下的叫法，去重后并列显示。
function qualityTitles(q,platforms){
  if(!q)return '';
  const key=q==='higher'?'exhigh':q;
  const list=(platforms&&platforms.length)?platforms:[null];
  const names=[];
  for(const p of list){
    const name=((QUALITY_TITLES_BY_PLATFORM[p]||QUALITY_TITLES_GENERIC)[key])||'';
    if(name&&!names.includes(name))names.push(name);
  }
  return names.join(' / ');
}
// 当前这首声音实际来自哪个平台。
function playerQualityPlatforms(){
  const custom=lxKeyToPlatform(player.sourcePlatform);
  if(custom)return [custom];
  const tag=String(player.platform||'');
  if(PLATFORM_IDS.includes(tag))return [tag];
  const borrowed={'网易云':'netease','网易云音乐':'netease','QQ音乐':'qq','QQ 音乐':'qq','酷狗':'kugou','酷狗音乐':'kugou','汽水':'qishui','汽水音乐':'qishui','波点':'bodian','波点音乐':'bodian','Spotify':'spotify','Apple':'applemusic','Apple Music':'applemusic'}[tag];
  if(borrowed)return [borrowed];
  return [activePlatform()];
}
function trackQualityLabel(t){
  if(!t||!t.quality)return '';
  const own=['netease','qq','kugou','qishui','bodian','spotify','applemusic'].includes(t.platform)?t.platform:'';
  return qualityTitles(t.quality,own?[own]:[activePlatform()]);
}
function effectivePlayerQuality(){
  if(isPlayingDownloadedLocal())return player.quality;
  const cur=player.queue[player.index];
  if(activeCustomSelection&&cur&&activeCustomSelection.trackKey===customQualityTrackKey(cur)
     &&(!player.sourcePlatform||activeCustomSelection.platform===player.sourcePlatform)){
    return activeCustomSelection.quality;
  }
  return player.quality;
}
function currentQualityIcon(){
  const tier=customSourceTokenToQuality(effectivePlayerQuality());
  return tier==='jyeffect'||tier==='sky'?'surround':'amLossless';
}
function qualityBadgeIcon(name=currentQualityIcon()){
  return icon(name,'quality-'+name);
}
function currentQualityBadgeText(){
  const q=effectivePlayerQuality();
  const served=(!isPlayingDownloadedLocal()&&player.sourcePlatform)
    ? actualQualityName(q)
    : qualityTitles(q,playerQualityPlatforms());
  if(isPlayingDownloadedLocal())return served?'本地 '+served:'本地';
  return served||(player.loading?'正在获取音质…':'音质未知');
}
function tracksHTML(items,numbered=false){if(!items.length)return empty('暂无歌曲');return `<div class="track-list">${items.map((t,i)=>trackRow(t,i,items,numbered)).join('')}</div>`;}
function playlistOrderKey(id){
  const owner=loggedIn?account?.userId:(isQQMode()?('qq:'+(qqAccount.uin||'0')):(isExtraMode()?(activePlatform()+':'+(extraOwnerId()||'0')):'guest'));
  return owner!=null?'playlistOrder.'+owner+'.'+id:null;
}
let playlistReorderTimer=null,playlistPreReorder=null;
function commitPlaylistMove(id,anchor,after,playlistID=route.id){
  if(route.kind!=='playlist'||String(route.id)!==String(playlistID)||!selecting||String(detail?.id)!==String(playlistID))return;
  const next=movePlaylistTrack(listTracks,id,anchor,after);if(next===listTracks)return;
  if(!playlistPreReorder)playlistPreReorder=listTracks.slice();
  const key=playlistOrderKey(playlistID);
  if(key)try{localStorage.removeItem(key);}catch{}
  listTracks=next;
  if(detail)detail={...detail,tracks:next};
  updatePlaylistPage(detail,listTracks);
  if(detail?.isLocalPlaylist){
    const lp=findLocalPlaylist(detail.id);
    if(lp){lp.tracks=next.slice();saveLocalPlaylists();}
    playlistPreReorder=null;
    return true;
  }
  const platform=detail?.platform||(isQQMode()?'qq':isExtraMode()?activePlatform():'netease');
  let dirid=Number(detail?.dirid||0);
  if(platform==='qq'&&dirid<=0){
    if(String(qqLibrary?.likedPlaylist?.id)===String(detail?.id))dirid=Number(qqLibrary?.likedPlaylist?.dirid||201);
    else{
      const found=(qqLibrary?.createdPlaylists||[]).find(p=>String(p.id)===String(detail?.id));
      if(found?.dirid)dirid=Number(found.dirid);
    }
  }
  const trackIds=next.map(t=>Number(t.id)).filter(n=>Number.isFinite(n)&&n>0);
  const pid=detail?.id;
  clearTimeout(playlistReorderTimer);
  playlistReorderTimer=setTimeout(async()=>{
    try{
      await native('reorderPlaylistTracks',{platform,id:pid,dirid,trackIds});
      playlistPreReorder=null;
    }catch(err){
      if(playlistPreReorder&&route.kind==='playlist'&&String(route.id)===String(playlistID)){
        listTracks=playlistPreReorder;
        if(detail)detail={...detail,tracks:playlistPreReorder};
        updatePlaylistPage(detail,listTracks);
      }
      playlistPreReorder=null;
      toast('歌单排序同步失败：'+(err?.message||'请重试'));
    }
  },600);
  return true;
}
function pickKey(t){return detail?.isLocalPlaylist?localTrackKey(t):String(t.id);}
function playlistTrackRow(t,i,items,showRank=false){
  const now=player.queue[player.index];
  const current=t.allLiked?(!!now&&localTrackKey(t)===localTrackKey(now)):t.id===now?.id;
  const isDownloaded=downloaded.has(String(t.id));
  const rank=showRank?`<span class="playlist-rank${i<3?' top':''}">${i+1}</span>`:'';
  const main=`${rank}${cover(t.cover||t.album?.picUrl||t.al?.picUrl||'','playlist-track-cover')}<span class="playlist-track-info"><span class="playlist-track-title">${e(t.name)}${t.fee===1?'<span class="playlist-vip">VIP</span>':''}</span><small>${e(t.artist)}</small></span>`;
  const on=picked.has(pickKey(t));
  // 常驻 DOM、靠 .selecting 显隐：进出选择模式与勾选都只切 class，不重建整页，避免封面闪一下。
  const pick=button(on?icon('tick'):'',()=>togglePick(t),`pick${on?' on':''}`,on?'取消选择':'选择');
  const reorder=route.kind!=='playlist'?'':`<button type="button" class="playlist-reorder" aria-label="${e('调整'+t.name+'的顺序')}" aria-description="拖动，或使用上、下方向键">${icon('reorder')}</button>`;
  const heart=t.allLiked?`<span class="playlist-heart all-liked-heart" role="img" aria-label="已收藏">${icon('heart','fill-icon')}</span>`:(isTrackLiked(t)?button(icon('heart','fill-icon'),()=>likeTrack(t),'playlist-heart','取消喜欢'):'<span class="playlist-heart-space"></span>');
  return `<div class="track-row playlist-track${isDownloaded?' is-downloaded':''} ${current?'current':''}${selecting?' selecting':''}${picked.has(pickKey(t))?' picked':''}" data-track-id="${t.id}" ${detail?.isLocalPlaylist?`data-entry-key="${e(localTrackKey(t))}"`:''} data-search="${e((t.name+' '+t.artist+' '+(t.album?.name||'')).toLowerCase())}">${pick}${button(main,()=>{if(selecting){togglePick(t);return;}play(items,i);},'playlist-track-main',`播放 ${t.name}`)}${heart}${isDownloaded?`<span class="playlist-downloaded" role="img" aria-label="已下载">${icon('download')}</span>`:''}<span class="playlist-duration">${t.duration?time(t.duration):'···'}</span>${reorder}${button(icon('more'),()=>trackMenu(t,i,()=>play(items,i)),'playlist-more',`${t.name} 歌曲菜单`)}</div>`;
}
// 勾选只动当前这一行，不重绘整页。
function setPick(t,on){
  const id=pickKey(t);
  on?picked.add(id):picked.delete(id);
  const attr=detail?.isLocalPlaylist?'data-entry-key':'data-track-id';
  const row=document.querySelector(`.playlist-track[${attr}="${CSS.escape(id)}"]`);
  const btn=row&&row.querySelector('.pick');
  if(btn){btn.classList.toggle('on',on);btn.innerHTML=on?icon('tick'):'';btn.setAttribute('aria-label',on?'取消选择':'选择');}
  row&&row.classList.toggle('picked',on);
}
function togglePick(t){setPick(t,!picked.has(pickKey(t)));refreshPickCount();}
function refreshPickCount(){const c=$('.select-count');if(c)c.textContent=`已选 ${picked.size} 首`;}
// 进出选择模式：只切容器 class + 顶部按钮状态和吸顶选择条，不重建页面。
function setSelecting(on){
  selecting=on;
  if(!on)picked.clear();
  const list=document.querySelector('.playlist-tracks');
  if(list){
    list.classList.toggle('selecting',on);
    list.querySelector('.select-bar')?.remove();
    if(on)list.insertAdjacentHTML('afterbegin',selectBar(listTracks));
    // Entering an empty selection only needs the container class. On exit
    // reset previously checked buttons, leaving all other row subtrees alone.
    list.querySelectorAll(on&&picked.size?'.playlist-track':'.playlist-track.picked').forEach(row=>{
      const hit=on&&picked.has(row.dataset.entryKey||row.dataset.trackId);
      if(row.classList.contains('picked')===hit)return;
      row.classList.toggle('picked',hit);
      const btn=row.querySelector('.pick');
      if(btn){btn.classList.toggle('on',hit);btn.innerHTML=hit?icon('tick'):'';btn.setAttribute('aria-label',hit?'取消选择':'选择');}
    });
  }
  const toggle=$('.playlist-select-toggle');
  if(toggle)toggle.classList.toggle('on',on);
  renderChrome();
}
function selectBar(items){
  const selected=()=>items.filter(t=>picked.has(pickKey(t)));
  const toggleAll=()=>{
    const all=items.every(t=>picked.has(pickKey(t)));
    picked.clear();
    if(!all)items.forEach(t=>picked.add(pickKey(t)));
    document.querySelectorAll('.playlist-track').forEach(row=>{
      row.classList.toggle('picked',!all);
      const btn=row.querySelector('.pick');
      if(btn){btn.classList.toggle('on',!all);btn.innerHTML=all?'':icon('tick');btn.setAttribute('aria-label',all?'选择':'取消选择');}
    });
    refreshPickCount();
  };
  const apply=action=>()=>{const tracks=selected();if(tracks.length)action(tracks);else toast('先选几首');};
  const like=tracks=>{
    if(!loggedIn&&!isQQMode()&&!isExtraMode()){openLogin();return;}
    tracks.reduce((p,t)=>p.then(()=>isTrackLiked(t)?t:likeTrack(t,true)),Promise.resolve()).then(()=>render());
  };
  const canDelete=!!(detail?.isLocalPlaylist||isOwnPlaylist(detail));
  const delPicked=tracks=>{
    confirmAction('删除所选歌曲',`确定从歌单中删除所选的 ${tracks.length} 首歌曲？`,async()=>{
      try{
        if(detail?.isLocalPlaylist){
          const pid=detail.id,keys=new Set(tracks.map(localTrackKey));
          const all=readLocalPlaylists(),lp=all.find(x=>x.id===pid);
          if(lp){
            lp.tracks=(lp.tracks||[]).filter(x=>!keys.has(localTrackKey(x)));
            lp.updatedAt=Date.now();
            writeLocalPlaylists(all);
          }
          listTracks=listTracks.filter(x=>!keys.has(localTrackKey(x)));
          detail={...detail,trackCount:listTracks.length,tracks:listTracks};
        }else if(isExtraMode()){
          await native('extraPlaylistTracks',{playlist:detail,tracks,add:false});
          const ids=new Set(tracks.map(x=>String(x.id)));
          listTracks=listTracks.filter(x=>!ids.has(String(x.id)));
          detail={...detail,trackCount:listTracks.length,tracks:listTracks};
        }else if(isQQMode()){
          const dirid=qqPlaylistDirId(detail),pid=detail.id;
          if(!dirid)throw new Error('未获取到该歌单目录编号');
          const songIds=tracks.map(x=>x.id);
          await native('qqPlaylistSongs',{dirid,tid:Number(pid)||0,songIds,add:false});
          if(dirid===201)songIds.forEach(id=>liked.delete(id));
          cache.delete('qq-playlist-'+pid);
          try{localStorage.removeItem(`qqPlaylistCache:${qqAccount.uin||'0'}:${pid}`);}catch{}
          const ids=new Set(songIds.map(String));
          listTracks=listTracks.filter(x=>!ids.has(String(x.id)));
          detail={...detail,trackCount:listTracks.length,tracks:listTracks};
        }else{
          const pid=detail.id,idsArr=tracks.map(x=>x.id);
          await api('/playlist/manipulate/tracks',{op:'del',pid,trackIds:JSON.stringify(idsArr),imme:'true'});
          cache.delete('playlist-'+pid);
          const ids=new Set(idsArr.map(String));
          listTracks=listTracks.filter(x=>!ids.has(String(x.id)));
          detail={...detail,trackCount:listTracks.length,tracks:listTracks};
        }
        setSelecting(false);
        render();
        toast(`已删除 ${tracks.length} 首`);
      }catch(err){
        toast((err?.message||'删除失败')+'，请检查登录态是否过期');
      }
    });
  };
  return `<div class="select-bar glass" role="toolbar" aria-label="编辑歌单">
    <span class="select-count">已选 ${picked.size} 首</span>
    ${button(icon('select'),toggleAll,'select-act','全选')}
    ${button(icon('downloadArrow'),apply(tracks=>downloadAll(tracks)),'select-act','下载所选')}
    ${button(icon('heart'),apply(like),'select-act','收藏所选')}
    ${button(icon('plusList'),apply(addPickedToPlaylist),'select-act','添加到歌单')}
    ${canDelete?button(icon('trash'),apply(delPicked),'select-act danger','删除所选'):''}
    ${button('完成',()=>setSelecting(false),'select-act primary')}</div>`;
}
function playlistLocateButton(items){
  const t=player.queue[player.index];
  return t&&items.some(item=>item.id===t.id)?round('locate',locateCurrentTrack,'定位当前歌曲','playlist-action accent playlist-locate'):'';
}
function locateCurrentTrack(){
  const t=player.queue[player.index];if(!t)return;
  // Cover Flow 页面把列表收起来了，定位改成把这排封面滚到当前曲目。
  if(coverFlowController&&document.querySelector('.collection-gradient.has-cover-flow.cf-landscape')){
    if(coverFlowController.focusId(t.id))return;
  }
  if(!listTracks.some(item=>item.id===t.id))return;
  const box=$('#playlist-search'),input=box?.querySelector('input');if(input){input.value='';input.blur();filterPlaylist('');if(box.classList.contains('floating-search')){box.classList.remove('is-open');box.setAttribute('aria-hidden','true');}else box.classList.add('hidden');}
  $(`.playlist-track[data-track-id="${t.id}"]`)?.scrollIntoView({block:'center',behavior:matchMedia('(prefers-reduced-motion: reduce)').matches?'instant':'smooth'});
}
function updatePlaylistLocator(){
  const actions=$('.collection-locator')||$('.playlist-actions');if(!actions)return;
  // 横屏时按钮已经被搬进顶栏，locator 里是空的；不认这一颗就会重复插入第二颗。
  const current=actions.querySelector('.playlist-locate')||document.querySelector('#page .collection-locate-moved'),t=player.queue[player.index];
  if(t&&listTracks.some(item=>item.id===t.id)){if(!current)actions.insertAdjacentHTML('beforeend',playlistLocateButton(listTracks));}
  else current?.remove();
  // 按钮是切歌时临时插进去的，横屏要立刻搬进顶栏，不能等下一次页面重绘。
  relayoutCollectionLocator(actions.closest('#page')||undefined);
}
const albumFavorites=new Map();
function collectionDescriptionButton(value,cls,title,openEditor){
  const description=typeof value==='string'?value.trim():'';
  if(!description&&!openEditor)return '';
  const preview=description?`<span class="collection-description-preview">${e(description.replace(/\s+/g,' '))}</span>`:'';
  return button(preview+icon('chevron'),
    openEditor||(()=>showOverlay('playlistDescription',`<div class="pad playlist-description-full">${e(description).split('\n').join('<br>')}</div>`,{title})),
    cls,openEditor?'打开歌单编辑':'查看'+title);
}
function extraOwnerId(){return String(extraAccount.userId||extraAccount.id||'');}
function isOwnPlaylist(info){
  if(!info||(info.platform&&info.platform!==activePlatform()))return false;
  if(isExtraMode()){
    if(info.isOwn||info.owned===true)return true;
    const pid=String(info.rawId||info.id||'');
    const uid=extraOwnerId();
    if(uid&&String(info.creator?.userId||'')===uid)return true;
    if(extraLibrary?.likedPlaylist&&String(extraLibrary.likedPlaylist.rawId||extraLibrary.likedPlaylist.id)===pid)return true;
    return (extraLibrary?.created||[]).some(p=>String(p.rawId||p.id)===pid);
  }
  if(isQQMode()){
    if(info.isOwn)return true;
    const pid=String(info.id||'');
    if(qqAccount.uin&&String(info.creator?.userId||'')===String(qqAccount.uin))return true;
    if(qqLibrary?.likedPlaylist&&String(qqLibrary.likedPlaylist.id)===pid)return true;
    return (qqLibrary?.createdPlaylists||[]).some(p=>String(p.id)===pid);
  }
  const owner=loggedIn?accountOwner():null;
  return owner!==null&&Number(info.creator?.userId)===owner;
}
function qqPlaylistDirId(info){
  const direct=Number(info?.dirid||0);
  if(direct>0)return direct;
  const pid=String(info?.id||'');
  if(qqLibrary?.likedPlaylist&&String(qqLibrary.likedPlaylist.id)===pid)return 201;
  const found=(qqLibrary?.createdPlaylists||[]).find(p=>String(p.id)===pid);
  return Number(found?.dirid||0);
}
function playlistDescriptionButton(info,cls,title,emptyOnly=false){
  const hasDescription=typeof info.description==='string'&&!!info.description.trim();
  if(emptyOnly===hasDescription)return '';
  const canEdit=isOwnPlaylist(info);
  return collectionDescriptionButton(info.description,cls,title,canEdit?()=>openPlaylistDescriptionEditor(info):null);
}
const QQ_LIKED_LOCAL_NOTICE='由于官方收藏音乐没有封面和简介，但仍您可在以下用户名旁的箭头处修改封面和简介，您上传的封面和简介仅留存用作个人的歌单美化';
const EXTRA_LOCAL_NOTICE='由于官方歌单暂不支持修改封面和简介，但仍您可在以下用户名旁的箭头处修改封面和简介，您上传的封面和简介仅留存用作个人的歌单美化';
let qqLikedDefaultCoverCache='',extraDefaultCoverCache='';
function extraLocalDescKey(id){
  return `extraLocalDesc:${extraAccount.platform||'extra'}:${extraOwnerId()||'0'}:${String(id||'')}`;
}
function getExtraLocalDesc(id){
  const v=read(extraLocalDescKey(id),null);
  return typeof v==='string'?v:null;
}
function setExtraLocalDesc(id,desc){
  write(extraLocalDescKey(id),typeof desc==='string'?desc:'');
}
function renderNoticeCoverDataURL(text){
  const c=document.createElement('canvas');c.width=800;c.height=800;
  const ctx=c.getContext('2d');
  if(!ctx)return '';
  ctx.fillStyle='#ffffff';ctx.fillRect(0,0,800,800);
  ctx.fillStyle='#6b6b70';ctx.font='400 32px -apple-system,BlinkMacSystemFont,"PingFang SC","Noto Sans SC",sans-serif';
  ctx.textAlign='center';ctx.textBaseline='top';
  const maxW=608,lineH=48,lines=[];
  let line='';
  for(const ch of text){
    const test=line+ch;
    if(ctx.measureText(test).width>maxW&&line){lines.push(line);line=ch;}
    else line=test;
  }
  if(line)lines.push(line);
  const totalH=lines.length*lineH;
  const startY=Math.max(80,Math.round(800*0.42-totalH/2));
  lines.forEach((l,i)=>ctx.fillText(l,400,startY+i*lineH));
  return c.toDataURL('image/png');
}
function extraDefaultCoverDataURL(){
  if(extraDefaultCoverCache)return extraDefaultCoverCache;
  extraDefaultCoverCache=renderNoticeCoverDataURL(EXTRA_LOCAL_NOTICE);
  return extraDefaultCoverCache;
}
function isQQLikedPlaylist(info){
  if(!info||!isQQMode())return false;
  if(qqPlaylistDirId(info)===201||Number(info.specialType)===5)return true;
  return !!(qqLibrary?.likedPlaylist&&String(qqLibrary.likedPlaylist.id)===String(info.id));
}
function qqLikedLocalDescKey(id){
  return `qqLikedLocalDesc:${qqAccount.uin||'0'}:${String(id||'')}`;
}
function getQQLikedLocalDesc(id){
  const v=read(qqLikedLocalDescKey(id),'');
  return typeof v==='string'?v:'';
}
function setQQLikedLocalDesc(id,desc){
  write(qqLikedLocalDescKey(id),typeof desc==='string'?desc:'');
}
function qqLikedDefaultCoverDataURL(){
  if(qqLikedDefaultCoverCache)return qqLikedDefaultCoverCache;
  const c=document.createElement('canvas');c.width=800;c.height=800;
  const ctx=c.getContext('2d');
  if(!ctx)return '';
  ctx.fillStyle='#ffffff';ctx.fillRect(0,0,800,800);
  ctx.fillStyle='#6b6b70';ctx.font='400 32px -apple-system,BlinkMacSystemFont,"PingFang SC","Noto Sans SC",sans-serif';
  ctx.textAlign='center';ctx.textBaseline='top';
  const maxW=608,lineH=48,lines=[];
  let line='';
  for(const ch of QQ_LIKED_LOCAL_NOTICE){
    const test=line+ch;
    if(ctx.measureText(test).width>maxW&&line){lines.push(line);line=ch;}
    else line=test;
  }
  if(line)lines.push(line);
  const totalH=lines.length*lineH;
  const startY=Math.max(80,Math.round(800*0.42-totalH/2));
  lines.forEach((l,i)=>ctx.fillText(l,400,startY+i*lineH));
  qqLikedDefaultCoverCache=c.toDataURL('image/png');
  return qqLikedDefaultCoverCache;
}
function applyPlaylistMetadata(id,changes){
  const isExtra=isExtraMode(),isQQ=isQQMode();
  const key=(isExtra?('extra-playlist-'+activePlatform()+'-'):isQQ?'qq-playlist-':'playlist-')+id,snapshot=cache.get(key);
  const onPlaylist=route.kind==='playlist'&&String(route.id)===String(id)&&String(detail?.id)===String(id);
  if(snapshot)cache.set(key,{...snapshot,playlist:{...snapshot.playlist,...changes}});
  else if(onPlaylist)cache.set(key,{playlist:{...detail,...changes,tracks:listTracks}});
  if(isExtra){
    const extraChanges={...changes};
    if(changes.coverImgUrl)extraChanges.coverUrl=changes.coverImgUrl;
    if(extraLibrary?.likedPlaylist&&String(extraLibrary.likedPlaylist.id)===String(id)){
      extraLibrary.likedPlaylist={...extraLibrary.likedPlaylist,...extraChanges};
    }
    if(extraLibrary?.created){
      extraLibrary.created=extraLibrary.created.map(p=>String(p.id)===String(id)?{...p,...extraChanges}:p);
    }
  }else if(isQQ){
    if(qqLibrary?.likedPlaylist&&String(qqLibrary.likedPlaylist.id)===String(id)){
      qqLibrary.likedPlaylist={...qqLibrary.likedPlaylist,...changes};
    }
    if(qqLibrary?.createdPlaylists){
      qqLibrary.createdPlaylists=qqLibrary.createdPlaylists.map(p=>String(p.id)===String(id)?{...p,...changes}:p);
    }
  }else if(changes.coverImgUrl){
    playlists=playlists.map(p=>Number(p.id)===Number(id)?{...p,coverImgUrl:changes.coverImgUrl}:p);
  }
  if(onPlaylist){detail={...detail,...changes};updatePlaylistPage(detail,listTracks);}
}
function openPlaylistDescriptionEditor(info){
  const isExtra=isExtraMode(),isQQ=isQQMode();
  const id=(isExtra||isQQ)?String(info.id):Number(info.id),session=sessionGeneration;
  const owner=isExtra?extraOwnerId():(isQQ?qqAccount.uin:accountOwner());
  if(!owner||!isOwnPlaylist(info))return;
  if(!isExtra&&!isQQ&&(!Number.isSafeInteger(id)||id<=0))return;
  const dirid=isQQ?qqPlaylistDirId(info):0;
  const isQQLiked=isQQ&&isQQLikedPlaylist(info);
  const isExtraLiked=isExtra&&extraLibrary?.likedPlaylist&&String(extraLibrary.likedPlaylist.id)===String(info.id);
  const sameAccount=()=>session===sessionGeneration&&(isExtra?(isExtraMode()&&extraOwnerId()===owner):isQQ?(isQQMode()&&qqAccount.uin===owner):(accountOwner()===owner));
  let name=info.name??'',description=isQQLiked?getQQLikedLocalDesc(id):(isExtra?(getExtraLocalDesc(id)??(info.description??'')):(info.description??'')),pendingCover=null,busy=false;
  const canDelete=Number(info.specialType)!==5&&dirid!==201&&!isExtraLiked;
  const platformTitle=isExtra?platformFullName(extraAccount.platform):(isQQ?' QQ 音乐':'网易云音乐');
  const currentCover=info.coverImgUrl||info.coverUrl||(isExtra?extraDefaultCoverDataURL():'');
  showOverlay('playlistEditor',`<form class="pad playlist-editor">
    <div class="playlist-editor-cover">${cover(currentCover,'playlist-thumb')}
      <button type="button" class="muted-button" data-pick-cover>更换封面</button>
    </div>
    ${(isQQ&&!isQQLiked)||(isExtra&&!isExtraLiked)?`<label for="playlist-editor-name">歌单名称</label><div class="field"><input id="playlist-editor-name" type="text" maxlength="100" value="${e(name)}" placeholder="歌单名称"></div>`:''}
    <label for="playlist-editor-description">歌单简介</label>
    <textarea id="playlist-editor-description" rows="5" maxlength="1000" placeholder="添加歌单简介">${e(description)}</textarea>
    ${isQQLiked?`<p class="playlist-editor-note">${e(QQ_LIKED_LOCAL_NOTICE)}</p>`:''}
    ${isExtra?`<p class="playlist-editor-note">${e(EXTRA_LOCAL_NOTICE)}</p>`:''}
    <p role="status" hidden></p>
    ${canDelete?`<div class="playlist-editor-delete">
      <button type="button" class="muted-button danger" data-delete-playlist aria-expanded="false">删除歌单</button>
      <div class="playlist-editor-confirm" role="group" aria-label="确认删除歌单" data-delete-confirmation hidden>
        <p>确定删除「${e(info.name)}」？这会删除${platformTitle}上的歌单，无法撤销。</p>
        <div class="playlist-editor-actions">
          <button type="button" class="primary danger" data-confirm-delete>确认删除</button>
          <button type="button" class="muted-button" data-cancel-delete>取消</button>
        </div>
      </div>
    </div>`:''}
  </form>`,{title:'歌单编辑',onDone:finish});
  const form=$('.playlist-editor'),nameInput=form.querySelector('#playlist-editor-name'),input=form.querySelector('textarea');
  const done=$('#overlay .playlist-editor-sheet .sheet-header button'),pick=form.querySelector('[data-pick-cover]');
  // HTML ignores the first newline immediately after a textarea tag.
  input.value=description;
  const status=form.querySelector('[role=status]'),active=()=>sameAccount()&&form.isConnected&&overlayKind==='playlistEditor';
  const remove=form.querySelector('[data-delete-playlist]'),confirmation=form.querySelector('[data-delete-confirmation]');
  const proceed=form.querySelector('[data-confirm-delete]'),cancel=form.querySelector('[data-cancel-delete]');
  function update(){
    form.setAttribute('aria-busy',String(busy));
    input.disabled=done.disabled=busy;
    if(nameInput)nameInput.disabled=busy;
    if(pick)pick.disabled=busy;
    if(remove)remove.disabled=proceed.disabled=cancel.disabled=busy;
  }
  function showStatus(message,error=false){
    status.hidden=!message;status.textContent=message;status.classList.toggle('status-error',error);
  }
  async function run(work,message=''){
    if(busy||!active())return false;
    busy=true;showStatus(message);update();
    try{await work();return true;}
    catch(err){
      if(active()){
        showStatus(err.message||'保存失败，请重试',true);
        status.scrollIntoView({block:'nearest'});
      }
      return false;
    }
    finally{busy=false;if(form.isConnected)update();}
  }
  function preview(url){
    const image=document.createElement('img');
    image.src=url;image.alt='歌单封面预览';image.className='playlist-thumb';
    form.querySelector('.playlist-thumb')?.replaceWith(image);
  }
  async function finish(){
    const saved=await run(async()=>{
      const value=input?input.value:description;
      const nextName=nameInput?nameInput.value.trim():name;
      if(isExtra){
        if(!isExtraLiked&&nextName!==name){
          if(!nextName)throw new Error('请输入歌单名称');
          await native('extraRenamePlaylist',{playlist:info,name:nextName});
          if(!sameAccount())return;
          name=nextName;applyPlaylistMetadata(id,{name});
        }
        if(value!==description){
          if(value.length>1000)throw new Error('歌单简介最多 1000 字符');
          setExtraLocalDesc(id,value);
          description=value;applyPlaylistMetadata(id,{description});
        }
        if(pendingCover){
          const url=await native('extraUpdatePlaylistCover',{id:String(id),jpeg:pendingCover});
          if(!sameAccount())return;
          if(typeof url!=='string'||!url)throw new Error('封面保存失败，请重试');
          pendingCover=null;applyPlaylistMetadata(id,{coverImgUrl:url,coverUrl:url});
        }
        return;
      }
      if(isQQ){
        if(isQQLiked){
          if(value!==description){
            if(value.length>1000)throw new Error('歌单简介最多 1000 字符');
            setQQLikedLocalDesc(id,value);
            description=value;applyPlaylistMetadata(id,{description});
          }
          if(pendingCover){
            const url=await native('qqUpdatePlaylistCover',{id:String(id),dirid:201,jpeg:pendingCover});
            if(!sameAccount())return;
            if(typeof url!=='string'||!url)throw new Error('封面保存失败，请重试');
            pendingCover=null;applyPlaylistMetadata(id,{coverImgUrl:url});
          }
          toast('已保存到本地');
          return;
        }
        if(!dirid)throw new Error('未获取到该 QQ 音乐歌单的目录编号');
        if(nextName!==name||value!==description){
          if(!nextName)throw new Error('请输入歌单名称');
          if(value.length>1000)throw new Error('歌单简介最多 1000 字符');
          await native('qqUpdatePlaylist',{dirid,name:nextName,desc:value});
          if(!sameAccount())return;
          name=nextName;description=value;applyPlaylistMetadata(id,{name,description});
        }
        if(pendingCover){
          const url=await native('qqUpdatePlaylistCover',{id:String(id),dirid,jpeg:pendingCover});
          if(!sameAccount())return;
          if(typeof url!=='string'||!url)throw new Error('封面保存失败，请重试');
          pendingCover=null;applyPlaylistMetadata(id,{coverImgUrl:url});
        }
        return;
      }
      if(value!==description){
        if(value.length>1000)throw new Error('歌单简介最多 1000 字符');
        await api('/playlist/desc/update',{id,desc:value});
        if(!sameAccount())return;
        description=value;applyPlaylistMetadata(id,{description});
      }
      if(pendingCover){
        const url=await native('updatePlaylistCover',{id,jpeg:pendingCover});
        if(!sameAccount())return;
        if(typeof url!=='string'||!url.startsWith('https://'))throw new Error('未收到封面地址，请刷新确认');
        pendingCover=null;applyPlaylistMetadata(id,{coverImgUrl:url});
      }
    },'正在保存…');
    if(saved&&active())closeOverlay();
  }
  form.addEventListener('submit',ev=>{ev.preventDefault();void finish();});
  pick?.addEventListener('click',()=>void run(async()=>{
    const selected=await native('pickPlaylistCover');
    if(!selected||!active())return;
    pendingCover=selected;preview('data:image/jpeg;base64,'+selected);
  }));
  function confirmDelete(show){
    if(!confirmation||busy||!active())return;
    confirmation.hidden=!show;
    remove.setAttribute('aria-expanded',String(show));
  }
  remove?.addEventListener('click',()=>confirmDelete(true));
  cancel?.addEventListener('click',()=>confirmDelete(false));
  proceed?.addEventListener('click',()=>void run(async()=>{
    if(!canDelete||confirmation.hidden)return;
    if(isExtra){
      await native('extraDeletePlaylist',{playlist:info});
      if(!sameAccount())return;
      cache.delete('extra-playlist-'+activePlatform()+'-'+id);
      if(extraLibrary?.created)extraLibrary.created=extraLibrary.created.filter(p=>String(p.id)!==String(id));
    }else if(isQQ){
      if(!dirid)throw new Error('未获取到该 QQ 音乐歌单的目录编号');
      await native('qqDeletePlaylist',{dirid});
      if(!sameAccount())return;
      cache.delete('qq-playlist-'+id);
      if(qqLibrary?.createdPlaylists)qqLibrary.createdPlaylists=qqLibrary.createdPlaylists.filter(p=>String(p.id)!==String(id));
    }else{
      await api('/playlist/remove',{ids:JSON.stringify([id])});
      if(!sameAccount())return;
      cache.delete('playlist-'+id);
      playlists=playlists.filter(p=>Number(p.id)!==id);
    }
    if(active())closeOverlay(true);
    if(route.kind==='playlist'&&String(route.id)===String(id))back();
    else if(route.kind==='library')render();
    toast('歌单已删除');
  }));
}
function gradientCollectionHTML(info,items,kind,opts={}){
  const isPlaylist=kind==='playlist',isLocal=!!opts.isLocal,isArtist=!!opts.isArtist;
  const author=isArtist?(info.alias||[]).join(' / '):(isPlaylist?info.creator?.nickname:info.artist?.name);
  const image=info.coverImgUrl||info.picUrl||'';
  const own=isPlaylist&&(isLocal||isOwnPlaylist(info));
  // iOS 那页对「收藏不可用」是渲染出来置灰（GradientCollectionPage 的 .disabled(favorite == nil)），
  // 安卓这边原来直接不渲染，两边对不上——收藏按钮从此一律显示，只是不可用时置灰并说明原因。
  const favoriteBlocked=isArtist?!opts.canSubscribeArtist:(isPlaylist&&!isLocal&&!!info.platform&&info.platform!==activePlatform());
  const isEditableLocal=isPlaylist&&isLocal&&!opts.allLiked&&!opts.hideMore;
  const openLocalEditor=()=>{const lp=readLocalPlaylists().find(x=>x.id===info.id);if(lp)editLocalPlaylist(lp);};
  const localDescButton=(cls,title,emptyOnly=false)=>{
    const hasDesc=typeof info.description==='string'&&!!info.description.trim();
    if(emptyOnly===hasDesc)return '';
    return collectionDescriptionButton(info.description,cls,title,openLocalEditor);
  };
  const descriptionButton=isPlaylist&&!isLocal?playlistDescriptionButton(info,'collection-description','简介'):
    (isEditableLocal?localDescButton('collection-description','简介'):collectionDescriptionButton(info.description||info.briefDesc,'collection-description','简介'));
  const afterAuthor=isPlaylist&&!isLocal?playlistDescriptionButton(info,'playlist-description-inline','歌单简介',true):
    (isEditableLocal?localDescButton('playlist-description-inline','歌单简介',true):'');
  const favorite=async()=>{
    if(own)return;
    if(favoriteBlocked){
      if(isArtist){toast('当前平台暂不支持关注歌手');return;}
      // 歌单 id 是按平台发的，用当前平台去订阅会订到另一张同名 id 的歌单，所以这里只说明不执行。
      toast(`这是${HOME_FEED_PLATFORM_LABELS[info.platform]||info.platform}的歌单，切到该平台账号后才能收藏`);
      return;
    }
    if(!loggedIn&&!isQQMode()){openLogin();return;}
    const session=sessionGeneration;
    if(isArtist){
      await subscribe('artist',info.id,!info.subscribed);
      if(session!==sessionGeneration)return;
      cache.clear();
      if(route.kind==='artist'&&String(route.id)===String(info.id))render();
      return;
    }
    await subscribe(kind,info.id,!info.subscribed);
    if(session!==sessionGeneration)return;
    if(!isPlaylist)albumFavorites.set(info.id,!info.subscribed);
    if(route.kind===kind&&String(route.id)===String(info.id))render();
  };
  const artist=author&&(info.artist?.id&&!isPlaylist&&!isArtist?button(e(author),()=>navigate({kind:'artist',id:info.artist.id}),'collection-author-link',author):`<strong>${e(author)}</strong>`);
  const playCnt=Number(info.playCount)||Number(route.playCount)||0;
  const isNeteaseLiked=isPlaylist&&!isLocal&&isNeteaseLikedPlaylist(info);
  const artistAlbums=Array.isArray(opts.albums)?opts.albums:[];
  const showArtistAlbums=isArtist&&opts.artistSection==='albums';
  const artistSegmented=isArtist
    ?`<div class="artist-segmented" role="tablist">${button('热门歌曲',()=>{route.section='songs';render();},`artist-seg-btn${!showArtistAlbums?' active':''}`)}${button('专辑',()=>{route.section='albums';render();},`artist-seg-btn${showArtistAlbums?' active':''}`)}</div>`
    :'';
  const artistTotalSongs=Math.max(Number(info.musicSize)||0,items.length);
  const tools=isArtist
    ?`<div class="collection-tools artist-header-tools">${artistSegmented}<span class="artist-tools-count">${showArtistAlbums?`${artistAlbums.length} 张专辑`:`${artistTotalSongs} 首`}</span></div>`
    :`<div class="collection-tools"><span>${`${info.trackCount||items.length} 首${isPlaylist&&!isLocal?(playCnt>0?` · ${count(playCnt)} 次播放`:''):info.publishTime?` · ${e(new Date(info.publishTime).toLocaleDateString('zh-CN'))}`:''}`}</span>
    <div class="collection-tool-buttons">${isNeteaseLiked?playlistHeartbeatButton(info,items):''}${isPlaylist&&!opts.hideMore?playlistSelectionButton():''}${opts.allLiked?allLikedMoveToolButton():''}${playlistDownloadButton(items)}</div></div>`;
  const topGlass=isPlaylist?'glass ':'';
  // 主按钮行：收藏（若有）在左、播放居中、随机在右；只有两个时就是「播放 + 随机」并排居中。
  const shuffleAction=()=>toggleCollectionShuffle(items);
  const shuffleButton=prefix=>button(icon('shuffle'),shuffleAction,`${prefix}collection-shuffle${!player.fm&&player.mode==='shuffle'?' on':''}`,'随机播放');
  const actions=(prefix='')=>shuffleButton(prefix)+button(icon('play'),()=>play(items),prefix+'collection-play','播放全部')+
    ((isLocal&&!isEditableLocal)?'':button(icon(info.subscribed?'heartFill':'heart'),favorite,prefix+`collection-favorite${own?' own':''}${favoriteBlocked?' blocked':''}`,info.subscribed?'取消收藏':'收藏'));
  // 三颗都走 .glass（材质跟随设置里的玻璃样式）：收藏/随机是纯玻璃，播放把封面主色垫在玻璃下面，
  // 所以色还是自适应封面的那套，只是底材从实心变成了玻璃。
  const heroPills=((isLocal&&!isEditableLocal)?'':button(icon(info.subscribed?'heartFill':'heart'),favorite,`collection-favorite collection-round glass${own?' own':''}${favoriteBlocked?' blocked':''}`,info.subscribed?(isArtist?'取消关注':'取消收藏'):(isArtist?'关注':'收藏')))+
    button(icon('play'),()=>play(items),'collection-play glass','播放全部')+
    (isPlaylist||isArtist?shuffleButton('collection-round glass '):'');
  const byline=isArtist?'':(author||afterAuthor?`<div class="collection-by">${author?`<span>by ${artist}</span>`:''}${afterAuthor}</div>`:'');
  const searchBtn=round('search',()=>{if(showArtistAlbums){route.section='songs';render().then(()=>toggleGradientSearch());return;}toggleGradientSearch();},isArtist?'热门歌曲内搜索':isPlaylist?'歌单内搜索':'专辑内搜索',topGlass);
  const artistPlatformBtn=isArtist?round('refresh',()=>openArtistPlatformSwitchMenu(info.name,opts.targetPlatform||route.platform||activePlatform()),'切换平台',topGlass):'';
  const moreBtn=isLocal&&!isEditableLocal&&!opts.hideMore?round('more',()=>detailMenu(),'更多选项',topGlass):'';
  const artistTabs='';
  const searchPlaceholder=isArtist?'搜索热门歌曲':isPlaylist?'搜索歌单内歌曲':'搜索专辑内歌曲';
  const floatingSearch=`<div id="playlist-search" class="playlist-search floating-search glass" aria-hidden="true">${icon('search')}<input type="search" placeholder="${e(searchPlaceholder)}" aria-label="${e(searchPlaceholder)}"><button type="button" class="floating-search-cancel" ${bind(toggleGradientSearch)}>取消</button></div>`;
  const listBody=showArtistAlbums
    ?(artistAlbums.length?`<div class="grid">${artistAlbums.map(x=>card({...x,platform:opts.targetPlatform,cardSubtitle:albumPublishYear(x)},'album')).join('')}</div>`:empty('暂无专辑'))
    :`${isPlaylist?playlistRowsHTML(items,isLocal?false:playlistHasRanks(info),opts.emptyTitle||'暂无歌曲',opts.emptyDesc||''):tracksHTML(items,true)}`;
  return `<div class="collection-gradient" data-collection-art="${e(imageURL(image,coverSize('collection-hero-image')))}"${opts.style?` data-collection-style="${e(opts.style)}"`:''}>
    <div class="collection-top">${round('back',()=>back(),'返回',topGlass)}<div class="collection-top-actions"><div class="collection-top-pills">${actions('round '+topGlass)}</div>${searchBtn}${artistPlatformBtn}${moreBtn}</div></div>
    ${floatingSearch}
    <div class="collection-coverflow" aria-label="封面 Cover Flow"></div>
    <div class="collection-hero">
      <div class="collection-art">${cover(image,'collection-hero-image')}</div>
      <div class="collection-meta-viewport"><div class="collection-meta"><div class="collection-copy"><h1${isArtist?` class="artist-title-host" data-artist-name="${e(info.name)}" data-artist-aliases="${e(JSON.stringify(info.alias||[]))}"`:''}>${e(info.name)}</h1>
        ${byline}${descriptionButton}</div>
        <div class="collection-pills">${heroPills}</div>
      </div></div>
    </div>
    <div class="collection-list">
      ${artistTabs}${tools}${opts.listHeader||''}
      ${listBody}${opts.listFooter||''}
    </div>
    ${(isPlaylist||isArtist)&&!showArtistAlbums?'<div class="collection-locator">'+playlistLocateButton(items)+'</div>':''}
  </div>`;
}
// ── 横屏 Cover Flow ──────────────────────────────────────────────
// 几何照搬参考实现：中间一张正对观众，两侧依次转向 66°、缩到 0.9 并互相遮挡；
// 相邻两张之间用 0.62 + 0.25·n 的距离插值，拖动时逐帧跟手，松手后弹簧收到整数张。
const COVER_FLOW={reflection:0.42,sideAngle:66,sideScale:0.9,firstGap:0.62,step:0.25,perspective:0.24};
function coverFlowItems(items){
  return (items||[]).map((t,index)=>{
    const url=imageURL(t&&(t.cover||t.album?.picUrl),600);
    const names=(t.artists||t.ar||[]).map(a=>a&&a.name).filter(Boolean);
    return {id:String((t&&t.id)??index),url,title:(t&&t.name)||'',subtitle:names.join(' / ')||t.artist?.name||''};
  });
}
// 底栏高度按实际量出来的尺寸留白：迷你播放器、歌词条的高度随主题和设置变化，
// 写死常量会让中间那排封面要么贴太紧、要么被压住。
function measureCoverFlowReserve(view){
  let reserve=0;
  for(const sel of ['#chrome .mini','#chrome .lyric-bar','#chrome .lyric-float']){
    const el=document.querySelector(sel);
    if(el&&el.offsetParent!==null)reserve+=el.getBoundingClientRect().height;
  }
  view.style.setProperty('--cf-bottom',Math.round(reserve||0)+'px');
  // 标题和顶栏那排圆按钮同高：直接量返回键的中心，不猜主题/安全区叠加。
  const back=view.querySelector('.collection-top .back-button, .back-head .back-button');
  if(back){
    const b=back.getBoundingClientRect(), r=view.getBoundingClientRect();
    view.style.setProperty('--cf-title-top',Math.round(b.top-r.top+b.height/2-13)+'px');
    const actions=view.querySelector('.collection-top-actions');
    if(actions){
      const center=r.left+r.width/2;
      const half=Math.min(center-b.right,actions.getBoundingClientRect().left-center);
      view.style.setProperty('--cf-title-max-width',Math.max(0,(half-8)*2)+'px');
    }
  }
}
let coverFlowController=null;
// 横屏时「定位当前歌曲」不再挂在列表右上角飘着，挪到顶栏播放键左边，
// 和播放/收藏/搜索排成一行；转回竖屏再放回原来的浮动位置。
function relayoutCollectionLocator(page){
  const root=page||document.querySelector('#page');
  const locator=root?.querySelector('.collection-locator');
  const pills=root?.querySelector('.collection-top-pills');
  if(!locator||!pills)return;
  const btn=locator.querySelector('button')||pills.querySelector('.collection-locate-moved');
  const landscape=window.matchMedia('(orientation: landscape) and (min-width: 540px)').matches;
  if(landscape){
    if(btn&&btn.parentElement!==pills){btn.classList.add('glass','collection-locate-moved');pills.prepend(btn);}
    // 兜底：历史上可能有重复节点，只留顶栏第一颗。
    [...pills.querySelectorAll('.collection-locate-moved')].slice(1).forEach(n=>n.remove());
    const flow=root.querySelector('.collection-gradient.has-cover-flow');
    if(flow)measureCoverFlowReserve(flow);
  }else{
    const moved=pills.querySelector('.collection-locate-moved');
    if(moved&&moved.parentElement===pills){moved.classList.remove('glass');locator.append(moved);}
  }
}
function mountCollectionCoverFlow(page,items){
  const view=page.querySelector('.collection-gradient');
  const slot=view?.querySelector('.collection-coverflow');
  if(!view||!slot)return;
  const active=currentCollectionCoverStyle()==='coverFlow';
  const landscape=window.matchMedia('(orientation: landscape) and (min-width: 640px)').matches;
  view.classList.toggle('has-cover-flow',active&&landscape);
  view.classList.toggle('cf-landscape',active&&landscape);
  coverFlowController?.destroy();coverFlowController=null;
  if(!active||!landscape){slot.replaceChildren();view.classList.remove('cf-landscape');return;}
  if(landscape)measureCoverFlowReserve(view);
  const data=coverFlowItems(items);
  if(!data.length){slot.replaceChildren();return;}
  const name=route.kind==='daily'?'每日推荐':route.name||(detail&&detail.name)||'';
  coverFlowController=new CollectionCoverFlow(slot,data,name);
  // 只负责清理：页面重绘时旧实例自动失效。
  view.addEventListener('transitionend',()=>{}, {once:true});
}
function queueDisplayOrder(state){
  const order=state.shuffleOrder;
  return state.mode==='shuffle'&&!state.fm&&!state.styleRadio&&Array.isArray(order)&&order.length===state.queue.length?order:null;
}
function mapPlaybackQueue(render){
  const order=queueDisplayOrder(player);
  return order?order.map(i=>render(player.queue[i],i)):player.queue.map(render);
}
class CollectionCoverFlow{
  constructor(root,items,title){
    this.root=root;this.items=items;this.title=title;this.position=0;this.target=0;this.presented=0;this.drag=null;this.frame=0;this.velocity=0;
    this.desktop=window.matchMedia('(orientation: landscape) and (min-width: 640px)');
    this.original=items;
    this.byId=new Map(items.map(item=>[item.id,item]));
    this.build();
    this.syncPlayback(player,true);
    this.layout=this.layout.bind(this);
    this.onResize=()=>this.layout();
    window.addEventListener('resize',this.onResize,{passive:true});
    this.desktop.addEventListener?.('change',this.onResize);
    this.layout();
    this.render();
  }
  syncPlayback(state,initial=false){
    const id=String(state.queue[state.index]?.id??'');
    const order=this.byId.has(id)?queueDisplayOrder(state):null;
    const key=order?JSON.stringify(order.map(i=>state.queue[i].id)):'';
    const changed=id!==this.playingId;
    this.playingId=id;
    if(initial||key!==this.orderKey){
      const selected=this.items[Math.round(this.presented)]?.id;
      this.orderKey=key;
      this.items=this.original;
      if(order){
        const remaining=new Map(this.byId),sorted=[];
        for(const i of order){
          const k=String(state.queue[i].id);
          if(remaining.has(k)){sorted.push(remaining.get(k));remaining.delete(k);}
        }
        this.items=sorted.concat([...remaining.values()]);
      }
      cancelAnimationFrame(this.frame);
      this.drag=null;this.pendingFollow=false;
      for(const cell of this.nodes.values())cell.remove();
      this.nodes.clear();this.captionIndex=-1;
      const target=this.byId.has(id)?id:selected;
      this.target=this.presented=Math.max(0,this.items.findIndex(item=>item.id===target));
      if(!initial)this.render();
    }else if(changed&&this.byId.has(id)){
      if(this.drag)this.pendingFollow=true;
      else this.focusId(id,true);
    }
  }
  destroy(){
    clearTimeout(this.autoReturnTimer);
    cancelAnimationFrame(this.frame);
    window.removeEventListener('resize',this.onResize);
    if(this.onDeviceMotion)window.removeEventListener('devicemotion',this.onDeviceMotion);
    this.desktop.removeEventListener?.('change',this.onResize);
  }
  scheduleAutoReturn(){
    clearTimeout(this.autoReturnTimer);
    if(!this.playingId||!this.byId.has(this.playingId))return;
    this.autoReturnTimer=setTimeout(()=>{
      if(this.drag||!this.playingId)return;
      const idx=this.items.findIndex(item=>item.id===String(this.playingId));
      if(idx>=0&&Math.abs(this.presented-idx)>=0.5)this.focusId(this.playingId,true);
    },10000);
  }
  build(){
    const wrap=document.createElement('div');wrap.className='cf-stage';
    this.root.replaceChildren(wrap);this.stage=wrap;this.nodes=new Map();
    const title=document.createElement('div');title.className='cf-title';title.textContent=this.title||'';
    if(this.title)this.root.appendChild(title);
    const caption=document.createElement('div');caption.className='cf-caption';
    wrap.appendChild(caption);this.caption=caption;
    this.stage.addEventListener('pointerdown',event=>this.pointerDown(event));
    this.stage.addEventListener('pointermove',event=>this.pointerMove(event));
    this.stage.addEventListener('pointerup',event=>this.pointerUp(event));
    this.stage.addEventListener('pointercancel',event=>this.pointerUp(event));
    // 设备转动轻微倾斜封面，停下自动回正（减弱动态效果时关闭）
    if(!matchMedia('(prefers-reduced-motion: reduce)').matches&&typeof window.DeviceMotionEvent!=='undefined'){
      let tiltY=0,tiltX=0;
      this.onDeviceMotion=ev=>{
        const r=ev.rotationRate;if(!r)return;
        const gy=Math.max(-6,Math.min(6,(Number(r.beta)||0)*0.035));
        const gx=Math.max(-3.5,Math.min(3.5,(Number(r.alpha)||0)*0.02));
        tiltY=tiltY*0.78+gy*0.22;
        tiltX=tiltX*0.78+gx*0.22;
        if(Math.abs(tiltY)<0.05&&Math.abs(tiltX)<0.05){tiltY=0;tiltX=0;wrap.style.transform='';}
        else wrap.style.transform=`perspective(900px) rotateY(${tiltY.toFixed(2)}deg) rotateX(${(-tiltX).toFixed(2)}deg)`;
      };
      window.addEventListener('devicemotion',this.onDeviceMotion,{passive:true});
    }
  }
  createCell(index){
      const item=this.items[index];
      const cell=document.createElement('button');cell.className='cf-cell';cell.type='button';
      cell.setAttribute('aria-label',[item.title,item.subtitle].filter(Boolean).join(', '));
      const reflect=item.url?`<span class="cf-mirror" style="background-image:url('${item.url.replace(/'/g,"%27")}')"></span>`:'';
      cell.innerHTML=`<span class="cf-face"${item.url?` style="background-image:url('${item.url.replace(/'/g,"%27")}')"`:''}>${item.url?'':'<svg class="cf-note" viewBox="0 0 24 24"><path d="M9 18V6l10-2v12" fill="none" stroke="currentColor" stroke-width="1.6"/></svg>'}</span>${reflect}`;
      const shade=document.createElement('span');shade.className='cf-shade';
      cell.appendChild(shade);cell._shade=shade;
      cell.addEventListener('click',()=>{
        if(Math.abs(this.presented-index)<0.5)this.activate(index);
        else{this.move(index);this.scheduleAutoReturn();}
      });
      this.stage.appendChild(cell);this.nodes.set(index,cell);
      return cell;
  }
  layout(){
    const rect=this.root.getBoundingClientRect();
    const width=Math.max(1,rect.width),height=Math.max(1,rect.height);
    // 手机横屏的有效高度只有 400pt 上下，比参考实现的窗口矮：0.66 会把下方
    // 标题挤出可用区域，所以这里按 0.60 取，其余比例与参考一致。
    // 上面是顶栏那排按钮和歌单名，下面是底栏与歌词条：封面带只能用中间这段。
    // 边长取 0.46h 并封顶 170，抬头固定 76px，标题因此不会被压住。
    this.rootHeight=height;
    this.side=Math.max(72,Math.min(height*0.46,width*0.42,170));
    this.centerX=width/2;this.centerY=Math.max(this.side/2+76,height*0.40);
    const slots=(width/2/this.side-COVER_FLOW.firstGap)/COVER_FLOW.step;
    this.reach=Math.max(2,Math.ceil(slots)+2);
    this.root.style.setProperty('--cf-side',this.side+'px');
    const top=Math.min(this.centerY+this.side/2+6,Math.max(0,height-50));
    this.caption.style.transform=`translate(-50%,${Math.round(top)}px)`;
    this.render();
  }
  offsetX(distance){
    const near=Math.max(-1,Math.min(1,distance));
    return (near*COVER_FLOW.firstGap+(distance-near)*COVER_FLOW.step)*this.side;
  }
  dimming(distance){
    const d=Math.abs(distance);
    return Math.min(0.6,Math.min(1,d)*0.16+Math.max(0,d-1)*0.05);
  }
  render(){
    const count=this.items.length;
    const middle=Math.min(count-1,Math.max(0,Math.round(this.presented)));
    const from=Math.max(0,middle-this.reach),to=Math.min(count,middle+this.reach+1);
    for(const [index,cell] of this.nodes){
      if(index<from||index>=to){cell.remove();this.nodes.delete(index);}
    }
    this.setCaption(middle);
    const floor=this.floorRGB(),persp=this.side/COVER_FLOW.perspective,y=this.centerY-this.side/2,baseX=this.centerX-this.side/2;
    for(let index=from;index<to;index++){
      const cell=this.nodes.get(index)||this.createCell(index);
      const distance=index-this.presented;
      const near=Math.max(-1,Math.min(1,distance));
      const scale=1-Math.abs(near)*(1-COVER_FLOW.sideScale);
      const angle=-near*COVER_FLOW.sideAngle;
      const x=baseX+this.offsetX(distance);
      cell.style.transform=`translate3d(${x.toFixed(2)}px,${y.toFixed(2)}px,0) perspective(${persp.toFixed(1)}px) rotateY(${angle.toFixed(2)}deg) scale(${scale.toFixed(4)})`;
      cell.style.zIndex=String(1000-Math.round(Math.abs(distance)*10));
      cell.classList.toggle('cf-center',Math.abs(distance)<0.5);
      if(cell._shade)cell._shade.style.background=`rgba(${floor},${this.dimming(distance).toFixed(3)})`;
    }
  }
  floorRGB(){return document.documentElement.dataset.theme==='dark'?'0,0,0':'255,255,255';}
  setCaption(index){
    if(this.captionIndex===index)return;
    this.captionIndex=index;
    const item=this.items[index];if(!item)return;
    this.caption.innerHTML=`<strong>${e(item.title)}</strong>${item.subtitle?`<span>${e(item.subtitle)}</span>`:''}`;
  }
  pointerDown(event){
    if(event.button!==undefined&&event.button!==0)return;
    clearTimeout(this.autoReturnTimer);
    this.drag={x:event.clientX,origin:this.presented};
    this.stage.setPointerCapture?.(event.pointerId);
    cancelAnimationFrame(this.frame);
  }
  pointerMove(event){
    if(!this.drag)return;
    const step=this.side*0.42;
    this.follow(this.drag.origin-(event.clientX-this.drag.x)/step);
  }
  pointerUp(event){
    if(!this.drag)return;
    const step=this.side*0.42;
    const travelled=event.clientX-this.drag.x;
    this.drag=null;
    if(this.pendingFollow){
      this.pendingFollow=false;
      if(this.focusId(this.playingId,true))return;
    }
    this.move(Math.round(this.presented+(-travelled/step)*0.35));
    this.scheduleAutoReturn();
  }
  follow(next){
    const last=Math.max(0,this.items.length-1);
    const bounded=Math.min(last,Math.max(0,next));
    this.presented=bounded+(next-bounded)*0.25;
    this.render();
  }
  // 定位当前歌曲：按曲目 id 把这排封面滚到它。列表在 Cover Flow 页面是收起的，
  // 所以定位只能走这里，不能再去 scrollIntoView。
  focusId(id,autoFollow=false){
    const index=this.items.findIndex(item=>item.id===String(id));
    if(index<0)return false;
    this.move(index,autoFollow);
    return true;
  }
  move(target,autoFollow=false){
    const last=Math.max(0,this.items.length-1);
    this.target=Math.min(last,Math.max(0,target));
    cancelAnimationFrame(this.frame);
    const from=this.presented,distance=this.target-from;
    if(Math.abs(distance)<0.001){this.presented=this.target;this.render();return;}
    const duration=autoFollow
      ?Math.min(780,Math.max(520,440+Math.abs(distance)*80))
      :Math.min(520,220+Math.abs(distance)*90);
    // 延迟到干净的 rAF 帧取起点时间，避免切歌当帧的 DOM 重绘吞掉动画前半段。
    let start=0;
    const tick=now=>{
      if(!start)start=now;
      const t=Math.min(1,(now-start)/duration);
      const ease=autoFollow
        ?(t<0.5?4*t*t*t:1-Math.pow(-2*t+2,3)/2)
        :(1-Math.pow(1-t,3));
      this.presented=from+distance*ease;
      this.render();
      if(t<1)this.frame=requestAnimationFrame(tick);
      else{this.presented=this.target;this.render();}
    };
    this.frame=requestAnimationFrame(tick);
  }
  activate(index){
    const item=this.items[index];if(!item)return;
    const track=(listTracks||[]).find(t=>String(t.id)===String(item.id));
    if(track){play(listTracks,listTracks.indexOf(track));}
  }
}
function toggleGradientSearch(){
  const box=$('#playlist-search');if(!box)return;
  const input=box.querySelector('input');
  const view=box.closest('.collection-gradient');
  const isFloating=box.classList.contains('floating-search');
  const opening=isFloating?box.classList.toggle('is-open'):!box.classList.toggle('hidden');
  if(isFloating)box.setAttribute('aria-hidden',opening?'false':'true');
  if(!opening){
    input.value='';input.blur();filterPlaylist('');
    if(view?.classList.contains('cf-landscape'))view.classList.add('has-cover-flow');
  }else{
    if(view?.classList.contains('cf-landscape'))view.classList.remove('has-cover-flow');
    if(!isFloating)box.scrollIntoView({block:'start',behavior:'instant'});
    const revision=rotationRevision;
    requestAnimationFrame(()=>{if(revision===rotationRevision&&input.isConnected&&(!isFloating||box.classList.contains('is-open')))input.focus({preventScroll:true});});
  }
}
let collectionDarkBars=null;
function syncCollectionSystemBars(dark=null){
  if(dark===collectionDarkBars)return;
  collectionDarkBars=dark;
  native('theme',{dark:dark??document.documentElement.dataset.theme==='dark'}).catch(()=>{});
}
function applyCollectionPalette(page){
  const view=page.querySelector('.collection-gradient');
  page.classList.toggle('gradient-collection-page',!!view);
  if(!view){
    delete page.dataset.collectionTone;
    page.style.removeProperty('--collection-base-rgb');
    page.style.removeProperty('--collection-hero-accent');
    page.style.removeProperty('--collection-flow-tail');
    page.removeAttribute('data-collection-dimmed');
    syncCollectionSystemBars();
    return;
  }
  const url=view.dataset.collectionArt,style=view.dataset.collectionStyle||currentCollectionCoverStyle();
  page.toggleAttribute('data-collection-dimmed',style==='gradientDimmed');
  const art=view.querySelector('.collection-art');
  view.classList.toggle('has-collection-flow',style==='gradientFlow');
  const paint=({primary,secondary,heroAccent,isLight,flowEdges})=>{
    if(!view.isConnected||(view.dataset.collectionStyle||currentCollectionCoverStyle())!==style)return;
    if(style==='gradientFlow'&&flowEdges){
      drawCollectionFlow(page,view,art,flowEdges,isLight);
    }else{
      view.querySelector('.collection-flow-backdrop')?.remove();
      page.style.removeProperty('--collection-flow-tail');
    }
    page.style.setProperty('--collection-base',`rgb(${primary.join(',')})`);
    page.style.setProperty('--collection-base-rgb',primary.join(','));
    page.style.setProperty('--collection-accent',`rgb(${secondary.join(',')})`);
    if(heroAccent)page.style.setProperty('--collection-hero-accent',`rgb(${heroAccent.join(',')})`);
    else page.style.removeProperty('--collection-hero-accent');
    page.dataset.collectionTone=isLight?'light':'dark';
    syncCollectionSystemBars(!isLight);
  };
  const {width,height}=art.getBoundingClientRect();
  const aspect=Math.max(1,Math.round(width/Math.max(1,height)*100));
  const cached=ambientPalette.get(collectionPaletteKey(url,aspect,style));
  paint(cached||COLLECTION_FALLBACK);
  if(url&&!cached)ambientPaletteFor(native,url,aspect,style).then(paint).catch(()=>{});
}
function drawCollectionFlow(page,view,art,edges,isLight){
  view.querySelector('.collection-flow-backdrop')?.remove();
  const backdrop=document.createElement('div'),canvas=document.createElement('canvas');
  backdrop.className='collection-flow-backdrop';
  backdrop.setAttribute('aria-hidden','true');
  backdrop.append(canvas);view.prepend(backdrop);
  const sw=84,sh=96,context=canvas.getContext('2d'),pixels=context.createImageData(sw,sh);
  canvas.width=sw;canvas.height=sh;
  const drift=document.createElement('div'),driftCanvas=document.createElement('canvas');
  drift.className='collection-flow-drift';
  driftCanvas.width=sw;driftCanvas.height=sh;drift.append(driftCanvas);
  let geometry='';
  const draw=()=>{
    if(!backdrop.isConnected){observer.disconnect();return;}
    const source=art.getBoundingClientRect(),origin=view.getBoundingClientRect();
    const w=origin.width,{width:aw,height:ah}=source;
    if(!w||!aw||!ah)return;
    const wide=window.matchMedia('(orientation:landscape) and (min-width:540px)').matches;
    const h=wide?origin.height:ah+Math.max(w*1.5,380);
    const x0=source.left-origin.left,y0=source.top-origin.top;
    const next=[w,aw,ah,h,x0,y0].join('|');if(next===geometry||!h)return;geometry=next;
    const tail=[];
    for(let y=0;y<sh;y++)for(let x=0;x<sw;x++){
      const color=collectionFlowColor(edges,(x/(sw-1)*w-x0)/aw,(y/(sh-1)*h-y0)/ah,isLight);
      const i=(y*sw+x)*4;
      pixels.data.set([...color,255],i);
      if(!wide&&y===sh-1&&(x%3===0||x===sw-1))tail.push(`rgb(${color.join(' ')}) ${x/(sw-1)*100}%`);
    }
    context.putImageData(pixels,0,0);
    canvas.style.height=h+'px';
    if(wide){
      // Move a copy of the texture only beyond the cover; keep the seam anchored.
      const stop=(position,size)=>Math.min(100,Math.max(0,position/size*100))+'%';
      drift.style.setProperty('--flow-drift-x',stop(x0+aw,w));
      drift.style.setProperty('--flow-drift-y',stop(y0+ah,h));
      driftCanvas.getContext('2d').drawImage(canvas,0,0);
      if(!drift.isConnected)backdrop.append(drift);
      backdrop.style.removeProperty('background');
      page.style.removeProperty('--collection-flow-tail');
    }else{
      drift.remove();
      const tailGradient=`linear-gradient(to right,${tail.join(',')})`;
      backdrop.style.background=tailGradient;
      page.style.setProperty('--collection-flow-tail',tailGradient);
    }
  };
  const observer=new ResizeObserver(draw);
  observer.observe(view);observer.observe(art);
  draw();
}
function isNeteaseLikedPlaylist(info){
  // 心动模式只属于网易云的喜欢歌单：其他平台还原进来的歌单也带 specialType 5，必须按当前平台挡掉。
  if(!info||isQQMode()||isExtraMode()||!loggedIn||activePlatform()!=='netease')return false;
  if(Number(info.specialType)===5&&isOwnPlaylist(info))return true;
  const likedPl=playlists.find(x=>Number(x.specialType)===5);
  return !!(likedPl&&Number(likedPl.id)===Number(info.id));
}
function playlistHeartbeatButton(info,items){
  return round('heartCircle',()=>startPlaylistHeartbeat(info,items),'心动模式','playlist-action accent');
}
function toggleCollectionShuffle(items){
  if(!player.fm&&player.mode==='shuffle'){setMode('list');return;}
  if(!items.length){toast('暂无可播放歌曲');return;}
  const keepPlaying=coverFlowController?.root.isConnected&&!player.fm&&!player.styleRadio&&
    items.length===player.queue.length&&items.every((item,i)=>String(item.id)===String(player.queue[i].id));
  setMode('shuffle');
  if(!keepPlaying)return play(items,Math.floor(Math.random()*items.length));
}
function syncCollectionShuffle(){
  document.querySelectorAll('.collection-shuffle,.playlist-shuffle').forEach(b=>b.classList.toggle('on',!player.fm&&player.mode==='shuffle'));
}
function playlistShuffleButton(items){
  return round('shuffle',()=>toggleCollectionShuffle(items),'随机播放',`playlist-action playlist-shuffle${!player.fm&&player.mode==='shuffle'?' on':''}`);
}
function playlistSelectionButton(){
  return round('select',()=>setSelecting(!selecting),'选择歌曲',`playlist-action playlist-select-toggle${selecting?' on':''}`);
}
function playlistDownloadButton(items){
  return round('downloadArrow',()=>downloadAll(items),'下载全部','playlist-action accent');
}
function allLikedMoveToolButton(){
  return prefs.allLikedInCreated===true?button('移回本地',moveAllPlatformLiked,'all-liked-move-tool','将全平台收藏移回本地聚合'):'';
}
function playlistHasRanks(info){
  return !!(route.isToplist||info.isToplist||info.ToplistType||info.toplistType||String(info.id??route.id).startsWith('rank:'));
}
function playlistRowsHTML(items,showRank=false,emptyTitle='暂无歌曲',emptyDesc=''){
  if(!items.length)return empty(emptyTitle,emptyDesc);
  const blockSize=24,grouped=items.length>=blockSize*5;
  const rows=[];
  for(let i=0;i<items.length;i++){
    if(grouped&&i%blockSize===0){
      const count=Math.min(blockSize,items.length-i);
      rows.push(`<div class="playlist-block" style="--rows:${count}">`);
    }
    rows.push(playlistTrackRow(items[i],i,items,showRank));
    if(grouped&&((i+1)%blockSize===0||i===items.length-1))rows.push('</div>');
  }
  return `<div class="playlist-tracks${selecting?' selecting':''}">${selecting?selectBar(items):''}${rows.join('')}</div>`;
}
function isCollectionLandscape(){return matchMedia('(orientation:landscape)').matches;}
function currentCollectionCoverStyle(){
  return isCollectionLandscape()?(prefs.collectionCoverStyleLandscape??prefs.collectionCoverStyle):prefs.collectionCoverStyle;
}
function usesGradientCover(){return ['gradient','gradientDimmed','gradientFlow','coverFlow'].includes(currentCollectionCoverStyle());}
// 经典竖屏歌单的次要操作按钮：只记录被用户关掉的按钮，新加的按钮默认仍然显示。
const PLAYLIST_ACTION_IDS=['heartbeat','shuffle','select','download','subscribe','locate'];
function playlistActionHiddenIDs(){
  return Array.isArray(prefs.playlistActionHidden)?prefs.playlistActionHidden.filter(id=>PLAYLIST_ACTION_IDS.includes(id)):[];
}
function playlistActionVisible(id){return !playlistActionHiddenIDs().includes(id);}
function playlistActionOptions(info){
  const options=[];
  const add=(id,label,iconName,subtitle)=>options.push({id,label,iconName,subtitle});
  if(isNeteaseLikedPlaylist(info))add('heartbeat','心动模式','heartCircle','按口味生成心动歌曲');
  add('shuffle','随机播放','shuffle','打乱顺序播放当前歌单');
  add('select','选择歌曲','select','批量下载、收藏或添加到歌单');
  add('download','下载全部','downloadArrow','下载歌单内全部歌曲');
  if(!info.platform||info.platform===activePlatform())add('subscribe','收藏歌单','starOutline','收藏或取消收藏这张歌单');
  add('locate','定位当前歌曲','locate','定位到正在播放的歌曲');
  return options;
}
function setPlaylistActionVisibility(id,visible){
  if(!PLAYLIST_ACTION_IDS.includes(id))return;
  const hidden=new Set(playlistActionHiddenIDs());
  if(visible)hidden.delete(id);else hidden.add(id);
  prefs.playlistActionHidden=[...hidden];
  savePrefs();
  if(route.kind==='playlist')render();
}
function playlistActionSettingsHTML(info){
  const rows=playlistActionOptions(info).map(option=>`<label class="list-row playlist-action-setting">${icon(option.iconName)}<span class="list-label"><strong>${e(option.label)}</strong><small>${e(option.subtitle)}</small></span><input class="toggle" type="checkbox" aria-label="${e(option.label)}" ${playlistActionVisible(option.id)?'checked':''} ${bindChange(ev=>setPlaylistActionVisibility(option.id,ev.target.checked))}></label>`).join('');
  return `<p class="group-note is-inside bottom-actions-intro">选择要显示在歌单顶部的操作按钮；关闭后只隐藏该按钮，「播放全部」始终显示。</p><div class="group playlist-action-settings">${rows}</div>`;
}
function openPlaylistActionSettings(info){
  showOverlay('playlistActions',playlistActionSettingsHTML(info),{title:'操作按钮显示',compact:true});
}
function playlistDetails(info,items){
  if(usesGradientCover())return gradientCollectionHTML(info,items,'playlist');
  const creator=info.creator?.nickname||'歌单';
  const avatar=info.creator?.avatarUrl?cover(info.creator.avatarUrl,'playlist-creator-avatar'):`<span class="playlist-creator-avatar placeholder">${icon('user')}</span>`;
  const showRank=playlistHasRanks(info);
  const playCnt=Number(info.playCount)||Number(route.playCount)||0;
  return `<div class="playlist-nav"><span class="playlist-nav-leading">${round('back',back,'返回','playlist-nav-button glass')}</span><strong class="playlist-nav-title">${e(info.name)}</strong><span class="playlist-nav-actions">${round('tune',()=>openPlaylistActionSettings(info),'编辑操作按钮','playlist-nav-button glass playlist-action-display')}${round('search',()=>{const box=$('#playlist-search');box.classList.toggle('hidden');if(!box.classList.contains('hidden'))box.querySelector('input').focus();else{box.querySelector('input').value='';filterPlaylist('');}},'歌单内搜索','playlist-nav-button glass accent')}</span></div><h1 class="sr-only">歌单</h1><div id="playlist-search" class="playlist-search hidden">${icon('search')}<input type="search" placeholder="搜索歌单内歌曲" aria-label="搜索歌单内歌曲"></div><div class="playlist-cols"><div class="playlist-col"><div class="playlist-summary">${cover(info.coverImgUrl,'playlist-cover')}<div class="playlist-summary-info"><h2>${e(info.name)}</h2><div class="playlist-creator">${avatar}<span>${e(creator)}</span>${playlistDescriptionButton(info,'playlist-description-inline','歌单简介',true)}</div><p>${info.trackCount||items.length} 首${playCnt>0?` · ${count(playCnt)} 次播放`:''}</p></div></div>${playlistDescriptionButton(info,'playlist-description','歌单简介')}<div class="playlist-actions">${button(icon('play')+`播放全部 (${items.length})`,()=>play(items),'playlist-play')}${playlistActionVisible('heartbeat')&&isNeteaseLikedPlaylist(info)?playlistHeartbeatButton(info,items):''}${playlistActionVisible('shuffle')?playlistShuffleButton(items):''}${playlistActionVisible('select')?playlistSelectionButton():''}${playlistActionVisible('download')?playlistDownloadButton(items):''}${playlistActionVisible('subscribe')&&(!info.platform||info.platform===activePlatform())?round(info.subscribed?'starFill':'starOutline',async()=>{if(!loggedIn&&!isQQMode()){openLogin();return;}await subscribe('playlist',info.id,!info.subscribed);cache.delete((isQQMode()?'qq-playlist-':'playlist-')+info.id);render();},info.subscribed?'取消收藏歌单':'收藏歌单',`playlist-action star-action${info.subscribed?' on':''}`):''}${playlistActionVisible('locate')?playlistLocateButton(items):''}</div></div><div class="playlist-col">${playlistRowsHTML(items,showRank)}</div></div>`;
}
function filterPlaylist(query){
  const term=query.trim().toLowerCase();
  document.querySelectorAll('.playlist-track, .collection-gradient .track-row').forEach(row=>{
    const text=row.dataset.search??row.querySelector('.track-info')?.textContent.toLowerCase()??'';
    const hidden=!!term&&!text.includes(term);
    if(row.hidden!==hidden)row.hidden=hidden;
  });
  // A skipped block must reserve only matching rows, including after clearing search.
  document.querySelectorAll('.playlist-block').forEach(block=>{
    const count=term?block.querySelectorAll('.playlist-track:not([hidden])').length:block.childElementCount;
    block.hidden=count===0;
    block.style.setProperty('--rows',String(count));
  });
}
function setupPlaylistSearch(){
  const input=$('#playlist-search input');if(input)input.addEventListener('input',()=>filterPlaylist(input.value));
}
function songPageTools(platform){
  const attributes=platform?` data-platform="${e(platform)}"`:'';
  return `<div class="detail-tools${platform?' recommendation-list-actions':''}"${attributes}>${button(icon('play')+' 播放全部',()=>play(listTracks),'accent')}<span>${listTracks.length} 首</span></div>`;
}
async function loadPlaylist(id,previous,request=api){
  const data=await request('/v6/playlist/detail',{id,n:100000,s:8});
  const info=data.playlist;if(!info)throw new Error('内容暂不可用');
  let songs=info.tracks||[];const preview=songs;const ids=(info.trackIds||[]).map(x=>x.id);
  if(ids.length>songs.length){songs=[];for(let i=0;i<ids.length;i+=400){const details=await request('/v3/song/detail',{c:JSON.stringify(ids.slice(i,i+400).map(id=>({id})))});songs.push(...details.songs);}}
  songs=preserveTrackCovers(preserveTrackCovers(songs,preview),previous?.playlist?.tracks||[]);
  return {...data,playlist:{...info,tracks:songs}};
}
async function loadRecommendedNeteasePlaylist(id,previous){
  const request=await neteaseDiscoveryRequest();
  try{return await loadPlaylist(id,previous,request);}
  catch(error){
    if(request===api)throw error;
    return loadPlaylist(id,previous);
  }
}
async function playlistPage(ticket){
  const id=route.id,targetPlatform=route.platform||activePlatform(),isExtra=['kugou','qishui','bodian','spotify','applemusic'].includes(targetPlatform),isQQ=targetPlatform==='qq',isToplist=!!route.isToplist;
  const recommended=!!route.platform&&(route.fromRecommendation===true||history.some(x=>x.route.kind==='explore'));
  const qqPublicRead=route.publicRead===true||recommended;
  const sourceAccount=recommended?homeAccountSlot(targetPlatform):null;
  const qqUin=route.accountUin||(isQQ&&recommended&&targetPlatform!==activePlatform()?String(sourceAccount?.id||sourceAccount?.uin||''):'');
  const sourceScope=String(sourceAccount?.id||sourceAccount?.accountId||sourceAccount?.uin||'guest');
  const baseKey=(isExtra?('extra-playlist-'+targetPlatform+'-'):(isQQ?(isToplist?'qq-top-':'qq-playlist-'):'playlist-'))+id;
  const key=recommended?`recommend-playlist:${targetPlatform}:${sourceScope}:${baseKey}`:baseKey;
  const diskKey=recommended?key:(isExtra?`extraPlaylistCache:${targetPlatform}:${extraOwnerId()||'0'}:${id}`:(isQQ?`qqPlaylistCache:${qqAccount.uin||'0'}:${isToplist?'top-':''}${id}`:''));
  const session=sessionGeneration,current=()=>ticket===renderID&&session===sessionGeneration;
  const storeKey=recommended||isToplist||qqUin||route.isRadio?'':playlistSnapshotKey(targetPlatform,id);
  let saved=storeKey&&!cache.has(key)?await librarySnapshot(storeKey):null;
  if(!current())return;
  if(storeKey&&!saved&&!cache.has(key)&&navigator.onLine===false&&liked.size){
    const favorites=isQQ?qqLibrary?.likedPlaylist:isExtra?extraLibrary?.likedPlaylist:playlists.find(p=>p.specialType===5);
    if(favorites&&String(favorites.id)===String(id)){
      const local=await native('downloads').catch(()=>[]);
      if(!current())return;
      const tracks=local.filter(t=>liked.has(t.id)||liked.has(Number(t.id))).map(t=>track(t));
      if(tracks.length)saved={playlist:{...favorites,tracks}};
    }
  }
  const snapshot=cache.get(key)||saved||(diskKey?read(diskKey,undefined):undefined)||undefined;
  if(snapshot&&!cache.has(key))cache.set(key,snapshot);
  const show=async data=>{
    const info={...data.playlist,platform:targetPlatform};
    if(isQQ&&targetPlatform===activePlatform()&&isQQLikedPlaylist(info)){
      if(!info.coverImgUrl||!String(info.coverImgUrl).startsWith('data:')){
        info.coverImgUrl=qqLikedDefaultCoverDataURL();
      }
      info.description=getQQLikedLocalDesc(info.id);
    }
    if(isExtra){
      if(!info.coverImgUrl&&info.coverUrl)info.coverImgUrl=info.coverUrl;
      if(isOwnPlaylist(info)){
        if(!info.coverImgUrl)info.coverImgUrl=extraDefaultCoverDataURL();
        const localDesc=getExtraLocalDesc(info.id);
        if(localDesc!==null)info.description=localDesc;
      }
    }
    if(isQQ&&info.subscribed==null){
      info.subscribed=(qqLibrary?.collectedPlaylists||[]).some(p=>String(p.id)===String(info.id));
    }
    // 歌单排序与官方双向同步：刷新时始终以官方顺序为准，清除旧的本地残留排序覆盖。
    const key=playlistOrderKey(id);
    if(key&&!info.isLocalPlaylist)try{localStorage.removeItem(key);}catch{}
    const tracks=uniqueTracks(info.tracks||[]);
    if(data!==snapshot&&navigator.onLine!==false&&tracks.some(t=>t.cover))await preloadCoversAsync(tracks,18);
    if(!current())return;
    detail={...info,kind:'playlist'};listTracks=tracks;updatePlaylistPage(info,tracks);
    // 缓存有目标行就立即定位，缺页时继续等网络补齐，避免刷新后再次抢走滚动位置。
    if(queueFocusRoute===route)requestAnimationFrame(()=>{
      if(current()&&queueFocusRoute===route&&locateQueueSource())queueFocusRoute=null;
    });
  };
  if(!snapshot)loading('歌单',true);
  const showing=snapshot?show(snapshot):null;
  if(snapshot&&navigator.onLine===false){await showing;markTruncatedPlaylist(!!snapshot.playlist?.truncated);return;}
  try{
    const isRadio=isExtra&&route.isRadio===true;
    const fresh=isExtra?{playlist:await native(isRadio?'extraQishuiRadioTracks':'extraPlaylistDetail',isRadio?{id:String(id)}:{id:String(id),isToplist,listId:route.listId||'',specialId:route.specialId||'',sourceType:route.sourceType||0,platform:targetPlatform})}:(isQQ?await native(isToplist?'qqToplistDetail':'qqPlaylistDetail',{id:String(id),accountUin:qqUin,publicRead:qqPublicRead}):recommended?await loadRecommendedNeteasePlaylist(id,snapshot):await loadPlaylist(id,snapshot));
    if(isExtra&&fresh?.playlist){
      const pl=fresh.playlist;
      if((!pl.name||pl.name==='歌单')&&route.name)pl.name=route.name;
      if(!pl.coverImgUrl&&!pl.coverUrl&&route.coverUrl)pl.coverImgUrl=pl.coverUrl=route.coverUrl;
      if(!pl.coverImgUrl&&pl.coverUrl)pl.coverImgUrl=pl.coverUrl;
      if(!pl.playCount&&route.playCount)pl.playCount=route.playCount;
      if(!pl.creator&&targetPlatform)pl.creator={nickname:platformFullName(targetPlatform)};
    }
    await showing;
    if(!current()||cache.get(key)!==snapshot)return;
    if(snapshot&&(!Array.isArray(fresh?.playlist?.tracks)||navigator.onLine===false||
        (!fresh.playlist.tracks.length&&snapshot.playlist?.tracks?.length&&fresh.playlist.trackCount!==0)))return;
    markTruncatedPlaylist(false);
    cache.set(key,fresh);
    if(storeKey&&Array.isArray(fresh?.playlist?.tracks))void librarySnapshot(storeKey,{playlist:fresh.playlist});
    else if(diskKey&&fresh?.playlist){
      try{
        const pl=fresh.playlist;
        const truncated=Array.isArray(pl.tracks)&&pl.tracks.length>500;
        const lite={playlist:{...pl,tracks:Array.isArray(pl.tracks)?pl.tracks.slice(0,500):[],truncated}};
        write(diskKey,lite);
      }catch{}
    }
    if(!snapshot||JSON.stringify(snapshot)!==JSON.stringify(fresh))await show(fresh);
  }catch(err){if(!snapshot)throw err;}
}
/** 离线快照只存了前 500 首：给个明确提示，避免用户以为是完整歌单。 */
function markTruncatedPlaylist(truncated){
  const page=$('#page');
  if(!page)return;
  const old=page.querySelector('.playlist-truncated-note');
  if(!truncated){if(old)old.remove();return;}
  if(old)return;
  const host=page.querySelector('.playlist-col');
  if(!host)return;
  const note=document.createElement('div');
  note.className='playlist-truncated-note';
  note.textContent='离线预览：只缓存了前 500 首，完整内容需联网刷新';
  host.insertBefore(note,host.firstChild);
}

function updatePlaylistPage(info,items){
  const page=$('#page'),scroll=page.scrollTop,input=$('#playlist-search input');
  const searchBox=input?.closest('#playlist-search');
  const searchOpen=!!searchBox&&(searchBox.classList.contains('floating-search')?searchBox.classList.contains('is-open'):!searchBox.classList.contains('hidden')),query=input?.value||'',focused=document.activeElement===input;
  const columnSelector='.collection-list,.playlist-col:last-child';
  const columnScroll=page.querySelector(columnSelector)?.scrollTop||0;
  const next=document.createElement('template');next.innerHTML=playlistDetails(info,items);
  // Reuse decoded images so a silent refresh never blanks unchanged artwork.
  const imageKey=img=>img.className+'|'+(img.getAttribute('data-src')||img.getAttribute('src'));
  const images=new Map();for(const img of page.querySelectorAll('img')){const key=imageKey(img);if(!images.has(key))images.set(key,[]);images.get(key).push(img);}
  for(const img of next.content.querySelectorAll('img')){const old=images.get(imageKey(img))?.shift();if(old)img.replaceWith(old);}
  page.replaceChildren(next.content);page.dataset.rendered=route.kind;page.dataset.routeId=route.id==null?'':String(route.id);page.classList.toggle('has-track',!!player.queue[player.index]);setupPlaylistSearch();applyCollectionPalette(page);mountCollectionCoverFlow(page,items);relayoutCollectionLocator(page);
  const search=$('#playlist-search input');if(search&&searchOpen){const nextBox=search.closest('#playlist-search');if(nextBox.classList.contains('floating-search')){nextBox.classList.add('is-open');nextBox.setAttribute('aria-hidden','false');}else nextBox.classList.remove('hidden');search.value=query;filterPlaylist(query);if(focused&&performance.now()>=rotationUntil)search.focus({preventScroll:true});}
  page.scrollTop=scroll;
  const column=page.querySelector(columnSelector);if(column)column.scrollTop=columnScroll;
}
async function loadAllNeteaseArtistAlbums(aid){
  const out=[],seen=new Set();
  let offset=0;
  for(let p=0;p<25;p++){
    const res=await api('/artist/albums/'+aid,{limit:100,offset,total:true});
    const batch=res?.hotAlbums||[];
    if(!batch.length)break;
    let added=0;
    for(const al of batch){
      const key=String(al?.id??'');
      if(key&&seen.has(key))continue;
      if(key)seen.add(key);
      out.push(al);added++;
    }
    if(!res?.more||added===0)break;
    offset+=batch.length;
  }
  return out;
}
const artistSongsState=new Map();
async function loadMoreArtistSongs(stateKey,targetPlatform,info,r){
  const st=artistSongsState.get(stateKey);
  if(!st||st.loading)return;
  st.expanded=true;
  if(!st.hasMore){render();return;}
  st.loading=true;render();
  try{
    const seen=new Set(st.songs.map(s=>String(s.id)));
    let more=false;
    if(targetPlatform==='qq'){
      const mid=info.mid||r.mid||info.id||r.id;
      let begin=st.songs.length;
      for(let p=0;p<3;p++){
        const res=await native('qqArtistSongs',{mid:String(mid),begin,number:100});
        const batch=Array.isArray(res?.songs)?res.songs:[];
        if(!batch.length){more=false;break;}
        let added=0;
        for(const s of batch){
          const k=String(s.id);
          if(seen.has(k))continue;
          seen.add(k);st.songs.push(s);added++;
        }
        more=!!res?.hasMore&&added>0;
        begin+=batch.length;
        if(!more)break;
      }
    }else if(targetPlatform==='netease'){
      const aid=info.id||r.id;
      let offset=st.songs.length;
      for(let p=0;p<3;p++){
        const res=await api('/v1/artist/songs',{id:aid,order:'hot',limit:100,offset,private_cloud:'true',work_type:1});
        const batch=(res?.songs||[]).map(track);
        if(!batch.length){more=false;break;}
        let added=0;
        for(const s of batch){
          const k=String(s.id);
          if(seen.has(k))continue;
          seen.add(k);st.songs.push(s);added++;
        }
        more=!!res?.more&&added>0;
        offset+=batch.length;
        if(!more)break;
      }
    }
    st.hasMore=more;
  }catch(err){
    toast('加载更多歌曲失败：'+(err?.message||'请重试'));
  }finally{
    st.loading=false;
    if(route.kind==='artist')render();
  }
}
// 专辑/歌手页横屏：和歌单页同一套两栏（左信息 / 右列表），两栏各自滚动。
function detailCols(left,right){return `<div class="detail-cols"><div class="detail-col">${left}</div><div class="detail-col">${right}</div></div>`;}
async function detailPage(){
  const r={...route};
  const targetPlatform=r.platform||(r.mid?'qq':'netease'),isQQ=targetPlatform==='qq',extra=!['qq','netease'].includes(targetPlatform);
  if(!r.id&&!r.mid&&(targetPlatform==='netease'||!r.name))return empty('内容不存在','缺少编号','music');
  const key=JSON.stringify(['entity',targetPlatform,r.kind,r.mid||r.id||[r.name,r.by]]);
  const data=await cached(key,()=>loadEntity(r,targetPlatform));
  let info,songs;
  if(r.kind==='album'){info=data.album;songs=data.songs||[];}
  else{info=data.artist;songs=data.hotSongs||[];}
  if(!info)throw new Error('内容暂不可用');
  detail={...info,kind:r.kind};listTracks=uniqueTracks(songs);
  if(r.kind==='album'&&usesGradientCover()){
    let subscribed=albumFavorites.get(info.id)??info.subscribed??info.isSub;
    if(subscribed==null&&loggedIn&&targetPlatform==='netease'){
      const favorites=await cached('album-favorites',()=>api('/album/sublist',{limit:500,offset:0,total:true})).catch(()=>null);
      subscribed=(favorites?.data||[]).some(a=>Number(a.id)===Number(info.id));
    }
    return gradientCollectionHTML({...info,subscribed},listTracks,'album');
  }
  if(r.kind==='artist'){
    const stateKey=key;
    let st=artistSongsState.get(stateKey);
    if(!st){
      const initial=listTracks.slice();
      st={songs:initial,expanded:false,hasMore:(!extra&&initial.length>=30),loading:false};
      artistSongsState.set(stateKey,st);
    }
    listTracks=st.songs;
    const displayedSongs=st.expanded?listTracks:listTracks.slice(0,50);
    setTimeout(()=>preloadCovers(displayedSongs),0);
    let artistAlbums=[];
    if(r.section==='albums'){
      if(isQQ){
        artistAlbums=data.hotAlbums||[];
      }else if(extra){
        const aid=String(info.id||r.id||'');
        const aname=String(info.name||r.name||'');
        artistAlbums=await cached(`extra-artist-albums:${targetPlatform}:${aid}:${aname}`,()=>native('extraArtistAlbums',{platform:targetPlatform,id:aid,name:aname})).catch(()=>[]);
      }else{
        const aid=info.id||r.id;
        if(aid){
          artistAlbums=await cached(`artist-albums:${aid}`,()=>loadAllNeteaseArtistAlbums(aid)).catch(()=>[]);
        }
      }
    }
    const showMoreBtn=r.section!=='albums'&&((!st.expanded&&(listTracks.length>50||st.hasMore))||(st.expanded&&st.hasMore));
    const listFooter=showMoreBtn
      ?`<div class="artist-songs-footer">${button(st.loading?'加载中…':(st.expanded?'加载更多':'查看全部'),()=>loadMoreArtistSongs(stateKey,targetPlatform,info,r),'artist-view-all-btn')}</div>`
      :'';
    const artistSubscribed=!!(info.followed||info.subscribed);
    const canSubArtist=targetPlatform==='netease'&&loggedIn&&!isQQMode()&&!isExtraMode();
    return gradientCollectionHTML({...info,subscribed:artistSubscribed},displayedSongs,'playlist',{
      style:'gradient',
      isArtist:true,
      extra,
      targetPlatform,
      artistSection:r.section,
      albums:artistAlbums,
      canSubscribeArtist:canSubArtist,
      listFooter
    });
  }
  const author=r.kind==='album'?info.artist?.name:(info.alias||[]).join(' / ');
  let html=header(r.kind==='album'?'专辑':'歌手',round('more',()=>detailMenu(),'更多选项'));
  setTimeout(()=>preloadCovers(listTracks),0);
  let left=`<div class="detail-hero">${r.kind==='album'?`<div class="detail-cover-wrap">${cover(info.coverImgUrl||info.picUrl,'detail-cover')}</div>`:cover(info.coverImgUrl||info.picUrl,'detail-cover')}<h2>${e(info.name)}</h2>${author?`<p class="secondary">${e(author)}</p>`:''}${info.description?`<p class="description">${e(info.description)}</p>`:''}<div class="detail-actions">${button(icon('play')+' 播放',()=>play(listTracks),'primary')}${button(icon('shuffle')+' 随机播放',()=>toggleCollectionShuffle(listTracks),'muted-button')}</div></div>`;
  if(r.kind==='artist')left+=`<div class="chips">${button('热门歌曲',()=>{route.section='songs';render();},`chip ${r.section!=='albums'?'active':''}`)}${button('专辑',()=>{route.section='albums';render();},`chip ${r.section==='albums'?'active':''}`)}${isQQ||extra?'':button('关注歌手',()=>subscribe('artist',r.id,true),'chip')}</div>`;
  if(r.kind==='artist'&&r.section==='albums'){
    let list=[];
    if(isQQ)list=data.hotAlbums||[];
    else if(extra)list=await cached(`extra-artist-albums:${targetPlatform}:${info.id||r.id||''}:${info.name||r.name||''}`,()=>native('extraArtistAlbums',{platform:targetPlatform,id:String(info.id||r.id||''),name:String(info.name||r.name||'')})).catch(()=>[]);
    else if(info.id||r.id){list=await cached(`artist-albums:${info.id||r.id}`,()=>loadAllNeteaseArtistAlbums(info.id||r.id));}
    return html+detailCols(left,list.length?`<div class="grid">${list.map(x=>card({...x,platform:targetPlatform,cardSubtitle:albumPublishYear(x)},'album')).join('')}</div>`:empty('暂无专辑'));
  }
  left+=`<div class="detail-tools"><span>${listTracks.length} 首歌曲</span>${button(icon('download')+' 下载全部',()=>downloadAll(listTracks),'accent')}</div>`;
  return html+detailCols(left,tracksHTML(listTracks,true));
}
function listRow(label,name,fn,extra='',rowClass=''){return button(`${icon(name)}<span>${e(label)}</span>${extra}${icon('chevron','chevron')}`,fn,('list-row '+rowClass).trim(),label);}
// 账号来源始终是原生登录状态；这里只保存歌单和歌曲元数据。
let libraryDatabase;
async function librarySnapshot(key,value){
  if(!key)return;
  try{
    if(libraryDatabase==null)libraryDatabase=new Promise((resolve,reject)=>{
      const req=indexedDB.open('AntunesLibrary',1);
      req.onupgradeneeded=()=>req.result.createObjectStore('snapshots');
      req.onsuccess=()=>resolve(req.result);
      req.onerror=()=>{libraryDatabase=null;reject(req.error);};
    });
    const db=await libraryDatabase;
    return await new Promise((resolve,reject)=>{
      const tx=db.transaction('snapshots',value===undefined?'readonly':'readwrite');
      const store=tx.objectStore('snapshots');
      const request=value===undefined?store.get(key):store.put(value,key);
      tx.oncomplete=()=>resolve(request.result);
      tx.onabort=()=>reject(tx.error);
    });
  }catch{return undefined;}
}
function playlistSnapshotKey(platform,id){
  const owner=platform==='netease'?accountOwner():platform==='qq'?qqAccount.uin:extraOwnerId();
  if(platform!==activePlatform()||!owner||!id)return '';
  return JSON.stringify(['playlist',platform,String(owner),String(id)]);
}
async function restoreLibrary(){
  const session=sessionGeneration;
  if(isQQMode()){
    qqLibrary=readCachedQQLibrary();
    const snapshot=await librarySnapshot(playlistSnapshotKey('qq',qqLibrary?.likedPlaylist?.id));
    if(session===sessionGeneration&&snapshot?.playlist?.tracks)liked=new Set(snapshot.playlist.tracks.map(t=>t.id));
  }else if(isExtraMode()){
    extraLibrary=readCachedExtraLibrary();
    if(Array.isArray(extraLibrary?.likedIds))liked=new Set(extraLibrary.likedIds);
  }else if(loggedIn){
    const slots=await native('listAccounts').catch(()=>[]);
    if(session!==sessionGeneration)return;
    const active=slots.find(x=>x.active&&x.platform==='netease');
    const uid=Number(active?.id);
    if(!uid)return;
    accountSlots=slots;
    const saved=await librarySnapshot('ne:'+uid);
    if(session!==sessionGeneration)return;
    account={userId:uid,nickname:active.nickname,avatarUrl:active.avatarUrl};
    if(saved?.profile?.userId===uid){
      account=saved.profile;
      playlists=saved.playlists;
      liked=new Set(saved.ids);
    }
    syncAccountSections();
  }
}
async function loadAccount(){
  if(!loggedIn){account=null;playlists=[];liked.clear();return;}
  const session=sessionGeneration;
  if(!account)await restoreLibrary();
  if(session!==sessionGeneration||navigator.onLine===false)return;
  const data=await api('/nuser/account/get').catch(err=>{if(!account)throw err;});
  if(session!==sessionGeneration||!data?.profile?.userId)return;
  account=data.profile;
  syncAccountSections();
  void refreshUnreadMessages();
  if(account.avatarUrl&&account.avatarUrl!==prefs.avatarUrl){prefs.avatarUrl=account.avatarUrl;savePrefs();}
  const uid=account.userId;
  const results=await Promise.allSettled([api('/user/playlist',{uid,limit:2000,offset:0,includeVideo:true}),api('/song/like/get',{uid})]);
  if(session!==sessionGeneration||accountOwner()!==uid||navigator.onLine===false)return;
  const lists=results[0].value?.playlist,ids=results[1].value?.ids;
  if(Array.isArray(lists)&&!lists.length&&playlists.length)return;
  if(Array.isArray(lists))playlists=lists;
  if(Array.isArray(ids))liked=new Set(ids);
  const {userId,nickname,avatarUrl,vipType,signature,backgroundUrl}=account;
  await librarySnapshot('ne:'+uid,{profile:{userId,nickname,avatarUrl,vipType,signature,backgroundUrl},playlists,ids:[...liked]});
  if(session===sessionGeneration)void warmLibraryPlaylists(playlists.filter(p=>p.specialType===5||p.creator?.userId===uid));
}
let warmingLibrary=0;
async function warmLibraryPlaylists(rows){
  const generation=++warmingLibrary,session=sessionGeneration,platform=activePlatform();
  const valid=()=>session===sessionGeneration&&generation===warmingLibrary&&navigator.onLine!==false;
  for(const row of rows){
    if(!valid()||navigator.connection?.saveData||navigator.connection?.type==='cellular')return;
    const key=playlistSnapshotKey(platform,row?.id);
    if(!key||row.isToplist)continue;
    const saved=await librarySnapshot(key);
    if(!valid())return;
    if(saved?.playlist?.tracks?.length&&saved.playlist.tracks.length===row.trackCount&&saved.playlist.updateTime===row.updateTime)continue;
    try{
      const id=row.id;
      const data=platform==='netease'?await loadPlaylist(id,saved):platform==='qq'
        ?await native('qqPlaylistDetail',{id:String(id)})
        :{playlist:await native('extraPlaylistDetail',{id:String(id),platform,listId:row.listId||'',specialId:row.specialId||'',sourceType:row.sourceType||0})};
      if(!valid())return;
      if(data?.playlist?.tracks?.length)await librarySnapshot(key,{playlist:data.playlist});
    }catch{}
  }
}
window.addEventListener('online',async()=>{
  const session=sessionGeneration;
  try{
    if(loggedIn)await loadAccount();
    else if(isQQMode())await loadQQLibrary();
    else if(isExtraMode())await loadExtraLibrary();
    if(session===sessionGeneration){
      tabViewCache.delete('library');
      if(route.kind==='library'||route.kind==='playlist')render();
    }
  }catch{}
});
const profileBioKey=userID=>'customProfileBio.'+userID;
const customProfileBio=userID=>prefs[profileBioKey(userID)]||'';
const qqBioOwner=()=>qqAccount.uin?('qq:'+qqAccount.uin):'';
const activeProfileBioOwner=()=>isExtraMode()?extraAccount.id:isQQMode()?qqBioOwner():accountOwner();
// “我的音乐”那一组：顺序与开关与设置里的“我的音乐板块”共用同一批 prefs 键
const LIBRARY_ROWS=[['liked','我喜欢的音乐','heartFill','libLiked','liked-row'],['localPlaylists','本地聚合','music','libLocalPlaylists',''],['daily','每日推荐','calendarFill','libDaily',''],['recents','最近播放','clockFill','libRecents',''],['collections','我的收藏','starFill','libCollections',''],['downloads','我的下载','downloadFill','libDownloads',''],['cloud','音乐云盘','cloudFill','libCloud',''],['rank','听歌排行','eq','libRank','']];
function normalizeLibraryOrder(rawOrder,base){
  const list=Array.isArray(rawOrder)&&rawOrder.length?rawOrder.slice():base.map(r=>r[0]);
  if(!list.includes('localPlaylists')){
    const likedIdx=list.indexOf('liked');
    if(likedIdx>=0)list.splice(likedIdx+1,0,'localPlaylists');
    else list.unshift('localPlaylists');
  }
  return list;
}
function platformLibraryRows(){
  const ap=activePlatform();
  if(ap==='netease')return LIBRARY_ROWS;
  if(ap==='qq')return LIBRARY_ROWS.filter(r=>r[0]!=='cloud');
  if(ap==='kugou')return LIBRARY_ROWS.filter(r=>r[0]!=='collections');
  if(ap==='bodian'||ap==='spotify'||ap==='applemusic')return LIBRARY_ROWS.filter(r=>r[0]!=='collections'&&r[0]!=='cloud');
  if(ap==='qishui')return LIBRARY_ROWS.filter(r=>r[0]!=='collections'&&r[0]!=='daily'&&r[0]!=='cloud');
  return LIBRARY_ROWS;
}
function libraryOrderedRows(){
  const base=platformLibraryRows();
  const order=normalizeLibraryOrder(prefs.libraryOrder,base);
  const rank=k=>{const i=order.indexOf(k);return i<0?order.length+1:i;};
  return [...base].sort((a,b)=>rank(a[0])-rank(b[0])).filter(r=>prefs[r[3]]!==false);
}
async function syncQQLikedIDs(likedId){
  if(!likedId||!isQQMode())return;
  const session=sessionGeneration;
  try{
    const key='qq-playlist-'+likedId;
    const data=await native('qqPlaylistDetail',{id:String(likedId)});
    if(session!==sessionGeneration||!isQQMode()||String(qqLibrary?.likedPlaylist?.id)!==String(likedId))return;
    const tracks=uniqueTracks(data?.playlist?.tracks||data?.tracks||[]);
    if(navigator.onLine===false||(!tracks.length&&qqLibrary?.likedPlaylist?.trackCount!==0))return;
    if(data?.playlist){
      cache.set(key,data);
      void librarySnapshot(playlistSnapshotKey('qq',likedId),{playlist:data.playlist});
    }
    liked=new Set(tracks.map(t=>t.id));
    if(['playlist','album','artist','daily','search'].includes(route.kind))render();
    updateNowPlaying(true);
  }catch{}
}
function qqLibraryCacheKey(){return `qqLibraryCache:${qqAccount.uin||'0'}`;}
function readCachedQQLibrary(){
  if(!qqAccount.loggedIn||!qqAccount.uin)return null;
  const snap=read(qqLibraryCacheKey(),null);
  return snap&&typeof snap==='object'?snap:null;
}
function saveCachedQQLibrary(lib){
  if(!qqAccount.loggedIn||!qqAccount.uin||!lib)return;
  try{write(qqLibraryCacheKey(),lib);}catch{}
}
async function loadQQLibrary(){
  if(!qqAccount.loggedIn){qqLibrary=null;return null;}
  const session=sessionGeneration;
  const cachedLib=!qqLibrary?readCachedQQLibrary():null;
  if(cachedLib)qqLibrary=cachedLib;
  if(navigator.onLine===false)return qqLibrary;
  try{
    const lib=await native('qqLibrary');
    if(session!==sessionGeneration)return null;
    if(navigator.onLine===false||!lib||(!lib.likedPlaylist&&!lib.createdPlaylists?.length&&!lib.collectedPlaylists?.length))return qqLibrary;
    if(!lib.likedPlaylist&&qqLibrary?.likedPlaylist){
      lib.likedPlaylist=qqLibrary.likedPlaylist;
      if(!lib.createdPlaylists?.length)lib.createdPlaylists=qqLibrary.createdPlaylists;
    }
    qqLibrary=lib;
    saveCachedQQLibrary(lib);
    if(lib?.profile){
      qqAccount={...qqAccount,...lib.profile,loggedIn:true};
      if(qqAccount.avatarUrl&&qqAccount.avatarUrl!==prefs.avatarUrl){prefs.avatarUrl=qqAccount.avatarUrl;savePrefs();}
    }
    if(lib?.likedPlaylist?.id)void syncQQLikedIDs(lib.likedPlaylist.id);
    void warmLibraryPlaylists(lib.createdPlaylists||[]);
    return lib;
  }catch{
    return qqLibrary;
  }
}
async function openQuickAccountSwitcher(anchor){
  const existing=document.querySelector('#quick-account-popover');
  if(existing){existing.remove();return;}
  await loadSavedAccounts().catch(()=>{});
  const fromDock=anchor instanceof Element;
  if(fromDock&&!anchor.isConnected)return;
  const btn=fromDock?anchor:document.querySelector('.top-bar button[aria-label="快速切换账号"]');
  const rect=btn?btn.getBoundingClientRect():{bottom:96,right:innerWidth-16};
  const accountAvatar=url=>url?cover(url,'account-row-avatar'):icon('user');
  const rows=accountSlots.length?accountSlots.map(a=>{
    const p=a.platform||'netease';
    const name=a.nickname||(platformFullName(p)+'账号');
    const tag=`<span class="quick-account-tag">${e(platformShortName(p))}</span>`;
    const expired=a.sessionExpired===true?'<span class="expired-tag">（登录过期，请重新登录）</span>':'';
    const activeMark=a.active?icon('tick','quick-account-tick'):'';
    return button(`${accountAvatar(a.avatarUrl||'')}<span class="quick-account-meta"><strong>${e(name)}</strong>${expired}${tag}</span>${activeMark}`,async()=>{
      document.querySelector('#quick-account-popover')?.remove();
      if(a.active)return;
      await switchSavedAccount(a);
    },`quick-account-item${a.active?' active':''}`,name);
  }).join(''):`<div class="quick-account-empty">暂无已登录账号</div>`;
  const wrap=document.createElement('div');
  wrap.id='quick-account-popover';
  wrap.className='quick-account-backdrop';
  const top=Math.round(rect.bottom+8);
  const menuW=Math.min(248,innerWidth-24);
  const left=Math.max(12,Math.min(innerWidth-menuW-12,Math.round(rect.left+rect.width/2-menuW/2)));
  const placement=fromDock?'bottom:'+Math.round(innerHeight-rect.top+8)+'px;max-height:'+Math.max(60,rect.top-50)+'px;overflow:auto':'top:'+top+'px';
  wrap.innerHTML=`<div class="quick-account-menu glass" style="${placement};left:${left}px"  role="menu" aria-label="快速切换账号">${rows}</div>`;
  wrap.addEventListener('click',ev=>{if(ev.target===wrap)wrap.remove();});
  document.body.append(wrap);
}
// 「我的」页「创建的歌单」里追加其他已登录账号的歌单：只读，失败就当没有。
let otherAccountPlaylistsCache=null,otherAccountScopesCache=null;
function invalidateOtherAccountPlaylists(){otherAccountPlaylistsCache=null;}
// 「主页歌单展示」下每个其他账号一个开关，值形如 kugou:861011571，存 prefs 的逗号串。
function hiddenOtherScopes(){
  // 早期版本可能写入 kugou:kg:123 这类带平台前缀的记录 id，读取时统一收敛成 iOS 的 platform:accountId。
  return new Set(String(prefs.libraryHiddenOtherAccountScopes||'').split(',').map(s=>s.trim()).filter(Boolean).map(scope=>{
    const i=scope.indexOf(':');
    if(i<0)return scope;
    const platform=scope.slice(0,i);
    const short=platform==='kugou'?'kg':platform==='qishui'?'qs':platform==='bodian'?'bd':platform==='spotify'?'sp':platform==='applemusic'?'am':platform;
    let id=scope.slice(i+1);
    if(id.startsWith(short+':'))id=id.slice(short.length+1);
    if(id.startsWith(platform+':'))id=id.slice(platform.length+1);
    return platform+':'+id;
  }));
}
function setOtherScopeHidden(key,hidden){
  const set=hiddenOtherScopes();
  if(hidden)set.add(key);else set.delete(key);
  prefs.libraryHiddenOtherAccountScopes=[...set].join(',');
  savePrefs();
  invalidateOtherAccountPlaylists();
  refreshSettings();
  if(route.kind==='library')render();
}
async function loadOtherAccountScopes(force=false){
  if(otherAccountScopesCache&&!force)return otherAccountScopesCache;
  try{
    const res=await native('otherAccountPlaylists',{accountsOnly:true,exclude:[]});
    otherAccountScopesCache=res?.accounts||[];
  }catch(e){otherAccountScopesCache=[];}
  return otherAccountScopesCache;
}
function otherAccountScopeRows(){
  if(prefs.libraryShowsOtherAccountsPlaylists!==true)return '';
  if(!otherAccountScopesCache){
    // 账号清单来自原生（只列举，不发歌单请求），拿到后原地重渲染这一屏。
    void loadOtherAccountScopes().then(()=>{if(overlayKind==='settings'&&settingsCategory==='sections')refreshSettings();});
    return '<p class="other-accounts-empty">读取账号…</p>';
  }
  if(!otherAccountScopesCache.length)return '<p class="other-accounts-empty">没有其他已保存账号。</p>';
  const hidden=hiddenOtherScopes();
  return otherAccountScopesCache.map(account=>{
    const key=account.scope||`${account.platform}:${account.accountId}`;
    const label=`${platformFullName(account.platform)} · ${account.nickname||account.accountId}`;
    return `<label class="list-row"><span>${e(label)}</span><input class="toggle" type="checkbox" ${hidden.has(key)?'':'checked'} ${bindChange(ev=>setOtherScopeHidden(key,!ev.target.checked))}></label>`;
  }).join('');
}
async function loadOtherAccountPlaylists(){
  const now=Date.now();
  if(otherAccountPlaylistsCache&&now-otherAccountPlaylistsCache.at<60000)return otherAccountPlaylistsCache.list;
  let list=[];
  try{
    const res=await native('otherAccountPlaylists',{exclude:[...hiddenOtherScopes()]});
    // 切账号瞬间原生 activeId 可能还没更新，会把自己账号的歌单也列进来（表现为自建歌单出现两遍）；
    // 这里再按当前激活账号过滤一次，缓存也就不会把重复行留满 60s。
    const selfPlatform=isExtraMode()?extraAccount.platform:(loggedIn?'netease':(isQQMode()?'qq':''));
    const selfId=isExtraMode()?String(extraAccount.id||''):(loggedIn?String(accountOwner()||''):(isQQMode()?String(qqAccount.uin||''):''));
    list=(res?.playlists||[]).filter(x=>{
      if(!x||!x.playlistId||!x.platform)return false;
      if(!selfPlatform||!selfId)return true;
      if(x.platform!==selfPlatform)return true;
      const id=String(x.accountId||'');
      return id!==selfId&&id!==`${selfPlatform}:${selfId}`;
    });
  }catch(e){list=[];}
  otherAccountPlaylistsCache={at:now,list};
  try{write('otherAccountPlaylistsCache:v1',{at:now,list});}catch{}
  return list;
}
function readCachedOtherAccountPlaylists(){
  if(otherAccountPlaylistsCache?.list)return otherAccountPlaylistsCache.list;
  try{
    const saved=read('otherAccountPlaylistsCache:v1',null);
    if(saved&&Array.isArray(saved.list))return saved.list;
  }catch{}
  return null;
}
function libraryPlaylistEntry(key,x,pic,open,kind='自建'){
  const entry={key,name:x.name||'未命名歌单',trackCount:x.trackCount||0,kind,cover:pic,open};
  entry.html=button(`${cover(entry.cover,'playlist-thumb')}<span class="list-label"><strong>${e(entry.name)}</strong><small>${entry.trackCount} 首${kind==='自建'?'':` · ${e(kind)}`}</small></span>${icon('chevron','chevron')}`,open,'list-row');
  if(key.startsWith('local:'))entry.html=entry.html.replace('<button ',`<button data-local-id="${e(key.slice(6))}" `);
  return entry;
}
function openBigCoverSectionSort(sections){
  const move=(from,to)=>{
    const ids=sections.map(s=>s.id);
    if(from<0||to<0||from>=ids.length||to>=ids.length)return;
    const [item]=ids.splice(from,1);
    ids.splice(to,0,item);
    prefs.bigCoverSectionOrder=ids;
    savePrefs();
    const reordered=ids.map(id=>sections.find(s=>s.id===id)).filter(Boolean);
    closeOverlay();
    openBigCoverSectionSort(reordered);
    render();
  };
  const rows=sections.map((sec,i)=>`<div class="list-row sort-row"><span class="sort-index">${i+1}</span><span class="list-label"><strong>${e(sec.title)}</strong><small>${sec.list.length} 个歌单</small></span><span class="sort-moves">`+
    (i>0?button(icon('up'),()=>move(i,i-1),'sort-move','上移'):`<span class="sort-move is-off">${icon('up')}</span>`)+
    (i<sections.length-1?button(icon('down'),()=>move(i,i+1),'sort-move','下移'):`<span class="sort-move is-off">${icon('down')}</span>`)+
    `</span></div>`).join('');
  showOverlay('playlist-sort',`<div class="group">${rows}</div>`+
    `<div class="group-note">按平台调整大图主页歌单分类的上下顺序（含本地聚合），仅影响本机展示。</div>`+
    `<div class="group"><div class="list-row">${button('恢复默认顺序',()=>{prefs.bigCoverSectionOrder=[];savePrefs();closeOverlay();render();},'plain accent','reset')}</div></div>`,
    {title:'歌单排序'});
}
let bigHomePrevMosaic=[];
function bigHomeMosaicTileHTML(url,idx){
  const prev=bigHomePrevMosaic[idx]||'';
  if(prev&&prev!==url){
    return `<span class="big-home-mosaic-slot"><img class="big-home-mosaic-prev" src="${e(prev)}" alt=""><img class="big-home-mosaic-cur" src="${e(url)}" alt="" loading="eager" onload="this.classList.add('is-ready')"></span>`;
  }
  return `<span class="big-home-mosaic-slot"><img class="big-home-mosaic-cur is-ready" src="${e(url)}" alt="" loading="eager"></span>`;
}
function renderBigCoverLibrary({html,profile,quickItems,likedInfo,createdEntries,collectedEntries,onCreate,isGuest}){
  const showCreated=prefs.libCreatedLists!==false;
  const showCollected=prefs.libCollectedLists!==false&&!isGuest;
  const activeName=isGuest?'本地聚合':platformFullName(activePlatform());
  const recentRaw=read(scopedRecentsKey(),[]).map(x=>track(x)).filter(x=>x&&x.id);
  const quickCount=quickItems.length;
  const quickHTML=quickCount?`<div class="big-home-quick${quickCount===1?' is-single':''}" data-count="${Math.min(quickCount,7)}" style="--quick-count:${quickCount}">${quickItems.map(item=>
    button(`<span class="big-home-quick-ic${item.heart?' heart':''}">${icon(item.icon)}</span>`,item.open,'big-home-quick-btn',item.label)
  ).join('')}</div>`:'';
  const profileInner=profile.replace(/^<div class="group">/,'').replace(/<\/div>$/,'');
  const headerCard=`<div class="group big-home-header-card">${profileInner}${quickHTML}</div>`;
  const playBadge=`<span class="big-home-play">${icon('play')}</span>`;
  const renderShelf=list=>`<div class="big-home-pl-shelf">${list.map(entry=>{
    const sub=`${entry.trackCount} 首`;
    const isPinkHeart=entry.key==='local:all-platform-liked'&&!entry.cover;
    const art=entry.cover?cover(entry.cover,'big-home-card-img'):(isPinkHeart?`<div class="big-home-liked-art">${icon('heartFill')}</div>`:`<div class="big-home-card-ph">${icon('music')}</div>`);
    let btn=button(`<div class="big-home-card-art">${art}${playBadge}</div><strong class="big-home-card-title">${e(entry.name)}</strong><small class="big-home-card-sub">${e(sub)}</small>`,entry.open,'big-home-pl-card',entry.name);
    if(entry.key.startsWith('local:'))btn=btn.replace('<button ',`<button data-local-id="${e(entry.key.slice(6))}" `);
    return btn;
  }).join('')}</div>`;
  const sections=[];
  if(showCreated){
    const order=[],groups={};
    for(const entry of createdEntries){
      const pName=entry.key.startsWith('self:')?activeName:(entry.key.startsWith('local:')?'本地聚合':(entry.kind||activeName));
      if(!groups[pName]){order.push(pName);groups[pName]=[];}
      groups[pName].push(entry);
    }
    if(!order.length){
      sections.push({id:`created:${activeName}`,title:`自建歌单 · ${activeName}`,list:[]});
    }else{
      for(const pName of order){
        sections.push({id:`created:${pName}`,title:`自建歌单 · ${pName}`,list:groups[pName]});
      }
    }
  }
  if(showCollected&&collectedEntries.length){
    sections.push({id:`collected:${activeName}`,title:`收藏歌单 · ${activeName}`,list:collectedEntries});
  }
  const savedOrder=Array.isArray(prefs.bigCoverSectionOrder)?prefs.bigCoverSectionOrder:[];
  if(savedOrder.length){
    const rank=id=>{const i=savedOrder.indexOf(id);return i<0?savedOrder.length+1:i;};
    sections.sort((a,b)=>rank(a.id)-rank(b.id));
  }
  const showsRecents=prefs.libRecents!==false&&(!isGuest||recentRaw.length>0);
  let recentsHTML='';
  if(showsRecents){
    const mosaicCovers=[];
    for(const x of recentRaw){
      if(x.cover&&!mosaicCovers.includes(x.cover)){mosaicCovers.push(x.cover);if(mosaicCovers.length===4)break;}
    }
    const mosaicBody=mosaicCovers.length>=4
      ?`<div class="big-home-mosaic">${mosaicCovers.map((u,i)=>bigHomeMosaicTileHTML(u,i)).join('')}</div>`
      :(mosaicCovers[0]?bigHomeMosaicTileHTML(mosaicCovers[0],0):`<div class="big-home-card-ph">${icon('clockFill')}</div>`);
    bigHomePrevMosaic=mosaicCovers.slice();
    const playedCard=button(`<div class="big-home-card-art">${mosaicBody}${playBadge}</div><strong class="big-home-card-title">已播歌曲</strong><small class="big-home-card-sub">${recentRaw.length} 首</small>`,()=>navigate({kind:'recents'}),'big-home-recent-card','已播歌曲');
    const seen=new Set(),recentPlaylists=[];
    const addRecentPl=item=>{if(!item||seen.has(item.key))return;seen.add(item.key);recentPlaylists.push(item);};
    if(likedInfo)addRecentPl(likedInfo);
    for(const sec of sections){
      for(const entry of sec.list){
        addRecentPl({key:entry.key,name:entry.name,trackCount:entry.trackCount,cover:entry.cover,open:entry.open,pink:entry.key==='local:all-platform-liked'});
        if(recentPlaylists.length>=12)break;
      }
      if(recentPlaylists.length>=12)break;
    }
    const playlistCards=recentPlaylists.map(pl=>{
      const art=pl.cover?cover(pl.cover,'big-home-card-img'):(pl.pink?`<div class="big-home-liked-art">${icon('heartFill')}</div>`:`<div class="big-home-card-ph">${icon('music')}</div>`);
      const sub=pl.trackCount>0?`${pl.trackCount} 首`:'本地聚合';
      return button(`<div class="big-home-card-art">${art}${playBadge}</div><strong class="big-home-card-title">${e(pl.name)}</strong><small class="big-home-card-sub">${e(sub)}</small>`,pl.open,'big-home-recent-card',pl.name);
    }).join('');
    recentsHTML=`<section class="big-home-section"><div class="big-home-head">${button(`<h2>最近播放</h2>${icon('chevron','chevron')}`,()=>navigate({kind:'recents'}),'big-home-head-btn','最近播放')}</div><div class="big-home-shelf">${playedCard}${playlistCards}</div></section>`;
  }
  const playlistsHTML=sections.map((sec,idx)=>{
    const actionsBar=idx===0?`<div class="big-home-actions">${button(icon('reorder'),()=>openBigCoverSectionSort(sections),'big-home-act-btn','歌单排序')}${onCreate?button(icon('plus'),onCreate,'big-home-act-btn','新建歌单'):''}</div>`:'';
    const body=sec.list.length?renderShelf(sec.list):`<p class="big-home-empty">暂无自建歌单</p>`;
    return `<section class="big-home-section"><div class="big-home-head"><h2 class="big-home-sec-title">${e(sec.title)} <span>${sec.list.length}</span></h2>${actionsBar}</div>${body}</section>`;
  }).join('');
  return html+`<div class="big-home">${headerCard}${recentsHTML}${playlistsHTML}</div>`;
}
function otherAccountPlaylistEntry(x){
  const platform=x.platform, pic=x.coverUrl||'';
  // QQ 的其他账号走只读详情，不回落到当前激活会话。
  return libraryPlaylistEntry(`${platform}:${x.playlistId}`,x,pic,()=>navigate({kind:'playlist',id:x.playlistId,platform,name:x.name,coverUrl:pic,createdPlaylist:true,accountUin:platform==='qq'?(x.accountId||''):''}),platformFullName(platform));
}
async function libraryPage(){
  const otherGate=prefs.libraryShowsOtherAccountsPlaylists===true&&(loggedIn||qqAccount.loggedIn||extraAccount.loggedIn);
  let otherList=[];
  if(otherGate){
    const cachedOther=readCachedOtherAccountPlaylists();
    if(cachedOther){
      otherList=cachedOther;
      if(navigator.onLine!==false&&(!otherAccountPlaylistsCache||Date.now()-otherAccountPlaylistsCache.at>60000)){
        const session=sessionGeneration;
        void loadOtherAccountPlaylists().then(fresh=>{
          if(session===sessionGeneration&&route.kind==='library'&&JSON.stringify(fresh)!==JSON.stringify(cachedOther)){
            markTabViewStale('library');
            void render();
          }
        }).catch(()=>{});
      }
    }else if(navigator.onLine!==false){
      const session=sessionGeneration;
      void loadOtherAccountPlaylists().then(fresh=>{
        if(session===sessionGeneration&&route.kind==='library'&&fresh.length){
          markTabViewStale('library');
          void render();
        }
      }).catch(()=>{});
    }
  }
  const otherEntries=otherList.map(otherAccountPlaylistEntry).concat(localCreatedEntries());
  if(loggedIn&&!account)await loadAccount();
  if(!loggedIn&&qqAccount.loggedIn&&!qqLibrary){
    const cachedLib=readCachedQQLibrary();
    if(cachedLib){
      qqLibrary=cachedLib;
      const session=sessionGeneration;
      void loadQQLibrary().then(fresh=>{
        if(fresh&&session===sessionGeneration&&route.kind==='library')render();
      });
    }else{
      await loadQQLibrary();
    }
  }
  const searchButton=prefs.showQuickSearch===false?'':round('search',openSearchFromLibrary,'搜索音乐');
  // 顶栏按钮顺序：快速切换账号 · 私信（仅网易云） · 搜索 · 设置
  const switchAccountButton=prefs.showQuickAccount===false?'':round('switchAccount',openQuickAccountSwitcher,'快速切换账号');
  const messageButton=prefs.showQuickMessages===false||isQQMode()||isExtraMode()?'':round('chat',()=>navigate({kind:'messages'}),hasUnreadMessages?'私信，有未读消息':'私信',`message-entry${hasUnreadMessages?' has-unread':''}`);
  let html=header('我的',switchAccountButton+messageButton+searchButton+round('gear',()=>openSettings(),'设置'));
  if(isExtraMode()){
    if(!extraLibrary){
      const cachedExtra=readCachedExtraLibrary();
      if(cachedExtra){
        extraLibrary=cachedExtra;
        if(Array.isArray(cachedExtra.likedIds))liked=new Set(cachedExtra.likedIds);
        const session=sessionGeneration;
        void loadExtraLibrary().then(fresh=>{
          if(fresh&&session===sessionGeneration&&route.kind==='library')render();
        });
      }else{
        await loadExtraLibrary();
      }
    }
    const label=platformFullName(extraAccount.platform);
    const subText=customProfileBio(extraAccount.id)||extraAccount.signature||extraAccount.vipBadge||'会员状态未知';
    // 头像兜底：extraAccount 可能还没经过一次 profile 刷新（或旧的签名 URL 已过期），
    // 这时用账号槽里同一账号的头像，避免主页显示成灰块。
    const slotAvatar=(accountSlots.find(s=>s.active&&s.platform===extraAccount.platform)||{}).avatarUrl||'';
    // 头像三级兜底：本次拿到的 → 账号槽里的 → 上次成功加载过的（prefs.avatarCache）。
    // 签名 URL 过期或刷新还没回来时，也不会退回灰色占位；拿到新头像后静默替换并写回缓存。
    const cachedAvatar=(prefs.avatarCache||{})[extraAccount.platform]||'';
    const extraAvatarURL=extraAccount.avatarUrl||slotAvatar||cachedAvatar;
    // 拿到新头像就静默写回缓存（不触发重渲染），下次冷启动直接有图。
    // 账号槽里的头像同样是可用的实时地址，一并缓存。
    const liveAvatar=extraAccount.avatarUrl||slotAvatar;
    if(liveAvatar){
      prefs.avatarCache=prefs.avatarCache||{};
      if(prefs.avatarCache[extraAccount.platform]!==liveAvatar){prefs.avatarCache[extraAccount.platform]=liveAvatar;savePrefs();}
    }
    const profile=`<div class="group"><div class="list-row profile-row">${extraAvatarURL?cover(extraAvatarURL,'avatar'):`<span class="avatar">${icon('user')}</span>`}<span class="list-label"><strong>${e(extraAccount.nickname||label+'用户')}</strong><small>${e(subText)}</small></span></div></div>`;
    const likedPl=extraLibrary?.likedPlaylist||null;
    const ownCreated=extraLibrary?.created||[];
    const own=(prefs.showLikedInCreated===true&&likedPl?[likedPl]:[]).concat(ownCreated);
    const sub=extraLibrary?.collected||[];
    const localCount=localShelf().length;
    const extraMusicRows=libraryOrderedRows().map(([id,lbl,ic,,extra])=>listRow(lbl,ic,()=>{
      if(id==='liked'){if(likedPl)navigate({kind:'playlist',id:likedPl.id,platform:extraAccount.platform,name:likedPl.name,coverUrl:likedPl.coverImgUrl||likedPl.coverUrl||'',listId:likedPl.listId||'',sourceType:likedPl.sourceType||5});else toast('暂无喜欢的音乐');}
      else navigate({kind:id});
    },id==='liked'&&likedPl?`<span class="row-value">${likedPl.trackCount||0} 首</span>`:(id==='localPlaylists'&&localCount?`<span class="row-value">${localCount} 个</span>`:''),extra)).join('');
    let left=profile+(extraMusicRows?`<div class="group-label">我的音乐</div><div class="group library-music-group">${extraMusicRows}</div>`:''),right='';
    const extraOwnKind=prefs.libraryShowsOtherAccountsPlaylists===true?platformFullName(extraAccount.platform):'自建';
    const extraEntry=(x,isOwn)=>{
      const pic=x.coverImgUrl||x.coverUrl||(isOwn?extraDefaultCoverDataURL():'');
      return libraryPlaylistEntry(`self:${x.id}`,x,pic,()=>navigate({kind:'playlist',id:x.id,platform:extraAccount.platform,name:x.name,coverUrl:pic,createdPlaylist:isOwn,playCount:Number(x.playCount)||0,listId:x.listId||'',specialId:x.specialId||'',sourceType:extraAccount.platform==='qishui'?(x.sourceType??0):(x.sourceType||(isOwn?5:4))}),isOwn?extraOwnKind:'自建');
    };
    const createdEntries=own.map(x=>extraEntry(x,true)).concat(otherEntries);
    const sortedCreated=sortPlaylistEntries(createdEntries,extraAccount.platform);
    const sortEntries=()=>openPlaylistSort(extraAccount.platform,createdEntries);
    if(prefs.libraryLayoutStyle==='bigCover'){
      const likedOpen=likedPl?()=>navigate({kind:'playlist',id:likedPl.id,platform:extraAccount.platform,name:likedPl.name,coverUrl:likedPl.coverImgUrl||likedPl.coverUrl||'',listId:likedPl.listId||'',sourceType:likedPl.sourceType||5}):null;
      const likedInfo=likedPl?{key:`self:${likedPl.id}`,name:likedPl.name||'我喜欢的音乐',trackCount:likedPl.trackCount||0,cover:likedPl.coverImgUrl||likedPl.coverUrl||'',open:likedOpen,pink:true}:null;
      const quickItems=libraryOrderedRows().filter(([id])=>id!=='recents').map(([id,lbl,ic])=>({
        icon:ic,heart:id==='liked',
        label:id==='liked'&&likedPl?`喜欢 ${likedPl.trackCount||0}`:(id==='localPlaylists'&&localCount?`本地 ${localCount}`:lbl),
        open:()=>{if(id==='liked'){if(likedOpen)likedOpen();else toast('暂无喜欢的音乐');}else navigate({kind:id});}
      }));
      return renderBigCoverLibrary({html,profile,quickItems,likedInfo,createdEntries:sortedCreated,collectedEntries:sub.map(x=>extraEntry(x,false)),onCreate:newPlaylist,isGuest:false});
    }
    if(prefs.libCreatedLists!==false)right+=`<div class="group-label row spread"><span>创建的歌单</span><span class="row-actions">${button(icon('reorder'),sortEntries,'accent','歌单排序')}${button(icon('plus'),newPlaylist,'accent','新建歌单')}</span></div>`+((sortedCreated.length)?`<div class="group">${sortedCreated.map(x=>x.html).join('')}</div>`:
      ['bodian','qishui'].includes(extraAccount.platform)&&extraLibrary?.createdLoaded?`<div class="group"><div class="list-row"><span class="list-label">暂无自建歌单</span></div></div>`:
      `<div class="group">${listRow(['bodian','qishui'].includes(extraAccount.platform)?'歌单加载失败，点此重试':'刷新歌单','music',async()=>{if(extraAccount.platform!=='bodian')extraLibrary=null;await loadExtraLibrary();render();})}</div>`);
    if(prefs.libCollectedLists!==false&&sub.length)right+=`<div class="group-label">收藏的歌单</div><div class="group">${sub.map(x=>extraEntry(x,false).html).join('')}</div>`;
    return html+`<div class="library-cols"><div class="library-col">${left}</div><div class="library-col">${right}</div></div>`;
  }
  if(!loggedIn&&qqAccount.loggedIn){
    const subText=customProfileBio(qqBioOwner())||qqAccount.vipBadge||'普通会员';
    const profile=`<div class="group"><div class="list-row profile-row">${qqAccount.avatarUrl?cover(qqAccount.avatarUrl,'avatar'):`<span class="avatar">${icon('user')}</span>`}<span class="list-label"><strong>${e(qqAccount.nickname||'QQ音乐用户')}</strong><small>${e(subText)}</small></span></div></div>`;
    const likedPl=qqLibrary?.likedPlaylist||null;
    const ownCreated=qqLibrary?.createdPlaylists||[];
    const own=(prefs.showLikedInCreated===true&&likedPl?[likedPl]:[]).concat(ownCreated);
    const sub=qqLibrary?.collectedPlaylists||[];
    const localCount=localShelf().length;
    const qqMusicRows=libraryOrderedRows().map(([id,label,ic,,extra])=>listRow(label,ic,()=>{
      if(id==='liked'){if(likedPl)navigate({kind:'playlist',id:likedPl.id,platform:'qq'});else toast('暂无喜欢的音乐');}
      else navigate({kind:id});
    },id==='liked'&&likedPl?`<span class="row-value">${likedPl.trackCount||0} 首</span>`:(id==='localPlaylists'&&localCount?`<span class="row-value">${localCount} 个</span>`:''),extra)).join('');
    let left=profile+(qqMusicRows?`<div class="group-label">我的音乐</div><div class="group library-music-group qq-music-group">${qqMusicRows}</div>`:''),right='';
    const qqOwnKind=prefs.libraryShowsOtherAccountsPlaylists===true?platformFullName('qq'):'自建';
    const qqEntry=(x,createdPlaylist=false)=>{
      const isLiked=likedPl&&String(x.id)===String(likedPl.id);
      const pic=x.coverImgUrl||x.coverUrl||(isLiked?qqLikedDefaultCoverDataURL():'');
      return libraryPlaylistEntry(`self:${x.id}`,x,pic,()=>navigate({kind:'playlist',id:x.id,platform:'qq',createdPlaylist}),createdPlaylist?qqOwnKind:'自建');
    };
    const createdEntries=own.map(x=>qqEntry(x,true)).concat(otherEntries);
    const qqCreated=sortPlaylistEntries(createdEntries,'qq');
    if(prefs.libraryLayoutStyle==='bigCover'){
      const likedOpen=likedPl?()=>navigate({kind:'playlist',id:likedPl.id,platform:'qq'}):null;
      const likedInfo=likedPl?{key:`self:${likedPl.id}`,name:likedPl.name||'我喜欢的音乐',trackCount:likedPl.trackCount||0,cover:likedPl.coverImgUrl||likedPl.coverUrl||'',open:likedOpen,pink:true}:null;
      const quickItems=libraryOrderedRows().filter(([id])=>id!=='recents').map(([id,label,ic])=>({
        icon:ic,heart:id==='liked',
        label:id==='liked'&&likedPl?`喜欢 ${likedPl.trackCount||0}`:(id==='localPlaylists'&&localCount?`本地 ${localCount}`:label),
        open:()=>{if(id==='liked'){if(likedOpen)likedOpen();else toast('暂无喜欢的音乐');}else navigate({kind:id});}
      }));
      return renderBigCoverLibrary({html,profile,quickItems,likedInfo,createdEntries:qqCreated,collectedEntries:sub.map(x=>qqEntry(x)),onCreate:null,isGuest:false});
    }
    if(prefs.libCreatedLists!==false&&qqCreated.length)right+=`<div class="group-label row spread"><span>创建的歌单</span>${button(icon('reorder'),()=>openPlaylistSort('qq',createdEntries),'accent','歌单排序')}</div><div class="group">${qqCreated.map(x=>x.html).join('')}</div>`;
    if(prefs.libCollectedLists!==false&&sub.length)right+=`<div class="group-label">收藏的歌单</div><div class="group">${sub.map(x=>qqEntry(x).html).join('')}</div>`;
    if(!own.length&&!sub.length)right+=`<div class="group-label">QQ 音乐歌单</div><div class="group">${listRow('刷新 QQ 音乐歌单','music',async()=>{qqLibrary=null;await loadQQLibrary();render();})}</div>`;
    return html+`<div class="library-cols"><div class="library-col">${left}</div><div class="library-col">${right}</div></div>`;
  }
  const profile=`<div class="group">${loggedIn&&account?`<div class="list-row profile-row">${account.avatarUrl?cover(account.avatarUrl,'avatar'):`<span class="avatar">${icon('user')}</span>`}<span class="list-label"><strong>${e(account.nickname)}</strong><small>${e(customProfileBio(accountOwner())||account.signature||'Antunes，随心而听')}</small></span></div>`:button(`<span class="avatar">${icon('user')}</span><span><strong>登录</strong><small>同步我喜欢的音乐、歌单与每日推荐</small></span>${icon('chevron','chevron')}`,()=>openLogin(),'list-row profile-row')}</div>`;
  const localCount=localShelf().length;
  if(!loggedIn){
    const local=localCreatedEntries();
    if(prefs.libraryLayoutStyle==='bigCover'){
      const quickItems=libraryOrderedRows().filter(([id])=>['localPlaylists','downloads'].includes(id)).map(([id,label,ic])=>({
        icon:ic,heart:false,
        label:id==='localPlaylists'&&localCount?`本地 ${localCount}`:label,
        open:()=>navigate({kind:id})
      }));
      return renderBigCoverLibrary({html,profile,quickItems,likedInfo:null,createdEntries:sortPlaylistEntries(local,'guest'),collectedEntries:[],onCreate:null,isGuest:true});
    }
    const guestRows=libraryOrderedRows().filter(([id])=>['localPlaylists','recents','downloads'].includes(id)).map(([id,label,ic,,extra])=>listRow(label,ic,()=>navigate({kind:id}),id==='localPlaylists'&&localCount?`<span class="row-value">${localCount} 个</span>`:'',extra)).join('');
    const guestCreated=prefs.libCreatedLists!==false&&local.length?`<div class="group-label row spread"><span>创建的歌单</span>${button(icon('reorder'),()=>openPlaylistSort('guest',local),'accent','歌单排序')}</div><div class="group">${sortPlaylistEntries(local,'guest').map(x=>x.html).join('')}</div>`:'';
    return html+profile+(guestRows?`<div class="group-label">我的音乐</div><div class="group library-music-group">${guestRows}</div>`:'')+guestCreated;
  }
  const likedPlaylist=playlists.find(x=>x.specialType===5)||playlists.find(x=>x.creator?.userId===account?.userId);
  const ownRaw=playlists.filter(x=>x.creator?.userId===account?.userId&&x.specialType!==5);
  const ownLiked=playlists.filter(x=>x.creator?.userId===account?.userId&&x.specialType===5);
  const own=(prefs.showLikedInCreated===true?ownLiked:[]).concat(ownRaw),sub=playlists.filter(x=>x.creator?.userId!==account?.userId);
  setTimeout(()=>preloadCovers(own.concat(sub),12),0);
  const musicRows=libraryOrderedRows().map(([id,label,ic,,extra])=>listRow(label,ic,()=>{if(id==='liked'){if(likedPlaylist)navigate({kind:'playlist',id:likedPlaylist.id});else toast('暂无喜欢的音乐');}else navigate({kind:id});},id==='liked'&&likedPlaylist?`<span class="row-value">${likedPlaylist.trackCount??liked.size} 首</span>`:(id==='localPlaylists'&&localCount?`<span class="row-value">${localCount} 个</span>`:''),extra)).join('');
  let left=profile,right='';
  if(musicRows)left+=`<div class="group-label">我的音乐</div><div class="group library-music-group">${musicRows}</div>`;
  const neOwnKind=prefs.libraryShowsOtherAccountsPlaylists===true?platformFullName('netease'):'自建';
  const neEntry=(x,createdPlaylist=false)=>libraryPlaylistEntry(`self:${x.id}`,x,x.coverImgUrl||x.coverUrl||'',()=>navigate({kind:'playlist',id:x.id,createdPlaylist}),createdPlaylist?neOwnKind:'自建');
  const createdEntries=own.map(x=>neEntry(x,true)).concat(otherEntries);
  const neCreated=sortPlaylistEntries(createdEntries,'netease');
  if(prefs.libraryLayoutStyle==='bigCover'){
    const likedOpen=likedPlaylist?()=>navigate({kind:'playlist',id:likedPlaylist.id}):null;
    const likedInfo=likedPlaylist?{key:`self:${likedPlaylist.id}`,name:likedPlaylist.name||'我喜欢的音乐',trackCount:likedPlaylist.trackCount??liked.size,cover:likedPlaylist.coverImgUrl||likedPlaylist.coverUrl||'',open:likedOpen,pink:true}:null;
    const quickItems=libraryOrderedRows().filter(([id])=>id!=='recents').map(([id,label,ic])=>({
      icon:ic,heart:id==='liked',
      label:id==='liked'&&likedPlaylist?`喜欢 ${likedPlaylist.trackCount??liked.size}`:(id==='localPlaylists'&&localCount?`本地 ${localCount}`:label),
      open:()=>{if(id==='liked'){if(likedOpen)likedOpen();else toast('暂无喜欢的音乐');}else navigate({kind:id});}
    }));
    return renderBigCoverLibrary({html,profile,quickItems,likedInfo,createdEntries:neCreated,collectedEntries:sub.map(x=>neEntry(x)),onCreate:newPlaylist,isGuest:false});
  }
  if(prefs.libCreatedLists!==false)right+=`<div class="group-label row spread"><span>创建的歌单</span><span class="row-actions">${button(icon('reorder'),()=>openPlaylistSort('netease',createdEntries),'accent','歌单排序')}${button(icon('plus'),newPlaylist,'accent','新建歌单')}</span></div><div class="group">${neCreated.map(x=>x.html).join('')}</div>`;
  if(sub.length&&prefs.libCollectedLists!==false)right+=`<div class="group-label">收藏的歌单</div><div class="group">${sub.map(x=>neEntry(x).html).join('')}</div>`;
  // 横屏时这两栏各占一边并各自滚动；竖屏靠 CSS 的 display:contents 还原成一列。
  return html+`<div class="library-cols"><div class="library-col">${left}</div><div class="library-col">${right}</div></div>`;
}

function accountStatsScope(){
  if(isExtraMode()&&extraAccount.id)return 'extra:'+extraAccount.id;
  if(isQQMode()&&qqAccount.uin)return 'qq:'+qqAccount.uin;
  if(loggedIn&&accountOwner())return 'ne:'+accountOwner();
  return 'guest';
}
function scopedRecentsKey(){
  if(isExtraMode()&&extraAccount.id)return 'recents.'+extraAccount.id;
  if(isQQMode()&&qqAccount.uin)return 'recents.qq:'+qqAccount.uin;
  if(loggedIn&&accountOwner())return 'recents.ne:'+accountOwner();
  return 'recents';
}
function scopedPlayCountsKey(){
  if(isQQMode()&&qqAccount.uin)return 'playCounts.qq:'+qqAccount.uin;
  return 'playCounts.'+accountStatsScope();
}
function mergeLocalPlayCounts(merged,pk,week){
  const counts=read(pk,{});
  const weekCutoff=Date.now()-7*24*60*60*1000;
  for(const x of Object.values(counts)){
    if(!x||!x.track)continue;
    const deduped=[];
    for(const stamp of (Array.isArray(x.ts)?x.ts:[]).slice().sort((a,b)=>a-b)){
      if(!deduped.length||stamp-deduped[deduped.length-1]>=15000)deduped.push(stamp);
    }
    const c=week
      ?(deduped.length?deduped.filter(t=>t>=weekCutoff).length:(x.lastAt>=weekCutoff?1:0))
      :(deduped.length||1);
    if(c<=0)continue;
    const last=deduped.length?deduped[deduped.length-1]:(x.lastAt||0);
    const prev=merged.get(x.track.id);
    if(prev)merged.set(x.track.id,{track:prev.track,count:Math.max(prev.count,c),lastAt:Math.max(prev.lastAt,last)});
    else merged.set(x.track.id,{track:x.track,count:c,lastAt:last});
  }
}
async function recentsPage(title){
  const rk=scopedRecentsKey();
  const local=read(rk,[]).map(x=>({song:track(x),playedAt:0}));
  let remote=[];
  try{
    if(isExtraMode()){
      const r=await native('extraRecents');
      remote=(r?.data||[]).filter(x=>x?.song).map(x=>({song:track(x.song),playedAt:Number(x.playedAt)||0}));
    }else if(isQQMode()){
      const r=await native('qqRecents');
      remote=(r?.data||[]).filter(x=>x?.song).map(x=>({song:track({...x.song,platform:'qq'}),playedAt:Number(x.lastTime)||0}));
    }else if(loggedIn){
      const r=await api('/play-record/song/list',{limit:200});
      remote=(r?.data?.list||[]).filter(x=>x?.data).map(x=>({song:track(x.data),playedAt:Number(x.playTime)||0}));
    }
  }catch{}
  const merged=[];const seen=new Set();
  for(const item of [...remote,...local]){
    if(!item?.song?.id||seen.has(item.song.id))continue;
    seen.add(item.song.id);
    merged.push(item.song);
  }
  listTracks=merged.slice(0,200);
  return header(title)+(listTracks.length?songPageTools()+tracksHTML(listTracks):empty('还没有播放记录'));
}
// 听歌排行：官方接口优先，缺失或为空时退回按账号隔离的本地统计。
async function rankPage(){
  if(isExtraMode()){
    const week=route.period!=='all';
    const chips=`<div class="chips">${button('最近一周',()=>{route.period='week';render();},`chip ${week?'active':''}`)}${button('所有时间',()=>{route.period='all';render();},`chip ${!week?'active':''}`)}</div>`;
    const merged=new Map();
    if(extraAccount.platform==='kugou'){
      try{
        const srv=await native('extraRank',{week});
        for(const x of (Array.isArray(srv)?srv:[])){
          if(!x?.song)continue;
          const t=track(x.song),cnt=Math.max(1,Number(x.playCount)||1);
          const prev=merged.get(t.id);
          if(!prev||cnt>prev.count)merged.set(t.id,{track:t,count:cnt,lastAt:prev?.lastAt||0});
        }
      }catch{}
    }
    mergeLocalPlayCounts(merged,scopedPlayCountsKey(),week);
    const rows=[...merged.values()].sort((a,b)=>(b.count-a.count)||(b.lastAt-a.lastAt)).slice(0,100);
    if(!rows.length)return header('听歌排行')+chips+empty('还没有听歌记录',`在${platformFullName(extraAccount.platform)}听过的歌会按播放次数排在这里。`,'eq');
    listTracks=uniqueTracks(rows.map(x=>x.track));
    return header('听歌排行')+chips+`<div class="track-list">${rows.map((x,i)=>{
      const t=x.track,current=t.id===player.queue[player.index]?.id;
      return `<div class="track-row ${current?'current':''}" data-track-id="${t.id}">${button(`<span class="track-number">${i+1}</span><span class="track-info"><strong>${e(t.name)}</strong><small>${e(t.artist)} · 播放 ${x.count} 次</small></span>`,()=>play(listTracks,i),'track-main',`播放 ${t.name}`)}</div>`;
    }).join('')}</div>`;
  }
  if(isQQMode()){
    const week=route.period!=='all';
    const chips=`<div class="chips">${button('最近一周',()=>{route.period='week';render();},`chip ${week?'active':''}`)}${button('所有时间',()=>{route.period='all';render();},`chip ${!week?'active':''}`)}</div>`;
    const merged=new Map();
    try{
      const srv=await native('qqListenRank',{week});
      for(const item of (srv?.data||[])){
        if(!item?.song?.id)continue;
        const t=item.song,cnt=Math.max(1,Number(item.playCount)||1),last=Number(item.lastTime)||0;
        const prev=merged.get(t.id);
        if(!prev||cnt>prev.count)merged.set(t.id,{track:t,count:cnt,lastAt:Math.max(prev?.lastAt||0,last)});
      }
    }catch{}
    mergeLocalPlayCounts(merged,scopedPlayCountsKey(),week);
    const rows=[...merged.values()].sort((a,b)=>(b.count-a.count)||(b.lastAt-a.lastAt)).slice(0,100);
    if(!rows.length)return header('听歌排行')+chips+empty('还没有听歌记录','在 QQ 音乐听过的歌会按播放次数排在这里。','eq');
    listTracks=uniqueTracks(rows.map(x=>x.track));
    return header('听歌排行')+chips+`<div class="track-list">${rows.map((x,i)=>{
      const t=x.track,current=t.id===player.queue[player.index]?.id;
      return `<div class="track-row ${current?'current':''}" data-track-id="${t.id}">${button(`<span class="track-number">${i+1}</span><span class="track-info"><strong>${e(t.name)}</strong><small>${e(t.artist)} · 播放 ${x.count} 次</small></span>`,()=>play(listTracks,i),'track-main',`播放 ${t.name}`)}</div>`;
    }).join('')}</div>`;
  }
  if(!loggedIn)return header('听歌排行')+loginPrompt();
  const uid=accountOwner();
  if(!uid)return header('听歌排行')+empty('账号资料尚未就绪','请稍后重试','eq',button('重试',render,'pill'));
  const week=route.period!=='all';
  const landscape=window.matchMedia('(min-aspect-ratio: 1/1)').matches&&innerWidth>=540;
  const fallbackLocalRows=w=>{
    const m=new Map();mergeLocalPlayCounts(m,scopedPlayCountsKey(),w);
    return [...m.values()].sort((a,b)=>(b.count-a.count)||(b.lastAt-a.lastAt)).slice(0,100).map(x=>({song:x.track,playCount:x.count}));
  };
  const recordsFor=(rows0)=>{
    const rows=(rows0||[]).filter(x=>x&&x.song);
    if(!rows.length)return empty('还没有听歌记录','听过的歌会按播放次数排在这里。','eq');
    const items=uniqueTracks(rows.map(x=>x.song));
    return `<div class="track-list">${rows.map((x,i)=>{
      const t=track(x.song),current=t.id===player.queue[player.index]?.id;
      const times=x.playCount||0;
      return `<div class="track-row ${current?'current':''}" data-track-id="${t.id}">${button(`<span class="track-number">${i+1}</span><span class="track-info"><strong>${e(t.name)}</strong><small>${e(t.artist)} · 播放 ${times} 次</small></span>`,()=>play(items,i),'track-main',`播放 ${t.name}`)}</div>`;
    }).join('')}</div>`;
  };
  if(landscape){
    // 横屏：两档并排，两个按钮各占一列宽度，列的边界就是按钮的中缝。
    const [w,a]=await Promise.all([
      api('/v1/play/record',{uid,type:1}).catch(()=>null),
      api('/v1/play/record',{uid,type:0}).catch(()=>null)
    ]);
    const wRows=(w?.weekData||[]).length?w.weekData:fallbackLocalRows(true);
    const aRows=(a?.allData||[]).length?a.allData:fallbackLocalRows(false);
    const col=(title,result,rows0,active)=>`<div class="rank-col">${button(title,()=>{route.period=active?'week':'all';render();},`chip rank-head ${active?'active':''}`)}${(result||rows0.length)?recordsFor(rows0):empty('排行加载失败','请稍后重试','eq')}</div>`;
    return header('听歌排行')+`<div class="rank-cols">${col('最近一周',w,wRows,true)}${col('所有时间',a,aRows,false)}</div>`;
  }
  let rows=[];
  try{
    const r=await api('/v1/play/record',{uid,type:week?1:0});
    rows=((week?r.weekData:r.allData)||[]).filter(x=>x&&x.song);
  }catch{}
  if(!rows.length)rows=fallbackLocalRows(week);
  const chips=`<div class="chips">${button('最近一周',()=>{route.period='week';render();},`chip ${week?'active':''}`)}${button('所有时间',()=>{route.period='all';render();},`chip ${!week?'active':''}`)}</div>`;
  if(!rows.length)return header('听歌排行')+chips+empty('还没有听歌记录','听过的歌会按播放次数排在这里。','eq');
  const items=uniqueTracks(rows.map(x=>x.song));
  const list=rows.map((x,i)=>{
    const t=track(x.song),current=t.id===player.queue[player.index]?.id;
    const times=x.playCount||0;
    return `<div class="track-row ${current?'current':''}" data-track-id="${t.id}">${button(`<span class="track-number">${i+1}</span><span class="track-info"><strong>${e(t.name)}</strong><small>${e(t.artist)} · 播放 ${times} 次</small></span>`,()=>play(items,i),'track-main',`播放 ${t.name}`)}</div>`;
  }).join('');
  return header('听歌排行')+chips+`<div class="track-list">${list}</div>`;
}

// 私信内容：服务端把消息体存成 JSON 字符串（{msg,song,playlist,album}），
// 解析失败时按纯文本处理。
function decodeMsg(raw){
  if(!raw)return '';
  try{
    const wire=JSON.parse(raw);
    const text=(wire.msg||'').trim();
    if(text)return text;
    if(wire.song)return '[歌曲] '+wire.song.name;
    if(wire.playlist)return '[歌单] '+wire.playlist.name;
    if(wire.album)return '[专辑] '+wire.album.name;
    return '[消息]';
  }catch(err){return String(raw);}
}
function msgTime(ms){
  const d=new Date(Number(ms)||0),now=new Date();
  const sameDay=d.toDateString()===now.toDateString();
  const pad=n=>String(n).padStart(2,'0');
  return sameDay?`${pad(d.getHours())}:${pad(d.getMinutes())}`:`${d.getMonth()+1}/${d.getDate()}`;
}
function contactOf(c,me){
  const from=c.fromUser||{},to=c.toUser||{},mine=x=>Number(x.userId||x.id||0)===Number(me);
  if(from.userId||from.id)return mine(from)?(to.userId||to.id?to:from):from;
  return to;
}
async function messagesPage(){
  if(!loggedIn)return header('私信')+loginPrompt();
  const me=accountOwner(),session=sessionGeneration;
  if(!me)return header('私信')+empty('账号资料尚未就绪','请稍后重试','chat',button('重试',render,'pill'));
  const r=await api('/msg/private/users',{offset:0,limit:50,total:true});
  if(me!==accountOwner()||session!==sessionGeneration)return '';
  const list=(r.msgs||[]).filter(c=>c);
  if(!list.length)return header('私信')+empty('还没有私信','和好友在网易云里聊过天后，会话会出现在这里。','chat');
  const rows=list.map(c=>{
    const other=contactOf(c,me)||{};
    const name=other.remarkName||other.nickname||'网易云用户';
    const id=Number(other.userId||other.id||0);
    const unread=Number(c.newMsgCount||0);
    const avatar=other.avatarUrl?cover(other.avatarUrl,'avatar'):`<span class="avatar">${icon('user')}</span>`;
    if(!Number.isSafeInteger(id)||id<=0)return '';
    return button(`${avatar}<span class="list-label"><strong>${e(name)}</strong><small>${e(decodeMsg(c.lastMsg))}</small></span>${unread?`<span class="badge">${unread}</span>`:icon('chevron','chevron')}`,()=>{if(me===accountOwner()&&session===sessionGeneration)navigate({kind:'chat',userId:id,name,owner:me,session});},'list-row');
  }).join('');
  return header('私信')+`<div class="group">${rows}</div>`;
}
const validChat=chat=>chat.kind==='chat'&&chat.session===sessionGeneration&&chat.owner!=null&&chat.owner===accountOwner()&&Number.isSafeInteger(chat.userId)&&chat.userId>0;
const sendingChat=new WeakSet();
async function chatHistoryHTML(chat){
  const r=await api('/msg/private/history',{userId:chat.userId,limit:100,time:-1,total:true});
  if(validChat(chat))void refreshUnreadMessages();
  const msgs=(r.msgs||[]).filter(Boolean).sort((a,b)=>Number(a.time||0)-Number(b.time||0));
  return msgs.map(m=>{
    const out=Number(m.fromUser?.userId||0)===chat.owner;
    return `<div class="bubble-row ${out?'out':'in'}"><div class="bubble">${e(decodeMsg(m.msg))}</div><span class="bubble-time">${msgTime(m.time)}</span></div>`;
  }).join('')||empty('还没有聊天记录','发第一条消息试试。','chat');
}
async function chatPage(){
  const chat=route;
  if(!validChat(chat))return header('私信')+empty('账号已变更，请返回私信列表','','chat');
  const body=await chatHistoryHTML(chat);
  if(route!==chat||!validChat(chat))return '';
  return header(chat.name||'私信')
    +`<div class="chat">${body}</div>`
    +`<form class="chat-composer" id="chat-form"><input id="chat-input" class="search-input" type="text" autocomplete="off" placeholder="发消息…" aria-label="消息内容"><button class="accent pill" type="button" ${bind(()=>sendChat(chat))}>发送</button></form>`;
}
function scrollChatToLatest(page){
  const messages=page.querySelector('.chat');
  if(messages)messages.scrollTop=messages.scrollHeight;
}
async function sendChat(chat){
  const input=$('#chat-input');
  if(!input||route!==chat||!validChat(chat)||sendingChat.has(input))return;
  const draft=input.value,text=draft.trim();
  if(!text)return;
  const visible=()=>route===chat&&validChat(chat)&&$('#chat-input')===input;
  sendingChat.add(input);
  try{
    await api('/msg/private/send',{type:'text',msg:text,userIds:`[${chat.userId}]`});
    if(!visible())return;
    if(input.value===draft)input.value='';
    try{
      const body=await chatHistoryHTML(chat);
      if(visible()){
        $('.chat').innerHTML=body;
        scrollChatToLatest($('#page'));
      }
    }catch{if(visible())toast('消息已发送，聊天记录刷新失败');}
  }catch(err){if(visible())errorToast(err);}
  finally{sendingChat.delete(input);}
}
async function startHeart(){
  if(isQQMode()){
    const intent=++playbackIntent,session=sessionGeneration;
    const current=()=>intent===playbackIntent&&session===sessionGeneration&&isQQMode();
    try{
      const r=await native('qqFm');
      if(!current())return;
      const items=uniqueTracks(r?.data||[]);
      if(!items.length){toast('暂无心动推荐歌曲');return;}
      if(await play(items,0,intent)&&current())openNowPlaying();
    }catch(err){if(current())errorToast(err);}
    return;
  }
  const uid=accountOwner();if(!uid){openLogin();return;}
  const intent=++playbackIntent,session=sessionGeneration;
  const current=()=>intent===playbackIntent&&uid===accountOwner()&&session===sessionGeneration;
  const p=playlists.find(x=>x.specialType===5)||playlists.find(x=>x.creator?.userId===uid);
  if(!p){toast('请先收藏一些音乐');return;}
  try{
    const d=await api('/v6/playlist/detail',{id:p.id,n:1,s:0});
    if(!current())return;
    const id=d.playlist.trackIds?.[0]?.id;
    if(!id){toast('请先收藏一些音乐');return;}
    const r=await api('/playmode/intelligence/list',{songId:id,playlistId:p.id,startMusicId:id,count:50,type:'fromPlayOne',modifyStamp:0});
    if(!current())return;
    if(await play((r.data||[]).map(x=>x.songInfo),0,intent)&&current())openNowPlaying();
  }catch(err){if(current())errorToast(err);}
}
async function startPlaylistHeartbeat(info,items){
  if(!items?.length){return startHeart();}
  const uid=accountOwner();if(!uid){openLogin();return;}
  const intent=++playbackIntent,session=sessionGeneration;
  const current=()=>intent===playbackIntent&&uid===accountOwner()&&session===sessionGeneration;
  const seed=items[Math.floor(Math.random()*items.length)];
  try{
    const r=await api('/playmode/intelligence/list',{songId:seed.id,playlistId:info.id,startMusicId:seed.id,count:50,type:'fromPlayOne',modifyStamp:0});
    if(!current())return;
    const list=(r.data||[]).map(x=>x.songInfo).filter(Boolean);
    if(!list.length){toast('心动模式暂时不可用');return;}
    if(await play(list,0,intent)&&current())toast('已开启心动模式');
  }catch(err){if(current())errorToast(err);}
}
async function collectionsPage(){
  if(isQQMode()){
    if(!qqLibrary)await loadQQLibrary();
    const type=route.section||'playlists';
    const col=await cached('qq-collections',()=>native('qqCollections')).catch(()=>({albums:[],artists:[]}));
    const chips=`<div class="chips">${button('歌单',()=>{route.section='playlists';render();},`chip ${type==='playlists'?'active':''}`)}${button('专辑',()=>{route.section='albums';render();},`chip ${type==='albums'?'active':''}`)}${button('歌手',()=>{route.section='artists';render();},`chip ${type==='artists'?'active':''}`)}</div>`;
    if(type==='albums'){
      const items=col?.albums||[];
      return header('我的收藏')+chips+(items.length?`<div class="grid">${items.map(x=>card({...x,platform:'qq'},'album')).join('')}</div>`:empty('还没有收藏专辑'));
    }
    if(type==='artists'){
      const items=col?.artists||[];
      return header('我的收藏')+chips+(items.length?`<div class="grid">${items.map(x=>card({...x,platform:'qq'},'artist')).join('')}</div>`:empty('还没有关注歌手'));
    }
    const sub=qqLibrary?.collectedPlaylists||[];
    return header('我的收藏')+chips+(sub.length?`<div class="grid">${sub.map(x=>card({...x,platform:'qq'},'playlist')).join('')}</div>`:empty('还没有收藏歌单'));
  }
  if(isExtraMode()&&extraAccount.platform==='kugou'){
    await loadExtraLibrary();
    const albums=extraLibrary?.albums||[];
    return header('我的收藏')+(albums.length?'<div class="grid">'+albums.map(x=>card(x,'album')).join('')+'</div>':
      empty(Array.isArray(extraLibrary?.albums)?'还没有收藏专辑':'暂时无法加载收藏专辑'));
  }
  if(isExtraMode())return header('我的收藏')+empty('当前平台暂不支持我的收藏','收藏的歌单可在“我的”页查看','star');
  if(!loggedIn)return header('我的收藏')+loginPrompt();const type=route.section||'albums';const r=await api(type==='albums'?'/album/sublist':'/artist/sublist',{limit:500,offset:0,total:true});return header('我的收藏')+`<div class="chips">${button('专辑',()=>{route.section='albums';render();},`chip ${type==='albums'?'active':''}`)}${button('歌手',()=>{route.section='artists';render();},`chip ${type==='artists'?'active':''}`)}</div>`+((r.data||[]).length?`<div class="grid">${r.data.map(x=>card(x,type==='albums'?'album':'artist')).join('')}</div>`:empty(type==='albums'?'还没有收藏专辑':'还没有关注歌手'));
}
function searchPage(){
  const q=searchQuery.trim();
  return header(q?'搜索：'+q:'搜索',round('close',closeSearch,'关闭搜索'))+
    `<div id="search-engines"></div><form class="search-wrap" id="search-form">${icon('search')}<input id="query" class="search-input" type="search" autocomplete="off" placeholder="搜索歌曲、歌手、专辑、歌单" value="${e(searchQuery)}" aria-label="搜索歌曲、歌手、专辑、歌单"><span id="search-clear" ${q?'':'hidden'}>${button(icon('close'),()=>{searchQuery='';$('#query').value='';refreshSearch();},'','清空搜索')}</span></form><div id="search-filters"></div><div id="search-results"></div>`;
}
function searchHistoryKey(){
  return isExtraMode()&&extraAccount.id?('searches.'+extraAccount.id):'searches';
}
const hotSearchCache={};
const hotMetaCache={};
const HOT_SEARCH_LIMIT=30;
const HOT_TRACE_ID_RE=/^(?:20\d{12}[0-9a-f]{6,}|[0-9a-f]{20,}|\d{12,})$/i;
let hotSearchPlatform='',hotCoverGen=0;
function currentHotSearchPlatform(){
  const platforms=enabledDiscoveryPlatforms();
  const candidate=hotSearchPlatform||(currentSearchPlatform()==='aggregate'?activePlatform():currentSearchPlatform());
  if(platforms.includes(candidate))return candidate;
  return platforms.includes(activePlatform())?activePlatform():platforms[0];
}
function isValidHotWord(w){
  const s=String(w||'').trim();
  return !!s&&s.length<=40&&!HOT_TRACE_ID_RE.test(s);
}
function songCoverURL(s){
  return String(s?.cover||s?.coverUrl||s?.picUrl||s?.album?.picUrl||s?.al?.picUrl||'').trim();
}
function hotCoverHTML(url){
  const src=url?imageURL(url,96):'';
  return src?`<img src="${e(src)}" alt="" decoding="async" referrerpolicy="no-referrer">`:icon('music');
}
function hotItemTextHTML(word,meta){
  const title=String(meta?.title||'').trim()||word;
  const artist=String(meta?.artist||'').trim();
  return `<span class="hot-word">${e(title)}</span>${artist?`<span class="hot-artist">${e(artist)}</span>`:''}`;
}
const hotMetaRequests=new Map();
async function fetchHotMeta(platform,word){
  const key=platform+':'+word;
  if(hotMetaCache[key])return hotMetaCache[key];
  const requestKey=sessionGeneration+':'+key;
  if(!hotMetaRequests.has(requestKey)){
    hotMetaRequests.set(requestKey,resolveHotMeta(platform,word,key,sessionGeneration)
      .finally(()=>hotMetaRequests.delete(requestKey)));
  }
  return hotMetaRequests.get(requestKey);
}
async function resolveHotMeta(platform,word,key,session){
  const normalize=text=>String(text||'').normalize('NFKC').trim().toLowerCase();
  for(const origin of new Set([platform,'netease','qq'])){
    let songs;
    try{songs=await searchSongsForPlatform(word,origin,3);}catch{continue;}
    if(session!==sessionGeneration)return {};
    const song=songs.find(s=>s.id&&normalize(s.name)===normalize(word));
    if(song){
      const meta={cover:songCoverURL(song),title:song.name,artist:trackArtistLabel(song),song};
      hotMetaCache[key]=meta;
      return meta;
    }
  }
  return {};
}
let hotTapGeneration=0;
async function selectHotWord(platform,word,ticket,session,button){
  const request=++hotTapGeneration, intent=playbackIntent;
  button?.setAttribute('aria-busy','true');
  try{
    const meta=await fetchHotMeta(platform,word);
    if(request!==hotTapGeneration||intent!==playbackIntent||session!==sessionGeneration||
       ticket!==renderID||route.kind!=='search'||searchQuery.trim()||currentHotSearchPlatform()!==platform)return;
    if(meta.song)return play([meta.song]);
    searchQuery=word;$('#query').value=word;refreshSearch();
  }finally{button?.removeAttribute('aria-busy');}
}
function hydrateHotMeta(platform,words,target,ticket,session){
  const gen=++hotCoverGen;
  const pending=words.filter(w=>{
    const cached=hotMetaCache[`${platform}:${w}`];
    return !cached?.song;
  });
  if(!pending.length)return;
  let idx=0;
  const worker=async()=>{
    while(idx<pending.length){
      const word=pending[idx++];
      if(gen!==hotCoverGen||ticket!==renderID||session!==sessionGeneration||route.kind!=='search'||searchQuery.trim()||$('#search-results')!==target||currentHotSearchPlatform()!==platform)return;
      const meta=await fetchHotMeta(platform,word);
      if(gen!==hotCoverGen||ticket!==renderID||session!==sessionGeneration||route.kind!=='search'||searchQuery.trim()||$('#search-results')!==target||currentHotSearchPlatform()!==platform)continue;
      const key=`${platform}:${word}`;
      for(const btn of target.querySelectorAll('.hot-item')){
        if(btn.dataset.hotKey!==key)continue;
        if(meta.cover){
          const slot=btn.querySelector('.hot-cover');
          if(slot)slot.innerHTML=hotCoverHTML(meta.cover);
        }
        const metaSlot=btn.querySelector('.hot-meta');
        if(metaSlot)metaSlot.innerHTML=hotItemTextHTML(word,meta);
        const action=btn.querySelector('.hot-action');if(action)action.innerHTML=icon(meta.song?'play':'search');
      }
    }
  };
  for(let n=0;n<Math.min(4,pending.length);n++)void worker();
}
async function platformChartTopUpSongs(platform){
  try{
    if(platform==='qq'){
      const data=await native('qqHome');
      return [...(data?.hotSongs||[]),...(data?.newSongs||[]),...(data?.songs||[]),...((data?.charts||[]).flatMap(c=>c?.songs||[]))];
    }
    if(['kugou','qishui','bodian','spotify','applemusic'].includes(platform)){
      const data=await native('extraHome',{platform});
      return [...(data?.songs||[]),...(data?.hotSongs||[]),...(data?.recommendSongs||[]),...(data?.newSongs||[]),...(data?.encounterSongs||[]),...(data?.similarSongs||[]),...((data?.charts||[]).flatMap(c=>c?.songs||[]))];
    }
    const detail=await api('/v6/playlist/detail',{id:3778678,n:45,s:0});
    return detail?.playlist?.tracks||[];
  }catch{return [];}
}
async function loadHotSearchWords(platform,force=false){
  const p=platform||'netease',session=sessionGeneration;
  const hit=hotSearchCache[p];
  if(!force&&hit&&hit.words?.length>=HOT_SEARCH_LIMIT&&Date.now()-hit.at<600000)return hit.words;
  const words=[];const seen=new Set();
  const pushWord=w=>{const s=String(w||'').trim();if(!isValidHotWord(s)||seen.has(s)||words.length>=HOT_SEARCH_LIMIT)return;seen.add(s);words.push(s);};
  let failed=false;
  try{
    const res=await native('hotSearch',{platform:p,limit:HOT_SEARCH_LIMIT});
    for(const raw of (res?.words||[]))pushWord(raw);
  }catch{failed=true;}
  const mergeTracks=(tracks,origin)=>{
    if(session!==sessionGeneration)return;
    for(const s of tracks||[]){
      if(words.length>=HOT_SEARCH_LIMIT)break;
      const name=String(s?.name||'').trim();
      if(!isValidHotWord(name)||seen.has(name))continue;
      seen.add(name);words.push(name);
      const pic=songCoverURL(s);
      const artist=trackArtistLabel(s).trim();
      const k=`${p}:${name}`;
      if(!hotMetaCache[k])hotMetaCache[k]={cover:pic,title:name,artist,song:s.id?{...track(s),...s,platform:s.platform||origin}:null};
    }
  };
  if(words.length<HOT_SEARCH_LIMIT){
    mergeTracks(await platformChartTopUpSongs(p),p);
  }
  if(words.length<HOT_SEARCH_LIMIT&&p!=='netease'){
    mergeTracks(await platformChartTopUpSongs('netease'),'netease');
  }
  if(session!==sessionGeneration)return [];
  if(words.length){
    hotSearchCache[p]={words:words.slice(0,HOT_SEARCH_LIMIT),at:Date.now(),failed:false};
    return hotSearchCache[p].words;
  }
  hotSearchCache[p]={words:hit?.words||[],at:0,failed:true};
  return hit?.words||[];
}
function renderHotSearchSection(target,ticket,session){
  const hp=currentHotSearchPlatform();
  const hit=hotSearchCache[hp];
  const words=hit?.words||[];
  const recent=read(searchHistoryKey(),[]);
  const recentHTML=recent.length?`<section class="section"><div class="section-head"><h2>最近搜索</h2>${button('清除',()=>{write(searchHistoryKey(),[]);refreshSearch();})}</div><div class="chips">${recent.map(text=>button(e(text),()=>{searchQuery=text;$('#query').value=text;refreshSearch();},'chip')).join('')}</div></section>`:'';
  const tabs=enabledDiscoveryPlatforms().map(id=>button(platformShortName(id),()=>{hotSearchPlatform=id;refreshSearch();},`chip ${hp===id?'active':''}`)).join('');
  let body='';
  if(!hit&&!words.length){
    body='<div class="page-loading" role="status" aria-label="加载热搜"><span class="spinner"></span></div>';
  }else if(!words.length){
    body=`<div class="hot-empty"><p>${hit?.failed?'热搜加载失败':'暂无该平台热搜'}</p>${button('点击重试',()=>{delete hotSearchCache[hp];refreshSearch();},'muted-button')}</div>`;
  }else{
    body=`<div class="hot-grid">${words.map((w,i)=>{const key=`${hp}:${w}`,meta=hotMetaCache[key];return button(`<span class="hot-rank ${i<3?'top':''}">${i+1}</span><span class="hot-cover">${hotCoverHTML(meta?.cover)}</span><span class="hot-meta">${hotItemTextHTML(w,meta)}</span><span class="hot-action">${icon(meta?.song?'play':'search')}</span>`,ev=>selectHotWord(hp,w,ticket,session,ev.target.closest('.hot-item')),'hot-item').replace('<button ',`<button data-hot-key="${e(key)}" `);}).join('')}</div>`;
  }
  target.innerHTML=recentHTML+`<section class="section hot-search" data-platform="${e(hp)}"><div class="section-head"><h2>热门搜索</h2>${button('刷新',()=>{delete hotSearchCache[hp];refreshSearch();})}</div><div class="chips hot-tabs" data-platform="${e(hp)}">${tabs}</div>${body}</section>`;
  if(words.length){
    hydrateHotMeta(hp,words,target,ticket,session);
  }
  if(!hit||(words.length<HOT_SEARCH_LIMIT&&!hit.failed&&Date.now()-hit.at>=600000)||(!words.length&&!hit.failed)){
    void loadHotSearchWords(hp).then(()=>{
      if(ticket===renderID&&session===sessionGeneration&&route.kind==='search'&&!searchQuery.trim()&&$('#search-results')===target&&currentHotSearchPlatform()===hp){
        renderHotSearchSection(target,ticket,session);
      }
    });
  }
}
async function fetchAggregateSearch(q,kind,limit){
  const active=activePlatform();
  const enabled=enabledDiscoveryPlatforms();
  const order=enabled.includes(active)?[active,...enabled.filter(p=>p!==active)]:enabled;
  const perLimit=Math.min(limit,kind===1?20:15);
  const timeout=new Promise(res=>setTimeout(()=>res(null),3500));
  const tasks=order.map(p=>Promise.race([(async()=>{
    const res=await cached(JSON.stringify(['agg-search',p,q,kind,perLimit]),()=>{
      if(p==='qq')return native('qqSearch',{query:q,type:kind,limit:perLimit});
      if(p==='netease')return api('/cloudsearch/pc',{s:q,type:kind,limit:perLimit,offset:0,total:true});
      return native('extraSearch',{query:q,type:kind,limit:perLimit,platform:p}).then(r=>({result:r}));
    });
    return {p,r:res?.result||{}};
  })(),timeout]).catch(()=>null));
  const settled=await Promise.allSettled(tasks);
  const hits=[];
  for(const res of settled){
    const val=res.status==='fulfilled'?res.value:null;
    if(!val)continue;
    const key=kind===1?'songs':(kind===100?'artists':(kind===10?'albums':'playlists'));
    const rawList=val.r?.[key]||[];
    const list=kind===1?uniqueTracks(rawList):rawList;
    list.forEach((item,rank)=>{
      const tagged=item?.platform?item:{...item,platform:val.p};
      hits.push({item:tagged,platform:val.p,rank});
    });
  }
  const merged=aggMergeRank(hits,kind,order);
  const key=kind===1?'songs':(kind===100?'artists':(kind===10?'albums':'playlists'));
  return {result:{[key]:merged}};
}
async function updateSearch(ticket){
  const q=searchQuery.trim(),type=searchType,sp=currentSearchPlatform(),session=sessionGeneration;
  const target=$('#search-results'),engines=$('#search-engines'),filters=$('#search-filters'),clear=$('#search-clear'),title=$('#page .header h1');
  if(!target||!filters||!clear)return;
  clear.hidden=!q;
  if(title)title.textContent=q?'搜索：'+q:'搜索';
  const enginesList=[['aggregate','聚合'],...enabledDiscoveryPlatforms().map(id=>[id,platformShortName(id)])];
  if(engines)engines.innerHTML=`<div class="chips search-engine-chips" data-platform="${e(sp)}">${enginesList
    .map(([id,label])=>button(label,()=>{searchPlatform=id;if(!q&&id!=='aggregate')hotSearchPlatform=id;refreshSearch();},`chip ${sp===id?'active':''}`)).join('')}</div>`;
  filters.innerHTML=q?`<div class="chips search-type-chips">${[[0,'综合'],[1,'单曲'],[100,'歌手'],[10,'专辑'],[1000,'歌单']]
    .map(([id,label])=>button(label,()=>{searchType=id;refreshSearch();},`chip ${type===id?'active':''}`)).join('')}</div>`:'';
  listTracks=[];
  const histKey=searchHistoryKey();
  if(!q){
    renderHotSearchSection(target,ticket,session);
    return;
  }
  target.innerHTML='<div class="page-loading" role="status" aria-label="正在搜索"><span class="spinner"></span></div>';
  write(histKey,[q,...read(histKey,[]).filter(text=>text!==q)].slice(0,12));
  const types=type===0?[1,100,10,1000]:[type],limit=type===0?10:50;
  const isAgg=sp==='aggregate',qq=sp==='qq',extra=['kugou','qishui','bodian','spotify','applemusic'].includes(sp);
  const responses=await Promise.allSettled(types.map(kind=>isAgg
    ?fetchAggregateSearch(q,kind,limit)
    :cached(
      JSON.stringify([extra?('extra-search-'+sp):(qq?'qq-search':'search'),q,kind,limit]),
      ()=>extra?native('extraSearch',{query:q,type:kind,limit,platform:sp}).then(r=>({result:r})):(qq?native('qqSearch',{query:q,type:kind,limit}):api('/cloudsearch/pc',{s:q,type:kind,limit,offset:0,total:true})))));
  if(ticket!==renderID||session!==sessionGeneration||route.kind!=='search'||$('#search-results')!==target)return;
  let html='',failed=false,failMsg='';
  for(const [i,kind] of types.entries()){
    if(responses[i].status==='rejected'){failed=true;if(!failMsg)failMsg=responses[i].reason?.message||'';continue;}
    const r=responses[i].value.result||{};
    if(kind===1){
      listTracks=uniqueTracks(r.songs||[]).map(t=>t.platform?t:{...t,platform:isAgg?'netease':sp});
      if(listTracks.length)html+=(type===0?'<div class="section-head"><h2>单曲</h2></div>':'')+tracksHTML(listTracks);
    }else{
      const [key,routeKind,label]=kind===100?['artists','artist','歌手']:kind===10?['albums','album','专辑']:['playlists','playlist','歌单'];
      const items=(r[key]||[]).map(x=>{const item=x.platform?x:{...x,platform:isAgg?'netease':sp};return kind===1000?{...item,publicRead:true}:item;});
      if(items.length)html+=type===0?shelf(label,items,routeKind):`<div class="grid">${items.map(x=>card(x,routeKind)).join('')}</div>`;
    }
  }
  target.innerHTML=html+(failed?empty('搜索结果加载失败',failMsg,'wifi',button('重试',refreshSearch,'pill')):html?'':empty('没有搜索结果'));
}
function refreshSearch(){
  clearTimeout(queryTimer);
  if(route.kind==='search')void updateSearch(++renderID);
}
const artistLogoMemory=new Map();
let artistLogoProgressBound=false;
function ensureArtistLogoProgressListener(){
  if(artistLogoProgressBound)return;
  artistLogoProgressBound=true;
  window.addEventListener('artist-logo-progress',ev=>{
    const d=ev?.detail;if(!d||!d.name)return;
    const host=document.querySelector('.artist-title-host');
    if(!host||(host.dataset.artistName||'').trim()!==d.name)return;
    const copy=host.parentElement;if(!copy)return;
    let box=copy.querySelector('.artist-logo-progress');
    if(!d.active){if(box)box.remove();return;}
    if(!box){
      box=document.createElement('div');
      box.className='artist-logo-progress';
      box.innerHTML='<div class="artist-logo-progress-track"><div class="artist-logo-progress-bar"></div></div><span class="artist-logo-progress-label">正在缓存艺术字…</span>';
      host.insertAdjacentElement('afterend',box);
    }
    const bar=box.querySelector('.artist-logo-progress-bar');
    const label=box.querySelector('.artist-logo-progress-label');
    if(d.indeterminate){
      box.classList.add('indeterminate');
      if(bar)bar.style.width='40%';
      if(label)label.textContent='正在缓存艺术字…';
    }else{
      box.classList.remove('indeterminate');
      const pct=Math.max(0,Math.min(100,Math.round((Number(d.progress)||0)*100)));
      if(bar)bar.style.width=pct+'%';
      if(label)label.textContent=`正在缓存艺术字 ${pct}%`;
    }
  });
}
function hydrateArtistWordmark(page){
  ensureArtistLogoProgressListener();
  const host=page?.querySelector('.artist-title-host');
  if(!host)return;
  const name=(host.dataset.artistName||'').trim();
  if(!name)return;
  let aliases=[];
  try{aliases=JSON.parse(host.dataset.artistAliases||'[]');}catch{}
  const clearProgress=()=>{host.parentElement?.querySelector('.artist-logo-progress')?.remove();};
  const applyLogo=url=>{
    clearProgress();
    if(!url||!host.isConnected)return;
    const img=new Image();
    img.className='artist-wordmark-logo';
    img.alt=name;
    img.onload=()=>{if(host.isConnected){host.replaceChildren(img);}};
    img.src=url;
  };
  if(artistLogoMemory.has(name)){
    applyLogo(artistLogoMemory.get(name));
    return;
  }
  native('artistLogo',{name,aliases}).then(res=>{
    const url=(res?.url||'').trim();
    if(url)artistLogoMemory.set(name,url);
    applyLogo(url);
  }).catch(()=>{clearProgress();});
}
function setupSearch(){
  const input=$('#query');if(!input)return;
  input.addEventListener('input',()=>{
    searchQuery=input.value;
    const ticket=++renderID;
    clearTimeout(queryTimer);
    queryTimer=setTimeout(()=>{if(ticket===renderID&&$('#query')===input)void updateSearch(ticket);},650);
  });
  $('#search-form').addEventListener('submit',ev=>{
    ev.preventDefault();searchQuery=input.value;input.blur();refreshSearch();
  });
  const shouldFocus=pendingSearchAutoFocus;
  pendingSearchAutoFocus=false;
  if(shouldFocus&&prefs.searchAutoKeyboard&&!searchQuery){
    const revision=rotationRevision;
    setTimeout(()=>{if(revision===rotationRevision&&route.kind==='search'&&$('#query')===input&&!input.value)input.focus();},80);
  }
}
function syncPlayerScreenOn(){
  window.KumoneNative?.setPlayerScreenOn?.(prefs.keepPlayerScreenOn===true && overlayKind==='nowPlaying' && !document.hidden);
}
document.addEventListener('visibilitychange',syncPlayerScreenOn);
function showOverlay(kind,body,{title='',compact=false,raw=false,replace=false,headerExtra='',onDone=()=>closeOverlay()}={}){
  if(overlayKind==='settings'&&kind!=='settings')rememberSettingsPosition();
  if(overlayKind&&!replace)overlayHistory.push({kind:overlayKind,html:$('#overlay').innerHTML});
  clearTimeout(overlayTimer);overlayKind=kind;
  syncPlayerScreenOn();
  const sheetClass=`sheet ${compact?'compact-sheet':''}${kind==='settings'?' settings-sheet':''}${kind==='comments'?' comments-sheet':''}${kind==='login'||kind.startsWith('login-')||kind.startsWith('qq-login-')||kind.startsWith('extra-login-')?' login-sheet':''}${kind==='storage'?' storage-sheet':''}${kind==='playlistPicker'?' playlist-picker-sheet':''}${kind==='playlistEditor'?' playlist-editor-sheet':''}${kind==='bottomActions'?' bottom-actions-sheet':''}`;
  if(replace&&!raw){
    const existingSheet=document.querySelector('#overlay > .sheet');
    const existingBody=existingSheet?.querySelector(':scope > .sheet-body');
    const existingHead=existingSheet?.querySelector(':scope > .sheet-header');
    if(existingSheet&&existingBody&&existingHead){
      existingSheet.className=sheetClass;
      existingSheet.setAttribute('aria-label',title);
      existingHead.innerHTML=`<h2>${e(title)}</h2>${button('完成',onDone)}`;
      existingBody.innerHTML=body;
      return;
    }
  }
  $('#overlay').innerHTML=raw?body:`<div class="scrim" ${bind(()=>closeOverlay())}></div><section class="${sheetClass}" role="dialog" aria-modal="true" aria-label="${e(title)}"><div class="drag"></div><div class="sheet-header"><h2>${e(title)}</h2><span class="sheet-head-actions">${headerExtra}${button('完成',onDone)}</span></div><div class="sheet-body">${body}</div></section>`;
}
function closeOverlay(all=false){
  if(overlayKind==='settings')rememberSettingsPosition();
  if(!all&&overlayKind==='playlistEditor'&&$('.playlist-editor[aria-busy="true"]'))return;
  if(overlayKind.startsWith('login-')||overlayKind.startsWith('extra-login-')){loginGeneration++;cancelAccountLogin();}
  if(overlayKind==='qq-login-web'||overlayKind==='extra-login-qishui-web'){stopQQWebEmbed();}
  closePopover();closeComments();const wasSettings=overlayKind==='settings';clearTimeout(overlayTimer);const prev=all?null:overlayHistory.pop();if(all)overlayHistory=[];if(prev){overlayKind=prev.kind;$('#overlay').innerHTML=prev.html;if(overlayKind==='nowPlaying')updateNowPlaying(true);else if(overlayKind==='settings')refreshSettings(true);}else{overlayKind='';$('#overlay').innerHTML='';overlayHistory=[];}
  syncPlayerScreenOn();
  if(overlayKind!=='nowPlaying'){clearTimeout(amIdleTimer);closePlayPanel();mountFlow(null);resetMotionCover();}
  else refreshLandscapePalette();
  fmLyricKey='';updateFmPlaybackLyrics();
  if(lyricStyle().lyricFlow)scheduleLyricFlow();
  // 设置里的“我的音乐板块”改了顺序或开关后，“我的”页要跟着刷新
if(wasSettings&&route.kind==='library')render();}
// 二级菜单挂在被按下的控件旁边（iOS 那种小列表），不再铺满底部的面板
let menuAnchor=null;
document.addEventListener('pointerdown',ev=>{const t=ev.target.closest('button,.list-row');menuAnchor=t||null;},true);
// 长按判废：WebView 在长按之后抬手仍会补一个 click，底栏和播放条上就变成
// 「长按也跳转」。记下按下的时刻与位置，超过 400ms 或挪动超过 12px 的那次
// click 直接丢掉 —— 长按只算按住，不产生动作。程序化 click（没有 pointerdown）
// 和键盘/读屏激活不判废，保持原有行为。
let pressAt=0,pressX=0,pressY=0,pressMoved=false;
document.addEventListener('pointerdown',ev=>{pressAt=performance.now();pressX=ev.clientX;pressY=ev.clientY;pressMoved=false;},true);
document.addEventListener('pointermove',ev=>{if(!pressAt)return;if(Math.abs(ev.clientX-pressX)>12||Math.abs(ev.clientY-pressY)>12)pressMoved=true;},true);
function swallowLongPress(){const at=pressAt;pressAt=0;return !!at&&(pressMoved||performance.now()-at>400);}
function menu(title,items,anchor=menuAnchor){
  // 点菜单项先把小列表收掉，避免和随后弹出的确认框叠在一起
  const rows=items.map(([label,name,fn,danger,trailing])=>label===null?'<hr class="np-source-divider">':button((name?icon(name):'')+`<span>${e(label)}</span>`+(trailing?icon(trailing):''),()=>{closePopover();fn();},`menu-action ${danger?'danger':''}`)).join('');
  openPopover(title,rows,anchor);
}
function openPopover(title,rows,anchor){
  let host=document.getElementById('pop-layer');
  if(!host){host=document.createElement('div');host.id='pop-layer';document.body.append(host);}
  host.innerHTML=`<div class="scrim popover-scrim" ${bind(()=>closePopover())}></div><div class="popover" role="menu" aria-label="${e(title)}"><div class="popover-head">${e(title)}</div>${rows}</div>`;
  placePopover(anchor);
}
function closePopover(){const host=document.getElementById('pop-layer');if(host)host.innerHTML='';}
function placePopover(anchor){
  const card=document.querySelector('#pop-layer .popover');if(!card)return;
  const pad=12,box=card.getBoundingClientRect();
  const a=anchor&&anchor.isConnected?anchor.getBoundingClientRect():null;
  let left,targetRight=innerWidth-pad;
  if(a){targetRight=Math.min(innerWidth-pad,Math.max(a.right,pad+box.width));left=Math.max(pad,targetRight-box.width);}
  else left=Math.max(pad,(innerWidth-box.width)/2);
  let top=a?a.bottom+8:innerHeight/2-box.height/2;
  if(top+box.height>innerHeight-pad)top=Math.max(pad,(a?a.top-8-box.height:innerHeight-box.height-pad));
  card.style.left=`${left}px`;card.style.top=`${top}px`;
}
function formSheet(title,body,submitLabel,onSubmit){showOverlay('form',`<form id="sheet-form" class="login">${body}<p id="form-error" class="status-error"></p><button class="primary" type="submit">${e(submitLabel)}</button></form>`,{title});$('#sheet-form').addEventListener('submit',async ev=>{ev.preventDefault();const submit=$('#sheet-form button[type=submit]');submit.disabled=true;try{await onSubmit(new FormData(ev.currentTarget));}catch(err){if($('#form-error'))$('#form-error').textContent=err.message;else errorToast(err);}finally{if(submit?.isConnected)submit.disabled=false;}});}
function openCustomProfileBio(){
  const extra=isExtraMode(),qq=isQQMode();
  const owner=activeProfileBioOwner(),session=sessionGeneration;
  if(!owner)return;
  const platform=extra?platformFullName(extraAccount.platform):qq?'QQ 音乐':'网易云音乐';
  const placeholder=extra||qq?'留空使用会员信息':'留空使用网易云音乐简介';
  const notice=`仅修改当前账号在本机的简介，不会更新${platform}上的资料。`;
  formSheet('自定义个人简介',`<label class="field"><input name="bio" aria-label="自定义个人简介" placeholder="${placeholder}" value="${e(customProfileBio(owner))}"></label><p class="notice">${notice}</p>`,'保存',values=>{
    const curOwner=activeProfileBioOwner();
    if(session!==sessionGeneration||curOwner!==owner)throw new Error('账号已切换，请重新打开设置');
    const bio=String(values.get('bio')||'').trim(),key=profileBioKey(owner);
    if(bio)prefs[key]=bio;else delete prefs[key];
    write('preferences',prefs);
    closeOverlay();
    if(route.kind==='library')render();
  });
  // 简介弹层沿用登录页的磨砂材质（.login-sheet），用户在设置里选的玻璃档位不影响它。
  document.querySelector('#overlay .sheet')?.classList.add('login-sheet');
}
function confirmAction(title,text,fn){showOverlay('confirm',`<div class="login"><p>${e(text)}</p>${button('确认',async()=>{await fn();closeOverlay();},'primary danger')}${button('取消',()=>closeOverlay(),'muted-button')}</div>`,{title,compact:true});}
function newPlaylist(){
  if(!loggedIn&&!isQQMode()&&!isExtraMode()){openLogin();return;}
  const isExtra=isExtraMode(),isQQ=isQQMode();
  formSheet('新建歌单',`<label class="field"><span>名称</span><input name="name" maxlength="100" required placeholder="歌单名称"></label>${isQQ?'':'<label class="list-row"><span>私密歌单</span><input class="toggle" name="private" type="checkbox"></label>'}`,'创建',async values=>{
    const name=String(values.get('name')||'').trim();
    if(!name)throw new Error('请输入歌单名称');
    if(isExtra){
      await native('extraCreatePlaylist',{name,isPrivate:values.has('private')});
      extraLibrary=null;
      await loadExtraLibrary();
    }else if(isQQ){
      await native('qqCreatePlaylist',{name});
      qqLibrary=null;
      await loadQQLibrary();
    }else{
      await api('/playlist/create',{name,privacy:values.has('private')?10:0,type:'NORMAL'});
      await loadAccount();
    }
    closeOverlay();toast('歌单已创建');if(route.kind==='library')render();
  });
}
function setupCommentsDrag(layer){
  const card=layer.querySelector('.comments-card');if(!card||card.dataset.drag)return;card.dataset.drag='1';
  const maxH=()=>innerHeight-Math.max(12,(parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--safe-top'))||0));
  let startY=0,startH=0,dy=0,dragging=false,lastY=0,lastT=0,vel=0;
  const contentOf=()=>card.querySelector('.cc-body')||card;
  card.addEventListener('pointerdown',e=>{
    if(e.target.closest('button,input,a,.cc-close'))return;
    const body=contentOf();
    // 只在「列表已在顶部」或拖动手柄时接管：这样向上滑才会把浮层顶上去
    const atTop=(body.scrollTop||0)<=0;
    const onGrab=!!e.target.closest('.np-grab');
    if(!atTop&&!onGrab)return;
    dragging=true;dy=0;startY=e.clientY;lastY=e.clientY;lastT=performance.now();vel=0;
    startH=card.getBoundingClientRect().height;card.style.transition='none';
  },{passive:true});
  card.addEventListener('pointermove',e=>{
    if(!dragging)return;
    const now=performance.now();const dt=Math.max(1,now-lastT);vel=(e.clientY-lastY)/dt;lastY=e.clientY;lastT=now;
    dy=e.clientY-startY;
    const h=Math.min(maxH(),Math.max(120,startH-dy));
    card.style.height=h+'px';
  },{passive:true});
  const end=()=>{
    if(!dragging)return;dragging=false;
    const full=card.classList.contains('full');
    card.style.transition='height .3s cubic-bezier(.22,1,.3,1)';
    card.style.height='';
    // 上滑 → 全屏（接近顶部）；下滑：全屏回半屏，半屏继续下滑 → 关闭
    if(-dy>60||(vel<-0.45&&dy<0)){card.classList.add('full');}
    else if(dy>60||(vel>0.45&&dy>0)){
      if(full){card.classList.remove('full');}
      else if(dy>110||vel>0.9){closeCommentsWithDrop(card);}
    }
  };
  card.addEventListener('pointerup',end,{passive:true});
  card.addEventListener('pointercancel',end,{passive:true});
}
function closeCommentsWithDrop(card){
  const layer=document.getElementById('cc-layer');if(!layer)return;
  card.style.transition='transform .28s cubic-bezier(.22,1,.3,1),opacity .28s ease';
  card.style.transform='translateY(100%)';card.style.opacity='0';
  setTimeout(()=>{layer.remove();document.querySelector('.now-playing')?.classList.remove('np-dimmed');},260);
}
function syncHeart(t){
  if(!t||overlayKind!=='nowPlaying')return;
  const on=isTrackLiked(t);
  document.querySelectorAll('.np-head .round,.np-land-meta [data-transport=like]').forEach(b=>{
    b.classList.toggle('accent',on&&!b.dataset.transport);
    b.setAttribute('aria-label',on?'取消喜欢':b.dataset.transport?'喜欢':'喜欢歌曲');
    b.innerHTML=icon(b.dataset.transport?(on?'starFill':'star'):(on?'heartFill':'heart'));
  });
}
// 封面单独存入 IndexedDB，避免挤占歌曲列表和设置的 localStorage 配额。
const localCoverImages=new Map();
let coverDatabase;
function localCoverDB(){
  if(!coverDatabase)coverDatabase=new Promise((resolve,reject)=>{
    const request=indexedDB.open('AntunesLocalCovers',1);
    request.onupgradeneeded=()=>request.result.createObjectStore('covers');
    request.onerror=()=>reject(request.error);
    request.onsuccess=()=>resolve(request.result);
  }).catch(err=>{coverDatabase=null;throw err;});
  return coverDatabase;
}
async function localCoverIO(key,value){
  const db=await localCoverDB();
  return new Promise((resolve,reject)=>{
    const tx=db.transaction('covers',value===undefined?'readonly':'readwrite'),store=tx.objectStore('covers');
    const request=value===undefined?store.get(key):value===null?store.delete(key):store.put(value,key);
    tx.oncomplete=()=>resolve(request.result);
    tx.onabort=()=>reject(tx.error||new Error('封面保存失败'));
  });
}
async function loadLocalCovers(){
  await Promise.all(readLocalPlaylists().map(async lp=>{
    const key=lp.coverKey;
    if(!key||localCoverImages.has(key))return;
    const image=await localCoverIO(key).catch(()=>null);
    if(image)localCoverImages.set(key,image);
  }));
}
function localCover(lp){
  const t=lp.tracks?.[0];
  return localCoverImages.get(lp.coverKey)||t?.cover||t?.album?.picUrl||t?.al?.picUrl||'';
}
function localShelf(){
  return readLocalPlaylists().filter(lp=>!lp.inCreated||prefs.libCreatedLists===false);
}
const ALL_LIKED_PLAYLIST_ID='all-platform-liked';
const ALL_LIKED_FILTER_KEY='allPlatformLiked.selectedKey';
let allLikedFilter=String(read(ALL_LIKED_FILTER_KEY,'all')||'all');
let allLikedCache=null;
let allLikedGeneration=0;
let allLikedPending=null;
function openAllPlatformLiked(){
  navigate({kind:'localPlaylist',id:ALL_LIKED_PLAYLIST_ID});
}
function moveAllPlatformLiked(){
  prefs.allLikedInCreated=prefs.allLikedInCreated!==true;
  if(prefs.allLikedInCreated)moveCreatedEntryToFront('local:'+ALL_LIKED_PLAYLIST_ID);
  savePrefs();
  tabViewCache.delete('library');
  render();
  toast(!prefs.allLikedInCreated?'已移回本地聚合':prefs.libCreatedLists===false?'已移动，请在设置中展示创建的歌单':'已移到创建的歌单，可在该分组排序');
}
async function loadAllPlatformLiked(force=false){
  if(!force&&allLikedCache)return allLikedCache.entries;
  if(allLikedPending)return allLikedPending;
  const generation=allLikedGeneration;
  allLikedPending=(async()=>{
    try{
      const raw=await native('allPlatformLiked');
      const entries=Array.isArray(raw)?raw:[];
      if(generation!==allLikedGeneration)return [];
      allLikedCache={entries,at:Date.now()};
      tabViewCache.delete('library');
      refreshAllLikedRowThumbnails();
      return entries;
    }finally{if(generation===allLikedGeneration)allLikedPending=null;}
  })();
  return allLikedPending;
}
function allLikedSummary(entries){
  const accountList=[],all=[],errors=[],seenAccounts=new Set(),allSeen=new Set();
  for(const entry of entries||[]){
    if(!entry)continue;
    const p=PLATFORM_IDS.includes(entry.platform)?entry.platform:'';
    if(!p){
      if(entry.error)errors.push({platform:'',label:'其他平台',nickname:String(entry.nickname||entry.accountId||'').trim(),error:String(entry.error)});
      continue;
    }
    const nickname=String(entry.nickname||entry.accountId||'').trim();
    let accountKey=`${p}:${String(entry.accountId??entry.uid??entry.userId??nickname??'')}`;
    if(seenAccounts.has(accountKey))accountKey+=`#${accountList.length}`;
    seenAccounts.add(accountKey);
    const account={
      key:accountKey,
      platform:p,
      nickname:nickname||`${platformShortName(p)}用户`,
      avatarUrl:String(entry.avatarUrl||''),
      tracks:[],
      error:entry.error?String(entry.error):'',
    };
    if(account.error){
      errors.push({platform:p,nickname,error:account.error});
    }else{
      const seen=new Set();
      for(const raw of Array.isArray(entry.tracks)?entry.tracks:[]){
        if(!raw)continue;
        const t={...raw,...track(raw),platform:p,allLiked:true};
        if(!Number.isFinite(Number(t.id))||Number(t.id)<=0)continue;
        const key=localTrackKey(t);
        if(seen.has(key))continue;
        seen.add(key);
        account.tracks.push(t);
        if(allSeen.has(key))continue;
        allSeen.add(key);
        all.push(t);
      }
    }
    accountList.push(account);
  }
  return {accounts:accountList,all,errors};
}
function allLikedErrorNotice(errors){
  if(!errors.length)return '';
  return `<details class="all-liked-errors"><summary>${errors.length} 个账号同步失败</summary><ul>${errors.map(x=>`<li>${e(x.label||platformShortName(x.platform))}${x.nickname?' · '+e(x.nickname):''}：${e(x.error)}</li>`).join('')}</ul></details>`;
}
function allLikedSelectedAccount(summary){
  if(allLikedFilter==='all')return null;
  return summary.accounts.find(a=>a.key===allLikedFilter)||null;
}
function selectAllLikedAccount(key){
  closeOverlay();
  if(key!==allLikedFilter){
    allLikedFilter=key;
    write(ALL_LIKED_FILTER_KEY,allLikedFilter);
    tabViewCache.delete('library');
    const host=$('#page');
    if(host)host.scrollTop=0;
    const list=host?.querySelector('.collection-list');
    if(list)list.scrollTop=0;
  }
  void render();
}
function allLikedOptionRow({key,title,subtitle,count,avatarUrl,failed=false}){
  const active=allLikedFilter===key;
  const avatar=avatarUrl
    ?`<img class="all-liked-option-avatar" src="${e(imageURL(avatarUrl,96))}" alt="" decoding="async" referrerpolicy="no-referrer">`
    :`<span class="all-liked-option-avatar placeholder">${icon('heartFill')}</span>`;
  return button(
    `${avatar}<span class="all-liked-option-main"><strong>${e(title)}</strong><small>${e(subtitle)}</small></span><span class="all-liked-option-count${failed?' failed':''}">${failed?'同步失败':`${count} 首`}</span>${active?icon('check','all-liked-option-check'):''}`,
    ()=>selectAllLikedAccount(key),
    `list-row all-liked-option${active?' active':''}`,
    `查看${title}的收藏，${failed?'同步失败':`共 ${count} 首`}`
  );
}
function openAllLikedAccountPicker(summary){
  const rows=[
    allLikedOptionRow({key:'all',title:'全部账号',subtitle:`${summary.accounts.length} 个已登录账号`,count:summary.all.length}),
    ...summary.accounts.map(a=>allLikedOptionRow({
      key:a.key,
      title:a.nickname,
      subtitle:platformFullName(a.platform)+(a.error?' · 同步失败':''),
      count:a.tracks.length,
      avatarUrl:a.avatarUrl,
      failed:!!a.error,
    })),
  ];
  showOverlay('all-liked-accounts',`<div class="all-liked-account-list">${rows.join('')}</div>`,{title:'选择已登录账号'});
}
function allLikedFilterBar(summary){
  const selected=allLikedSelectedAccount(summary);
  const failed=!!selected?.error;
  const title=selected?`${platformShortName(selected.platform)} · ${selected.nickname}`:'全部账号';
  const avatar=selected?.avatarUrl?`<img class="all-liked-picker-avatar" src="${e(imageURL(selected.avatarUrl,96))}" alt="" decoding="async" referrerpolicy="no-referrer">`:icon('user','all-liked-picker-icon');
  const subtitle=selected?'':'按已登录账号筛选收藏';
  const meta=selected?(failed?'同步失败':`${selected.tracks.length} 首`):`${summary.accounts.length} 个账号 · ${summary.all.length} 首`;
  return `<div class="all-liked-toolbar">${button(`${avatar}<span class="all-liked-picker-main"><strong>${e(title)}</strong>${subtitle?`<small>${e(subtitle)}</small>`:''}</span><span class="all-liked-picker-meta">${e(meta)}${icon('chevron','all-liked-picker-chevron')}</span>`,()=>openAllLikedAccountPicker(summary),'all-liked-picker','选择已登录账号筛选收藏')}${button('刷新',async()=>{allLikedCache=null;await render();},'all-liked-refresh','刷新各平台收藏')}</div>${allLikedErrorNotice(summary.errors)}`;
}
function allPlatformLikedClassicHTML(info,items,filterBar,emptyTitle,emptyDesc){
  return `<div class="playlist-nav">${round('back',back,'返回','playlist-nav-button glass')}<strong class="playlist-nav-title">${e(info.name)}</strong></div><h1 class="sr-only">全平台收藏</h1><div class="playlist-cols"><div class="playlist-col"><div class="playlist-summary">${cover(info.coverImgUrl,'playlist-cover')}<div class="playlist-summary-info"><h2>${e(info.name)}</h2><div class="playlist-creator"><span>by 本地聚合</span></div>${collectionDescriptionButton(info.description,'playlist-description-inline','简介')}<p>${items.length} 首</p></div></div><div class="playlist-actions">${button(icon('play')+`播放全部 (${items.length})`,()=>play(items),'playlist-play')}${playlistShuffleButton(items)}${allLikedMoveToolButton()}${playlistDownloadButton(items)}</div></div><div class="playlist-col">${filterBar}${playlistRowsHTML(items,false,emptyTitle,emptyDesc)}</div></div>`;
}
async function allPlatformLikedPage(){
  const summary=allLikedSummary(await loadAllPlatformLiked());
  if(allLikedFilter!=='all'&&!summary.accounts.some(a=>a.key===allLikedFilter))allLikedFilter='all';
  const selected=allLikedSelectedAccount(summary);
  const items=selected?selected.tracks:summary.all;
  const coverUrl=items[0]?.cover||'';
  const info={id:ALL_LIKED_PLAYLIST_ID,name:'全平台收藏',description:'自动汇总所有已登录账号的收藏歌曲，可分别查看各账号。',coverImgUrl:coverUrl,trackCount:items.length,creator:{nickname:'本地聚合'}};
  listTracks=items;
  detail={...info,kind:'localPlaylist',isLocalPlaylist:false,isAllLiked:true};
  if(!summary.accounts.length&&!summary.errors.length){
    return header('全平台收藏')+empty('还没有可汇总的收藏','登录任一平台账号后，这里会汇总各平台的收藏歌曲。','heart',button('去登录',openLogin,'primary'));
  }
  const noneLoaded=summary.accounts.length>0&&summary.accounts.every(a=>a.error);
  const emptyTitle=selected?(selected.error?'暂时读取不到收藏':`${platformShortName(selected.platform)} · ${selected.nickname} 暂无收藏歌曲`):(noneLoaded?'暂时读取不到收藏':'暂无收藏歌曲');
  const emptyDesc=selected?(selected.error?'该账号同步失败，请展开上方同步失败原因或点刷新重试。':'该账号还没有收藏歌曲。'):(noneLoaded?'各账号收藏同步失败，请展开上方失败原因或点刷新重试。':'已登录的账号还没有收藏歌曲。');
  const filterBar=allLikedFilterBar(summary);
  if(usesGradientCover())return gradientCollectionHTML(info,items,'playlist',{isLocal:true,hideMore:true,allLiked:true,listHeader:filterBar,emptyTitle,emptyDesc});
  return allPlatformLikedClassicHTML(info,items,filterBar,emptyTitle,emptyDesc);
}
function allLikedCurrentCoverUrl(){
  if(!allLikedCache)return '';
  const summary=allLikedSummary(allLikedCache.entries);
  const selected=allLikedSelectedAccount(summary);
  const items=selected?selected.tracks:summary.all;
  return items[0]?.cover||'';
}
function allLikedRowThumbHTML(coverUrl=allLikedCurrentCoverUrl()){
  return coverUrl?cover(coverUrl,'playlist-thumb'):`<span class="playlist-thumb all-liked-thumb">${icon('heartFill')}</span>`;
}
function refreshAllLikedRowThumbnails(){
  const thumb=allLikedRowThumbHTML();
  document.querySelectorAll('.all-liked-row').forEach(row=>{
    const btn=row.querySelector('.local-playlist-open,.all-liked-open');
    const old=btn?.firstElementChild;
    if(!old||!old.classList.contains('playlist-thumb'))return;
    old.outerHTML=thumb;
    armCovers(btn);
  });
}
let allLikedCoverPrefetching=false;
function prefetchAllLikedCover(){
  if(allLikedCache){refreshAllLikedRowThumbnails();return;}
  if(allLikedPending||allLikedCoverPrefetching)return;
  allLikedCoverPrefetching=true;
  void loadAllPlatformLiked().then(()=>refreshAllLikedRowThumbnails()).catch(()=>{}).finally(()=>{allLikedCoverPrefetching=false;});
}
function allPlatformLikedEntry(){
  const summary=allLikedCache?allLikedSummary(allLikedCache.entries):null;
  const trackCount=summary?summary.all.length:0;
  const coverUrl=allLikedCurrentCoverUrl();
  return {
    key:'local:'+ALL_LIKED_PLAYLIST_ID,
    name:'全平台收藏',
    trackCount,
    kind:'本地聚合',
    subtitle:'自动汇总各平台收藏',
    cover:coverUrl,
    html:button(`${allLikedRowThumbHTML(coverUrl)}<span class="list-label"><strong>全平台收藏</strong><small>本地聚合 · 自动汇总各平台收藏</small></span>${icon('chevron','chevron')}`,openAllPlatformLiked,'list-row all-liked-row','打开全平台收藏')
  };
}
function localCreatedEntries(){
  const entries=prefs.allLikedInCreated===true?[allPlatformLikedEntry()]:[];
  return entries.concat(readLocalPlaylists().filter(lp=>lp.inCreated).map(lp=>libraryPlaylistEntry(
    'local:'+lp.id,{name:lp.name,trackCount:lp.tracks.length},localCover(lp),
    ()=>navigate({kind:'localPlaylist',id:lp.id}),'本地聚合')));
}
function forgetLocalCover(key){
  if(!key)return;
  localCoverImages.delete(key);
  void localCoverIO(key,null).catch(()=>{});
}
function editLocalPlaylist(lp){
  let coverDraft, busy=false;
  showOverlay('playlistEditor',`<form class="pad playlist-editor">
    <div class="playlist-editor-cover"><span data-preview>${cover(localCover(lp),'playlist-thumb')}</span>
      <button type="button" class="muted-button" data-pick>更换封面</button>
      <button type="button" class="muted-button" data-reset ${lp.coverKey?'':'hidden'}>恢复默认</button>
    </div>
    <label for="playlist-editor-name">歌单名称</label><div class="field"><input id="playlist-editor-name" maxlength="100" required value="${e(lp.name)}"></div>
    <label for="playlist-editor-description">歌单简介</label><textarea id="playlist-editor-description" rows="5" maxlength="1000" placeholder="添加歌单简介"></textarea>
    <label class="list-row" style="padding:10px 0"><span class="list-label"><strong>移到创建的歌单</strong><small>移入后可与其他歌单一起排序，关闭可移回本地聚合</small></span><input class="toggle" type="checkbox" data-in-created ${lp.inCreated?'checked':''}></label>
    <p role="status" hidden></p>
    <button type="button" class="muted-button playlist-editor-delete" data-delete aria-expanded="false">删除歌单</button>
    <div class="playlist-editor-confirm" data-confirm hidden>
      <p>确认删除此本地聚合歌单？删除后无法撤销。</p>
      <div class="playlist-editor-confirm-actions">
        <button type="button" class="muted-button" data-cancel-delete>取消</button>
        <button type="button" class="primary playlist-editor-delete" data-confirm-delete>确认删除</button>
      </div>
    </div></form>`,{title:'歌单编辑',onDone:save});
  const form=$('.playlist-editor'),reset=form.querySelector('[data-reset]'),preview=form.querySelector('[data-preview]'),inCreatedInput=form.querySelector('[data-in-created]');
  const removeBtn=form.querySelector('[data-delete]'),confirmBox=form.querySelector('[data-confirm]');
  form.querySelector('textarea').value=lp.description||'';
  form.onsubmit=ev=>{ev.preventDefault();void save();};
  removeBtn?.addEventListener('click',()=>{if(busy)return;confirmBox.hidden=false;removeBtn.setAttribute('aria-expanded','true');});
  form.querySelector('[data-cancel-delete]')?.addEventListener('click',()=>{if(busy)return;confirmBox.hidden=true;removeBtn.setAttribute('aria-expanded','false');});
  form.querySelector('[data-confirm-delete]')?.addEventListener('click',()=>{
    if(busy||confirmBox.hidden)return;
    if(!writeLocalPlaylists(readLocalPlaylists().filter(x=>x.id!==lp.id)))return;
    forgetLocalCover(lp.coverKey);
    closeOverlay(true);
    if(route.kind==='localPlaylist'&&route.id===lp.id)back();
    else render();
    toast('本地聚合歌单已删除');
  });
  const picker=document.createElement('input');
  picker.type='file';picker.accept='image/*';picker.hidden=true;
  form.append(picker);
  form.querySelector('[data-pick]').onclick=()=>{if(!busy)picker.click();};
  picker.onchange=async()=>{
    const file=picker.files?.[0];
    picker.value='';
    if(!file||busy)return;
    if(file.size>30*1024*1024){toast('请选择 30 MB 以内的图片');return;}
    busy=true;
    let image;
    try{
      image=await createImageBitmap(file);
      if(!form.isConnected)return;
      const w=image.width,h=image.height,side=Math.min(w,h),size=Math.min(960,side);
      const canvas=document.createElement('canvas');
      canvas.width=canvas.height=size;
      canvas.getContext('2d').drawImage(image,(w-side)/2,(h-side)/2,side,side,0,0,size,size);
      coverDraft=canvas.toDataURL('image/jpeg',0.86);
      preview.innerHTML=`<img class="playlist-thumb" src="${e(coverDraft)}" alt="">`;
      reset.hidden=false;
    }catch{toast('无法读取封面，请换一张图片');}
    finally{image?.close();busy=false;}
  };
  reset.onclick=()=>{
    if(busy)return;
    coverDraft=null;reset.hidden=true;
    const url=imageURL(localCover({...lp,coverKey:null}));
    preview.innerHTML=url?`<img class="playlist-thumb" src="${e(url)}" alt="">`:icon('music');
  };
  async function save(){
    if(busy||!form.isConnected)return;
    const name=form.querySelector('#playlist-editor-name').value.trim(),description=form.querySelector('textarea').value.trim();
    if(!name){toast('请输入歌单名称');return;}
    busy=true;
    let key;
    try{
      if(coverDraft){
        key=lp.id+'-'+Date.now();
        await localCoverIO(key,coverDraft);
      }
      const all=readLocalPlaylists(),target=all.find(x=>x.id===lp.id);
      if(!target||!form.isConnected){forgetLocalCover(key);return;}
      const previous=target.coverKey;
      const nextInCreated=!!inCreatedInput?.checked;
      Object.assign(target,{name,description,inCreated:nextInCreated,updatedAt:Date.now()});
      if(coverDraft!==undefined)target.coverKey=key;
      if(!writeLocalPlaylists(all)){forgetLocalCover(key);return;}
      if(nextInCreated&&!lp.inCreated)movePlaylistKeyToFront('local:'+lp.id,createdOrderPlatform());
      if(key)localCoverImages.set(key,coverDraft);
      if(previous!==target.coverKey)forgetLocalCover(previous);
      closeOverlay();render();
    }catch(err){toast('封面保存失败，请检查存储空间');}finally{busy=false;}
  }
}
function moveLocalPlaylist(id){
  const all=readLocalPlaylists(),lp=all.find(x=>x.id===id);
  if(!lp)return;
  lp.inCreated=!lp.inCreated;lp.updatedAt=Date.now();
  if(!writeLocalPlaylists(all))return;
  if(lp.inCreated)moveCreatedEntryToFront('local:'+lp.id);
  render();
  toast(!lp.inCreated?'已移回本地聚合':prefs.libCreatedLists===false?'已移动，请在设置中展示创建的歌单':'已移到创建的歌单，可在该分组排序');
}
function readLocalPlaylists(){
  const raw=read('localPlaylists',[]);
  return Array.isArray(raw)?raw:[];
}
function writeLocalPlaylists(list){
  try{
    const raw=localStorage.getItem('localPlaylists');
    if(raw!==null&&!Array.isArray(JSON.parse(raw)))throw new Error();
  }catch{toast('本地歌单读取失败，已保留原数据');return false;}
  try{localStorage.setItem('localPlaylists',JSON.stringify(list));}
  catch{toast('本地存储空间不足，歌单未保存');return false;}
  tabViewCache.delete('library');
  syncCarLibrary();
  return true;
}
function localTrackKey(t){
  return `${trackOriginPlatform(t)}:${t?.id||''}:${t?.mid||t?.kugouHash||t?.qishuiTrackId||t?.musicId||''}`;
}
function createLocalPlaylist(name,tracks=[],description=''){
  const list=readLocalPlaylists();
  const seen=new Set(),entries=[];
  for(const t of tracks){const k=localTrackKey(t);if(!seen.has(k)){seen.add(k);const {allLiked,...copy}=t;entries.push({...copy,platform:trackOriginPlatform(t)});}}
  const lp={id:'local-'+Date.now()+'-'+Math.random().toString(36).slice(2,6),name:String(name||'').trim()||'本地聚合歌单',description:'',createdAt:Date.now(),updatedAt:Date.now(),tracks:entries};
  lp.description=String(description||'').trim();
  list.unshift(lp);
  return writeLocalPlaylists(list)?lp:null;
}
function addTracksToLocalPlaylist(pid,tracks){
  const list=readLocalPlaylists(),lp=list.find(x=>x.id===pid);
  if(!lp)return false;
  const seen=new Set((lp.tracks||[]).map(localTrackKey));
  let added=0;
  for(const t of tracks){const k=localTrackKey(t);if(!seen.has(k)){seen.add(k);const {allLiked,...copy}=t;lp.tracks.push({...copy,platform:trackOriginPlatform(t)});added++;}}
  if(!added)return 0;
  lp.updatedAt=Date.now();
  return writeLocalPlaylists(list)?added:false;
}
function newLocalPlaylistModal(){
  formSheet('新建本地聚合歌单',`<label class="field"><span>名称</span><input name="name" maxlength="100" required placeholder="支持混装任意平台歌曲"></label><label class="field"><span>简介（可选）</span><input name="description" maxlength="300" placeholder="歌单简介"></label>`,'创建',values=>{
    const name=String(values.get('name')||'').trim();
    if(!name)throw new Error('请输入歌单名称');
    if(!createLocalPlaylist(name,[],values.get('description')))return;
    closeOverlay();toast('已创建本地聚合歌单');if(route.kind==='library'||route.kind==='localPlaylists')render();
  });
}
function localPlaylistsListPage(){
  const list=localShelf();
  const allLikedInCreated=prefs.allLikedInCreated===true;
  const showAllLiked=!allLikedInCreated||prefs.libCreatedLists===false;
  const allLikedRow=showAllLiked?`<div class="list-row playlist-row local-playlist-row all-liked-row">${button(`${allLikedRowThumbHTML()}<span class="list-label"><strong>全平台收藏</strong><small>本地聚合 · 自动汇总各平台收藏</small></span>`,openAllPlatformLiked,'local-playlist-open','打开全平台收藏')}${button(allLikedInCreated?'移回本地':'移到创建',moveAllPlatformLiked,'local-playlist-move',allLikedInCreated?'将全平台收藏移回本地聚合':'将全平台收藏移到创建的歌单')}</div>`:'';
  const rows=list.map(lp=>{
    const cov=localCover(lp);
    const thumb=cov?cover(cov,'playlist-thumb'):`<span class="playlist-thumb-placeholder">${icon('music')}</span>`;
    const inCreated=lp.inCreated===true;
    return `<div class="list-row playlist-row local-playlist-row" data-local-id="${e(lp.id)}">${button(`${thumb}<span class="list-label"><strong>${e(lp.name)}</strong><small>本地聚合 · ${(lp.tracks||[]).length} 首</small></span>`,()=>navigate({kind:'localPlaylist',id:lp.id}),'local-playlist-open',`打开${lp.name}`)}${button(inCreated?'移回本地':'移到创建',()=>moveLocalPlaylist(lp.id),'local-playlist-move',inCreated?`将${lp.name}移回本地聚合`:`将${lp.name}移到创建的歌单`)}</div>`;
  }).join('');
  return header('本地聚合',round('plus',newLocalPlaylistModal,'新建本地聚合歌单'))
    +`<div class="group">${allLikedRow}${rows}</div>`
    +(list.length||allLikedRow?'':`<p class="group-note">还没有本地聚合歌单，可点右上角新建。</p>`);
}
async function localPlaylistPage(){
  if(route.id===ALL_LIKED_PLAYLIST_ID)return allPlatformLikedPage();
  const lp=readLocalPlaylists().find(x=>x.id===route.id);
  if(!lp)return empty('歌单不存在','该本地聚合歌单可能已被删除','music');
  listTracks=(lp.tracks||[]).slice();
  const coverUrl=localCover(lp);
  detail={id:lp.id,name:lp.name,description:lp.description||'',coverImgUrl:coverUrl,trackCount:listTracks.length,kind:'localPlaylist',isLocalPlaylist:true};
  const info={id:lp.id,name:lp.name,description:lp.description||'',coverImgUrl:coverUrl,trackCount:listTracks.length,creator:{nickname:'本地聚合'}};
  if(usesGradientCover())return gradientCollectionHTML(info,listTracks,'playlist',{isLocal:true});
  return `<div class="playlist-nav">${round('back',back,'返回','playlist-nav-button glass')}<strong class="playlist-nav-title">${e(info.name)}</strong>${round('more',()=>detailMenu(),'更多选项','playlist-nav-button glass')}</div><h1 class="sr-only">本地聚合歌单</h1><div class="playlist-cols"><div class="playlist-col"><div class="playlist-summary">${cover(coverUrl,'playlist-cover')}<div class="playlist-summary-info"><h2>${e(info.name)}</h2><div class="playlist-creator"><span>by 本地聚合</span></div>${collectionDescriptionButton(lp.description,'playlist-description-inline','简介')}<p>${listTracks.length} 首</p></div></div><div class="playlist-actions">${button(icon('play')+`播放全部 (${listTracks.length})`,()=>play(listTracks),'playlist-play')}${playlistShuffleButton(listTracks)}${playlistDownloadButton(listTracks)}${playlistLocateButton(listTracks)}</div></div><div class="playlist-col">${playlistRowsHTML(listTracks,false)}</div></div>`;
}
function openArtistPlatformSwitchMenu(artistName,currentPlatform){
  const name=String(artistName||'').trim();
  if(!name)return;
  const order=['qishui','netease','qq','kugou','bodian','spotify','applemusic'];
  menu('切换平台',order.map(p=>[
    platformFullName(p),
    'music',
    async()=>{
      if(p===currentPlatform)return;
      toast(`正在切换到${platformFullName(p)}…`);
      try{
        const norm=name.toLowerCase();
        let picked=null;
        if(p==='qq'){
          const res=await native('qqSearch',{query:name,type:100,limit:10});
          const hits=res?.result?.artists||res?.artists||[];
          picked=hits.find(a=>String(a.name||'').toLowerCase()===norm&&(a.mid||a.singerMid))||hits.find(a=>a.mid||a.singerMid)||hits[0];
          if(!picked){toast(`在${platformFullName(p)}未找到歌手「${name}」`);return;}
          navigate({kind:'artist',id:picked.mid||picked.singerMid||picked.id,platform:'qq',name:picked.name||name,cover:picked.picUrl||picked.cover||''},{replace:true});
        }else if(p==='netease'){
          const res=await api('/cloudsearch/pc',{s:name,type:100,limit:10,offset:0,total:true});
          const hits=res?.result?.artists||[];
          picked=hits.find(a=>String(a.name||'').toLowerCase()===norm)||hits[0];
          if(!picked){toast(`在${platformFullName(p)}未找到歌手「${name}」`);return;}
          navigate({kind:'artist',id:picked.id,platform:'netease',name:picked.name||name,cover:picked.picUrl||''},{replace:true});
        }else{
          const res=await native('extraSearch',{query:name,type:100,limit:10,platform:p});
          const hits=res?.artists||[];
          picked=hits.find(a=>String(a.name||'').toLowerCase()===norm)||hits[0];
          if(!picked){toast(`在${platformFullName(p)}未找到歌手「${name}」`);return;}
          navigate({kind:'artist',id:picked.id,platform:p,name:picked.name||name,cover:picked.picUrl||picked.cover||''},{replace:true});
        }
      }catch(err){
        toast(`切换${platformFullName(p)}失败：${err?.message||'请稍后重试'}`);
      }
    },
    false,
    p===currentPlatform?'check':null
  ]));
}
function openLocalPlaylistActions(detailRow){
  const lp=readLocalPlaylists().find(x=>x.id===detailRow.id);
  if(!lp)return;
  menu(lp.name,[
    ...playlistDeckActions(lp.tracks),
    ['编辑封面与简介','more',()=>editLocalPlaylist(lp)],
    [lp.inCreated?'移回本地聚合':'移到创建的歌单','reorder',()=>moveLocalPlaylist(lp.id)],
    ['删除本地聚合歌单','trash',()=>confirmAction('删除本地聚合歌单','确认删除此本地聚合歌单？',()=>{
      if(!writeLocalPlaylists(readLocalPlaylists().filter(x=>x.id!==lp.id)))return;
      forgetLocalCover(lp.coverKey);
      closeOverlay(true);
      if(route.kind==='localPlaylist'&&route.id===lp.id)back();
      else render();
      toast('本地聚合歌单已删除');
    }),true]
  ]);
}
async function searchSongsForPlatform(query,platform,limit=15){
  if(platform==='netease'){
    const res=await api('/cloudsearch/pc',{s:query,type:1,limit,offset:0,total:true});
    return (res?.result?.songs||[]).map(s=>({
      ...track(s),
      platform:'netease',
      fee:Number(s?.fee||0),
      noCopyright:Boolean(s?.noCopyright||s?.noCopyrightRcmd)
    }));
  }
  if(platform==='qq'){
    const res=await native('qqSearch',{query,type:1,limit});
    return (res?.result?.songs||[]).map(s=>({
      ...track(s),
      ...s,
      platform:'qq',
      artist:s.artist||trackArtistLabel(s),
      duration:aggTrackDurationMs(s),
      noCopyright:Boolean(s?.noCopyright)
    }));
  }
  const res=await native('extraSearch',{query,type:1,limit,platform});
  return (res?.songs||[]).map(s=>({
    ...track(s),
    ...s,
    platform,
    artist:s.artist||trackArtistLabel(s),
    duration:aggTrackDurationMs(s),
    noCopyright:Boolean(s?.noCopyright)
  }));
}
async function matchTrackForPlatform(track,targetPlatform){
  const origin=trackOriginPlatform(track);
  if(origin===targetPlatform)return {status:'same',track};
  const artistHint=(aggRawArtists(track)[0]||'');
  const rawQuery=`${track?.name||''} ${artistHint}`.trim();
  const stripped=String(track?.name||'').replace(/[（(\[【][^）)\]】]*[）)\]】]/g,' ').trim();
  const altQuery=stripped?`${stripped} ${artistHint}`.trim():rawQuery;
  const queries=altQuery===rawQuery?[rawQuery]:[rawQuery,altQuery];
  const all=[],seen=new Set();let succeeded=false;
  for(const q of queries){
    try{
      const hits=await searchSongsForPlatform(q,targetPlatform,15);
      for(const h of hits){const sid=String(h?.id||'');if(sid&&!seen.has(sid)){seen.add(sid);all.push(h?.platform?h:{...h,platform:targetPlatform});}}
      succeeded=true;
      const result=rankForLibrary(track,all);
      if(result.status==='unique'||result.status==='multiple')return result;
    }catch{}
  }
  return succeeded?rankForLibrary(track,all):{status:'error'};
}
function pickCandidateOverlay(origTrack,candidates,targetPlatform){
  return new Promise(resolve=>{
    let host=document.getElementById('pop-layer');
    if(!host){host=document.createElement('div');host.id='pop-layer';document.body.append(host);}
    let settled=false;
    const finish=val=>{
      if(settled)return;
      settled=true;
      if(host)host.innerHTML='';
      resolve(val);
    };
    const rows=candidates.map((c,i)=>`<button type="button" class="list-row pick-playlist" data-cand-idx="${i}">${cover(c.cover||c.album?.picUrl||c.al?.picUrl||'','playlist-thumb')}<span class="list-label"><strong>${e(c.name)}</strong><small>${e(trackArtistLabel(c))} · ${time(aggTrackDurationMs(c))}</small></span></button>`).join('');
    host.innerHTML=`<div class="scrim"></div><section class="sheet playlist-picker-sheet" role="dialog" aria-modal="true" aria-label="选择匹配歌曲"><div class="sheet-header"><h2>选择匹配歌曲</h2><span class="sheet-head-actions"><button type="button" class="cand-cancel">取消</button></span></div><div class="sheet-body"><p class="notice" style="padding:10px 16px 4px">在${e(platformShortName(targetPlatform))}找到多个《${e(origTrack.name)}》匹配版本，请选择：</p><div class="playlist-picker-list">${rows}</div></div></section>`;
    armCovers(host);
    host.querySelector('.scrim')?.addEventListener('click',()=>finish(null));
    host.querySelector('.cand-cancel')?.addEventListener('click',()=>finish(null));
    host.querySelectorAll('[data-cand-idx]').forEach(btn=>btn.addEventListener('click',()=>{
      const idx=Number(btn.dataset.candIdx);
      finish(candidates[idx]||null);
    }));
  });
}
async function resolveTrackForTargetPlatform(track,targetPlatform){
  const m=await matchTrackForPlatform(track,targetPlatform);
  if(m.status==='same'||m.status==='unique')return m;
  if(m.status==='multiple'){
    const chosen=await pickCandidateOverlay(track,m.candidates,targetPlatform);
    return chosen?{status:'unique',track:chosen}:{status:'cancelled'};
  }
  return m;
}
const likeTargets=new Map();
function isTrackLiked(t){
  if(!t||t.id==null)return false;
  if(trackOriginPlatform(t)===activePlatform())return liked.has(t.id);
  const id=likeTargets.get(activePlatform()+':'+localTrackKey(t));
  return id!=null&&liked.has(id);
}
async function likeTrack(t,addOnly=false,chosen=null){
  if(!t)return;
  const session=sessionGeneration;
  if(!chosen&&!addOnly&&supportsAccountSwitching){
    let slots;
    try{slots=await native('listAccounts');}catch{toast('读取账号失败，请重试');return;}
    if(session!==sessionGeneration)return;
    const choices=slots.filter(x=>!x.sessionExpired&&x.id);
    if(choices.length>1){
      menu('选择收藏账号',choices.map(row=>[
        platformShortName(row.platform)+' · '+(row.nickname||row.id)+(row.active?(isTrackLiked(t)?'（当前，取消喜欢）':'（当前）'):''),
        'heart',()=>{if(session===sessionGeneration)void likeTrack(t,false,row);}
      ]));
      return;
    }
    if(choices.length===1&&!choices[0].active)chosen=choices[0];
  }
  if(chosen&&!chosen.active){
    const platform=chosen.platform;
    const match=await resolveTrackForTargetPlatform(t,platform);
    if(session!==sessionGeneration||match.status==='cancelled')return;
    if(!match.track){
      toast(match.status==='noCopyright'?platformShortName(platform)+'暂无该歌曲版权':match.status==='error'?'匹配请求失败，请稍后重试':'未找到匹配歌曲');
      return;
    }
    try{
      await native('otherAccountPlaylistTracks',{platform,accountId:String(chosen.id),playlist:{favoriteTarget:true,dirid:201},tracks:[match.track],songIds:[match.track.id],add:true});
      if(session!==sessionGeneration)return;
      invalidateLibraryAfterWrite();
      toast('已收藏到'+platformShortName(platform)+' · '+(chosen.nickname||chosen.id));
      if(route.id===ALL_LIKED_PLAYLIST_ID||route.kind==='library')void render();
    }catch(error){toast((error.message||'收藏失败')+'，请检查登录态是否过期');}
    return;
  }
  return toggleCurrentLike(t,addOnly);
}
function invalidateLibraryAfterWrite(){
  otherAccountPlaylistsCache=null;
  allLikedGeneration++;
  allLikedCache=null;
  allLikedPending=null;
  tabViewCache.delete('library');
}
async function toggleCurrentLike(t,addOnly=false){
  const generation=sessionGeneration;
  if(!t)return;
  const target=isQQMode()?'qq':(isExtraMode()?extraAccount.platform:'netease');
  if(target==='netease'&&!loggedIn){openLogin();return;}
  let resolved=t;
  if(trackOriginPlatform(t)!==target){
    toast(`正在匹配${platformShortName(target)}音源…`);
    const m=await resolveTrackForTargetPlatform(t,target);
    if(m.status==='cancelled')return;
    if(m.status==='error'){toast('匹配请求失败，请稍后重试');return;}
    if(m.status==='noCopyright'){toast(`${platformShortName(target)}暂无《${t.name}》版权，无法收藏`);return;}
    if(m.status==='notFound'){toast(`${platformShortName(target)}未找到匹配歌曲，无法收藏`);return;}
    if(generation!==sessionGeneration||target!==activePlatform())return;
    resolved=m.track;
    likeTargets.set(target+':'+localTrackKey(t),resolved.id);
    if(addOnly&&liked.has(resolved.id))return;
    toast(`已匹配${platformShortName(target)}版本：${resolved.name}`);
  }
  if(target==='qq'){
    const like=!liked.has(resolved.id);
    try{await native('qqPlaylistSongs',{dirid:201,tid:0,songIds:[resolved.id],add:like});}
    catch(err){toast((err.message||'收藏失败')+'，请检查登录态是否过期');return;}
    if(generation!==sessionGeneration)return;
    if(like)liked.add(resolved.id);else liked.delete(resolved.id);
    invalidateLibraryAfterWrite();
    if(qqLibrary?.likedPlaylist?.id)cache.delete('qq-playlist-'+qqLibrary.likedPlaylist.id);
    toast(like?'已加入我喜欢的音乐':'已取消喜欢');
    syncCarFavorite(resolved.id,like);syncHeart(t);updateNowPlaying(true);
    return;
  }
  if(target!=='netease'){
    const likedPl=extraLibrary?.likedPlaylist;
    if(!likedPl){toast('当前平台暂无我喜欢歌单');return;}
    const like=!liked.has(resolved.id);
    try{await native('extraPlaylistTracks',{playlist:likedPl,tracks:[resolved],add:like});}
    catch(err){toast((err.message||'收藏失败')+'，请检查登录态是否过期');return;}
    if(generation!==sessionGeneration)return;
    if(like)liked.add(resolved.id);else liked.delete(resolved.id);
    invalidateLibraryAfterWrite();
    toast(like?'已加入我喜欢的音乐':'已取消喜欢');syncCarFavorite(resolved.id,like);syncHeart(t);updateNowPlaying(true);
    return;
  }
  const like=!liked.has(resolved.id);
  try{await api('/radio/like',{alg:'itembased',trackId:resolved.id,like:like,time:'3'});}catch(err){toast((err.message||'收藏失败')+'，请检查登录态是否过期');return}
  if(generation!==sessionGeneration)return;
  if(like)liked.add(resolved.id);else liked.delete(resolved.id);
    invalidateLibraryAfterWrite();
  toast(like?'已加入我喜欢的音乐':'已取消喜欢');syncCarFavorite(resolved.id,like);syncHeart(t);updateNowPlaying(true);
}
async function subscribe(kind,id,yes){
  if(isQQMode()){
    if(kind!=='playlist'){toast('QQ 音乐暂不支持该类型收藏');return;}
    await native('qqSubscribePlaylist',{id:String(id),subscribe:!!yes});
    toast(yes?'收藏成功':'已取消收藏');
    cache.clear();qqLibrary=null;await loadQQLibrary();
    return;
  }
  if(!loggedIn){openLogin();return;}
  await api(`/${kind}/${kind==='playlist'?(yes?'subscribe':'unsubscribe'):(yes?'sub':'unsub')}`,kind==='artist'?{artistId:id,artistIds:JSON.stringify([id])}:{id});
  toast(yes?'收藏成功':'已取消收藏');cache.clear();await loadAccount();
}
function detailMenu(){
  if(!detail)return;
  const d={...detail},own=d.kind==='playlist'&&isOwnPlaylist(d);
  if(d.kind==='localPlaylist'||d.isLocalPlaylist){openLocalPlaylistActions(d);return;}
  const items=[['播放全部','play',()=>{closeOverlay();play(listTracks);}],...playlistDeckActions(listTracks),['下载全部','download',()=>downloadAll(listTracks)]];
  if(!isQQMode()||d.kind==='playlist'){
    items.splice(1,0,['收藏','star',()=>subscribe(d.kind,d.id,true)],['取消收藏','star',()=>confirmAction('取消收藏','确认取消收藏此内容？',()=>subscribe(d.kind,d.id,false))]);
  }
  if(own){
    items.push(['编辑歌单','more',()=>{closeOverlay();openPlaylistDescriptionEditor(d);}]);
    const dirid=isQQMode()?qqPlaylistDirId(d):0;
    if(Number(d.specialType)!==5&&dirid!==201){
      items.push(['删除歌单','trash',()=>confirmAction('删除歌单','此操作将删除服务端歌单，确认继续？',async()=>{
        if(isExtraMode()){await native('extraDeletePlaylist',{playlist:d});extraLibrary=null;await loadExtraLibrary();}
        else if(isQQMode()){await native('qqDeletePlaylist',{dirid});qqLibrary=null;await loadQQLibrary();}
        else{await api('/playlist/remove',{ids:JSON.stringify([d.id])});await loadAccount();}
        cache.clear();closeOverlay(true);back();toast('歌单已删除');
      }),true]);
    }
  }
  menu(d.name,items);
}
function openAlbumForTrack(t){openTrackEntity(t,'album',t.album);}
function openTrackEntity(t,kind,item){
  const platform=t.platform||(t.mid||item?.mid?'qq':t.kugouHash?'kugou':t.qishuiTrackId?'qishui':t.spotifyTrackId?'spotify':t.appleMusicId?'applemusic':t.musicId?'bodian':'netease');
  const id=item?.mid||item?.id||(kind==='album'&&t.kugouAlbumId!=='0'?t.kugouAlbumId:'');
  const rawName=item?.name||(kind==='artist'?t.artist:'');
  const name=kind==='artist'&&!id&&platform==='bodian'?rawName.split('&')[0].trim():rawName;
  if(!id&&!name){toast('暂无对应资料');return;}
  closeOverlay(true);
  navigate({kind,id,mid:item?.mid,platform,name,by:t.artist,coverUrl:kind==='album'?t.cover:''});
}
async function loadEntity(r,platform){
  const album=r.kind==='album',key=album?'albums':'artists';
  if(platform==='netease')return api('/v1/'+r.kind+'/'+r.id);
  const qq=platform==='qq';
  let id=qq?r.mid:r.id,info={name:r.name,id,picUrl:r.coverUrl,artist:{name:r.by}};
  if(!id||id==='0'){
    if(!r.name)throw new Error('缺少'+(album?'专辑':'歌手')+'资料');
    const page=await native(qq?'qqSearch':'extraSearch',{platform,query:r.name,type:album?10:100,limit:30});
    const matches=((page.result||page)[key]||[]).filter(x=>x.name===r.name);
    info=matches.find(x=>r.id&&String(x.id)===String(r.id))||
      matches.find(x=>album&&r.by&&x.artist?.name===r.by)||(matches.length===1?matches[0]:null);
    id=qq?info?.mid:info?.id;
    if(!id)throw new Error('未匹配到唯一的'+(album?'专辑':'歌手'));
  }
  if(qq)return native(album?'qqAlbumDetail':'qqArtistDetail',{mid:String(id)});
  let tracks=await native('extraEntityTracks',{platform,kind:r.kind,id:String(id)});
  if(platform==='kugou'&&!album&&!tracks.length&&info.name){
    const results=await native('extraSearch',{platform,query:info.name,type:1,limit:50});
    tracks=(results.songs||[]).filter(song=>String(song.artists||song.artist||'').split(/[、&\/]/).some(name=>name.trim()===info.name));
  }
  return album?{album:info,songs:tracks}:{artist:info,hotSongs:tracks};
}
function openPlayerBeautifyMenu(){
  const items=[
    ['歌词显示 · '+Math.round(clampLyricScale(lyricStyle().lyricScale)*100)+'%','font',()=>openLyricSizePicker()],
  ];
  if(!prefs.appleMusicPlayer){
    items.push(['底部常用功能 · '+playerBottomActions().length+' 个','eq',()=>openPlayerBottomActionsSettings()]);
  }
  items.push(
    ['Apple Music 播放器','music',()=>{prefs.appleMusicPlayer=!prefs.appleMusicPlayer;savePrefs();applyTheme();if(overlayKind==='nowPlaying'){closeOverlay(true);openNowPlaying(showLyric);}toast(prefs.appleMusicPlayer?'已切换为 Apple Music 播放器':'已切换为默认播放器');},false,prefs.appleMusicPlayer?'check':null],
    ['背景流光','eq',()=>{prefs.artworkFlow=prefs.artworkFlow===false;savePrefs();refreshLandscapePalette();toast(prefs.artworkFlow?'背景流光已开启':'背景流光已关闭');},false,prefs.artworkFlow!==false?'check':null],
    ['播放时收起操控栏','down',()=>{prefs.hideTransport=!prefs.hideTransport;savePrefs();if(prefs.appleMusicPlayer){if(prefs.hideTransport){amControlsCollapsed=false;applyAmControlsCollapse();restartAmControlsIdleTimer();}else{registerAmControlsActivity();}}else{transportCollapsed=false;applyTransportCollapse();scheduleTransportIdle();}toast(prefs.hideTransport?'开启：歌词播放时自动收起操控栏':'关闭：操控栏常驻');},false,prefs.hideTransport?'check':null]
  );
  menu('美化',items);
}
function nowPlayingMenu(t,index){
  const curLrcSrc=getTrackLyricSource(t);
  const items=[[(isTrackLiked(t)?'取消喜欢':'喜欢'),'heart',()=>likeTrack(t)],['查看评论','chat',()=>{closeOverlay();openComments(t);}],['播放来源 · '+(playbackSourceLabels[playbackSourcesState.mode]||'自动（路径优先）'),'music',()=>openPlaybackSourcePicker()],['歌词来源 · '+lyricSourceLabel(curLrcSrc),'lyric',()=>openLyricSourcePicker(t)],[null],['美化','star',()=>openPlayerBeautifyMenu()],['下载','download',()=>downloadTrack(t)],['添加到歌单','plus',()=>addToPlaylist(t)],['播放模式 · '+playModeLabel(player.mode),playModeIcon(player.mode),()=>openPlayModePicker()],['音效','eq',()=>openEQ()],['睡眠定时','clock',()=>openSleep()],['DLNA','speakerHigh',()=>openDlnaOutput()],['专辑','album',()=>{openAlbumForTrack(t);}],['歌手','artist',()=>openTrackEntity(t,'artist',t.artists?.[0])]];
  if(route.kind==='downloads')items.push(['删除本地下载','trash',()=>confirmAction('删除下载','仅删除这首歌的本地下载文件。',async()=>{await native('deleteDownload',{id:t.id,platform:t.platform});downloaded.delete(String(t.id));closeOverlay(true);render();}),true]);
  if(route.kind==='localPlaylist'&&detail?.isLocalPlaylist)items.push(['从本地歌单移除','trash',()=>removeFromLocalPlaylistAction(t),true]);
  if(route.kind==='playlist'&&isOwnPlaylist(detail))items.push(['从歌单移除','trash',()=>confirmAction('移除歌曲','确认将这首歌从此歌单中移除？',async()=>{
    const pid=detail.id;
    if(isExtraMode()){
      await native('extraPlaylistTracks',{playlist:detail,tracks:[t],add:false});
      cache.delete('extra-playlist-'+activePlatform()+'-'+pid);
    }else if(isQQMode()){
      const dirid=qqPlaylistDirId(detail);
      if(!dirid)throw new Error('未获取到该歌单目录编号');
      await native('qqPlaylistSongs',{dirid,tid:Number(pid)||0,songIds:[t.id],add:false});
      if(dirid===201)liked.delete(t.id);
      cache.delete('qq-playlist-'+pid);
      try{localStorage.removeItem(`qqPlaylistCache:${qqAccount.uin||'0'}:${pid}`);}catch{}
    }else{
      await api('/playlist/manipulate/tracks',{op:'del',pid,trackIds:JSON.stringify([t.id]),imme:'true'});
      cache.delete('playlist-'+pid);
    }
    listTracks=listTracks.filter(x=>String(x.id)!==String(t.id));
    if(detail&&String(detail.id)===String(pid)){
      detail={...detail,trackCount:listTracks.length,tracks:listTracks};
      updatePlaylistPage(detail,listTracks);
    }
    closeOverlay(true);
    toast('已从歌单移除');
  }),true]);
  menu(t.name,items);
}
async function playNextTrack(t){
  let q=[...player.queue];
  if(player.fm||player.styleRadio){await control('radioInsert',{queue:[markCurrentOfficial(t)]});}
  else if(!q.length){await play([t]);}
  else{q.splice(player.index+1,0,markCurrentOfficial(t));await native('control',{action:'replaceQueue',queue:q,index:player.index});}
  toast('已添加到下一首播放');
  closeOverlay();
}
function removeDownloadAction(t){
  confirmAction('移除下载','仅删除这首歌的本地下载文件。',async()=>{
    await native('deleteDownload',{id:t.id,platform:t.platform});
    downloaded.delete(String(t.id));
    closeOverlay(true);
    render();
    toast('已移除下载');
  });
}
function isLikedPlaylistDetail(info=detail){
  if(!info)return false;
  if(isNeteaseLikedPlaylist(info)||isQQLikedPlaylist(info))return true;
  return !!(isExtraMode()&&extraLibrary?.likedPlaylist&&String(extraLibrary.likedPlaylist.id)===String(info.id));
}
function removeFromLocalPlaylistAction(t){
  if(!detail?.isLocalPlaylist)return;
  const pid=detail.id,key=localTrackKey(t);
  confirmAction('从歌单中删除','仅从「'+detail.name+'」移除《'+t.name+'》，保留本地下载。',()=>{
    const all=readLocalPlaylists(),lp=all.find(x=>x.id===pid);
    const index=lp?.tracks?.findIndex(x=>localTrackKey(x)===key)??-1;
    if(index<0){toast('歌曲已不在该歌单中');return;}
    lp.tracks.splice(index,1);
    lp.updatedAt=Date.now();
    if(!writeLocalPlaylists(all))return;
    if(route.kind==='localPlaylist'&&route.id===pid)render();
    toast('已从歌单移除');
  });
}
function removeFromOwnPlaylistAction(t){
  confirmAction('从歌单中删除','确认将这首歌从此歌单中删除？',async()=>{
    const pid=detail.id;
    if(isExtraMode()){
      await native('extraPlaylistTracks',{playlist:detail,tracks:[t],add:false});
      cache.delete('extra-playlist-'+activePlatform()+'-'+pid);
    }else if(isQQMode()){
      const dirid=qqPlaylistDirId(detail);
      if(!dirid)throw new Error('未获取到该歌单目录编号');
      await native('qqPlaylistSongs',{dirid,tid:Number(pid)||0,songIds:[t.id],add:false});
      if(dirid===201)liked.delete(t.id);
      cache.delete('qq-playlist-'+pid);
      try{localStorage.removeItem(`qqPlaylistCache:${qqAccount.uin||'0'}:${pid}`);}catch{}
    }else{
      await api('/playlist/manipulate/tracks',{op:'del',pid,trackIds:JSON.stringify([t.id]),imme:'true'});
      cache.delete('playlist-'+pid);
    }
    listTracks=listTracks.filter(x=>String(x.id)!==String(t.id));
    if(detail&&String(detail.id)===String(pid)){
      detail={...detail,trackCount:listTracks.length,tracks:listTracks};
      updatePlaylistPage(detail,listTracks);
    }
    closeOverlay(true);
    toast('已从歌单移除');
  });
}
function playlistRemovalEntries(t){
  if(route.kind==='localPlaylist'&&detail?.isLocalPlaylist)return [['从歌单中删除',()=>removeFromLocalPlaylistAction(t),true]];
  if(route.kind==='playlist'&&isOwnPlaylist(detail)&&!isLikedPlaylistDetail(detail))return [['从歌单中删除',()=>removeFromOwnPlaylistAction(t),true]];
  return [];
}
function trackHasAlbumLink(t){
  const a=t.album;
  if(!a)return false;
  return !!((a.id&&Number(a.id)>0)||a.mid||(t.kugouAlbumId&&String(t.kugouAlbumId)!=='0'));
}
function trackMenuArtists(t,limit=3,byName=false){
  const raw=[t.artists,t.ar];
  for(const list of raw){
    if(!Array.isArray(list))continue;
    const artists=list.filter(a=>a&&typeof a==='object'&&a.name&&(byName||Number(a.id)>0||a.mid));
    if(artists.length)return artists.slice(0,limit);
  }
  return [];
}
function trackMetaTrigger(){
  return `role="button" aria-haspopup="menu" tabindex="0" ${bind(ev=>{
    if(performance.now()<npSwipeSuppressUntil)return;
    openTrackMetaMenu(player.queue[player.index],ev.target.closest('.np-meta-trigger'));
  })}`;
}
document.addEventListener('keydown',ev=>{
  if((ev.key==='Enter'||ev.key===' ')&&ev.target.matches?.('.np-meta-trigger')){
    ev.preventDefault();
    if(!ev.repeat)ev.target.click();
  }
});
function resolvedTrackArtists(t){
  if(!t)return [];
  // QQ 和扩展平台可以按名称解析，网易云详情必须有有效 ID。
  const byName=t.platform?t.platform!=='netease':!!(t.mid||t.kugouHash||t.qishuiTrackId||t.musicId);
  const rawList=trackMenuArtists(t,Infinity,byName);
  const out=[],seen=new Set();
  const push=(artist)=>{
    const name=String(artist?.name||'').trim();
    if(!name)return;
    if(byName&&/[、&\/]/.test(name)){
      for(const part of name.split(/[、&\/]+/).map(s=>s.trim()).filter(Boolean)){
        if(!seen.has(part)){seen.add(part);out.push({name:part});}
      }
      return;
    }
    const key=String(artist.mid||artist.id||name);
    if(!seen.has(key)){seen.add(key);out.push({...artist,name});}
  };
  for(const artist of rawList)push(artist);
  if(byName&&!out.length){
    for(const name of String(t.artist||'').split(/[、&\/]+/).map(s=>s.trim()).filter(Boolean)){
      if(!seen.has(name)){seen.add(name);out.push({name});}
    }
  }
  return out;
}
function openTrackArtistsMenu(t,artists){
  if(!t||!artists?.length)return;
  const rows=artists.map(artist=>button(icon('search')+'<span>'+e(artist.name)+'</span>',()=>{
    closePopover();
    openTrackEntity(t,'artist',artist);
  },'menu-action')).join('');
  openPopover('前往歌手',rows);
}
function openTrackMetaMenu(t,anchor){
  if(!t)return;
  const byName=t.platform?t.platform!=='netease':!!(t.mid||t.kugouHash||t.qishuiTrackId||t.musicId);
  const artists=resolvedTrackArtists(t);
  const albumName=String(t.album?.name||'').trim();
  const hasAlbum=albumName&&(byName||trackHasAlbumLink(t));
  if(!artists.length&&!hasAlbum)return;
  let rows=artists.map(artist=>button(icon('search')+'<span>'+e(artist.name)+'</span>',()=>{
    closePopover();
    openTrackEntity(t,'artist',artist);
  },'menu-action')).join('');
  if(hasAlbum){
    if(artists.length)rows+='<hr class="np-source-divider"><div class="popover-head">前往专辑</div>';
    rows+=button(icon('album')+'<span>'+e(albumName)+'</span>',()=>{
      closePopover();
      openAlbumForTrack(t);
    },'menu-action');
  }
  openPopover(artists.length?'前往歌手':'前往专辑',rows,anchor);
}
function openIosContextMenu(groups,label){
  let host=document.getElementById('pop-layer');
  if(!host){host=document.createElement('div');host.id='pop-layer';document.body.append(host);}
  const rows=groups.filter(group=>group&&group.length).map((group,gi)=>`${gi?'<hr class="context-menu-divider">':''}${group.map(([text,fn,danger,submenu])=>button(`<span>${e(text)}</span>${submenu?icon('chevron','chevron'):''}`,()=>{closePopover();fn();},`menu-action ${danger?'danger':''}`)).join('')}`).join('');
  host.innerHTML=`<div class="scrim popover-scrim context-menu-scrim" ${bind(()=>closePopover())}></div><div class="popover context-menu" role="menu" aria-label="${e(label||'歌曲操作')}">${rows}</div>`;
  const card=host.querySelector('.context-menu');
  if(card){
    const box=card.getBoundingClientRect();
    const safeTop=parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--safe-top'))||0;
    const minTop=Math.max(16,safeTop+12);
    const maxTop=Math.max(minTop,innerHeight-box.height-minTop);
    card.style.top=`${Math.round(Math.max(minTop,Math.min(maxTop,innerHeight*.385-box.height/2)))}px`;
  }
}
function trackMenu(t,index,playSong){
  const playNow=playSong||(()=>play([t],0));
  const isDownloaded=route.kind==='downloads'||downloaded.has(String(t.id));
  const groups=[];
  groups.push([
    ['播放',playNow],
    ...(player.dual?orderedDecks().map((d,i)=>['使用'+(i?'副':'主')+'播放器播放',async()=>{if(await selectDeck(d.deck))await playNow();}]):[]),
    isDownloaded?['移除下载',()=>removeDownloadAction(t),true]:['下载',()=>downloadTrack(t)],
    ['下一首播放',()=>playNextTrack(t)],
    ['相似风格漫游',()=>startStyleRadio(t)],
  ]);
  groups.push([
    ...(t.allLiked?[]:[[isTrackLiked(t)?'从「我喜欢」中移除':'添加到「我喜欢」',()=>likeTrack(t)]]),
    ['收藏到歌单…',()=>addToPlaylist(t)],
    ...(!selecting && listTracks[index]===t && $('#page .playlist-tracks') ? [['编辑歌单',()=>setSelecting(true)]] : []),
    ...playlistRemovalEntries(t),
  ]);

  const navigation=[];
  if(trackHasAlbumLink(t))navigation.push(['查看专辑',()=>openAlbumForTrack(t)]);
  const artists=resolvedTrackArtists(t);
  if(artists.length===1)navigation.push([`查看歌手：${artists[0].name}`,()=>openTrackEntity(t,'artist',artists[0])]);
  else if(artists.length>1)navigation.push(['查看歌手',()=>openTrackArtistsMenu(t,artists),false,true]);
  if(navigation.length)groups.push(navigation);

  openIosContextMenu(groups,t.name);
}
function addPickedToPlaylist(tracks){
  if(!tracks.length){toast('先选几首');return;}
  showPlaylistPicker(tracks,true);
}
function addToPlaylist(track){showPlaylistPicker([track]);}
function showPlaylistPicker(tracks,batch=false){
  const isExtra=isExtraMode(),isQQ=isQQMode();
  const isLoggedAccount=loggedIn||isQQ||isExtra;
  const owner=isExtra?extraOwnerId():(isQQ?qqAccount.uin:accountOwner()),session=sessionGeneration;
  const localLists=readLocalPlaylists();
  const localRows=localLists.map(lp=>{
    const cov=localCover(lp);
    return button(`${cov?cover(cov,'playlist-thumb'):`<span class="playlist-thumb-placeholder">${icon('music')}</span>`}<span class="list-label"><strong>${e(lp.name)}</strong><small>本地聚合 · ${(lp.tracks||[]).length} 首</small></span>`,()=>saveLocal(lp),'list-row pick-playlist');
  }).join('');
  const showLiked=prefs.showLikedInCreated===true;
  const own=isLoggedAccount?(isExtra
    ?(showLiked&&extraLibrary?.likedPlaylist?[extraLibrary.likedPlaylist]:[]).concat(extraLibrary?.created||[])
    :isQQ
    ?(showLiked&&qqLibrary?.likedPlaylist?[qqLibrary.likedPlaylist]:[]).concat(qqLibrary?.createdPlaylists||[])
    :playlists.filter(p=>Number(p.creator?.userId)===owner&&(showLiked||(p.specialType!==5&&p.id!==playlists[0]?.id)))):[];
  const cloudRows=own.map(p=>button(
    `${cover(p.coverImgUrl||p.coverUrl||(isExtra?extraDefaultCoverDataURL():''),'playlist-thumb')}<span class="list-label"><strong>${e(p.name)}</strong><small>${p.trackCount||0} 首</small></span>`,
    ()=>save(p),'list-row pick-playlist')).join('');
  const showOther=prefs.libraryShowsOtherAccountsPlaylists===true&&isLoggedAccount;
  const buildOtherRows=list=>(list||[]).map(p=>`<button type="button" class="list-row pick-playlist" data-other-idx="${e(p.platform+':'+p.accountId+':'+p.playlistId)}">${cover(p.coverUrl||'','playlist-thumb')}<span class="list-label"><strong>${e(p.name)}</strong><small>${p.trackCount||0} 首 · ${e(platformFullName(p.platform))}</small></span></button>`).join('');
  const initialOtherList=showOther?(otherAccountPlaylistsCache?.list||[]):[];
  const otherRows=buildOtherRows(initialOtherList);
  const otherSection=showOther?`<div class="group-label" id="picker-other-label">其他平台创建的歌单</div><div id="picker-other-list">${otherRows||(otherAccountPlaylistsCache?'<p class="other-accounts-empty">暂无其他平台创建的歌单</p>':'<p class="other-accounts-empty">读取其他平台歌单…</p>')}</div>`:'';
  const listHTML=(localRows?`<div class="group-label">本地聚合歌单</div>${localRows}`:'')
    +(cloudRows?`<div class="group-label">创建的歌单</div>${cloudRows}`:'')
    +otherSection
    +((!localRows&&!cloudRows&&!showOther)?empty('还没有歌单','可在下方创建并添加歌曲','music'):'');
  showOverlay('playlistPicker',`<div class="playlist-picker-list">${listHTML}</div>
    <label class="list-row"><span>创建为本地聚合歌单（全平台通用）</span><input class="toggle" id="picker-local-toggle" type="checkbox" ${!isLoggedAccount?'checked disabled':''}></label>
    <form class="playlist-picker-create">
      <input class="search-input" name="name" type="text" maxlength="100" placeholder="新建歌单" aria-label="新建歌单名称">
      <button class="accent" type="submit" disabled>创建并收藏</button>
      <p class="status-error" role="status" hidden></p>
    </form>`,{title:batch?`添加到歌单（${tracks.length} 首）`:'添加到歌单'});
  const form=$('.playlist-picker-create'), field=form.elements.name, submit=form.querySelector('button');
  const localToggle=$('#picker-local-toggle');
  const status=form.querySelector('[role=status]');
  const allChoices=()=>[...$('.playlist-picker-list').querySelectorAll('button')];
  let busy=false,created=null;
  const sameAccount=()=>session===sessionGeneration&&(isExtra?(isExtraMode()&&extraOwnerId()===owner):isQQ?(isQQMode()&&qqAccount.uin===owner):(owner===accountOwner()));
  const pickerSession=sessionGeneration;
  const active=()=>pickerSession===sessionGeneration&&overlayKind==='playlistPicker'&&form.isConnected;
  function wireOtherRows(list){
    const box=$('#picker-other-list');if(!box)return;
    const map=new Map((list||[]).map(p=>[`${p.platform}:${p.accountId}:${p.playlistId}`,p]));
    box.querySelectorAll('[data-other-idx]').forEach(btn=>btn.addEventListener('click',()=>{
      const p=map.get(btn.dataset.otherIdx);
      if(!p)return;
      void save({id:p.playlistId,rawId:p.playlistId,dirid:Number(p.dirid||0),name:p.name,platform:p.platform,accountId:p.accountId,isOtherAccount:true});
    }));
  }
  wireOtherRows(initialOtherList);
  if(showOther&&!otherAccountPlaylistsCache){
    void loadOtherAccountPlaylists().then(list=>{
      if(!active()||!sameAccount())return;
      const box=$('#picker-other-list');if(!box)return;
      box.innerHTML=buildOtherRows(list)||'<p class="other-accounts-empty">暂无其他平台创建的歌单</p>';
      armCovers(box);
      wireOtherRows(list);
      update();
    });
  }
  function saveLocal(lp,createdNow=false){
    if(!lp)return;
    const added=createdNow?lp.tracks.length:addTracksToLocalPlaylist(lp.id,tracks);
    if(added===false)return;
    toast(!added?'歌曲已在歌单中':batch?`已添加 ${added} 首到「${lp.name}」`:`已收藏到「${lp.name}」`);
    if(batch)setSelecting(false);
    closeOverlay(batch);
    if(route.kind==='library'||route.kind==='localPlaylists'||(route.kind==='localPlaylist'&&route.id===lp.id))render();
  }
  function update(){
    field.disabled=busy||created!==null;
    submit.disabled=busy||(!created&&!field.value.trim());
    for(const choice of allChoices())choice.disabled=busy;
  }
  field.addEventListener('input',update);
  form.addEventListener('submit',ev=>{ev.preventDefault();if(localToggle?.checked){const lp=createLocalPlaylist(field.value.trim(),tracks);saveLocal(lp,true);return;}void save(null);});
  async function save(target){
    if(busy||!active()||(!target&&!created&&!field.value.trim()))return;
    if(!isLoggedAccount){openLogin();return;}
    busy=true;status.hidden=true;update();
    try{
      const targetPlat=target?.isOtherAccount?target.platform:(isExtra?extraAccount.platform:(isQQ?'qq':'netease'));
      const resolvedTracks=[],skipped=[];
      for(const t of tracks){
        if(trackOriginPlatform(t)===targetPlat){resolvedTracks.push(t);continue;}
        const m=await resolveTrackForTargetPlatform(t,targetPlat);
        if(!active())return;
        if(m.status==='cancelled')return;
        if(m.status==='error'){toast('匹配请求失败，请稍后重试');return;}
        if(m.status==='unique'){resolvedTracks.push(m.track);continue;}
        skipped.push(m.status==='noCopyright'?`《${t.name}》在${platformShortName(targetPlat)}暂无版权`:`《${t.name}》在${platformShortName(targetPlat)}未找到`);
      }
      if(!resolvedTracks.length)throw new Error(skipped[0]||'目标平台无法添加所选歌曲');
      const resolvedIds=resolvedTracks.map(x=>x.id),resolvedIdJson=JSON.stringify(resolvedIds);
      if(!target&&!created){
        const name=field.value.trim();
        if(isExtra){
          const result=await native('extraCreatePlaylist',{name,isPrivate:false});
          const pid=String(result?.id||'');
          if(!pid)throw new Error('服务端未返回新歌单编号，请先到「我的」确认');
          created={id:pid,rawId:pid,name};
        }else if(isQQ){
          const result=await native('qqCreatePlaylist',{name});
          const dirid=Number(result?.dirid||0);
          if(!dirid)throw new Error('服务端未返回新歌单编号，请先到「我的」确认');
          created={id:String(result.id||dirid),dirid,name};
        }else{
          const result=await api('/playlist/create',{name,privacy:0,type:'NORMAL'});
          const id=Number(result?.id??result?.playlist?.id);
          if(!Number.isSafeInteger(id)||id<=0)throw new Error('服务端未返回新歌单编号，请先到「我的」确认');
          created={id,name};
        }
      }
      if(!active())return;
      const playlist=target||created;
      if(playlist.isOtherAccount){
        try{
          await native('otherAccountPlaylistTracks',{platform:playlist.platform,accountId:playlist.accountId,playlist,tracks:resolvedTracks,songIds:resolvedIds,add:true});
        }catch(err){
          if(String(err?.message||'').includes('未识别的操作'))throw new Error('请重新安装最新安装包以支持直接写入其他平台歌单');
          throw err;
        }
        invalidateOtherAccountPlaylists();
        cache.delete((playlist.platform==='qq'?'qq-playlist-':'extra-playlist-'+playlist.platform+'-')+playlist.id);
        cache.delete('playlist-'+playlist.id);
      }else if(isExtra){
        await native('extraPlaylistTracks',{playlist,tracks:resolvedTracks,add:true});
        cache.delete('extra-playlist-'+activePlatform()+'-'+playlist.id);
      }else if(isQQ){
        const dirid=qqPlaylistDirId(playlist);
        const tid=Number(playlist.id)||0;
        if(!dirid&&!tid)throw new Error('未获取到该歌单目录编号');
        await native('qqPlaylistSongs',{dirid:dirid||0,tid,songIds:resolvedIds,add:true});
        if(dirid===201)resolvedIds.forEach(sid=>liked.add(sid));
        cache.delete('qq-playlist-'+playlist.id);
      }else{
        await api('/playlist/manipulate/tracks',{op:'add',pid:playlist.id,trackIds:resolvedIdJson,imme:'true'});
        cache.delete('playlist-'+playlist.id);
      }
      if(!sameAccount())return;
      invalidateLibraryAfterWrite();
      const suffix='playlist-'+playlist.id;
      for(const key of cache.keys())if(String(key).endsWith(suffix))cache.delete(key);
      if(!playlist.isOtherAccount){
        if(isQQ)localStorage.removeItem('qqPlaylistCache:'+(qqAccount.uin||'0')+':'+playlist.id);
        if(isExtra)localStorage.removeItem('extraPlaylistCache:'+activePlatform()+':'+(extraOwnerId()||'0')+':'+playlist.id);
      }
      if(active()){
        toast(skipped.length?`已添加 ${resolvedTracks.length} 首（${skipped[0]}）`:(batch?`已添加 ${resolvedTracks.length} 首到「${playlist.name}」`:'已添加到歌单'));
        if(batch)setSelecting(false);
        closeOverlay(batch);
        if(batch||route.kind==='playlist'&&String(route.id)===String(playlist.id))render();
      }
      if(playlist.isOtherAccount){if(route.kind==='library')render();}
      else if(isExtra){extraLibrary=null;void loadExtraLibrary().then(()=>{if(sameAccount()&&route.kind==='library')render();}).catch(()=>{});}
      else if(isQQ){qqLibrary=null;void loadQQLibrary().then(()=>{if(sameAccount()&&route.kind==='library')render();}).catch(()=>{});}
      else void loadAccount().then(()=>{if(sameAccount()&&route.kind==='library')render();}).catch(()=>{});
    }catch(err){
      if(active()){
        status.hidden=false;
        status.textContent=(!target&&created?`歌单已创建，添加失败：${err.message}。可重试添加。`:(err.message||'加入歌单失败'))+'，请检查登录态是否过期';
        if(!target&&created)submit.textContent='重试添加';
      }
    }finally{
      busy=false;
      if(active())update();
    }
  }
}
function sizeText(bytes){if(!bytes)return '0 KB';if(bytes>=1024*1024*1024)return (bytes/1024/1024/1024).toFixed(2)+' GB';if(bytes>=1024*1024)return (bytes/1024/1024).toFixed(1)+' MB';return Math.max(1,Math.round(bytes/1024))+' KB';}
function findTrackMeta(id){
  const cur=player.queue[player.index];
  if(cur&&cur.id===id)return cur;
  return player.queue.find(t=>t&&t.id===id)||listTracks.find(t=>t&&t.id===id)||null;
}
function lyricCacheKey(id,meta){
  const t=meta||findTrackMeta(id);
  return (t&&(t.platform==='qq'||t.mid))?('qq-'+t.mid):String(id);
}
const LYRIC_SOURCES=[['auto','自动（默认）'],['netease','网易云音乐'],['qq','QQ 音乐'],['kugou','酷狗音乐'],['bodian','波点音乐'],['spotify','Spotify'],['applemusic','Apple Music'],['lrclib','LRCLIB']];
const TRACK_LYRIC_SOURCES_KEY='trackLyricSources.v2';
function trackLyricSourceKey(t){
  if(!t)return '';
  const p=t.platform||(t.mid?'qq':t.kugouHash?'kugou':t.qishuiTrackId?'qishui':t.spotifyTrackId?'spotify':t.appleMusicId?'applemusic':t.musicId?'bodian':'netease');
  const uid=p==='qq'?(t.mid||t.id):p==='kugou'?(t.kugouHash||t.id):p==='qishui'?(t.qishuiTrackId||t.id):p==='spotify'?(t.spotifyTrackId||t.id):p==='applemusic'?(t.appleMusicCatalogId||t.appleMusicId||t.id):p==='bodian'?(t.musicId||t.id):t.id;
  const s=String(uid||'').trim();
  if(!s||s==='0')return '';
  return `${p}:${s}`;
}
function isRadioLyricTrack(t){
  const tk=trackLyricSourceKey(t);
  return !!(player.fm&&!player.radioInserted&&tk&&tk===trackLyricSourceKey(player.queue[player.index]));
}
function getTrackLyricSource(t){
  const key=trackLyricSourceKey(t);
  if(!key||isRadioLyricTrack(t))return 'auto';
  const map=read(TRACK_LYRIC_SOURCES_KEY,{});
  return map[key]||'auto';
}
function setTrackLyricSource(t,src){
  const key=trackLyricSourceKey(t);
  if(!key)return;
  const map=read(TRACK_LYRIC_SOURCES_KEY,{});
  if(!src||src==='auto')delete map[key];
  else map[key]=src;
  write(TRACK_LYRIC_SOURCES_KEY,map);
}
function lyricSourceLabel(src){
  const found=LYRIC_SOURCES.find(x=>x[0]===src);
  return found?found[1]:'自动（默认）';
}
// 「歌词显示」：一条无级拖动条 + 自定义字体 + 回到默认。倍率写成 CSS 变量 --lyric-scale，
// 歌词行按字号重新排版（不是整体缩放），长句自动折行，不溢出屏幕。
function openLyricSizePicker(){
  const pct=()=>Math.round(clampLyricScale(lyricStyle().lyricScale)*100);
  const fontName=()=>lyricStyle().lyricFontName||'系统字体';
  const panel=openPlayPanel('lyricsize','歌词显示',
    `<div class="lyric-size-preview"><p id="lyric-size-sample">我遇见谁 会有怎样的对白</p></div>`+
    `<div class="lyric-size-row"><span class="s">A</span><input id="lyric-size-slider" type="range" min="70" max="160" step="1" value="${pct()}" aria-label="歌词显示"><span class="l">A</span></div>`+
    `<div class="lyric-size-foot"><span id="lyric-size-pct">${pct()}%</span><button class="lyric-size-reset" id="lyric-size-reset">恢复默认</button></div>`+
    `<div class="lyric-font-row lyric-align-row"><span>歌词对齐</span><span class="lyric-align-seg" id="lyric-page-align">${LYRIC_PAGE_ALIGNS.map(([id,name])=>`<button data-align="${id}" class="${lyricPageAlign()===id?'active':''}">${name}</button>`).join('')}</span></div>`+
    `<div class="group lyric-font-group"><label class="lyric-font-row lyric-flow-row"><span>歌词对应时间</span><input type="checkbox" class="toggle" id="lyric-time-line-toggle" aria-label="歌词对应时间"${prefs.showLyricsTimeLine===true?' checked':''}></label><label class="lyric-font-row lyric-flow-row"><span>歌词转为简体</span><input type="checkbox" class="toggle" id="lyric-simplified-toggle" aria-label="歌词转为简体"${prefs.lyricsSimplified!==false?' checked':''}></label></div>`+
    `<div class="group lyric-font-group"><label class="lyric-font-row lyric-flow-row"><span>使用自定义配色</span><input type="checkbox" class="toggle" id="player-custom-ink" aria-label="使用自定义配色"></label><div id="player-custom-options"><button class="lyric-font-row lyric-color-row" id="lyric-color-open"><span>歌词颜色</span><span class="lyric-font-name"><i class="lyric-color-dot" id="lyric-color-dot"></i><span id="lyric-color-text">跟随系统</span></span></button>`+
    `<label class="lyric-font-row lyric-flow-row"><span>流光字体</span><input type="checkbox" class="toggle" id="lyric-flow-toggle" aria-label="流光字体"${lyricStyle().lyricFlow?' checked':''}></label>`+
    `<div class="lyric-flow-colors"${lyricStyle().lyricFlow?'':' hidden'}>`+
      `<button class="lyric-font-row lyric-color-row" id="lyric-flow-from"><span>起始颜色</span><span class="lyric-font-name"><i class="lyric-color-dot" id="lyric-flow-from-dot"></i><span id="lyric-flow-from-text"></span></span></button>`+
      `<button class="lyric-font-row lyric-color-row" id="lyric-flow-to"><span>末尾颜色</span><span class="lyric-font-name"><i class="lyric-color-dot" id="lyric-flow-to-dot"></i><span id="lyric-flow-to-text"></span></span></button>`+
    `</div>`+
    `</div><div class="lyric-font-row"><span>歌词字体</span><span class="lyric-font-name" id="lyric-font-name">${e(fontName())}</span></div>`+
    `<button class="lyric-font-action" id="lyric-font-import">导入字体文件（.ttf / .otf）</button>`+
    `<button class="lyric-font-action" id="lyric-font-reset" ${lyricStyle().lyricFontName?'':'disabled'}>恢复系统字体</button>`+
    `<p class="group-note">字体只作用于歌词与翻译行，界面其它地方保持系统字体。</p></div>`);
  panel.querySelector('.play-panel')?.classList.add('lyricsize-panel');
  const slider=panel.querySelector('#lyric-size-slider');
  const label=panel.querySelector('#lyric-size-pct');
  const reset=panel.querySelector('#lyric-size-reset');
  const sync=()=>{label.textContent=pct()+'%';reset.disabled=pct()===100;};
  slider.addEventListener('input',()=>{lyricStyle().lyricScale=clampLyricScale(Number(slider.value)/100);applyLyricScale();sync();});
  slider.addEventListener('change',()=>savePrefs());
  reset.addEventListener('click',()=>{slider.value=100;setLyricScale(1);sync();});
  const timeLineToggle=panel.querySelector('#lyric-time-line-toggle');
  if(timeLineToggle)timeLineToggle.addEventListener('change',()=>{
    prefs.showLyricsTimeLine=timeLineToggle.checked;
    savePrefs();
    if(!prefs.showLyricsTimeLine)hideLyricScrubGuide();
  });
  const simplifiedToggle=panel.querySelector('#lyric-simplified-toggle');
  if(simplifiedToggle)simplifiedToggle.addEventListener('change',()=>{
    prefs.lyricsSimplified=simplifiedToggle.checked;
    savePrefs();
    if(lyricID)void loadLyrics(lyricID,true);
  });
  const alignSeg=panel.querySelector('#lyric-page-align');
  alignSeg.addEventListener('click',event=>{
    const btn=event.target.closest('button[data-align]');
    if(!btn)return;
    lyricStyle().lyricPageAlign=btn.dataset.align;
    applyLyricPageAlign();
    savePrefs();
    alignSeg.querySelectorAll('button[data-align]').forEach(b=>b.classList.toggle('active',b===btn));
  });
  const fontLabel=panel.querySelector('#lyric-font-name');
  const fontReset=panel.querySelector('#lyric-font-reset');
  const syncFont=()=>{fontLabel.textContent=fontName();fontReset.disabled=!lyricStyle().lyricFontName;};
  const fontImport=panel.querySelector('#lyric-font-import');
  fontImport.addEventListener('click',async()=>{
    const apple=!!prefs.appleMusicPlayer,profile=lyricStyle();
    fontImport.disabled=fontReset.disabled=true;
    let picked;
    try{
      picked=await native('pickLyricFont',{appleMusic:apple});
      if(!picked?.name)return;
      // 旧调试包的选择器只回文件名，新版在验证通过前不会覆盖字体文件。
      const data=picked.token?picked.data:(await native('lyricFontLoad',{appleMusic:apple})).data;
      const face=await decodeLyricFont(apple,data);
      if(picked.token)await native('finishLyricFont',{token:picked.token,commit:true});
      dropLyricFont(apple);
      lyricFaces.set(apple,Promise.resolve(face));
      profile.lyricFontName=picked.name;
      savePrefs();
      toast('歌词字体已更新：'+picked.name);
    }catch(error){
      if(picked?.token)await native('finishLyricFont',{token:picked.token,commit:false}).catch(()=>{});
      errorToast(error);
    }finally{fontImport.disabled=false;syncFont();}
  });
  fontReset.addEventListener('click',async()=>{
    const apple=!!prefs.appleMusicPlayer,profile=lyricStyle();
    fontImport.disabled=fontReset.disabled=true;
    try{
      const result=await native('lyricFontClear',{appleMusic:apple});
      if(!result.cleared)throw new Error('无法清除歌词字体');
      profile.lyricFontName='';
      dropLyricFont(apple);
      savePrefs();
    }catch(error){errorToast(error);}
    finally{fontImport.disabled=false;syncFont();}
  });
  sync();
  syncFont();
  const custom=panel.querySelector('#player-custom-ink');
  const options=panel.querySelector('#player-custom-options');
  custom.checked=!!lyricStyle().playerCustomInkV1;
  options.hidden=!custom.checked;
  custom.addEventListener('change',()=>{
    lyricStyle().playerCustomInkV1=custom.checked;
    options.hidden=!custom.checked;
    savePrefs();applyLyricColor();
  });
  const syncColor=()=>{
    const hex=lyricInkHex(),rgba=hexToRgba(hex);
    const dot=panel.querySelector('#lyric-color-dot'),text=panel.querySelector('#lyric-color-text');
    if(rgba){dot.style.background=rgbaCss(rgba[0],rgba[1],rgba[2],rgba[3]);text.textContent=hex.toUpperCase();}
    else{dot.style.background='';text.textContent='跟随系统';}
  };
  panel.querySelector('#lyric-color-open').addEventListener('click',()=>openLyricColorPicker('ink'));
  const flowToggle=panel.querySelector('#lyric-flow-toggle');
  const flowBox=panel.querySelector('.lyric-flow-colors');
  const syncFlow=()=>{
    const from=(lyricStyle().lyricFlowFrom||LYRIC_FLOW_FROM).toUpperCase();
    const to=(lyricStyle().lyricFlowTo||LYRIC_FLOW_TO).toUpperCase();
    if(flowBox)flowBox.hidden=!lyricStyle().lyricFlow;
    const dotA=panel.querySelector('#lyric-flow-from-dot'),dotB=panel.querySelector('#lyric-flow-to-dot');
    if(dotA)dotA.style.background=from;
    if(dotB)dotB.style.background=to;
    const txtA=panel.querySelector('#lyric-flow-from-text'),txtB=panel.querySelector('#lyric-flow-to-text');
    if(txtA)txtA.textContent=from;
    if(txtB)txtB.textContent=to;
  };
  syncFlow();
  flowToggle?.addEventListener('change',()=>{
    lyricStyle().lyricFlow=flowToggle.checked;savePrefs();syncFlow();applyLyricColor();
  });
  panel.querySelector('#lyric-flow-from')?.addEventListener('click',()=>openLyricColorPicker('from'));
  panel.querySelector('#lyric-flow-to')?.addEventListener('click',()=>openLyricColorPicker('to'));
  syncColor();
}

// 「歌词颜色」调色盘：亮/深各存一份，确认才写回。和 iOS 那套字段一一对应。
function openLyricColorPicker(target='ink'){
  const dark=document.documentElement.dataset.theme==='dark';
  const readHex=()=>target==='from'?(lyricStyle().lyricFlowFrom||''):target==='to'?(lyricStyle().lyricFlowTo||''):(lyricStyle().lyricColor||'');
  const writeHex=hex=>{if(target==='from')lyricStyle().lyricFlowFrom=hex;else if(target==='to')lyricStyle().lyricFlowTo=hex;else lyricStyle().lyricColor=hex;};
  const seed=()=>{const hex=readHex();const rgba=hexToRgba(hex)||(dark?[0.96,0.96,0.96,1]:[0.08,0.08,0.08,1]);const [h,s,v]=rgbToHsv(rgba[0],rgba[1],rgba[2]);return {h,s,v,a:rgba[3],hex:rgbaToHex(rgba[0],rgba[1],rgba[2],rgba[3])};};
  let st=seed();
  const swatches=['#FFFFFF','#F7CBD5','#EF5DA8','#5B2E9B','#EF4B4B','#E8EEFB','#F6DCA8','#3FB8C4','#9B3FA8','#F08A2E','#CDEFD6','#2F80ED','#111111','#2D51C4','#F5C543','#E7D3F5','#6C4BE0','#6B6B6B','#2E7D32','#63C463'];
  const presets=[['紫色','#6C4BE0'],['iMessage 蓝','#2F80ED'],['短信绿','#34C759'],['黑色','#111111'],['白色','#FFFFFF'],['透明','#FFFFFF00']];
  const html=
    `<div class="lc-hex"><label>Hex<input id="lc-hex" spellcheck="false" autocapitalize="characters" aria-label="十六进制颜色"></label><i class="lc-dot" id="lc-dot"></i></div>`+
    `<div class="lc-board"><div class="lc-sv" id="lc-sv"><i class="lc-knob" id="lc-knob"></i></div><div class="lc-hue" id="lc-hue"><i class="lc-hue-knob" id="lc-hue-knob"></i></div></div>`+
    `<div class="lc-channels">${['R','G','B','A'].map(k=>`<label class="lc-ch"><span>${k}</span><input type="range" min="0" max="255" data-ch="${k}" aria-label="${k}"><b data-val="${k}">0</b></label>`).join('')}</div>`+
    `<div class="lc-current"><i class="lc-dot" id="lc-current-dot"></i><span>当前颜色</span><b id="lc-current-hex">#FFFFFF</b></div>`+
    `<p class="lc-title">调色盘</p><div class="lc-swatches">${swatches.map(hex=>`<button class="lc-swatch" data-hex="${hex}" style="background:${hex}" aria-label="${hex}"></button>`).join('')}</div>`+
    `<p class="lc-title">常用</p><div class="group">${presets.map(([name,hex])=>`<button class="lc-preset" data-hex="${hex}"><i class="lc-dot" style="background:${hex}"></i><span>${name}</span></button>`).join('')}</div>`+
    `<button class="lc-reset" id="lc-reset">恢复默认颜色</button>`;
  const panel=openPlayPanel('lyriccolor','颜色',html);
  panel.querySelector('.play-panel')?.classList.add('lc-panel');
  const sv=panel.querySelector('#lc-sv'),knob=panel.querySelector('#lc-knob'),hueEl=panel.querySelector('#lc-hue'),hueKnob=panel.querySelector('#lc-hue-knob');
  const hexInput=panel.querySelector('#lc-hex'),dot=panel.querySelector('#lc-dot'),curDot=panel.querySelector('#lc-current-dot'),curHex=panel.querySelector('#lc-current-hex');
  const chans=[...panel.querySelectorAll('.lc-ch input')];
  const paint=()=>{
    const [r,g,b]=hsvToRgb(st.h,st.s,st.v);
    const css=rgbaCss(r,g,b,st.a);
    st.hex=rgbaToHex(r,g,b,st.a);
    hexInput.value=st.hex;dot.style.background=css;curDot.style.background=css;curHex.textContent=st.hex;
    // 圆点往里收 2%，避免贴边被圆角裁掉一半
    knob.style.left=(2+st.s*96)+'%';knob.style.top=(2+(1-st.v)*96)+'%';knob.style.background=css;
    hueKnob.style.top=(3+st.h*94)+'%';
    sv.style.setProperty('--lc-hue',`hsl(${Math.round(st.h*360)},100%,50%)`);
    chans.forEach(input=>{const key=input.dataset.ch;input.value=Math.round(({R:r,G:g,B:b,A:st.a}[key])*255);panel.querySelector(`[data-val="${key}"]`).textContent=input.value;});
  };
  const drag=(el,onMove)=>{const move=ev=>{const rect=el.getBoundingClientRect();const x=(ev.touches?ev.touches[0].clientX:ev.clientX)-rect.left;const y=(ev.touches?ev.touches[0].clientY:ev.clientY)-rect.top;onMove(Math.max(0,Math.min(1,x/rect.width)),Math.max(0,Math.min(1,y/rect.height)));};
    el.addEventListener('pointerdown',ev=>{ev.preventDefault();move(ev);const up=()=>{removeEventListener('pointermove',move);removeEventListener('pointerup',up);};addEventListener('pointermove',move);addEventListener('pointerup',up);});};
  drag(sv,(x,y)=>{st.s=x;st.v=1-y;paint();});
  drag(hueEl,(x,y)=>{st.h=y;paint();});
  chans.forEach(input=>input.addEventListener('input',()=>{const v=Number(input.value)/255;const [r,g,b]=hsvToRgb(st.h,st.s,st.v);const key=input.dataset.ch;
    if(key==='A')st.a=v;else{const rgb={R:r,G:g,B:b};rgb[key]=v;const [h,s,br]=rgbToHsv(rgb.R,rgb.G,rgb.B);if(s>0.001)st.h=h;st.s=s;st.v=br;}
    paint();}));
  hexInput.addEventListener('input',()=>{const rgba=hexToRgba(hexInput.value);if(!rgba)return;const [h,s,v]=rgbToHsv(rgba[0],rgba[1],rgba[2]);st={h,s,v,a:rgba[3],hex:rgbaToHex(rgba[0],rgba[1],rgba[2],rgba[3])};paint();});
  [...panel.querySelectorAll('[data-hex]')].forEach(el=>el.addEventListener('click',()=>{const rgba=hexToRgba(el.dataset.hex);if(!rgba)return;const [h,s,v]=rgbToHsv(rgba[0],rgba[1],rgba[2]);st={h,s,v,a:rgba[3],hex:rgbaToHex(rgba[0],rgba[1],rgba[2],rgba[3])};paint();}));
  panel.querySelector('#lc-reset').addEventListener('click',()=>{writeHex('');savePrefs();applyLyricColor();st=seed();paint();});
  const doneBtn=panel.querySelector('.pp-done');
  doneBtn.addEventListener('click',()=>{panel.__lcCommit?.();});
          doneBtn.addEventListener('click',()=>{closePlayPanel();openLyricSizePicker();});
  // 选色是即时预览的，点标题栏「完成」才算落盘（和 iOS 的「确认」同一个语义）。
  const commitColor=()=>{writeHex(st.hex);savePrefs();applyLyricColor();};
  panel.dataset.lcCommit='1';
  panel.__lcCommit=commitColor;
  paint();
}
function openLyricSourcePicker(t){
  if(isRadioLyricTrack(t)){
    menu('电台歌词来源',[[lyricSourceLabel('auto'),'check',()=>closeOverlay()]]);
    return;
  }
  const cur=getTrackLyricSource(t);
  menu('歌词来源（单曲）',LYRIC_SOURCES.map(([id,label])=>[label,'',async()=>{
    setTrackLyricSource(t,id);
    closeOverlay();
    const curTrack=player.queue[player.index];
    if(curTrack&&String(curTrack.id)===String(t.id)){
      toast('正在从'+label+'获取歌词…');
      const ok=await loadLyrics(t.id,true);
      toast(ok?('歌词来源已切换为：'+label):(label+' 未找到该歌曲歌词'));
    }else{
      toast('已设为：'+label);
    }
  },false,cur===id?'tick':'']));
}
function hasUsableLyricPayload(r){
  if(!r||r.nolyric)return false;
  const v=parseVerbatim(r.yrc?.lyric);
  const l=parseLyrics(r.lrc?.lyric);
  const lines=(v.length?v:l).map(x=>(x.text||'').trim()).filter(Boolean);
  if(!lines.length)return false;
  if(lines.length===1&&/暂无歌词|纯音乐|没有填词|无歌词/.test(lines[0]))return false;
  return true;
}
// Only explicit QQ selection uses this path. A known song MID needs no catalog lookup.
async function manualQQPayload(t){
  const tried=new Set();
  async function readMid(value){
    const mid=String(value||'').trim();
    if(!mid||tried.has(mid))return null;
    tried.add(mid);
    try{
      const result=await native('qqLyric',{mid});
      if(hasUsableLyricPayload(result))return {...result,matchedSource:'qq'};
    }catch{}
    return null;
  }
  if((t.mid||t.qqMid)&&(!t.platform||t.platform==='qq')){
    const direct=await readMid(t.mid||t.qqMid);
    if(direct)return direct;
  }
  let title=String(t.name||'').trim().replace(/\.(mp3|flac|m4a|wav|aac|ogg|ape|wma)$/i,'');
  let artist=trackArtistLabel(t);
  if(/^(未知歌手|未知|unknown|云盘音乐|本地音乐)$/i.test(artist))artist='';
  if(!artist&&title.includes(' - ')){
    const split=title.indexOf(' - ');
    artist=title.slice(0,split).trim();title=title.slice(split+3).trim();
  }
  if(!title)return null;
  const target={name:title,artist,ar:t.ar,artists:t.artists},duration=aggTrackDurationMs(t);
  const primary=artist.split(/[、/,，;；&]/)[0].trim();
  for(const query of primary?[title+' '+primary,title]:[title]){
    let hits;
    try{hits=await searchSongsForPlatform(query,'qq',10);}catch{continue;}
    const matches=[];
    for(const song of hits){
      if(!song.mid||!aggSameSong(target,song))continue;
      const ms=aggTrackDurationMs(song),known=duration>5000&&ms>5000;
      const delta=known?Math.abs(duration-ms):11000;
      if(!known||delta<=10000)matches.push({mid:song.mid,delta});
    }
    for(const hit of matches.sort((a,b)=>a.delta-b.delta)){
      if(tried.size>=4)return null;
      const result=await readMid(hit.mid);
      if(result)return result;
    }
  }
  return null;
}
async function fetchLyricPayload(id,meta){
  const t=meta||findTrackMeta(id),radio=isRadioLyricTrack(t);
  const manualSrc=radio?'auto':getTrackLyricSource(t);
  if(manualSrc==='qq'&&t)return manualQQPayload(t);
  if(manualSrc!=='auto'&&t&&t.name){
    try{
      const mr=await native('fallbackLyric',{track:t,source:manualSrc});
      return hasUsableLyricPayload(mr)?mr:null;
    }catch{return null;}
  }
  let r=null;
  try{
    if(t?.platform==='qq'||(!radio&&t?.mid)){
      if(t.mid){r=await native('qqLyric',{mid:String(t.mid)});if(r)r.matchedSource='qq';}
    }else if(t&&['kugou','qishui','bodian','spotify','applemusic'].includes(t.platform)){
      const er=await native('extraLyric',{track:t});
      r={lrc:{lyric:er?.lyric||''},tlyric:{lyric:er?.tlyric||''}};
    }else{
      const request=radio?await neteaseDiscoveryRequest():api;
      try{r=await request('/song/lyric/v1',{id,cp:false,lv:0,kv:0,tv:0,rv:0,yv:0,ytv:0,yrv:0});}catch{}
      if(!hasUsableLyricPayload(r))r=await request('/song/lyric',{id,lv:-1,kv:-1,tv:-1,rv:-1});
    }
  }catch{}
  if(!hasUsableLyricPayload(r)&&t&&t.name){
    try{
      const fb=await native('fallbackLyric',{track:t,source:'auto'});
      if(hasUsableLyricPayload(fb)){
        r=fb;
        // 自动配对命中后，将该单曲的歌词来源改为命中的来源并记忆；五个来源均无则保持 auto 不动。
        if(!radio&&fb.matchedSource&&fb.matchedSource!=='auto')setTrackLyricSource(t,fb.matchedSource);
      }
    }catch{}
  }
  return r;
}
function cacheLyricPayload(key,r){try{native('saveLyric',{id:String(key),text:JSON.stringify(r)});}catch{}}

async function cacheLyricsFor(id,meta){
  const key=lyricCacheKey(id,meta);
  try{const cached=await native('lyric',{id:key});if(cached)return;const r=await fetchLyricPayload(id,meta);
    if(r)await native('saveLyric',{id:key,text:JSON.stringify(r)});}catch{}
}
// 未登录时归属「本地聚合」目录，与各登录账号的「平台-用户名」平级。
async function downloadTrack(t){
  toast('开始下载：'+t.name);
  try{await native('download',{track:t,quality:prefs.downloadQuality});}
  catch(err){toast(`无法下载《${t.name}》：${err.message||'未知原因'}`);return;}
  downloaded.add(String(t.id));cacheLyricsFor(t.id,t).catch(()=>{});toast('已下载：'+t.name);render();}
// 失败原因逐条收集：批量下载后弹一张「下不了的原因」清单，而不是只报个数量。
function downloadFailureSheet(rows){
  if(!rows.length)return;
  const html=rows.slice(0,40).map(x=>`<div class="list-row"><span class="list-label"><strong>${e(x.name)}</strong><small>${e(x.reason)}</small></span></div>`).join('');
  const more=rows.length>40?`<div class="group-note">仅显示前 40 条，共 ${rows.length} 条。</div>`:'';
  showOverlay('download-failures',`<div class="overlay-title"><strong>无法下载的歌曲</strong></div><div class="group">${html}</div>${more}`);
}
async function downloadAll(items){
  if(!items.length)return;confirmAction('下载全部',`将下载 ${items.length} 首歌曲，仅保存当前可用完整播放权限的音源。`,async()=>{closeOverlay();const session=sessionGeneration;let ok=0;const failures=[];for(const t of items){if(session!==sessionGeneration)return;try{await native('download',{track:t,quality:prefs.downloadQuality});downloaded.add(String(t.id));cacheLyricsFor(t.id,t).catch(()=>{});ok++;}catch(err){failures.push({name:t.name,reason:(err&&err.message)||'未知原因'});}}if(session!==sessionGeneration)return;toast(`下载完成：成功 ${ok}，失败 ${failures.length}`);downloadFailureSheet(failures);render();});}
function startQrPolling(active,pollOnce,interval,initialDelay=interval){
  let pollInFlight=false,stopped=false,wakeQueued=false;
  const cleanup=()=>{
    stopped=true;
    clearTimeout(overlayTimer);
    window.removeEventListener('app-foreground',onWake);
    document.removeEventListener('visibilitychange',onWake);
  };
  const schedule=(delay=interval)=>{
    clearTimeout(overlayTimer);
    if(stopped||!active()){cleanup();return;}
    if(document.hidden)return;
    overlayTimer=setTimeout(run,delay);
  };
  const run=async()=>{
    clearTimeout(overlayTimer);
    if(stopped||!active()){cleanup();return;}
    if(document.hidden||pollInFlight)return;
    pollInFlight=true;
    let shouldContinue=false;
    try{
      shouldContinue=await pollOnce();
    }finally{
      pollInFlight=false;
    }
    if(!shouldContinue||!active()){cleanup();return;}
    if(wakeQueued&&!document.hidden){
      wakeQueued=false;
      void run();
      return;
    }
    schedule(interval);
  };
  const onWake=()=>{
    if(stopped||!active()){cleanup();return;}
    if(!document.hidden){
      clearTimeout(overlayTimer);
      if(pollInFlight){wakeQueued=true;return;}
      void run();
    }else{
      clearTimeout(overlayTimer);
    }
  };
  window.addEventListener('app-foreground',onWake);
  document.addEventListener('visibilitychange',onWake);
  schedule(initialDelay);
  return cleanup;
}
function loginPlatformTabs(current){
  return `<div class="segmented login-platforms">${PLATFORM_IDS.map(id=>button(platformShortName(id),()=>{
    if(id==='netease')openLogin('qr',true);
    else if(id==='qq')openQQLogin('qr',true);
    else openExtraLogin(id,'qr',true);
  },id===current?'active':'')).join('')}</div>`;
}
async function openLogin(mode='qr',replace=false){
  stopQQWebEmbed();
  const generation=++loginGeneration;
  const active=()=>generation===loginGeneration&&overlayKind==='login-'+mode;
  cancelAccountLogin();
  let html=`<div class="login${mode==='web'?' qq-web-login':''}">${loginPlatformTabs('netease')}<div class="segmented">${[['qr','扫码登录'],['sms','手机登录'],['web','网页登录'],['cookie','Cookie']].map(([id,name])=>button(name,()=>openLogin(id,true),id===mode?'active':'')).join('')}</div>${mode==='web'?'':'<h2>登录网易云音乐</h2>'}`;
  if(mode==='qr')html+='<p>使用官方 App 扫描二维码登录</p><div id="qr-area" class="loading"><span class="spinner"></span></div><p id="qr-status">正在获取二维码…</p><p class="notice">可以截图后切换至官方 App，从相册识别二维码，再返回此处。</p>';
  if(mode==='sms')html+=`<p class="notice">短信登录可能受到网络风控限制，推荐使用扫码登录。</p><form id="sms-form"><label class="field"><span>+86</span><input id="phone" name="phone" inputmode="tel" autocomplete="tel-national" placeholder="手机号码" required pattern="[0-9]{6,15}" maxlength="15"></label><label class="field"><input name="captcha" inputmode="numeric" autocomplete="one-time-code" placeholder="验证码" required maxlength="8">${button('获取验证码',sendSMS,'','获取验证码')}</label><button class="primary" type="submit">登录</button></form><p id="login-error" class="status-error"></p>`;
  if(mode==='web'){
    html+='<p class="notice qq-web-hint">在下方网页完成网易云登录后，点击下方「同步登录状态」</p>';
    html+='<div id="qq-web-slot" class="qq-web-slot"><span class="spinner"></span><span>正在加载网易云音乐…</span></div>';
    html+='<p id="login-error" class="status-error"></p>';
    html+=button('同步登录状态',async()=>{
      const errNode=$('#login-error');if(errNode)errNode.textContent='';
      const btn=document.querySelector('#overlay .qq-web-sync-btn');
      if(btn){btn.disabled=true;btn.textContent='正在读取登录状态…';}
      try{
        await native('neteaseWebSync',{attempt:loginAttempt||''});
        await signedIn();
      }catch(err){if(errNode)errNode.textContent=err.message||'读取登录状态失败，请重试';}
      finally{if(btn?.isConnected){btn.disabled=false;btn.textContent='同步登录状态';}}
    },'primary qq-web-sync-btn');
  }
  if(mode==='cookie')html+='<p class="notice">从你自己的已登录浏览器中获取 Cookie，至少包含 MUSIC_U。凭据仅保存在本机的加密存储中。</p><form id="cookie-form"><textarea name="cookie" class="cookie-input" aria-label="登录 Cookie" placeholder="MUSIC_U=…; __csrf=…" autocomplete="off" spellcheck="false" required></textarea><button class="primary" type="submit">验证并登录</button></form><p id="login-error" class="status-error"></p>';
  html+='<p id="login-start-error" class="status-error"></p></div>';
  showOverlay('login-'+mode,html,{title:'账号登录',replace});
  if(supportsAccountSwitching){
    loginAttempt=generateUUID();
    try{await native('beginAccountLogin',{attempt:loginAttempt});}
    catch(err){if(active())$('#login-start-error').textContent=err.message;return;}
    if(!active())return;
  }
  const finish=async()=>{
    if(!active())return;
    if(supportsAccountSwitching)await native('finishAccountLogin',{attempt:loginAttempt});
    await signedIn();
  };
  if(mode==='qr'){

    try{
      const key=(await accountLoginRequest('/login/qrcode/unikey',{type:3})).unikey;if(!active())return;
      if(!key)throw new Error('二维码获取失败');$('#qr-area').innerHTML='<canvas id="qr" aria-label="登录二维码"></canvas>';
      await window.QRCode.toCanvas($('#qr'),'https://music.163.com/login?codekey='+key,{width:228,margin:2,errorCorrectionLevel:'M'});
      if(!active())return;
      $('#qr-status').textContent='请扫码登录';
      startQrPolling(active,async()=>{
        try{const r=await accountLoginRequest('/login/qrcode/client/login',{key,type:3});if(!active())return false;
          if(r.code===803){
            try{await finish();}catch(err){if(active())$('#qr-status').textContent=err.message;}
            return false;
          }
          if(r.code===800){$('#qr-status').textContent='二维码已过期';$('#qr-area').innerHTML=button('刷新二维码',()=>openLogin('qr',true),'muted-button');return false;}
          $('#qr-status').textContent=r.code===802?'已扫码，请在官方 App 确认':'请扫码登录';
        }catch{if(active()&&$('#qr-status'))$('#qr-status').textContent='连接中断，正在重试…';}
        return true;
      },2500,2000);
    }catch(err){if(active()&&$('#qr-area')){$('#qr-area').innerHTML=button('重新获取二维码',()=>openLogin('qr',true),'muted-button');$('#qr-status').textContent=err.message;}}
  }
  const submit=(form,action)=>{
    $(form).addEventListener('submit',async ev=>{
      ev.preventDefault();
      const button=ev.currentTarget.querySelector('[type=submit]');
      if(!active()||button.disabled)return;
      button.disabled=true;
      try{await action(new FormData(ev.currentTarget));}
      catch(err){if(active())$('#login-error').textContent=err.message;}
      finally{button.disabled=false;}
    });
  };
  if(mode==='sms')submit('#sms-form',async values=>{
    await accountLoginRequest('/w/login/cellphone',{type:'1',https:'true',phone:String(values.get('phone')),countrycode:'86',captcha:String(values.get('captcha')),remember:'true',rememberLogin:'true'});
    await finish();
  });
  if(mode==='web'){
    qqWebResizeHandler=()=>syncQQWebBounds(NETEASE_WEB_LOGIN_URL,NETEASE_WEB_LOGIN_UA);
    window.addEventListener('resize',qqWebResizeHandler);
    qqWebEmbedTimer=setTimeout(()=>syncQQWebBounds(NETEASE_WEB_LOGIN_URL,NETEASE_WEB_LOGIN_UA),320);
  }
  if(mode==='cookie')submit('#cookie-form',async values=>{
    await native('cookieLogin',{cookie:String(values.get('cookie')),attempt:loginAttempt});
    await signedIn();
  });
}
async function sendSMS(){const phone=$('#phone')?.value||'';if(!/^[0-9]{6,15}$/.test(phone)){toast('请输入有效的手机号码');return;}await accountLoginRequest('/sms/captcha/sent',{ctcode:'86',cellphone:phone,secrete:'music_middleuser_pclogin'});toast('验证码已发送');}
async function syncDownloadedIDs(){
  try{downloaded=new Set((await native('downloads')).map(t=>String(t.id)));}catch{}
}
function resetAccountPage(signedIn){
  if(activeSectionAccount){
    if(!prefs.accountSections||typeof prefs.accountSections!=='object')prefs.accountSections={};
    prefs.accountSections[activeSectionAccount]=snapshotSectionPrefs();
    write('preferences',prefs);
  }
  resetAccountSession(signedIn);
  syncCarLibrary(false);
  history=[];route={kind:tab};listTracks=[];detail=null;selecting=false;picked.clear();
  queueOrigins.clear();
  player={...player,queueRevision:null,queue:[],index:0,fm:false,playing:false,loading:false,position:0,duration:0,error:'',
    deckPlaying:false,wantsPlaying:false,peer:player.dual?{deck:1-player.deck,level:player.peer?.level,track:null,deckPlaying:false}:null};
  lyricLoadRequest++;pauseRequested=false;playbackRequestUntil=0;activeCustomSelection=null;
  lastTrackID=0;lastCountedTrackID=0;lyrics=[];translations=[];romaji=[];lyricID=0;activeLine=-1;showLyric=false;
  try{localStorage.removeItem('lastLyricCache');localStorage.removeItem('lastLyricCache.secondary');}catch{}
  prefs.fm=false;PlaybackLive=false;chromeKey='';
  homeFeedSanitize();
  closeOverlay(true);
  updateNowPlaying(true);
  renderChrome();
}
async function signedIn(){
  const status=await native('status');
  if(!status.loggedIn)throw new Error('登录尚未确认，请重试');
  qqAccount={loggedIn:false,nickname:'',uin:'',vipBadge:'',avatarUrl:''};
  qqLibrary=null;
  extraAccount={loggedIn:false,platform:'',id:'',userId:'',nickname:'',vipBadge:'',avatarUrl:''};
  extraLibrary=null;
  cache.clear();
  resetAccountPage(true);
  enableHomeFeedPlatform('netease');
  const session=sessionGeneration;
  await syncDownloadedIDs();
  try{await loadAccount();}
  catch{if(session===sessionGeneration)toast('已登录，账号资料暂未刷新');return;}
  finally{if(session===sessionGeneration)render();}
  if(session===sessionGeneration)toast('登录成功');
}
async function qqSignedIn(res){
  if(activeSectionAccount){
    if(!prefs.accountSections||typeof prefs.accountSections!=='object')prefs.accountSections={};
    prefs.accountSections[activeSectionAccount]=snapshotSectionPrefs();
    write('preferences',prefs);
  }
  qqAccount={loggedIn:!!res?.loggedIn,nickname:res?.nickname||'',uin:res?.uin||'',vipBadge:res?.vipBadge||'',avatarUrl:res?.avatarUrl||''};
  qqLibrary=null;
  extraAccount={loggedIn:false,platform:'',id:'',userId:'',nickname:'',vipBadge:'',avatarUrl:''};
  extraLibrary=null;
  cache.clear();
  resetAccountPage(false);
  enableHomeFeedPlatform('qq');
  syncAccountSections();
  await syncDownloadedIDs();
  await loadQQLibrary();
  await loadSavedAccounts().catch(()=>{});
  void refreshActiveNickname();
  render();
  toast('✓ QQ 音乐登录成功');
}
async function extraSignedIn(res){
  if(activeSectionAccount){
    if(!prefs.accountSections||typeof prefs.accountSections!=='object')prefs.accountSections={};
    prefs.accountSections[activeSectionAccount]=snapshotSectionPrefs();
    write('preferences',prefs);
  }
  qqAccount={loggedIn:false,nickname:'',uin:'',vipBadge:'',avatarUrl:''};
  qqLibrary=null;
  extraAccount={loggedIn:!!res?.loggedIn,platform:res?.platform||'',id:res?.id||'',userId:res?.userId||'',nickname:res?.nickname||'',vipBadge:res?.vipBadge||'',signature:res?.signature||'',avatarUrl:res?.avatarUrl||''};
  extraLibrary=readCachedExtraLibrary();
  if(extraLibrary&&Array.isArray(extraLibrary.likedIds))liked=new Set(extraLibrary.likedIds);
  cache.clear();
  resetAccountPage(false);
  enableHomeFeedPlatform(extraAccount.platform);
  syncAccountSections();
  void refreshExtraMembership();
  void refreshActiveNickname();
  await syncDownloadedIDs();
  if(extraLibrary){
    const session=sessionGeneration;
    void loadExtraLibrary().then(fresh=>{if(fresh&&session===sessionGeneration&&route.kind==='library')render();});
  }else{
    await loadExtraLibrary();
  }
  await loadSavedAccounts().catch(()=>{});
  render();
  toast('✓ '+platformFullName(extraAccount.platform)+'登录成功');
}
async function loadExtraStatus(){
  try{
    const st=await native('extraStatus');
    if(st&&typeof st==='object')extraAccount={loggedIn:!!st.loggedIn,platform:st.platform||'',id:st.id||'',userId:st.userId||'',nickname:st.nickname||'',vipBadge:st.vipBadge||'',signature:st.signature||'',avatarUrl:st.avatarUrl||''};
    syncAccountSections();
    if(overlayKind==='settings')refreshSettings();
    void refreshExtraMembership();
  }catch{}
}
async function refreshExtraMembership(){
  if(!isExtraMode())return;
  const id=extraAccount.id,session=sessionGeneration;
  try{
    const badge=await native('extraRefreshMembership');
    if(session!==sessionGeneration||id!==extraAccount.id||!badge||badge===extraAccount.vipBadge)return;
    extraAccount.vipBadge=badge;
    if(route.kind==='library')render();
  }catch{}
}
function extraLibraryCacheKey(){return `extraLibraryCache:${activePlatform()}:${extraOwnerId()||'0'}`;}
function readCachedExtraLibrary(){
  if(!isExtraMode())return null;
  const cached=read(extraLibraryCacheKey(),null);
  return cached&&typeof cached==='object'?cached:null;
}
function writeCachedExtraLibrary(lib){
  if(!isExtraMode()||!lib)return;
  try{write(extraLibraryCacheKey(),lib);}catch{}
}
async function loadExtraLibrary(){
  if(!isExtraMode())return null;
  const session=sessionGeneration;
  if(extraLibrary==null)extraLibrary=readCachedExtraLibrary();
  if(Array.isArray(extraLibrary?.likedIds))liked=new Set(extraLibrary.likedIds);
  if(navigator.onLine===false)return extraLibrary;
  try{
    const fresh=await native('extraLibrary');
    if(session!==sessionGeneration||!isExtraMode())return null;
    if(fresh&&typeof fresh==='object'){
      if(navigator.onLine===false||(!fresh.likedPlaylist&&!fresh.created?.length&&!fresh.collected?.length&&!fresh.albums?.length&&!fresh.likedIds?.length))return extraLibrary;
      if(extraAccount.platform==='qishui'){
        if(!fresh.createdLoaded){
          const previous=extraLibrary||readCachedExtraLibrary();
          if(previous?.created?.length)fresh.created=previous.created;
        }
      }
      extraLibrary=fresh;
      if(Array.isArray(fresh.likedIds))liked=new Set(fresh.likedIds);
      writeCachedExtraLibrary(fresh);
      void warmLibraryPlaylists([fresh.likedPlaylist,...(fresh.created||[])].filter(Boolean));
      return fresh;
    }
  }catch{
    if(!extraLibrary)extraLibrary={likedPlaylist:null,likedIds:[],created:[],collected:[]};
  }
  return null;
}
let pendingNicknameRefresh;
async function refreshActiveNickname(){
  const platform=activePlatform(),id=activeProfileBioOwner(),session=sessionGeneration;
  if(!id||document.hidden||pendingNicknameRefresh===session)return;
  pendingNicknameRefresh=session;
  try{
    const data=platform==='netease'?(await api('/nuser/account/get')).profile:
      platform==='qq'?{nickname:await native('qqRefreshNickname',{uin:qqAccount.uin})}:
        await native('extraRefreshProfile',{id});
    if(session!==sessionGeneration||platform!==activePlatform()||id!==activeProfileBioOwner())return;
    if(platform==='netease'&&Number(data?.userId)!==id)return;
    const profile=platform==='netease'?account:platform==='qq'?qqAccount:extraAccount;
    const name=typeof data?.nickname==='string'?data.nickname.trim():'';
    const nameChanged=!!name&&name!==profile?.nickname;
    const avatarChanged=isExtraMode()&&!!data?.avatarUrl&&data.avatarUrl!==profile?.avatarUrl;
    if(isExtraMode()&&data?.avatarUrl){
      prefs.avatarCache=prefs.avatarCache||{};
      if(prefs.avatarCache[platform]!==data.avatarUrl){prefs.avatarCache[platform]=data.avatarUrl;savePrefs();}
    }
    if(!profile||(!nameChanged&&!avatarChanged))return;
    if(nameChanged)profile.nickname=name;
    if(avatarChanged)profile.avatarUrl=data.avatarUrl;
    accountSlots=accountSlots.map(slot=>slot.active&&slot.platform===platform?
      {...slot,nickname:profile.nickname,avatarUrl:profile.avatarUrl||slot.avatarUrl}:slot);
    if(route.kind==='library'){
      if(avatarChanged)render();
      else{
        const label=$('#page .profile-row .list-label strong');
        if(label)label.textContent=name;
      }
    }
    if(overlayKind==='settings'&&nameChanged){
      const label=$('#overlay .account-current-name');
      if(label){label.textContent=name;label.closest('button')?.setAttribute('aria-label',name);}
    }
  }catch{}finally{if(pendingNicknameRefresh===session)pendingNicknameRefresh=undefined;}
}
window.addEventListener('app-foreground',refreshActiveNickname);
document.addEventListener('visibilitychange',refreshActiveNickname);
setInterval(refreshActiveNickname,60000);

async function loadSavedAccounts(){
  if(!supportsAccountSwitching)return;
  const session=sessionGeneration;
  const list=await native('listAccounts');
  if(session!==sessionGeneration)return;
  accountSlots=list;
  if(overlayKind==='settings')refreshSettings();
  // 推荐页的折叠卡片要显示各平台账号，账号列表晚于首帧到齐时补一次重绘。
  else if(route.kind==='home'&&homeFeedMulti())render();
}
async function switchSavedAccount(entry){
  if(accountAction)return;
  accountAction=true;
  try{
    if(entry.platform==='qq'){
      const res=await native('qqSwitchAccount',{uin:String(entry.uin||entry.id)});
      await qqSignedIn(res);
    }else if(['kugou','qishui','bodian','spotify','applemusic'].includes(entry.platform)){
      const res=await native('extraSwitchAccount',{id:String(entry.id)});
      await extraSignedIn(res);
    }else{
      await native('switchAccount',{id:entry.id});
      await signedIn();
    }
    invalidateOtherAccountPlaylists();
    return activePlatform()===entry.platform;
  }catch(err){toast(err.message);}
  finally{accountAction=false;}
}
async function removeSavedAccount(entry){
  if(accountAction)return;
  accountAction=true;
  try{
    if(entry.platform==='qq')await native('qqRemoveAccount',{uin:String(entry.uin||entry.id)});
    else if(['kugou','qishui','bodian','spotify','applemusic'].includes(entry.platform))await native('extraRemoveAccount',{id:String(entry.id)});
    else await native('removeAccount',{id:entry.id});
    await loadSavedAccounts();
    invalidateOtherAccountPlaylists();
    toast('已移除账号');
  }catch(err){toast(err.message);}
  finally{accountAction=false;}
}
async function loadQQStatus(){
  try{
    const status=await native('qqStatus');
    if(status&&typeof status==='object')qqAccount={loggedIn:!!status.loggedIn,nickname:status.nickname||'',uin:status.uin||'',vipBadge:status.vipBadge||'',avatarUrl:status.avatarUrl||''};
    syncAccountSections();
    if(overlayKind==='settings')refreshSettings();
  }catch{}
}
let qqWebResizeHandler=null,qqWebEmbedTimer=null;
function stopQQWebEmbed(){
  clearTimeout(qqWebEmbedTimer);qqWebEmbedTimer=null;
  if(qqWebResizeHandler){window.removeEventListener('resize',qqWebResizeHandler);qqWebResizeHandler=null;}
  void native('qqWebClose').catch(()=>{});
}
const NETEASE_WEB_LOGIN_URL='https://music.163.com/m/login';
const NETEASE_WEB_LOGIN_UA='Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';
function syncQQWebBounds(url,userAgent){
  const isQQ=overlayKind==='qq-login-web',isNetease=overlayKind==='login-web';
  if(!isQQ&&!isNetease)return;
  const slot=$('#qq-web-slot');
  if(!slot||!window.innerWidth||!window.innerHeight)return;
  const r=slot.getBoundingClientRect();
  if(r.width<20||r.height<20)return;
  const payload={
    rx:r.left/window.innerWidth,
    ry:r.top/window.innerHeight,
    rw:r.width/window.innerWidth,
    rh:r.height/window.innerHeight
  };
  if(isNetease){
    payload.url=url||NETEASE_WEB_LOGIN_URL;
    payload.userAgent=userAgent||NETEASE_WEB_LOGIN_UA;
  }else{
    if(url)payload.url=url;
    if(userAgent)payload.userAgent=userAgent;
  }
  void native('qqWebEmbed',payload).catch(err=>{
    const errNode=$(isNetease?'#login-error':'#qq-login-error');
    if(errNode)errNode.textContent=err.message||'内嵌网页加载失败';
  });
}
async function openQQLogin(mode='qr',replace=false,channel='qq'){
  stopQQWebEmbed();
  cancelAccountLogin();
  const generation=++loginGeneration;
  const kind='qq-login-'+mode+(mode==='qr'?'-'+channel:'');
  const active=()=>generation===loginGeneration&&overlayKind===kind;
  let html=`<div class="login${mode==='web'?' qq-web-login':''}">${loginPlatformTabs('qq')}<div class="segmented">${[['qr','扫码登录'],['sms','短信登录'],['web','网页登录'],['cookie','Cookie 导入']].map(([id,name])=>button(name,()=>openQQLogin(id,true,channel),id===mode?'active':'')).join('')}</div>`;
  if(mode==='qr'){
    html+=`<div class="segmented" style="margin-top:8px">${[['qq','QQ 扫码'],['wechat','微信扫码']].map(([id,name])=>button(name,()=>openQQLogin('qr',true,id),id===channel?'active':'')).join('')}</div>`;
    html+=`<h2>登录 QQ 音乐</h2><p>${channel==='qq'?'请使用手机 QQ 扫描二维码并确认登录':'请使用手机微信扫描二维码并确认登录'}</p><div id="qr-area" class="loading"><span class="spinner"></span></div><p id="qr-status">正在获取二维码…</p><p id="qq-login-error" class="status-error"></p><p class="notice">${channel==='qq'?'单设备可截图后切换至手机 QQ 扫一扫相册识别，再返回此处。':'微信可能不支持本机相册识别，建议使用另一台设备扫码。'}</p>${button('刷新二维码',()=>openQQLogin('qr',true,channel),'muted-button')}`;
  }else if(mode==='sms'){
    html+=`<h2>登录 QQ 音乐</h2><p class="notice">输入手机号接收短信验证码登录（如触发安全验证请按提示完成后继续）。</p><form id="qq-sms-form"><label class="field"><span>+86</span><input id="qq-sms-phone" name="phone" inputmode="tel" autocomplete="tel-national" placeholder="手机号码" required maxlength="15"></label><label class="field"><input name="code" inputmode="numeric" autocomplete="one-time-code" placeholder="验证码" required maxlength="8"><button id="qq-sms-send" type="button">获取验证码</button></label><button class="primary" type="submit">登录</button></form><p id="qq-login-error" class="status-error"></p>`;
  }else if(mode==='web'){
    html+='<p class="notice qq-web-hint">在下方网页右上角点「登录」，完成后手动点击下方「同步登录状态」</p>';
    html+='<div id="qq-web-slot" class="qq-web-slot"><span class="spinner"></span><span>正在加载 QQ 音乐…</span></div>';
    html+='<p id="qq-login-error" class="status-error"></p>';
    html+=button('同步登录状态',async()=>{
      const errNode=$('#qq-login-error');if(errNode)errNode.textContent='';
      const btn=document.querySelector('#overlay .qq-web-sync-btn');
      if(btn){btn.disabled=true;btn.textContent='正在读取登录状态…';}
      try{
        const res=await native('qqWebSync');
        if(res&&res.loggedIn){
          await qqSignedIn(res);
        }
      }catch(err){if(errNode)errNode.textContent=err.message||'读取登录状态失败，请重试';}
      finally{if(btn?.isConnected){btn.disabled=false;btn.textContent='同步登录状态';}}
    },'primary qq-web-sync-btn');
  }else{
    html+='<h2>登录 QQ 音乐</h2><p class="notice">电脑浏览器打开 https://y.qq.com 登录 QQ 后，按 F12 → Network → 刷新页面，点任意请求，复制 Request Headers 里的整段 Cookie 粘贴到下方。</p><form id="qq-cookie-form"><textarea name="cookie" class="cookie-input" aria-label="QQ 音乐 Cookie" placeholder="uin=…; qm_keyst=…" autocomplete="off" spellcheck="false" required></textarea><button class="primary" type="submit">验证并登录</button></form><p id="qq-login-error" class="status-error"></p>';
  }
  html+='</div>';
  showOverlay(kind,html,{title:'账号登录',replace});
  if(mode==='qr'){
    try{
      const qr=await native('qqQrStart',{channel});
      if(!active())return;
      if(!qr?.image)throw new Error('二维码获取失败');
      $('#qr-area').innerHTML=`<img src="${e(qr.image)}" alt="QQ 音乐登录二维码" style="width:210px;height:210px;border-radius:12px;background:#fff;padding:10px;box-sizing:border-box;display:block;margin:0 auto">`;
      $('#qr-status').textContent=channel==='qq'?'请使用手机 QQ 扫码登录':'请使用手机微信扫码登录';
      let consecutiveErrors=0;
      startQrPolling(active,async()=>{
        try{
          const res=await native('qqQrPoll',{channel});
          if(!active())return false;
          consecutiveErrors=0;
          const st=res?.status||'waiting';
          if(st==='success'&&res.account){
            await qqSignedIn(res.account);
            return false;
          }
          if(st==='scanned'){
            $('#qr-status').textContent='已扫码，请在手机上确认登录…';
          }else if(st==='expired'){
            $('#qr-status').textContent='二维码已过期，请点击下方刷新二维码';
            return false;
          }else if(st==='error'){
            const errNode=$('#qq-login-error');if(errNode)errNode.textContent=res?.message||'扫码登录失败，请重试';
            $('#qr-status').textContent='登录未完成';
            return false;
          }else if(st==='cancelled'){
            return false;
          }else{
            $('#qr-status').textContent=channel==='qq'?'请使用手机 QQ 扫码登录':'请使用手机微信扫码登录';
          }
        }catch(err){
          if(!active())return false;
          consecutiveErrors++;
          if(consecutiveErrors>=15){
            const errNode=$('#qq-login-error');if(errNode)errNode.textContent=err?.message||'网络异常，请刷新重试';
            $('#qr-status').textContent='网络异常';
            return false;
          }
        }
        return true;
      },channel==='qq'?2000:400,channel==='qq'?2000:300);
    }catch(err){
      if(!active())return;
      $('#qr-area').innerHTML='';
      $('#qr-status').textContent='二维码获取失败';
      const errNode=$('#qq-login-error');if(errNode)errNode.textContent=err?.message||'请检查网络后重试';
    }
  }else if(mode==='sms'){
    bindSmsLoginControls({
      form:$('#qq-sms-form'),
      phoneInput:$('#qq-sms-phone'),
      sendBtn:$('#qq-sms-send'),
      errorNode:$('#qq-login-error'),
      sendOp:'qqSmsSend',
      loginOp:'qqSmsLogin',
      onSuccess:async res=>{
        if(res&&res.loggedIn)await qqSignedIn(res);
      }
    });
  }else if(mode==='web'){
    qqWebResizeHandler=()=>syncQQWebBounds();
    window.addEventListener('resize',qqWebResizeHandler);
    qqWebEmbedTimer=setTimeout(syncQQWebBounds,320);
  }else if(mode==='cookie'){
    $('#qq-cookie-form')?.addEventListener('submit',async ev=>{
      ev.preventDefault();
      const btn=ev.currentTarget.querySelector('[type=submit]');
      const errNode=$('#qq-login-error');
      if(btn.disabled)return;
      btn.disabled=true;
      if(errNode)errNode.textContent='';
      try{
        const raw=String(new FormData(ev.currentTarget).get('cookie')||'');
        const res=await native('qqCookieLogin',{cookie:raw});
        if(res&&res.loggedIn)await qqSignedIn(res);
      }catch(err){if(errNode)errNode.textContent=err.message||'Cookie 格式或登录态无效，请确认已完整复制';}
      finally{if(btn?.isConnected)btn.disabled=false;}
    });
  }
}
function bindSmsLoginControls({form,phoneInput,sendBtn,errorNode,sendOp,loginOp,onSuccess,extraPayload}){
  if(!form)return;
  let cooldown=0,timer=null;
  const cleanup=()=>{if(timer){clearInterval(timer);timer=null;}};
  sendBtn?.addEventListener('click',async()=>{
    if(cooldown>0||sendBtn.disabled)return;
    const phone=String(phoneInput?.value||'').replace(/\D/g,'');
    if(phoneInput)phoneInput.value=phone;
    if(phone.length<6){toast('请输入有效的手机号码');return;}
    if(errorNode)errorNode.textContent='';
    sendBtn.disabled=true;
    sendBtn.textContent='发送中…';
    try{
      await native(sendOp,{...(extraPayload||{}),phone});
      toast('验证码已发送');
      cooldown=60;
      sendBtn.textContent=`${cooldown}s`;
      timer=setInterval(()=>{
        if(!sendBtn.isConnected){cleanup();return;}
        cooldown--;
        if(cooldown<=0){
          cleanup();
          sendBtn.disabled=false;
          sendBtn.textContent='获取验证码';
        }else{
          sendBtn.textContent=`${cooldown}s`;
        }
      },1000);
    }catch(err){
      if(errorNode)errorNode.textContent=err?.message||'验证码发送失败';
      sendBtn.disabled=false;
      sendBtn.textContent='获取验证码';
    }
  });
  form.addEventListener('submit',async ev=>{
    ev.preventDefault();
    const submitBtn=form.querySelector('[type=submit]');
    if(!submitBtn||submitBtn.disabled)return;
    const fd=new FormData(form);
    const phone=String(fd.get('phone')||'').replace(/\D/g,'');
    const code=String(fd.get('code')||'').trim();
    if(phone.length<6||code.length<4){
      if(errorNode)errorNode.textContent='请输入有效的手机号和验证码';
      return;
    }
    if(errorNode)errorNode.textContent='';
    submitBtn.disabled=true;
    try{
      const res=await native(loginOp,{...(extraPayload||{}),phone,code});
      await onSuccess(res);
    }catch(err){
      if(errorNode)errorNode.textContent=err?.message||'短信登录失败，请检查后重试';
    }finally{
      if(submitBtn.isConnected)submitBtn.disabled=false;
    }
  });
}
async function openExtraLogin(platform,mode='qr',replace=false){
  stopQQWebEmbed();
  cancelAccountLogin();
  const generation=++loginGeneration;
  if(platform==='spotify'){
    const kind='extra-login-spotify-web';
    const active=()=>generation===loginGeneration&&overlayKind===kind;
    let html=`<div class="login">${loginPlatformTabs('spotify')}<h2>登录 Spotify</h2><p class="notice">登录 Spotify 同步歌单、推荐、收藏与歌词。</p><p class="notice">不提供 Spotify 官方音源：播放时将自动在其他已登录平台或自定义音源中匹配同一首歌。</p><button id="spotify-web-login-btn" class="primary" type="button">打开 Spotify 登录页</button><p id="extra-login-error" class="status-error"></p></div>`;
    showOverlay(kind,html,{title:'账号登录',replace});
    const btn=$('#spotify-web-login-btn');
    if(btn)btn.addEventListener('click',async()=>{
      btn.disabled=true;
      const errEl=$('#extra-login-error');if(errEl)errEl.textContent='';
      try{
        const status=await native('spotifyWebLogin');
        if(!active())return;
        await extraSignedIn(status);
      }catch(err){
        if(active()&&errEl)errEl.textContent=err?.message||'登录未完成，请重试';
      }finally{
        if(btn.isConnected)btn.disabled=false;
      }
    });
    return;
  }
  if(platform==='applemusic'){
    const kind='extra-login-applemusic-web';
    const active=()=>generation===loginGeneration&&overlayKind===kind;
    let html=`<div class="login">${loginPlatformTabs('applemusic')}<h2>登录 Apple Music</h2><p class="notice">登录 Apple Music 同步资料库、歌单、推荐与逐字歌词。</p><p class="notice">不提供 Apple Music 官方音源：播放时将自动在其他已登录平台或自定义音源中匹配同一首歌。</p><button id="applemusic-web-login-btn" class="primary" type="button">打开 Apple Music 登录页</button><p id="extra-login-error" class="status-error"></p></div>`;
    showOverlay(kind,html,{title:'账号登录',replace});
    const btn=$('#applemusic-web-login-btn');
    if(btn)btn.addEventListener('click',async()=>{
      btn.disabled=true;
      const errEl=$('#extra-login-error');if(errEl)errEl.textContent='';
      try{
        const status=await native('appleMusicWebLogin');
        if(!active())return;
        await extraSignedIn(status);
      }catch(err){
        if(active()&&errEl)errEl.textContent=err?.message||'登录未完成，请重试';
      }finally{
        if(btn.isConnected)btn.disabled=false;
      }
    });
    return;
  }
  const kind='extra-login-'+platform+'-'+mode;
  const active=()=>generation===loginGeneration&&overlayKind===kind;
  const supportsSms=platform==='kugou'||platform==='qishui';
  const modes=supportsSms?[['qr','扫码登录'],['sms','短信登录'],['cookie','Cookie 导入']]:[['qr','扫码登录'],['cookie','Cookie 导入']];
  const label=platformFullName(platform);
  let html=`<div class="login">${loginPlatformTabs(platform)}<div class="segmented">${modes.map(([id,name])=>button(name,()=>openExtraLogin(platform,id,true),id===mode?'active':'')).join('')}</div>`;
  if(mode==='qr'){
    html+=`<h2>登录${e(label)}</h2><p>请使用${e(label)} App 扫描二维码并确认登录</p><div id="qr-area" class="loading"><span class="spinner"></span></div><p id="qr-status">正在获取二维码…</p>`;
    if(platform==='qishui'){
      html+=`<p class="notice">本机单设备可截图后打开${e(label)}扫一扫相册识别并确认，再切回本应用。</p>${button('刷新二维码',()=>openExtraLogin(platform,'qr',true),'muted-button')}`;
    }
  }else if(mode==='sms'&&supportsSms){
    html+=`<h2>登录${e(label)}</h2><p class="notice">输入手机号接收短信验证码登录（若平台要求安全验证请按提示完成或改用扫码登录）。</p><form id="extra-sms-form"><label class="field"><span>+86</span><input id="extra-sms-phone" name="phone" inputmode="tel" autocomplete="tel-national" placeholder="手机号码" required maxlength="15"></label><label class="field"><input name="code" inputmode="numeric" autocomplete="one-time-code" placeholder="验证码" required maxlength="8"><button id="extra-sms-send" type="button">获取验证码</button></label><button class="primary" type="submit">登录</button></form><p id="extra-login-error" class="status-error"></p>`;
  }else{
    const placeholder=platform==='qishui'?'sessionid=…; user_id=…':(platform==='kugou'?'userid=…; token=…':'userid=…; token=…');
    html+=`<h2>登录${e(label)}</h2><p class="notice">粘贴已登录的 ${e(label)} Cookie（凭据仅保存在本机）。</p><form id="extra-cookie-form"><textarea name="cookie" class="cookie-input" aria-label="${e(label)} Cookie" placeholder="${placeholder}" autocomplete="off" spellcheck="false" required></textarea><button class="primary" type="submit">验证并登录</button></form><p id="extra-login-error" class="status-error"></p>`;
  }
  html+='</div>';
  showOverlay(kind,html,{title:'账号登录',replace});
  if(mode==='qr'){
    try{
      const qr=await native('extraQrStart',{platform});
      if(!active())return;
      $('#qr-area').innerHTML='<canvas id="qr" aria-label="登录二维码"></canvas>';
      await window.QRCode.toCanvas($('#qr'),qr.url,{width:228,margin:2,errorCorrectionLevel:'M'});
      if(!active())return;
      $('#qr-status').textContent='等待扫码';
      startQrPolling(active,async()=>{
        try{
          const r=await native('extraQrPoll',{platform,key:qr.key});
          if(!active())return false;
          if(r.state==='success'){await extraSignedIn(r.status);return false;}
          if(r.state==='scanned')$('#qr-status').textContent='已扫码，请在 '+label+' 中确认';
          if(r.state==='processing')$('#qr-status').textContent='已确认，正在获取登录凭证…';
          if(r.state==='error'){const msg=r.message||'登录失败，请刷新二维码重试';$('#qr-status').textContent=msg;return false;}
          if(r.state==='expired'){$('#qr-area').innerHTML=button('二维码已过期，重新获取',()=>openExtraLogin(platform,'qr',true),'muted-button');$('#qr-status').textContent=r.message||'二维码已过期';return false;}
        }catch(err){if(active()&&$('#qr-status')&&err?.message)$('#qr-status').textContent=err.message;}
        return true;
      },platform==='qishui'?3200:2500);
    }catch(err){if(active()&&$('#qr-area')){$('#qr-area').innerHTML=button('重新获取二维码',()=>openExtraLogin(platform,'qr',true),'muted-button');$('#qr-status').textContent=err.message;}}
  }else if(mode==='sms'&&supportsSms){
    bindSmsLoginControls({
      form:$('#extra-sms-form'),
      phoneInput:$('#extra-sms-phone'),
      sendBtn:$('#extra-sms-send'),
      errorNode:$('#extra-login-error'),
      sendOp:'extraSmsSend',
      loginOp:'extraSmsLogin',
      extraPayload:{platform},
      onSuccess:async res=>{
        if(res&&res.loggedIn)await extraSignedIn(res);
      }
    });
  }else{
    $('#extra-cookie-form')?.addEventListener('submit',async ev=>{
      ev.preventDefault();
      const btn=ev.currentTarget.querySelector('[type=submit]');
      const errNode=$('#extra-login-error');
      if(btn.disabled)return;
      btn.disabled=true;
      if(errNode)errNode.textContent='';
      try{
        const raw=String(new FormData(ev.currentTarget).get('cookie')||'');
        const res=await native('extraCookieLogin',{platform,cookie:raw});
        if(res&&res.loggedIn)await extraSignedIn(res);
      }catch(err){if(errNode)errNode.textContent=err.message||'Cookie 无效，请检查后重试';}
      finally{if(btn?.isConnected)btn.disabled=false;}
    });
  }
}
function accountSettingsRows(){
  const anyOnline=loggedIn||qqAccount.loggedIn||extraAccount.loggedIn;
  const logout=()=>confirmAction('退出登录','将退出当前在线账号，其他已保存账号和本地下载会保留。',async()=>{
    if(accountAction)return;
    accountAction=true;
    try{
      if(extraAccount.loggedIn){
        await native('extraLogout');
        extraAccount={loggedIn:false,platform:'',id:'',userId:'',nickname:'',vipBadge:'',avatarUrl:''};
        extraLibrary=null;
      }
      if(qqAccount.loggedIn){
        await native('qqLogout');
        qqAccount={loggedIn:false,nickname:'',uin:'',vipBadge:'',avatarUrl:''};
        qqLibrary=null;
      }
      if(loggedIn){
        await native('logout');
      }
      resetAccountPage(false);
      await syncDownloadedIDs();
      await loadSavedAccounts().catch(()=>{});
      render();
    }catch(err){toast(err.message);}
    finally{accountAction=false;}
  });
  let current='';
  const accountAvatar=url=>url?cover(url,'account-row-avatar'):icon('user');
  const bioRow=()=>{
    const key=activeProfileBioOwner();
    const bio=key?customProfileBio(key):'';
    return button(`<span>${bio?e(bio):'自定义个人简介'}</span>${icon('chevron','chevron')}`,openCustomProfileBio,'list-row sub-setting-row','自定义个人简介');
  };
  const currentAccountRow=(name,platform,avatarUrl)=>button(`${accountAvatar(avatarUrl)}<span><span class="account-current-name">${e(name)}</span><small class="account-current-tag">当前账号</small></span><span class="row-value">${e(platform)}</span>${icon('chevron','chevron')}`,()=>{},'list-row',name);
  if(extraAccount.loggedIn){
    current=currentAccountRow(extraAccount.nickname||platformFullName(extraAccount.platform)+'用户',platformShortName(extraAccount.platform),extraAccount.avatarUrl||'')+
      (extraAccount.id?bioRow():'');
  }else if(loggedIn){
    current=currentAccountRow(account?.nickname||'已登录','网易云',account?.avatarUrl||'')+
      (accountOwner()?bioRow():'');
  }else if(qqAccount.loggedIn){
    current=currentAccountRow(qqAccount.nickname||'QQ音乐用户','QQ 音乐',qqAccount.avatarUrl||'')+
      (qqBioOwner()?bioRow():'');
  }
  const exit=anyOnline?button('<span>退出登录</span>',logout,'list-row danger'):'';
  // 登录数据搬运：整份账号 JSON 进/出剪贴板，格式与 iOS LoginTransferService 一致。
  const exportLogin=async()=>{
    try{await native('loginExport');toast('登录数据已复制到剪贴板');}
    catch(err){toast(err.message);}
  };
  const importLogin=async()=>{
    try{
      const res=await native('loginImport'),count=(res&&res.imported)||0;
      toast(count>0?`已导入 ${count} 个账号，可在列表中启用`:'当前账号均已在本机，无需重复导入');
      await loadSavedAccounts().catch(()=>{});
    }catch(err){toast(err.message);}
  };
  const transferRows=listRow('导出登录数据到剪贴板','upTo',exportLogin)+listRow('从剪贴板导入登录数据','downTo',importLogin);
  const exportConfig=async()=>{
    try{
      const content=await buildSettingsConfigJSON();
      const res=await native('configExport',{content});
      if(res&&res.saved)toast('配置文件已导出');
    }catch(err){toast(err.message);}
  };
  const importConfig=async()=>{
    try{
      const res=await native('configImport');
      if(!res||!res.content)return;
      const count=await applySettingsConfigJSON(res.content);
      toast(`已导入 ${count} 项配置`);
      refreshSettings();
    }catch(err){toast(err.message);}
  };
  const configGroup=`<div class="group-title">配置</div><div class="group">${listRow('导出配置文件','upTo',exportConfig)}${listRow('导入配置文件','downTo',importConfig)}</div><div class="group-note">仅包含设置中的原生选项，不包含登录凭证、自定义壁纸、本地字体与自定义音源。</div>`;
  if(!supportsAccountSwitching){
    return (anyOnline?`<div class="group account-current-group">${current}</div><div class="group">${exit}</div>`:`<div class="group">${listRow('登录','user',()=>openLogin())}</div>`)+configGroup;
  }
  const saved=accountSlots.filter(a=>!a.active).map(a=>{
    const p=a.platform||'netease';
    const name=a.nickname||(platformFullName(p)+'账号');
    const expired=a.sessionExpired===true?'<span class="expired-tag">（登录过期，请重新登录）</span>':'';
    const tag=`<span class="row-value">${e(platformShortName(p))}</span>`;
    const rowBtn=button(`${accountAvatar(a.avatarUrl||'')}<span>${e(name)}${expired}</span>${tag}${icon('chevron','chevron')}`,()=>switchSavedAccount(a),'list-row',name);
    return `<div class="row">${rowBtn}${round('close',()=>confirmAction('移除此账号','仅移除本机保存的登录，不会删除下载。',()=>removeSavedAccount(a)),'移除 '+name,'danger')}</div>`;
  }).join('');
  const add=listRow(accountSlots.length<10?'添加账号（'+accountSlots.length+'/10）':'重新登录已保存账号（10/10）','plus',()=>{if(!accountAction)openLogin();});
  const rest=saved+add+exit+transferRows;
  if(current&&rest)return `<div class="group account-current-group">${current}</div><div class="group">${rest}</div>${configGroup}`;
  return `<div class="group">${current||rest}</div>${configGroup}`;
}
async function buildSettingsConfigJSON(){
  const s={};
  try{
    const src=await native('playbackSourceState').catch(()=>null);
    if(src&&src.mode)s.playbackSource=String(src.mode);
  }catch{}
  s.audioQuality=prefs.quality||'exhigh';
  s.audioQualityWifi=prefs.qualityWifi||prefs.quality||'exhigh';
  s.audioQualityCellular=prefs.qualityCellular||prefs.quality||'exhigh';
  s.downloadQuality=prefs.downloadQuality||'exhigh';
  s.preloadCount=Number(prefs.preloadCount)||1;
  s.preloadWifiOnly=prefs.preloadWifiOnly!==false;
  s.autoResumeOnLaunch=!!prefs.autoResume;
  s.autoResumeSkipsUserPause=prefs.autoResumeSkipsPause!==false;
  s.allowConcurrentPlayback=!!prefs.allowConcurrentPlayback;
  s.customEqualizerGains=Array.isArray(prefs.eqBands)?prefs.eqBands.map(Number):Array(10).fill(0);
  s.appearance=prefs.appearance||'system';
  s.libraryLayoutStyle=prefs.libraryLayoutStyle||'list';
  s.libraryGlass=!!prefs.libraryGlass;
  s.libraryWallpaperAllTabs=prefs.libraryWallpaperAllTabs!==false;
  s.glassStyle=prefs.glassStyle||'native';
  s.ambientBackground=!!prefs.ambient;
  s.ambientBackgroundIntensity=Number(prefs.ambientIntensity??1);
  s.uiFontScale=Number(prefs.uiFontScale??1);
  s.bottomBarLyrics=prefs.lyricBar!==false;
  s.tabBarShowsLabels=!!prefs.tabLabels;
  s.lyricBarAlignment=prefs.lyricAlignMode||'center';
  s.miniPlayerProgressEnabled=!!prefs.miniPlayerProgress;
  s.miniPlayerTrackButtonsEnabled=prefs.miniPlayerTrackButtons!==false;
  s.miniPlayerLyricsEnabled=!!prefs.miniPlayerLyrics;
  s.showHome=prefs.showHome!==false;
  s.showExplore=prefs.showExplore!==false;
  s.showFM=prefs.showFM!==false;
  s.showSearch=prefs.showSearch!==false;
  s.showLibrary=prefs.showLibrary!==false;
  if(Array.isArray(prefs.tabOrder))s.tabOrder=prefs.tabOrder.map(k=>k.replace(/^show/,'').toLowerCase()).join(',');
  if(Array.isArray(prefs.libraryOrder))s.libraryOrder=prefs.libraryOrder.join(',');
  s.libraryShowsLiked=prefs.libLiked!==false;
  s.libraryShowsLocalPlaylists=prefs.libLocalPlaylists!==false;
  s.libraryShowsDaily=prefs.libDaily!==false;
  s.libraryShowsRecents=prefs.libRecents!==false;
  s.libraryShowsRank=prefs.libRank!==false;
  s.libraryShowsCollections=prefs.libCollections!==false;
  s.libraryShowsDownloads=prefs.libDownloads!==false;
  s.libraryShowsCloud=prefs.libCloud!==false;
  s.libraryShowsCreatedPlaylists=prefs.libCreatedLists!==false;
  s.libraryShowsCollectedPlaylists=prefs.libCollectedLists!==false;
  s.showLikedInCreated=!!prefs.showLikedInCreated;
  s.libraryShowsOtherAccountsPlaylists=!!prefs.libraryShowsOtherAccountsPlaylists;
  s.motionCoverEnabled=prefs.motionCover!==false;
  s.appleMusicPlayerEnabled=!!prefs.appleMusicPlayer;
  s.chorusDisplayMode=prefs.chorusPositioning||'region';
  if(Array.isArray(prefs.playerBottomActions))s.playerBottomActions=prefs.playerBottomActions.slice();
  s.playerBottomLiquidButtons=prefs.playerBottomLiquidButtons!==false;
  s.hideTransportWhilePlaying=!!prefs.hideTransport;
  s.collectionCoverStyle=prefs.collectionCoverStyle||'gradient';
  s.collectionCoverStyleLandscape=prefs.collectionCoverStyleLandscape||'coverFlow';
  s.showLyricsTranslation=prefs.translation!==false;
  s.lyricsSimplified=prefs.lyricsSimplified!==false;
  s.lyricsAnnotation=prefs.annotation||'none';
  s.verbatimLyrics=prefs.karaoke!==false;
  s.lyricsScale=Number(prefs.lyricScale??1);
  s.lyricsAlignment=prefs.lyricPageAlign||'left';
  s.lyricsColor=prefs.lyricColor||'';
  s.showLyricsTimeLine=!!prefs.showLyricsTimeLine;
  s.appLanguage=prefs.appLanguage||'system';
  s.touchFeedback=!!prefs.touchFeedback;
  s.searchAutoKeyboard=!!prefs.searchAutoKeyboard;
  s.keepPlayerScreenOn=!!prefs.keepPlayerScreenOn;
  s.startTab=prefs.startTab||'library';
  s.durationReportEnabled=!!prefs.durationReportEnabled;
  s.durationReportNetease=prefs.durationReportNetease!==false;
  s.durationReportQQ=prefs.durationReportQQ!==false;
  s.durationReportQishui=prefs.durationReportQishui!==false;
  s.durationReportKugou=prefs.durationReportKugou!==false;
  return JSON.stringify({app:'Antunes',schemaVersion:1,platform:'android',exportedAt:new Date().toISOString(),settings:s},null,2);
}
async function applySettingsConfigJSON(raw){
  let data;
  try{data=JSON.parse(String(raw||''));}catch{throw new Error('配置文件格式无效，请选择由 Antunes 导出的 JSON 配置文件。');}
  if(!data||data.app!=='Antunes'||typeof data.settings!=='object'||!data.settings)throw new Error('配置文件格式无效，请选择由 Antunes 导出的 JSON 配置文件。');
  if(typeof data.schemaVersion==='number'&&data.schemaVersion>1)throw new Error(`配置文件版本（v${data.schemaVersion}）高于当前应用，请更新 Antunes 后再导入。`);
  const m=data.settings;
  let applied=0;
  const setB=(k,fn)=>{if(typeof m[k]==='boolean'){fn(m[k]);applied++;}};
  const setN=(k,lo,hi,fn)=>{if(typeof m[k]==='number'&&Number.isFinite(m[k])){fn(Math.min(hi,Math.max(lo,m[k])));applied++;}};
  const setS=(k,allow,fn)=>{if(typeof m[k]==='string'&&(!allow||allow.includes(m[k]))){fn(m[k]);applied++;}};
  const validQ=['standard','higher','exhigh','lossless','hires','jyeffect','sky','jymaster'];
  if(typeof m.playbackSource==='string'){
    await native('playbackSourceDefault',{mode:m.playbackSource}).catch(()=>{});
    applied++;
  }
  setS('audioQuality',validQ,v=>{prefs.quality=v;});
  setS('audioQualityWifi',validQ,v=>{prefs.qualityWifi=v;native('qualityWifi',{value:v}).catch(()=>{});});
  setS('audioQualityCellular',validQ,v=>{prefs.qualityCellular=v;native('qualityCellular',{value:v}).catch(()=>{});});
  setS('downloadQuality',validQ,v=>{prefs.downloadQuality=v;native('downloadQuality',{value:v}).catch(()=>{});});
  setN('preloadCount',1,20,v=>{prefs.preloadCount=Math.round(v);});
  setB('preloadWifiOnly',v=>{prefs.preloadWifiOnly=v;});
  setB('autoResumeOnLaunch',v=>{prefs.autoResume=v;});
  setB('autoResumeSkipsUserPause',v=>{prefs.autoResumeSkipsPause=v;});
  setB('allowConcurrentPlayback',v=>{prefs.allowConcurrentPlayback=v;});
  if(Array.isArray(m.customEqualizerGains)&&m.customEqualizerGains.length){
    prefs.eqBands=m.customEqualizerGains.slice(0,10).map(x=>Math.min(12,Math.max(-12,Number(x)||0)));
    applied++;
  }
  setS('appearance',['system','light','dark'],v=>{prefs.appearance=v;});
  setS('libraryLayoutStyle',['list','bigCover'],v=>{prefs.libraryLayoutStyle=v;});
  setB('libraryGlass',v=>{prefs.libraryGlass=v;});
  setB('libraryWallpaperAllTabs',v=>{prefs.libraryWallpaperAllTabs=v;});
  setS('glassStyle',['native','custom','clear','frosted'],v=>{prefs.glassStyle=v;});
  setB('ambientBackground',v=>{prefs.ambient=v;});
  setN('ambientBackgroundIntensity',0.5,1.5,v=>{prefs.ambientIntensity=v;});
  setN('uiFontScale',0.8,1.35,v=>{prefs.uiFontScale=v;});
  setB('bottomBarLyrics',v=>{prefs.lyricBar=v;});
  setB('tabBarShowsLabels',v=>{prefs.tabLabels=v;});
  setS('lyricBarAlignment',['left','center','right','leading','trailing'],v=>{prefs.lyricAlignMode=v==='leading'?'left':v==='trailing'?'right':v;});
  setB('miniPlayerProgressEnabled',v=>{prefs.miniPlayerProgress=v;});
  setB('miniPlayerTrackButtonsEnabled',v=>{prefs.miniPlayerTrackButtons=v;});
  setB('miniPlayerLyricsEnabled',v=>{prefs.miniPlayerLyrics=v;});
  setB('showHome',v=>{prefs.showHome=v;});
  setB('showExplore',v=>{prefs.showExplore=v;});
  setB('showFM',v=>{prefs.showFM=v;});
  setB('showSearch',v=>{prefs.showSearch=v;});
  setB('showLibrary',v=>{prefs.showLibrary=v;});
  setS('tabOrder',null,v=>{
    const map={home:'showHome',explore:'showExplore',fm:'showFM',search:'showSearch',library:'showLibrary'};
    const list=v.split(',').map(x=>map[x.trim()]||x.trim()).filter(x=>Object.values(map).includes(x));
    if(list.length)prefs.tabOrder=list;
  });
  setS('libraryOrder',null,v=>{
    const list=v.split(',').map(x=>x.trim()).filter(Boolean);
    if(list.length)prefs.libraryOrder=list;
  });
  setB('libraryShowsLiked',v=>{prefs.libLiked=v;});
  setB('libraryShowsLocalPlaylists',v=>{prefs.libLocalPlaylists=v;});
  setB('libraryShowsDaily',v=>{prefs.libDaily=v;});
  setB('libraryShowsRecents',v=>{prefs.libRecents=v;});
  setB('libraryShowsRank',v=>{prefs.libRank=v;});
  setB('libraryShowsCollections',v=>{prefs.libCollections=v;});
  setB('libraryShowsDownloads',v=>{prefs.libDownloads=v;});
  setB('libraryShowsCloud',v=>{prefs.libCloud=v;});
  setB('libraryShowsCreatedPlaylists',v=>{prefs.libCreatedLists=v;});
  setB('libraryShowsCollectedPlaylists',v=>{prefs.libCollectedLists=v;});
  setB('showLikedInCreated',v=>{prefs.showLikedInCreated=v;});
  setB('libraryShowsOtherAccountsPlaylists',v=>{prefs.libraryShowsOtherAccountsPlaylists=v;});
  setB('motionCoverEnabled',v=>{prefs.motionCover=v;});
  setB('appleMusicPlayerEnabled',v=>{prefs.appleMusicPlayer=v;});
  setS('chorusDisplayMode',['off','dot','region'],v=>{prefs.chorusPositioning=v;});
  if(Array.isArray(m.playerBottomActions)&&m.playerBottomActions.length){
    prefs.playerBottomActions=m.playerBottomActions.slice(0,5);
    applied++;
  }
  setB('playerBottomLiquidButtons',v=>{prefs.playerBottomLiquidButtons=v;});
  setB('hideTransportWhilePlaying',v=>{prefs.hideTransport=v;});
  setS('collectionCoverStyle',['classic','gradient','gradientDimmed'],v=>{prefs.collectionCoverStyle=v;});
  setS('collectionCoverStyleLandscape',['classic','coverFlow','flow'],v=>{prefs.collectionCoverStyleLandscape=v;});
  setB('showLyricsTranslation',v=>{prefs.translation=v;});
  setB('lyricsSimplified',v=>{prefs.lyricsSimplified=v;});
  setS('lyricsAnnotation',['none','romaji','furigana'],v=>{prefs.annotation=v;});
  setB('verbatimLyrics',v=>{prefs.karaoke=v;});
  setN('lyricsScale',0.75,1.6,v=>{prefs.lyricScale=v;});
  setS('lyricsAlignment',['left','center','right','leading','trailing'],v=>{prefs.lyricPageAlign=v==='leading'?'left':v==='trailing'?'right':v;});
  setS('lyricsColor',null,v=>{prefs.lyricColor=v;});
  setB('showLyricsTimeLine',v=>{prefs.showLyricsTimeLine=v;});
  setS('appLanguage',['system','zh-Hans','en'],v=>{prefs.appLanguage=v;native('appLanguage',{value:v}).catch(()=>{});});
  setB('touchFeedback',v=>{prefs.touchFeedback=v;});
  setB('searchAutoKeyboard',v=>{prefs.searchAutoKeyboard=v;});
  setB('keepPlayerScreenOn',v=>{prefs.keepPlayerScreenOn=v;});
  setS('startTab',['auto','home','explore','fm','search','library'],v=>{prefs.startTab=v;});
  setB('durationReportEnabled',v=>{prefs.durationReportEnabled=v;});
  setB('durationReportNetease',v=>{prefs.durationReportNetease=v;});
  setB('durationReportQQ',v=>{prefs.durationReportQQ=v;});
  setB('durationReportQishui',v=>{prefs.durationReportQishui=v;});
  setB('durationReportKugou',v=>{prefs.durationReportKugou=v;});
  if(!applied)throw new Error('配置文件中没有可应用的设置项。');
  const importedSnap=snapshotSectionPrefs();
  prefs.importedDefaultSectionPrefs=importedSnap;
  prefs.accountSections=activeSectionAccount?{[activeSectionAccount]:importedSnap}:{};
  savePrefs();
  if(typeof syncConcurrentPlayback==='function')syncConcurrentPlayback();
  return applied;
}
// 选择器不再用系统下拉（无法套材质），改成和「三个点」同一套玻璃列表
function selectRow(label,key,items,onChange,current=prefs[key]){
  const cur=String(current??'');
  const shown=(items.find(([value])=>value===cur)||items[0]||['',''])[1];
  const open=()=>menu(label,items.map(([value,text])=>[text,cur===value?'tick':'',async()=>{prefs[key]=value;savePrefs();if(onChange)await onChange(value);refreshSettings();}]));
  return button(`<span>${e(label)}</span><span class="row-value">${e(shown)}</span>${icon('chevron')}`,open,'list-row select-row',e(label));
}
function bindChange(fn){return `data-change="${bind(fn).match(/"(\d+)"/)[1]}"`;}
// 「我的」页玻璃：一个开关，材质按设备自动选。
function libraryGlassRow(){
  // 材质随设备自动选：iOS 26+ 用液态玻璃，安卓与 iOS 26 以下用磨砂（见 app.css）。
  const label='全局玻璃以及壁纸';
  const on=!!prefs.libraryGlass;
  return `<label class="list-row"><span class="list-label"><strong>${e(label)}</strong><small>${e('开启后可设置图片壁纸')}</small></span><input class="toggle" type="checkbox" aria-label="${e(label)}" ${on?'checked':''} ${bindChange(ev=>{prefs.libraryGlass=ev.target.checked;if(ev.target.checked&&!prefs.libraryWallpaperAllTabsUserTouched)prefs.libraryWallpaperAllTabs=true;savePrefs();applyTheme();refreshSettings();})}></label>`;
}
let wallState=null,wallBusy=false;
const wallTitles={'p-light':'竖屏浅色壁纸','p-dark':'竖屏深色壁纸','l-light':'横屏浅色壁纸','l-dark':'横屏深色壁纸'};
const wallActive={},wallLibraryLimit=20;
let wallThumbs=[],wallExpanded=false,wallImporting=false;
function oppositeWall(key){
  return key[0]+(key.endsWith('-dark')?'-light':'-dark');
}
function resolvedWallKey(direction){
  const dark=prefs.appearance==='dark'||prefs.appearance==='system'&&matchMedia('(prefers-color-scheme:dark)').matches;
  const key=direction+(dark?'-dark':'-light');
  const other=oppositeWall(key);
  if(wallActive[key])return key;
  if(wallActive[other])return other;
  return direction;
}
function themeWall(direction){
  const key=resolvedWallKey(direction);
  return wallActive[key];
}
// 大图和缩略图分别存储，启动时只读缩略图和当前使用的四张裁剪图。
const wallDatabase=new Promise((resolve,reject)=>{
  const req=indexedDB.open('AntunesWallpapers',1);
  req.onupgradeneeded=()=>req.result.createObjectStore('images');
  req.onsuccess=()=>resolve(req.result);
  req.onerror=()=>reject(req.error);
});
async function wallTransaction(action,mode='readonly'){
  const db=await wallDatabase;
  return new Promise((resolve,reject)=>{
    const tx=db.transaction('images',mode);
    const result=action(tx.objectStore('images'));
    tx.oncomplete=()=>resolve(result?.result);
    tx.onabort=()=>reject(tx.error||new Error('壁纸存储失败'));
  });
}
const wallReady=wallTransaction(store=>{
  for(const key of Object.keys(wallTitles))store.get(key).onsuccess=event=>{wallActive[key]=event.target.result;};
  return store.getAll(IDBKeyRange.bound('thumb:','thumb;'));
}).then(rows=>{
  wallThumbs=rows.reverse();
  applyTheme();
  if(overlayKind==='settings')refreshSettings();
}).catch(()=>toast('壁纸库暂时不可用'));
async function saveThemeWall(key,url){
  await wallReady;
  await wallTransaction(store=>url?store.put(url,key):store.delete(key),'readwrite');
  wallActive[key]=url;
  applyTheme();
  if(overlayKind==='settings')refreshSettings();
}
async function importWallPhoto(file){
  const image=await createImageBitmap(file);
  try{
    const resize=side=>{
      const k=Math.min(1,side/Math.max(image.width,image.height));
      const canvas=document.createElement('canvas');
      canvas.width=Math.max(1,Math.round(image.width*k));
      canvas.height=Math.max(1,Math.round(image.height*k));
      canvas.getContext('2d').drawImage(image,0,0,canvas.width,canvas.height);
      return canvas.toDataURL('image/jpeg',0.91);
    };
    const id=Date.now()+'-'+generateUUID(),thumb={id,src:resize(320)},source=resize(2400);
    await wallTransaction(store=>{
      const count=store.count(IDBKeyRange.bound('thumb:','thumb;'));
      count.onsuccess=()=>{
        if(count.result>=wallLibraryLimit){store.transaction.abort();return;}
        store.add(source,'photo:'+id);
        store.add(thumb,'thumb:'+id);
      };
    },'readwrite');
    wallThumbs.unshift(thumb);
  }finally{image.close();}
}
function addWallPhotos(){
  if(wallImporting||wallThumbs.length>=wallLibraryLimit)return;
  const input=document.createElement('input');
  input.type='file';input.accept='image/*';input.multiple=true;
  input.onchange=async()=>{
    wallImporting=true;
    try{
      await wallReady;
      for(const file of input.files){
        if(wallThumbs.length>=wallLibraryLimit){toast('壁纸库最多保存 20 张');break;}
        try{await importWallPhoto(file);}catch{toast('导入失败，请检查图片或可用空间');}
      }
    }finally{wallImporting=false;refreshSettings();}
  };
  input.click();
}
function wallPhotoMenu(id){
  const items=Object.entries(wallTitles).map(([key,title])=>[title,'image',async()=>{
    try{
      const src=await wallTransaction(store=>store.get('photo:'+id));
      if(!src)throw new Error('找不到图片');
      openWallpaperCrop(src,key);
    }catch(err){errorToast(err);}
  }]);
  items.push([null],['删除','trash',()=>confirmAction('从壁纸库删除这张图片？','已应用的壁纸和系统相册原图会保留。',async()=>{
    try{
      await wallTransaction(store=>{store.delete('photo:'+id);store.delete('thumb:'+id);},'readwrite');
      wallThumbs=wallThumbs.filter(x=>x.id!==id);
      if(overlayKind==='settings')refreshSettings();
    }catch(err){errorToast(err);}
  }),true]);
  menu('此壁纸作用于',items);
}
function wallpaperSection(){
  const rows=Object.entries(wallTitles).map(([key,title])=>{
    const items=[['选择图片','image',()=>pickWallpaper(key)]];
    if(wallActive[key])items.push(['清除图片壁纸','trash',()=>saveThemeWall(key,'').catch(errorToast),true]);
    const other=oppositeWall(key);
    const state=wallActive[key]?'已设置':wallActive[other]?
      (other.endsWith('-dark')?'沿用深色':'沿用浅色'):'沿用通用壁纸';
    return listRow(title,'image',()=>menu(title,items),'<small class="row-value">'+state+'</small>');
  }).join('');
  const photos=wallThumbs.slice(0,wallExpanded?wallLibraryLimit:8).map(({id,src})=>
    button('<img alt="" src="'+src+'">',()=>wallPhotoMenu(id),'wall-thumb','设置壁纸')).join('');
  return '<div class="group-label">壁纸</div><div class="group">'+wallpaperRow()+rows+wallpaperScopeRow()+
    '<div class="wall-library"><div class="wall-library-head"><strong>壁纸库</strong>'+
    (wallThumbs.length>8?button(wallExpanded?'收起':'查看全部 ('+wallThumbs.length+')',()=>{wallExpanded=!wallExpanded;refreshSettings();},'accent'):'<small>'+wallThumbs.length+'/20</small>')+
    (wallThumbs.length<20?button(wallImporting?'导入中…':'＋ 添加图片',addWallPhotos,'accent'):'')+
    '</div><small>最多保存 20 张，点击缩略图设置壁纸或删除。</small><div class="wall-grid">'+photos+'</div></div></div>';
}

function wallImageKey(slot){return slot==='l'?'libraryWallpaperLandscape':'libraryWallpaper';}
async function setWallpaperImage(slot,url){
  if(wallBusy)return false;
  wallBusy=true;
  try{
    prefs[wallImageKey(slot)]=url;
    savePrefs();
    if(overlayKind==='settings')refreshSettings();
    return true;
  }catch(err){errorToast(err);return false;}
  finally{wallBusy=false;}
}
function wallpaperRow(){
  const v=!!prefs.libraryWallpaper, l=!!prefs.libraryWallpaperLandscape;
  const state=[v?'竖屏已设置':'竖屏未设置',l?'横屏已设置':'横屏未设置'].join(' · ');
  const items=[
    ['选择竖屏图片','image',()=>pickWallpaper('p')],
    ['选择横屏图片','image',()=>pickWallpaper('l')],
  ];
  if(v)items.push(['清除竖屏壁纸','trash',()=>setWallpaperImage('p',''),true]);
  if(l)items.push(['清除横屏壁纸','trash',()=>setWallpaperImage('l',''),true]);
  return `<button type="button" class="list-row" aria-label="壁纸" ${bind(()=>menu('壁纸',items))}><span class="list-label"><strong>通用壁纸</strong><small>${e(state)}</small></span>${icon('chevron')}</button>`;
}

// 壁纸默认只铺「我的」页；打开这个开关才铺到其他板块页（推荐/精选/漫游/搜索）。
function wallpaperScopeRow(){
  return `<label class="list-row"><span class="list-label"><strong>壁纸用于其他板块页</strong><small>关闭时只在“我的”页显示</small></span><input class="toggle" type="checkbox" aria-label="壁纸用于其他板块页" ${prefs.libraryWallpaperAllTabs?'checked':''} ${bindChange(ev=>{prefs.libraryWallpaperAllTabs=ev.target.checked;prefs.libraryWallpaperAllTabsUserTouched=true;savePrefs();applyTheme();})}></label>`;
}

function pickWallpaper(key){
  const input=document.createElement('input');
  input.type='file';input.accept='image/*';input.style.display='none';
  document.body.append(input);
  const done=()=>{input.remove();};
  input.addEventListener('change',()=>{
    const file=input.files&&input.files[0];
    done();
    if(!file)return;
    const reader=new FileReader();
    reader.onload=()=>openWallpaperCrop(String(reader.result||''),key);
    reader.onerror=()=>toast('读不到这张图片');
    reader.readAsDataURL(file);
  });
  input.click();
}

function openWallpaperCrop(src,key){
  if(!src)return;
  wallState=null;
  const label=wallTitles[key]||(key==='l'?'主页横屏壁纸':'主页竖屏壁纸');
  // showOverlay(kind, body, {title,onDone})：body 在前，选项在后
  showOverlay('wallpaper',
    `<div class="wall-crop"><p class="wall-hint">双指缩放、拖动调整，框里就是壁纸显示的范围</p><div class="wall-stage"><div class="wall-frame"><img class="wall-img" src="${src}" alt=""></div></div></div>`,
    {title:label,onDone:async()=>{
      const url=bakeWallpaper();
      if(!url){toast('裁剪失败，换一张试试');return;}
      if(wallTitles[key]){
        try{await saveThemeWall(key,url);closeOverlay();}catch(err){errorToast(err);}
        return;
      }
      if(!await setWallpaperImage(key,url))return;
      // 关掉裁剪面板和它下面那层设置，直接回「我的」页看效果（closeOverlay 恢复设置那层时会顺带 render）
      closeOverlay();closeOverlay();
    }});
  requestAnimationFrame(()=>initWallCrop(key[0]));
}

function initWallCrop(key){
  const stage=document.querySelector('.wall-stage'),frame=document.querySelector('.wall-frame'),img=document.querySelector('.wall-img');
  if(!stage||!frame||!img)return;
  // 框按目标方向取屏幕长边比短边：竖屏壁纸裁竖的，横屏壁纸就算此刻拿着竖屏也裁横的
  const long=Math.max(innerWidth,innerHeight),short=Math.min(innerWidth,innerHeight);
  const ratio=key==='l'?long/short:short/long;
  const availW=Math.max(120,Math.min(stage.clientWidth,window.innerWidth-56));
  const availH=Math.max(160,Math.min(window.innerHeight*0.68,700));
  let w=availW,h=w/ratio;
  if(h>availH){h=availH;w=h*ratio;}
  frame.style.width=`${Math.round(w)}px`;frame.style.height=`${Math.round(h)}px`;
  const fit=()=>{
    const W=frame.clientWidth,H=frame.clientHeight;
    const iw=img.naturalWidth||W,ih=img.naturalHeight||H;
    const base=Math.max(W/iw,H/ih);
    wallState={frame,img,W,H,dw:iw*base,dh:ih*base,scale:1,tx:0,ty:0};
    img.style.width=`${wallState.dw}px`;img.style.height=`${wallState.dh}px`;
    applyWall();
  };
  if(img.complete&&img.naturalWidth)fit();else img.addEventListener('load',fit,{once:true});
  bindWallGestures(frame);
}

function applyWall(){
  if(!wallState)return;
  const {img,scale,tx,ty}=wallState;
  img.style.transform=`translate(calc(-50% + ${tx}px), calc(-50% + ${ty}px)) scale(${scale})`;
}

function clampWall(){
  if(!wallState)return;
  const {W,H,dw,dh,scale}=wallState;
  const mx=Math.max(0,(dw*scale-W)/2),my=Math.max(0,(dh*scale-H)/2);
  wallState.tx=Math.min(mx,Math.max(-mx,wallState.tx));
  wallState.ty=Math.min(my,Math.max(-my,wallState.ty));
}

function bindWallGestures(frame){
  const pts=new Map();
  let start=null;
  const snapshot=()=>{
    const list=[...pts.values()];
    if(!list.length){start=null;return;}
    start={tx:wallState.tx,ty:wallState.ty,scale:wallState.scale,
      cx:list.reduce((a,p)=>a+p.x,0)/list.length,
      cy:list.reduce((a,p)=>a+p.y,0)/list.length,
      dist:list.length>1?Math.hypot(list[0].x-list[1].x,list[0].y-list[1].y):0};
  };
  frame.addEventListener('pointerdown',e=>{
    if(!wallState)return;
    frame.setPointerCapture(e.pointerId);
    pts.set(e.pointerId,{x:e.clientX,y:e.clientY});
    snapshot();
  });
  frame.addEventListener('pointermove',e=>{
    if(!wallState||!pts.has(e.pointerId)||!start)return;
    pts.set(e.pointerId,{x:e.clientX,y:e.clientY});
    const list=[...pts.values()];
    if(list.length===1){
      wallState.tx=start.tx+(list[0].x-start.cx);
      wallState.ty=start.ty+(list[0].y-start.cy);
    }else if(list.length>1&&start.dist>4){
      const d=Math.hypot(list[0].x-list[1].x,list[0].y-list[1].y);
      wallState.scale=Math.min(4,Math.max(1,start.scale*d/start.dist));
    }
    clampWall();applyWall();
  });
  const lift=e=>{pts.delete(e.pointerId);snapshot();};
  frame.addEventListener('pointerup',lift);
  frame.addEventListener('pointercancel',lift);
  frame.addEventListener('wheel',e=>{
    if(!wallState)return;
    e.preventDefault();
    wallState.scale=Math.min(4,Math.max(1,wallState.scale*(e.deltaY<0?1.08:1/1.08)));
    clampWall();applyWall();
  },{passive:false});
}

function bakeWallpaper(){
  if(!wallState)return '';
  const {img,W,H,dw,dh,scale,tx,ty}=wallState;
  const outW=Math.min(1080,Math.max(720,Math.round(W*1.5)));
  const k=outW/W,outH=Math.max(1,Math.round(H*k));
  const cv=document.createElement('canvas');cv.width=outW;cv.height=outH;
  const ctx=cv.getContext('2d');
  ctx.translate(outW/2+tx*k,outH/2+ty*k);
  ctx.scale(scale*k,scale*k);
  try{ctx.drawImage(img,-dw/2,-dh/2,dw,dh);}catch(err){return '';}
  return cv.toDataURL('image/jpeg',0.78);
}

function toggleRow(label,key,after,defaultValue=false){return `<label class="list-row"><span>${e(label)}</span><input class="toggle" type="checkbox" aria-label="${e(label)}" ${(prefs[key]??defaultValue)?'checked':''} ${bindChange(ev=>{prefs[key]=ev.target.checked;savePrefs();if(after)after();})}></label>`;}
// 音质七档：与 iOS / 备用源码 MeloX 同序同值，level 直接发给 /song/enhance/player/url/v1。
const QUALITY_OPTIONS=[['standard','标准'],['exhigh','极高'],['lossless','无损'],['hires','Hi-Res'],['jyeffect','高清环绕声'],['sky','沉浸环绕声'],['jymaster','超清母带']];
// QQ 音乐实际官方音质六档（对应 M500/C400, M800, F000, RS01, Q000, AI00）。
const QQ_QUALITY_OPTIONS=[['standard','标准'],['exhigh','HQ 高品质'],['lossless','SQ 无损'],['hires','Hi-Res'],['sky','臻品全景声'],['jymaster','臻品母带 2.0']];
// 酷狗音乐实际可用四档、汽水音乐实际可用四档、波点音乐实际可用三档（128k/320k/2000kflac）。
const KUGOU_QUALITY_OPTIONS=[['standard','标准'],['exhigh','极高'],['lossless','无损'],['hires','Hi-Res']];
const QISHUI_QUALITY_OPTIONS=KUGOU_QUALITY_OPTIONS;
const BODIAN_QUALITY_OPTIONS=[['standard','标准'],['exhigh','极高'],['lossless','无损']];
// 设置里的顺序必须与底栏从左到右一致：直接复用 navigationTabs 的排序结果
const SECTION_DEFS=[['home','推荐','showHome'],['explore','精选','showExplore'],['fm','漫游','showFM'],['search','搜索','showSearch'],['library','我的','showLibrary']];
// 三个点：点开是「移到顶部 / 上移 / 下移 / 移到底部」，不再用手势拖动。
function renameButton(prop,key,label){return button(icon('more'),()=>openRowMoveMenu(prop,key,label),'row-menu',`排序：${e(label)}`);}
function currentOrder(prop){
  const defs=prop==='tabOrder'?SECTION_DEFS.map(d=>d[0]):LIBRARY_ROWS.map(r=>r[0]);
  const cur=prefs[prop];
  if(prop==='libraryOrder')return normalizeLibraryOrder(cur,LIBRARY_ROWS);
  return Array.isArray(cur)&&cur.length?cur.slice():defs.slice();
}
function moveRow(prop,key,move){
  const order=prop==='homeFeedOrder'?homeFeedOrderList():currentOrder(prop);const i=order.indexOf(key);
  if(i<0)return;
  if(move==='top'){if(i===0)return;order.splice(i,1);order.unshift(key);}
  else if(move==='up'){if(i===0)return;[order[i-1],order[i]]=[order[i],order[i-1]];}
  else if(move==='down'){if(i===order.length-1)return;[order[i+1],order[i]]=[order[i],order[i+1]];}
  else{if(i===order.length-1)return;order.splice(i,1);order.push(key);}
  if(prop==='homeFeedOrder'){
    homeFeedStore('homeFeedOrder',order.join(','));
    refreshSettings();
    refreshHomeFeed();
    return;
  }
  prefs[prop]=order;savePrefs();
  refreshSettings();
  if(prop==='tabOrder')renderChrome();
  if(route.kind==='library')render();
}
function openRowMoveMenu(prop,key,label){
  menu(`排序：${label}`,[['移到顶部','upTo',()=>moveRow(prop,key,'top')],['上移','up',()=>moveRow(prop,key,'up')],['下移','down',()=>moveRow(prop,key,'down')],['移到底部','downTo',()=>moveRow(prop,key,'bottom')]]);
}
function refreshLibraryActions(){
  tabViewCache.delete('library');
  if(route.kind==='library')void render();
}
function sectionRows(){
  const order=(Array.isArray(prefs.tabOrder)&&prefs.tabOrder.length)?prefs.tabOrder:SECTION_DEFS.map(d=>d[0]);
  // tabOrder 里可能存偏好键（showHome…）也可能存板块 id（home…），两种都认
  const rank=d=>{let i=order.indexOf(d[2]);if(i<0)i=order.indexOf(d[0]);return i<0?order.length+1:i;};
  const expTitle=isExtraMode()?'探索':'精选';
  return `<div class="sp-sub-group-label">播放控制条</div><div class="group">${playerControlBarSettingsRows()}</div><div class="sp-sub-group-label">底栏</div><div class="group">${bottomStyleRow()}${toggleRow('底栏文字','tabLabels',()=>{applyTheme();refreshSettings();})}${selectRow('底栏图标粗细','bottomBarIconWeight',[['thin','细'],['bold','粗']],()=>{renderChrome();refreshSettings();},prefs.bottomBarIconWeight||'thin')}</div><div class="group" data-order="tabOrder" style="margin-top:6px">${[...SECTION_DEFS].sort((a,b)=>rank(a)-rank(b)).map(([id,label,key])=>homeSectionToggle(id==='explore'?expTitle:label,key,id)).join('')}</div>`;
}
function sectionAreaPreviewHTML(area){
  let body='';
  if(area==='dock'){
    const tabs=navigationTabs(prefs);
    const showLabels=!!prefs.tabLabels;
    const dockLayout=prefs.dockLayout||'';
    const isSolid=dockLayout==='solid';
    const isLyrics=dockLayout==='lyrics'||(!dockLayout&&prefs.lyricBar);
    const showProg=!!prefs.miniPlayerProgress;
    const showSkip=prefs.miniPlayerTrackButtons!==false;
    const showBarLyrics=!!prefs.miniPlayerLyrics;
    const line1=showBarLyrics?'我遇见谁 会有怎样的对白':'遇见';
    const line2=showBarLyrics?'遇见 · 孙燕姿 · The Moment':'孙燕姿 · The Moment';
    const btns=(showSkip?icon('previous'):'')+icon('play')+(showSkip?icon('next'):'')+icon('queue');
    const mini=`<div class="sp-mini${isSolid?' is-solid':''}">${showProg?'<i class="sp-mini-fill"></i>':''}<span class="sp-mini-art" style="background:linear-gradient(135deg,#f0b885,#b8735c);color:#fff;font-weight:700;font-size:12px">遇</span><span class="sp-mini-meta"><strong>${line1}</strong><small>${line2}</small></span><span class="sp-mini-btns">${btns}</span></div>`;
    const tabItems=tabs.map(([k,label,ic],i)=>`<span class="sp-tab${i===tabs.length-1?' active':''}">${icon(ic)}${showLabels?`<small>${e(label)}</small>`:''}</span>`).join('');
    if(isLyrics){
      body=`${mini}<div class="sp-lyric-row"><div class="sp-lyric-pill sp-align-${e(prefs.lyricAlignMode||'center')}">我遇见谁 会有怎样的对白</div><span class="sp-avatar-pill">${icon('user')}</span></div>`;
    }else{
      body=`<div class="sp-dock-wrap${isSolid?' is-solid':''}">${mini}<div class="sp-tabs${isSolid?' is-solid':''}">${tabItems}</div></div>`;
    }
  }else if(area==='recommend'){
    const grouping=prefs.homeFeedGrouping||'horizontal';
    const order=(typeof prefs.homeFeedOrder==='string'&&prefs.homeFeedOrder?prefs.homeFeedOrder.split(','):['netease','qq','kugou','qishui','bodian','spotify','applemusic']);
    const meta={
      netease:['网易云音乐','网易云','linear-gradient(90deg,#fa6b66,#cc1c2e)'],
      qq:['QQ 音乐','QQ 音乐','linear-gradient(90deg,#40d17d,#9ed138)'],
      kugou:['酷狗音乐','酷狗','linear-gradient(90deg,#4d9efa,#7a6beb)'],
      qishui:['汽水音乐','汽水','linear-gradient(90deg,#38cc8f,#0f9461)'],
      bodian:['波点音乐','波点','linear-gradient(90deg,#facc47,#c78a0f)'],
      spotify:['Spotify','Spotify','linear-gradient(90deg,#4acb76,#12803a)'],
      applemusic:['Apple Music','Apple Music','linear-gradient(90deg,#ff5e76,#b80f2e)']
    };
    if(grouping==='fullScreen'){
      body=`<div class="sp-title">推荐</div><div class="sp-feed-cards">${order.filter(k=>meta[k]).map(k=>`<div class="sp-feed-card" style="background:${meta[k][2]}"><strong>${meta[k][0]}</strong><span class="sp-feed-arrow">›</span></div>`).join('')}</div>`;
    }else{
      body=`<div class="sp-title">推荐</div><div class="sp-feed-pills">${order.filter(k=>meta[k]).map((k,i)=>`<span class="sp-feed-pill${i===0?' active':''}">${meta[k][1]}</span>`).join('')}</div>`;
    }
  }else if(area==='library'){
    const base=platformLibraryRows();
    const order=normalizeLibraryOrder(prefs.libraryOrder,base);
    const rank=k=>{const i=order.indexOf(k);return i<0?order.length+1:i;};
    const rows=[...base].sort((a,b)=>rank(a[0])-rank(b[0])).filter(([,,,flag])=>prefs[flag]!==false);
    body=`<div class="sp-sub-title">我的音乐</div><div class="sp-lib-card">${rows.length?rows.map(([,label,ic])=>`<div class="sp-lib-row"><span class="sp-lib-ic">${icon(ic||'music')}</span><strong>${e(label)}</strong><span class="sp-chev">›</span></div>`).join(''):'<div class="sp-empty">已全部关闭</div>'}</div>`;
  }else{
    const acc=prefs.showQuickAccount!==false,msg=prefs.showQuickMessages!==false,srch=prefs.showQuickSearch!==false;
    body=`<div class="sp-top-bar"><div class="sp-top-pill">${acc?icon('user'):''}${msg?icon('chat'):''}${srch?icon('search'):''}${icon('gear')}</div></div><div class="sp-title">我的</div><div class="sp-profile-card"><span class="sp-profile-av">${icon('user')}</span><div><strong>我的账号</strong><small>非壁纸状态下的顶栏与主页样式</small></div></div>`;
  }
  return `<div class="sp-inline-preview"><div class="sp-canvas">${body}</div></div>`;
}
function librarySectionRows(){
  const base=platformLibraryRows();
  const order=normalizeLibraryOrder(prefs.libraryOrder,base);
  const rank=k=>{const i=order.indexOf(k);return i<0?order.length+1:i;};
  return `<div class="group" data-order="libraryOrder">${[...base].sort((a,b)=>rank(a[0])-rank(b[0])).map(([id,label,,flag])=>`<div class="list-row section-row" data-key="${flag}" data-order-key="${id}"><label class="section-label"><span>${e(label)}</span><input class="toggle" type="checkbox" aria-label="${e(label)}" ${prefs[flag]!==false?'checked':''} ${bindChange(ev=>{prefs[flag]=ev.target.checked;savePrefs();})}></label>${renameButton('libraryOrder',id,label)}</div>`).join('')}</div>`;
}
function homeSectionToggle(label,key,orderKey){
  // 五个板块都可以关；全关时页面兜底到「我的」，底栏按 0 个板块处理。
  return `<div class="list-row section-row" data-key="${key}" data-order-key="${orderKey||key}"><label class="section-label"><span>${e(label)}</span><input class="toggle" type="checkbox" aria-label="${e(label)}" ${prefs[key]?'checked':''} ${bindChange(async ev=>{
    prefs[key]=ev.target.checked;
    savePrefs();
    if(overlayKind==='settings')refreshSettings();
    if(!navigationTabs(prefs).some(([k])=>k===tab)){tab=navigationTabs(prefs)[0]?.[0]||'library';history=[];route={kind:tab};await render();}
    else renderChrome();
  })}></label>${renameButton('tabOrder',orderKey||key,label)}</div>`;
}
let selecting=false,picked=new Set(),settingsSearchQuery='';
let settingsCategory='',settingsHomeScroll=0,settingsResultsScroll=0;
const settingsScrollByCategory=new Map();
function rememberSettingsPosition(){
  if(overlayKind!=='settings')return;
  const body=$('#overlay .sheet-body');
  if(!body)return;
  const index=body.querySelector('.settings-index');
  if(index){
    if(settingsSearchQuery.trim())settingsResultsScroll=index.scrollTop;
    else settingsHomeScroll=index.scrollTop;
  }else if(settingsCategory)settingsScrollByCategory.set(settingsCategory,body.scrollTop);
}
function settingsIndexScroll(){
  return settingsSearchQuery.trim()?settingsResultsScroll:settingsHomeScroll;
}
const expandedSettingsGroups=new Set();
const settingsCatalog=[
  ["accounts","账号管理","user","#3478ea","当前账号|个人简介,添加账号|切换账号 退出登录 重新登录,导出登录数据|剪贴板,导入登录数据|剪贴板,导出配置文件|配置 备份 设置,导入配置文件|配置 恢复 设置"],
  ["car","车机设置","eq","#337dc7","Android Auto|车载 AA,AA 歌词|AA 歌词布局 歌词延迟 间奏,网络恢复后重试播放|断网 车机"],
  ["playback","播放与音效","music","#ed4563","播放来源|音源模式 路径优先 官方,Wi-Fi 音质|无损 Hi-Res wifi,移动数据音质|蜂窝,下载音质,本地优先|下载 离线文件 播放音质,自动续播|主动暂停时不续播,允许与其他应用同时播放|共同播放 混音播放,提前预加载|预加载 缓存 队列,仅 Wi-Fi|移动数据 流量 预加载,音效|均衡器 EQ,睡眠定时|定时关闭,自动混音|智能衔接 淡入淡出 mix"],
  ["sources","音源管理","fm","#e58221","自定义音源|脚本 导入"],
  ["appearance","主页外观与壁纸","album","#645ad7","主题|浅色 深色 跟随系统,主页风格|列表主页 大图主页 我的页风格,全局玻璃以及壁纸|液态玻璃 我的页玻璃,壁纸|浅色壁纸 深色壁纸 壁纸库 自定义壁纸 图片 横屏壁纸 竖屏壁纸 壁纸用于其他板块页,玻璃样式|自建玻璃 高透磨砂 清透玻璃 原生磨砂,平台主题色,主界面环境色|背景色强度,全局字体大小|缩放"],
  ["sections","底栏与板块","grid","#3478ea","底栏风格|板块管理 底栏管理 底栏和播放控制条 双播放器底栏 竖式底栏 Safari底栏 歌词底栏 仅板块底栏,播放控制条进度条美化|播放控制器进度条美化 播放控制器进度 迷你播放器进度 进度填充 播放控制条,播放控制条切歌按钮|播放控制器切歌按钮 控制器切歌按钮 切歌按钮 上一首 下一首 播放控制条,播放控制条歌词|迷你播放器歌词 控制条歌词 歌词 播放控制条,底栏图标粗细,底栏文字,底栏歌词对齐,推荐页板块|分组方式 横屏分组 QQ音乐 网易云 酷狗 汽水 波点,我的音乐板块|最近播放 每日推荐 我的收藏 我的下载 音乐云盘 听歌排行,主页歌单展示|创建的歌单 收藏的歌单 我喜欢的音乐 其他已登录账号,右上角功能管理|切换账号 搜索按钮 私信"],
  ["player","播放器与歌单风格","play","#e94c43","动态封面,Apple Music播放器|AppleMusic 播放器风格,副歌定位|副歌 高潮 定位点 区域 进度条,底部常用功能管理|底部按钮 液态按钮 扁平化,竖屏歌单封面风格|经典 渐变,横屏歌单封面风格|Cover Flow 流光"],
  ["general","通用","gear","#7c8390","语言|简体中文 英语 跟随系统 Language English Chinese,触控反馈|振动,冷启动板块|启动页,听歌时长上报|网易云 QQ 汽水 酷狗 官方 时长 同步 打卡,点击搜索自动弹出键盘|搜索 键盘 自动聚焦,播放时播放器页面屏幕常亮|常亮 息屏 锁屏,Android Auto|车载 车机"],
  ["storage","存储空间","download","#df8828","缓存管理|清除缓存,已下载"],
  ["about","关于","shield","#7c8390","关于 Antunes|版本 更新,开源许可"]
].map(([id,title,glyph,color,terms])=>({id,title,glyph,color,terms:terms.split(',')}));
function settingsIndexHTML(){
  const current=isExtraMode()?extraAccount:loggedIn?account:isQQMode()?qqAccount:null;
  const avatar=current?.avatarUrl?cover(current.avatarUrl,'settings-avatar'):icon('navUser','settings-avatar');
  const identity=current?platformFullName(activePlatform()):'账号管理';
  const name=current?.nickname||(current?'当前账号':'登录或添加账号');
  const groups=[['playback','sources'],['appearance','sections','player'],['general','storage','about']];
  const row=(c,target='')=>{
    const value=target?c.title:c.id==='about'?APP_VERSION:'';
    return `<button type="button" class="settings-link" data-category="${c.id}" data-target="${e(target)}">
      <span class="settings-symbol" style="background:${c.color}">${icon(c.glyph)}</span>
      <span>${e(target||c.title)}</span><small>${e(value)}</small>${icon('chevron','chevron')}</button>`;
  };
  const q=settingsSearchQuery.toLowerCase().replace(/\s/g,'');
  if(q){
    const tr=window.__tr||(s=>s);
    const hits=settingsCatalog.flatMap(c=>{
      const matches=c.terms.filter(t=>(t+tr(t.split('|')[0])).toLowerCase().replace(/\s/g,'').includes(q));
      if(!matches.length&&(c.title+tr(c.title)).toLowerCase().replace(/\s/g,'').includes(q))return [row(c)];
      return matches.map(t=>row(c,t.split('|')[0]));
    });
    return hits.length?'<div class="group">'+hits.join('')+'</div>':'<div class="empty settings-search-empty">未找到匹配设置</div>';
  }
  return `<div class="group"><button type="button" class="settings-link settings-profile" data-category="accounts">
    ${avatar}<span><strong>${e(name)}</strong><small>${e(identity)}</small></span>${icon('chevron','chevron')}</button></div>`+
    groups.map(ids=>'<div class="group">'+ids.map(id=>row(settingsCatalog.find(c=>c.id===id))).join('')+'</div>').join('');
}
function fitSettingsKeyboard(){
  const viewport=window.visualViewport;
  const home=document.querySelector('.settings-sheet>.settings-home');
  if(!viewport||!home)return;
  // 部分 WebView 只缩小可视区域，已由系统调整窗口高度时无需再次避让。
  const inset=Math.max(0,Math.round(innerHeight-viewport.height-viewport.offsetTop));
  home.style.setProperty('--settings-keyboard',inset+'px');
}
function setupSettingsSearch(body){
  for(const group of body.querySelectorAll('details[data-section-group]')){
    group.ontoggle=()=>{
      if(!group.isConnected)return;
      if(group.open)expandedSettingsGroups.add(group.dataset.sectionGroup);
      else expandedSettingsGroups.delete(group.dataset.sectionGroup);
    };
  }
  const input=body.querySelector('#settings-search-input');
  body.classList.toggle('settings-home',!!input);
  if(!input)return;
  fitSettingsKeyboard();
  const clear=body.querySelector('.settings-search-clear'),index=body.querySelector('.settings-index');
  const cancel=body.querySelector('.settings-search-cancel');
  clear.hidden=!input.value;
  cancel.hidden=document.activeElement!==input;
  input.onfocus=()=>{cancel.hidden=false;};
  input.onblur=ev=>{if(ev.relatedTarget!==cancel)cancel.hidden=true;};
  cancel.onblur=()=>{cancel.hidden=document.activeElement!==input;};
  for(const button of [clear,cancel])button.onpointerdown=ev=>ev.preventDefault();
  function search(){
    if(!settingsSearchQuery.trim())settingsHomeScroll=index.scrollTop;
    settingsSearchQuery=input.value;
    settingsResultsScroll=0;
    clear.hidden=!settingsSearchQuery;
    index.innerHTML=settingsIndexHTML();
    index.scrollTop=settingsIndexScroll();
  }
  cancel.onclick=()=>{
    input.value='';
    search();
    input.blur();
    cancel.hidden=true;
  };
  input.oninput=search;
  clear.onclick=()=>{input.value='';search();input.focus();};
  index.onclick=ev=>{
    const row=ev.target.closest('[data-category]');
    if(!row)return;
    rememberSettingsPosition();
    input.blur();
    const {category,target}=row.dataset;
    if(category==='about')return target==='开源许可'?openLicenses():openAbout();
    if(category==='storage'){
      if(target==='已下载'){closeOverlay(true);navigate({kind:'downloads'});return;}
      return openStorage().catch(errorToast);
    }
    showSettingsCategory(category,target);
  };
}
function locateSettingsTarget(body,target,scroll){
  if(!target)return;
  const label=({'壁纸':prefs.libraryGlass?'壁纸':'全局玻璃以及壁纸','导出登录数据':'导出','导入登录数据':'导入'})[target]||target;
  const normalize=text=>text.replace(/[“”\s]/g,'').toLowerCase();
  const title=normalize(label);
  const rows=[...body.querySelectorAll('.list-row,.group-label,.account-current-group,details[data-section-group] > summary')];
  const row=rows.find(el=>normalize(el.textContent)===title)||rows.find(el=>normalize(el.textContent).includes(title));
  if(!row)return;
  const group=row.closest('details[data-section-group]');
  if(scroll&&group){
    group.open=true;
    expandedSettingsGroups.add(group.dataset.sectionGroup);
  }
  if(scroll)body.scrollTop+=row.getBoundingClientRect().top-body.getBoundingClientRect().top-body.clientHeight/3;
  row.classList.add('settings-target');
}
function showSettingsCategory(id,target='',replace=true){
  if(replace)rememberSettingsPosition();
  settingsCategory=id;
  const title=settingsCatalog.find(c=>c.id===id)?.title||'设置';
  showOverlay('settings',settingsHTML(),{title,replace});
  const body=$('#overlay .sheet-body');
  setupSettingsSearch(body);
  const header=$('#overlay .sheet-header');
  header.querySelector('.settings-back')?.remove();
  if(id){
    header.insertAdjacentHTML('afterbegin',button(icon('back')+'设置',()=>showSettingsCategory(''),'settings-back','返回设置'));
  }
  body.scrollTop=id&&!target?(settingsScrollByCategory.get(id)||0):0;
  if(!id)body.querySelector('.settings-index').scrollTop=settingsIndexScroll();
  body.dataset.searchTarget=target;
  body.dataset.highlightUntil=String(performance.now()+1600);
  locateSettingsTarget(body,target,true);
  if(id==='sources'||id==='playback')void loadCustomSources();
  if(id==='playback')void loadPlaybackSources().then(()=>{if(overlayKind==='settings'&&settingsCategory===id)refreshSettings();}).catch(()=>{});
  if(id==='accounts')void loadSavedAccounts().catch(errorToast);
}
function refreshSettings(fromHistory=false){
  const body=overlayKind==='settings'?$('#overlay .sheet-body'):null;
  if(!body)return;
  const index=body.querySelector('.settings-index');
  // 从存储或关于页面返回时 HTML 快照不含滚动位置和输入框的实时值。
  const restored=fromHistory===true||(index&&!index.onclick);
  const y=restored?(index?settingsIndexScroll():settingsScrollByCategory.get(settingsCategory)||0):(index||body).scrollTop;
  if(!settingsCategory&&index){
    if(restored)body.querySelector('#settings-search-input').value=settingsSearchQuery;
    index.innerHTML=settingsIndexHTML();
  }else{
    body.innerHTML=settingsHTML();
  }
  setupSettingsSearch(body);
  (body.querySelector('.settings-index')||body).scrollTop=y;
  // 音源异步加载会重绘列表，恢复高亮但不打断用户滚动。
  if(settingsCategory&&performance.now()<Number(body.dataset.highlightUntil)){
    locateSettingsTarget(body,body.dataset.searchTarget,false);
  }
}
function ambientIntensityRow(){
  const percent=Math.round(Math.min(1.5,Math.max(0.5,Number(prefs.ambientIntensity)||1))*100);
  return `<label class="list-row slider-row"><span>背景色强度</span><input type="range" aria-label="背景色强度" min="50" max="150" step="10" value="${percent}" ${bindChange(ev=>{prefs.ambientIntensity=Number(ev.target.value)/100;write('preferences',prefs);const out=document.getElementById('ambient-intensity');if(out)out.textContent=Math.round(prefs.ambientIntensity*100)+'%';refreshAmbient();})}><output id="ambient-intensity">${percent}%</output></label><div class="slider-scale"><span>50%</span><span>150%</span></div>`;
}
function collectionCoverSettingsRows(){
  const choices=[['classic','经典歌单封面'],['gradient','渐变封面柔和'],['gradientDimmed','渐变封面压暗']];
  const renderCover=()=>{if(['playlist','album'].includes(route.kind))return render();};
  return selectRow('竖屏歌单封面风格','collectionCoverStyle',choices,renderCover)+
    selectRow('横屏歌单封面风格','collectionCoverStyleLandscape',[['coverFlow','Cover Flow'],...choices,['gradientFlow','渐变封面流光']],renderCover);
}
let androidAutoEnabled=false,androidAutoAvailable=false;
let carSync=Promise.resolve();
let sentCarLyrics=null,carLyricSync=Promise.resolve();
let sentLyriconKey='',lyriconSync=Promise.resolve();
function syncLyriconLyrics(){
  const t=player.queue[player.index];
  if(!t){
    if(sentLyriconKey){
      sentLyriconKey='';
      lyriconSync=lyriconSync.then(()=>native('lyriconLyrics',{id:'',name:''})).catch(()=>{});
    }
    return;
  }
  const hasLyrics=String(t.id)===String(lyricID)&&Array.isArray(lyrics)&&lyrics.length>0;
  const showTrans=prefs.translation!==false;
  const showRoma=prefs.annotation==='romaji'||prefs.annotation==='pinyin'||prefs.annotation==='jyutping';
  const key=[t.platform||'',t.id,hasLyrics?lyrics.length:0,translations.length,romaji.length,showTrans?1:0,showRoma?1:0].join(':');
  if(sentLyriconKey===key)return;
  sentLyriconKey=key;
  const matchAux=(arr,at)=>{
    if(!arr?.length)return '';
    let best='',bestDiff=250;
    for(const item of arr){
      const d=Math.abs((item.at||0)-at);
      if(d<bestDiff){bestDiff=d;best=item.text||'';}
    }
    return best;
  };
  const payload={
    id:(t.platform||'')+':'+String(t.id),
    name:t.name||'',
    artist:t.artist||'',
    duration:Math.max(0,Math.round(player.duration||t.duration||t.dt||0)),
    showTranslation:showTrans,
    showRoma:showRoma,
    lines:hasLyrics?lyrics.map((row,idx)=>{
      const begin=Math.max(0,Math.round(row.at||0));
      const nextAt=idx+1<lyrics.length?Math.round(lyrics[idx+1].at||0):0;
      const end=row.duration>0?begin+Math.round(row.duration):(nextAt>begin?nextAt:begin+4000);
      const item={begin,end,text:row.text||''};
      const tr=matchAux(translations,begin);
      if(tr)item.translation=tr;
      const rm=matchAux(romaji,begin);
      if(rm)item.roma=rm;
      if(Array.isArray(row.words)&&row.words.length){
        item.words=row.words.map(w=>({
          text:w.text||'',
          begin:Math.max(begin,Math.round(w.at||begin)),
          duration:Math.max(1,Math.round(w.duration||1))
        }));
      }
      return item;
    }):[]
  };
  lyriconSync=lyriconSync.then(()=>native('lyriconLyrics',payload)).catch(()=>{if(sentLyriconKey===key)sentLyriconKey='';});
}
let aaCanvas,aaSegmenter,aaLastInput,aaLastRows,aaBinding=null;
function aaPhraseRows(lines){
  if(lines===aaLastInput)return aaLastRows;
  if(typeof document==='undefined')return lines;
  aaCanvas??=document.createElement('canvas').getContext('2d');
  if(!aaCanvas)return lines;
  aaCanvas.font='bold 22px sans-serif';
  const width=s=>aaCanvas.measureText(s).width, limit=368;
  const result=[];
  for(let i=0;i<lines.length;i++){
    const line=lines[i],raw=String(line.text??''),text=raw.trim();
    if(!text||width(text)<=limit){result.push(line);continue;}
    const chunks=[];
    let buffer='';
    const flush=()=>{if(buffer.trim())chunks.push(buffer.trim());buffer='';};
    aaSegmenter??=new Intl.Segmenter(undefined,{granularity:'grapheme'});
    const units=[];
    for(const {segment:g} of aaSegmenter.segment(text)){
      const prev=units.at(-1)||'';
      if(prev&&(/^[\p{Script=Latin}\d’'\-]+$/u.test(prev+g)||/^[，。！？、；：,.!?;:…）”]$/u.test(g)))units[units.length-1]+=g;
      else units.push(g);
    }
    const goal=width(text)/Math.ceil(width(text)/limit);
    const pauses=new Set();
    const timed=line.words||[];
    let consumed=0,chars=0;
    for(let k=0;k+1<timed.length;k++){
      const syllable=timed[k];consumed+=String(syllable.text||'').length;
      if(timed[k+1].at-syllable.at-syllable.duration>=200)pauses.add(consumed);
    }
    for(const unit of units){
      if(buffer&&pauses.has(chars)&&width(buffer)>=goal*.64)flush();
      chars+=unit.length;
      if(buffer&&width(buffer+unit)>limit)flush();
      if(width(unit)>limit){
        for(const {segment:g} of aaSegmenter.segment(unit)){
          if(width(buffer+g)>limit)flush();
          buffer+=g;
        }
      }else buffer+=unit;
      if(/[，。！？、；：,.!?;:…]$/u.test(buffer)&&width(buffer)>=goal*.72)flush();
      else if(/\s$/u.test(unit)&&width(buffer)>=goal*.94)flush();
      else if(/[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}]/u.test(unit)&&width(buffer)>=goal&&width(text.slice(chars))>=goal*.48&&!/^[，。！？、；：,.!?;:…）”]/u.test(text.slice(chars)))flush();
    }
    flush();
    const start=line.at,span=Math.max(1,Math.min(lines[i+1]?.at-start||Infinity,line.duration||6500));
    const words=line.words||[];
    let offset=0,last=start-1;
    for(let j=0;j<chunks.length;j++){
      const part=chunks[j],pos=raw.indexOf(part,offset);
      offset=pos+part.length;
      let at=start;
      if(j){
        at=start+Math.round(span*pos/raw.length);
        let n=0;
        for(const w of words){
          n+=w.text.length;
          if(n>pos){if(w.at>last&&w.at<start+span)at=w.at;break;}
        }
        at=Math.max(last+1,Math.min(at,start+span-(chunks.length-j)));
      }
      if(at>=start+span){result[result.length-1].text+=' '+part;continue;}
      result.push({at,text:part});last=at;
    }
  }
  aaLastInput=lines;aaLastRows=result;
  return result;
}
function dualRows(lines,mode='trio'){
  if(typeof Intl.Segmenter==='function')lines=aaPhraseRows(lines);
  const rows=lines.map(r=>[r.at,String(r.text??'').replace(/[\x1e\x1f\r\n]/g,' ').trim(),'']);
  let ahead=null,after=null;
  for(let i=rows.length-1;i>=0;i--){
    const row=rows[i];
    if(!row[1])continue;
    const near=ahead&&ahead[0]>row[0]&&ahead[0]-row[0]<=12000;
    if(mode==='trio'){
      const more=near&&after&&after[0]>ahead[0]&&after[0]-ahead[0]<=12000;
      row[2]=near?'\n'+ahead[1]+'\x1f'+(more?after[1]:'\u200b'):'';
    }else if(near&&mode==='break'){
      row[2]='\n'+ahead[1];
    }
    after=ahead;ahead=row;
  }
  return rows;
}
function carNumber(v,lo,hi,def=0){
  return v!=null&&Number.isFinite(+v)?Math.max(lo,Math.min(hi,+v)):def;
}
function timedCarRows(lines,mode,offset,breaks,duration){
  const rows=dualRows(lines,mode),out=[];
  const meta=new Map(lines.map(l=>[l.at,l]));
  for(let i=0;i<rows.length;i++){
    const [start,text,next]=rows[i],end=rows[i+1]?.[0]??duration;
    const at=Math.max(0,start+offset);
    if(out.at(-1)?.[0]===at)out.pop();
    out.push([at,text,next]);
    if(breaks&&text&&end-start>12000){
      const line=meta.get(start);
      const tail=line?.words?.at(-1);
      const hold=Math.max(6000,line?.duration||0,tail?tail.at+tail.duration-start:0);
      if(hold+1500<end-start)out.push([start+offset+hold,'','']);
    }
  }
  return out;
}
if(typeof document!=='undefined')document.addEventListener('visibilitychange',()=>{
  if(!document.hidden&&player.carConnected){sentCarLyrics=null;syncCarLyrics();}
});
function syncCarLyrics(){
  syncLyriconLyrics();
  const t=player.queue[player.index];
  if(!player.carConnected||!t){aaBinding=sentCarLyrics=null;return;}
  const deck=player.deck??0,id=String(t.id),platform=t.platform||'';
  const enabled=prefs.aaDual!==false&&prefs.miniPlayerLyrics!==false;
  const mode=prefs.aaLayout||'trio';
  const offset=carNumber(prefs.carOffset,-2000,2000,0),breaks=prefs.carBreaks!==false;
  const duration=player.duration||t.duration||0;
  const key=JSON.stringify([deck,platform,id,trackLyricSourceKey(t),enabled,mode,offset,breaks,Math.round(duration/1000)]);
  const now=Date.now(),ready=!!player.playing&&!player.loading;
  const lines=enabled&&id===String(lyricID)?lyrics:null;
  if(aaBinding?.key!==key){
    aaBinding={key,ready:false,lines:null,reloaded:false,start:now};
    sentCarLyrics=null;
  }
  const b=aaBinding;
  if((ready&&!b.ready)||b.lines!==lines){
    b.start=now;b.retry=0;sentCarLyrics=null;
  }
  b.ready=ready;b.lines=lines;
  if(enabled&&!lines?.length&&ready&&!fmLyricsLoading&&!b.reloaded&&now-b.start>=2500){
    b.reloaded=true;
    void loadLyrics(t.id).catch(()=>{});
    return;
  }
  const retry=enabled&&lines?.length&&b.retry<2&&now-b.start>=[900,3200][b.retry];
  if(retry)b.retry++;
  if(!retry&&sentCarLyrics?.key===key&&sentCarLyrics.lines===lines)return;
  const sent=sentCarLyrics={key,lines,at:now};
  carLyricSync=carLyricSync.then(()=>{
    if(sentCarLyrics!==sent)return;
    return native('carLyrics',{deck,id,platform,lines:timedCarRows(lines||[],mode,offset,breaks,duration)});
  }).catch(()=>{if(sentCarLyrics===sent)sentCarLyrics=null;});
}
let carLostTrack=null,carRecoveryTimer=0;
function carTrackIdentity(t){
  return t?JSON.stringify([player.deck??0,sessionGeneration,trackLyricSourceKey(t),String(t.id)]):'';
}
function armCarRecovery(){
  const t=player.queue[player.index];
  if(prefs.carRecover===false||!t||!player.carConnected||player.dual||player.local||player.liveRadio||pauseRequested||!(player.playing||player.deckPlaying||player.wantsPlaying))return;
  if(carLostTrack?.id===carTrackIdentity(t))return;
  carLostTrack={id:carTrackIdentity(t),intent:playbackIntent,at:Date.now(),pos:player.position||0,tries:0};
}
function triggerCarRecovery(){
  clearTimeout(carRecoveryTimer);
  const pending=carLostTrack;
  if(!pending||navigator.onLine===false||pending.busy)return;
  carRecoveryTimer=setTimeout(async()=>{
    if(!pending||carLostTrack!==pending||navigator.onLine===false)return;
    const valid=()=>carLostTrack===pending&&prefs.carRecover!==false&&player.carConnected&&!pauseRequested&&!player.dual&&pending.intent===playbackIntent&&pending.id===carTrackIdentity(player.queue[player.index])&&Date.now()-pending.at<120000;
    if(!valid()||player.playing){if(carLostTrack===pending)carLostTrack=null;return;}
    if(player.loading||!player.error){pending.errorSeen=false;return;}
    if(/会员|版权|无权限|未登录|VIP|下架|付费|地区限制|授权|音频焦点|其他应用/i.test(player.error)){carLostTrack=null;return;}
    if(++pending.tries>2){carLostTrack=null;return;}
    pending.busy=true;
    try{
      const snap=await native('state');
      if(!valid()||!snap||!snap.carConnected||snap.playing||snap.loading||!snap.error||carTrackIdentity(snap.queue?.[snap.index])!==pending.id||snap.deck!==player.deck)return;
      await control('reload',{deck:player.deck??0,value:Math.max(0,Math.floor(snap.position||pending.pos)),force:true});
    }catch{}finally{pending.busy=false;}
    if(valid()&&pending.tries<2)triggerCarRecovery();
  },pending.tries?4600:1100);
}
function observeCarRecovery(t,prev,wasPlaying){
  if(!t||!player.carConnected||pauseRequested||prefs.carRecover===false||carLostTrack&&(carLostTrack.id!==carTrackIdentity(t)||carLostTrack.intent!==playbackIntent||Date.now()-carLostTrack.at>120000)){
    carLostTrack=null;return;
  }
  if(player.playing){
    if(navigator.onLine!==false)carLostTrack=null;
    else {armCarRecovery();if(carLostTrack)carLostTrack.pos=player.position||0;}
  }else if(!player.error&&!player.loading&&!player.deckPlaying)carLostTrack=null;
  if(!carLostTrack&&wasPlaying&&player.error&&carTrackIdentity(t)===carTrackIdentity(prev)&&/网络|超时|connect|network|timeout|resolve host|socket/i.test(player.error)&&!player.local&&!player.liveRadio){
    carLostTrack={id:carTrackIdentity(t),intent:playbackIntent,at:Date.now(),pos:player.position||0,tries:0};
  }
  if(player.error&&carLostTrack&&!carLostTrack.errorSeen){
    carLostTrack.errorSeen=true;triggerCarRecovery();
  }
}
window.addEventListener('offline',armCarRecovery);
window.addEventListener('online',()=>{
  triggerCarRecovery();
  const t=player.queue[player.index];
  if(t&&player.carConnected&&prefs.aaDual!==false&&!lyrics.length&&!fmLyricsLoading)void loadLyrics(t.id).catch(()=>{});
  aaBinding=sentCarLyrics=null;syncCarLyrics();
});
function carSettingsHTML(group){
  const note=text=>'<p class="group-note">'+e(text)+'</p>';
  const redraw=()=>{if(settingsCategory==='car'&&overlayKind==='settings')refreshSettings();};
  function resync(){aaBinding=sentCarLyrics=null;syncCarLyrics();redraw();}
  const offsetVal=carNumber(prefs.carOffset,-2000,2000,0);
  const offsetStep=stepperRow(`歌词延迟 ${offsetVal>0?'+':''}${offsetVal} ms`,offsetVal>-2000,offsetVal<2000,()=>{prefs.carOffset=carNumber(offsetVal-50,-2000,2000,0);savePrefs();resync();},()=>{prefs.carOffset=carNumber(offsetVal+50,-2000,2000,0);savePrefs();resync();});
  const rows=androidAutoSettingsRow()+toggleRow('AA 歌词','aaDual',resync,true)+selectRow('AA 歌词布局','aaLayout',[['song','上歌词 · 下歌名和歌手'],['break','两句歌词在上 · 下方歌名'],['trio','三行歌词 · 当前句和后两句']],resync,prefs.aaLayout||'trio');
  return '<div class="group-label">Android Auto</div>'+group(rows)+
    group(offsetStep+button('恢复零延迟',()=>{prefs.carOffset=0;savePrefs();resync();},'list-row')+toggleRow('长间奏显示歌名和歌手','carBreaks',resync,true)+toggleRow('网络恢复后重试播放','carRecover',()=>{if(!prefs.carRecover)carLostTrack=null;},true))+
    note('歌词太早就增加延迟，太晚就减少，仅影响车机。长间奏会自动切回歌名与歌手，断网恢复后最多自动重试两次。');
}
let lastCarFavoriteToken='';
function syncCarFavorite(id,on){
  if(androidAutoEnabled)void native('carLibrary',{owner:currentSectionAccountKey(),favoriteId:id,liked:on}).catch(()=>{});
}
function applyCarFavorite(change,t){
  if(!change?.token||change.token===lastCarFavoriteToken||change.owner!==currentSectionAccountKey())return;
  lastCarFavoriteToken=change.token;
  if(change.liked)liked.add(change.id);else liked.delete(change.id);
  if(t&&change.song===trackOriginPlatform(t)+':'+t.id){
    likeTargets.set(activePlatform()+':'+localTrackKey(t),change.id);
    syncHeart(t);
  }
  invalidateLibraryAfterWrite();
  updateNowPlaying(true);
}
function carTrack(t){
  // Only copy display metadata and source IDs. Never persist stream URLs or account data.
  const item={};
  for(const key of ['id','platform','name','artist','duration','fee','mid','mediaMid','musicId','qishuiTrackId',
    'spotifyTrackId','appleMusicId','appleMusicCatalogId',
    'kugouMixSongId','kugouHash','kugouAlbumAudioId','kugouAlbumId','kugouCloudAudioId','kugouCloudName']){
    if(['string','number'].includes(typeof t[key]))item[key]=t[key];
  }
  if(t.album?.name)item.album={name:t.album.name,id:t.album.id};
  return item;
}
function syncCarLibrary(includeLocal=true){
  if(!androidAutoEnabled)return;
  carSync=carSync.then(async()=>{
    if(!androidAutoEnabled)return;
    const owner=currentSectionAccountKey()||'guest';
    const recent=read(scopedRecentsKey(),[]);
    const data={owner,recent:Array.isArray(recent)?recent.filter(Boolean).slice(0,200).map(carTrack):[]};
    if(includeLocal)data.lists=readLocalPlaylists().map(lp=>({
      id:lp.id,name:lp.name,tracks:(lp.tracks||[]).filter(Boolean).map(carTrack)
    }));
    // Keep each bridge call below the native 2 MiB limit, even for large local collections.
    const json=JSON.stringify(data);
    if(json.length<300000)return native('carLibrary',data);
    const transfer=String(Date.now())+'-'+Math.random().toString(36).slice(2);
    for(let start=0;start<json.length;start+=240000){
      if(!androidAutoEnabled)return;
      await native('carLibraryPart',{transfer,start,part:json.slice(start,start+240000),last:start+240000>=json.length});
    }
  }).catch(()=>toast('车载歌单同步失败，请重新打开应用'));
}
async function changeAndroidAuto(ev){
  const toggle=ev.target;
  if(!androidAutoAvailable){
    toggle.checked=false;
    toast('当前安装包不含 Android Auto 服务，请更新安装包');
    return;
  }
  toggle.disabled=true;
  try{
    androidAutoEnabled=await native('androidAuto',{enabled:toggle.checked})===true;
    if(androidAutoEnabled)syncCarLibrary();
    toast(androidAutoEnabled?'Android Auto 已开启，请重新连接车机':'Android Auto 已关闭');
  }finally{
    toggle.disabled=false;
    toggle.checked=androidAutoEnabled;
  }
}
function playerPageSettingsRows(){
  return `<label class="list-row"><span class="list-label"><strong>动态封面</strong><small class="setting-subtitle">用歌名、歌手与专辑名在 Apple Music 网页匹配动态封面，在播放页与专辑页中显示</small></span><input class="toggle" type="checkbox" aria-label="动态封面" ${prefs.motionCover?'checked':''} ${bindChange(ev=>{prefs.motionCover=ev.target.checked;savePrefs();syncMotionCover();void syncAlbumMotionCover($('#page'));})}></label>`+
    `<label class="list-row"><span class="list-label"><strong>Apple Music播放器</strong><small class="setting-subtitle">开启后将播放页替换为 Apple Music 风格播放器，关闭则保留默认播放器</small></span><input class="toggle" type="checkbox" aria-label="Apple Music播放器" ${prefs.appleMusicPlayer?'checked':''} ${bindChange(ev=>{prefs.appleMusicPlayer=ev.target.checked;savePrefs();applyTheme();})}></label>`+
    selectRow('副歌定位','chorusPositioning',[['off','关'],['marker','定位点'],['region','区域']],()=>{renderSeekChorus();})+
    button(`${icon('eq')}<span class="list-label"><strong>底部常用功能管理</strong><small class="setting-subtitle setting-subtitle-wrap">仅作用于默认播放器，Apple Music播放器保持原生布局</small></span><span class="row-value">${playerBottomActions().length} 个</span>${icon('chevron','chevron')}`,openPlayerBottomActionsSettings,'list-row','底部常用功能管理')+
    `<label class="list-row"><span class="list-label"><strong>Android Auto</strong><small class="setting-subtitle setting-subtitle-wrap">${androidAutoAvailable?'连接车机后浏览歌单并控制播放，切换后请重新连接。':'当前安装包不含 Android Auto 车载服务，需更新安装包。'}</small></span><input class="toggle" type="checkbox" aria-label="Android Auto" ${androidAutoEnabled?'checked':''} ${bindChange(changeAndroidAuto)}></label>`;

}
function playerControlBarSettingsRows(){
  return `<label class="list-row"><span class="list-label"><strong>播放控制条进度条美化</strong><small class="setting-subtitle">在底部播放控制条中用主题色填充显示当前播放进度</small></span><input class="toggle" type="checkbox" aria-label="播放控制条进度条美化" ${prefs.miniPlayerProgress?'checked':''} ${bindChange(ev=>{prefs.miniPlayerProgress=ev.target.checked;savePrefs();updateMiniPlayerProgress();refreshSettings();})}></label>`+
    `<label class="list-row"><span class="list-label"><strong>播放控制条切歌按钮</strong><small class="setting-subtitle">关闭后隐藏底部播放控制条的上下切歌按钮，可通过左右滑动歌曲信息切换</small></span><input class="toggle" type="checkbox" aria-label="播放控制条切歌按钮" ${prefs.miniPlayerTrackButtons?'checked':''} ${bindChange(ev=>{prefs.miniPlayerTrackButtons=ev.target.checked;savePrefs();chromeKey='';renderChrome();refreshSettings();})}></label>`+
    `<label class="list-row"><span class="list-label"><strong>播放控制条歌词</strong><small class="setting-subtitle">在底部播放控制条和已连接的 Android Auto 中显示当前歌词</small></span><input class="toggle" type="checkbox" aria-label="播放控制条歌词" ${prefs.miniPlayerLyrics?'checked':''} ${bindChange(ev=>{prefs.miniPlayerLyrics=ev.target.checked;savePrefs();syncCarLyrics();safariCaptionPlan=null;chromeKey='';renderChrome();refreshSettings();})}></label>`;
}
function localPriorityRow(){
  return `<label class="list-row"><span class="list-label"><strong>本地优先</strong><small class="setting-subtitle setting-subtitle-wrap">开启后优先播放已下载的歌曲，不受播放音质限制。</small></span><input class="toggle" type="checkbox" aria-label="本地优先" ${prefs.preferLocal?'checked':''} ${bindChange(async ev=>{
    const input=ev.target,value=input.checked;
    input.disabled=true;
    try{await native('preferLocal',{value});prefs.preferLocal=value;savePrefs();}
    catch{input.checked=!value;toast('本地优先设置未保存');}
    finally{input.disabled=false;}
  })}></label>`;
}
// 旧版会把默认 true 一起写进网页设置，原生端只有手选才写入。
// 首次迁移及后续启动均以原生开关为准。回滚默认值时保留用户手选记录。
function syncReportPreference(status){
  if(typeof status.durationReportEnabled!=='boolean')return;
  if(!prefs.durationReportOptInV1||prefs.durationReportEnabled!==status.durationReportEnabled){
    prefs.durationReportEnabled=status.durationReportEnabled;
    prefs.durationReportOptInV1=true;
    write('preferences',prefs);
  }
}
function canReportRecent(platform){
  if(prefs.durationReportEnabled!==true)return false;
  if(platform==='bodian')return true;
  return platform==='qishui'?prefs.durationReportQishui!==false:
    platform==='kugou'&&prefs.durationReportKugou!==false;
}
let durationReportStatsCache={netease:'未上报',qq:'未上报',qishui:'未上报',kugou:'未上报'};
function refreshDurationReportStats(){
  native('durationReportStats').then(res=>{
    if(!res||typeof res!=='object')return;
    durationReportStatsCache={...durationReportStatsCache,...res};
    document.querySelectorAll('[data-dr-stat]').forEach(el=>{
      const p=el.getAttribute('data-dr-stat');
      if(p&&durationReportStatsCache[p])el.textContent=durationReportStatsCache[p];
    });
  }).catch(()=>{});
}
function durationReportSettingsRow(){
  const enabled=prefs.durationReportEnabled===true;
  if(enabled)refreshDurationReportStats();
  const subRow=(label,key,platform)=>{
    const checked=prefs[key]!==false;
    const summary=durationReportStatsCache[platform]||'未上报';
    return `<label class="list-row"><span class="list-label"><strong>${label}</strong></span><span class="dr-stat" data-dr-stat="${platform}">${e(summary)}</span><input class="toggle" type="checkbox" aria-label="${label}" ${checked?'checked':''} ${bindChange(async ev=>{
      const input=ev.target,value=input.checked;
      input.disabled=true;
      try{await native('durationReport',{key,value});prefs[key]=value;savePrefs();}
      catch{input.checked=!value;toast('听歌时长上报设置未保存');}
      finally{input.disabled=false;}
    })}></label>`;
  };
  let html=`<div class="list-row"><span class="list-label"><strong>听歌时长上报</strong><small class="setting-subtitle setting-subtitle-wrap">向所选平台同步听歌时长和最近播放。波点仅同步最近播放，Spotify 和 Apple Music 暂不支持官方上报。关闭后保留本地记录。</small></span><button type="button" class="round" style="width:32px;height:32px;margin-right:6px;flex-shrink:0;opacity:${enabled?1:0.4}" aria-label="手动刷新并补报听歌时长" ${enabled?'':'disabled'} ${bind(async ev=>{
    const btn=ev.currentTarget;
    if(btn.disabled)return;
    btn.disabled=true;
    try{
      const res=await native('durationReportFlush');
      if(res?.summaries){
        durationReportStatsCache=res.summaries;
        document.querySelectorAll('[data-dr-stat]').forEach(el=>{
          const p=el.getAttribute('data-dr-stat');
          if(p&&durationReportStatsCache[p])el.textContent=durationReportStatsCache[p];
        });
      }
      if((res?.uploadedSegments||0)>0){
        const mins=Math.max(1,Math.floor((res.uploadedSeconds||0)/60));
        toast((res.remainingSegments||0)>0?`已补报 ${res.uploadedSegments} 条（约 ${mins} 分），尚有 ${res.remainingSegments} 条待补报`:`已补报 ${res.uploadedSegments} 条记录（约 ${mins} 分）`);
      }else if((res?.remainingSegments||0)>0){
        toast(`仍有 ${res.remainingSegments} 条待补报，请检查网络或登录态`);
      }else{
        toast('已是最新，暂无待补报记录');
      }
    }catch{toast('手动补报失败，请检查网络或登录态');}
    finally{btn.disabled=!prefs.durationReportEnabled;}
  })}>${icon('refresh')}</button><input class="toggle" type="checkbox" aria-label="听歌时长上报" ${enabled?'checked':''} ${bindChange(async ev=>{
    const input=ev.target,value=input.checked;
    input.disabled=true;
    try{await native('durationReport',{key:'durationReportEnabled',value});prefs.durationReportEnabled=value;savePrefs();refreshSettings();}
    catch{input.checked=!value;toast('听歌时长上报设置未保存');}
    finally{input.disabled=false;}
  })}></div>`;
  if(enabled){
    html+=subRow('网易云音乐','durationReportNetease','netease')
      +subRow('QQ 音乐','durationReportQQ','qq')
      +subRow('汽水音乐','durationReportQishui','qishui')
      +subRow('酷狗音乐','durationReportKugou','kugou');
  }
  return html;
}
function preloadCountSettingsRow(){
  const preload=Math.max(1,Math.min(10,Number(prefs.preloadCount)||1));
  const setPreload=next=>{
    const clamped=Math.max(1,Math.min(10,next));
    prefs.preloadCount=clamped;
    savePrefs();
    native('preloadCount',{value:clamped}).catch(()=>{});
    refreshSettings();
  };
  const wifiOnly=prefs.preloadWifiOnly!==false;
  return `<div class="list-row"><span class="list-label"><strong>提前预加载 ${preload} 首</strong><small class="setting-subtitle setting-subtitle-wrap">默认 1 首（最后 20 秒加载下一首）；≥2 首时提前全量缓存后续曲目，24 小时内未被触发播放自动清除缓存</small></span><div class="stepper-ctrl"><button type="button" aria-label="提前预加载 减少"${preload>1?'':' disabled'} ${bind(()=>setPreload(preload-1))}>−</button><button type="button" aria-label="提前预加载 增加"${preload<10?'':' disabled'} ${bind(()=>setPreload(preload+1))}>+</button></div></div>`+
    `<label class="list-row"><span class="list-label"><strong>仅 Wi-Fi</strong><small class="setting-subtitle setting-subtitle-wrap">仅在使用 Wi-Fi 时提前预加载，使用数据流量时保持默认 1 首（20 秒）。建议打开此按钮，防止您的移动数据消耗过快。</small></span><input class="toggle" type="checkbox" aria-label="仅 Wi-Fi" ${wifiOnly?'checked':''} ${bindChange(ev=>{prefs.preloadWifiOnly=ev.target.checked;savePrefs();native('preloadWifiOnly',{value:prefs.preloadWifiOnly}).catch(()=>{});})}></label>`;
}
function androidAutoSettingsRow(){
  return `<label class="list-row"><span class="list-label"><strong>Android Auto</strong><small class="setting-subtitle setting-subtitle-wrap">${androidAutoAvailable?'连接车机后浏览歌单并控制播放，切换后请重新连接。':'当前安装包不含 Android Auto 车载服务，需更新安装包。'}</small></span><input class="toggle" type="checkbox" aria-label="Android Auto" ${androidAutoEnabled?'checked':''} ${bindChange(changeAndroidAuto)}></label>`;
}
let playbackSourcesState={mode:'path'};
// 顺序即菜单顺序：两个自动模式在最前，三个单源模式在后。
const playbackSourceLabels={path:'自动（路径优先）',quality:'自动（音质优先）',official:'官方',accounts:'其他已登录平台',custom:'自定义音源'};
const playbackSourceGuides={
  path:{title:'自动（路径优先）',summary:'路径优先 · 先在当前平台从目标音质逐档降低。全部不可用时，再依次尝试其他已登录平台、自定义音源，每条路径都从目标音质开始。',audience:'适合当前平台会员，其他来源可补充缺少版权的歌曲。'},
  quality:{title:'自动（音质优先）',summary:'音质优先 · 先在所有可用来源查找目标音质，命中即播放。都不可用时再降低一档。',audience:'适合同时有会员和自定义音源的用户。'},
  official:{title:'官方',summary:'官方 · 仅使用当前平台的官方音源，目标音质不可用时逐档降低。',audience:'适合以当前平台官方音源为主、希望稳定获得官方音质的用户。'},
  accounts:{title:'其他已登录平台',summary:'其他已登录平台 · 只使用其他已登录平台的音源。',audience:'适合在其他平台有会员、希望保留当前歌单的用户。'},
  custom:{title:'自定义音源',summary:'自定义音源 · 仅使用已启用的第三方音源，跳过官方和其他平台的查找，通常比路径优先更快。',audience:'适合只使用第三方音源的用户。'}
};
function openPlaybackSourceGuide(){
  const current=playbackSourcesState.mode||'path';
  const cards=Object.entries(playbackSourceGuides).map(([key,g])=>`<section class="source-guide-card"><div class="source-guide-head"><strong>${e(g.title)}</strong>${key===current?'<span class="source-guide-current">当前使用</span>':''}</div><p class="source-guide-summary">${e(g.summary)}</p><p class="source-guide-audience"><em>适用人群</em><span>${e(g.audience)}</span></p></section>`).join('');
  showOverlay('playbackSourceGuide',`<div class="source-guide">${cards}</div>`,{title:'播放来源说明'});
}
const playbackSourceIsAuto=mode=>mode==='path'||mode==='quality';
let customSourcesList=[],customSourceBusy=false,customSourceMeasuring=false;
const CS_PLAT_NAMES={wy:'网易云',tx:'QQ 音乐',kg:'酷狗',kw:'酷我',mg:'咪咕',qs:'汽水',qsvip:'汽水'};
const CS_TOKEN_ORDER=['128k','320k','flac','flac24bit','hires','dolby','viper_clear','atmos','jyeffect','viper_atmos','atmos_2','atmos_plus','sky','viper_tape','master','jymaster'];
async function loadCustomSources(){
  try{
    const list=await native('customSourcesList');
    if(Array.isArray(list))customSourcesList=list;
    if(overlayKind==='settings')refreshSettings();
  }catch{}
}
function csDetailText(s){
  const v=(s.version||'').trim();
  const vt=v?(/^[vV]/.test(v)?v:'v'+v):'';
  return [vt,s.author||''].filter(Boolean).join(' · ');
}
function csCapSummary(caps){
  if(!caps||typeof caps!=='object')return '';
  const order=['wy','tx','kg','kw','mg','qs','qsvip'];
  const names=[];
  for(const k of order){
    if(caps[k]!=null&&!names.includes(CS_PLAT_NAMES[k]))names.push(CS_PLAT_NAMES[k]);
  }
  for(const k of Object.keys(caps).sort()){
    if(!order.includes(k)&&caps[k]!=null&&k&&!names.includes(k))names.push(k);
  }
  if(!names.length)return '';
  const allVals=Object.values(caps);
  const best=[...CS_TOKEN_ORDER].reverse().find(t=>allVals.some(arr=>Array.isArray(arr)&&arr.includes(t)));
  return names.join('、')+(best?` · 最高 ${best}`:'');
}
function csLatencyHTML(s){
  if(s.measuring)return '<span class="cs-lat muted">检测中…</span>';
  if(typeof s.latencyMs==='number'){
    const cls=s.latencyMs<1000?'ok':s.latencyMs<3000?'warn':'bad';
    return `<span class="cs-lat ${cls}">${s.latencyMs} ms</span>`;
  }
  if(s.latencyError)return '<span class="cs-lat bad">检测失败</span>';
  return '';
}
function openCustomSourceLinkImport(){
  formSheet('从链接导入',`<p class="notice">输入音源脚本的下载地址</p><label class="field"><span>链接</span><input name="url" type="url" required placeholder="https://" autocomplete="off"></label>`,'导入',async fd=>{
    const url=String(fd.get('url')||'').trim();
    if(!url)throw new Error('请输入链接');
    customSourceBusy=true;
    try{
      const item=await native('customSourceImportUrl',{url});
      invalidateCustomQualityMenuCache();
      closeOverlay();
      await loadCustomSources();
      if(item?.status==='failed'&&item.error)toast(`已导入「${item.name||'音源'}」，加载失败：${item.error}`);
      else toast(`已导入「${item?.name||'音源'}」`);
    }finally{customSourceBusy=false;}
  });
}
async function importCustomSourceFiles(){
  if(customSourceBusy)return;
  customSourceBusy=true;refreshSettings();
  try{
    const res=await native('customSourcePickFile');
    if(!res)return;
    if(Array.isArray(res.sources))customSourcesList=res.sources;
    if(res.count>0)invalidateCustomQualityMenuCache();
    if(res.errors)toast(`已导入 ${res.count||0} 个，部分失败：${res.errors}`);
    else if(res.count)toast(`已导入 ${res.count} 个音源`);
  }catch(err){errorToast(err);}
  finally{customSourceBusy=false;if(overlayKind==='settings')refreshSettings();}
}
async function measureAllCustomSources(){
  if(customSourceMeasuring)return;
  customSourceMeasuring=true;refreshSettings();
  try{
    const list=await native('customSourceMeasureAll');
    if(Array.isArray(list))customSourcesList=list;
  }catch(err){errorToast(err);}
  finally{customSourceMeasuring=false;if(overlayKind==='settings')refreshSettings();}
}
function openCustomSourceMenu(s,index){
  const items=[
    ['重新加载','refresh',async()=>{try{customSourcesList=await native('customSourceReload',{id:s.id});invalidateCustomQualityMenuCache();if(overlayKind==='settings')refreshSettings();}catch(err){errorToast(err);}}],
    ...(s.isEnabled?[['检测延迟','clock',async()=>{try{s.measuring=true;refreshSettings();const updated=await native('customSourceMeasureLatency',{id:s.id});const i=customSourcesList.findIndex(x=>x.id===s.id);if(i>=0&&updated)customSourcesList[i]=updated;if(overlayKind==='settings')refreshSettings();}catch(err){errorToast(err);}}]]:[]),
    ...(s.sourceURL?[['重新下载','download',async()=>{try{await native('customSourceImportUrl',{url:s.sourceURL});invalidateCustomQualityMenuCache();await loadCustomSources();toast(`已更新「${s.name}」`);}catch(err){errorToast(err);}}]]:[]),
    ...(index>0?[['上移','up',async()=>{customSourcesList=await native('customSourceMove',{id:s.id,delta:-1});refreshSettings();}]]:[]),
    ...(index<customSourcesList.length-1?[['下移','down',async()=>{customSourcesList=await native('customSourceMove',{id:s.id,delta:1});refreshSettings();}]]:[]),
    ['删除','trash',()=>confirmAction('删除音源？',`将删除「${s.name}」，之后需要重新导入才能使用。`,async()=>{customSourcesList=await native('customSourceRemove',{id:s.id});if(overlayKind==='settings')refreshSettings();toast(`已删除「${s.name}」`);}),true]
  ];
  menu(s.name,items);
}
function customSourcesSectionHTML(){
  const hasEnabled=customSourcesList.some(s=>s.isEnabled);
  const rows=customSourcesList.map((s,i)=>{
    const dotCls=!s.isEnabled?'idle':(s.status==='ready'?'ready':s.status==='failed'?'failed':'idle');
    const detail=csDetailText(s);
    const cap=csCapSummary(s.capabilities);
    const statusSub=s.status==='loading'?'<small class="cs-sub">正在加载…</small>'
      :(s.status==='failed'&&s.error?`<small class="cs-sub bad">${e(s.error)}</small>`
      :(cap?`<small class="cs-sub">${e(cap)}</small>`:'')+(s.latencyError?`<small class="cs-sub bad">${e(s.latencyError)}</small>`:''));
    return `<div class="list-row cs-row"><div class="cs-info" ${bind(()=>openCustomSourceMenu(s,i))}><div class="cs-title"><i class="cs-dot ${dotCls}"></i><strong>${e(s.name)}</strong>${csLatencyHTML(s)}</div>${detail?`<small class="cs-sub">${e(detail)}</small>`:''}${statusSub}</div><input class="toggle" type="checkbox" aria-label="启用 ${e(s.name)}" ${s.isEnabled?'checked':''} ${bindChange(async ev=>{try{customSourcesList=await native('customSourceToggle',{id:s.id,enabled:ev.target.checked});refreshSettings();}catch(err){errorToast(err);}})}>${button(icon('more'),()=>openCustomSourceMenu(s,i),'row-menu','更多操作')}</div>`;
  }).join('');
  const actions=
    (hasEnabled?button(`${icon('clock')}<span>${customSourceMeasuring?'正在检测延迟…':'检测延迟'}</span>`,measureAllCustomSources,'list-row cs-action'):'')+
    button(`${icon('plus')}<span>从文件导入</span>`,importCustomSourceFiles,'list-row cs-action')+
    button(`${icon('link')}<span>从链接导入</span>`,openCustomSourceLinkImport,'list-row cs-action');
  return `<div class="group-label">自定义音源</div><div class="group">${rows}${actions}</div><p class="group-note">Antunes 不提供、也不推荐任何音源，导入的脚本及其访问的服务由你自行选择并承担责任，请遵守所在地法律法规。下载内容仅供个人学习和欣赏，请勿传播。</p>`;
}
async function loadPlaybackSources(){
  const data=await native('playbackSources');
  if(data)playbackSourcesState=data;
}
async function setPlaybackSourceOptions(change){
  try{
    playbackSourcesState=await native('playbackSourceOptions',{...playbackSourcesState,...change});
    if(overlayKind==='settings')refreshSettings();
    if(player.queue[player.index]){
      player.quality='';player.local=false;player.borrowed=false;player.sourcePlatform='';
      control('reload',{value:player.position||0,force:!playbackSourceIsAuto(playbackSourcesState.mode)});
      updateNowPlaying(true);
    }
  }catch(err){errorToast(err);if(overlayKind==='settings')refreshSettings();}
}
function openPlaybackSourcePicker(){
  menu('播放来源',Object.entries(playbackSourceLabels).map(([mode,label])=>[
    label,
    '',
    async()=>{
      if(playbackSourcesState.mode===mode)return;
      await setPlaybackSourceOptions({mode});
      toast('播放来源已切换为：'+label);
    },
    false,
    playbackSourcesState.mode===mode?'tick':''
  ]));
}
function playbackSourceRows(){
  const showMode=()=>menu('播放来源',Object.entries(playbackSourceLabels).map(([mode,label])=>
    [label,'',()=>setPlaybackSourceOptions({mode}),false,playbackSourcesState.mode===mode?'tick':'']));
  const value=`<span class="row-value">${e(playbackSourceLabels[playbackSourcesState.mode]||'自动（路径优先）')}</span>`;
  return `<div class="list-row playback-source-row">${icon('music')}${button('播放来源',showMode,'playback-source-pick')}${button('!',openPlaybackSourceGuide,'source-guide-help','播放来源说明')}${button(`${value}${icon('chevron','chevron')}`,showMode,'playback-source-value','选择播放来源')}</div>`;
}
// 自定义音源背后接了哪些官方平台（聆澜同时接网易云 / QQ / 酷狗）。
function customSourcePlatformKeys(scripts){
  const keys=[];
  for(const source of scripts){
    for(const key of Object.keys(source.capabilities||{})){
      const platform=lxKeyToPlatform(key);
      if(platform&&!keys.includes(platform))keys.push(platform);
    }
  }
  return keys;
}
function settingsQualityContext(mode=playbackSourcesState.mode){
  const rank=['standard','exhigh','lossless','hires','jyeffect','sky','jymaster'];
  const scripts=customSourcesList.filter(source=>source.isEnabled);
  const customPlatforms=customSourcePlatformKeys(scripts);
  if(mode==='custom'){
    const tokens=scripts.flatMap(source=>['wy','tx','kg','kw','qs','qsvip'].flatMap(key=>source.capabilities?.[key]||[]))
      .map(token=>String(token).toLowerCase()).filter(token=>CS_TOKEN_ORDER.includes(token));
    const supported=new Set(tokens.map(customSourceTokenToQuality));
    if(!supported.size&&scripts.some(source=>!Object.keys(source.capabilities||{}).length)){
      for(const tier of ['standard','exhigh','lossless','hires'])supported.add(tier);
    }
    const platforms=customPlatforms;
    const options=QUALITY_OPTIONS.filter(([tier])=>supported.has(tier))
      .map(([tier])=>[tier,qualityTitles(tier,platforms)]);
    return {options, empty:scripts.length?'未检测到可用音质':'未启用自定义音源'};
  }
  const official=activePlatform();
  if(mode==='accounts'){
    const members=(playbackSourcesState.memberPlatforms||accountSlots.filter(slot=>!slot.active&&slot.vipBadge&&!['非会员','普通会员','会员状态未知'].includes(slot.vipBadge.trim())).map(slot=>slot.platform)).filter(p=>p!==official);
    const actual=player.borrowed&&members.includes(player.platform)?player.platform:members[0];
    const options=actual?qualityOptionsForPlatform(actual).map(([tier])=>[tier,qualityTitles(tier,[actual])]):[];
    return {options, platform:actual,empty:'无可用会员平台'};
  }
  // 官方 / 自动（路径优先）/ 自动（音质优先）：可能落官方，也可能落其他已登录平台和自定义音源，
  // 所以档位取并集，名字把各平台的官方叫法并列出来。
  const platforms=[official];
  if(mode!=='official'){
    const members=(playbackSourcesState.memberPlatforms||accountSlots.filter(slot=>!slot.active&&slot.vipBadge&&!['非会员','普通会员','会员状态未知'].includes(slot.vipBadge.trim())).map(slot=>slot.platform));
    for(const p of members)if(p&&!platforms.includes(p))platforms.push(p);
    for(const p of customPlatforms)if(!platforms.includes(p))platforms.push(p);
  }
  const tiers=new Set();
  for(const p of platforms)for(const [tier] of qualityOptionsForPlatform(p))tiers.add(tier);
  const options=rank.filter(tier=>tiers.has(tier)).map(tier=>[tier,qualityTitles(tier,platforms)]);
  return {options, platform:platforms.length===1?platforms[0]:undefined, platforms};
}

function sourceQualityRow(label,key,context,onChange){
  if(!context.options.length)return `<div class="list-row"><span>${e(label)}</span><span class="row-value">${e(context.empty)}</span></div>`;
  const rank=['standard','exhigh','lossless','hires','jyeffect','sky','jymaster'];
  const raw=prefs[key]==='higher'?'exhigh':prefs[key];
  const selected=context.options.slice().reverse().find(([q])=>rank.indexOf(q)<=rank.indexOf(raw));
  const show=()=>menu(context.platform?label+' · '+platformFullName(context.platform):label,
    context.options.map(([value,text])=>[text,value===selected?.[0]?'tick':'',async()=>{
      prefs[key]=value;
      savePrefs();
      await onChange(value);
      refreshSettings();
    }]));
  return button(`<span>${e(label)}</span><span class="row-value">${e(selected?.[1]||'请选择')}</span>${icon('chevron')}`,show,'list-row select-row',label);
}

function mixSettingsState(){
  const enabled=!!prefs.mixEnabled;
  const mode=prefs.mixMode==='fixed'?'fixed':'smart';
  const seconds=Math.max(3,Math.min(20,Math.round(Number(prefs.mixSeconds??8)||8)));
  const curve=['equalPower','smooth','linear'].includes(prefs.mixCurve)?prefs.mixCurve:'equalPower';
  const bars=[4,8,16].includes(Number(prefs.mixBars))?Number(prefs.mixBars):8;
  const cut=[0,2,4,8].includes(Number(prefs.mixCut))?Number(prefs.mixCut):4;
  const tempo=(prefs.mixTempo??prefs.mixSmart??true)!==false;
  const maxRate=Math.max(1,Math.min(8,Math.round(Number(prefs.mixMaxRate??5)||5)));
  const skip=(prefs.mixSkip??true)!==false;
  const streams=(prefs.mixStreams??true)!==false;
  const rawConf=Number(prefs.mixConfidence??0.42);
  const confPct=Math.max(20,Math.min(80,Math.round((Number.isFinite(rawConf)?rawConf:0.42)*50)*2));
  const confidence=Number((confPct/100).toFixed(2));
  const fallback=['crossfade','shortCrossfade','normal'].includes(prefs.mixFallback)?prefs.mixFallback:'crossfade';
  return {enabled,mode,seconds,curve,bars,cut,tempo,smart:tempo,maxRate,skip,streams,confidence,fallback};
}
let concurrentPlaybackSync=Promise.resolve();
function syncConcurrentPlayback(){
  const enabled=!!prefs.allowConcurrentPlayback;
  concurrentPlaybackSync=concurrentPlaybackSync.then(()=>native('concurrentPlayback',{enabled})).catch(()=>{
    if(prefs.allowConcurrentPlayback!==enabled)return;
    prefs.allowConcurrentPlayback=false;
    savePrefs();
    refreshSettings();
    toast('当前安装版本不支持同时播放，请更新应用');
  });
}
function syncMix(){return native("mixConfig",mixSettingsState())}
function stepperRow(label,canDec,canInc,onDec,onInc){
  return `<div class="list-row"><span>${e(label)}</span><div class="stepper-ctrl"><button type="button" aria-label="${e(label)} 减少"${canDec?'':' disabled'} ${bind(onDec)}>−</button><button type="button" aria-label="${e(label)} 增加"${canInc?'':' disabled'} ${bind(onInc)}>+</button></div></div>`;
}
function mixSelectRow(label,key,items,current){
  const cur=String(current??'');
  const shown=(items.find(([value])=>String(value)===cur)||items[0]||['',''])[1];
  const open=()=>menu(label,items.map(([value,text])=>[text,cur===String(value)?'tick':'',async()=>{prefs[key]=value;savePrefs();await syncMix();openAutoMix(true);}]));
  return button(`<span>${e(label)}</span><span class="row-value">${e(shown)}</span>${icon('chevron')}`,open,'list-row select-row',e(label));
}
function autoMixHTML(){
  const m=mixSettingsState();
  const confPct=Math.round(m.confidence*100);
  const updateMixPref=async fn=>{fn();savePrefs();await syncMix();openAutoMix(true);};
  let html=`<div class="group">${toggleRow('自动混音','mixEnabled',async()=>{await syncMix();openAutoMix(true);})}`;
  if(m.enabled){
    html+=mixSelectRow('模式','mixMode',[['smart','智能混音'],['fixed','固定淡化']],m.mode);
    html+=stepperRow(`淡化时长 ${m.seconds} 秒`,m.seconds>3,m.seconds<20,()=>updateMixPref(()=>{prefs.mixSeconds=m.seconds-1;}),()=>updateMixPref(()=>{prefs.mixSeconds=m.seconds+1;}));
    html+=mixSelectRow('淡化曲线','mixCurve',[['equalPower','等功率'],['smooth','平滑'],['linear','线性']],m.curve);
  }
  html+=`</div><p class="group-note">剩余 20 秒时自动缓冲下一首，拖动进度条同样生效。若下一首没有可用音源，则尝试下下首。开启混音后，在线分析可能额外消耗流量。单曲循环仅在最后一遍与下一首衔接时混音。无限循环或定时播完当前歌曲时不混音。</p>`;
  if(m.enabled&&m.mode==='smart'){
    html+=`<div class="group-label">智能衔接</div><div class="group">`;
    html+=mixSelectRow('过渡小节','mixBars',[[4,'4'],[8,'8'],[16,'16']],m.bars);
    html+=mixSelectRow('尾奏裁切小节','mixCut',[[0,'0'],[2,'2'],[4,'4'],[8,'8']],m.cut);
    html+=`<label class="list-row"><span>节拍匹配</span><input class="toggle" type="checkbox" aria-label="节拍匹配" ${m.tempo?'checked':''} ${bindChange(async ev=>{prefs.mixTempo=ev.target.checked;prefs.mixSmart=ev.target.checked;savePrefs();await syncMix();openAutoMix(true);})}></label>`;
    if(m.tempo){
      html+=stepperRow(`最大变速 ${m.maxRate}%`,m.maxRate>1,m.maxRate<8,()=>updateMixPref(()=>{prefs.mixMaxRate=m.maxRate-1;}),()=>updateMixPref(()=>{prefs.mixMaxRate=m.maxRate+1;}));
    }
    html+=toggleRow('跳过安静前奏','mixSkip',()=>syncMix(),true);
    html+=toggleRow('分析在线播放曲目','mixStreams',()=>syncMix(),true);
    html+=stepperRow(`最低置信度 ${confPct}%`,confPct>20,confPct<80,()=>updateMixPref(()=>{prefs.mixConfidence=Number(((confPct-2)/100).toFixed(2));}),()=>updateMixPref(()=>{prefs.mixConfidence=Number(((confPct+2)/100).toFixed(2));}));
    html+=mixSelectRow('分析失败时','mixFallback',[['crossfade','固定淡化'],['shortCrossfade','短淡化'],['normal','正常切歌']],m.fallback);
    html+=`</div>`;
  }
  return html;
}
function openAutoMix(replace=false){
  showOverlay('autoMix',autoMixHTML(),{title:'自动混音',replace});
}
function settingsHTML(){
  const group=rows=>'<div class="group">'+rows+'</div>';
  switch(settingsCategory){
    case 'accounts': return accountSettingsRows();
    case 'playback': {
      const mixSummary=prefs.mixEnabled?(prefs.mixMode==='fixed'?'固定淡化':'智能混音'):'关闭';
      const qualityContext=settingsQualityContext();
      return group(`${playbackSourceRows()}`)+
        `<p class="group-note">请点开播放来源旁的注意按钮，每个方式分别适用不同的人群，认真阅读并选择适合您的播放方式</p>`+
        group(`${sourceQualityRow('Wi-Fi 音质','qualityWifi',qualityContext,async value=>{
    prefs.quality=value;savePrefs();
    const res=await native('qualityWifi',{value}).catch(()=>null);
    if(!res?.cellular&&player.queue[player.index])await control('reload',{value:player.position||0,force:true});
  })}${sourceQualityRow('移动数据音质','qualityCellular',qualityContext,async value=>{
    const res=await native('qualityCellular',{value}).catch(()=>null);
    if(res?.cellular&&player.queue[player.index])await control('reload',{value:player.position||0,force:true});
  })}${sourceQualityRow('下载音质','downloadQuality',qualityContext,value=>native('downloadQuality',{value}))}`)+
        group(`${localPriorityRow()}${preloadCountSettingsRow()}`)+
        group(`${listRow('音效','eq',openEQ)}${listRow('睡眠定时','clock',openSleep)}${listRow('自动混音','shuffle',()=>openAutoMix(),`<span class="row-value">${e(mixSummary)}</span>`)}${toggleRow('自动续播','autoResume',()=>refreshSettings())}${prefs.autoResume?toggleRow('主动暂停时不续播','autoResumeSkipsPause')+'<div class="group-note is-inside">上一次退出是主动暂停就不出声；被系统终止或崩溃时才接着上次的进度继续播。</div>':''}${toggleRow('允许与其他应用同时播放','allowConcurrentPlayback',syncConcurrentPlayback)}`);
    }
    case 'sources': return customSourcesSectionHTML();
    case 'sections': {
      const expLabel=isExtraMode()?'探索':'精选';
      const sectionGroup=(title,content,note='')=>`<div class="group section-management"><details data-section-group="${title}"${expandedSettingsGroups.has(title)?' open':''}><summary>${title}</summary>${content}${note?`<p class="group-note">${note}</p>`:''}</details></div>`;
      return `
    <div class="group-label">板块管理</div>
    ${sectionGroup('底栏和播放控制条',sectionAreaPreviewHTML('dock')+sectionRows(),'只留一项时底栏直接显示该板块图标，两项及以上折叠为头像。「我的」只能在其它四个板块全部关闭后关闭；全部关闭时默认显示「我的」。')}
    ${sectionGroup('推荐页板块',sectionAreaPreviewHTML('recommend')+`<div class="group">${homeFeedSettingsRows()}</div>`,'横屏分组将平台横排固定在顶部，点选后只显示该平台。平台按这里设置的顺序排列，至少保留一个。')}
    ${sectionGroup('我的音乐板块',sectionAreaPreviewHTML('library')+librarySectionRows(),'点右侧三个点可调整“我的”页里的顺序；关掉的项不再显示。')}
    ${sectionGroup('主页歌单展示',`<div class="group">${toggleRow('创建的歌单','libCreatedLists',()=>{if(route.kind==='library')render();})}${toggleRow('收藏的歌单','libCollectedLists',()=>{if(route.kind==='library')render();})}${toggleRow('我喜欢的音乐显示在创建的歌单','showLikedInCreated',()=>{if(route.kind==='library')render();})}${toggleRow('展示其他已登录账号的歌单','libraryShowsOtherAccountsPlaylists',()=>{invalidateOtherAccountPlaylists();loadOtherAccountScopes();refreshSettings();if(route.kind==='library')render();})}${otherAccountScopeRows()}</div>`)}
    ${sectionGroup('右上角功能管理',sectionAreaPreviewHTML('topRight')+'<div class="group">'+toggleRow('切换账号','showQuickAccount',()=>{refreshLibraryActions();refreshSettings();},true)+toggleRow('搜索按钮','showQuickSearch',()=>{refreshLibraryActions();refreshSettings();},true)+toggleRow('私信','showQuickMessages',()=>{refreshLibraryActions();refreshSettings();},true)+'</div>')}
    <p class="group-note">板块管理自由度极高，配合“主页外观”，您能够在此打造专属于您个性化的界面</p>`;
    }
    case 'car': return carSettingsHTML(group);
    case 'player': return `<div class="group-label">播放器页面</div>${group(playerPageSettingsRows())}<div class="group-label">歌单封面风格</div>${group(collectionCoverSettingsRows())}`;
    case 'general': {
      const expLabel=isExtraMode()?'探索':'精选';
      const langRow=selectRow('语言','appLanguage',[['system','跟随系统'],['zh-Hans','简体中文'],['en','English']],async value=>{
        await native('appLanguage',{value}).catch(()=>{});
        location.reload();
      },prefs.appLanguage||'system');
      return group(langRow+toggleRow('触控反馈','touchFeedback')+toggleRow('点击搜索自动弹出键盘','searchAutoKeyboard','',false)+toggleRow('播放时播放器页面屏幕常亮','keepPlayerScreenOn',syncPlayerScreenOn)+selectRow('冷启动板块','startTab',[['auto','自动（第一个板块）'],['home','推荐'],['explore',expLabel],['fm','漫游'],['library','我的'],['search','搜索']])+androidAutoSettingsRow())+group(durationReportSettingsRow());
    }
    case 'appearance': {
      const uiScalePct=Math.round(clampUiFontScale(prefs.uiFontScale)*100);
      const size=stepperRow(`全局字体大小 ${uiScalePct}%`,uiScalePct>85,uiScalePct<135,()=>setUiFontScale((uiScalePct-5)/100),()=>setUiFontScale((uiScalePct+5)/100));
      return group(`${selectRow('主题','appearance',[['system','跟随系统'],['light','浅色'],['dark','深色']])}${selectRow('主页风格','libraryLayoutStyle',[['list','列表主页'],['bigCover','大图主页']],()=>{invalidateTabViews();if(route.kind==='library')render();},prefs.libraryLayoutStyle||'list')}${selectRow('玻璃样式','glassStyle',[['native','原生磨砂'],['frost','高透磨砂'],['clear','清透玻璃'],['off','关闭']],applyTheme)}${libraryGlassRow()}${toggleRow('平台主题色','platformColors',()=>{invalidateTabViews();chromeKey='';renderChrome();},true)}${toggleRow('主界面环境色','ambient',()=>{refreshSettings();refreshAmbient();})}${prefs.ambient?ambientIntensityRow():''}`)+
        group(size)+
        '<p class="group-note">全局字体大小等比例缩放界面文字（不影响歌词大小）。</p>'+(prefs.libraryGlass?wallpaperSection():'');
    }
    default: return `<div class="settings-index">${settingsIndexHTML()}</div>
      <div class="settings-search-dock"><div class="settings-search glass">${icon('search')}<input id="settings-search-input" type="search" placeholder="搜索设置" aria-label="搜索设置" value="${e(settingsSearchQuery)}"><button type="button" class="settings-search-clear"${settingsSearchQuery?'':' hidden'} aria-label="清空搜索">${icon('close')}</button></div><button type="button" class="settings-search-cancel glass" hidden>取消</button></div>`;
  }
}
function openSettings(){
  showSettingsCategory(settingsCategory,'',false);
  void loadQQStatus();
}
window.visualViewport?.addEventListener('resize',fitSettingsKeyboard);
const DISCLAIMER_CLAUSES=[
 ['软件性质','Antunes 是开源的非官方第三方音乐客户端，与网易云音乐、QQ 音乐、酷狗音乐、汽水音乐、波点音乐及其关联公司均无隶属、合作、授权或背书关系。上述名称与商标归各自权利人所有，仅用于说明兼容的服务。'],
 ['内容与版权','Antunes 不存储、上传或分发任何音频内容。歌曲、歌词、封面、评论等均由你登录的音乐平台实时提供，版权归原权利人所有。请支持正版音乐，通过平台会员获取相应权益。'],
 ['第三方音源','当前平台无法播放某首歌时，Antunes 会按你的设置从其他已登录平台匹配同一首歌播放；你也可以自行导入第三方音源脚本。Antunes 不内置、不提供也不推荐任何第三方音源，导入的脚本及其访问的服务不由 Antunes 控制，其可用性、准确性与合法性均无法保证，由你自行选择并承担责任，请遵守所在地法律法规。'],
 ['账号风险','Antunes 通过非官方接口访问平台服务，可能不符合相关平台的用户协议。由此可能导致登录失效、功能受限，甚至账号被限制或封禁，相关风险由你自行承担。请勿用于批量、自动化或其他异常访问。'],
 ['数据与隐私','Antunes 不设服务器，不收集个人信息或使用数据。登录凭证仅保存在本机（钥匙串 / 应用私有目录），只用于向对应平台发送请求。“导出登录数据”生成的内容包含凭证，请勿分享给他人。'],
 ['下载与缓存','下载与缓存的内容仅供你在本机离线收听，不得传播、分享或用于商业用途。会员到期或版权变更后，请删除相应内容。缓存清理可在「存储空间」里完成。'],
 ['用途与许可','本项目以个人学习、研究与交流为目的开发。请勿将本软件用于违反法律法规或侵犯他人合法权益的用途；通过本软件获取的音频、歌词、封面等内容不得用于商业用途或二次传播。本软件以 LGPL-3.0-only 许可证发布，使用、修改与分发须遵守该许可证。'],
 ['无担保与责任限制','本软件按“现状”提供，不保证持续可用、没有错误或适合特定用途。在法律允许的范围内，开发者不对因使用或无法使用本软件造成的任何直接或间接损失承担责任，包括但不限于账号封禁、数据丢失或设备问题。'],
 ['权利通知','如果你认为本项目侵犯了你的合法权益，请通过 GitHub Issues 联系开发者，核实后将及时处理。'],
 ['条款变更','本声明可能随版本更新而修订。如不同意本声明的任何内容，请停止使用并删除本软件。']
];
function openDisclaimer(){
  const body=DISCLAIMER_CLAUSES.map(([t,b],i)=>`<h3>${i+1}. ${e(t)}</h3><p class="notice">${e(b)}</p>`).join('');
  showOverlay('disclaimer',`<div class="pad"><p class="notice">使用 Antunes 前，请仔细阅读以下条款。继续使用即表示你已阅读、理解并接受全部内容。</p>${body}</div>`,{title:'免责声明'});
}
function openSponsor(){
  showOverlay('sponsor',`<div class="pad" style="text-align:center"><p class="notice" style="margin-bottom:16px">Antunes 开源免费。如果它对你有帮助，欢迎自愿捐赠，支持后续开发。</p><div style="display:grid;grid-template-columns:1fr 1fr;gap:14px"><div style="background:var(--surface);border-radius:16px;padding:14px"><img src="wechat-pay.svg" alt="微信收款码" style="width:100%;aspect-ratio:1;border-radius:10px;background:#fff;display:block"><strong style="display:block;margin-top:10px;font-size:.9375rem">微信</strong></div><div style="background:var(--surface);border-radius:16px;padding:14px"><img src="alipay.svg" alt="支付宝收款码" style="width:100%;aspect-ratio:1;border-radius:10px;background:#fff;display:block"><strong style="display:block;margin-top:10px;font-size:.9375rem">支付宝</strong></div></div></div>`,{title:'赞助'});
}
function openAbout(){
  // 深色模式下用深色版图标（和桌面图标一致），浅色仍用浅色版。
  const aboutIcon=document.documentElement.getAttribute('data-theme')==='dark'?'icon-dark.png':'icon.png';
  showOverlay('about',`<div class="about"><img src="${aboutIcon}" alt="Antunes 图标"><h2>Antunes</h2><p>随心而听的第三方聚合音乐客户端</p><div class="group about-meta"><div class="list-row about-row"><span class="about-row-icon">${icon('user')}</span><strong>作者</strong><small>Anyu</small></div><div class="list-row about-row"><span class="about-row-icon">${icon('album')}</span><strong>当前版本</strong><small>${APP_VERSION}</small></div><div class="list-row about-row about-row-action" role="button" tabindex="0" data-check-update><span class="about-row-icon">${icon('download')}</span><strong>检查更新</strong><small>›</small></div><div class="list-row about-row about-row-action" role="button" tabindex="0" data-contact-qq><span class="about-row-icon">${icon('user')}</span><strong>联系我</strong><small>QQ ›</small></div><div class="list-row about-row about-row-action" role="button" tabindex="0" data-open-group><span class="about-row-icon">${icon('chat')}</span><strong>交流群</strong><small>Telegram ›</small></div><div class="list-row about-row about-row-action" role="button" tabindex="0" data-open-repo><span class="about-row-icon">${icon('link')}</span><strong>仓库</strong><small>Anyu1014/Antunes ›</small></div><div class="list-row about-row about-row-action" role="button" tabindex="0" data-open-sponsor><span class="about-row-icon">${icon('heart')}</span><strong>赞助</strong><small>›</small></div><div class="list-row about-row about-row-action" role="button" tabindex="0" data-open-disclaimer><span class="about-row-icon">${icon('shield')}</span><strong>查看完整免责声明</strong><small>›</small></div>${listRow('开源许可','album',openLicenses)}</div><p class="notice" style="margin-top:16px">许可证：LGPL-3.0-only</p></div>`,{title:'关于'});$('[data-check-update]').onclick=()=>native('checkAppUpdate').catch(()=>native('openUrl',{url:'https://github.com/Anyu1014/Antunes/releases/latest'}).catch(()=>toast('无法打开发布页')));const contactQQ=$('[data-contact-qq]');if(contactQQ)contactQQ.onclick=()=>native('openUrl',{url:'mqqapi://card/show_pslcard?src_type=internal&version=1&uin=2164206282&card_type=person&source=sharecard'}).catch(()=>native('openUrl',{url:'mqqwpa://im/chat?chat_type=wpa&uin=2164206282'}).catch(()=>{navigator.clipboard?.writeText('2164206282').catch(()=>{});toast('未检测到 QQ，已复制 QQ 号：2164206282');}));const repo=$('[data-open-repo]');if(repo)repo.onclick=()=>native('openUrl',{url:'https://github.com/Anyu1014/Antunes'}).catch(()=>{});const group=$('[data-open-group]');if(group)group.onclick=()=>native('openUrl',{url:'https://t.me/+uQ0220lWShpjYTE1'}).catch(()=>{});const sponsor=$('[data-open-sponsor]');if(sponsor)sponsor.onclick=()=>openSponsor();const disc=$('[data-open-disclaimer]');if(disc)disc.onclick=()=>openDisclaimer();}
function openLicenses(){showOverlay('licenses',`<div class="pad"><h3>Kumone</h3><p class="notice">Copyright © missuo / MOE AI LLC 与贡献者。源码与改动适用 LGPL-3.0-only；发行源码包含完整 LICENSE、COPYING。Anyu 磨砂样式由本机 Anyu 项目复用。</p><h3>QRCode</h3><p class="notice">node-qrcode · Copyright © 2012–2015 Ryan Day, 2015–2017 Soldair, 2016–2017 Enrico La Monica · MIT License。完整文本随应用 QRCODE-LICENSE.txt 附带。</p></div>`,{title:'开源许可'});}
function splitStorageBuckets(raw){
  if(!raw)return {app:null,music:null};
  const app={},music={'在线播放缓存':0,'自定义音源音频与索引':0};
  for(const [name,bytes] of Object.entries(raw)){
    // Older debug bridges reported the audio directory without the index.
    const key=name==='自定义音源音频'?'自定义音源音频与索引':name;
    if(Object.prototype.hasOwnProperty.call(music,key))music[key]+=bytes;
    else app[key]=bytes;
  }
  return {app,music};
}
function storageBreakdownRow(title,symbol,buckets){
  const entries=Object.entries(buckets||{});
  const size=buckets?sizeText(entries.reduce((sum,[,value])=>sum+value,0)):'—';
  return listRow(title,symbol,()=>{
    if(!buckets){toast('暂未获取到占用明细');return;}
    const rows=entries.map(([label,value])=>'<div class="list-row"><span>'+e(label)+'</span><span class="row-value">'+sizeText(value)+'</span></div>').join('');
    showOverlay('storageDetails',rows,{title});
  },'<span class="row-value">'+size+'</span>');
}
function confirmSongCacheClear(){
  let busy=false;
  const message='清除在线播放缓存、自定义音源音频和索引。正在使用的音频可能暂时保留，不影响已下载歌曲、歌词或账号。';
  async function clear(){
    if(busy)return;
    busy=true;
    const panel=document.querySelector('#overlay .sheet');
    try{
      await native('clearSongCache');
      if(panel?.isConnected&&overlayKind==='confirm'){
        closeOverlay();
        if(overlayKind==='storage')await openStorage(true);
      }
      toast('已清理可释放的歌曲缓存');
    }catch(err){toast(err.message||'清理失败，请稍后重试');}
    finally{busy=false;}
  }
  showOverlay('confirm','<div class="login"><p>'+message+'</p>'+button('确认清除',clear,'primary danger')+
    button('取消',()=>closeOverlay(),'muted-button')+'</div>',{title:'清除歌曲缓存',compact:true});
}
async function openStorage(replace=false){
  const {app,music}=splitStorageBuckets(await native('appDataStats').catch(()=>null));
  const items=await native('downloads');const stats=(await native('lyricStats'))||{count:0,bytes:0};
  const total=items.reduce((sum,t)=>sum+(t.bytes||0),0);
  showOverlay('storage',`<div class="storage-total"><strong>${sizeText(total)}</strong><p class="secondary">${items.length} 首本地歌曲</p><div class="storage-bar"></div></div>
  <div class="group">${button(`<span><svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M4 6a2 2 0 0 1 2-2h8l6 6v10a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6Z"/></svg><span>图片缓存</span></span><span class="row-value">${items.length?'已缓存封面':'无'}</span>`,()=>{toast('封面随下载歌曲保留，可在此清理浏览缓存');},'list-row')}
  ${button('<span>清除图片缓存</span>',()=>{cache.clear();native('clearMotionCoverCache').catch(()=>{});toast('图片缓存已清理');openStorage(true);},'list-row accent')}
  </div>
  <p class="group-note">清除后保留已下载歌曲的封面。</p>
  <div class="group">${storageBreakdownRow('歌曲缓存','music',music)}
  ${button('<span>清除歌曲缓存</span>',confirmSongCacheClear,'list-row accent')}
  ${listRow('歌词/评论缓存','lyrics',()=>{toast(stats.count?'歌词与评论缓存保存在本地':'还没有歌词/评论缓存');},`<span class="row-value">${stats.count?stats.count+' 项 · '+sizeText(stats.bytes):'无'}</span>`)}
  ${button('<span>清除歌词/评论缓存</span>',async()=>{const s2=await native('lyricStats');if(!(s2&&s2.count>0)){toast('还没有歌词/评论缓存');return;}confirmAction('清除歌词/评论缓存',`将删除 ${s2.count} 项本地歌词与评论缓存，联网后会重新获取。`,async()=>{await native('clearLyrics');closeOverlay();openStorage(true);});},'list-row accent')}
  </div>
  <p class="group-note">歌词随下载一起保存，清除后需要联网重新获取。</p>
  <div class="group">${listRow('已下载','music',()=>{closeOverlay(true);navigate({kind:'downloads'});},`<span class="row-value">${sizeText(total)}</span>`)}
  ${storageBreakdownRow('应用数据','cloud',app)}
  </div>`,{title:'存储空间',replace});
}
const eqPresets={关闭:[0,0,0,0,0,0,0,0,0,0],流行:[-1,1,3,4,3,1,-1,-1,1,2],摇滚:[4,3,1,-1,-2,-1,2,4,5,4],古典:[3,2,0,-1,-1,0,1,3,4,3],爵士:[3,2,1,2,-2,-2,0,2,3,4],电子:[5,4,1,0,-2,2,1,3,4,5],人声:[-3,-2,-1,2,4,4,3,1,-1,-2],低音增强:[6,5,4,2,0,0,0,0,0,0],高音增强:[0,0,0,0,0,1,2,4,5,6]};
let playPanelKind='';
function closePlayPanel(){const l=document.getElementById('np-float');if(l)l.remove();playPanelKind='';}
function openPlayPanel(kind,title,html,after){
  closePopover();
  let l=document.getElementById('np-float');
  if(l&&playPanelKind===kind){
    const head=l.querySelector('.pp-head strong');
    const body=l.querySelector('.pp-body');
    if(head&&body){
      head.textContent=title;
      body.innerHTML=html;
      if(after)after(l);
      return l;
    }
  }
  closePlayPanel();
  l=document.createElement('div');l.id='np-float';l.className='np-float';document.body.appendChild(l);
  l.innerHTML=`<div class="np-float-scrim"></div><section class="play-panel${kind==='queue'?' queue-panel':kind==='quality'?' quality-panel':''}" role="dialog" aria-label="${e(title)}"><div class="np-grab"><i></i></div><header class="pp-head"><strong>${e(title)}</strong><button class="pp-done" aria-label="完成">完成</button></header>${kind==='quality'?'<div class="quality-status" role="status" aria-atomic="true" hidden><i class="spinner" aria-hidden="true"></i><span></span></div>':''}<div class="pp-body">${html}</div></section>`;
  playPanelKind=kind;
  l.querySelector('.np-float-scrim').addEventListener('click',closePlayPanel);
  l.querySelector('.pp-done').addEventListener('click',closePlayPanel);
  if(after)after(l);
  return l;
}
function openEQ(){openPlayPanel('eq','音效',`<div class="chips">${Object.entries(eqPresets).map(([name,bands])=>button(name,async()=>{prefs.eqBands=[...bands];prefs.eqEnabled=name!=='关闭';savePrefs();await native('eq',{bands,enabled:prefs.eqEnabled});openEQReplace();},'chip')).join('')}</div><div class="group">${toggleRow('启用音效','eqEnabled')}</div><div class="eq-grid">${[31,62,125,250,500,'1k','2k','4k','8k','16k'].map((f,n)=>`<label class="eq-band"><span id="db-${n}">${prefs.eqBands[n]}dB</span><input type="range" min="-12" max="12" value="${prefs.eqBands[n]}" aria-label="${f} Hz" ${bindChange(async ev=>{prefs.eqBands[n]=Number(ev.target.value);prefs.eqEnabled=true;savePrefs();$('#db-'+n).textContent=prefs.eqBands[n]+'dB';await native('eq',{bands:prefs.eqBands,enabled:true});})}><span>${f}</span></label>`).join('')}</div><p class="group-note">均衡器通过 Android 原生音频会话生效。频点会映射到设备支持的硬件频段。</p>`);const toggle=document.querySelector('#np-float input[aria-label="启用音效"]');toggle.addEventListener('change',()=>native('eq',{bands:prefs.eqBands,enabled:toggle.checked}).catch(errorToast));}
function openEQReplace(){openEQ();}
function ago(ms){const d=Date.now()-Number(ms||0);if(!isFinite(d)||d<0)return '';const m=Math.floor(d/60000);if(m<1)return '刚刚';if(m<60)return m+'分钟前';const h=Math.floor(m/60);if(h<24)return h+'小时前';const day=Math.floor(h/24);if(day<30)return day+'天前';const mo=Math.floor(day/30);if(mo<12)return mo+'个月前';return Math.floor(mo/12)+'年前';}
function closeComments(){const l=document.getElementById('cc-layer');if(l)l.remove();const np=document.querySelector('.now-playing');if(np){np.classList.remove('np-dimmed');np.classList.remove('np-shrunk');}}
const commentMatchCache=new Map();
function trackOriginPlatform(t){
  if(!t)return activePlatform();
  if(['kugou','qishui','bodian'].includes(t.platform))return t.platform;
  if(t.platform==='qq'||t.mid)return 'qq';
  if(t.platform==='netease')return 'netease';
  if(isExtraMode())return extraAccount.platform||'netease';
  if(isQQMode())return 'qq';
  return 'netease';
}
function trackArtistLabel(t){
  if(typeof t?.artist==='string'&&t.artist.trim())return t.artist.trim();
  const list=Array.isArray(t?.artists)?t.artists:(Array.isArray(t?.ar)?t.ar:null);
  if(list)return list.map(a=>typeof a==='string'?a:(a?.name||'')).filter(Boolean).join(' ');
  if(typeof t?.artists==='string')return t.artists;
  return '';
}
function trackDurationMs(t){
  const raw=Number(t?.duration??t?.dt??0);
  if(!isFinite(raw)||raw<=0)return 0;
  return raw<10000?raw*1000:raw;
}
async function resolveTrackForComments(t,targetPlatform){
  const origin=trackOriginPlatform(t);
  if(targetPlatform===origin){
    if(origin==='qq'&&Number(t.songid||t.songId||t.id)>0)return {...t,id:Number(t.songid||t.songId||t.id)};
    if(origin!=='qq'&&(origin!=='kugou'||t.kugouHash||Number(t.kugouAlbumAudioId)>0||Number(t.kugouMixSongId)>0))return t;
  }
  const key=`${origin}:${t.id}:${targetPlatform}`;
  if(commentMatchCache.has(key))return commentMatchCache.get(key);
  const title=String(t.name||'').trim();
  if(!title)return null;
  const artist=trackArtistLabel(t).trim();
  const fullQuery=artist?`${title} ${artist}`:title;
  const searchOn=async q=>{
    if(targetPlatform==='netease'){
      const res=await api('/cloudsearch/pc',{s:q,type:1,limit:8,offset:0,total:true});
      return res?.result?.songs||[];
    }
    if(targetPlatform==='qq'){
      const res=await native('qqSearch',{query:q,type:1,limit:8});
      return res?.result?.songs||[];
    }
    const res=await native('extraSearch',{query:q,type:1,limit:8,platform:targetPlatform});
    return res?.songs||[];
  };
  let candidates=await searchOn(fullQuery);
  if(!candidates.length&&artist)candidates=await searchOn(title);
  if(!candidates.length)return null;
  const normTitle=motionCoverNormalize(title),normArtist=motionCoverNormalize(artist);
  const targetDur=trackDurationMs(t);
  let best=candidates[0],bestScore=-1;
  for(const item of candidates){
    const cTitle=motionCoverNormalize(item?.name||'');
    const cArtist=motionCoverNormalize(trackArtistLabel(item));
    let s=0;
    if(normTitle){
      if(cTitle===normTitle)s+=100;
      else if(cTitle&&(cTitle.includes(normTitle)||normTitle.includes(cTitle)))s+=45;
    }
    if(normArtist&&cArtist){
      if(cArtist===normArtist)s+=60;
      else if(cArtist.includes(normArtist)||normArtist.includes(cArtist))s+=40;
    }
    const cDur=trackDurationMs(item);
    if(targetDur>0&&cDur>0&&Math.abs(targetDur-cDur)<=5000)s+=20;
    if(s>bestScore){bestScore=s;best=item;}
  }
  const matched={...best,platform:targetPlatform};
  commentMatchCache.set(key,matched);
  return matched;
}
function commentCacheKey(t,platform){
  const title=String(t?.name||'').trim().toLowerCase();
  const artist=String(trackArtistLabel(t)||'').trim().toLowerCase();
  if(title)return `${platform}:${title}|${artist}`;
  return `${platform}:id:${t?.id||''}`;
}
async function readLocalCommentCache(t,platform){
  try{
    const res=await native('readCommentCache',{key:commentCacheKey(t,platform)});
    return (res&&typeof res==='object'&&!Array.isArray(res))?res:null;
  }catch{return null;}
}
function writeLocalCommentCache(t,platform,payload){
  try{
    const slim={
      ...payload,
      hot:(payload.hot||[]).slice(0,60),
      latest:(payload.latest||[]).slice(0,60),
      savedAt:Date.now()
    };
    void native('writeCommentCache',{key:commentCacheKey(t,platform),data:JSON.stringify(slim)}).catch(()=>{});
  }catch{}
}
async function fetchPlatformComments(targetTrack,targetPlatform,{page=0,offset=0,pageSize=30,sort='both'}={}){
  if(['kugou','qishui','bodian'].includes(targetPlatform)){
    return native('extraComments',{track:{...targetTrack,platform:targetPlatform},page,sort});
  }
  if(targetPlatform==='qq'){
    const id=Number(targetTrack.songid||targetTrack.songId||targetTrack.id);
    const hotOnly=sort==='hot';
    const response=await native('qqComments',{id,page,hotOnly});
    if(page||hotOnly||response?.comments?.length||response?.hotComments?.length||!targetTrack.mid)return response;
    const found=await native('qqSearch',{query:targetTrack.name,type:1,limit:15});
    const exact=found?.result?.songs?.find(x=>x.mid===targetTrack.mid&&Number(x.id)>0&&Number(x.id)!==id);
    if(!exact)return response;
    return native('qqComments',{id:exact.id,page,hotOnly:false});
  }
  if(sort==='hot'){
    const res=await api('/v1/resource/hotcomments/R_SO_4_'+targetTrack.id,{limit:pageSize,offset,beforeTime:0});
    return {
      hotComments:res?.hotComments||[],
      comments:[],
      total:res?.total||0,
      more:res?.hasMore!==undefined?!!res.hasMore:(res?.more!==false&&(res?.hotComments||[]).length>=pageSize)
    };
  }
  return api('/v1/resource/comments/R_SO_4_'+targetTrack.id,{limit:pageSize,offset,beforeTime:0});
}
function renderCommentPlatformTabs(selectedPlatform,onSelect,isNowPlaying=false){
  return `<div class="chip-row cc-platform-tabs${isNowPlaying?' np':''}" data-platform="${e(selectedPlatform)}">${PLATFORM_IDS.map(p=>button(e(platformShortName(p)),()=>onSelect(p),`chip${p===selectedPlatform?' active':''}`)).join('')}</div>`;
}
async function openComments(t=player.queue[player.index]){if(!t||!t.id)return;
  // 评论浮在播放页之上（iOS 行为）：独立图层，不动 #overlay，播放页保持可见。
  let layer=document.getElementById('cc-layer');
  if(!layer){layer=document.createElement('div');layer.id='cc-layer';document.body.append(layer);}
  const shell=(body)=>`<div class="scrim" ${bind(()=>closeComments())}></div><section class="comments-card comments-sheet" role="dialog" aria-modal="true" aria-label="歌曲评论"><div class="np-grab"><i></i></div>${body}</section>`;
  const npEl=document.querySelector('.now-playing');if(npEl)npEl.classList.add('np-dimmed');
  const pageSize=30;
  let selectedPlatform=trackOriginPlatform(t);
  let activeTarget=t;
  let hot=[],latest=[],total=0,hasMore=false,hasMoreHot=false,supportsLatest=true;
  let nextPage=1,nextOffset=pageSize,nextHotPage=1,nextHotOffset=pageSize;
  let loadingMore=false,loadingMoreHot=false;
  let tab='hot',loadGen=0,isLoading=true,loadError=null,unmatched=false;
  const artistText=trackArtistLabel(t);
  const renderHead=()=>`<header class="cc-head">${cover(t.cover,'cc-thumb')}<div class="cc-head-meta"><strong>${e(t.name)}</strong><small>${e(artistText)}${isLoading?'':` · ${count(total)} 条评论`}</small></div>${round('close',()=>closeComments(),'关闭评论','cc-close')}</header>${renderCommentPlatformTabs(selectedPlatform,switchPlatform)}`;
  const renderRow=(c)=>{
    const isExtra=['kugou','qishui','bodian'].includes(selectedPlatform);
    const isQQ=selectedPlatform==='qq';
    if(isExtra){
      return `<article class="cc-item"><div class="cc-item-head">${cover(c.user?.avatarUrl,'cc-avatar')}<div class="cc-item-meta"><strong>${e(c.user?.nickname)}</strong><small>${e(ago(c.time))}</small></div><span class="cc-like">${icon('thumb')}<span>${count(c.likedCount)}</span></span></div><p class="cc-text">${e(c.content)}</p></article>`;
    }
    return `<article class="cc-item"><div class="cc-item-head">${cover(c.user?.avatarUrl,'cc-avatar')}<div class="cc-item-meta"><strong>${e(c.user?.nickname)}</strong><small>${e(ago(c.time))}</small></div>${button(icon('thumb')+`<span>${count(c.likedCount)}</span>`,async()=>{if(isQQ){await native('qqLikeComment',{songId:activeTarget.id,commentId:String(c.commentId||''),like:!c.liked});c.liked=!c.liked;c.likedCount=Math.max(0,(c.likedCount||0)+(c.liked?1:-1));toast(c.liked?'已点赞':'已取消点赞');renderModal(true);return;}if(!loggedIn){openLogin();return;}await api(c.liked?'/v1/comment/unlike':'/v1/comment/like',{threadId:'R_SO_4_'+activeTarget.id,commentId:c.commentId});c.liked=!c.liked;c.likedCount=Math.max(0,(c.likedCount||0)+(c.liked?1:-1));toast(c.liked?'已点赞':'已取消点赞');renderModal(true);},`cc-like${c.liked?' on':''}`,`点赞 ${count(c.likedCount)}`)}</div><p class="cc-text">${e(c.content)}</p>${c.beReplied?.[0]?`<p class="cc-reply">回复 @${e(c.beReplied[0].user?.nickname)}：${e(c.beReplied[0].content)}</p>`:''}</article>`;
  };
  const bindInfiniteScroll=()=>{
    const listEl=layer.querySelector('.cc-list');
    if(!listEl||listEl.dataset.infWired)return;
    listEl.dataset.infWired='1';
    listEl.addEventListener('scroll',()=>{
      if(listEl.scrollTop+listEl.clientHeight>=listEl.scrollHeight-180){
        if(tab==='hot'){if(hasMoreHot&&!loadingMoreHot)void loadMoreHot();}
        else{if(hasMore&&!loadingMore)void loadMoreLatest();}
      }
    },{passive:true});
  };
  const renderModal=(preserveScroll=false)=>{
    if(!document.getElementById('cc-layer'))return;
    const prevScroll=preserveScroll?(layer.querySelector('.cc-list')?.scrollTop||0):0;
    let bodyHtml='';
    if(isLoading){
      bodyHtml=`<div class="loading"><span class="spinner"></span></div>`;
    }else if(loadError){
      bodyHtml=empty('评论加载失败',loadError,'wifi',button('重试',()=>loadPlatform(selectedPlatform,true),'muted-button'));
    }else if(unmatched){
      bodyHtml=empty('未找到匹配歌曲',`未在${platformFullName(selectedPlatform)}找到这首歌曲。`,'music');
    }else{
      const tabs=`<div class="segmented" style="margin:8px 16px 4px">${button('热门评论',()=>{if(tab!=='hot'){tab='hot';renderModal();}},tab==='hot'?'active':'')}${button('最新评论',()=>{if(tab!=='latest'){tab='latest';renderModal();}},tab==='latest'?'active':'')}</div>`;
      const list=tab==='hot'?hot:latest;
      const busy=tab==='hot'?loadingMoreHot:loadingMore;
      const moreFlag=tab==='hot'?hasMoreHot:hasMore;
      let content='';
      if(tab==='latest'&&!supportsLatest){
        content=empty('暂不支持最新评论',`${platformFullName(selectedPlatform)}暂未提供最新评论接口。`,'chat');
      }else if(list.length){
        content=list.map(renderRow).join('');
        if(busy){
          content+=`<div style="padding:14px 16px 24px;text-align:center"><span class="spinner"></span></div>`;
        }else if(moreFlag){
          content+=`<div style="padding:12px 16px 24px;text-align:center">${button('加载更多评论',tab==='hot'?loadMoreHot:loadMoreLatest,'pill')}</div>`;
        }else{
          content+=`<p class="secondary" style="padding:14px 16px 24px;text-align:center;font-size:.8125rem">没有更多评论了</p>`;
        }
      }else{
        content=empty(tab==='hot'?'还没有热门评论':'还没有最新评论');
      }
      bodyHtml=tabs+`<div class="cc-list">${content}</div>`;
    }
    const card=layer.querySelector('.comments-card');
    if(card&&card.querySelector('.cc-body')){
      const headEl=card.querySelector('.cc-head');
      const tabsEl=card.querySelector('.cc-platform-tabs');
      if(headEl)headEl.outerHTML=`<header class="cc-head">${cover(t.cover,'cc-thumb')}<div class="cc-head-meta"><strong>${e(t.name)}</strong><small>${e(artistText)}${isLoading?'':` · ${count(total)} 条评论`}</small></div>${round('close',()=>closeComments(),'关闭评论','cc-close')}</header>`;
      if(tabsEl)tabsEl.outerHTML=renderCommentPlatformTabs(selectedPlatform,switchPlatform);
      card.querySelector('.cc-body').innerHTML=bodyHtml;
    }else{
      layer.innerHTML=shell(renderHead()+`<div class="cc-body">${bodyHtml}</div>`);
      setupCommentsDrag(layer);
    }
    const listEl=layer.querySelector('.cc-list');
    if(listEl){
      if(preserveScroll&&prevScroll>0)listEl.scrollTop=prevScroll;
      bindInfiniteScroll();
    }
  };
  const loadMoreHot=async()=>{
    if(loadingMoreHot||!hasMoreHot||!activeTarget)return;
    const gen=loadGen,platform=selectedPlatform;
    loadingMoreHot=true;renderModal(true);
    try{
      const moreRes=await fetchPlatformComments(activeTarget,platform,{page:nextHotPage,offset:nextHotOffset,pageSize,sort:'hot'});
      if(gen!==loadGen||!document.getElementById('cc-layer'))return;
      const incoming=(moreRes?.hotComments&&moreRes.hotComments.length)?moreRes.hotComments:(moreRes?.comments||[]);
      const seen=new Set(hot.map(x=>String(x.commentId)));
      const fresh=incoming.filter(x=>!seen.has(String(x.commentId)));
      hot=hot.concat(fresh);
      if(moreRes?.total)total=Math.max(total,moreRes.total);
      nextHotPage++;nextHotOffset+=Math.max(pageSize,incoming.length);
      hasMoreHot=fresh.length>0&&(moreRes?.more!==false&&(platform==='qq'?!!moreRes?.more:incoming.length>0));
      writeLocalCommentCache(t,platform,{activeTarget,hot,latest,total,hasMore,hasMoreHot,supportsLatest});
    }catch(err){toast('加载更多热门评论失败：'+(err?.message||err));}
    finally{loadingMoreHot=false;if(gen===loadGen&&document.getElementById('cc-layer'))renderModal(true);}
  };
  const loadMoreLatest=async()=>{
    if(loadingMore||!hasMore||!activeTarget)return;
    const gen=loadGen,platform=selectedPlatform;
    loadingMore=true;renderModal(true);
    try{
      const moreRes=await fetchPlatformComments(activeTarget,platform,{page:nextPage,offset:nextOffset,pageSize,sort:'latest'});
      if(gen!==loadGen||!document.getElementById('cc-layer'))return;
      const incoming=moreRes?.comments||[];
      const seen=new Set(latest.map(x=>String(x.commentId)));
      const fresh=incoming.filter(x=>!seen.has(String(x.commentId)));
      latest=latest.concat(fresh);
      if(moreRes?.total)total=Math.max(total,moreRes.total);
      nextPage++;nextOffset+=Math.max(pageSize,incoming.length);
      const isQQ=platform==='qq';
      hasMore=fresh.length>0&&(isQQ?!!moreRes?.more:(moreRes?.more!==false&&incoming.length>0));
      writeLocalCommentCache(t,platform,{activeTarget,hot,latest,total,hasMore,hasMoreHot,supportsLatest});
    }catch(err){toast('加载更多评论失败：'+(err?.message||err));}
    finally{loadingMore=false;if(gen===loadGen&&document.getElementById('cc-layer'))renderModal(true);}
  };
  const loadPlatform=async(platform,force=false)=>{
    const gen=++loadGen;
    selectedPlatform=platform;
    isLoading=true;loadError=null;unmatched=false;loadingMore=false;loadingMoreHot=false;
    hot=[];latest=[];total=0;hasMore=false;hasMoreHot=false;supportsLatest=true;
    nextPage=1;nextOffset=pageSize;nextHotPage=1;nextHotOffset=pageSize;
    let showedCache=false;
    const cached=await readLocalCommentCache(t,platform);
    if(gen!==loadGen||!document.getElementById('cc-layer'))return;
    if(cached&&((cached.hot&&cached.hot.length)||(cached.latest&&cached.latest.length))){
      activeTarget=cached.activeTarget||t;
      hot=cached.hot||[];
      latest=cached.latest||[];
      total=cached.total||0;
      hasMore=!!cached.hasMore;
      hasMoreHot=!!cached.hasMoreHot;
      supportsLatest=cached.supportsLatest!==false;
      nextOffset=Math.max(pageSize,latest.length);
      nextHotOffset=Math.max(pageSize,hot.length);
      nextPage=Math.max(1,Math.ceil(latest.length/pageSize));
      nextHotPage=Math.max(1,Math.ceil(hot.length/pageSize));
      tab=hot.length?'hot':'latest';
      isLoading=false;showedCache=true;
      renderModal();
      if(!force&&Date.now()-(cached.savedAt||0)<600000)return;
    }else{
      renderModal();
    }
    try{
      const target=await resolveTrackForComments(t,platform);
      if(gen!==loadGen||!document.getElementById('cc-layer'))return;
      if(!target){
        if(!showedCache){activeTarget=null;unmatched=true;isLoading=false;renderModal();}
        return;
      }
      activeTarget=target;
      const r=await fetchPlatformComments(target,platform,{page:0,offset:0,pageSize,sort:'both'});
      if(gen!==loadGen||!document.getElementById('cc-layer'))return;
      const isExtra=['kugou','qishui','bodian'].includes(platform);
      const isQQ=platform==='qq';
      hot=r.hotComments||[];
      latest=(r.comments||[]).slice();
      total=r.total||0;
      hasMore=isQQ?!!r.more:(isExtra?!!r.more:(r.more!==false&&latest.length>0));
      hasMoreHot=hot.length>0&&(total===0||hot.length<total);
      nextOffset=Math.max(pageSize,latest.length);
      nextHotOffset=hot.length;
      nextPage=1;nextHotPage=1;
      supportsLatest=isExtra?(r.supportsLatest!==false):true;
      tab=hot.length?'hot':'latest';
      isLoading=false;
      renderModal();
      writeLocalCommentCache(t,platform,{activeTarget:target,hot,latest,total,hasMore,hasMoreHot,supportsLatest});
    }catch(err){
      if(gen!==loadGen||!document.getElementById('cc-layer'))return;
      if(!showedCache){isLoading=false;loadError=err?.message||'评论加载失败';renderModal();}
    }
  };
  const switchPlatform=(platform)=>{
    if(platform===selectedPlatform&&!loadError)return;
    void loadPlatform(platform);
  };
  await loadPlatform(selectedPlatform);
}

const landscapePlayer=matchMedia('(orientation:landscape)');
let portraitPanel='artwork';
landscapePlayer.addEventListener('change',({matches})=>{
  if(overlayKind!=='nowPlaying')return;
  if(matches)portraitPanel=prefs.appleMusicPlayer?amPanel:(showLyric?'lyrics':'artwork');
  const target=matches?'lyrics':portraitPanel;
  if(prefs.appleMusicPlayer){
    if(amPanel!==target)switchAmPanel(target,true);
  }else if(showLyric!==(target==='lyrics'))toggleLyrics(true);
  if(matches)refreshLandscapePalette();
  else $('.now-playing')?.classList.remove('np-land-palette');
  const sheet=$('.now-playing');
  if(sheet)delete sheet.dataset.landDragging;
  if(prefs.appleMusicPlayer)registerAmControlsActivity();else registerTransportActivity();
  $('#np-pager')?.scrollTo({left:0,behavior:'instant'});
  requestAnimationFrame(()=>{syncMarqueeMeta();syncCoverProgress();if(showLyric)centerActiveLyric(true);});
  syncMotionCover();
});
function openNowPlaying(withLyrics){
  const t=player.queue[player.index];if(!t)return;
  closeOverlay(true);
  portraitPanel=(typeof withLyrics==='boolean'?withLyrics:!prefs.appleMusicPlayer&&prefs.nowPlayingLyrics)?'lyrics':'artwork';
  if(prefs.appleMusicPlayer){
    amPanel=landscapePlayer.matches?'lyrics':(typeof withLyrics==='boolean'&&withLyrics?'lyrics':'artwork');
    showLyric=amPanel==='lyrics';
    amControlsCollapsed=false;
    amControlsInteractionActive=false;
    amScrollTracker.downwardDistance=0;
    amScrollTracker.isInterfaceVisible=true;
  }else{
    showLyric=landscapePlayer.matches?true:(typeof withLyrics==='boolean'?withLyrics:!!prefs.nowPlayingLyrics);
  }
  activeLine=-1;
  showOverlay('nowPlaying',nowPlayingHTML(t),{raw:true});
  if(lyricID!==t.id)loadLyrics(t.id);
  loadChorus(t);
  if(showLyric)renderLyrics();else updateNowPlaying(true);
  transportCollapsed=false;applyTransportCollapse();setupSeek();setupPager();setupCommentsSwipe();setupDismissDrag();wireNowPlaying();
  if(!prefs.appleMusicPlayer)loadNowComments(t);
  if(prefs.appleMusicPlayer){wireAppleMusicPlayer(t);registerAmControlsActivity();}
  else if(showLyric)scheduleTransportIdle();
  syncMotionCover();
}
function nowPlayingLandscape(t){
  const on=isTrackLiked(t),meta=[t.artist,t.album?.name].filter(Boolean).join(' — ');
  const controlButton=(action,glyph,label,fn,cls='')=>`<button type="button" class="${cls}" data-transport="${action}" ${bind(fn)} aria-label="${label}">${icon(glyph)}</button>`;
  const dur=player.duration||t.duration||1,pos=player.position||0;
  return `<button class="np-land-close" ${bind(()=>closeOverlay(true))} aria-label="关闭播放页">${icon('down')}</button>
    <div class="np-land-track">
      <div class="np-land-cover ${transportPlaying()?'':'paused'}">
        ${landscapeArt(t)}
      </div>
      <div class="np-land-meta">
        <strong>${e(t.name)}</strong>
        <small class="np-meta-trigger" ${trackMetaTrigger()}>${e(meta)}</small>
      </div>
      <div class="np-land-seek">
        <input id="land-seek" type="range" min="0" max="${dur}" value="${pos}" aria-label="播放进度">
        <div class="np-land-time"><span id="land-elapsed">${time(pos)}</span><span id="land-remaining">${time(dur)}</span></div>
      </div>
      <div class="np-land-actions" aria-label="播放控制">
        ${controlButton('like',on?'heartFill':'heart',on?'取消喜欢':'喜欢',()=>likeTrack(player.queue[player.index]),on?'accent':'').replace('<button ','<button data-np-like="1" ')}
        ${controlButton('previous','skipBack','上一首',()=>control('previous'))}
        ${controlButton('toggle',transportPlaying()?'pause':'play',transportPlaying()?'暂停':'播放',()=>control('toggle'),'play-main')}
        ${controlButton('next','skipForward','下一首',()=>control('next'))}
        ${controlButton('mode',playModeIcon(player.mode),'播放方式',()=>openPlayModePicker())}
        ${controlButton('more','more','操作列表',()=>nowPlayingMenu(player.queue[player.index],player.index))}
      </div>
    </div>
    <div class="np-land-controls" aria-label="播放队列">${playerBottomBar(t,true)}</div>`;
}
function landscapeArt(t){
  const art=cover(t.cover||t.album?.picUrl,'np-land-art');
  return prefs.artworkLink&&(t.album?.mid||t.album?.id)
    ?button(art,()=>openAlbumForTrack(player.queue[player.index]),'np-land-art-link','打开专辑'):art;
}
function updateLandscapeTrack(root,t){
  const row=root.querySelector('.np-land-track');
  if(!row)return;
  setMarqueeText(row.querySelector('strong'),t.name||'');
  setMarqueeText(row.querySelector('small'),[t.artist,t.album?.name].filter(Boolean).join(' — '));
  const art=row.querySelector('.np-land-art-link,.np-land-art');
  if(art){art.outerHTML=landscapeArt(t);armCovers(row);}
  syncHeart(t);
}
function wireCoverSeek(){
  const ring=$('.np-land-ring'),seek=$('#seek');
  if(!ring||!seek||ring.dataset.wired)return;
  ring.dataset.wired='1';
  const label=ring.nextElementSibling;
  let pointer=null,track,snappedIdx=-1,downX=0,downY=0,hasDragged=false;
  function setRingSnap(idx){
    if(idx===snappedIdx)return;
    if(idx>=0)triggerChorusHaptic();
    snappedIdx=idx;
    ring.querySelectorAll('.chorus-dot').forEach(node=>{
      node.classList.toggle('snapped',Number(node.dataset.chorusIdx)===idx);
    });
  }
  function target(ev){
    const box=ring.getBoundingClientRect();
    const x=(ev.clientX-box.left)*300/box.width-150,y=(ev.clientY-box.top)*300/box.height-150;
    const [edge,u,v]=Math.abs(y)>=Math.abs(x)?(y<0?[0,x,y]:[2,-x,-y]):(x>0?[1,y,-x]:[3,-y,x]);
    const arc=Math.min(Math.PI/4,Math.atan2(Math.max(0,Math.abs(u)-138),Math.max(0,-v-138)));
    const rawFraction=Math.max(0,Math.min(1,(edge+.5+Math.sign(u)*(Math.min(138,Math.abs(u))+12*arc)/(276+6*Math.PI))/4));
    const total=Math.max(1,Number(seek.max));
    const snapped=hasDragged?{fraction:rawFraction,index:-1}:snapChorusFraction(rawFraction,total,0.022);
    setRingSnap(snapped.index);
    seek.dataset.chorusRingSnap='1';
    seek.value=String(Math.round(snapped.fraction*total));
    seek.dispatchEvent(new Event('input'));
    delete seek.dataset.chorusRingSnap;
    label.textContent=time(Number(seek.value));
    syncCoverProgress();
  }
  function finish(commit){
    if(pointer===null)return;
    pointer=null;hasDragged=false;label.hidden=true;
    setRingSnap(-1);
    if(commit&&landscapePlayer.matches&&track===player.queue[player.index]?.id){
      triggerChorusHaptic();
      seek.dataset.chorusRingSnap='1';
      seek.dispatchEvent(new Event('change'));
      delete seek.dataset.chorusRingSnap;
    }
    else {seek.dataset.dragging='false';seek.value=String(player.position||0);updateSeekFill(seek);$('#elapsed').textContent=time(player.position||0);}
    syncCoverProgress();
  }
  ring.addEventListener('pointerdown',ev=>{
    if(pointer!==null||Number(seek.max)<=1)return;
    pointer=ev.pointerId;track=player.queue[player.index]?.id;
    downX=ev.clientX;downY=ev.clientY;hasDragged=false;
    ring.setPointerCapture(pointer);label.hidden=false;target(ev);
  });
  ring.addEventListener('pointermove',ev=>{
    if(pointer!==ev.pointerId)return;
    if(!hasDragged&&Math.hypot(ev.clientX-downX,ev.clientY-downY)>6)hasDragged=true;
    target(ev);
  });
  ring.addEventListener('pointerup',ev=>{if(pointer===ev.pointerId){target(ev);finish(true);}});
  const cancel=ev=>{if(pointer===ev.pointerId)finish(false);};
  ring.addEventListener('pointercancel',cancel);
  ring.addEventListener('lostpointercapture',cancel);
  ring.addEventListener('keydown',ev=>{
    if(!['ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(ev.key))return;
    ev.preventDefault();
    seek.value=String(Number(seek.value)+(['ArrowUp','ArrowRight'].includes(ev.key)?10000:-10000));
    seek.dispatchEvent(new Event('change'));syncCoverProgress();
  });
  syncCoverProgress();
}
function syncCoverProgress(){
  if(!landscapePlayer.matches)return;
  const seek=$('#seek');
  if(!seek)return;
  const landSeek=$('#land-seek');
  if(landSeek){
    if(!landSeek.dataset.wired){
      landSeek.dataset.wired='1';
      landSeek.addEventListener('input',()=>{
        const el=$('#land-elapsed');
        if(el)el.textContent=time(Number(landSeek.value));
      });
      landSeek.addEventListener('change',()=>{
        control('seek',{value:Number(landSeek.value)});
      });
    }
    const maxVal=Math.max(1,Number(seek.max));
    if(Number(landSeek.max)!==maxVal)landSeek.max=String(maxVal);
    if(document.activeElement!==landSeek)landSeek.value=seek.value;
    const pct=100*Number(landSeek.value)/maxVal;
    landSeek.style.setProperty('--seek-progress',pct+'%');
    const el=$('#land-elapsed'),rem=$('#land-remaining');
    if(el)el.textContent=time(Number(landSeek.value));
    if(rem)rem.textContent=time(maxVal);
  }
  const cover=$('.np-land-cover');
  if(cover)cover.classList.toggle('paused',!transportPlaying());
  const modeBtn=$('.np-land-actions [data-transport="mode"]');
  if(modeBtn){
    const want=playModeIcon(player.mode);
    if(modeBtn.dataset.modeIcon!==want){modeBtn.dataset.modeIcon=want;modeBtn.innerHTML=icon(want);}
  }
}
function toggleLandscapeComments(){
  const pager=$('#np-pager');
  if(pager)pager.scrollTo({left:pager.scrollLeft<pager.clientWidth/2?pager.clientWidth:0,behavior:matchMedia('(prefers-reduced-motion: reduce)').matches?'instant':'smooth'});
}
async function refreshLandscapePalette(){
  const root=$('.now-playing');
  if(!root)return;
  root.classList.toggle('artwork-flow',prefs.artworkFlow!==false);
  const art=player.queue[player.index];
  mountFlow(root,imageURL(art?.cover||art?.album?.picUrl,1536),transportPlaying(),native);
  if(!landscapePlayer.matches&&prefs.artworkFlow===false)return;
  const t=player.queue[player.index],url=ambientArtworkURL(t?.cover||t?.album?.picUrl);
  if(!root||!url)return;
  try{
    const {primary,secondary}=await ambientPaletteFor(native,url);
    if(!root.isConnected||t.id!==player.queue[player.index]?.id)return;
    root.style.setProperty('--np-land-primary',`rgb(${primary.join(' ')})`);
    root.style.setProperty('--np-land-secondary',`rgb(${secondary.join(' ')})`);
    root.classList.toggle('np-land-palette',landscapePlayer.matches);
  }catch{}
}
const motionCoverState={gen:0,albumKey:'',url:'',baseColor:'',ready:false,intentionalPause:false,timer:0,baseTimer:0,phase:'',progress:0};
function renderMotionCoverProgress(){
  const el=$('#np-motion-progress');
  if(!el)return;
  const active=!prefs.motionCover||landscapePlayer.matches||showLyric||motionCoverState.ready||motionCoverState.phase!=='downloading';
  if(active){el.hidden=true;el.innerHTML='';return;}
  el.hidden=false;
  const pct=Math.max(0,Math.min(100,Math.round((Number(motionCoverState.progress)||0)*100)));
  el.innerHTML=`<div class="np-motion-progress-bar"><i style="width:${pct}%"></i></div><span>动态封面 ${pct}%</span>`;
}
window.addEventListener('motion-cover-progress',ev=>{
  const d=ev?.detail||{};
  if(!prefs.motionCover||landscapePlayer.matches)return;
  if(d.albumKey&&motionCoverState.albumKey&&d.albumKey!==motionCoverState.albumKey)return;
  motionCoverState.phase=d.phase||'';
  motionCoverState.progress=Number(d.progress)||0;
  renderMotionCoverProgress();
});
const motionCoverBaseCache=new Map();
function motionCoverNormalize(s){
  return String(s||'').normalize('NFKC').toLowerCase().replace(/[^\p{L}\p{N}]+/gu,'');
}
function motionCoverAlbumKey(t){
  if(!t)return '';
  const album=motionCoverNormalize(t.album?.name||t.al?.name||'');
  const firstArtist=(Array.isArray(t.artists)&&t.artists[0]?.name)||(Array.isArray(t.ar)&&t.ar[0]?.name)||String(t.artist||'').split(/[/、,，;；&＆]/)[0]||'';
  const artist=motionCoverNormalize(firstArtist);
  return album&&artist?`${artist}|${album}`:'';
}
function motionCoverReadableBase(r,g,b){
  const rgb=[r,g,b].map(v=>Math.max(0,Math.min(1,v/255)));
  const lin=rgb.map(v=>Math.pow(v,2.2));
  const lum=0.2126*lin[0]+0.7152*lin[1]+0.0722*lin[2];
  const scale=lum>0.16?Math.pow(0.16/lum,1/2.2):1;
  return `rgb(${rgb.map(v=>Math.round(v*scale*255)).join(' ')})`;
}
function ensureMotionCoverLayer(root){
  let layer=root.querySelector('.np-motion');
  if(layer)return layer;
  layer=document.createElement('div');
  layer.className='np-motion';
  layer.setAttribute('aria-hidden','true');
  layer.innerHTML='<div class="np-motion-base"></div><video class="np-motion-video" muted playsinline loop preload="auto"></video><div class="np-motion-top-scrim"></div>';
  const flow=root.querySelector('.np-flow');
  if(flow)flow.after(layer);else root.prepend(layer);
  return layer;
}
function shouldMotionCoverPlay(){
  return !!(prefs.motionCover&&overlayKind==='nowPlaying'&&!landscapePlayer.matches&&!showLyric&&motionCoverState.ready&&motionCoverState.url&&transportPlaying()&&!document.hidden);
}
function applyMotionCoverPlayback(){
  const root=document.querySelector('.now-playing');
  if(!root)return;
  const active=!!(prefs.motionCover&&overlayKind==='nowPlaying'&&!landscapePlayer.matches&&!showLyric&&motionCoverState.ready&&motionCoverState.url);
  root.classList.toggle('np-motion-active',active);
  const video=root.querySelector('.np-motion-video');
  if(!video)return;
  if(active&&transportPlaying()&&!document.hidden){
    motionCoverState.intentionalPause=false;
    video.loop=true;
    video.muted=true;
    if(video.ended||(Number.isFinite(video.duration)&&video.duration>0&&video.currentTime>=video.duration-0.05)){
      video.currentTime=0;
    }
    if(video.paused)video.play().catch(()=>{});
  }else if(!video.paused){
    motionCoverState.intentionalPause=true;
    video.pause();
  }
}
document.addEventListener('visibilitychange',()=>{if(!document.hidden){applyMotionCoverPlayback();resumeAlbumMotionCover();}});
window.addEventListener('focus',()=>{applyMotionCoverPlayback();resumeAlbumMotionCover();});
const albumMotionCoverState={gen:0,timer:0};
function clearAlbumMotionCover(page){
  albumMotionCoverState.gen++;
  clearTimeout(albumMotionCoverState.timer);
  albumMotionCoverState.timer=0;
  const scope=page||document;
  scope.querySelectorAll('.album-motion-video').forEach(v=>{
    v.onloadeddata=null;v.oncanplay=null;v.onplaying=null;
    try{v.pause();v.removeAttribute('src');v.load();}catch{}
    v.remove();
  });
}
function resumeAlbumMotionCover(){
  if(!prefs.motionCover||route.kind!=='album'||document.hidden)return;
  document.querySelectorAll('#page .album-motion-video').forEach(v=>{
    if(v.paused&&v.getAttribute('src'))v.play().catch(()=>{});
  });
}
async function syncAlbumMotionCover(page){
  const root=page||$('#page');
  if(!root||route.kind!=='album'||!prefs.motionCover||!detail){
    clearAlbumMotionCover(root);
    return;
  }
  const host=root.querySelector('.collection-art')||root.querySelector('.detail-cover-wrap');
  if(!host){clearAlbumMotionCover(root);return;}
  const seed=listTracks[0]||(detail.name?{
    id:detail.id||0,
    name:detail.name,
    artist:detail.artist?.name||'',
    artists:detail.artist?[{id:detail.artist.id||0,name:detail.artist.name||''}]:[],
    album:{id:detail.id||0,name:detail.name,picUrl:detail.coverImgUrl||detail.picUrl||''}
  }:null);
  if(!seed||!motionCoverAlbumKey(seed)){clearAlbumMotionCover(root);return;}
  const gen=++albumMotionCoverState.gen;
  clearTimeout(albumMotionCoverState.timer);
  albumMotionCoverState.timer=0;
  let hit=null;
  try{hit=await native('motionCover',{track:seed,cachedOnly:true});}catch{return;}
  if(gen!==albumMotionCoverState.gen||!host.isConnected)return;
  if(!hit?.url){
    await new Promise(resolve=>{albumMotionCoverState.timer=setTimeout(resolve,400);});
    if(gen!==albumMotionCoverState.gen||!host.isConnected)return;
    try{hit=await native('motionCover',{track:seed,cachedOnly:false});}catch{return;}
    if(gen!==albumMotionCoverState.gen||!host.isConnected)return;
  }
  if(!hit?.url)return;
  let video=host.querySelector('.album-motion-video');
  if(!video){
    video=document.createElement('video');
    video.className='album-motion-video';
    video.muted=true;video.playsInline=true;video.loop=true;video.autoplay=true;
    host.appendChild(video);
  }
  if(video.getAttribute('src')===hit.url){
    if(video.paused&&!document.hidden)video.play().catch(()=>{});
    return;
  }
  video.classList.remove('ready');
  const markReady=()=>{
    if(gen!==albumMotionCoverState.gen||!video.isConnected)return;
    video.classList.add('ready');
    if(video.paused&&!document.hidden)video.play().catch(()=>{});
  };
  video.onloadeddata=markReady;
  video.oncanplay=markReady;
  video.onplaying=markReady;
  video.src=hit.url;
}
function sampleMotionCoverBase(video){
  if(!video||video.videoWidth<=0||video.videoHeight<=0||video.readyState<2)return null;
  try{
    const vw=video.videoWidth,vh=video.videoHeight;
    const cv=document.createElement('canvas');
    cv.width=16;cv.height=4;
    const ctx=cv.getContext('2d');
    if(!ctx)return null;
    const sy=Math.floor(vh*0.9),sh=Math.max(1,vh-sy);
    ctx.drawImage(video,0,sy,vw,sh,0,0,16,4);
    const data=ctx.getImageData(0,0,16,4).data;
    let sr=0,sg=0,sb=0,cnt=0;
    for(let i=0;i<data.length;i+=4){
      if(data[i+3]===0)continue;
      sr+=data[i];sg+=data[i+1];sb+=data[i+2];cnt++;
    }
    if(!cnt||(sr+sg+sb)===0)return null;
    return motionCoverReadableBase(sr/cnt,sg/cnt,sb/cnt);
  }catch{return null;}
}
function ensureMotionCoverBase(video,base,url,gen,attempt=0){
  if(!video||!base||!url||gen!==motionCoverState.gen||!video.isConnected)return;
  const cached=motionCoverBaseCache.get(url);
  if(cached){
    motionCoverState.baseColor=cached;
    base.style.backgroundColor=cached;
    video.ontimeupdate=null;
    return;
  }
  const color=sampleMotionCoverBase(video);
  if(color){
    motionCoverBaseCache.set(url,color);
    motionCoverState.baseColor=color;
    base.style.backgroundColor=color;
    video.ontimeupdate=null;
    return;
  }
  if(attempt>=20)return;
  clearTimeout(motionCoverState.baseTimer);
  const retry=()=>{
    if(gen===motionCoverState.gen&&video.isConnected&&!motionCoverBaseCache.has(url)){
      ensureMotionCoverBase(video,base,url,gen,attempt+1);
    }
  };
  if(typeof video.requestVideoFrameCallback==='function'){
    try{video.requestVideoFrameCallback(()=>retry());return;}catch{}
  }
  motionCoverState.baseTimer=setTimeout(retry,120);
}
function resetMotionCover(){
  motionCoverState.gen++;
  clearTimeout(motionCoverState.timer);
  clearTimeout(motionCoverState.baseTimer);
  motionCoverState.timer=0;
  motionCoverState.baseTimer=0;
  motionCoverState.albumKey='';
  motionCoverState.url='';
  motionCoverState.baseColor='';
  motionCoverState.ready=false;
  motionCoverState.intentionalPause=false;
  motionCoverState.phase='';
  motionCoverState.progress=0;
  renderMotionCoverProgress();
  const root=document.querySelector('.now-playing');
  if(!root)return;
  root.classList.remove('np-motion-active');
  const video=root.querySelector('.np-motion-video');
  if(video){
    video.onloadedmetadata=null;
    video.onloadeddata=null;
    video.oncanplay=null;
    video.onplaying=null;
    video.ontimeupdate=null;
    video.onpause=null;
    video.onended=null;
    video.onstalled=null;
    motionCoverState.intentionalPause=true;
    video.pause();
    video.removeAttribute('src');
    video.load();
  }
}
async function syncMotionCover(){
  const root=document.querySelector('.now-playing');
  const t=player.queue[player.index];
  if(!root||overlayKind!=='nowPlaying'||!prefs.motionCover||landscapePlayer.matches||!t){
    resetMotionCover();
    return;
  }
  const layer=ensureMotionCoverLayer(root);
  const video=layer.querySelector('.np-motion-video');
  const base=layer.querySelector('.np-motion-base');
  const albumKey=motionCoverAlbumKey(t);
  if(!albumKey){resetMotionCover();return;}
  if(albumKey===motionCoverState.albumKey&&motionCoverState.url&&video.getAttribute('src')===motionCoverState.url){
    const cached=motionCoverBaseCache.get(motionCoverState.url)||motionCoverState.baseColor;
    if(cached){motionCoverState.baseColor=cached;base.style.backgroundColor=cached;}
    else ensureMotionCoverBase(video,base,motionCoverState.url,motionCoverState.gen);
    applyMotionCoverPlayback();
    return;
  }
  clearTimeout(motionCoverState.timer);
  clearTimeout(motionCoverState.baseTimer);
  motionCoverState.baseTimer=0;
  const gen=++motionCoverState.gen;
  motionCoverState.albumKey=albumKey;
  motionCoverState.url='';
  motionCoverState.baseColor='';
  motionCoverState.ready=false;
  motionCoverState.intentionalPause=false;
  motionCoverState.phase='';
  motionCoverState.progress=0;
  renderMotionCoverProgress();
  root.classList.remove('np-motion-active');
  if(video){video.onloadedmetadata=null;video.onloadeddata=null;video.oncanplay=null;video.onplaying=null;video.ontimeupdate=null;video.onpause=null;video.onended=null;video.onstalled=null;motionCoverState.intentionalPause=true;video.pause();video.removeAttribute('src');video.load();}
  let hit=null;
  try{hit=await native('motionCover',{track:t,cachedOnly:true});}catch{return;}
  if(gen!==motionCoverState.gen)return;
  if(!hit?.url){
    await new Promise(resolve=>{motionCoverState.timer=setTimeout(resolve,600);});
    if(gen!==motionCoverState.gen)return;
    try{hit=await native('motionCover',{track:t,cachedOnly:false});}catch{motionCoverState.phase='';renderMotionCoverProgress();return;}
    if(gen!==motionCoverState.gen)return;
  }
  if(!hit?.url){motionCoverState.phase='';motionCoverState.progress=0;renderMotionCoverProgress();return;}
  const freshRoot=document.querySelector('.now-playing');
  if(!freshRoot||!video.isConnected)return;
  motionCoverState.url=hit.url;
  motionCoverState.intentionalPause=false;
  const pre=motionCoverBaseCache.get(hit.url)||'';
  if(pre){motionCoverState.baseColor=pre;base.style.backgroundColor=pre;}
  else{base.style.backgroundColor='';}
  video.muted=true;video.playsInline=true;video.loop=true;video.autoplay=true;
  const markReady=()=>{
    if(gen!==motionCoverState.gen)return;
    if(!motionCoverState.ready){
      motionCoverState.ready=true;
      motionCoverState.phase='';motionCoverState.progress=0;renderMotionCoverProgress();
      applyMotionCoverPlayback();
    }
    ensureMotionCoverBase(video,base,hit.url,gen);
  };
  video.onloadedmetadata=()=>{if(gen===motionCoverState.gen&&transportPlaying()&&!document.hidden)video.play().catch(()=>{});};
  video.onloadeddata=markReady;
  video.oncanplay=markReady;
  video.onplaying=markReady;
  video.onpause=()=>{
    if(gen!==motionCoverState.gen||motionCoverState.intentionalPause||!shouldMotionCoverPlay())return;
    video.play().catch(()=>{});
    setTimeout(()=>{if(gen===motionCoverState.gen&&!motionCoverState.intentionalPause&&shouldMotionCoverPlay()&&video.paused)video.play().catch(()=>{});},150);
  };
  video.onended=()=>{
    if(gen!==motionCoverState.gen||!shouldMotionCoverPlay())return;
    video.currentTime=0;
    video.play().catch(()=>{});
  };
  video.onstalled=()=>{
    if(gen!==motionCoverState.gen||!shouldMotionCoverPlay()||!video.paused)return;
    video.play().catch(()=>{});
  };
  video.ontimeupdate=()=>{
    if(gen!==motionCoverState.gen)return;
    ensureMotionCoverBase(video,base,hit.url,gen);
  };
  video.src=hit.url;
  video.load();
  if(transportPlaying()&&!document.hidden)video.play().catch(()=>{});
}
let amPanel='artwork',amControlsCollapsed=false,amControlsInteractionActive=false,amControlsActivityGen=0,amIdleTimer=0,amVolume=0.75;
const amScrollTracker={downwardDistance:0,isInterfaceVisible:true};
function amUsesLyricsInterface(){
  return !!(prefs.appleMusicPlayer&&amPanel==='lyrics'&&(landscapePlayer.matches||lyrics.length)&&overlayKind==='nowPlaying');
}
function syncAmDockHeight(root=document.querySelector('.now-playing.np-apple-music')){
  const dock=root?.querySelector('.np-am-controls-dock');
  if(root&&dock&&dock.offsetHeight>0)root.style.setProperty('--am-dock-h',dock.offsetHeight+'px');
}
function applyAmControlsCollapse(){
  const root=document.querySelector('.now-playing.np-apple-music');
  if(!root)return;
  syncAmDockHeight(root);
  const collapse=!!prefs.hideTransport&&amPanel==='lyrics'&&amControlsCollapsed;
  root.classList.toggle('np-am-controls-collapsed',collapse);
  syncLandscapeButtons(root,collapse);
}
function scheduleAmControlsIdle(){
  clearTimeout(amIdleTimer);
  const gen=amControlsActivityGen;
  if(!prefs.hideTransport||!amUsesLyricsInterface()||!transportPlaying()||amControlsCollapsed||amControlsInteractionActive)return;
  amIdleTimer=setTimeout(()=>{
    if(gen!==amControlsActivityGen)return;
    if(!prefs.hideTransport||!amUsesLyricsInterface()||!transportPlaying()||amControlsCollapsed||amControlsInteractionActive)return;
    if(!$('.now-playing')?.dataset.landDragging)setAmControlsVisible(false);
  },3000);
}
function registerAmControlsActivity(){
  amControlsActivityGen++;
  clearTimeout(amIdleTimer);
  const prev=amControlsCollapsed;
  amControlsCollapsed=false;
  amScrollTracker.downwardDistance=0;
  amScrollTracker.isInterfaceVisible=true;
  applyAmControlsCollapse();
  if(prev&&!landscapePlayer.matches&&amPanel==='lyrics')setTimeout(()=>centerActiveLyric(true),320);
  scheduleAmControlsIdle();
}
function restartAmControlsIdleTimer(){
  amControlsActivityGen++;
  scheduleAmControlsIdle();
}
function setAmControlsVisible(visible){
  if(visible){registerAmControlsActivity();return;}
  if(!prefs.hideTransport||!transportPlaying()||!amUsesLyricsInterface()||amControlsCollapsed||amControlsInteractionActive)return;
  amControlsActivityGen++;
  clearTimeout(amIdleTimer);
  amControlsCollapsed=true;
  amScrollTracker.downwardDistance=0;
  amScrollTracker.isInterfaceVisible=false;
  applyAmControlsCollapse();
}
function toggleAmControlsFromTap(){
  if(prefs.hideTransport&&!amControlsCollapsed&&amUsesLyricsInterface()&&!amControlsInteractionActive){
    amControlsActivityGen++;
    clearTimeout(amIdleTimer);
    amControlsCollapsed=true;
    amScrollTracker.downwardDistance=0;
    amScrollTracker.isInterfaceVisible=false;
    applyAmControlsCollapse();
    return;
  }
  registerAmControlsActivity();
}
function renderAmQueue(container=$('#np-am-queue')){
  if(!container)return;
  const cur=player.queue[player.index];
  container.innerHTML=`<div class="np-am-queue-head"><span>待播清单 · ${player.queue.length} 首</span>${queueSourceButton()}${button(icon(playModeIcon(player.mode))+playModeLabel(player.mode),openPlayModePicker,'mode-chip','切换播放模式')}</div>
    <div class="track-list">${mapPlaybackQueue((item,i)=>`<div data-queue-index="${i}" class="track-row ${i===player.index?'current':''}">${button(`${cover(item.cover,'track-cover')}<span class="track-info"><strong>${e(item.name)}</strong><small>${e(item.artist)}</small></span>`,()=>{if(!player.fm&&!player.styleRadio)play(player.queue,i);else if(i!==player.index)control('radioJump',{value:i});},'track-main',`播放 ${item.name}`)}${i!==player.index?round('close',async()=>{await control('remove',{value:i});if(player.fm||player.styleRadio)return;player.queue.splice(i,1);if(i<player.index)player.index--;renderAmQueue(container);},'从队列移除'):icon('music')}</div>`).join('')}</div>`;
  armCovers(container);
  const currentRow=container.querySelector('.track-row.current');
  if(currentRow)setTimeout(()=>currentRow.scrollIntoView({block:'center',behavior:'instant'}),0);
}
function syncMarqueeEl(el){
  if(!el||!el.isConnected)return;
  const track=el.querySelector('.mq-track'),copy=track?.querySelector('.mq-copy');
  el.classList.remove('is-scrolling');
  if(!track||!copy)return;
  const textWidth=copy.getBoundingClientRect().width;
  if(el.clientWidth<=0||textWidth<=el.clientWidth+1)return;
  track.style.setProperty('--mq-duration',`${Math.max(4,(textWidth+32)/24)}s`);
  el.classList.add('is-scrolling');
}
function setMarqueeText(el,text){
  if(!el)return;
  const value=text||'';
  if(el.dataset.mqText===value&&el.querySelector('.mq-track')){syncMarqueeEl(el);return;}
  el.classList.remove('is-scrolling');
  const safe=e(value);
  el.innerHTML=`<span class="mq-track"><span class="mq-copy">${safe}</span><span class="mq-copy" aria-hidden="true">${safe}</span></span>`;
  el.dataset.mqText=value;
  syncMarqueeEl(el);
}
function syncMarqueeMeta(root=document.querySelector('.now-playing')){
  if(!root)return;
  root.querySelectorAll('#np-title,#np-artist,.np-am-song,.np-am-sub,.np-land-track strong,.np-land-track small').forEach(el=>{
    const text=el.dataset.mqText??el.textContent??'';
    setMarqueeText(el,text);
  });
}
if(!window.__npMarqueeResizeWired){
  window.__npMarqueeResizeWired=true;
  const resync=()=>{if(overlayKind==='nowPlaying')syncMarqueeMeta();};
  window.addEventListener('resize',resync);
  window.addEventListener('orientationchange',()=>setTimeout(resync,180));
}
function switchAmPanel(nextPanel,force=false){
  const root=document.querySelector('.now-playing.np-apple-music');
  if(!root)return;
  if(force)amPanel=nextPanel;
  else if(nextPanel==='lyrics'){
    amPanel=amPanel==='lyrics'?'artwork':'lyrics';
  }else{
    amPanel=amPanel===nextPanel?(landscapePlayer.matches?'lyrics':'artwork'):nextPanel;
  }
  showLyric=amPanel==='lyrics';
  root.dataset.amPanel=amPanel;
  root.classList.toggle('np-am-has-panel',amPanel!=='artwork');
  const head=root.querySelector('.np-am-head');
  if(head)head.classList.toggle('is-shown',amPanel!=='artwork');
  const fullCtrls=root.querySelector('.np-am-full-controls');
  if(fullCtrls)fullCtrls.hidden=(amPanel==='comments'||amPanel==='queue');
  root.querySelectorAll('[data-am-target]').forEach(btn=>{
    const p=btn.dataset.amTarget;
    const on=p===amPanel;
    btn.classList.toggle('active',on);
    btn.setAttribute('aria-pressed',String(on));
  });
  const commentsEl=$('#np-am-comments');
  const queueEl=$('#np-am-queue');
  const artStage=$('#np-am-pager');
  if(artStage)artStage.hidden=(amPanel==='comments'||amPanel==='queue');
  if(commentsEl)commentsEl.hidden=(amPanel!=='comments');
  if(queueEl)queueEl.hidden=(amPanel!=='queue');
  const t=player.queue[player.index];
  if(t){
    const meta=amTrackMetaText(t,amPanel);
    setMarqueeText($('#np-artist'),meta);
    setMarqueeText(root.querySelector('.np-am-sub'),meta);
  }
  if(amPanel==='lyrics'){
    renderLyrics();
  }else if(amPanel==='artwork'&&t){
    const visual=$('#np-visual');
    if(visual){
      visual.className='np-cover-wrap np-am-art-wrap';
      const pg=visual.closest('.np-page');if(pg)pg.classList.remove('lyrics-mode');
      visual.innerHTML=button(cover(t.cover,`np-am-art-img`),()=>switchAmPanel('lyrics'),`np-am-art-btn ${transportPlaying()?'':'paused'}`,'显示歌词');
      armCovers(visual);
    }
  }else if(amPanel==='comments'&&t){
    loadNowComments(t,trackOriginPlatform(t),commentsEl);
  }else if(amPanel==='queue'){
    renderAmQueue(queueEl);
  }
  registerAmControlsActivity();
  syncLyricQuickTools();
  syncMotionCover();
}
function wireAppleMusicPlayer(t){
  amControlsInteractionActive=false;
  syncAmDockHeight();
  const vol=$('#np-am-vol');
  if(vol){
    vol.value=String(Math.round(amVolume*100));
    vol.parentElement.style.setProperty('--vol-progress',Math.round(amVolume*100)+'%');
    native('systemVolume').then(v=>{
      if(typeof v==='number'&&Number.isFinite(v)&&vol.isConnected){
        amVolume=Math.max(0,Math.min(1,v));
        const pct=Math.round(amVolume*100);
        vol.value=String(pct);
        vol.parentElement.style.setProperty('--vol-progress',pct+'%');
      }
    }).catch(()=>{});
    vol.addEventListener('input',()=>{
      const pct=Math.max(0,Math.min(100,Number(vol.value)||0));
      amVolume=pct/100;
      vol.parentElement.style.setProperty('--vol-progress',pct+'%');
      void native('systemVolume',{value:amVolume}).catch(()=>{});
    });
  }
  const dock=document.querySelector('.now-playing.np-apple-music .np-am-controls-dock');
  if(dock&&!dock.dataset.amTouchWired){
    dock.dataset.amTouchWired='1';
    // 在歌词点击处理前拦截原操控栏区域的轻点，保留歌词滚动手势。
    dock.closest('.np-apple-music').addEventListener('click',ev=>{
      if(!amControlsCollapsed||amPanel!=='lyrics'||!ev.detail)return;
      const bounds=dock.getBoundingClientRect();
      if(!bounds.height||ev.clientY<bounds.top)return;
      ev.stopPropagation();
      ev.preventDefault();
      if(performance.now()>=npSwipeSuppressUntil)registerAmControlsActivity();
    },true);
    const beginTouch=()=>{
      if(amControlsCollapsed)return;
      amControlsInteractionActive=true;
      registerAmControlsActivity();
    };
    const endTouch=()=>{
      if(!amControlsInteractionActive)return;
      amControlsInteractionActive=false;
      registerAmControlsActivity();
    };
    dock.addEventListener('touchstart',beginTouch,{passive:true,capture:true});
    dock.addEventListener('touchend',endTouch,{passive:true,capture:true});
    dock.addEventListener('touchcancel',endTouch,{passive:true,capture:true});
    dock.addEventListener('pointerdown',e=>{if(e.pointerType!=='touch')beginTouch();},{passive:true,capture:true});
    dock.addEventListener('pointerup',e=>{if(e.pointerType!=='touch')endTouch();},{passive:true,capture:true});
    dock.addEventListener('pointercancel',endTouch,{passive:true,capture:true});
  }
  const lyricsPage=$('#np-am-pager');
  if(lyricsPage&&!lyricsPage.dataset.amTapWired){
    lyricsPage.dataset.amTapWired='1';
    lyricsPage.addEventListener('click',ev=>{
      if(amPanel!=='lyrics'||performance.now()<npSwipeSuppressUntil)return;
      if(ev.target.closest('button,input,.lyric-line'))return;
      if(landscapePlayer.matches)registerAmControlsActivity();else toggleAmControlsFromTap();
    });
  }
  const scroller=lyricsPage?.querySelector('.np-page');
  if(scroller&&!scroller.dataset.amScrollWired){
    scroller.dataset.amScrollWired='1';
    let lastTop=scroller.scrollTop,lastHeight=scroller.clientHeight,dragging=false,inertiaUntil=0,browseTimer;
    function browsing(){
      clearTimeout(browseTimer);
      scroller.querySelector('.lyrics')?.classList.add('browsing');
      browseTimer=setTimeout(()=>scroller.querySelector('.lyrics')?.classList.remove('browsing'),3000);
    }
    const clampTop=()=>Math.max(0,Math.min(scroller.scrollTop,Math.max(0,scroller.scrollHeight-scroller.clientHeight)));
    scroller.addEventListener('touchstart',()=>{
      dragging=true;
      browsing();
      lastTop=clampTop();
      lastHeight=scroller.clientHeight;
      amScrollTracker.downwardDistance=0;
      amScrollTracker.isInterfaceVisible=!amControlsCollapsed;
    },{passive:true});
    const release=()=>{dragging=false;browsing();inertiaUntil=performance.now()+1200;};
    scroller.addEventListener('touchend',release,{passive:true});
    scroller.addEventListener('touchcancel',()=>{dragging=false;amScrollTracker.downwardDistance=0;},{passive:true});
    scroller.addEventListener('wheel',()=>{inertiaUntil=performance.now()+400;},{passive:true});
    scroller.addEventListener('scroll',()=>{
      const top=clampTop();
      if(Math.abs(scroller.clientHeight-lastHeight)>1){
        lastHeight=scroller.clientHeight;
        lastTop=top;
        return;
      }
      const delta=top-lastTop;
      lastTop=top;
      const userScrolling=dragging||performance.now()<inertiaUntil;
      if(landscapePlayer.matches||!userScrolling||!prefs.hideTransport||!amUsesLyricsInterface()){
        amScrollTracker.downwardDistance=0;
        return;
      }
      if(!dragging&&performance.now()-(window.__amProgrammaticLyricScrollAt||0)<420){
        amScrollTracker.downwardDistance=0;
        return;
      }
      if(delta<0){
        amScrollTracker.downwardDistance=0;
        if(!amScrollTracker.isInterfaceVisible){
          amScrollTracker.isInterfaceVisible=true;
          setAmControlsVisible(true);
        }
      }else if(delta>0&&amScrollTracker.isInterfaceVisible){
        amScrollTracker.downwardDistance+=delta;
        if(amScrollTracker.downwardDistance>=200){
          amScrollTracker.downwardDistance=0;
          amScrollTracker.isInterfaceVisible=false;
          setAmControlsVisible(false);
        }
      }
    },{passive:true});
  }
  if(amPanel==='comments'&&t)loadNowComments(t,trackOriginPlatform(t),$('#np-am-comments'));
  else if(amPanel==='queue')renderAmQueue();
  else if(amPanel==='lyrics')restartAmControlsIdleTimer();
  applyAmControlsCollapse();
}
function amTrackMetaText(t,panel=amPanel){
  if(panel==='lyrics')return t?.artist||'';
  return [t?.artist,t?.album?.name].filter(Boolean).join(' — ');
}
function appleMusicNowPlayingHTML(t){
  const meta=amTrackMetaText(t,amPanel);
  const on=isTrackLiked(t);
  const actionsHTML=`${round(on?'heartFill':'heart',()=>likeTrack(player.queue[player.index]),on?'取消喜欢':'喜欢歌曲',on?'accent':'').replace('<button ','<button data-np-like="1" ')}${button(icon('more'),()=>nowPlayingMenu(player.queue[player.index],player.index),'','歌曲菜单')}`;
  const fullHide=(amPanel==='comments'||amPanel==='queue')?' hidden':'';
  return `<section class="now-playing np-immersive np-apple-music${amPanel!=='artwork'?' np-am-has-panel':''}" data-am-panel="${e(amPanel)}" role="dialog" aria-modal="true" aria-label="正在播放">
    ${nowPlayingLandscape(t)}
    <div class="np-grab" id="np-grab" aria-label="下拉关闭播放页"><i></i></div>
    <div class="np-backdrop" style="background-image:url('${e(imageURL(t.cover)).split("'").join('%27')}')"></div>
    <div aria-hidden="true" class="np-flow"></div>
    <div aria-hidden="true" class="np-motion"><div class="np-motion-base"></div><video class="np-motion-video" muted playsinline loop autoplay preload="auto"></video><div class="np-motion-top-scrim"></div></div>
    <header class="np-head np-am-head${amPanel!=='artwork'?' is-shown':''}">
      ${button(cover(t.cover,'np-thumb'),()=>switchAmPanel('artwork'),'np-thumb-slot','返回封面')}
      <div class="np-head-meta"><strong id="np-title">${e(t.name)}</strong><small id="np-artist" class="np-meta-trigger" ${trackMetaTrigger()}>${e(meta)}</small></div>
      ${actionsHTML}
    </header>
    <div class="np-am-stage">
      <div class="np-pager np-am-pager" id="np-am-pager"${(amPanel==='comments'||amPanel==='queue')?' hidden':''}>
        <div class="np-page${amPanel==='lyrics'?' lyrics-mode':''}">
          <div class="${amPanel==='lyrics'?'lyrics':'np-cover-wrap np-am-art-wrap'}" id="np-visual">${amPanel==='lyrics'?'':button(cover(t.cover,'np-am-art-img'),()=>switchAmPanel('lyrics'),`np-am-art-btn ${transportPlaying()?'':'paused'}`,'显示歌词')}</div>
          <div class="np-motion-progress" id="np-motion-progress" hidden></div>
          <div class="np-am-meta-row">
            <div class="np-am-meta-copy"><strong class="np-am-song">${e(t.name)}</strong><small class="np-am-sub np-meta-trigger" ${trackMetaTrigger()}>${e(meta)}</small></div>
            <div class="np-am-meta-actions">${actionsHTML}</div>
          </div>
        </div>
      </div>
      <div class="np-am-panel-scroll" id="np-am-comments"${amPanel==='comments'?'':' hidden'}><div class="loading"><span class="spinner"></span></div></div>
      <div class="np-am-panel-scroll" id="np-am-queue"${amPanel==='queue'?'':' hidden'}></div>
    </div>
    <div class="np-am-controls-dock">
      <div class="np-am-full-controls"${fullHide}>
        <div class="np-seek np-am-seek"><div class="np-lyric-tools np-am-lyric-tools" id="np-lyric-tools" hidden></div><div class="np-seek-track"><input id="seek" type="range" min="0" max="${player.duration||t.duration||1}" value="${player.position||0}" aria-label="播放进度"></div><div class="np-time"><span id="elapsed">${time(player.position)}</span><button class="np-quality" id="np-quality" aria-label="切换音质">${qualityBadgeIcon()}<span>${e(currentQualityBadgeText())}</span></button><span id="remaining">${time(player.duration||t.duration)}</span></div></div>
        <div class="np-controls np-am-transport">${(player.fm||player.styleRadio)?button(icon(isTrackLiked(t)?'heartFill':'heart'),()=>{likeTrack(player.queue[player.index]||t);registerAmControlsActivity();},isTrackLiked(t)?'accent':'',isTrackLiked(t)?'取消收藏':'收藏').replace('<button ','<button data-np-like="1" '):button(icon('previous'),()=>{control('previous');registerAmControlsActivity();},'','上一首')}${button(icon(transportPlaying()?'pause':'play'),()=>{control('toggle');registerAmControlsActivity();},'play-main',transportPlaying()?'暂停':'播放')}${button(icon('next'),()=>{control('next');registerAmControlsActivity();},'','下一首')}</div>
        <div class="np-am-volume">${icon('speakerLow')}<div class="np-am-vol-track"><input id="np-am-vol" type="range" min="0" max="100" value="${Math.round(amVolume*100)}" aria-label="音量"></div>${icon('speakerHigh')}</div>
      </div>
      <p class="np-error" id="np-error">${e(player.error||'')}</p>
      <div class="np-am-bottom">
        ${button(icon('eq'),()=>openEQ(),'np-am-util-btn','音效')}
        <div class="np-am-panel-buttons">
          ${button(icon(playModeIcon(player.mode)),openPlayModePicker,`np-am-util-btn np-am-play-mode`,`播放方式 · ${playModeLabel(player.mode)}`)}
          ${button(icon('lyrics'),()=>switchAmPanel('comments'),`np-am-panel-btn${amPanel==='comments'?' active':''}`,'评论区').replace('<button ',`<button data-am-target="comments" aria-pressed="${amPanel==='comments'}" `)}
          ${button(icon('queue'),()=>switchAmPanel('queue'),`np-am-panel-btn${amPanel==='queue'?' active':''}`,'待播清单').replace('<button ',`<button data-am-target="queue" aria-pressed="${amPanel==='queue'}" `)}
          ${button(icon('lyric'),()=>switchAmPanel('lyrics'),`np-am-panel-btn${amPanel==='lyrics'?' active':''}`,'歌词').replace('<button ',`<button data-am-target="lyrics" aria-pressed="${amPanel==='lyrics'}" `)}
        </div>
      </div>
    </div>
  </section>`;
}
const PLAYER_BOTTOM_ACTIONS=[
  {id:'lyrics',label:'歌词显示',icon:'lyric'},
  {id:'comments',label:'查看评论',icon:'lyrics'},
  {id:'queue',label:'播放列表',icon:'queue'},
  {id:'source',label:'播放来源',icon:'music'},
  {id:'playNext',label:'下一首播放',icon:'next'},
  {id:'addToPlaylist',label:'加入歌单',icon:'plusList'},
  {id:'soundEffects',label:'音效',icon:'eq'},
  {id:'playMode',label:'播放方式',icon:'shuffle'},
  {id:'sleep',label:'定时睡眠',icon:'clock'},
  {id:'download',label:'下载',icon:'download'}
];
const PLAYER_BOTTOM_DEFAULT=['lyrics','comments','queue'];
const PLAYER_BOTTOM_MIN=2,PLAYER_BOTTOM_MAX=5;
function normalizePlayerBottomActions(value){
  const valid=new Set(PLAYER_BOTTOM_ACTIONS.map(a=>a.id));
  if(!Array.isArray(value)||!value.length)return PLAYER_BOTTOM_DEFAULT.slice();
  const out=[];
  for(const id of value){
    if(valid.has(id)&&!out.includes(id))out.push(id);
    if(out.length===PLAYER_BOTTOM_MAX)break;
  }
  for(const id of PLAYER_BOTTOM_DEFAULT){
    if(out.length>=PLAYER_BOTTOM_MIN)break;
    if(!out.includes(id))out.push(id);
  }
  return out;
}
function playerBottomActions(){
  const raw=Array.isArray(prefs.playerBottomActions)?prefs.playerBottomActions:null;
  const list=normalizePlayerBottomActions(raw);
  if(!raw||raw.length!==list.length||raw.some((id,i)=>id!==list[i])){
    prefs.playerBottomActions=list;
    write('preferences',prefs);
  }
  return list;
}
function savePlayerBottomActions(next){
  prefs.playerBottomActions=normalizePlayerBottomActions(next);
  write('preferences',prefs);
  refreshPlayerBottomActionsSettings();
}
function movePlayerBottomAction(id,delta){
  const list=playerBottomActions().slice(),i=list.indexOf(id),j=i+delta;
  if(i<0||j<0||j>=list.length)return;
  [list[i],list[j]]=[list[j],list[i]];
  savePlayerBottomActions(list);
}
function addPlayerBottomAction(id){
  const list=playerBottomActions();
  if(list.includes(id)||list.length>=PLAYER_BOTTOM_MAX)return;
  savePlayerBottomActions([...list,id]);
}
function removePlayerBottomAction(id){
  const list=playerBottomActions();
  if(list.length<=PLAYER_BOTTOM_MIN)return;
  savePlayerBottomActions(list.filter(x=>x!==id));
}
function playerBottomActionsSettingsHTML(){
  const actions=playerBottomActions();
  const selected=actions.map(id=>PLAYER_BOTTOM_ACTIONS.find(a=>a.id===id)).filter(Boolean);
  const available=PLAYER_BOTTOM_ACTIONS.filter(a=>!actions.includes(a.id));
  const canAdd=actions.length<PLAYER_BOTTOM_MAX,canRemove=actions.length>PLAYER_BOTTOM_MIN;
  const liquid=prefs.playerBottomLiquidButtons!==false;
  return `<div class="group bottom-actions-group"><label class="list-row"><span class="list-label"><strong>液态按钮</strong><small class="setting-subtitle setting-subtitle-wrap">关闭后回到之前的扁平化背景</small></span><input class="toggle" type="checkbox" aria-label="液态按钮" ${liquid?'checked':''} ${bindChange(ev=>{prefs.playerBottomLiquidButtons=ev.target.checked;savePrefs();})}></label></div>
    <p class="group-note is-inside bottom-actions-intro">选择 2–5 个按钮显示在播放页底部，排列顺序就是底部从左到右的顺序。</p>
    <div class="group-label">已显示 <span class="bottom-actions-count">${actions.length} / ${PLAYER_BOTTOM_MAX}</span></div>
    <div class="group bottom-actions-group">${selected.map((a,i)=>`<div class="list-row bottom-action-row" data-action-id="${a.id}">${icon(a.icon)}<span class="bottom-action-label">${e(a.label)}</span><span class="bottom-action-controls"><button type="button" class="bottom-action-btn" ${bind(()=>movePlayerBottomAction(a.id,-1))} aria-label="上移 ${e(a.label)}"${i===0?' disabled':''}>${icon('up')}</button><button type="button" class="bottom-action-btn" ${bind(()=>movePlayerBottomAction(a.id,1))} aria-label="下移 ${e(a.label)}"${i===actions.length-1?' disabled':''}>${icon('down')}</button><button type="button" class="bottom-action-btn danger" ${bind(()=>removePlayerBottomAction(a.id))} aria-label="移除 ${e(a.label)}"${canRemove?'':' disabled'}>${icon('close')}</button></span></div>`).join('')}</div>
    <p class="group-note is-inside bottom-actions-footnote">最少保留 2 个，最多显示 5 个。</p>
    <div class="group-label">可添加 <span class="bottom-actions-count">${available.length} 个</span></div>
    <div class="group bottom-actions-group">${available.length?available.map(a=>`<div class="list-row bottom-action-row" data-action-id="${a.id}">${icon(a.icon)}<span class="bottom-action-label">${e(a.label)}</span><span class="bottom-action-controls"><button type="button" class="bottom-action-btn" ${bind(()=>addPlayerBottomAction(a.id))} aria-label="添加 ${e(a.label)}"${canAdd?'':' disabled'}>${icon('plus')}</button></span></div>`).join(''):'<div class="list-row static-row"><span>所有功能都已显示在底部</span></div>'}</div>`;
}
function closeBottomActionsSettings(){
  const returningToNowPlaying=overlayHistory.length>0&&overlayHistory[overlayHistory.length-1]?.kind==='nowPlaying';
  if(returningToNowPlaying){
    overlayHistory.pop();
    closeOverlay(true);
    openNowPlaying(showLyric);
    return;
  }
  closeOverlay();
}
function openPlayerBottomActionsSettings(){
  showOverlay('bottomActions',playerBottomActionsSettingsHTML(),{title:'底部常用功能',onDone:closeBottomActionsSettings});
}
function refreshPlayerBottomActionsSettings(){
  if(overlayKind==='bottomActions')showOverlay('bottomActions',playerBottomActionsSettingsHTML(),{title:'底部常用功能',replace:true,onDone:closeBottomActionsSettings});
}
function playerBottomBar(t,land=false){
  const apple=land&&prefs.appleMusicPlayer;
  const actions=apple?['soundEffects','playMode','comments','queue']:playerBottomActions().filter(id=>!land||id!=='lyrics');
  const liquid=prefs.playerBottomLiquidButtons!==false;
  const btnClass=liquid?'glass ':'';
  const track=()=>land?player.queue[player.index]:t||player.queue[player.index]||{};
  const items=actions.map(id=>{
    const meta=PLAYER_BOTTOM_ACTIONS.find(a=>a.id===id);
    if(!meta)return '';
    if(id==='lyrics')return `<button type="button" class="${btnClass}np-lyrics-toggle" data-bottom-action="lyrics" ${bind(toggleLyrics)} aria-label="歌词" aria-pressed="${showLyric}">${icon(showLyric?'lyricFill':'lyric')}</button>`;
    let fn,glyph=meta.icon;
    if(apple&&(id==='comments'||id==='queue'))fn=()=>switchAmPanel(id);
    else if(id==='comments')fn=land?toggleLandscapeComments:()=>openComments(track());
    else if(id==='queue')fn=openQueue;
    else if(id==='source')fn=openPlaybackSourcePicker;
    else if(id==='playNext')fn=()=>playNextTrack(track());
    else if(id==='addToPlaylist')fn=()=>addToPlaylist(track());
    else if(id==='soundEffects')fn=openEQ;
    else if(id==='playMode'){fn=openPlayModePicker;glyph=playModeIcon(player.mode);}
    else if(id==='sleep')fn=openSleep;
    else if(id==='download')fn=()=>downloadTrack(track());
    else return '';
    if(land){
      const panel=apple&&(id==='comments'||id==='queue');
      const attrs=panel?' data-am-target="'+id+'" aria-pressed="'+(amPanel===id)+'"':id==='comments'?' aria-pressed="false"':'';
      return button(icon(glyph),fn,'np-land-action',meta.label).replace('<button ','<button data-transport="'+id+'"'+attrs+' ');
    }
    return button(icon(glyph),fn,`${btnClass}np-bottom-action`,meta.label).replace('<button ','<button data-bottom-action="'+id+'" ');
  }).join('');
  if(land)return '<div class="np-land-tools glass">'+items+'</div>';
  return `<div class="np-bottom np-bottom-custom${liquid?'':' np-bottom-flat'}" data-bottom-count="${actions.length}" data-bottom-actions="${actions.join(' ')}">${items}</div>`;
}
function nowPlayingHTML(t){if(prefs.appleMusicPlayer)return appleMusicNowPlayingHTML(t);const meta=[t.artist,t.album?.name].filter(Boolean).join(' — ');return `<section class="now-playing np-immersive${showLyric?' np-lyrics-open':''}" role="dialog" aria-modal="true" aria-label="正在播放">${nowPlayingLandscape(t)}<div class="np-grab" id="np-grab" aria-label="下拉关闭播放页"><i></i></div><div class="np-backdrop" style="background-image:url('${e(imageURL(t.cover)).split("'").join('%27')}')"></div><div aria-hidden="true" class="np-flow"></div><div aria-hidden="true" class="np-motion"><div class="np-motion-base"></div><video class="np-motion-video" muted playsinline loop autoplay preload="auto"></video><div class="np-motion-top-scrim"></div></div><header class="np-head${showLyric?'':' no-thumb'}"><span class="np-thumb-slot">${cover(t.cover,'np-thumb')}</span><div class="np-head-meta"><strong id="np-title">${e(t.name)}</strong><small id="np-artist" class="np-meta-trigger" ${trackMetaTrigger()}>${e(meta)}</small></div>${round(isTrackLiked(t)?'heartFill':'heart',()=>likeTrack(player.queue[player.index]),isTrackLiked(t)?'取消喜欢':'喜欢歌曲',isTrackLiked(t)?'accent':'').replace('<button ','<button data-np-like="1" ')}${button(icon('more'),()=>nowPlayingMenu(player.queue[player.index],player.index),'','歌曲菜单')}</header><div class="np-pager" id="np-pager"><div class="np-page"><div class="np-cover-wrap" id="np-visual">${button(cover(t.cover,`np-cover ${transportPlaying()?'':'paused'}`),()=>{const cur=player.queue[player.index]||t;if(prefs.artworkLink&&(cur.album?.mid||cur.album?.id)){openAlbumForTrack(cur);}else toggleLyrics();},'','打开专辑')}</div><div class="np-motion-progress" id="np-motion-progress" hidden></div><div class="np-strip" id="np-strip" role="button" aria-label="查看歌词" ${bind(()=>{if(!showLyric)toggleLyrics();})}></div><div class="np-lyric-tools" id="np-lyric-tools" hidden></div></div><div class="np-page np-comments" id="np-comments"><div class="loading"><span class="spinner"></span></div></div></div><div class="np-dots" id="np-dots"><i class="on"></i><i></i></div><div class="np-controls-dock"><div class="np-seek"><div class="np-seek-track"><input id="seek" type="range" min="0" max="${player.duration||t.duration||1}" value="${player.position||0}" aria-label="播放进度"></div><div class="np-time"><span id="elapsed">${time(player.position)}</span><button class="np-quality" id="np-quality" aria-label="切换音质">${qualityBadgeIcon()}<span>${e(currentQualityBadgeText())}</span></button><span id="remaining">${time(player.duration||t.duration)}</span></div></div><div class="np-controls">${(player.fm||player.styleRadio)?button(icon(isTrackLiked(t)?'heartFill':'heart'),()=>likeTrack(player.queue[player.index]||t),isTrackLiked(t)?'accent':'',isTrackLiked(t)?'取消收藏':'收藏').replace('<button ','<button data-np-like="1" '):button(icon('previous'),()=>control('previous'),'','上一首')}${button(icon(transportPlaying()?'pause':'play'),()=>control('toggle'),'play-main','播放或暂停')}${button(icon('next'),()=>control('next'),'','下一首')}</div><p class="np-error" id="np-error">${e(player.error||'')}</p>${playerBottomBar(t)}</div></section>`;}
let nowCommentsTimer=0;
function animateNowPlayingMeta(root){
  if(!root||typeof root.animate!=='function')return;
  for(const sel of ['.np-head-meta','.np-land-track']){
    const node=root.querySelector(sel);if(!node)continue;
    node.animate([{opacity:.42,transform:'translateY(5px)'},{opacity:1,transform:'translateY(0)'}],{duration:340,easing:'cubic-bezier(.22,1,.36,1)'});
  }
}
// 保持 4.1 基线：只更新曲目信息与封面，不做额外放大、虚焦或过渡叠层。
function syncNowPlayingTrack(t,wasRadioLeft){return replacePlayingTrack(t,wasRadioLeft);}
function replacePlayingTrack(t,wasRadioLeft){
  const root=document.querySelector('.now-playing');
  if(!root||wasRadioLeft!==!!(player.fm||player.styleRadio)){
    $('#overlay').innerHTML=nowPlayingHTML(t);
    const npNow=document.querySelector('.now-playing');if(npNow)npNow.style.animation='none';
    setupSeek();setupPager();setupCommentsSwipe();setupDismissDrag();wireNowPlaying();
    clearTimeout(nowCommentsTimer);
    if(root?.classList.contains('np-apple-music')||prefs.appleMusicPlayer){
      wireAppleMusicPlayer(t);
    }else{
      nowCommentsTimer=setTimeout(()=>{if(overlayKind==='nowPlaying'&&player.queue[player.index]?.id===t.id)loadNowComments(t);},180);
    }
    if(showLyric)renderLyrics();
    return;
  }
  updateLandscapeTrack(root,t);
  if(root.classList.contains('np-apple-music')){
    const bd=root.querySelector('.np-backdrop');
    if(bd)bd.style.backgroundImage=`url('${e(imageURL(t.cover)).split("'").join('%27')}')`;
    const thumbSlot=root.querySelector('.np-thumb-slot');
    if(thumbSlot){thumbSlot.innerHTML=cover(t.cover,'np-thumb');armCovers(thumbSlot);}
    const meta=amTrackMetaText(t,amPanel);
    setMarqueeText($('#np-title'),t.name||'');
    setMarqueeText($('#np-artist'),meta);
    setMarqueeText(root.querySelector('.np-am-song'),t.name||'');
    setMarqueeText(root.querySelector('.np-am-sub'),meta);
    const on=isTrackLiked(t);
    root.querySelectorAll('[data-np-like]').forEach(likeBtn=>{
      likeBtn.innerHTML=icon(on?'heartFill':'heart');
      likeBtn.setAttribute('aria-label',on?'取消喜欢':'喜欢歌曲');
      likeBtn.classList.toggle('accent',on);
    });
    if(amPanel==='artwork'){
      const visual=$('#np-visual');
      if(visual){
        visual.innerHTML=button(cover(t.cover,'np-am-art-img'),()=>switchAmPanel('lyrics'),`np-am-art-btn ${transportPlaying()?'':'paused'}`,'显示歌词');
        armCovers(visual);
      }
    }else if(amPanel==='lyrics'){activeLine=-1;renderLyrics();}
    else if(amPanel==='comments'){loadNowComments(t,trackOriginPlatform(t),$('#np-am-comments'));}
    else if(amPanel==='queue'){renderAmQueue();}
    refreshLandscapePalette();syncMotionCover();
    return;
  }
  const bd=root.querySelector('.np-backdrop');
  if(bd)bd.style.backgroundImage=`url('${e(imageURL(t.cover)).split("'").join('%27')}')`;
  const thumbSlot=root.querySelector('.np-thumb-slot');
  if(thumbSlot){thumbSlot.innerHTML=cover(t.cover,'np-thumb');armCovers(thumbSlot);}
  const meta=[t.artist,t.album?.name].filter(Boolean).join(' — ');
  setMarqueeText($('#np-title'),t.name||'');
  setMarqueeText($('#np-artist'),meta);
  const on=isTrackLiked(t);
  const likeBtn=root.querySelector('[data-np-like]');
  if(likeBtn){
    likeBtn.innerHTML=icon(on?'heartFill':'heart');
    likeBtn.setAttribute('aria-label',on?'取消喜欢':'喜欢歌曲');
    likeBtn.classList.toggle('accent',on);
  }
  if(!showLyric){
    const visual=$('#np-visual');
    if(visual){
      visual.innerHTML=button(cover(t.cover,`np-cover ${transportPlaying()?'':'paused'}`),()=>{const cur=player.queue[player.index]||t;if(prefs.artworkLink&&(cur.album?.mid||cur.album?.id)){openAlbumForTrack(cur);}else toggleLyrics();},'','打开专辑');
      armCovers(visual);
    }
  }else{
    activeLine=-1;
    renderLyrics();
  }
  const comments=$('#np-comments');
  if(comments)comments.innerHTML='<div class="loading"><span class="spinner"></span></div>';
  clearTimeout(nowCommentsTimer);
  nowCommentsTimer=setTimeout(()=>{if(overlayKind==='nowPlaying'&&player.queue[player.index]?.id===t.id)loadNowComments(t);},180);
  refreshLandscapePalette();
  syncMotionCover();
}
const CHORUS_RING_PATH='M3.515 3.515 A12 12 0 0 1 12 0 H288 A12 12 0 0 1 300 12 V288 A12 12 0 0 1 288 300 H12 A12 12 0 0 1 0 288 V12 A12 12 0 0 1 3.515 3.515';
const chorusCache=new Map();
let chorusTrackKey='',chorusSegments=[],chorusLoadTicket=0;
let chorusLyrics=null,lyricChorusKey='',lyricChorus=[];
function chorusMode(){
  const v=prefs.chorusPositioning;
  return (v==='off'||v==='marker'||v==='region')?v:'marker';
}
function triggerChorusHaptic(){
  if(prefs.touchFeedback)void native('touchFeedback').catch(()=>{});
}
function parseChorusResponse(res){
  const list=Array.isArray(res?.chorus)?res.chorus:(Array.isArray(res?.data)?res.data:[]);
  const seen=new Set(),out=[];
  for(const item of list){
    const startTime=Number(item?.startTime),endTime=Number(item?.endTime);
    if(!Number.isFinite(startTime)||!Number.isFinite(endTime)||startTime<0||endTime<=startTime)continue;
    const k=Math.round(startTime);
    if(seen.has(k))continue;
    seen.add(k);
    out.push({startTime,endTime});
  }
  return out.sort((a,b)=>a.startTime-b.startTime);
}
async function fetchNeteaseChorusById(id){
  const nid=Number(id);
  if(!Number.isFinite(nid)||nid<=0)return [];
  try{
    const res=await api('/song/chorus',{ids:`[${Math.trunc(nid)}]`});
    return parseChorusResponse(res);
  }catch{return [];}
}
function rankNeteaseChorusCandidates(source,hits){
  const title=aggNormKey(source?.name);
  if(!title)return [];
  const artists=aggRawArtists(source);
  const srcEd=/live|现场|伴奏|纯音乐|remix|dj|翻唱|cover/i.exec(String(source?.name||''))?.[0]?.toLowerCase()||'';
  const srcDur=aggTrackDurationMs(source);
  const scored=[];
  for(const item of hits||[]){
    const nid=Number(item?.id);
    if(!Number.isFinite(nid)||nid<=0)continue;
    if(aggNormKey(item?.name)!==title)continue;
    const names=aggRawArtists(item);
    const shared=artists.some(a=>names.includes(a));
    if(!shared)continue;
    const dur=aggTrackDurationMs(item);
    const delta=srcDur>0&&dur>0?Math.abs(srcDur-dur):0;
    if(delta>3500)continue;
    const itemEd=/live|现场|伴奏|纯音乐|remix|dj|翻唱|cover/i.exec(String(item?.name||''))?.[0]?.toLowerCase()||'';
    if(srcEd!==itemEd)continue;
    const score=srcDur&&dur?1:0;
    scored.push({id:nid,score,delta});
  }
  scored.sort((a,b)=>b.score!==a.score?b.score-a.score:a.delta-b.delta);
  return scored.map(x=>x.id);
}
async function matchNeteaseChorusForTrack(t){
  const primaryArtist=aggRawArtists(t)[0]||String(t?.artist||'').split(/[、/,，;；&]+/)[0]?.trim()||'';
  const rawQuery=[t?.name||'',primaryArtist].filter(Boolean).join(' ').trim();
  if(!rawQuery)return [];
  const strippedName=String(t?.name||'').replace(/[（(\[【][^）)\]】]*[）)\]】]/g,' ').trim();
  const altQuery=[strippedName,primaryArtist].filter(Boolean).join(' ').trim();
  const queries=altQuery&&altQuery!==rawQuery?[rawQuery,altQuery]:[rawQuery];
  const seen=new Set(),candidates=[];
  for(const q of queries){
    try{
      const res=await api('/cloudsearch/pc',{s:q,type:1,limit:12,offset:0,total:true});
      const songs=res?.result?.songs||[];
      for(const s of songs){
        const sid=Number(s?.id);
        if(Number.isFinite(sid)&&sid>0&&!seen.has(sid)){seen.add(sid);candidates.push(s);}
      }
      if(rankNeteaseChorusCandidates(t,candidates).length)break;
    }catch{}
  }
  const ranked=rankNeteaseChorusCandidates(t,candidates);
  for(const nid of ranked.slice(0,2)){
    const segs=await fetchNeteaseChorusById(nid);
    if(segs.length)return segs;
  }
  return [];
}
function chorusCacheKeyFor(t){
  if(!t)return '';
  const platform=typeof trackOriginPlatform==='function'?trackOriginPlatform(t):(t.platform||'netease');
  return `${platform}:${t.id}:${t.cloud?1:0}:${t.kugouHash||t.mid||t.qishuiTrackId||t.musicId||""}:${aggTrackDurationMs(t)}`;
}
async function loadChorus(t){
  if(!t){chorusTrackKey='';chorusSegments=[];renderSeekChorus();return;}
  const key=chorusCacheKeyFor(t);
  if(key===chorusTrackKey&&chorusCache.has(key)){
    chorusSegments=chorusCache.get(key)||[];
    renderSeekChorus();
    return;
  }
  chorusTrackKey=key;
  if(chorusCache.has(key)){
    chorusSegments=chorusCache.get(key)||[];
    renderSeekChorus();
    return;
  }
  chorusSegments=[];
  renderSeekChorus();
  const ticket=++chorusLoadTicket;
  const platform=typeof trackOriginPlatform==='function'?trackOriginPlatform(t):(t.platform||'netease');
  const nid=Number(t.id);
  const direct=platform==='netease'&&!t.cloud&&Number.isFinite(nid)&&nid>0;
  const current=()=>ticket===chorusLoadTicket&&chorusTrackKey===key;
  let segs=direct?await fetchNeteaseChorusById(nid):[];
  if(!segs.length&&current())segs=await fetchKugouChorus(t,native);
  if(!segs.length&&!direct&&current())segs=await matchNeteaseChorusForTrack(t);
  if(!segs.length||!current())return;
  if(chorusCache.size>=500){
    const firstKey=chorusCache.keys().next().value;
    if(firstKey!==undefined)chorusCache.delete(firstKey);
  }
  chorusCache.set(key,segs);
  if(ticket!==chorusLoadTicket||chorusTrackKey!==key)return;
  chorusSegments=segs;
  renderSeekChorus();
}
function normalizedChorusEntries(totalMs){
  const mode=chorusMode();
  const segments=chorusSegments.length?chorusSegments:
    chorusLyrics===lyrics&&lyricChorusKey===chorusTrackKey?lyricChorus:[];
  if(mode==='off'||!(totalMs>0)||!segments.length)return [];
  const out=[];
  for(let i=0;i<segments.length;i++){
    const seg=segments[i];
    const start=Math.max(0,Math.min(1,seg.startTime/totalMs));
    const end=Math.max(0,Math.min(1,seg.endTime/totalMs));
    if(end>start)out.push({index:i,startMs:seg.startTime,start,end});
  }
  return out;
}
function snapChorusFraction(rawFraction,totalMs,threshold){
  const clamped=Math.max(0,Math.min(1,rawFraction));
  const entries=normalizedChorusEntries(totalMs);
  if(!entries.length)return {fraction:clamped,ms:clamped*totalMs,index:-1};
  let best=null;
  for(const entry of entries){
    const dist=Math.abs(clamped-entry.start);
    if(dist<=threshold&&(!best||dist<best.dist))best={entry,dist};
  }
  if(best)return {fraction:best.entry.start,ms:best.entry.startMs,index:best.entry.index};
  return {fraction:clamped,ms:clamped*totalMs,index:-1};
}
function renderSeekChorus(){
  const seek=$('#seek');
  const totalMs=Math.max(0,Number(seek?.max)||Number(player.duration)||Number(player.queue[player.index]?.duration)||0);
  const mode=chorusMode();
  const entries=normalizedChorusEntries(totalMs);
  if(seek&&seek.parentElement){
    let layer=seek.parentElement.querySelector('.np-seek-chorus');
    if(!layer){
      layer=document.createElement('div');
      layer.className='np-seek-chorus';
      layer.setAttribute('aria-hidden','true');
      seek.parentElement.insertBefore(layer,seek);
    }
    if(!entries.length){
      layer.innerHTML='';
    }else{
      let html='';
      if(mode==='region'){
        for(const en of entries){
          html+=`<span class="np-seek-chorus-range" style="left:${(en.start*100).toFixed(3)}%;width:${((en.end-en.start)*100).toFixed(3)}%"></span>`;
        }
      }
      for(const en of entries){
        html+=`<span class="np-seek-chorus-dot${mode==='region'?' is-region':''}" data-chorus-idx="${en.index}" style="left:${(en.start*100).toFixed(3)}%"></span>`;
      }
      layer.innerHTML=html;
    }
  }
  const ring=$('.np-land-ring');
  if(ring){
    const rangesGroup=ring.querySelector('.chorus-ranges');
    const dotsGroup=ring.querySelector('.chorus-dots');
    if(rangesGroup){
      rangesGroup.innerHTML=(mode==='region'&&entries.length)
        ?entries.map(en=>`<path d="${CHORUS_RING_PATH}" class="chorus-range" pathLength="1" style="stroke-dasharray:${(en.end-en.start).toFixed(5)} 1;stroke-dashoffset:${(-en.start).toFixed(5)}"/>`).join('')
        :'';
    }
    if(dotsGroup){
      dotsGroup.innerHTML=entries.length
        ?entries.map(en=>`<path d="${CHORUS_RING_PATH}" class="chorus-dot${mode==='region'?' is-region':''}" data-chorus-idx="${en.index}" pathLength="1" style="stroke-dasharray:0.001 0.999;stroke-dashoffset:${(-en.start).toFixed(5)}"/>`).join('')
        :'';
    }
  }
}
function setupSeek(){
  wireCoverSeek();
  const seek=$('#seek');
  if(!seek)return;
  updateSeekFill(seek);
  renderSeekChorus();
  let snappedIdx=-1,downX=0,downY=0,isDraggingGesture=false;
  function setTrackSnap(idx){
    if(idx===snappedIdx)return;
    if(idx>=0)triggerChorusHaptic();
    snappedIdx=idx;
    seek.parentElement?.querySelectorAll('.np-seek-chorus-dot').forEach(node=>{
      node.classList.toggle('snapped',Number(node.dataset.chorusIdx)===idx);
    });
  }
  function applySnapToSeek(){
    const total=Math.max(1,Number(seek.max));
    const width=Math.max(1,seek.parentElement?.getBoundingClientRect().width||300);
    const threshold=Math.max(12/width,0.025);
    const rawFrac=Number(seek.value)/total;
    const res=snapChorusFraction(rawFrac,total,threshold);
    if(res.index>=0)seek.value=String(Math.round(res.ms));
    return res;
  }
  seek.addEventListener('pointerdown',ev=>{
    downX=ev.clientX;downY=ev.clientY;isDraggingGesture=false;
  });
  seek.addEventListener('pointermove',ev=>{
    if(!isDraggingGesture&&Math.hypot(ev.clientX-downX,ev.clientY-downY)>6){
      isDraggingGesture=true;
      setTrackSnap(-1);
    }
  });
  seek.addEventListener('input',()=>{
    seek.dataset.dragging='true';
    if(!seek.dataset.chorusRingSnap){
      if(isDraggingGesture){
        setTrackSnap(-1);
      }else{
        const res=applySnapToSeek();
        setTrackSnap(res.index);
      }
    }
    updateSeekFill(seek);
    $('#elapsed').textContent=time(seek.value);
  });
  seek.addEventListener('change',()=>{
    if(!seek.dataset.chorusRingSnap&&!isDraggingGesture){
      const res=applySnapToSeek();
      if(res.index>=0)triggerChorusHaptic();
    }
    isDraggingGesture=false;
    setTrackSnap(-1);
    control('seek',{value:Number(seek.value)});
    seek.dataset.dragging='false';
  });
}
function playModeLabel(mode){return {shuffle:'随机播放',list:'列表循环',single:'单曲循环'}[mode]||'列表循环';}
function playModeIcon(mode){return {shuffle:'shuffle',single:'repeatOne'}[mode]||'repeat';}
function openPlayModePicker(){
  menu('播放模式',[
    ['随机播放',player.mode==='shuffle'?'tick':'shuffle',()=>setMode('shuffle')],
    ['列表循环',player.mode==='list'?'tick':'repeat',()=>setMode('list')],
    ['单曲循环',player.mode==='single'?'tick':'repeatOne',()=>setMode('single')],
    ['单曲循环次数'+(player.repeatPassesLeft>0?' · 剩余 '+player.repeatPassesLeft+' 遍':''),'repeatOne',openRepeatCount]
  ]);
}
function openRepeatCount(){
  const track=player.queue[player.index],deck=player.deck;
  if(player.fm||player.styleRadio||!track){toast('请先播放普通队列中的歌曲');return;}
  openPopover('单曲循环次数',`<form id="repeat-count-form" style="padding:8px 16px 16px">
    <input type="number" inputmode="numeric" aria-label="单曲循环次数" placeholder="输入正整数" min="1" max="2147483647" step="1" required value="${player.repeatPassesLeft||''}" style="width:100%;padding:10px;border-radius:10px">
    <p class="group-note">包含当前这一遍，播完后恢复列表循环。选择「单曲循环」可无限循环。</p>
    <button class="primary" type="submit">确定</button></form>`);
  const form=$('#repeat-count-form'),input=form.querySelector('input');
  form.onsubmit=event=>{
    event.preventDefault();
    const count=Number(input.value);
    if(!Number.isInteger(count)||count<1||count>2147483647)return;
    closePopover();
    if(player.fm||player.styleRadio||deck!==player.deck||track.id!==player.queue[player.index]?.id){toast('歌曲已切换，请重新设置');return;}
    if(player.repeatPassesLeft==null){toast('设置循环次数需要更新安卓安装包');return;}
    setMode('single',count);
  };
  input.focus();
}
function setMode(mode,passes=0){
  player.mode=mode;
  if(player.repeatPassesLeft!=null)player.repeatPassesLeft=passes;
  syncCollectionShuffle();
  control('mode',{mode,value:passes});
  toast(passes?'当前歌曲共播放 '+passes+' 遍':playModeLabel(mode));
  refreshModeButtons(mode);
}
function refreshModeButtons(mode){
  // 队列面板顶部的模式按钮就地改字，不整块重开面板（重开会再放入场动画，看起来像闪一下）。
  const chip=document.querySelector('#np-float .queue-panel .mode-chip');
  const inlineChip=document.querySelector('.np-am-queue-head .mode-chip');
  if(inlineChip)inlineChip.innerHTML=icon(playModeIcon(mode))+playModeLabel(mode);
  if(chip)chip.innerHTML=icon(playModeIcon(mode))+playModeLabel(mode);
  document.querySelectorAll('.np-am-play-mode,.np-land-tools [data-transport="playMode"]').forEach(btn=>{btn.innerHTML=icon(playModeIcon(mode));btn.setAttribute('aria-label','播放方式 · '+playModeLabel(mode));});}
function cycleMode(){const modes=['list','shuffle','single'];setMode(modes[(modes.indexOf(player.mode)+1)%3]);}
let manualYueLines=null;
async function supplementReadings(target,plan){
  const result=await fillReadings(target,romaji,plan);
  if(lyrics!==target)return;
  romaji=result;
  fmLyricKey='';
  if(overlayKind==='nowPlaying'){
    if(prefs.annotation==='romaji'&&$('#np-visual.lyrics'))refreshLyricExtras();
    else syncLyricQuickTools();
  }else if(route.kind==='fm')updateFmPlaybackLyrics();
}
// Keep QQ text and line starts. A timing donor must match the recording and each line.
async function wordTimingForQQ(t){
  const title=String(t?.name||'').trim().replace(/\.(mp3|flac|m4a|wav|aac|ogg|ape|wma)$/i,'');
  const artist=t&&trackArtistLabel(t);
  if(!title||!artist)return '';
  const duration=aggTrackDurationMs(t);
  const hits=await searchSongsForPlatform(title+' '+artist,'netease',8);
  const delta=s=>duration>5000&&aggTrackDurationMs(s)>5000?Math.abs(duration-aggTrackDurationMs(s)):0;
  const hit=hits.filter(s=>s.id&&aggRawArtists(s).length&&aggSameSong({name:title,artist},s)&&delta(s)<=3000).sort((a,b)=>delta(a)-delta(b))[0];
  if(!hit)return '';
  const result=await api('/song/lyric/v1',{id:hit.id,cp:false,lv:0,yv:0});
  return result?.yrc?.lyric||'';
}
function alignQQLines(lines,timing){
  const significant=c=>/[\p{L}\p{N}]/u.test(c);
  const key=text=>[...text].filter(significant).join('').toLowerCase();
  const candidates=parseVerbatim(timing).map(l=>({...l,key:key(l.text)}));
  for(const [i,line] of lines.entries()){
    line.qqLine=true;
    const chars=[...line.text],indices=chars.map((c,j)=>significant(c)?j:-1).filter(j=>j>=0);
    if(indices.length<2)continue;
    const textKey=key(line.text),distance=l=>Math.abs(l.at-line.at);
    const match=candidates.filter(l=>distance(l)<=1250&&l.key===textKey).sort((a,b)=>distance(a)-distance(b))[0];
    const source=match?.words.filter(w=>[...w.text].some(significant));
    if(!source||source.length<2)continue;
    let cursor=0;
    const next=lines[i+1]?.at??Infinity,words=[];
    for(const w of source){
      const left=cursor?indices[cursor]:0;
      cursor+=[...w.text].filter(significant).length;
      const at=line.at+w.at-source[0].at;
      if(cursor>indices.length||w.duration<=0||at>=next||at<(words[words.length-1]?.at??line.at))break;
      words.push({at,duration:Math.min(w.duration,next-at),text:chars.slice(left,indices[cursor]??chars.length).join('')});
    }
    if(cursor===indices.length&&words.length===source.length)line.words=words;
  }
  return lines;
}
function applyLyricPayload(r,meta){
  if(!r)return;
  const verbatim=parseVerbatim(r.yrc?.lyric);
  lyrics=prefs.karaoke&&verbatim.length?verbatim:parseLyrics(r.lrc?.lyric);
  if(r.matchedSource==='qq'&&!verbatim.length)alignQQLines(lyrics,r.qqWordTiming);
  lyricRowsKey='';
  const strip=$('#np-strip');if(strip)delete strip.dataset.stripKey;
  translations=parseLyrics(r.ytlrc?.lyric||r.tlyric?.lyric);
  queueMicrotask(syncCarLyrics);
  chorusLyrics=lyrics;
  lyricChorusKey=chorusCacheKeyFor(meta);
  lyricChorus=globalThis.estimateLyricChorus(lyrics.map(l=>l.text),lyrics.map(l=>l.at),aggTrackDurationMs(meta));
  if(lyricChorusKey===chorusTrackKey)renderSeekChorus();
  romaji=suppliedReadings(lyrics,r);
  const hint=[meta?.name,meta?.album?.name,r.lrc?.lyric].join(' ');
  const plan=globalThis.lyricReadingPlan(lyrics.map(l=>l.text),hint,false);
  manualYueLines=!romaji.some(Boolean)&&plan.includes('han')&&plan.every(k=>!k||k==='han')?lyrics:null;
  if(plan.some((kind,i)=>kind&&kind!=='han'&&!romaji[i]))supplementReadings(lyrics,plan);
  if(prefs.lyricsSimplified!==false&&lyrics.length){
    const targetLyricID=lyricID;
    const batch=lyrics.map(l=>l.text||'').concat(translations.map(t=>t.text||''));
    native('toSimplified',{lines:batch}).then(res=>{
      if(lyricID!==targetLyricID||!Array.isArray(res?.lines))return;
      let changed=false;
      for(let i=0;i<lyrics.length;i++){
        const next=res.lines[i];
        if(typeof next==='string'&&next&&next!==lyrics[i].text){
          lyrics[i].text=next;
          if(Array.isArray(lyrics[i].words)){
            // 按字符位同步逐字文本长度，保持逐字擦亮不断裂
            const chars=[...next];let cursor=0;
            lyrics[i].words=lyrics[i].words.map(w=>{
              const len=[...(w.text||'')].length;
              const slice=chars.slice(cursor,cursor+len).join('');
              cursor+=len;
              return slice?{...w,text:slice}:w;
            });
          }
          changed=true;
        }
      }
      for(let j=0;j<translations.length;j++){
        const next=res.lines[lyrics.length+j];
        if(typeof next==='string'&&next&&next!==translations[j].text){
          translations[j].text=next;changed=true;
        }
      }
      if(changed){
        if(overlayKind==='nowPlaying'&&showLyric)renderLyrics();
        updateLyricBar();
        syncCarLyrics();
      }
    }).catch(()=>{});
  }
}
let lyricLoadRequest=0;
async function loadLyrics(id,forceReload=false){
  const lyricCache=player.deck===1?'lastLyricCache.secondary':'lastLyricCache';
  const ticket=++lyricLoadRequest,session=sessionGeneration;
  const current=()=>ticket===lyricLoadRequest&&session===sessionGeneration;
  const meta=findTrackMeta(id),radio=isRadioLyricTrack(meta),manualSrc=getTrackLyricSource(meta);
  const key=radio?`radio-${meta.platform||player.radioPlatform}-${id}`:lyricCacheKey(id,meta);
  const isQQ=r=>r?.matchedSource==='qq'||(!r?.matchedSource&&(manualSrc==='qq'||(manualSrc==='auto'&&(meta?.platform==='qq'||meta?.mid))));
  async function supplementQQ(r){
    if(!isQQ(r)||r.yrc?.lyric||r.qqWordTiming||!current())return;
    try{
      const timing=await wordTimingForQQ(meta);
      if(!timing||!current())return;
      const updated={...r,matchedSource:'qq',qqWordTiming:timing};
      applyLyricPayload(updated,meta);
      cacheLyricPayload(key,updated);
      try{write(lyricCache,{id:String(id),key,r:updated});}catch{}
      activeLine=-2;
      if(overlayKind==='nowPlaying'){if(showLyric)renderLyrics();else updateNowPlayingLyrics(true);}
      updateFmPlaybackLyrics();
    }catch{}
  }
  if(lyricID!==id||forceReload||radio){
    lyrics=[];translations=[];romaji=[];
    if(!forceReload){
      const warm=read(lyricCache,null);
      if(warm&&String(warm.id)===String(id)&&(radio?warm.key===key:!warm.key?.startsWith('radio-'))&&hasUsableLyricPayload(warm.r)){
        if(isQQ(warm.r))warm.r.matchedSource='qq';
        applyLyricPayload(warm.r,meta);
        void supplementQQ(warm.r);
        lyricID=id;activeLine=-2;fmLyricsLoading=false;
        if(overlayKind==='nowPlaying'){if(showLyric)renderLyrics();else updateNowPlayingLyrics(true);if(prefs.appleMusicPlayer)restartAmControlsIdleTimer();}
        updateFmPlaybackLyrics();
        return true;
      }
    }
  }
  lyricID=id;activeLine=-2;fmLyricsLoading=true;
  try{
    let r=null;
    if(!forceReload&&manualSrc==='auto'){try{const cached=await native('lyric',{id:key});if(cached){const parsed=JSON.parse(cached);if(hasUsableLyricPayload(parsed))r=parsed;}}catch{}}
    if(!current())return false;
    if(!r){r=await fetchLyricPayload(id,meta);if(hasUsableLyricPayload(r))cacheLyricPayload(key,r);}
    if(!current())return false;
    const ok=hasUsableLyricPayload(r);
    if(ok&&isQQ(r))r.matchedSource='qq';
    if(ok)try{write(lyricCache,{id:String(id),key,r});}catch{}
    applyLyricPayload(ok?r:{},meta);
    if(ok)void supplementQQ(r);
    if(overlayKind==='nowPlaying'){if(showLyric)renderLyrics();else updateNowPlayingLyrics(true);if(prefs.appleMusicPlayer)restartAmControlsIdleTimer();}
    renderChrome();
    return ok;
  }catch(err){if(current()&&showLyric&&$('#np-visual'))$('#np-visual').innerHTML=`<p class="secondary">歌词加载失败：${e(err.message)}</p>`;return false;}
  finally{if(current()){fmLyricsLoading=false;updateFmPlaybackLyrics();}}
}
// 「播放时收起操控栏」：歌词页自然播放中，3 秒没有操作就把上一首/播放/下一首那排收起来；
// 有操作（点屏幕、切歌、暂停、离开歌词页）立刻展开并重新计时。偏好默认关，关着时永远常驻。
let transportCollapsed=false,transportActivityGeneration=0;
function syncDefaultDockHeight(sheet=document.querySelector('.now-playing:not(.np-apple-music)')){
  const dock=sheet?.querySelector('.np-controls-dock');
  if(sheet&&dock&&dock.offsetHeight>0)sheet.style.setProperty('--np-dock-h',dock.offsetHeight+'px');
}
function applyTransportCollapse(){
  const sheet=document.querySelector('.now-playing');
  if(!sheet)return;
  if(!sheet.classList.contains('np-apple-music')){
    sheet.classList.toggle('np-lyrics-open',!!showLyric);
    syncDefaultDockHeight(sheet);
  }
  const next=transportCollapsed&&!!prefs.hideTransport;
  sheet.classList.toggle('transport-collapsed',next);
  if(!prefs.appleMusicPlayer)syncLandscapeButtons(sheet,next);
}
function registerTransportActivity(){
  transportActivityGeneration++;
  if(transportCollapsed){transportCollapsed=false;applyTransportCollapse();}
  scheduleTransportIdle();
}
function scheduleTransportIdle(){
  const gen=++transportActivityGeneration;
  if(!prefs.hideTransport||!transportPlaying()||!showLyric)return;
  setTimeout(()=>{
    if(gen!==transportActivityGeneration)return;
    if(!prefs.hideTransport||!transportPlaying()||!showLyric||overlayKind!=='nowPlaying')return;
    const sheet=$('.now-playing');
    if(landscapePlayer.matches&&(sheet?.dataset.landDragging||sheet?.classList.contains('np-comments-mode')))return;
    transportCollapsed=true;applyTransportCollapse();
  },3000);
}
function toggleLyrics(rotating=false){
  if(prefs.appleMusicPlayer&&document.querySelector('.now-playing.np-apple-music')){switchAmPanel('lyrics');return;}
  showLyric=!showLyric;activeLine=-1;
  const sheetEl=document.querySelector('.now-playing:not(.np-apple-music)');
  if(sheetEl){sheetEl.classList.toggle('np-lyrics-open',showLyric);syncDefaultDockHeight(sheetEl);}
  if(!landscapePlayer.matches&&rotating!==true){prefs.nowPlayingLyrics=showLyric;savePrefs();}
  const lyricButton=$('.np-lyrics-toggle');
  if(lyricButton){lyricButton.setAttribute('aria-pressed',String(showLyric));lyricButton.innerHTML=icon(showLyric?'lyricFill':'lyric');}
  syncLyricQuickTools();
  const t=player.queue[player.index];
  const head=document.querySelector('.np-head');
  const pad=parseFloat(getComputedStyle(document.querySelector('.now-playing')).paddingLeft)||32;
  const hr=head?head.getBoundingClientRect():null;
  const slot=hr?{left:pad,top:hr.top+(hr.height-14-62)/2,width:62,height:62}:null;
  const src=t?imageURL(t.cover):'';
  const hasMotion=!!(prefs.motionCover&&!landscapePlayer.matches&&motionCoverState.ready&&motionCoverState.url);
  if(showLyric){
    if(hasMotion){
      if(head){
        head.classList.remove('thumb-hidden-until-end','no-thumb','np-head-enter-bottom');
        head.classList.add('np-head-enter-top');
        setTimeout(()=>{if(head.isConnected)head.classList.remove('np-head-enter-top');},420);
      }
      renderLyrics();
      const visual=$('#np-visual');
      if(visual){
        visual.classList.add('np-lyrics-enter');
        setTimeout(()=>{if(visual.isConnected)visual.classList.remove('np-lyrics-enter');},420);
      }
    }else{
      const coverEl=document.querySelector('.np-cover');
      const cr=coverEl?coverEl.getBoundingClientRect():null;
      if(!isNaN(parseFloat(cr&&cr.width))&&cr&&cr.width>40&&slot)flyArtwork(cr,slot,src,18,10);
      if(head){head.classList.add('thumb-hidden-until-end');head.classList.remove('no-thumb');}
      renderLyrics();
      setTimeout(()=>{if(head){head.classList.remove('thumb-hidden-until-end');}},380);
    }
  }else{
    const thumb=document.querySelector('.np-thumb');
    const tr=!hasMotion&&thumb?thumb.getBoundingClientRect():null;
    if(head){head.classList.add('no-thumb');head.classList.remove('thumb-hidden-until-end','np-head-enter-top');}
    const strip=$('#np-strip');if(strip)strip.style.display='';
    const visual=$('#np-visual');visual.className='np-cover-wrap';const pg0=visual.closest('.np-page');if(pg0)pg0.classList.remove('lyrics-mode');
    visual.innerHTML=button(cover(t.cover,`np-cover ${transportPlaying()?'':'paused'}`),()=>{if(prefs.artworkLink&&(t.album?.mid||t.album?.id)){openAlbumForTrack(t);}else toggleLyrics();},'','打开专辑');
    if(hasMotion){
      if(head){
        head.classList.add('np-head-enter-bottom');
        setTimeout(()=>{if(head.isConnected)head.classList.remove('np-head-enter-bottom');},420);
      }
      if(strip){
        strip.classList.add('np-strip-enter');
        setTimeout(()=>{if(strip.isConnected)strip.classList.remove('np-strip-enter');},420);
      }
    }else{
      const big=$('.np-cover');
      const br=big?big.getBoundingClientRect():null;
      if(big&&tr&&tr.width>10&&br&&br.width>40){big.style.opacity='0';flyArtwork(tr,br,src,10,18);setTimeout(()=>{if(big.isConnected)big.style.opacity='1';},380);}
    }
    updateNowPlayingLyrics(true);
  }
  if(showLyric)scheduleTransportIdle();else registerTransportActivity();
  syncMotionCover();
}

function flyArtwork(from,to,src,radiusFrom,radiusTo){
  if(!from||!to)return;
  const ghost=document.createElement('img');
  ghost.className='np-fly';ghost.src=src;ghost.alt='';
  ghost.style.cssText=`position:fixed;left:${from.left}px;top:${from.top}px;width:${from.width}px;height:${from.height}px;border-radius:${radiusFrom}px;object-fit:cover;z-index:60;pointer-events:none;transition:none;box-shadow:0 14px 44px #00000055`;
  document.body.append(ghost);
  requestAnimationFrame(()=>{
    ghost.style.transition='left .38s cubic-bezier(.22,1,.3,1),top .38s cubic-bezier(.22,1,.3,1),width .38s cubic-bezier(.22,1,.3,1),height .38s cubic-bezier(.22,1,.3,1),border-radius .38s ease';
    ghost.style.left=to.left+'px';ghost.style.top=to.top+'px';ghost.style.width=to.width+'px';ghost.style.height=to.height+'px';ghost.style.borderRadius=radiusTo+'px';
  });
  setTimeout(()=>ghost.remove(),420);
}
function syncLandscapeButtons(sheet,collapsed){
  const controls=sheet.querySelector('.np-land-controls');
  if(controls)controls.inert=landscapePlayer.matches&&collapsed&&transportPlaying();
}
function wireLandscapeButtons(sheet){
  if(!sheet||sheet.dataset.landWired)return;
  sheet.dataset.landWired='1';
  const activity=()=>prefs.appleMusicPlayer?registerAmControlsActivity():registerTransportActivity();
  const page=sheet.querySelector('#np-visual')?.closest('.np-page');
  if(!page)return;
  let start=null;
  page.addEventListener('touchstart',ev=>{
    start=landscapePlayer.matches&&prefs.hideTransport&&showLyric?ev.touches[0]:null;
  },{passive:true});
  page.addEventListener('touchmove',ev=>{
    const point=ev.touches[0];
    if(!start||!point||sheet.dataset.landDragging||!landscapePlayer.matches)return;
    if(Math.abs(point.clientY-start.clientY)<=Math.max(6,Math.abs(point.clientX-start.clientX)))return;
    sheet.dataset.landDragging='1';
    activity();
  },{passive:true});
  const release=()=>{
    start=null;
    if(!sheet.dataset.landDragging)return;
    delete sheet.dataset.landDragging;
    activity();
  };
  page.addEventListener('touchend',release,{passive:true});
  page.addEventListener('touchcancel',release,{passive:true});
  page.addEventListener('wheel',ev=>{
    if(landscapePlayer.matches&&showLyric&&prefs.hideTransport&&Math.abs(ev.deltaY)>Math.abs(ev.deltaX))activity();
  },{passive:true});
  sheet.querySelector('.np-land-controls')?.addEventListener('click',activity);
}
function wireNowPlaying(){
  // 播放页内的按钮全部走全局 data-call 委托；这里只兜底歌词条与封面点击。
  const quality=$('#np-quality');
  if(quality&&!quality.dataset.wired){quality.dataset.wired='1';quality.addEventListener('click',ev=>{ev.preventDefault();ev.stopPropagation();openQualityMenu();});}
  const sheet=document.querySelector('.now-playing');
  const strip=$('#np-strip');if(strip&&!strip.dataset.wired){strip.dataset.wired='1';}
  wireLandscapeButtons(sheet);
  if(sheet&&!sheet.dataset.transportWired&&!sheet.classList.contains('np-apple-music')){
    sheet.dataset.transportWired='1';
    // 对齐 Apple Music：隐藏态下在歌词点击处理前拦截原操控栏区域的轻点，
    // 直接弹出操作栏而不穿透触发歌词跳转，同时保留歌词滚动手势。
    const dock=sheet.querySelector('.np-controls-dock');
    if(dock){
      sheet.addEventListener('click',ev=>{
        if(!transportCollapsed||!prefs.hideTransport||!showLyric||!ev.detail)return;
        const bounds=dock.getBoundingClientRect();
        const inHiddenDock=bounds.height>0&&ev.clientY>=bounds.top;
        const inBlankLyrics=!ev.target.closest('.lyric-line,button,input,.np-controls-dock,.np-lyric-tools,.np-head');
        if(!inHiddenDock&&!inBlankLyrics)return;
        ev.stopPropagation();
        ev.preventDefault();
        if(performance.now()>=npSwipeSuppressUntil)registerTransportActivity();
      },true);
    }
    let startX=0,startY=0,armed=false,expandedBySwipe=false;
    const arm=(x,y)=>{
      startX=x;startY=y;armed=true;expandedBySwipe=false;
      // 展开状态下的任何触达都算操作，重置 3 秒计时。
      if(!transportCollapsed)registerTransportActivity();
    };
    const track=(x,y)=>{
      if(!armed||expandedBySwipe||!transportCollapsed)return;
      const dy=y-startY,dx=x-startX;
      // 向下拨（回看前面的词）唤起操作栏。
      if(dy>12&&Math.abs(dy)>Math.abs(dx)){expandedBySwipe=true;registerTransportActivity();}
    };
    const finish=(x,y)=>{
      if(!armed)return;armed=false;
      if(expandedBySwipe||!transportCollapsed)return;
      // 歌词行本身走 seek，空白处轻点唤起操作栏；原操控栏隐藏区已由上方 capture click 拦截。
    };
    sheet.addEventListener('touchstart',e=>{const t=e.touches[0];if(t)arm(t.clientX,t.clientY);},{passive:true});
    sheet.addEventListener('touchmove',e=>{const t=e.touches[0];if(t)track(t.clientX,t.clientY);},{passive:true});
    sheet.addEventListener('touchend',e=>{const t=e.changedTouches[0];if(t)finish(t.clientX,t.clientY);},{passive:true});
    sheet.addEventListener('touchcancel',()=>{armed=false;expandedBySwipe=false;},{passive:true});
    sheet.addEventListener('pointerdown',e=>{if(e.pointerType!=='touch'&&!transportCollapsed)registerTransportActivity();},{passive:true});
  }
  applyTransportCollapse();
  refreshLandscapePalette();
  syncMarqueeMeta();
}
function setupDismissDrag(){
  const sheet=document.querySelector('.now-playing');const grab=$('#np-grab');
  if(!sheet||sheet.dataset.drag)return;sheet.dataset.drag='1';
  let startY=0,dy=0,dragging=false,lastY=0,lastT=0,vel=0;
  let origin=null;
  const begin=y=>{dragging=true;dy=0;startY=y;lastY=y;lastT=performance.now();vel=0;sheet.style.transition='none';sheet.classList.add('dragging');};
  const move=y=>{if(!dragging)return;const now=performance.now();const dt=Math.max(1,now-lastT);vel=(y-lastY)/dt;lastY=y;lastT=now;
    dy=Math.max(0,y-startY);sheet.style.transform=`translateY(${dy}px)`;sheet.style.opacity=String(Math.max(.45,1-dy/520));};
  const end=()=>{if(!dragging)return;dragging=false;sheet.style.transition='transform .32s cubic-bezier(.18,.9,.3,1),opacity .32s ease';
    if(dy>110||dy+vel*160>190){closeWithDrop(sheet);}else{sheet.style.transform='';sheet.style.opacity='';sheet.classList.remove('dragging');}};
  let handlePointer=null;
  sheet.addEventListener('pointerdown',e=>{
    if(!e.isPrimary||dragging||e.button!==0)return;
    if(grab?.contains(e.target)){
      // 拖出顶部把手后继续接收这一根手指的事件，避免歌词滚动接管。
      handlePointer=e.pointerId;
      // 横屏把手只管起手。由整页持有指针，折返穿过把手时不重新命中歌词或按钮。
      if(landscapePlayer.matches){
        sheet.setPointerCapture(e.pointerId);
        origin={x:e.clientX,y:e.clientY};
        return;
      }
      grab.setPointerCapture(e.pointerId);
    }else if(landscapePlayer.matches||e.target.closest('button,input'))return;
    if(handlePointer!==null)begin(e.clientY);
    else origin={x:e.clientX,y:e.clientY};
  },{passive:true});
  sheet.addEventListener('pointermove',e=>{
    if(!e.isPrimary||(handlePointer!==null&&handlePointer!==e.pointerId))return;
    if(origin){
      const dx=Math.abs(e.clientX-origin.x),dy=e.clientY-origin.y;
      if(handlePointer!==null){
        if(dy<3||dy<=dx)return;
      }else if(Math.max(dx,Math.abs(dy))<8)return;
      const start=origin;origin=null;
      if(dy<=dx||sheet.dataset.rightDrag)return;
      begin(start.y);
    }
    move(e.clientY);
  },{passive:true});
  const finish=e=>{
    if(!e.isPrimary||(handlePointer!==null&&handlePointer!==e.pointerId))return;
    origin=null;
    if(e.type!=='pointerup'){dy=0;vel=0;}
    handlePointer=null;end();
  };
  sheet.addEventListener('pointerup',finish,{passive:true});
  sheet.addEventListener('pointercancel',finish,{passive:true});
  sheet.addEventListener('lostpointercapture',e=>{
    if(handlePointer!==e.pointerId||sheet.hasPointerCapture(e.pointerId)||grab?.hasPointerCapture(e.pointerId))return;
    finish(e);
  });
}
function closeWithDrop(sheet){
  sheet.classList.add('dragging');
  const ov=document.querySelector('#overlay');if(ov)ov.classList.add('dismissing');
  sheet.style.transition='transform .36s cubic-bezier(.32,.72,0,1),opacity .3s ease';
  requestAnimationFrame(()=>{sheet.style.transform='translateY(100%)';sheet.style.opacity='0';});
  setTimeout(()=>{if(sheet.isConnected)closeOverlay(true);},340);
}
let npSwipeSuppressUntil=0;
function setupCommentsSwipe(){
  const page=document.querySelector('.np-page');
  if(!page||page.dataset.sw)return;
  page.dataset.sw='1';
  const sheet=page.closest('.now-playing'),pager=page.closest('#np-pager');
  let start=null,active=false;
  function begin(target,point){
    const control=target.closest('input,button,.np-land-ring');
    if(control&&!control.closest('#np-visual'))return;
    if(sheet.classList.contains('dragging'))return;
    if(pager&&pager.scrollLeft>1)return;
    start={x:point.clientX,y:point.clientY};
  }
  function move(event,point){
    if(!start)return;
    const dx=point.clientX-start.x,dy=point.clientY-start.y;
    if(!active){
      if(Math.max(Math.abs(dx),Math.abs(dy))<6)return;
      if(Math.abs(dx)>Math.abs(dy)*1.2)npSwipeSuppressUntil=performance.now()+400;
      if(dx<=Math.abs(dy)*1.2||sheet.classList.contains('dragging')){start=null;return;}
      active=true;
      sheet.dataset.rightDrag='1';
      sheet.classList.add('dragging');
      sheet.style.transition='none';
    }
    if(event.cancelable)event.preventDefault();
    npSwipeSuppressUntil=performance.now()+400;
    const x=Math.max(0,dx),y=dy;
    sheet.style.transform='translate3d('+x+'px,'+y+'px,0)';
    sheet.style.opacity=String(Math.max(.45,1-Math.hypot(x,Math.max(0,y))/520));
  }
  function finish(point){
    const origin=start;
    start=null;
    if(!active)return;
    active=false;
    delete sheet.dataset.rightDrag;
    npSwipeSuppressUntil=performance.now()+500;
    const dx=point?point.clientX-origin.x:0;
    const dy=point?point.clientY-origin.y:0;
    const exit=!!point&&(dx>56||dy>110);
    if(exit){
      const ov=document.querySelector('#overlay');if(ov)ov.classList.add('dismissing');
      sheet.style.pointerEvents='none';
      sheet.style.transition='transform .32s cubic-bezier(.32,.72,0,1),opacity .28s ease';
      sheet.style.transform=dy>110&&dy>Math.max(0,dx)
        ?'translate3d('+Math.max(0,dx)+'px,100%,0)'
        :'translate3d(100%,'+dy+'px,0)';
      sheet.style.opacity='0';
      setTimeout(()=>{if(sheet.isConnected)closeOverlay(true);},320);
    }else{
      sheet.style.transition='transform .32s cubic-bezier(.18,.9,.3,1),opacity .32s ease';
      sheet.style.transform='';
      sheet.style.opacity='';
      sheet.classList.remove('dragging');
    }
  }
  // 首次右移时截住 WebView 的横向滚动，左滑翻评论、上下滚歌词仍交给浏览器。
  page.addEventListener('touchstart',e=>{
    if(e.touches.length===1)begin(e.target,e.touches[0]);else finish(null);
  },{passive:true});
  page.addEventListener('touchmove',e=>move(e,e.touches[0]),{passive:false});
  page.addEventListener('touchend',e=>finish(e.changedTouches[0]));
  page.addEventListener('touchcancel',()=>finish(null));
  page.addEventListener('pointerdown',e=>{
    if(e.pointerType!=='touch'&&e.isPrimary&&e.button===0)begin(e.target,e);
  });
  page.addEventListener('pointermove',e=>{
    if(e.pointerType!=='touch'&&e.isPrimary&&e.buttons===1){
      move(e,e);
      if(active&&page.hasPointerCapture(e.pointerId)===false)page.setPointerCapture(e.pointerId);
    }
  });
  page.addEventListener('pointerup',e=>{if(e.pointerType!=='touch')finish(e);});
  page.addEventListener('pointercancel',e=>{if(e.pointerType!=='touch')finish(null);});
}
function setupPager(){
  const pager=$('#np-pager'),dots=$('#np-dots'),toggle=$('.np-land-controls [data-transport=comments]');
  if(!pager||!dots)return;
  pager.addEventListener('scroll',()=>{
    const i=Math.round(pager.scrollLeft/Math.max(1,pager.clientWidth));
    [...dots.children].forEach((d,n)=>d.classList.toggle('on',n===i));
    const sheet=pager.closest('.now-playing');
    const changed=sheet?.classList.contains('np-comments-mode')!==(i===1);
    sheet?.classList.toggle('np-comments-mode',i===1);
    if(changed&&landscapePlayer.matches)registerTransportActivity();
    if(toggle&&toggle.getAttribute('aria-pressed')!==String(i===1)){
      toggle.setAttribute('aria-pressed',String(i===1));
      toggle.setAttribute('aria-label',i===1?'显示歌词':'显示评论');
    }
  },{passive:true});
}
async function loadNowComments(t,targetPlatform=trackOriginPlatform(t),host=$('#np-comments')){if(!host||!t||!t.id)return;
  const gen=String((Number(host.dataset.commentGen)||0)+1);
  host.dataset.commentGen=gen;
  const pageSize=30;
  const tabsHtml=renderCommentPlatformTabs(targetPlatform,p=>void loadNowComments(t,p,host),true);
  let activeTarget=null,hot=[],latest=[],total=0,hasMoreHot=false,hasMoreLatest=false;
  let nextHotPage=1,nextHotOffset=pageSize,nextLatestPage=1,nextLatestOffset=pageSize;
  let loadingMore=false,tab='hot';
  const renderCommentItem=c=>'<article class="comment"><div class="row cc-item-head">'+cover(c.user?.avatarUrl,'avatar')+'<div class="stack cc-item-meta"><strong>'+e(c.user?.nickname)+'</strong><small>'+e(new Date(c.time).toLocaleDateString('zh-CN'))+'</small></div><span class="cc-like">'+icon('thumb')+(c.likedCount?count(c.likedCount):'')+'</span></div><p class="cc-text">'+e(c.content)+'</p>'+(c.beReplied&&c.beReplied[0]?('<p class="cc-reply secondary">回复 @'+e(c.beReplied[0].user?.nickname)+'：'+e(c.beReplied[0].content)+'</p>'):'')+'</article>';
  const renderHost=(preserveScroll=false)=>{
    if(!host.isConnected||host.dataset.commentGen!==gen)return;
    const prevTop=preserveScroll?host.scrollTop:0;
    const list=tab==='hot'?hot:latest;
    const more=tab==='hot'?hasMoreHot:hasMoreLatest;
    const tabBar=latest.length?`<div class="segmented" style="margin:6px 0 8px">${button('热门评论',()=>{if(tab!=='hot'){tab='hot';renderHost(false);}},tab==='hot'?'active':'')}${button('最新评论',()=>{if(tab!=='latest'){tab='latest';renderHost(false);}},tab==='latest'?'active':'')}</div>`:'';
    const footer=loadingMore?'<div style="padding:12px 0;text-align:center"><span class="spinner"></span></div>':(!more&&list.length?'<p class="np-comments-note">没有更多评论了</p>':'');
    host.innerHTML=tabsHtml+tabBar+(list.length?('<div class="np-comments-top"><span class="cc-label">'+(tab==='hot'?'热门评论':'最新评论')+'</span><span class="np-comments-count">'+count(total)+' 条评论</span></div>'+list.map(renderCommentItem).join('')+footer):'<p class="np-comments-note">还没有评论</p>');
    host.scrollTop=preserveScroll?prevTop:0;
  };
  const loadMore=async()=>{
    if(loadingMore||!activeTarget||host.dataset.commentGen!==gen)return;
    const isHot=tab==='hot';
    if(isHot?!hasMoreHot:!hasMoreLatest)return;
    loadingMore=true;renderHost(true);
    try{
      const r=await fetchPlatformComments(activeTarget,targetPlatform,{
        page:isHot?nextHotPage:nextLatestPage,
        offset:isHot?nextHotOffset:nextLatestOffset,
        pageSize,sort:isHot?'hot':'latest'
      });
      if(!host.isConnected||host.dataset.commentGen!==gen)return;
      const incoming=isHot?((r?.hotComments&&r.hotComments.length)?r.hotComments:(r?.comments||[])):(r?.comments||[]);
      const cur=isHot?hot:latest;
      const seen=new Set(cur.map(x=>String(x.commentId)));
      const fresh=incoming.filter(x=>!seen.has(String(x.commentId)));
      if(isHot){
        hot=hot.concat(fresh);
        nextHotPage++;nextHotOffset+=Math.max(pageSize,incoming.length);
        hasMoreHot=fresh.length>0&&(r?.more!==false&&(targetPlatform==='qq'?!!r?.more:incoming.length>0));
      }else{
        latest=latest.concat(fresh);
        nextLatestPage++;nextLatestOffset+=Math.max(pageSize,incoming.length);
        hasMoreLatest=fresh.length>0&&(r?.more!==false&&(targetPlatform==='qq'?!!r?.more:incoming.length>0));
      }
      if(r?.total)total=Math.max(total,r.total);
      writeLocalCommentCache(t,targetPlatform,{activeTarget,hot,latest,total,hasMore:hasMoreLatest,hasMoreHot,supportsLatest:true});
    }catch{}
    finally{loadingMore=false;if(host.isConnected&&host.dataset.commentGen===gen)renderHost(true);}
  };
  host.onscroll=()=>{
    if(host.dataset.commentGen!==gen)return;
    if(host.scrollTop+host.clientHeight>=host.scrollHeight-180)void loadMore();
  };
  let showedCache=false;
  const cached=await readLocalCommentCache(t,targetPlatform);
  if(!host.isConnected||host.dataset.commentGen!==gen)return;
  if(cached&&((cached.hot&&cached.hot.length)||(cached.latest&&cached.latest.length))){
    activeTarget=cached.activeTarget||t;
    hot=cached.hot||[];latest=cached.latest||[];total=cached.total||0;
    hasMoreHot=!!cached.hasMoreHot;hasMoreLatest=!!cached.hasMore;
    nextHotOffset=Math.max(pageSize,hot.length);nextLatestOffset=Math.max(pageSize,latest.length);
    nextHotPage=Math.max(1,Math.ceil(hot.length/pageSize));nextLatestPage=Math.max(1,Math.ceil(latest.length/pageSize));
    tab=hot.length?'hot':'latest';showedCache=true;renderHost(false);
    if(Date.now()-(cached.savedAt||0)<600000)return;
  }else{
    host.innerHTML=tabsHtml+'<div class="loading"><span class="spinner"></span></div>';
  }
  try{
    const target=await resolveTrackForComments(t,targetPlatform);
    if(!host.isConnected||host.dataset.commentGen!==gen)return;
    if(!target){
      if(!showedCache)host.innerHTML=tabsHtml+`<p class="np-comments-note">未在${e(platformFullName(targetPlatform))}找到该歌曲</p>`;
      return;
    }
    activeTarget=target;
    const r=await fetchPlatformComments(target,targetPlatform,{page:0,offset:0,pageSize,sort:'both'});
    if(!host.isConnected||host.dataset.commentGen!==gen)return;
    hot=r.hotComments||[];
    latest=(r.comments||[]).slice();
    total=r.total||0;
    hasMoreHot=hot.length>0&&(total===0||hot.length<total);
    hasMoreLatest=targetPlatform==='qq'?!!r.more:(r.more!==false&&latest.length>0);
    nextHotOffset=hot.length;nextLatestOffset=Math.max(pageSize,latest.length);
    nextHotPage=1;nextLatestPage=1;
    tab=hot.length?'hot':'latest';
    renderHost(false);
    writeLocalCommentCache(t,targetPlatform,{activeTarget:target,hot,latest,total,hasMore:hasMoreLatest,hasMoreHot,supportsLatest:true});
  }catch(err){if(!showedCache&&host.isConnected&&host.dataset.commentGen===gen)host.innerHTML=tabsHtml+'<p class="np-comments-note">评论加载失败</p>';}}
function lyricWords(line,index){
  if(!prefs.karaoke)return e(line.text);
  let words=line.words;
  if(!words?.length){
    // Like iOS, use 85% of the line (capped at six seconds) when only LRC timing exists.
    const units=(line.text.match(/[^\p{L}\p{N}]*[\p{L}\p{N}][^\p{L}\p{N}]*/gu)||[]);
    const span=Math.min(6000,(lyrics[index+1]?.at??line.at+6000)-line.at);
    if(!units.length||span<=0)return e(line.text);
    const duration=Math.max(1,span*.85/units.length);
    words=units.map((text,i)=>({text,at:line.at+i*duration,duration}));
  }
  return words.map(w=>`<span class="lyric-word" data-start="${w.at}" data-duration="${w.duration}">${e(w.text)}</span>`).join('');
}
function renderStrip(idx){
  const host=$('#np-strip');if(!host)return;
  if(!lyrics.length){delete host.dataset.stripKey;host.innerHTML='<p class="sec">暂无歌词</p>';return;}
  const key=`${lyricID}|${lyrics.length}|${prefs.karaoke?1:0}`;
  let track=host.querySelector(':scope > .np-strip-track');
  if(host.dataset.stripKey!==key||!track){
    host.dataset.stripKey=key;
    host.innerHTML=`<div class="np-strip-track">${lyrics.map((l,i)=>`<p data-s="${i}">${lyricWords(l,i)}</p>`).join('')}</div>`;
    track=host.querySelector(':scope > .np-strip-track');
  }
  const active=Math.max(0,Math.min(lyrics.length-1,idx));
  track.querySelectorAll('p.on').forEach(p=>p.classList.remove('on'));
  const cur=track.querySelector(`p[data-s="${active}"]`);
  if(cur)cur.classList.add('on');
  track.style.transform=`translate3d(0,${(1-active)*28}px,0)`;
}
// 歌词只有一个渲染入口：播放器页面渲染进 #np-visual，漫游横屏渲染进 #fm-lyrics（同一份 DOM 结构）。
// 只有横屏时 #fm-lyrics 才可见；竖屏它 display:none，投影目标要回落到播放器页面。
// 只有真正在漫游模式里才投影歌词；未开启时不拿别的队列的歌充数（和 iOS 一致）。
const fmLyricViewport=matchMedia('(orientation:landscape) and (min-width:540px)');
function fmLyricHost(){return route.kind==='fm'&&player.fm&&fmLyricViewport.matches?$('#fm-lyrics'):null;}
// 播放器页面与漫游横屏共用同一份行标记：同一段 map，不复制歌词逻辑。
function bindLyricFlowScroll(){
  document.querySelectorAll('#np-visual.lyrics, #fm-lyrics').forEach(box=>{
    if(box.dataset.flowBound)return;
    box.dataset.flowBound='1';
    box.addEventListener('scroll',scheduleLyricFlow,{passive:true});
    // 歌词模式下滚动发生在 .np-page 上。
    const page=box.closest('.np-page');
    if(page&&!page.dataset.flowBound){page.dataset.flowBound='1';page.addEventListener('scroll',scheduleLyricFlow,{passive:true});}
  });
}
function lyricLinesHTML(){return lyrics.length?lyrics.map((l,n)=>{const translated=translations.find(x=>Math.abs(x.at-l.at)<600);const reading=romaji[n];return button(`${prefs.annotation==='romaji'&&reading?`<small>${e(reading.text)}</small>`:''}<span class="lyric-original">${lyricWords(l,n)}</span>${prefs.translation&&translated?`<small>${e(translated.text)}</small>`:''}`,()=>{if(performance.now()<npSwipeSuppressUntil)return;control('seek',{value:l.at});},`lyric-line`,'跳转至 '+l.text).replace('<button ',`<button data-line="${n}" `);}).join(''):'<p class="secondary">暂无歌词</p>';}
// 保留原文节点和逐字进度，只增删上下两行。原文无逐字时间戳时也能测量。
function refreshLyricExtras(){
  const visual=$('#np-visual.lyrics'),page=visual?.closest('.np-page.lyrics-mode');
  const active=visual?.querySelector('.lyric-line.active .lyric-original');
  if(!page||!active){renderLyrics();return;}
  const position=()=>active.getBoundingClientRect().top-page.getBoundingClientRect().top;
  const before=position();
  page.style.overflowAnchor='none';
  visual.style.removeProperty('--pin-start');
  visual.style.removeProperty('--pin-end');
  page.scrollTo({top:page.scrollTop,behavior:'instant'});
  for(const row of visual.querySelectorAll('.lyric-line[data-line]')){
    const index=Number(row.dataset.line),line=lyrics[index];
    const original=row.querySelector('.lyric-original');
    if(!line||!original)continue;
    const reading=prefs.annotation==='romaji'&&romaji[index];
    const translated=prefs.translation&&translations.find(x=>Math.abs(x.at-line.at)<600);
    for(const [side,extra] of [['before',reading],['after',translated]]){
      let element=side==='before'?original.previousElementSibling:original.nextElementSibling;
      if(!extra){element?.remove();continue;}
      if(!element){element=document.createElement('small');original[side](element);}
      if(element.textContent!==extra.text)element.textContent=extra.text;
    }
  }
  syncLyricQuickTools();
  const correct=()=>{
    if(!active.isConnected||!active.closest('.lyric-line.active'))return;
    const delta=position()-before;
    if(Math.abs(delta)<.2)return;
    window.__amProgrammaticLyricScrollAt=performance.now();
    // 首尾行可滚动距离不足时补留白，不让浏览器把原文夹回边界。
    const target=page.scrollTop+delta;
    const over=target-(page.scrollHeight-page.clientHeight);
    if(target<0)visual.style.setProperty('--pin-start',(-target)+'px');
    if(over>0)visual.style.setProperty('--pin-end',Math.ceil(over+1)+'px');
    page.scrollTo({top:page.scrollTop+position()-before,behavior:'instant'});
  };
  correct();
  requestAnimationFrame(correct);
  if(lyricStyle().lyricFlow)scheduleLyricFlow();
}
function toggleLyricQuickOption(mutate){
  mutate();
  savePrefs();
  refreshLyricExtras();
}
function syncLyricQuickTools(){
  const box=$('#np-lyric-tools');
  if(!box)return;
  const isAm=!!document.querySelector('.now-playing.np-apple-music');
  const lyricsVisible=isAm?(amPanel==='lyrics'):showLyric;
  const hasTrans=translations.some(x=>(x?.text||'').trim());
  const offerYue=manualYueLines===lyrics&&!romaji.some(Boolean);
  const hasRoma=offerYue||romaji.some(x=>(x?.text||'').trim());
  if(landscapePlayer.matches||!lyricsVisible||(!hasTrans&&!hasRoma)){
    box.hidden=true;
    box.innerHTML='';
    return;
  }
  const romaOn=!offerYue&&prefs.annotation==='romaji';
  const transOn=!!prefs.translation;
  const align=lyricPageAlign();
  const romaBtn=hasRoma
    ?button('音',()=>toggleLyricQuickOption(()=>{
      prefs.annotation=romaOn?'none':'romaji';
      if(offerYue)supplementReadings(lyrics,globalThis.lyricReadingPlan(lyrics.map(l=>l.text),'',true));
    }),isAm?`np-lyric-tool np-am-pronounce-btn${romaOn?' on':''}`:`np-lyric-tool${romaOn?' on':''}`,romaOn?'隐藏发音':offerYue?'显示粤拼':'显示发音')
    :'';
  const transBtn=hasTrans
    ?button(isAm?icon('amTranslate'):'译',()=>toggleLyricQuickOption(()=>{prefs.translation=!transOn;}),isAm?`np-lyric-tool np-am-translate-btn${transOn?' on':''}`:`np-lyric-tool${transOn?' on':''}`,transOn?'隐藏翻译':'显示翻译')
    :'';
  box.dataset.align=align;
  if(align==='center'){
    box.innerHTML=(romaBtn||'<span></span>')+(transBtn||'<span></span>');
  }else if(align==='right'){
    box.innerHTML=transBtn+romaBtn;
  }else{
    box.innerHTML=romaBtn+transBtn;
  }
  box.hidden=false;
}
function renderLyrics(){
  const visual=$('#np-visual');if(!visual)return;
  visual.className='lyrics';
  const pg=visual.closest('.np-page');if(pg)pg.classList.add('lyrics-mode');
  const strip=$('#np-strip');if(strip)strip.style.display='none';
  visual.style.removeProperty('--pin-start');visual.style.removeProperty('--pin-end');
  visual.innerHTML=lyricLinesHTML();
  syncLyricQuickTools();
  bindLyricFlowScroll();
  if(lyricStyle().lyricFlow)scheduleLyricFlow();
  activeLine=-1;updateNowPlaying(true);
}
function updateNowPlaying(force=false){
  if(overlayKind==='nowPlaying')updateFlow(transportPlaying());
  if(overlayKind!=='nowPlaying')return;const t=player.queue[player.index];if(!t)return;
  $('.now-playing:not(.np-apple-music) .np-cover')?.classList.toggle('paused',!transportPlaying());
  const amArt=$('.np-apple-music .np-am-art-btn');if(amArt)amArt.classList.toggle('paused',!transportPlaying());
  const seek=$('#seek');
  if(seek&&seek.dataset.dragging!=='true'){
    const duration=player.duration||t.duration,maximum=String(duration||1),position=String(player.position||0);
    if(seek.max!==maximum){seek.max=maximum;renderSeekChorus();}
    if(seek.value!==position)seek.value=position;
    updateSeekFill(seek);
    const elapsed=$('#elapsed'),remaining=$('#remaining'),now=time(player.position),total=time(duration);
    if(elapsed.textContent!==now)elapsed.textContent=now;
    if(remaining.textContent!==total)remaining.textContent=total;
  }
  syncCoverProgress();
  const badge=$('#np-quality');
  if(badge){
    const label=currentQualityBadgeText(),name=currentQualityIcon();
    const text=badge.querySelector('span'),glyph=badge.querySelector('svg');
    if(text.textContent!==label)text.textContent=label;
    if(!glyph.classList.contains('quality-'+name))glyph.outerHTML=qualityBadgeIcon(name);
  }
  const error=$('#np-error');if(error&&error.textContent!==(player.error||''))error.textContent=player.error||'';
  updateNowPlayingLyrics(force);
}
function updateSeekFill(seek){seek.parentElement.style.setProperty("--seek-progress",100*Number(seek.value)/Math.max(1,Number(seek.max))+"%");}
// 把当前行滚到歌词区正中。smooth=false 用于刚切进歌词页（避免从顶部长途滚动）。
function centerActiveLyric(smooth){
  const node=$('#np-visual .lyric-line.active');
  const page=node?.closest('.np-page.lyrics-mode');
  if(!node||!page)return;
  window.__lyricScrollAt=Date.now();
  window.__amProgrammaticLyricScrollAt=performance.now();
  // scrollIntoView 会把外层播放页也带着滚，这里只动歌词这一个滚动容器。
  const row=node.getBoundingClientRect(),list=page.getBoundingClientRect();
  const isAm=!!page.closest('.np-apple-music');
  let targetCenter=page.clientHeight/2;
  if(isAm){
    targetCenter=page.clientHeight*.36+row.height*.14;
  }else{
    const sheet=page.closest('.now-playing');
    const dockH=sheet&&!landscapePlayer.matches
      ?(parseFloat(sheet.style.getPropertyValue('--np-dock-h'))||sheet.querySelector('.np-controls-dock')?.offsetHeight||0)
      :0;
    if(dockH>0&&page.clientHeight>dockH+40){
      targetCenter=(page.clientHeight-dockH)/2;
    }
  }
  page.scrollTo({top:page.scrollTop+row.top-list.top+row.height/2-targetCenter,behavior:smooth?'smooth':'instant'});
}
function updateNowPlayingLyrics(force=false){
  if(overlayKind!=='nowPlaying'||!player.queue[player.index])return;
  const advancing=player.playing&&!player.loading;
  if(!nowPlayingLyricRAF)nowPlayingLyricRAF=scheduleFullLyricFrame(advancing,()=>{nowPlayingLyricRAF=0;updateNowPlayingLyrics();});
  const pos=fullLyricPosition();
  const raw=currentLyric(lyrics,pos),next=Math.max(0,raw);
  if(force||next!==activeLine){
    activeLine=next;
    if(!showLyric)renderStrip(next);
    else{
      const visual=$('#np-visual');
      visual?.querySelectorAll('.lyric-line.active').forEach(n=>n.classList.remove('active'));
      const node=visual?.querySelector(`[data-line="${next}"]`);node?.classList.add('active');
      if(visual&&prefs.appleMusicPlayer){
        const rows=visual.querySelectorAll('.lyric-line');
        const from=Number(visual.dataset.lastActive??next);
        for(const center of [from,next]){
          for(let i=Math.max(0,center-6);i<=Math.min(rows.length-1,center+6);i++){
            const d=i-next;
            rows[i].style.setProperty('--am-blur',Math.min(3.5,Math.abs(d)*.65)+'px');
            rows[i].style.setProperty('--am-opacity',d<0?.3:Math.max(.3,.58-d*.055));
          }
        }
        visual.dataset.lastActive=String(next);
      }
      // Coda's 0.30 floor is reached five lines after the current one.
      visual?.querySelectorAll('[data-upcoming]').forEach(l=>l.removeAttribute('data-upcoming'));
      let upcoming=node;
      for(let i=1;i<=5&&upcoming;i++){
        upcoming=upcoming.nextElementSibling;
        if(upcoming)upcoming.dataset.upcoming=String(i);
      }
      // 歌词时间戳重复/倒挂时 currentLyric 会在两行之间抖动；每帧一次 smooth 滚动
      // 会把 layout 拖死，这里限速到 180ms 一次。
      const now=Date.now();
      if(raw>=0&&node&&now-(window.__lyricScrollAt||0)>180){
        centerActiveLyric(!force);
      }
    }
  }
  const row=showLyric?$('#np-visual .lyric-line.active'):$('#np-strip p.on');
  paintLyricWords(row,pos);
  if(lyricStyle().lyricFlow)scheduleLyricFlow();
}
function fullLyricPosition(){return player.playing&&!player.loading&&lyricSync?lyricPosition():player.position;}
function scheduleFullLyricFrame(advancing,callback){
  return advancing?requestAnimationFrame(callback):0;
}
function amSmootherStep(v){
  const p=Math.max(0,Math.min(1,v));
  return p*p*p*(p*(p*6-15)+10);
}
function paintLyricWords(row,pos,words=row?.querySelectorAll('.lyric-word')){
  if(!words?.length)return;
  const useRichWipe=!!row?.closest?.('.now-playing')&&!!row?.classList?.contains?.('lyric-line');
  if(!useRichWipe){
    words.forEach(w=>{
      const progress=Math.max(0,Math.min(100,(pos-Number(w.dataset.start))/Math.max(1,Number(w.dataset.duration))*100))+'%';
      if(w.style.getPropertyValue('--progress')!==progress)w.style.setProperty('--progress',progress);
    });
    return;
  }
  const reduced=matchMedia('(prefers-reduced-motion: reduce)').matches;
  const tSec=pos/1000;
  words.forEach(w=>{
    const start=Number(w.dataset.start)/1000;
    const dur=Math.max(0.001,Number(w.dataset.duration)/1000);
    const end=start+dur;
    const raw=tSec<start?0:(tSec>=end?1:Math.max(0,Math.min(1,(tSec-start)/dur)));
    let reveal=amSmootherStep(raw);
    const isLong=dur>=0.95;
    if(isLong&&dur>0.46){
      const atk=amSmootherStep(Math.max(0,tSec-start)/0.3);
      const rel=amSmootherStep((tSec-(end-0.16))/0.16);
      reveal=Math.max(0,Math.min(1,0.82*atk+0.08*raw+0.10*rel));
    }
    let lift=0,scale=1,glow=0;
    if(!reduced&&tSec>=start){
      const lp=Math.max(0,Math.min(1,(tSec-start)/Math.max(0.001,dur+0.32)));
      lift=lp*lp*(3-2*lp);
      let emp=0,longGlow=0;
      if(isLong){
        const animDur=Math.max(dur,1);
        const ep=Math.max(0,Math.min(1,(tSec-start)/animDur));
        const env=ep<=0.5?amSmootherStep(ep/0.5):(1-amSmootherStep((ep-0.5)/0.5));
        const str=amSmootherStep((dur-0.95)/1.85);
        emp=env*(0.7+0.3*str);
        longGlow=env*(0.32+0.38*str);
      }
      const gAtk=Math.max(0,Math.min(1,(tSec-start)/0.12));
      const gTail=Math.max(0,Math.min(1,1-(tSec-end)/0.55));
      glow=Math.max(longGlow,gAtk*gTail*0.48);
      scale=1+emp*0.075;
    }
    const revStr=(reveal*100).toFixed(1)+'%';
    const liftStr=(-lift*2.2).toFixed(2)+'px';
    const scaleStr=scale.toFixed(4);
    const glowStr=glow.toFixed(3);
    if(w.style.getPropertyValue('--am-reveal')!==revStr)w.style.setProperty('--am-reveal',revStr);
    if(w.style.getPropertyValue('--am-lift')!==liftStr)w.style.setProperty('--am-lift',liftStr);
    if(w.style.getPropertyValue('--am-scale')!==scaleStr)w.style.setProperty('--am-scale',scaleStr);
    if(w.style.getPropertyValue('--am-glow')!==glowStr)w.style.setProperty('--am-glow',glowStr);
  });
}
let fmLyricKey='',fmActive=-1,fmLyricsLoading=false,fmLyricRAF=0,fmLyricWords=[];
function updateFmPlaybackLyrics(){
  if(document.hidden||overlayKind==='nowPlaying')return;
  const host=fmLyricHost();if(!host||!player.queue[player.index])return;
  if(!fmLyricRAF)fmLyricRAF=scheduleFullLyricFrame(player.playing&&!player.loading,()=>{fmLyricRAF=0;updateFmPlaybackLyrics();});
  renderFmLyrics(host);
  paintFmLyrics(host);
}
function renderFmLyrics(host){
  const key=`${lyricID}|${lyrics.length}|${fmLyricsLoading}`;
  if(key===fmLyricKey)return;
  fmLyricKey=key;
  host.innerHTML=fmLyricsLoading&&!lyrics.length?'':lyricLinesHTML();
  fmActive=-1;fmLyricWords=[];
  if(lyrics.length&&fmMotion())host.animate([{opacity:.65},{opacity:1}],{duration:220,easing:'ease-out'});
}
function paintFmLyrics(host){
  if(!lyrics.length)return;
  const pos=fullLyricPosition(),next=Math.max(0,currentLyric(lyrics,pos)),row=host.children[next];
  if(next!==fmActive){
    const first=fmActive<0;
    host.children[fmActive]?.classList.remove('active');
    fmActive=next;fmLyricWords=row?[...row.querySelectorAll('.lyric-word')]:[];
    if(row){
      row.classList.add('active');
      const hr=host.getBoundingClientRect(),ar=row.getBoundingClientRect();
      host.scrollTo({top:host.scrollTop+(ar.top+ar.height/2)-(hr.top+hr.height/2),behavior:first||!fmMotion()?'instant':'smooth'});
    }
  }
  paintLyricWords(row,pos,fmLyricWords);
}
function openSleep(){
  const opts=[[0,'关闭定时'],[15,'15 分钟后暂停'],[30,'30 分钟后暂停'],[45,'45 分钟后暂停'],[60,'60 分钟后暂停'],[90,'90 分钟后暂停']];
  const current=Math.max(0,Math.ceil(((player.sleepAt||0)-Date.now())/60000));
  const rows=opts.map(([mins,label])=>button(`<span>${label}</span>${mins===0&&!(player.sleepAt>0)?icon('tick'):''}`,async()=>{await control('sleep',{value:mins});player.sleepAt=mins?Date.now()+mins*60000:0;closePlayPanel();toast(mins?`${mins} 分钟后暂停`:'已关闭定时');},`list-row${mins===0&&!(player.sleepAt>0)?' accent':''}`)).join('');
  openPlayPanel('sleep','睡眠定时',`<div class="group">${rows}</div><p class="group-note">到点后自动暂停播放，不会退出应用。</p>`);
}
function openDlnaOutput(){
  let state={devices:[],connectedId:'',connectedName:'',scanning:true,message:''};
  const renderPanel=()=>{
    const isLocal=!state.connectedId;
    const devRows=state.devices.length
      ? state.devices.map(d=>{
          const on=state.connectedId===d.id;
          return `<div class="list-row dlna-dev-row${on?' active':''}" role="button" tabindex="0" data-dlna-id="${e(d.id)}"><span class="list-label"><strong>${e(d.name)}</strong><small>${e(d.host)}</small></span>${on?'<span class="row-value accent">✓</span>':''}${d.manual?`<button type="button" class="dlna-del" data-dlna-del="${e(d.id)}" aria-label="移除">✕</button>`:''}</div>`;
        }).join('')
      : `<div class="list-row"><span class="list-label"><small>${state.scanning?'正在搜索局域网内的 DLNA 音箱…':'未发现 DLNA 音箱，可刷新或下方手动添加 IP'}</small></span></div>`;
    const html=`<div class="group"><div class="list-row${isLocal?' active':''}" role="button" tabindex="0" id="dlna-local-btn"><span class="list-label"><strong>系统输出 / 本机音频</strong><small>本机扬声器、蓝牙或系统输出设备</small></span>${isLocal?'<span class="row-value accent">✓</span>':''}</div></div>`
      +`<div class="dlna-head"><span>DLNA</span><button type="button" id="dlna-refresh-btn" class="accent">${state.scanning?'搜索中…':'刷新'}</button></div>`
      +`<div class="group">${devRows}</div>`
      +(state.message?`<p class="group-note accent">${e(state.message)}</p>`:'')
      +`<p class="group-note">小爱音箱需先在小爱音箱 App 里打开「DLNA 音乐播放」，并与手机同一 Wi-Fi。投送期间手机静音续播，歌词与进度照常；再点一次已连接的音箱可切回本机。</p>`
      +`<div class="dlna-head"><span>手动添加</span></div>`
      +`<div class="group dlna-manual-row"><input id="dlna-ip-input" type="text" placeholder="音箱 IP，例如 192.168.1.108" autocomplete="off"><button type="button" id="dlna-add-btn" class="accent">添加</button></div>`;
    openPlayPanel('dlna','音频输出',html,panel=>{
      const localBtn=panel.querySelector('#dlna-local-btn');
      if(localBtn)localBtn.onclick=async()=>{
        if(state.connectedId){state=await native('dlnaDisconnect').catch(()=>state);renderPanel();}
      };
      const refBtn=panel.querySelector('#dlna-refresh-btn');
      if(refBtn)refBtn.onclick=async()=>{
        if(state.scanning)return;
        state.scanning=true;state.message='';renderPanel();
        state=await native('dlnaScan').catch(()=>({...state,scanning:false}));
        renderPanel();
      };
      panel.querySelectorAll('[data-dlna-id]').forEach(row=>{
        row.onclick=async ev=>{
          if(ev.target.closest('[data-dlna-del]'))return;
          const id=row.getAttribute('data-dlna-id');
          state=await native('dlnaConnect',{id}).catch(()=>state);
          renderPanel();
        };
      });
      panel.querySelectorAll('[data-dlna-del]').forEach(btn=>{
        btn.onclick=async ev=>{
          ev.stopPropagation();
          const id=btn.getAttribute('data-dlna-del');
          state=await native('dlnaRemoveManual',{id}).catch(()=>state);
          renderPanel();
        };
      });
      const ipInput=panel.querySelector('#dlna-ip-input');
      const addBtn=panel.querySelector('#dlna-add-btn');
      const doAdd=async()=>{
        const ip=(ipInput?.value||'').trim();
        if(!ip)return;
        addBtn.disabled=true;addBtn.textContent='探测中…';
        state=await native('dlnaAddManual',{ip}).catch(()=>state);
        renderPanel();
      };
      if(addBtn)addBtn.onclick=doAdd;
      if(ipInput)ipInput.addEventListener('keydown',ev=>{if(ev.key==='Enter')doAdd();});
    });
  };
  renderPanel();
  native('dlnaState').then(s=>{if(s){state={...state,...s,scanning:true};renderPanel();}return native('dlnaScan');}).then(s=>{if(s){state=s;renderPanel();}}).catch(()=>{state.scanning=false;renderPanel();});
}
let lyricScrubHideTimer=0;
function formatLyricMmSs(sec){
  const n=Math.max(0,Math.floor(Number(sec)||0));
  return String(Math.floor(n/60)).padStart(2,'0')+':'+String(n%60).padStart(2,'0');
}
function hideLyricScrubGuide(){
  const g=document.getElementById('lyric-scrub-guide');
  if(g)g.remove();
  clearTimeout(lyricScrubHideTimer);
}
function updateLyricScrubGuide(page){
  if(prefs.showLyricsTimeLine!==true||!page||!page.classList.contains('lyrics-mode')){hideLyricScrubGuide();return;}
  if(Date.now()-(window.__lyricScrollAt||0)<240)return;
  const rows=page.querySelectorAll('.lyric-line[data-line]');
  if(!rows.length){hideLyricScrubGuide();return;}
  const rect=page.getBoundingClientRect();
  const isAm=!!page.closest('.np-apple-music');
  const targetY=rect.top+(isAm?rect.height*.36:rect.height/2);
  let bestIdx=-1,bestDist=1e9;
  for(const r of rows){
    const rr=r.getBoundingClientRect();
    const d=Math.abs((rr.top+rr.height/2)-targetY);
    if(d<bestDist){bestDist=d;bestIdx=Number(r.dataset.line);}
  }
  const line=lyrics&&lyrics[bestIdx];
  if(!line||typeof line.time!=='number')return;
  const host=page.closest('.now-playing')||page.parentElement;
  if(!host)return;
  let guide=document.getElementById('lyric-scrub-guide');
  if(!guide){
    guide=document.createElement('div');
    guide.id='lyric-scrub-guide';
    guide.className='lyric-scrub-guide';
    guide.innerHTML='<button type="button" class="lsg-play" aria-label="跳转播放">▶</button><i class="lsg-line"></i><span class="lsg-time"></span>';
    host.appendChild(guide);
  }
  const hostRect=host.getBoundingClientRect();
  guide.style.top=Math.max(40,Math.round(targetY-hostRect.top-16))+'px';
  guide.querySelector('.lsg-time').textContent=formatLyricMmSs(line.time);
  const playBtn=guide.querySelector('.lsg-play');
  playBtn.onclick=ev=>{
    ev.stopPropagation();
    control('seek',{value:line.time});
    if(!player.playing)control('toggle');
    hideLyricScrubGuide();
  };
  clearTimeout(lyricScrubHideTimer);
  lyricScrubHideTimer=setTimeout(hideLyricScrubGuide,2400);
}
document.addEventListener('scroll',ev=>{
  const t=ev.target;
  if(t&&t.classList&&t.classList.contains('lyrics-mode')){
    updateLyricScrubGuide(t);
  }
},true);
function customSourceRequestedTier(token){
  const key=String(token||'').toLowerCase();
  return CS_TOKEN_ORDER.includes(key)?customSourceTokenToQuality(key):'';
}
function customSourceMenuCandidates(found){
  const unique=new Map();
  for(const candidate of found){
    const actual=actualQualityName(candidate?.quality);
    if(!candidate?.platform||!actual)continue;
    // Coalesce aliases within the requested tier, not between tiers with the same return.
    const tier=customSourceRequestedTier(candidate.token)||(candidate.quality==='higher'?'exhigh':candidate.quality);
    const key=JSON.stringify([candidate.sourceID||candidate.sourceName,candidate.platform,tier]);
    const previous=unique.get(key);
    const label=actualQualityName(tier);
    if(!previous||(previous.previous&&!candidate.previous)||
      (!!previous.previous===!!candidate.previous&&actual===label&&actualQualityName(previous.quality)!==label))unique.set(key,candidate);
  }
  return [...unique.values()];
}
const customQualityMenuStorage='customQualityMenu.v2';
const customQualityMenuPending=new Map();
let customQualityMenuEntries,customQualityMenuRevision=0;
function customQualityMenuCache(){
  if(!customQualityMenuEntries){
    const entries=read(customQualityMenuStorage,[]);
    customQualityMenuEntries=new Map(Array.isArray(entries)?entries.filter(x=>Array.isArray(x)&&x.length===2):[]);
  }
  return customQualityMenuEntries;
}
function invalidateCustomQualityMenuCache(){
  customQualityMenuRevision++;
  customQualityMenuCache().clear();
  customQualityMenuPending.clear();
  try{localStorage.removeItem(customQualityMenuStorage);}catch{}
}
function customQualityTrackKey(track){
  return track?JSON.stringify([track.platform||(track.mid?'qq':'netease'),String(track.id)]):'';
}
function customQualityMenuKey(track){
  return JSON.stringify([currentSectionAccountKey(),customQualityTrackKey(track),
    customSourcesList.filter(s=>s.isEnabled).map(s=>[s.id,s.version])]);
}
function refreshCustomQualityMenu(track,key){
  if(customQualityMenuPending.has(key))return customQualityMenuPending.get(key);
  const revision=customQualityMenuRevision;
  const isCurrent=()=>revision===customQualityMenuRevision&&customQualityMenuKey(track)===key;
  const scan={rows:[],listeners:new Set()};
  scan.promise=native('customSourceAvailableQualities',{track},row=>{
    if(!isCurrent())return;
    scan.rows=customSourceMenuCandidates([...scan.rows,row]);
    for(const notify of scan.listeners)notify(scan.rows);
  }).then(found=>{
    // 扫描结果整行落缓存：byteCount/format 也要留下，否则扫完重新渲染就退回没有大小。
    const rows=Array.isArray(found)?customSourceMenuCandidates(found):[];
    if(!isCurrent())return null;
    const entries=customQualityMenuCache();
    entries.delete(key);
    entries.set(key,{rows,updatedAt:Date.now()});
    while(entries.size>200)entries.delete(entries.keys().next().value);
    try{localStorage.setItem(customQualityMenuStorage,JSON.stringify([...entries]));}catch{}
    return rows;
  }).catch(()=>null).finally(()=>{
    if(customQualityMenuPending.get(key)===scan)customQualityMenuPending.delete(key);
  });
  customQualityMenuPending.set(key,scan);
  return scan;
}
let qualityQueryGeneration=0;
function showQualityPanel(html,note='',busy=false){
  return openPlayPanel('quality','音质',html,panel=>{
    const status=panel.querySelector('.quality-status');
    status.hidden=!note;
    status.classList.toggle('is-loading',busy);
    const label=status.lastElementChild;
    if(label.textContent!==note)label.textContent=note;
  });
}
async function openQualityMenu(){
  const request=++qualityQueryGeneration;
  const current=player.queue[player.index];
  if(!current)return;
  const currentKey=customQualityTrackKey(current);
  if(!customSourcesList.length&&((player.borrowed&&player.platform&&!PLATFORM_IDS.includes(player.platform))||playbackSourcesState.mode==='custom')){
    await loadCustomSources().catch(()=>{});
  }
  if(request!==qualityQueryGeneration||overlayKind!=='nowPlaying'||customQualityTrackKey(player.queue[player.index])!==currentKey)return;
  const ctx=activeQualityContext();
  let options=playbackSourcesState.mode==='accounts'?settingsQualityContext().options:ctx.options;
  if(ctx.platform==='custom'||(playbackSourcesState.mode==='custom'&&!isPlayingDownloadedLocal())){
    const key=customQualityMenuKey(current);
    const revision=customQualityMenuRevision;
    const cached=customQualityMenuCache().get(key);
    const previous=Array.isArray(cached?.rows)?cached.rows:[];
    // 面板只在没有记录时扫一次：一次扫描就是一轮全平台全档位的脚本请求，重复扫会打满音源的分钟配额。
    // cache key 里带了账号、曲目和已启用音源的版本，换一样就自然失效。
    // 上次扫到空结果时留 60 秒冷却，失败后连点面板不会连环重试。
    const age=Date.now()-(cached?.updatedAt??0);
    const needsRefresh=!previous.length&&(!cached||age<0||age>=60_000);
    const stillOpen=()=>request===qualityQueryGeneration&&playPanelKind==='quality'
      &&revision===customQualityMenuRevision&&customQualityMenuKey(player.queue[player.index])===key;
    const names={wy:'网易云音乐',tx:'QQ 音乐',kg:'酷狗音乐',kw:'酷我音乐',mg:'咪咕音乐',qs:'汽水音乐',qsvip:'汽水音乐'};
    const actual=actualQualityName(effectivePlayerQuality());
    const actualPlatform=names[player.sourcePlatform];
    const currentSound=!player.loading&&!isPlayingDownloadedLocal()&&actual&&actualPlatform
      ?`<div class="quality-current">当前播放：${e(actualPlatform)} • ${e(actual)}</div>`:'';
    // 音源自己失败（多见于 API Key 当日请求配额用尽）时列表只是“少几档”，把原因直接标出来。
    const sourceProblems=customSourcesList.filter(source=>source.isEnabled&&source.latencyError)
      .map(source=>`<div class="quality-warn"><strong>${e(source.name)}：检测失败</strong><span>${e(source.latencyError)}</span></div>`).join('');
    const show=(rows,note='',busy=false)=>{
      const previousBody=playPanelKind==='quality'?document.querySelector('#np-float .pp-body'):null;
      const scrollTop=previousBody?.scrollTop;
      if(previousBody)for(const item of previousBody.querySelectorAll('[data-call]'))callbacks.delete(item.dataset.call);
      const fmtKbps=k=>{const n=Number(k);if(!(n>0))return '';return (n>=100||Math.abs(n-Math.round(n))<0.05?Math.round(n):n.toFixed(1))+' kbps';};
      const durationMs=Number(player.duration)||Number(current?.duration)||Number(current?.dt)||0;
      const body=rows.map(candidate=>{
        const actual=actualQualityName(candidate.quality);
        const label=actualQualityName(customSourceRequestedTier(candidate.token))||actual;
        const kbps=Number(candidate.bitrateKbps)>0?Number(candidate.bitrateKbps):(Number(candidate.byteCount)>0&&durationMs>10_000?(Number(candidate.byteCount)*8)/durationMs:0);
        const detail=[candidate.format,fmtKbps(kbps),fmtBytes(candidate.byteCount),candidate.previous?'上次验证':''].filter(Boolean).join(' · ');
        const provider=candidate.sourceName||'';
        const title=(names[candidate.platform]||candidate.platform)+' • '+label;
        return button(`<span class="list-label"><strong>${e(title)}</strong>${provider?`<small class="quality-provider" title="${e(provider)}">${e(provider)}</small>`:''}${detail?`<small class="quality-proof">${e(detail)}</small>`:''}</span>`,async()=>{
          if(!stillOpen())return;
          const prevSelection=activeCustomSelection,sourceDeck=player.deck;
          activeCustomSelection={trackKey:customQualityTrackKey(current),platform:candidate.platform,quality:customSourceRequestedTier(candidate.token)||candidate.quality};
          try{
            await native('customSourceSelect',{track:current,candidate});
          }catch(err){
            if(player.deck===sourceDeck)activeCustomSelection=prevSelection;
            throw err;
          }
          if(stillOpen())closePlayPanel();
        },'quality-row',[title,provider,detail].filter(Boolean).join('，'));
      }).join('');
      const panel=showQualityPanel(`<div class="quality-source">${e(ctx.header)}${currentSound}</div>${body?`<div class="quality-list">${body}</div>`:''}${sourceProblems}`,
        note||(rows.length?`${rows.length} 个可用音质`:''),busy);
      if(scrollTop)panel.querySelector('.pp-body').scrollTop=scrollTop;
    };
    show(previous,needsRefresh?(previous.length?'正在更新音质…':'正在查询可用音质…'):'',needsRefresh);
    if(needsRefresh){
      const scan=refreshCustomQualityMenu(current,key);
      const update=fresh=>{
        if(stillOpen()&&fresh.length)show(customSourceMenuCandidates([...fresh,...previous.map(row=>({...row,previous:true}))]),'正在更新音质…',true);
      };
      scan.listeners.add(update);
      try {
        update(scan.rows);
        const rows=await scan.promise;
        const visible=rows||(scan.rows.length?customSourceMenuCandidates([...scan.rows,...previous.map(row=>({...row,previous:true}))]):previous);
        if(stillOpen())show(visible,rows?.some(item=>!item.previous)?'':scan.rows.length?'查询未完成，已显示验证结果。':visible.length?'未能更新，显示上次验证结果。':'未查询到可用音质，请检查音源或稍后重试。');
      } finally { scan.listeners.delete(update); }
    }
    return;
  }
  const cur=player.quality==='higher'?'exhigh':player.quality;
  const body=options.map(([value,label])=>button(`${label}${value===cur?'<span class="tick">✓</span>':''}`,async()=>{
    const at=player.position||0;
    closePlayPanel();
    updateNowPlaying(true);
    await control('reload',{value:at,force:true,quality:value});
    setTimeout(()=>render(),160);
  },'quality-row',label)).join('');
  showQualityPanel(`<div class="quality-source">${e(ctx.header)}</div>${body?`<div class="quality-list">${body}</div>`:''}`,
    body?'':'未查询到可用音质，请检查音源或稍后重试。');
}

function openQueue(){const panel=openPlayPanel('queue','播放列表',`<div class="track-list">${mapPlaybackQueue((t,i)=>`<div data-queue-index="${i}" class="track-row ${i===player.index?'current':''}">${button(`${cover(t.cover,'track-cover')}<span class="track-info"><strong>${e(t.name)}</strong><small>${e(t.artist)}</small></span>`,()=>{if(!player.fm&&!player.styleRadio)play(player.queue,i);else if(i!==player.index)control('radioJump',{value:i});closePlayPanel();},'track-main',`播放 ${t.name}`)}${i!==player.index?round('close',async()=>{await control('remove',{value:i});if(player.fm||player.styleRadio)return;player.queue.splice(i,1);if(i<player.index)player.index--;openQueue();},'从队列移除'):icon('music')}</div>`).join('')}</div>`);
  const head=panel.querySelector('.pp-head');
  head.querySelector('.queue-source')?.remove();
  head.querySelector('strong').insertAdjacentHTML('afterend',queueSourceButton());
  // 「N 首歌曲 + 播放模式」挂在面板头部下方、滚动区之外：跟面板同一块磨砂玻璃，
  // 既不随列表滚走，也不会像贴条一样另起一层底色。
  let tools=panel.querySelector('.pp-tools');
  if(!tools){tools=document.createElement('div');tools.className='pp-tools';panel.querySelector('.pp-head').insertAdjacentElement('afterend',tools);}
  tools.innerHTML=`<span>${player.queue.length} 首歌曲</span>${button(icon(playModeIcon(player.mode))+playModeLabel(player.mode),openPlayModePicker,'accent mode-chip','选择播放模式')}`;
  if(!panel.querySelector('.queue-locate'))panel.querySelector('.queue-panel').insertAdjacentHTML('beforeend',round('locate',()=>locateQueueTrack(true),'定位当前歌曲','playlist-action accent queue-locate'));
  requestAnimationFrame(()=>locateQueueTrack(false));
}
function locateQueueTrack(animate){
  const body=document.querySelector('#np-float .queue-panel .pp-body');
  const cur=body?.querySelector(`[data-queue-index="${player.index}"]`);
  if(!cur)return;
  const r=cur.getBoundingClientRect(),b=body.getBoundingClientRect();
  body.scrollTo({top:body.scrollTop+(r.top+r.height/2)-(b.top+b.height/2),behavior:animate&&!matchMedia('(prefers-reduced-motion: reduce)').matches?'smooth':'instant'});
}
// 原生电台直接给队列放官方曲目（QQ 的 al.picUrl、汽水的 coverUrl 等），补齐 WebView 的显示字段，不丢来源 ID。
function playbackPresentation(state){
  if(!state.fm||!Array.isArray(state.queue))return state;
  // Only bridge the empty loading snapshot. Native playback owns the actual queue.
  if((state.deck==null||state.deck===player.deck)&&state.radioPlatform==='qishui'&&state.loading&&!state.error&&!state.queue.length&&player.queue[player.index]){
    return {...state,queue:[player.queue[player.index]],index:0,position:player.position,duration:player.duration};
  }
  return {...state,queue:state.queue.map((raw,i)=>i===state.index&&!state.radioInserted?{...raw,...track(raw),platform:raw.platform||state.radioPlatform}:raw)};
}
// Periodic state may omit an unchanged queue. Older native builds always send it.
function completePlaybackSnapshot(snapshot){
  if(Array.isArray(snapshot.queue))return snapshot;
  if(snapshot.deck!=null&&snapshot.deck!==player.deck)return null;
  if(snapshot.queueRevision==null||snapshot.queueRevision!==player.queueRevision||
     snapshot.fm||snapshot.styleRadio||snapshot.index!==player.index)return null;
  return {...snapshot,queue:player.queue};
}
window.addEventListener('playback',({detail})=>{
  const s=completePlaybackSnapshot(detail);
  if(!s){
    // A reload can detach the listener between a full snapshot and the next tick.
    void native('refreshPlaybackSnapshot').catch(()=>{});
    return;
  }
  const changedDeck=s.deck!=null&&s.deck!==player.deck,changedLayout=!!s.dual!==!!player.dual;
  if(changedDeck||changedLayout){playbackRequestUntil=0;pauseRequested=false;chromeKey='';activeCustomSelection=null;}
  if(changedDeck){lyricLoadRequest++;lyricID=0;activeLine=-1;lyrics=[];translations=[];romaji=[];}
  const orderChanged=Array.isArray(detail.shuffleOrder)&&JSON.stringify(detail.shuffleOrder)!==JSON.stringify(player.shuffleOrder||[]);
  PlaybackLive=s.live!==false;const previousMode=player.mode,previousCount=player.queue.length,previous=player.queue[player.index],wasPlatform=player.platform,wasBorrowed=player.borrowed,wasPlaying=player.playing,wasWanted=transportPlaying(),wasFM=player.fm,wasStyleRadio=player.styleRadio,wasLoading=player.loading,previousRadioPlatform=player.radioPlatform,previousRadioScene=player.radioScene;player={...player,...playbackPresentation(s)};lyricSync=Date.now();const t=player.queue[player.index];
  applyCarFavorite(detail.carFavorite,t);
  observeCarRecovery(t,previous,wasPlaying);
  syncCarLyrics();
  if(coverFlowController?.root.isConnected)coverFlowController.syncPlayback(player);
  else if(coverFlowController){coverFlowController.destroy();coverFlowController=null;}
  if(player.fm||player.styleRadio||!player.queue.length)queueOrigins.delete(player.deck??0);
  // waiting/stalled 时原生会报告 playing=false；只有用户暂停、停止或出错才撤销播放意图。
  const requestPending=Date.now()<playbackRequestUntil;
  let reassertPause=false;
  if(pauseRequested){
    // 缓冲期间用户按下暂停：原生可能还没接受 playWhenReady=false，意图不被迟到的 playing=true 覆盖。
    player.wantsPlaying=false;
    if(player.error)pauseRequested=false;
    else if(!player.playing&&!player.loading)pauseRequested=false;
    else if(player.playing&&Date.now()-lastPauseSentAt>=280){lastPauseSentAt=Date.now();reassertPause=true;}
  }else if(!requestPending){
    if(player.error){player.wantsPlaying=false;playbackRequestUntil=0;}
    else if(player.playing){player.wantsPlaying=true;playbackRequestUntil=0;}
    else if(!player.loading){player.wantsPlaying=false;playbackRequestUntil=0;}
    else if(player.wantsPlaying==null)player.wantsPlaying=true;
  }else if((player.wantsPlaying&&player.playing)||(!player.wantsPlaying&&!player.playing&&!player.loading)){
    playbackRequestUntil=0;
  }
  if(reassertPause)Promise.resolve(native('control',{action:'pause'})).catch(()=>{});
  if(player.dual)player.wantsPlaying=!!player.deckPlaying;
  const intentChanged=wasWanted!==transportPlaying();
  if(customQualityTrackKey(t)!==customQualityTrackKey(previous)||isPlayingDownloadedLocal())activeCustomSelection=null;
  const trackChanged=changedDeck||t?.id!==previous?.id||((wasFM||player.fm)&&t?.platform!==previous?.platform);const chromeChanged=changedLayout||trackChanged||wasPlaying!==player.playing||wasFM!==player.fm||wasStyleRadio!==player.styleRadio||intentChanged;
  if(customQualityTrackKey(t)!==customQualityTrackKey(previous)&&playPanelKind==='quality'){if(t)void openQualityMenu();else closePlayPanel();}
  if(overlayKind==='settings'&&playbackSourcesState.mode==='accounts'&&(wasPlatform!==player.platform||wasBorrowed!==player.borrowed))refreshSettings();
  if(trackChanged&&t){lastTrackID=t.id;if(changedDeck||!player.playing){lastCountedTrackID=t.id;}if(!changedDeck){const rk=scopedRecentsKey();const snapshotTrack=t;setTimeout(()=>{const recent=[snapshotTrack,...read(rk,[]).filter(x=>x.id!==snapshotTrack.id)].slice(0,200);write(rk,recent);syncCarLibrary(false);},250);}loadLyrics(t.id);loadChorus(t);if(overlayKind==='nowPlaying'){syncNowPlayingTrack(t,!!(wasFM||wasStyleRadio));}document.querySelectorAll('[data-track-id].current').forEach(n=>n.classList.remove('current'));document.querySelectorAll(`[data-track-id="${CSS.escape(String(t.id))}"]`).forEach(n=>n.classList.add('current'));}
  if(overlayKind==='nowPlaying'&&(wasWanted!==transportPlaying()||(transportPlaying()&&document.querySelector('.now-playing.np-motion-active .np-motion-video')?.paused)))applyMotionCoverPlayback();
  if(t&&player.playing&&t.id!==lastCountedTrackID){
    lastCountedTrackID=t.id;
    const pk=scopedPlayCountsKey(),snapshotTrack=t,now=Date.now();
    if(isExtraMode()&&canReportRecent(snapshotTrack.platform||snapshotTrack.source))void native('extraRecordRecent',{track:snapshotTrack}).catch(()=>{});
    setTimeout(()=>{
      const counts=read(pk,{}),prev=counts[snapshotTrack.id],prevTs=Array.isArray(prev?.ts)?prev.ts:[],lastStamp=prevTs.length?prevTs[prevTs.length-1]:0;
      if(!lastStamp||now-lastStamp>=15000){
        const ts=[...prevTs,now].slice(-200);
        counts[snapshotTrack.id]={track:snapshotTrack,count:ts.length,lastAt:now,ts};
        write(pk,counts);
      }
    },250);
  }
  if(!trackChanged&&t&&wasFM!==player.fm)loadLyrics(t.id,true);
  if(playPanelKind==='queue'&&(wasFM||player.fm||wasStyleRadio||player.styleRadio)&&(trackChanged||previousCount!==player.queue.length||wasFM!==player.fm||wasStyleRadio!==player.styleRadio))openQueue();
  if(previousMode!==player.mode||wasFM!==player.fm){syncCollectionShuffle();refreshModeButtons(player.mode);}
  if(orderChanged){
    if(playPanelKind==='queue')openQueue();
    if(amPanel==='queue')renderAmQueue();
  }
  if(trackChanged)updatePlaylistLocator();
  if(player.radioPlatform!==previousRadioPlatform||player.radioScene!==previousRadioScene||wasLoading!==player.loading||wasPlaying!==player.playing){
    for(const indicator of document.querySelectorAll('.qs-mode-state')){
      const {active,pending,ind}=qishuiModeIndicator(indicator.dataset.mode),tile=indicator.closest('button');
      tile.classList.toggle('active',active);
      tile.classList.toggle('pending',pending);
      if(indicator.innerHTML!==ind)indicator.innerHTML=ind;
    }
  }
  if((trackChanged||wasPlaying!==player.playing||intentChanged||wasFM!==player.fm)&&route.kind==='fm')syncFmPage();
  if(trackChanged)refreshAmbient();
  if(changedDeck&&!t){
    document.querySelectorAll('[data-track-id].current').forEach(n=>n.classList.remove('current'));
    if(overlayKind==='nowPlaying')closeOverlay(true);
  }
  if(!chromeChanged&&player.dual&&player.peer&&route.kind!=='chat')renderDualDock($('#chrome'),navigationTabs(prefs,isExtraMode()?'探索':'精选'));
  if(chromeChanged){renderChrome();if(overlayKind==='nowPlaying'){document.querySelectorAll('.np-controls .play-main,.np-land-controls .play-main').forEach(b=>{b.innerHTML=icon(transportPlaying()?'pause':'play');if(b.dataset.transport)b.setAttribute('aria-label',player.playing?'暂停':'播放');});$('.np-cover')?.classList.toggle('paused',!player.playing);$('.np-am-art-btn')?.classList.toggle('paused',!player.playing);if(prefs.appleMusicPlayer){applyAmControlsCollapse();if(wasPlaying!==player.playing||wasFM!==player.fm||(landscapePlayer.matches&&intentChanged))registerAmControlsActivity();else if(trackChanged)restartAmControlsIdleTimer();}else{registerTransportActivity();}}}
  if(player.error&&player.error!==window.lastPlaybackError){toast(player.error);window.lastPlaybackError=player.error;}if(!player.error)window.lastPlaybackError='';
  updateNowPlaying(trackChanged&&!showLyric);
  updateMiniPlayerProgress(trackChanged);
  if(!fmLyricRAF||!player.playing||player.loading)updateFmPlaybackLyrics();
  if(lyricsBar)updateLyricBar();
});
document.addEventListener('visibilitychange',updateFmPlaybackLyrics);
window.addEventListener('native-error',ev=>toast(ev.detail));
document.addEventListener('submit',ev=>{if(ev.target&&ev.target.id==='chat-form'){ev.preventDefault();sendChat();}},true);
document.addEventListener('click',ev=>{
  if(!prefs.touchFeedback||!ev.isTrusted||!ev.target.closest('button:enabled,input.toggle:enabled,[role="button"],[data-call]'))return;
  void native('touchFeedback').catch(()=>{});
},true);
document.addEventListener('click',ev=>{if(swallowLongPress())return;const button=ev.target.closest('[data-call]');if(!button||button.disabled)return;lastClickedCard=button.closest('.extra-discovery-card,.card')||button.closest('.list-row')?.querySelector('.playlist-thumb,.list-icon')||null;const fn=callbacks.get(button.dataset.call);if(fn)Promise.resolve().then(()=>fn(ev)).catch(errorToast);});
// Touch and mouse use the same handle; the list only changes after a valid drop.
let reorderDrag=null;
function playlistReorderFrame(){
  const drag=reorderDrag;if(!drag)return;
  if(!drag.row.isConnected){endPlaylistDrag(false);return;}
  const rect=drag.scroller.getBoundingClientRect(),edge=45;
  const y=drag.y,step=y<rect.top+edge?-8:y>rect.bottom-edge?8:0;
  if(drag.moved&&step)drag.scroller.scrollTop+=step;
  const hit=document.elementFromPoint(drag.x,y)?.closest('.playlist-track');
  const target=hit&&hit!==drag.row&&hit.closest('.playlist-tracks')===drag.row.closest('.playlist-tracks')?hit:null;
  drag.target?.removeAttribute('data-reorder-side');
  drag.target=target;
  if(target&&drag.moved){
    const box=target.getBoundingClientRect();
    drag.after=y>=box.top+box.height/2;
    target.dataset.reorderSide=drag.after?'after':'before';
  }
  drag.frame=requestAnimationFrame(playlistReorderFrame);
}
function endPlaylistDrag(commit){
  const drag=reorderDrag;if(!drag)return;
  reorderDrag=null;cancelAnimationFrame(drag.frame);
  drag.target?.removeAttribute('data-reorder-side');
  drag.row.classList.remove('reordering');
  if(commit&&drag.moved&&drag.target?.isConnected&&drag.row.isConnected)
    commitPlaylistMove(drag.row.dataset.trackId,drag.target.dataset.trackId,drag.after,drag.playlistID);
}
document.addEventListener('pointerdown',event=>{
  const handle=event.target.closest('.playlist-reorder');
  if(!handle||event.button!==0||!selecting||route.kind!=='playlist'||reorderDrag)return;
  const row=handle.closest('.playlist-track'),column=row.closest('.collection-list,.playlist-col'),page=$('#page');
  const scroller=column&&getComputedStyle(column).overflowY==='auto'?column:page;
  reorderDrag={row,scroller,pointer:event.pointerId,x:event.clientX,y:event.clientY,startY:event.clientY,playlistID:route.id};
  handle.setPointerCapture(event.pointerId);
  row.classList.add('reordering');
  playlistReorderFrame();
});
document.addEventListener('pointermove',event=>{
  if(reorderDrag?.pointer!==event.pointerId)return;
  reorderDrag.x=event.clientX;reorderDrag.y=event.clientY;
  if(Math.abs(event.clientY-reorderDrag.startY)>4)reorderDrag.moved=true;
});
document.addEventListener('pointerup',event=>{
  if(reorderDrag?.pointer!==event.pointerId)return;
  cancelAnimationFrame(reorderDrag.frame);
  reorderDrag.x=event.clientX;reorderDrag.y=event.clientY;
  playlistReorderFrame();
  endPlaylistDrag(true);
});
document.addEventListener('lostpointercapture',event=>{if(reorderDrag?.pointer===event.pointerId)endPlaylistDrag(false);});
document.addEventListener('keydown',event=>{
  const handle=event.target.closest('.playlist-reorder');
  if(!handle||!['ArrowUp','ArrowDown'].includes(event.key))return;
  event.preventDefault();
  const row=handle.closest('.playlist-track'),visible=[...row.closest('.playlist-tracks').querySelectorAll('.playlist-track:not([hidden])')],
    down=event.key==='ArrowDown',other=visible[visible.indexOf(row)+(down?1:-1)],id=row.dataset.trackId;
  if(other&&commitPlaylistMove(id,other.dataset.trackId,down))
    $(`.playlist-track[data-track-id="${CSS.escape(String(id))}"] .playlist-reorder`)?.focus({preventScroll:true});
});
let localHoldTimer=0;
function cancelLocalHold(){clearTimeout(localHoldTimer);localHoldTimer=0;}
document.addEventListener('pointerdown',ev=>{
  cancelLocalHold();
  // 部分 WebView 不派发 contextmenu，复用同一入口并避开拖动、排序和多选。
  const song=ev.target.closest('button.card.song,button.extra-song-row,.playlist-track[data-entry-key]');
  if(song&&ev.isPrimary&&ev.button===0&&!selecting&&!ev.target.closest('.playlist-reorder')){
    localHoldTimer=setTimeout(()=>{
      if(song.isConnected&&!pressMoved)song.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true}));
    },480);
    return;
  }
  const all=ev.target.closest('.playlist-play');
  if(player.dual&&all&&ev.button===0&&listTracks.length){
    localHoldTimer=setTimeout(()=>{
      if(!all.isConnected||pressMoved)return;
      pressMoved=true;
      menu('播放歌单',playlistDeckActions(listTracks),all);
    },480);
    return;
  }
  const row=ev.target.closest('[data-local-id]');
  if(!row||ev.button!==0||ev.target.closest('.local-playlist-move'))return;
  localHoldTimer=setTimeout(()=>{
    if(!row.isConnected||pressMoved)return;
    pressMoved=true;
    openLocalPlaylistActions({id:row.dataset.localId});
  },500);
},true);
for(const type of ['pointerup','pointercancel','scroll'])document.addEventListener(type,cancelLocalHold,true);
document.addEventListener('contextmenu',ev=>{
  if(ev.target.closest('[data-local-id]')||(player.dual&&ev.target.closest('.playlist-play'))){ev.preventDefault();return;}
  const song=ev.target.closest('button.card.song,button.extra-song-row');
  const row=ev.target.closest('.playlist-track');
  if(!song&&!row)return;
  ev.preventDefault();
  cancelLocalHold();
  if(ev.target.closest('.playlist-reorder')||document.querySelector('#pop-layer .context-menu'))return;
  pressMoved=true;
  if(song){
    callbacks.get(song.dataset.call)?.(ev);
    return;
  }
  const key=row.dataset.entryKey;
  const index=listTracks.findIndex(t=>key?localTrackKey(t)===key:String(t.id)===String(row.dataset.trackId));
  if(index>=0)trackMenu(listTracks[index],index,()=>play(listTracks,index));
});
document.addEventListener('change',ev=>{const el=ev.target.closest('[data-change]');if(!el)return;const fn=callbacks.get(el.dataset.change);if(fn)Promise.resolve().then(()=>fn(ev)).catch(errorToast);});
window.addEventListener('android-back',()=>{
  const accounts=$('#quick-account-popover');
  if(accounts){accounts.remove();return;}
  if($('#chrome').classList.contains('rail-open')){expandRail(false);return;}
  const pop=$('#pop-layer');if(pop&&pop.children.length){closePopover();return;}
  if(playPanelKind){closePlayPanel();return;}
  if(overlayKind==='settings'&&settingsCategory){showSettingsCategory('');return;}
  if(overlayKind){closeOverlay();return;}
  if(selecting){selecting=false;picked.clear();render();return;}
  if(route.kind==='search'){closeSearch();return;}
  if(route.kind===tab&&!history.length){void native('moveToBack').catch(()=>{});return;}
  back();
});
async function boot(){applyTheme();if(!prefs.ambientOffMigrated){prefs.ambient=false;prefs.ambientOffMigrated=true;write('preferences',prefs);}
  // 2026-12-29 用户指令：五个板块（含「搜索」）改为默认全开；一次性迁移键 searchOnMigrated 将旧安装与账号快照切回开启，之后尊重用户手动开关；回滚可移除该迁移键或将默认值改回 false。
  if(!prefs.sectionLayoutMigrated){prefs.tabOrder=['showHome','showExplore','showFM','showSearch','showLibrary'];prefs.showExplore=true;prefs.sectionLayoutMigrated=true;savePrefs();}
  // 一次性迁移默认板块顺序（仅替换未改动的旧默认值，不动用户自定义排序；
  // 回滚只需删除 sectionOrderV2Migrated 或在设置中手动调整）。
  if(!prefs.sectionOrderV2Migrated){const oldLib='liked,daily,recents,rank,collections,downloads,cloud',newLib=['liked','daily','recents','collections','downloads','cloud','rank'],newTab=['showHome','showExplore','showFM','showSearch','showLibrary'];if(!Array.isArray(prefs.libraryOrder)||prefs.libraryOrder.join(',')===oldLib)prefs.libraryOrder=newLib.slice();if(prefs.accountSections&&typeof prefs.accountSections==='object'){for(const s of Object.values(prefs.accountSections)){if(!s||typeof s!=='object')continue;if(Array.isArray(s.libraryOrder)&&s.libraryOrder.join(',')===oldLib)s.libraryOrder=newLib.slice();if(Array.isArray(s.tabOrder)&&(s.tabOrder.join(',')==='home,explore,library,search'||s.tabOrder.join(',')==='showHome,showExplore,showLibrary,showSearch'))s.tabOrder=newTab.slice();}}prefs.sectionOrderV2Migrated=true;savePrefs();}
  if(!prefs.searchOnMigrated){prefs.showSearch=true;if(prefs.accountSections&&typeof prefs.accountSections==='object'){for(const s of Object.values(prefs.accountSections)){if(s&&typeof s==='object')s.showSearch=true;}}prefs.searchOnMigrated=true;write('preferences',prefs);}if(!prefs.losslessDefault){prefs.losslessDefault=true;if(prefs.quality==='exhigh')prefs.quality='lossless';savePrefs();}if(!prefs.qualityWifi){prefs.qualityWifi=prefs.quality||'lossless';savePrefs();}if(!prefs.qualityCellular){prefs.qualityCellular=prefs.quality||'lossless';savePrefs();}if(!prefs.downloadQuality)prefs.downloadQuality='lossless';try{await native('qualityWifi',{value:prefs.qualityWifi}).catch(()=>{});await native('qualityCellular',{value:prefs.qualityCellular}).catch(()=>{});await native('quality',{value:prefs.qualityWifi||prefs.quality});await native('downloadQuality',{value:prefs.downloadQuality});const status=await native('status');
  syncReportPreference(status);
  dualSupported=!!status.dualSupported;
  androidAutoAvailable=typeof status.androidAuto==='boolean';androidAutoEnabled=status.androidAuto===true;supportsAccountSwitching=status.accountSwitching===true;loggedIn=status.loggedIn;await loadQQStatus();await loadExtraStatus();await restoreLibrary();syncCarLibrary();const restored=await native('state');player={...player,...playbackPresentation(restored)};PlaybackLive=!!restored.live;player.fm=restored.fm===true;player.styleRadio=restored.styleRadio===true;const cur0=player.queue&&player.queue[player.index];// 冷启动自动续播：上次是「被终止」就接着播，上次是「用户自己暂停」则按开关跳过（默认跳过）。
const resumeOnBoot=!restored.live&&!restored.dual&&!restored.liveRadio&&!!prefs.autoResume&&!!cur0&&((restored.savedPlaying??restored.playing)===true||prefs.autoResumeSkipsPause===false);
if(restored.dual&&!restored.live&&prefs.autoResume){
  const resume=orderedDecks().filter(d=>deckSong(d)&&(d.savedPlaying||prefs.autoResumeSkipsPause===false));
  if(resume.length===2)await native('control',{action:'both'});
  else if(resume.length)await native('control',{action:'toggle',deck:resume[0].deck});
}
if(cur0){loadLyrics(cur0.id);loadChorus(cur0);if(resumeOnBoot&&restored.styleRadio){await native('control',{action:'resumeStyle'});PlaybackLive=true;}else if(resumeOnBoot){// 续播必须走和「点歌播放」同一条路径（queue → load → prepare），reload 在新进程里拿不到已释放的播放器。
const at=Math.max(0,Math.floor(player.position||0));
// 先用上次播过的地址直接出声（弱网时重新解析经常超时，等到就断了）；2.5 秒还没响再走正常解析。
native('control',{action:'queue',queue:player.queue,index:player.index,mode:player.mode,value:player.repeatPassesLeft||0}).then(()=>native('control',{action:'resumeCached',value:at})).catch(()=>{});
setTimeout(()=>{if(PlaybackLive&&!(player.queue&&player.queue[player.index]))return;native('state').then(st=>{if(!st||st.playing!==true){control('reload',{value:at,force:false});}}).catch(()=>{control('reload',{value:at,force:false});});},2500);
PlaybackLive=true;}else if(!restored.live&&!restored.dual&&!restored.liveRadio&&player.position>0)control('seek',{value:player.position});}await native('eq',{bands:prefs.eqBands,enabled:prefs.eqEnabled});await syncDownloadedIDs();void loadPlaybackSources().catch(()=>{});void loadSavedAccounts().catch(()=>{});if(loggedIn)loadAccount().then(()=>{if(['library','home','rank','messages','chat'].includes(route.kind))render();}).catch(errorToast);else if(qqAccount.loggedIn)loadQQLibrary().then(()=>{if(['library','home'].includes(route.kind))render();});else if(extraAccount.loggedIn)loadExtraLibrary().then(()=>{if(route.kind==='library')render();});if(!loggedIn)void refreshActiveNickname();await render();}catch(err){$('#page').innerHTML=header('Antunes')+empty('启动失败',err.message,'wifi',button('重试',boot,'primary'));}}
// 任何新插入的封面（列表重绘、弹层、播放页）都自动接入懒解码。
new MutationObserver(mutations=>{
  for(const mutation of mutations){
    for(const node of mutation.addedNodes){
      if(node.nodeType===1&&node.isConnected&&(node.tagName==='IMG'||node.childElementCount))armCovers(node);
    }
    for(const node of mutation.removedNodes){
      if(node.nodeType===1&&!node.isConnected&&(node.tagName==='IMG'||node.childElementCount))disarmCovers(node);
    }
  }
}).observe(document.body,{childList:true,subtree:true});
armCovers(document.body);
boot();

// 顶栏歌单名：等导航条和「播放全部」那行吸附成一块之后才显示，
// 和 iOS 端「两部分合并才显示歌单名」是同一个判定。
let navMergeFrame=0;
function watchPlaylistNavMerged(){
  const page=$('#page');
  if(page.dataset.navMergeWatch==='1')return;
  page.dataset.navMergeWatch='1';
  // Classic navigation is replaced with the page. Gradient lists have no
  // such controls, so avoid scanning every song on every scroll frame.
  let nav,actions;
  const bindNav=()=>{
    nav=page.querySelector('.playlist-nav');
    actions=nav&&page.querySelector('.playlist-actions');
  };
  bindNav();
  new MutationObserver(bindNav).observe(page,{childList:true});
  const sync=()=>{
    navMergeFrame=0;
    if(!nav||!actions)return;
    const merged=actions.getBoundingClientRect().top<=nav.getBoundingClientRect().bottom+0.5;
    nav.classList.toggle('merged',merged);
  };
  // 横屏页级不滚，滚动发生在两栏里；scroll 不冒泡但能捕获，所以用捕获阶段监听整页。
  page.addEventListener('scroll',()=>{if(actions&&!navMergeFrame)navMergeFrame=requestAnimationFrame(sync);},{passive:true,capture:true});
}

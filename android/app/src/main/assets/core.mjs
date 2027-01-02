export function escapeHTML(value) { return String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
export function applyPlaylistOrder(tracks, order) {
  const rank=new Map(order.map((id,i)=>[String(id),i]));
  const ranked=tracks.filter(t=>rank.has(String(t.id))).sort((a,b)=>rank.get(String(a.id))-rank.get(String(b.id)));
  let i=0;
  return tracks.map(t=>rank.has(String(t.id))?ranked[i++]:t);
}
export function movePlaylistTrack(tracks, id, anchor, after) {
  const sid=String(id),sanchor=String(anchor);
  if(sid===sanchor)return tracks;
  const next=tracks.slice(),from=next.findIndex(t=>String(t.id)===sid);
  if(from<0)return tracks;
  const [item]=next.splice(from,1),to=next.findIndex(t=>String(t.id)===sanchor);
  if(to<0)return tracks;
  const at=to+Number(after);
  if(at===from)return tracks;
  next.splice(at,0,item);
  return next;
}
export function imageURL(value, size = 384) {
  if (!value) return '';
  if (typeof value === 'string' && value.startsWith('data:image/')) return value;
  try {
    const u=new URL(value);
    if(!['https:','http:'].includes(u.protocol))return '';
    u.protocol='https:';
    const n=Number(size)>0?Math.round(Number(size)):384, dimensions=`${n}y${n}`;
    const host=u.hostname.toLowerCase();
    // Netease CDN uses ?param= or imageView thumbnail=
    if(host.endsWith('.music.126.net')){
      if(/%7cimageView=1/i.test(u.search)&&/thumbnail=\d+y\d+(?!.*thumbnail=)/i.test(u.search)){
        u.search=u.search.replace(/thumbnail=\d+y\d+(?!.*thumbnail=)/i,'thumbnail='+dimensions);
      }else u.searchParams.set('param',dimensions);
    }else if(host.includes('gtimg.cn')){
      const target=n>=600?800:(n>=360?500:300);
      u.pathname=u.pathname.replace(/R\d{2,4}x\d{2,4}/,`R${target}x${target}`);
    }else if(host.includes('kugou.com')||host.includes('kgimg.com')){
      const target=n>=600?'1000':(n>=360?'720':'480');
      u.pathname=u.pathname.replace(/\/(?:100|120|150|200|240|300|400|480|720)\//,`/${target}/`);
    }else if(host.includes('douyinpic.com')){
      const target=Math.max(n,960);
      u.pathname=u.pathname.replace(/-resize:\d{2,3}:\d{2,3}/,`-resize:${target}:${target}`);
    }
    return u.href;
  }catch{return '';}
}
export function track(raw) {
  const t = raw.simpleSong || raw.song || raw;
  const rawArtists = t.ar ?? t.artists;
  const artistList = Array.isArray(rawArtists)
    ? rawArtists
    : (typeof rawArtists === 'string' && rawArtists.trim()
      ? rawArtists.split(/\s*[\/、,]\s*/).filter(Boolean).map(name => ({ name }))
      : []);
  const artistText = t.artist || (typeof rawArtists === 'string' ? rawArtists : artistList.map(a => a?.name || '').filter(Boolean).join(' / '));
  const rawAlbum = t.al ?? t.album;
  const albumObj = rawAlbum && typeof rawAlbum === 'object'
    ? rawAlbum
    : (typeof rawAlbum === 'string' && rawAlbum ? { name: rawAlbum } : {});
  const out = {
    id: Number(t.id),
    name: t.name || '未知歌曲',
    artist: artistText || '未知歌手',
    artists: artistList,
    album: albumObj,
    cover: t.cover || t.coverUrl || t.picUrl || albumObj.picUrl || '',
    duration: Number(t.dt || t.duration || 0),
    fee: Number(t.fee || 0),
  };
  if (t.platform) out.platform = t.platform;
  if (t.preferActiveOfficial === true) out.preferActiveOfficial = true;
  if (t.mid) out.mid = t.mid;
  if (t.mediaMid) out.mediaMid = t.mediaMid;
  if (t.noCopyright || t.noCopyrightRcmd) out.noCopyright = true;
  const mixID=t.kugouMixSongId||t.kugouMixSongID||t.MixSongID||t.mixsongid||t.mixSongId;
  if(mixID)out.kugouMixSongId=String(mixID);
  if (t.kugouHash) out.kugouHash = t.kugouHash;
  if (t.kugouAlbumAudioId) out.kugouAlbumAudioId = t.kugouAlbumAudioId;
  if (t.kugouAlbumId) out.kugouAlbumId = t.kugouAlbumId;
  if (t.kugouCloudAudioId) out.kugouCloudAudioId = t.kugouCloudAudioId;
  if (t.kugouCloudName) out.kugouCloudName = t.kugouCloudName;
  if (t.musicId) out.musicId = t.musicId;
  if (t.qishuiTrackId) out.qishuiTrackId = t.qishuiTrackId;
  return out;
}
export function uniqueTracks(items) { const seen=new Set(); return items.map(track).filter(t=>Number.isSafeInteger(t.id)&&t.id>0&&!seen.has(t.id)&&seen.add(t.id)); }
// A partial detail response may omit the album altogether. Never reuse its
// cover on a different song, or when the response names a changed album.
export function preserveTrackCovers(incoming,previous) {
  const known=new Map(previous.filter(Boolean).map(raw=>{const t=track(raw);return [t.id,t];}));
  return incoming.map(item=>{
    const now=track(item),old=known.get(now.id);
    const album=Number(now.album?.id)||0,oldAlbum=Number(old?.album?.id)||0;
    if(now.cover||!old?.cover||!oldAlbum||(album&&album!==oldAlbum))return item;
    const raw=item.simpleSong||item.song||item;
    const updated={...raw,al:album?now.album:old.album,cover:old.cover};
    return item.simpleSong?{...item,simpleSong:updated}:item.song?{...item,song:updated}:updated;
  });
}
export function time(ms) { const s=Math.floor(Math.max(0,Number(ms)||0)/1000);return `${Math.floor(s/60)}:${String(s%60).padStart(2,'0')}`; }
export function count(n) {
  const num = Number(n) || 0;
  const isZh = typeof globalThis !== 'undefined' && typeof globalThis.__isZh === 'boolean'
    ? globalThis.__isZh
    : /^zh\b/i.test((typeof globalThis !== 'undefined' && (globalThis.KumoneNative?.systemLanguage?.() || globalThis.navigator?.language)) || 'zh');
  if (isZh) {
    return num>=100000000?`${(num/100000000).toFixed(1)}亿`:num>=10000?`${(num/10000).toFixed(1)}万`:String(num);
  }
  return num>=1000000000?`${(num/1000000000).toFixed(1)}B`:num>=1000000?`${(num/1000000).toFixed(1)}M`:num>=10000?`${(num/1000).toFixed(1)}K`:String(num);
}
// 酷我 LRCX：`<a,b>` 的数值是带因子混淆的逐字时间，因子存在八进制 `[kuwo:NN]` 里
// （start=|a+b|/(2·k1)，duration=|a−b|/(2·k2)）。与 iOS BodianMusicAPI.lyricResponse 同一算法；
// 不解析的话 `<806,682>by` 会被当成歌词正文原样显示。
const KUWO_KEY=/\[kuwo:([0-7]+)\]/;
function parseKuwoLRCX(text){
  const hit=KUWO_KEY.exec(text),factors=hit?parseInt(hit[1],8):11;
  const k1=Math.floor(factors/10),k2=factors%10;
  if(!k1||!k2)return null;
  const out=[];
  for(const raw of String(text).split(/\r?\n/)){
    const head=raw.trim().match(/^\[(\d+):(\d+(?:\.\d+)?)\]([\s\S]*)$/);if(!head)continue;
    const at=Number(head[1])*60000+Math.round(Number(head[2])*1000);
    const body=head[3];
    const marks=[...body.matchAll(/<(-?\d+),(-?\d+)(?:,-?\d+)?>([^<]*)/g)];
    const plain=marks.length?marks.map(m=>m[3]).join(''):body;
    if(!plain.trim())continue;
    if(!marks.length){out.push({at,duration:0,text:plain});continue;}
    const words=[];let prev=at,ok=true;
    for(const m of marks){
      const a=Number(m[1]),b=Number(m[2]);
      const start=at+Math.trunc(Math.abs((a+b)/(2*k1))),duration=Math.trunc(Math.abs((a-b)/(2*k2)));
      if(start<prev){ok=false;break;}
      prev=start;words.push({text:m[3],at:start,duration:Math.max(1,duration)});
    }
    if(!ok||!words.some(w=>w.text.trim()))continue;
    const end=Math.max(...words.map(w=>w.at+w.duration));
    out.push({at,duration:Math.max(1,end-at),text:plain,words});
  }
  return out.sort((a,b)=>a.at-b.at);
}
export function parseLyrics(text) {
  if(KUWO_KEY.test(String(text||''))){const lrcx=parseKuwoLRCX(String(text));if(lrcx?.length)return lrcx;}
  const result=[]; let offset=0;
  for(const line of String(text||'').split(/\r?\n/)){
    const off=line.match(/\[offset:([+-]?\d+)\]/);if(off){offset=Number(off[1]);continue;}
    const stamps=[...line.matchAll(/\[(\d+):(\d{2})(?:[.:](\d{1,3}))?\]/g)];
    const words=line.replace(/\[[^\]]*\]/g,'').trim();
    for(const s of stamps)result.push({at:Number(s[1])*60000+Number(s[2])*1000+Number((s[3]||'').padEnd(3,'0')),text:words});
  }
  return result.map(x=>({...x,at:Math.max(0,x.at+offset)})).sort((a,b)=>a.at-b.at);
}
export function parseVerbatim(text) {
  const lines=[];
  for(const line of String(text||'').split(/\r?\n/)) {
    const m=line.match(/^\[(\d+),(\d+)\](.*)$/);if(!m)continue;
    const body=m[3],tags=[...body.matchAll(/\((\d+),(\d+),\d+\)/g)];
    const words=tags.map((w,i)=>{
      const start=w.index+w[0].length;
      const end=i+1<tags.length?tags[i+1].index:body.length;
      return {at:Number(w[1]),duration:Number(w[2]),text:body.slice(start,end)};
    });
    lines.push({at:Number(m[1]),duration:Number(m[2]),text:words.map(w=>w.text).join(''),words});
  }return lines;
}
export function currentLyric(lines, ms) { let i=-1;for(let n=0;n<lines.length&&lines[n].at<=ms;n++)i=n;return i; }
export const categories=['全部','推荐歌单','精品歌单','排行榜','官方','华语','流行','摇滚','民谣','电子','轻音乐','说唱','爵士','古典','影视原声','ACG','古风','怀旧','治愈','放松','伤感','快乐','学习','工作','运动','驾车','夜晚'];

export function navigationTabs(prefs, exploreLabel = '精选') {
  const all = [
    ['home','推荐','home','showHome'], ['explore',exploreLabel,'grid','showExplore'],
    ['fm','漫游','fm','showFM'], ['search','搜索','search','showSearch'],
    ['library','我的','user','showLibrary']
  ];
  // 「我的」不再是强制兜底项：五个板块都关掉时返回空列表，
  // 底栏按 0 个板块处理，页面由 app 侧落到「我的」页。
  const order = Array.isArray(prefs.tabOrder) && prefs.tabOrder.length
    ? prefs.tabOrder
    : all.map(([key]) => key);
  // tabOrder 存的是偏好键（showHome…）；老数据里可能存板块 id（home…），两种都认
  const rank = (id, prefKey) => {
    let i = order.indexOf(prefKey);
    if (i < 0) i = order.indexOf(id);
    return i < 0 ? order.length + 1 : i;
  };
  const on = all.filter(([, , , key]) => prefs[key] !== false)
    .sort((a, b) => rank(a[0], a[3]) - rank(b[0], b[3]));
  return on;
}

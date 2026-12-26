import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import vm from 'node:vm';

const read = path => readFileSync(resolve(import.meta.dirname, '../..', path), 'utf8');
const js = read('android/app/src/main/assets/app.js');
const start = js.indexOf('const queueOrigins=new Map()');
const end = js.indexOf('let pendingNavigateToken=', start);
assert.ok(start >= 0 && end > start);
const items = [{id:7, platform:'qq'}, {id:8, platform:'qq'}];
let selected = null;
const page = {scrollTop: 150, querySelector:()=>null, querySelectorAll:key =>
    key === '.playlist-track' ? items.map(t=>({scrollIntoView(){selected=t.id;}})) : []};
const ctx = {
    listTracks:items, detail:{kind:'playlist',name:'热门榜'},
    route:{kind:'playlist',id:'42',isToplist:true,platform:'qq',accountUin:'fixture'},
    player:{deck:0,queue:[],index:0}, playbackIntent:0, PlaybackLive:false,
    activePlatform:()=>'netease', platformFullName:p=>p==='qq'?'QQ 音乐':'网易云音乐',
    trackOriginPlatform:t=>t.platform, uniqueTracks:tracks=>tracks.slice(), markCurrentOfficial:t=>t,
    followsCurrentOfficial:()=>false, button:(label,click)=>({label,click}), e:s=>s,
    native:async(_,args)=>Object.assign(ctx.player,{queue:args.queue,index:args.index}),
    $:key=>key==='#page'?page:null, coverFlowController:null, overlayKind:'',
    closePlayPanel(){}, clearPreloadingCard(){}, pendingNavigateToken:0, pendingNavigateKey:'',
    selecting:false, history:[],renderID:0,render:async()=>{ctx.renderID++;}, requestAnimationFrame:f=>f()
};
vm.runInNewContext(js.slice(start,end),ctx);
await ctx.play(items,1);
ctx.route={kind:'home'};
assert.equal(ctx.queueSourceButton().label,'（QQ 音乐：热门榜）');
await ctx.queueSourceButton().click();
assert.equal(ctx.route.isToplist,true);
assert.equal(ctx.route.accountUin,'fixture');
assert.equal(selected,8);
// Same numeric song ID from a different platform must not match.
ctx.player.queue.push({id:8,platform:'netease'});
await ctx.play(ctx.player.queue,2);
selected=null;
await ctx.queueSourceButton().click();
assert.equal(selected,null);
assert.equal(page.scrollTop,0);
ctx.player.deck=1;
assert.equal(ctx.queueSourceButton(),'');
ctx.player.deck=0;
assert.ok(ctx.queueSourceButton());
await ctx.play([{id:12}]);
assert.equal(ctx.queueSourceButton(),'');
ctx.route={kind:'localPlaylist',id:'local'};
ctx.detail={kind:'localPlaylist',name:'收藏'};
await ctx.play(items);
assert.equal(ctx.queueSourceButton().label,'（本地聚合：收藏）');
ctx.player.fm=true;
assert.equal(ctx.queueSourceButton(),'');
console.log('PASS Android queue origin, route, insertion, platform collision, deck isolation, replacement and radio');

const core=read('Sources/Kumone/Core/Player/PlayerServiceIOS.swift');
assert.match(core,/playlistOrigin = origin\s+queue = tracks/);
assert.match(core,/target.play\(tracks: tracks, source: source, origin: origin/);
assert.doesNotMatch(core.slice(core.indexOf('func addToPlayNext'),core.indexOf('func removePlaylistEntry')),/playlistOrigin =/);
for (const path of ['Detail/PlaylistDetailView','Pages/QQPlaylistDetailView','Detail/LocalPlaylistDetailView','Detail/AllPlatformLikedView']) {
    const view=read('Sources/Kumone/Features/'+path+'.swift');
    assert.match(view,/TrackListView\([\s\S]*?origin: queueOrigin/);
    assert.match(view,/playShuffled\(tracks: [^\n]+origin: queueOrigin/);
}
for (const name of ['AppleMusicNowPlayingView','IOSPlaybackQueueView']) {
    assert.ok(read('Sources/Kumone/Features/Player/'+name+'.swift').includes('QueuePlaylistButton'));
}
assert.match(read('Sources/Kumone/Features/Shared/TrackList.swift'),/\.task\(id: queueMatch\)[\s\S]*?queueLocator.scroll\(entryID\)/);
console.log('PASS iOS source checks for playlist rows, shuffle, both queue headers and deferred location');

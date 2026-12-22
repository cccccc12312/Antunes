import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFileSync} from 'node:fs';

const read=file=>readFileSync(new URL('../../'+file,import.meta.url),'utf8');
const root='android/app/src/main/';
const source=read(root+'assets/app.js');
const section=source.slice(source.indexOf('let wallState=null'),source.indexOf('function wallpaperRow()'));
const page={dataset:{route:'library'}},orientation={matches:false,addEventListener(){}};
const slots=[],events={},prefs={libraryGlass:true,libraryWallpaper:'photo',libraryWallpaperLandscape:'other'};
let result=false,covering=false;
const ctx=vm.createContext({
  prefs,matchMedia:()=>orientation,$:()=>page,
  MutationObserver:class {observe(){}},
  document:{hidden:false,documentElement:{dataset:{}},querySelector:()=>covering,addEventListener(){}},
  window:{addEventListener:(name,fn)=>events[name]=fn,KumoneNative:{wallpaperSlot:(key,playing)=>slots.push([key,playing])}},
  overlayKind:'settings',refreshSettings(){},toast(){},errorToast(e){throw e;},
  native:async()=>result,savePrefs:()=>ctx.syncWallpaperVideo()
});
vm.runInContext(section+';wallVideoAvailable=true;',ctx);
await ctx.pickWallpaperVideo('p');
assert.equal(prefs.libraryWallpaper,'photo');
result=true;
await ctx.pickWallpaperVideo('p');
assert.equal(prefs.libraryWallpaper,'');
assert.equal(prefs.libraryWallpaperLandscape,'other');
assert.deepEqual(slots.at(-1),['p',true]);
events['wallpaper-frame']({detail:'p'});
assert.equal(ctx.document.documentElement.dataset.wallPlaying,'p');
page.dataset.route='home';
ctx.syncWallpaperVideo();
assert.deepEqual(slots.at(-1),['',false]);
prefs.libraryWallpaperAllTabs=true;
ctx.syncWallpaperVideo();
assert.deepEqual(slots.at(-1),['p',true]);
covering=true;
ctx.syncWallpaperVideo();
assert.deepEqual(slots.at(-1),['p',false]);
covering=false;
await ctx.pickWallpaperVideo('l');
orientation.matches=true;
ctx.syncWallpaperVideo();
assert.deepEqual(slots.at(-1),['l',true]);
events['wallpaper-frame']({detail:'p'});
assert.equal(ctx.document.documentElement.dataset.wallPlaying,undefined);
await ctx.setWallpaperImage('l','new photo');
assert.deepEqual(slots.at(-1),['',false]);
orientation.matches=false;
ctx.syncWallpaperVideo();
assert.deepEqual(slots.at(-1),['p',true]);
prefs.libraryGlass=false;
ctx.syncWallpaperVideo();
assert.deepEqual(slots.at(-1),['',false]);
const android=read(root+'java/com/antunes/app/VideoWallpaper.java');
assert.match(android,/out.write\(buffer,0,count\)/);
assert.match(android,/setTrackTypeDisabled\(C.TRACK_TYPE_AUDIO,true\)/);
assert.match(android,/setRepeatMode\(Player.REPEAT_MODE_ONE\)/);
const ios=read('Sources/Kumone/Features/Pages/VideoWallpaper.swift');
assert.match(ios,/preferredItemEncoding: \.current/);
assert.match(ios,/copyItem\(at: received.file, to: destination\)/);
assert.match(ios,/AVPlayerLooper\(player:/);
assert.match(ios,/player.isMuted = true/);
assert.doesNotMatch(ios,/AVAssetExportSession|AVAssetWriter|Data\(contentsOf:/);
console.log('PASS video slots, cancel, clear, image replacement, rotation, page scope, playback visibility and import contracts');

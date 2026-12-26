import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
const read = p => readFileSync(resolve(import.meta.dirname,'../..',p),'utf8');
const swift=read('Sources/Kumone/Core/Player/PlayerServiceIOS.swift');
const java=read('android/app/src/main/java/com/antunes/app/PlaybackService.java');
const web=read('android/app/src/main/assets/app.js');
const player=name=>read('Sources/Kumone/Features/Player/'+name+'.swift');

// Source contracts plus a model of pass boundaries. No audio engine is run.
assert.match(swift,/repeatsCurrentPass: Bool \{ repeatMode == \.one && repeatPassesLeft != 1 \}/);
assert.match(swift,/if repeatsCurrentPass, !isFMMode \{\s*if repeatPassesLeft > 1 \{ repeatPassesLeft -= 1 \}[\s\S]*?seek\(to: 0\)[\s\S]*?finishCountedRepeat\(\)\s*advanceToNext\(userInitiated: false\)/);
assert.match(swift,/var preloadCandidates:[\s\S]*?isFMMode \|\| !repeatsCurrentPass/);
assert.match(swift,/if isPromotedMix \|\| currentTrack\?\.id != track\.id \{ finishCountedRepeat\(\) \}/);
assert.match(java,/return "single".equals\(mode\) && repeatPassesLeft != 1;/);
assert.match(java,/if \(ended && repeatsCurrentPass\(\)\) \{\s*if \(repeatPassesLeft > 1\) repeatPassesLeft--;[\s\S]*?return;\s*\}\s*finishCountedRepeat\(\);/);
assert.match(java,/radio==null&&\(repeatsCurrentPass\(\)\|\|queue.length\(\)<2\)/);
assert.match(java,/finishCountedRepeat\(\);\s*index=m.to/);
for(const name of ['NowPlayingView','AppleMusicNowPlayingView','IOSPlaybackQueueView']){
  const ui=player(name);
  assert.ok(ui.includes('RepeatCountButton()') && ui.includes('RepeatCountPresenter()'));
  assert.doesNotMatch(ui,/TrackBlacklistMenu|Label\("(复制链接|下一首播放)"/);
}
assert.doesNotMatch(web.slice(web.indexOf('function nowPlayingMenu('),web.indexOf('function playNextTrack(')),/下一首播放|减少推荐|复制链接/);
assert.match(web,/setMode\('single'\)\],\s*\['单曲循环次数/);
for (const limit of [0,1,2,3,10,99]) {
  let left=limit;
  for(let pass=1;pass<=(limit||100);pass++){
    assert.equal(left===1,limit>0 && pass===limit);
    if(left>1)left--;
  }
}
console.log('PASS counted repeat menu and engine source contracts, finite and unlimited boundary model');

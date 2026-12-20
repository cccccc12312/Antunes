import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {dirname, join} from 'node:path';
import {fileURLToPath} from 'node:url';

const directory = process.argv[2] ? dirname(process.argv[2]) : fileURLToPath(new URL('../../Sources/Kumone/Features/Player/',import.meta.url));
const source=readFileSync(process.argv[2] || join(directory,'NowPlayingView.swift'),'utf8');
const apple=readFileSync(join(directory,'AppleMusicNowPlayingView.swift'),'utf8');
const scrubber=readFileSync(join(directory,'NowPlayingScrubber.swift'),'utf8');
try{
  const landscape=source.split('private func landscapeImmersiveLayout(')[1].split('private var landscapeTransportRow')[0];
  const transport=source.split('private var landscapeTransportRow')[1].split('#endif')[0];
  assert.match(landscape,/artworkView[\s\S]*trackMetaView[\s\S]*NowPlayingScrubber\(\)[\s\S]*landscapeTransportRow[\s\S]*RegularCommentsPanel[\s\S]*lyricsScroll/,'wide player is not the reference split-layout');
  assert.doesNotMatch(landscape,/RegularColumnSwitch|landscapeUtilityRow/);
  assert.match(landscape,/artworkView\(size: artworkSize\)\s*\.scaleEffect\(1\.08\)/,'landscape cover must grow without moving its layout frame');
  assert.match(landscape,/VStack\(spacing: gap\) \{\s*trackMetaView\s*VStack\(spacing: 14\) \{\s*NowPlayingScrubber\(\)\s*landscapeTransportRow\s*\}\s*\}\s*\.offset\(y: controlsOffset\)/,'only metadata, scrubber and controls should move down together');
  assert.match(landscape,/let controlsOffset = min\(14, max\(0, \(size\.height - 260\) \/ 5\)\)/,'short screens need a smaller controls offset');
  assert.match(transport,/favoriteCircleButton[\s\S]*backward\.fill[\s\S]*playPauseButton\(\)[\s\S]*forward\.fill[\s\S]*regularColumnPage = showsComments \? \.lyrics : \.comments/);
  assert.doesNotMatch(transport,/RoutePickerButton|SoundEffectsButton|cycleRepeatMode|cycleQueueOrder/);
  assert.match(source,/geo.size.width < 720 && geo.size.width <= geo.size.height/);
  assert.match(source,/else if geo.size.width > geo.size.height \{\s*iosLandscapeLayout/);
  assert.match(apple,/if isPortrait \{\s*portraitBody[\s\S]*?else \{\s*landscapeBody/);
  const normal=source.split('private func iosLandscapeLayout(')[1].split('#endif')[0];
  const music=apple.split('private func landscapeBody(')[1].split('// MARK: - Helpers')[0];
  const columns=source.split('struct LandscapePlayerColumns<')[1].split('#endif')[0];
  for (const layout of [normal,music]) {
    assert.match(layout,/LandscapePlayerColumns\(/);
    assert.doesNotMatch(layout,/NowPlayingScrubber|AppleMusicSystemVolumeSlider|quote\.bubble|showsLyrics\s*=/);
    for (const panel of ['comments','queue']) {
      assert(layout.includes('== .' + panel + ' ? .lyrics : .' + panel));
    }
  }
  assert.match(normal,/CompactTrackHeader[\s\S]*?CompactSecondaryControls[\s\S]*?lyricsScroll/);
  assert.match(source,/landscapeSpacing == nil \|\| \$0 != \.lyrics/);
  assert.match(music,/trackMetadataRow.*showsAlbum: true[\s\S]*?text\.bubble[\s\S]*?list\.bullet[\s\S]*?RoutePickerButton[\s\S]*?AppleMusicLyricsColumn/);
  assert.match(columns,/panel = LandscapePanel.lyrics/);
  assert.match(columns,/cover\(side: side\)[\s\S]*?metadata\([\s\S]*?\.frame\(height: 54\)/);
  assert.match(columns,/lyrics\(viewport.size.height\)[\s\S]*?ignoresSafeArea\(\.container, edges: \.vertical\)[\s\S]*?frame\(width: right, height: size.height\)/);
  assert.match(columns,/overlay\(alignment: \.topTrailing\) \{\s*landscapeButtons\(\s*actions\(\$panel, spacing\)[\s\S]*?\.compatGlass\(in: Capsule\(\)\)[\s\S]*?overlay\(alignment: \.bottomTrailing\) \{\s*landscapeButtons\(\s*CompactTransportControls\(landscape: true\)[\s\S]*?\.compatGlass\(in: Capsule\(\)\)/);
  const icons = source.split('private func styledIcon')[1].split('} else {')[0];
  assert.match(icons,/Circle\(\)\s*\.fill\(\(backdropInk/);
  assert.doesNotMatch(icons,/RoundedRectangle/);
  assert.match(apple,/if landscape \{\s*Circle\(\)\.fill\(backdropInk/);
  assert.equal((music.match(/landscape: true/g)||[]).length,2);
  assert.match(columns,/LandscapeCoverProgress[\s\S]*?scaleEffect\(player.isPlaying \? 1 : 0\.84\)/);
  assert.match(columns,/settings.hideTransportWhilePlaying && player.isPlaying && player.showNowPlaying[\s\S]*?panel == \.lyrics && !voiceOver && !draggingLyrics/);
  assert.match(columns,/\.updating\(\$draggingLyrics\)[\s\S]*?abs\(drag.translation.height\) > abs\(drag.translation.width\)/);
  assert.match(columns,/\.task\(id: canHide \? activity : nil\)[\s\S]*?Task.sleep\(for: \.seconds\(3\)\)[\s\S]*?controlsHidden = true/);
  assert.match(columns,/\.allowsHitTesting\(!hidden\)[\s\S]*?\.accessibilityHidden\(hidden\)/);
  const progress=scrubber.split('struct LandscapeCoverProgress:')[1];
  assert.match(progress,/clock.progress \/ player.duration/);
  assert.match(progress,/border.trim\(from: 0, to: fraction\)/);
  assert.match(progress,/DragGesture[\s\S]*?player.seek\(to:/);
  assert.match(source,/immersiveControlsContent: some View \{\s*VStack[^{]*\{\s*NowPlayingScrubber\(\)\s*CompactTransportControls\(\)/);
  assert.match(apple,/private func portraitBody[\s\S]*?NowPlayingScrubber[\s\S]*?AppleMusicSystemVolumeSlider/);
  console.log('PASS: shared iOS landscape cover, controls, lyrics, perimeter progress and portrait isolation');
}catch(error){console.log('FAIL: '+error.message.split('\n')[0]);process.exitCode=1;}

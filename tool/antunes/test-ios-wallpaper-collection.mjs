import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const root = process.argv[2] ?? resolve(import.meta.dirname, '../..');
const read = name => readFileSync(resolve(root, 'Sources/Kumone', name), 'utf8');
const section = (source, from, to) => {
    const start = source.indexOf(from);
    const end = source.indexOf(to, start + from.length);
    assert.ok(start >= 0 && end > start, `Missing section: ${from}`);
    return source.slice(start, end);
};

const window = read('Features/IOSMainWindow.swift');
const tabStack = section(window, 'private func tabStack', 'private func pageBackground');
assert.ok(/NavigationStack[\s\S]*?content\(\)[\s\S]*?\.background \{[\s\S]*?pageBackground\(tab\)[\s\S]*?LibraryWallpaperBackground\(/.test(tabStack),
    'Wallpaper must be layered over the root page fill inside NavigationStack');
assert.match(tabStack, /if libraryGlassOn && \(libraryWallpaperAllTabs \|\| tab == \.library\)[\s\S]*?portrait: libraryWallpaper,\s*landscape: libraryWallpaperLandscape,\s*enabled: true/);
const wallpaper = read('Features/Pages/WallpaperCropView.swift');
assert.match(window, /wallpapers.resolved\(WallpaperSlot\(dark: colorScheme == \.dark, landscape: landscapeMode\)\)/);
assert.match(window, /wallpapers.active\[slot\] \?\? \(landscapeMode \? landscape : portrait\)/);
assert.match(wallpaper, /WallpaperSlot\(dark: !dark, landscape: landscape\)/);
assert.match(wallpaper, /active\[slot\] != nil \? slot : slot.alternate/);
assert.match(wallpaper, /choice = \.assign[\s\S]*choice = \.delete/);
// Present Photos from the stable appearance form, never on editor entry.
assert.match(read('Features/Pages/SettingsView.swift'), /if category == \.appearance\s*\{\s*settingsForm\.modifier\(WallpaperPresenter\(\)\)/);
assert.match(wallpaper, /\.photosPicker\(isPresented: \$presentation\.picking, selection: \$presentation\.picks/);
assert.match(wallpaper, /guard !picking, !picks\.isEmpty, !importing else \{ return \}/);
for (const key of ['picking', 'picks']) {
    assert.ok(wallpaper.includes('.onChange(of: presentation.' + key + ') { _ in presentation.finishPicking() }'));
}
assert.doesNotMatch(wallpaper, /showPicker = source == nil/);
const library = section(window, 'private func libraryList', '/// `listRowSpacing`');
assert.ok(/if #available\(iOS 26.0, \*\), libraryGlassOn \{\s*glassLibrary\(columns: columns\)\s*\} else \{\s*List/.test(library),
    'Glass grouping must be outside List so links never share a List row');
const glassLibrary = section(library, 'private func glassLibrary', 'private func librarySections');
assert.match(glassLibrary, /ScrollView \{\s*LazyVStack[\s\S]*?ForEach\(sections: librarySections\(columns: columns\)\)/);
assert.match(glassLibrary, /VStack\(spacing: 0\) \{\s*ForEach\(section\.content\)[\s\S]*?\.appGlassEffect\(\.clear, in: RoundedRectangle/);
assert.doesNotMatch(glassLibrary, /\bList\s*\{|\.listRowBackground\(/);
assert.match(glassLibrary, /if columns != \.left \{\s*PlayerClearanceSpacer\(\)/);
assert.match(library, /\.scrollContentBackground\(libraryGlassOn \? \.hidden : \.automatic\)/);
const miniPlayer = section(window, 'private var playerBarSurface', 'private var content');
assert.match(miniPlayer, /\.nativeGlassCapsule\(\)/);
const glass = read('Features/GlassTabBar.swift');
assert.match(glass, /func nativeGlassCapsule\(\) -> some View \{ nativeGlass\(in: Capsule\(\)\) \}/);
assert.match(glass, /func nativeGlass\(in shape: some Shape\)[\s\S]*?appGlassEffect\(\.regular\.interactive\(\), in: shape\)/);
const rows = section(window, 'private extension View {\n    @ViewBuilder func libraryGlassRow', '/// 迷你播放器下方的歌词条');
assert.match(rows, /if #available\(iOS 26.0, \*\) \{\s*self\s*\} else if on \{\s*listRowBackground\(Color\.clear\.appMaterial\(\.thinMaterial, in: Rectangle\(\)\)\)/);

const gradient = read('Features/Detail/GradientCollectionPage.swift');
const portrait = section(gradient, 'private var actionPills', 'private func playPillSurface');
assert.match(portrait, /favorite\?\(\)[\s\S]*?action: play[\s\S]*?CollectionShuffleButton\(enabled: canPlay, fallback: favoriteBackground, action: shuffle\)/);
assert.match(portrait, /collectionRoundGlassSurface\(fallback: favoriteBackground\)/);
assert.match(gradient, /struct CollectionShuffleButton[\s\S]*?\.background \{ collectionRoundGlassSurface/);
assert.match(gradient, /ToolbarItemGroup\(placement: \.topBarTrailing\) \{ landscapeActions \}/);
const landscape = section(gradient, 'private var landscapeActions:', 'private func copyHeight');
assert.match(landscape, /action: shuffle[\s\S]*?action: play[\s\S]*?favorite\?\(\)[\s\S]*?action: search/);

for (const file of ['Detail/PlaylistDetailView', 'Pages/QQPlaylistDetailView', 'Detail/AlbumDetailView', 'Pages/QQDiscoveryViews']) {
    const source = read('Features/' + file + '.swift');
    assert.match(source, /GradientCollectionPage\([\s\S]*?shuffle:/, file);
    assert.match(source, /CollectionShuffleButton\(/, file + ' classic layout');
}
const qq = read('Features/Pages/QQPlaylistDetailView.swift');
assert.doesNotMatch(section(qq, 'GradientCollectionPage(', 'private func trackListBody'), /shuffleButton\(\)/);
const downloads = read('Features/Pages/DownloadedMusicView.swift');
assert.match(downloads, /if collectionID != nil \{\s*HStack[\s\S]*?playAllButton[\s\S]*?CollectionShuffleButton/);

const player = read('Core/Player/PlayerServiceIOS.swift');
const shuffle = section(player, 'func playShuffled', 'func playTrack');
assert.match(shuffle, /guard let first = tracks\.randomElement\(\) else \{ return \}/);
assert.match(shuffle, /shuffleEnabled = true\s*play\(tracks: tracks, source: source, startAt: first, context: context\)/);
assert.doesNotMatch(shuffle, /^\s*if.*toggleShuffle|^\s*toggleShuffle/m);
console.log('PASS: iOS wallpaper layering, clear section glass outside List, collection shuffle controls and queue entry');

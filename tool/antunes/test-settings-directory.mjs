import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import vm from 'node:vm';

const root=process.argv[2]||resolve(import.meta.dirname,'../..');
const read=file=>readFileSync(resolve(root,file),'utf8');
const app=read('android/app/src/main/assets/app.js');
const ios=read('Sources/Kumone/Features/Pages/SettingsView.swift');
const context=vm.createContext({
  loggedIn:false,isExtraMode:()=>false,isQQMode:()=>false,
  icon:()=>'',e:String,APP_VERSION:'test',playerSettingsRows:()=>'<div>player</div>',collectionCoverSettingsRows:()=>'covers'
});
const run=code=>vm.runInContext(code,context);
// Other detail renderers are deliberately absent. Opening or searching the index must not call them.
run(app.slice(app.indexOf('let settingsCategory='),app.indexOf('function setupSettingsSearch('))+
    app.slice(app.indexOf('function settingsHTML()'),app.indexOf('function openSettings()')));
const search=query=>{
  context.settingsSearchQuery=query;
  return run('settingsHTML()');
};
const home=search('');
const categories=['accounts','playback','sources','appearance','sections','player','general','storage','about'];
assert.deepEqual([...home.matchAll(/data-category="(\w+)"/g)].map(m=>m[1]),categories);
assert.ok(home.includes('登录或添加账号'));
for(const term of ['日文歌词读音','罗马音','歌词显示']){
  assert.match(search(term),/未找到匹配设置/);
}
assert.doesNotMatch(ios.slice(ios.indexOf('fileprivate enum SettingsCategory:'),ios.indexOf('struct SettingsView:')),/日文歌词读音|罗马音|歌词显示/);
for(const [query,category,target] of [
  ['双播放器','sections','底栏风格'],['壁纸库','appearance','壁纸'],
  ['Android auto','general','Android Auto'],['蜂窝','playback','移动数据音质'],
  ['均衡器','playback','音效'],['自动混音','playback','自动混音'],
  ['缩放','appearance','全局字体大小'],['私信','sections','右上角功能管理']
]){
  assert.ok(search(query).includes('data-category="'+category+'" data-target="'+target+'"'),query);
}
assert.match(search('no_such_preference'),/未找到匹配设置/);
assert.match(home,/class="settings-index"[\s\S]*class="settings-search-dock".*class="settings-search-cancel glass" hidden>取消/);
assert.equal(search('  ').split('class="settings-search-dock"')[0],home.split('class="settings-search-dock"')[0]);
assert.match(run("settingsCategory='player';settingsHTML()"),/>player<.*covers/);
// Keep the directory, results and each category independent within the WebView.
context.overlayKind='settings';
const list={scrollTop:83};
const body={querySelector:()=>list};
context.$=()=>body;
context.settingsSearchQuery='';
run("settingsCategory='';rememberSettingsPosition()");
context.settingsSearchQuery='底栏';
list.scrollTop=31;
run('rememberSettingsPosition()');
assert.equal(run('settingsIndexScroll()'),31);
body.querySelector=()=>null;
body.scrollTop=183;
run("settingsCategory='sections';rememberSettingsPosition()");
body.scrollTop=59;
run("settingsCategory='appearance';rememberSettingsPosition()");
assert.equal(run("settingsScrollByCategory.get('sections')"),183);
assert.equal(run("settingsScrollByCategory.get('appearance')"),59);
context.settingsSearchQuery='';
assert.equal(run('settingsIndexScroll()'),83);
for(const title of ['播放与音效','播放器与歌单风格','主页外观与壁纸']){
  assert.ok(home.includes(title)&&ios.includes('= "'+title+'"'),title);
}
assert.match(ios,/case \.playback:\s*playbackSection\s*effectsSection/);
assert.match(ios.slice(ios.indexOf('private var appearanceSection:'),ios.indexOf('private var accountSections:')),/\.id\("全局字体大小"\)/);
const general=ios.slice(ios.indexOf('private var generalSection:'),ios.indexOf('private var playerSection:'));
assert.match(general,/SyncSettingsSection\(\)\s*\.id\("iCloud 同步"\)/);
assert.match(ios.slice(ios.indexOf('case .general: return ['),ios.indexOf('case .storage: return [')),/iCloud 同步.*数据同步.*登录同步/);
const player=ios.slice(ios.indexOf('private var playerSection:'),ios.indexOf('private var appearanceSection:'));
assert.match(player,/锁屏全屏封面[\s\S]*systemPlayerLyricsEnabled[\s\S]*Apple Music播放器/);
for(const label of ['系统播放器歌词','竖屏歌单封面风格','横屏歌单封面风格']){
  assert.ok(player.includes('.id("'+label+'")'));
  assert.ok(ios.slice(ios.indexOf('case .player: return ['),ios.indexOf('case .appearance: return [')).includes(label));
}
const index=ios.slice(ios.indexOf('private struct SettingsHome:'),ios.indexOf('struct SettingsView:'));
assert.match(index,/\.safeAreaInset\(edge: \.bottom[\s\S]*Color\.clear\.frame\(height: 60\)[\s\S]*\.overlay\(alignment: \.bottom\)[\s\S]*PlaylistSearchField\(text: \$query, isFocused: \$searchFocused/);
assert.match(index,/if searchFocused \{[\s\S]*?searchFocused = false\s*query = ""[\s\S]*?Text\("取消"\)[\s\S]*?\.frame\(height: 44\)[\s\S]*?\.nativeGlassCapsule\(\)/);
assert.doesNotMatch(index,/\.appSearchable\(|\.background\(Color\(uiColor: \.systemGroupedBackground\)\)/);
assert.match(index,/category\(\.accounts, nil\)/);
assert.deepEqual([...index.matchAll(/link\(\.(\w+)\)/g)].map(m=>m[1]),categories.slice(1));
for(const label of ['底栏风格','全局玻璃以及壁纸','壁纸','移动数据音质','CarPlay','右上角功能管理']){
  assert.ok(ios.includes('.id("'+label+'")'),label);
}
console.log('PASS settings directory, lazy rendering, search aliases and iOS navigation');

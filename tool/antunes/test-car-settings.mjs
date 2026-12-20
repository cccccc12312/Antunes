import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const read=file=>readFileSync(new URL('../../'+file,import.meta.url),'utf8');
const main='android/app/src/main/';
const js=read(main+'assets/app.js');
const before=js.indexOf('let androidAutoEnabled='),after=js.indexOf('let playbackSourcesState=',before);
assert(before>0&&after>before);
const calls=[],messages=[];
const context=vm.createContext({
  currentSectionAccountKey:()=> 'test-scope',scopedRecentsKey:()=> 'test',
  read:()=>[{id:3,name:'recent',url:'private',cookies:'private'}],
  readLocalPlaylists:()=>[{id:'1',name:'local',tracks:[{id:5,name:'song',platform:'qq',mid:'abc',cookie:'private',url:'private'}]}],
  native:async(op,args)=>{calls.push([op,args]);return args.enabled;},
  toast:msg=>messages.push(msg)
});
vm.runInContext(js.slice(before,after),context);
const toggle={checked:true};
context.event={target:toggle};
await vm.runInContext('changeAndroidAuto(event)',context);
assert.equal(toggle.checked,false);
assert.equal(calls.length,0);
toggle.checked=true;
await vm.runInContext('androidAutoAvailable=true;changeAndroidAuto(event)',context);
await vm.runInContext('carSync',context);
assert.equal(calls[0][0],'androidAuto');
assert.equal(calls[1][0],'carLibrary');
assert.equal(calls[1][1].owner,'test-scope');
assert.equal(calls[1][1].lists[0].tracks[0].mid,'abc');
assert(!JSON.stringify(calls).includes('private'));
context.readLocalPlaylists=()=>[{id:'2',name:'long',tracks:Array.from({length:6000},(_,id)=>({id,name:'长列表歌曲 🎧',platform:'qq',mid:'abc'}))}];
await vm.runInContext('syncCarLibrary();carSync',context);
const parts=calls.slice(2);
assert(parts.length>1);
let json='';
for(const [name,part] of parts){
  assert.equal(name,'carLibraryPart');
  assert.equal(part.start,json.length);
  json+=part.part;
}
assert.equal(JSON.parse(json).lists[0].tracks.length,6000);
toggle.checked=false;
await vm.runInContext('changeAndroidAuto(event)',context);
const count=calls.length;
await vm.runInContext('syncCarLibrary();carSync',context);
assert.equal(calls.length,count);
assert.equal(toggle.checked,false);
const ios=read('Sources/Kumone/Features/Pages/SettingsView.swift');
assert.match(ios,/playerBottomActionsSettingsLink[\s\S]*Toggle\(isOn: \$carPlayEnabled\)[\s\S]*applyPreference\(enabled\)[\s\S]*if matchesAppearanceSection/);
assert.match(read('Sources/Kumone/Core/CarPlay/CarPlayConnector.swift'),/applyPreference\(UserDefaults.standard.bool\(forKey: "carPlayEnabled"\)\)/);
const service=read(main+'java/com/antunes/app/CarBrowserService.java');
assert.match(service,/setSessionToken\(player.session.getSessionToken\(\)\)/);
assert.match(service,/!batch.owner.equals\(owner\(\)\)/);
assert.match(read(main+'AndroidManifest.xml'),/android:name=".CarBrowserService" android:exported="true" android:enabled="false"/);
console.log('PASS car settings, unavailable build, enable/disable, metadata filtering, 6000-track chunking and service wiring');

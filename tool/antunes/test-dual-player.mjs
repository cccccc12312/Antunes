import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const js=readFileSync(new URL('../../android/app/src/main/assets/app.js',import.meta.url),'utf8');
const slice=(from,to)=>{
  const a=js.indexOf(from),b=js.indexOf(to,a+1);
  assert(a>=0&&b>a);
  return js.slice(a,b);
};
const controls=new Map(),calls=[],levels=[];
const bars=[{style:{}},{style:{}}];
const chrome={classList:{contains:()=>false},querySelector:s=>s==='.rail-trigger'?null:s.includes('data-deck-progress')?bars[Number(s.match(/"(\d)"/)[1])]:{},querySelectorAll:()=>[]};
const inputs=Array.from({length:3},()=>({nextElementSibling:{}}));
const scope={
  prefs:{},icon:x=>x,dockIcon:id=>id,player:{},playbackIntent:0,tab:'library',selecting:false,picked:new Set(),renderID:0,chromeKey:'',
  pauseRequested:false,playbackRequestUntil:0,cover:()=>'',e:x=>x,syncPlayerEdge(){},
  button:(body,fn,cls,label)=>{controls.set(label,fn);return body;},
  round:(glyph,fn,label)=>{controls.set(label,fn);return glyph;},
  toast:text=>calls.push(text),native:async(op,args)=>{calls.push([op,{...args}]);return scope.player;},
  window:{KumoneNative:{deckVolume:(slot,value)=>levels[slot]=value},dispatchEvent(){}},
  document:{querySelectorAll:()=>inputs},showOverlay(){},CustomEvent:class{},
};
vm.createContext(scope);
vm.runInContext(slice('function railPosition','function renderAlternateDock')+slice('let dualSupported=false','function renderChrome()')+slice('function completePlaybackSnapshot','window.addEventListener(\'playback\''),scope);
for(const first of [null,false,true])for(const second of [null,false,true]){
  controls.clear();calls.length=0;scope.chromeKey='';
  scope.player={deck:1,mainDeck:0,dual:true,queue:second===null?[]:[{name:'B'}],index:0,deckPlaying:!!second,
    position:45,duration:90,level:.7,peer:{deck:0,track:first===null?null:{name:'A'},deckPlaying:!!first,position:10,duration:100,level:.7}};
  scope.renderDualDock(chrome,[['library','我的','user']]);
  assert(controls.has('展开板块')&&controls.has('关闭板块')&&controls.has('我的'));
  const loaded=[first,second].filter(x=>x!==null);
  const expected=loaded.length&&loaded.every(Boolean)?'全部暂停':'全部播放';
  assert(controls.has(expected));
  await controls.get(expected)();
  assert.deepEqual(calls[0],loaded.length?['control',{action:'both'}]:'请先选择歌曲');
  assert.equal(bars[0].style.transform,'scaleX(0.1)');
  assert.equal(bars[1].style.transform,'scaleX(0.5)');
}
assert(chrome.innerHTML.indexOf('>A<')<chrome.innerHTML.indexOf('>B<'));
scope.player.mainDeck=1;
scope.renderDualDock(chrome,[]);
assert(chrome.innerHTML.indexOf('>A<')>chrome.innerHTML.indexOf('>B<'));
scope.openDeckLevels();
inputs[2].value='100';inputs[2].oninput();
assert.deepEqual(levels,[.7,0]);
inputs[2].value='50';inputs[2].oninput();
assert.deepEqual(levels,[.7,.7]);
scope.player.queueRevision=8;
assert.equal(scope.completePlaybackSnapshot({deck:0,queueRevision:8,index:0}),null);
assert.equal(scope.completePlaybackSnapshot({deck:1,queueRevision:8,index:0}).queue,scope.player.queue);
console.log('PASS dual dock states, command dispatch, independent progress, roles, levels and queue identity');

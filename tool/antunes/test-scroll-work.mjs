import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const source=readFileSync(new URL('../../android/app/src/main/assets/app.js',import.meta.url),'utf8');
const section=(from,to)=>{
  const start=source.indexOf(from),end=source.indexOf(to,start+1);
  assert(start>=0&&end>start);
  return source.slice(start,end);
};
const player={queue:Array.from({length:2000},(_,id)=>({id})),index:3,queueRevision:4};
const snapshot=vm.runInNewContext(section('function completePlaybackSnapshot',"window.addEventListener('playback'")+';completePlaybackSnapshot',{player});
const tick={index:3,position:480,queueRevision:4};
assert.equal(snapshot(tick).queue,player.queue);
assert.equal(snapshot(tick).position,480);
for(const change of [{index:2},{fm:true},{queueRevision:5},{queueRevision:null}]){
  assert.equal(snapshot({...tick,...change}),null);
}
for(const full of [{queue:[]},{queue:[{id:1}],fm:true},{queue:player.queue,queueRevision:5}]){
  assert.equal(snapshot(full),full);
}

const context={callbacks:new Map([['7',()=>{}]])};
const cache=vm.runInNewContext(section('const tabViewCache=new Map()', 'function invalidateTabViews')+';({cacheTabView,tabViewCache})',context);
let serializations=0;
const page={hasChildNodes:()=>true,querySelector:()=>null,scrollTop:140,
  get innerHTML(){serializations++;return '<button data-call="7"></button>';}};
for(const route of ['playlist','localPlaylist','album','search','artist','rank','daily','downloads'])cache.cacheTabView(route,page);
assert.equal(serializations,0);
for(const route of ['home','explore','library']){
  cache.cacheTabView(route,page);
  const entry=cache.tabViewCache.get(route);
  assert.equal(entry.scrollTop,140);
  assert.equal(entry.bindings[0][1],context.callbacks.get('7'));
}

let reads=0,top=0,enabled=true;
const rows=Array.from({length:2000},(_,i)=>({
  getBoundingClientRect(){reads++;return {top:i*40,bottom:i*40+36};},
  style:{setProperty(k,v){this[k]=v;},removeProperty(k){delete this[k];}}
}));
const box={closest:()=>null,getElementsByClassName:()=>rows,getBoundingClientRect:()=>({top,bottom:top+420})};
const paint=vm.runInNewContext(section('const paintedFlowLines=', 'function applyTheme()')+';paintLyricFlow',{
  document:{querySelectorAll:()=>[box]},lyricStyle:()=>({lyricFlow:enabled}),
  lyricFlowRamp:()=>[[],[]],mixRgba:()=>[1,2,3,1],rgbaCss:()=> 'test'
});
let maxReads=0;
for(top of [0,36,19000,45678,79580,1000,10]){
  reads=0;paint();maxReads=Math.max(maxReads,reads);
  rows.forEach((row,i)=>assert.equal(!!row.style['--lf'],i*40+36>top&&i*40<top+420));
}
enabled=false;paint();
assert(rows.every(row=>!row.style['--lf']));
assert(maxReads<30);
console.log('PASS queue snapshots, tab cache and 2000-row viewport, peak measurements:',maxReads);

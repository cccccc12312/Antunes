import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const js=readFileSync(new URL('../../android/app/src/main/assets/app.js',import.meta.url),'utf8');
const start=js.indexOf('const bottomStyles='),end=js.indexOf('function miniPlayerHTML',start);
assert(start>0&&end>start);
const page={addEventListener(){},scrollTop:0},compact=[],requests=[];
let supported=false;
const scope={
  prefs:{},player:{dual:false},changing:false,overlayKind:'',chromeKey:'',tabsExpanded:false,dualExpanded:false,
  $:()=>page,savePrefs(){},renderChrome(){},errorToast:assert.fail,
  async changeDeck({enabled}){requests.push(enabled);if(supported)scope.player.dual=enabled;return supported;}
};
vm.createContext(scope);
vm.runInContext(js.slice(start,end),scope);
assert.equal(scope.bottomStyle(),'lyrics');
scope.prefs.lyricBar=false;
assert.equal(scope.bottomStyle(),'sections');
for(const style of ['vertical','safari','sections','lyrics','vertical']){
  await scope.chooseBottomStyle(style);
  assert.equal(scope.bottomStyle(),style);
}
assert.equal(requests.length,0);
await scope.chooseBottomStyle('dual');
assert.equal(scope.bottomStyle(),'vertical');
supported=true;
await scope.chooseBottomStyle('dual');
assert.equal(scope.bottomStyle(),'dual');
await scope.chooseBottomStyle('safari');
assert.equal(scope.bottomStyle(),'safari');
assert.deepEqual(requests,[true,true,false]);
scope.setSafariCompact=value=>compact.push(value);
for(const y of [0,8,18,26,33,34,33,27,0]){
  page.scrollTop=y;
  scope.watchSafariScroll({target:page});
}
assert.deepEqual(compact,[true,false]);
console.log('PASS five dock styles, legacy preferences, native acceptance, scroll threshold and reversal');

// Expanded vertical/dual rail collapses immediately on outside pointerdown without blocking underlying taps/scrolls.
for(const style of ['vertical-dock','dual-dock']){
  const classes=new Set([style]);
  const attrs={};
  const listeners=[];
  const trigger={closest:()=>chrome,setAttribute(k,v){attrs[k]=v;}};
  const chrome={
    classList:{
      contains:k=>classes.has(k),
      toggle(k,on){if(on)classes.add(k);else classes.delete(k);}
    },
    querySelector:s=>({'.rail-trigger':trigger})[s]
  };
  const rail={
    document:{addEventListener(type,fn,opts){listeners.push({type,fn,opts});}},
    $:()=>chrome,
    pressMoved:false
  };
  vm.runInNewContext(js.slice(js.indexOf('function expandRail('),js.indexOf('function dockSections(')),rail);
  rail.wireRail(trigger,null);
  assert.equal(listeners.length,1);
  assert.equal(listeners[0].type,'pointerdown');
  assert.equal(listeners[0].opts.capture,true);
  assert.equal(listeners[0].opts.passive,true);
  const onDown=listeners[0].fn;
  rail.expandRail(true);
  onDown({target:{closest:sel=>sel.includes('.tabs')?{}:null}});
  assert(classes.has('rail-open'));
  onDown({target:{closest:()=>null}});
  assert(!classes.has('rail-open'));
  assert.equal(attrs['aria-expanded'],'false');
  assert.equal(rail.pressMoved,false);
}
console.log('PASS vertical and dual outside pass-through dismissal');

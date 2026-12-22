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

import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {escapeHTML,track} from '../../android/app/src/main/assets/core.mjs';

const read=path=>readFileSync(new URL('../../'+path,import.meta.url),'utf8');
const app=read('android/app/src/main/assets/app.js');
const ios=read('Sources/Kumone/Features/Player/NowPlayingTrackDestinationLinks.swift');
assert.match(ios,/Menu \{[\s\S]*Section\("前往歌手"\)[\s\S]*Section\("前往专辑"\)[\s\S]*contentShape\(Rectangle\(\)\)/);
assert.doesNotMatch(ios,/UITapGestureRecognizer|CTLineGetStringIndexForPosition/);
assert.equal(app.match(/\$\{trackMetaTrigger\(\)\}/g).length,4);

let trigger,menu,destination;
const actions=[];
const player={index:0,queue:[]};
const context=vm.createContext({
  document:{addEventListener(){}},player,performance:{now:()=>20},npSwipeSuppressUntil:0,
  e:escapeHTML,icon:()=>'',bind:fn=>{trigger=fn;return '';},
  button:(label,action)=>{actions.push(action);return label;},
  openPopover:(title,rows,anchor)=>{menu={title,rows,anchor};},
  closePopover:()=>{menu=null;actions.length=0;},
  openTrackEntity:(song,kind,item)=>{destination=[kind,item];},
  openAlbumForTrack:song=>{destination=['album',song.album];}
});
vm.runInContext(app.slice(app.indexOf('function trackHasAlbumLink('),app.indexOf('function copyTextToClipboard('))+'\ntrackMetaTrigger()',context);
const tap=()=>trigger({target:{closest:()=>42}});
const artists=['甲','乙','丙','丁 & 戊'].map((name,i)=>({name,id:i+1}));
const album={id:88,name:'<专辑>'};
player.queue.push(track({ar:artists,al:album}),track({al:album}),track({ar:[artists[0]]}),track({}));
tap();
assert.equal(menu.anchor,42);
assert.equal(menu.title,'前往歌手');
assert.match(menu.rows,/丁 &amp; 戊.*前往专辑.*&lt;专辑&gt;/);
assert.equal(actions.length,5);
actions[3]();
assert.deepEqual(destination,['artist',artists[3]]);
assert.equal(menu,null);
player.index=1;
tap();
assert.equal(menu.title,'前往专辑');
actions[0]();
assert.deepEqual(destination,['album',album]);
player.index=2;
tap();
assert.equal(actions.length,1);
assert.doesNotMatch(menu.rows,/前往专辑/);
actions[0]();
player.index=3;
tap();
assert.equal(menu,null);
console.log('PASS track metadata menu and destinations');

import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import vm from 'node:vm';

if (process.argv[2] !== '--live') {
  const root = process.argv[2] || resolve(import.meta.dirname, '../..');
  const read = f => readFileSync(resolve(root,f),'utf8');
  const android=read('android/app/src/main/assets/app.js'), ios=read('Sources/Kumone/Features/Detail/GradientCollectionPage.swift');
  const extract=(text,from,to)=>text.slice(text.indexOf(from),text.indexOf(to,text.indexOf(from)));
  const actions=[],calls=[];
  const button=(_,action,cls,aria)=>`<button data-test="${actions.push(action)-1}" class="${cls}" aria-label="${aria}"></button>`;
  const player={mode:'list'};
  const context={
    player,route:{},isOwnPlaylist:()=>false,activePlatform:()=>'netease',isNeteaseLikedPlaylist:()=>false,
    playlistDescriptionButton:()=>'',collectionDescriptionButton:()=>'',playlistSelectionButton:()=>'',playlistDownloadButton:()=>'',playlistHasRanks:()=>false,
    playlistRowsHTML:()=>'',tracksHTML:()=>'',playlistLocateButton:()=>'',toggleGradientSearch(){},
    e:String,imageURL:x=>x,coverSize:()=>960,icon:x=>x,cover:()=>'',count:String,button,
    round:(name,action,aria,cls)=>button(name,action,'round '+cls,aria),
    play:(items,index)=>calls.push(['play',items,index]),
    setMode:mode=>{player.mode=mode;calls.push(['mode',mode]);},
    toast:message=>calls.push(['toast',message]),
    document:{querySelectorAll:()=>[]},Math:{random:()=>.75,floor:Math.floor,max:Math.max}
  };
  vm.runInNewContext(extract(android,'function toggleCollectionShuffle(', 'function syncCollectionShuffle(')
    +extract(android,'function gradientCollectionHTML(','// ── 横屏 Cover Flow'),context);
  const info={id:1,name:'Fixture'}, tracks=[{id:10},{id:11},{id:12}];
  for (const kind of ['playlist','album']) {
    for (const queue of [tracks,[]]) {
      player.mode='list';calls.length=0;
      const html=context.gradientCollectionHTML(info,queue,kind);
      const top=extract(html,'class="collection-top-actions"','class="collection-coverflow"');
      const buttons=[...top.matchAll(/data-test="(\d+)" class="([^"]*)" aria-label="([^"]+)"/g)];
      assert.deepEqual(buttons.map(m=>m[3]),['随机播放','播放全部','收藏',kind==='playlist'?'歌单内搜索':'专辑内搜索']);
      const [shuffle,play]=buttons;
      assert.equal(shuffle[2].includes('glass'),play[2].includes('glass'));
      actions[Number(shuffle[1])]();
      assert.deepEqual(calls,queue.length?[['mode','shuffle'],['play',tracks,2]]:[['toast','暂无可播放歌曲']]);
      const portrait=extract(html,'class="collection-pills"','class="collection-list"');
      assert.equal(portrait.includes('aria-label="随机播放"'),kind==='playlist');
      if(kind==='playlist')assert.match(portrait,/aria-label="播放全部"[\s\S]*?aria-label="随机播放"/);
    }
  }
  assert.match(android,/pills\.prepend\(btn\)/,'locator remains the first toolbar button');
  const toolbar=extract(ios,'ToolbarItemGroup(placement: .topBarTrailing)','.task(id:');
  assert.match(toolbar,/action: locateCurrent[\s\S]*?action: shuffle[\s\S]*?action: play[\s\S]*?favorite\?\(\)/);
  assert.equal([...toolbar.matchAll(/Button\(action: shuffle\)/g)].length,1);
  assert.match(extract(ios,'private var actionPills','private func playPillSurface'),/action: play[\s\S]*?CollectionShuffleButton/);
  console.log('PASS: Android playlist and album shuffle callbacks, portrait preservation, iOS locate / shuffle / play toolbar order');
} else {
  const {connect}=await import('./cdp.mjs');
  const c=await connect();
  const resize=(width,height)=>c.call('Emulation.setDeviceMetricsOverride',{width,height,deviceScaleFactor:1,mobile:true});
  const title=process.env.COLLECTION_TITLE || '跑十万里找你喜欢的音乐';
  const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));
  async function wait(expression){
    for(let i=0;i<100;i++){if(await c.evaluate(expression))return;await sleep(80);}
    throw Error('Cover Flow fixture did not load');
  }
  try{
    await resize(915,412);
    await wait(`!!document.querySelector('#page .collection-coverflow .cf-stage') || [...document.querySelectorAll('#page .list-row strong')].some(el=>el.textContent===${JSON.stringify(title)})`);
    await c.evaluate(`(()=>{if(!document.querySelector('#page .cf-stage'))[...document.querySelectorAll('#page .list-row strong')].find(el=>el.textContent===${JSON.stringify(title)})?.closest('button')?.click();})()`);
    await wait("!!document.querySelector('#page .has-cover-flow .cf-title')");
    for(const [width,height] of [[915,412],[660,360],[390,844]]){
      await resize(width,height);
      await wait(width>height?"!!document.querySelector('#page .has-cover-flow .cf-title')":"!!document.querySelector('#page .collection-pills')&&!document.querySelector('#page .has-cover-flow')");
      const state=await c.evaluate(`(()=>{
        const visible=selector=>[...document.querySelectorAll(selector)].filter(e=>e.offsetWidth>0&&e.offsetHeight>0);
        const order=visible('#page .collection-top-actions button').map(e=>e.getAttribute('aria-label'));
        const shuffle=visible('#page .collection-top-pills .collection-shuffle')[0],play=visible('#page .collection-top-pills .collection-play')[0];
        const a=shuffle?.getBoundingClientRect(),b=play?.getBoundingClientRect(),title=document.querySelector('#page .cf-title')?.getBoundingClientRect();
        const hit=a&&document.elementFromPoint(a.left+a.width/2,a.top+a.height/2)?.closest('button');
        return {order,x:a?.left,y:a?.top,playX:b?.left,playY:b?.top,titleRight:title?.right,shuffleGlass:shuffle?.classList.contains('glass'),hit:!!shuffle&&hit===shuffle,
          portraitShuffle:visible('#page .collection-pills .collection-shuffle').length};
      })()`);
      console.log(`${width}x${height} ${JSON.stringify(state)}`);
      if(width>height){
        const i=state.order.indexOf('播放全部');
        assert.equal(state.order[i-1],'随机播放','Toolbar shuffle must be directly to the left of Play');
        if(state.order.includes('定位当前歌曲'))assert.equal(state.order[i-2],'定位当前歌曲');
        assert(state.x<state.playX&&Math.abs(state.y-state.playY)<1&&state.titleRight<state.x&&state.shuffleGlass&&state.hit);
      }else{
        assert(!state.order.includes('随机播放'));
        assert.equal(state.portraitShuffle,1);
      }
    }
    console.log('PASS: Android emulator Cover Flow shuffle is left of Play at two landscape widths; portrait unchanged');
  }finally{
    await c.call('Emulation.clearDeviceMetricsOverride');
    c.close();
  }
}

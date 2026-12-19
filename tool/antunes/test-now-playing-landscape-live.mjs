import assert from 'node:assert/strict';
import {connect} from './cdp.mjs';

const c=await connect(), sleep=ms=>new Promise(r=>setTimeout(r,ms));
const metrics=(width,height)=>c.call('Emulation.setDeviceMetricsOverride',{width,height,deviceScaleFactor:1,mobile:true});
const tap=async selector=>{
  const p=await c.evaluate(`(()=>{const r=document.querySelector(${JSON.stringify(selector)})?.getBoundingClientRect();return r&&{x:r.x+r.width/2,y:r.y+r.height/2};})()`);
  assert(p&&p.x>0&&p.y>0,selector);
  await c.call('Input.dispatchTouchEvent',{type:'touchStart',touchPoints:[p]});
  await c.call('Input.dispatchTouchEvent',{type:'touchEnd',touchPoints:[]});
};
try{
  await metrics(412,915);await sleep(150);
  await c.evaluate("if(!document.querySelector('.now-playing'))document.querySelector('.mini-info')?.click()");
  await sleep(400);
  const initial=await c.evaluate("document.querySelector('#np-visual')?.classList.contains('lyrics')");
  assert.notEqual(initial,undefined,'open a track before running the layout test');
  const apple=await c.evaluate("!!document.querySelector('.np-apple-music')");
  for(const [width,height] of [[900,400],[667,375],[568,320]]){
    await metrics(width,height);await sleep(550);
    const state=await c.evaluate(`(()=>{
      const q=s=>document.querySelector(s), rect=s=>q(s).getBoundingClientRect();
      const art=rect('.np-land-cover'),meta=rect('.np-land-meta'),left=rect('.np-land-transport'),right=rect('.np-land-tools'),stage=rect('.np-am-stage,#np-pager');
      const ids=s=>[...q(s).children].map(b=>b.dataset.transport);
      return {
        split:art.right<stage.left&&art.bottom<meta.top&&meta.bottom<=innerHeight,
        corners:Math.abs(left.right-stage.right)<1&&Math.abs(right.right-stage.right)<1&&
          right.bottom<stage.height/2&&Math.abs(left.top+left.height/2-meta.top-meta.height/2)<1,
        fullHeight:Math.abs(rect('.np-page.lyrics-mode').top)<1&&Math.abs(rect('.np-page.lyrics-mode').bottom-innerHeight)<1,
        passthrough:!!document.elementFromPoint(stage.left+stage.width/2,innerHeight/2)?.closest('.np-page.lyrics-mode'),
        tappable:[...document.querySelectorAll('.np-land-controls button')].every(button=>{
          const r=button.getBoundingClientRect();
          return r.left>=stage.left-1&&r.right<=innerWidth&&r.width>=28&&
            document.elementFromPoint(r.left+r.width/2,r.top+r.height/2)?.closest('button')===button;
        }),
        transport:ids('.np-land-transport'),tools:ids('.np-land-tools'),
        lyrics:q('#np-visual').classList.contains('lyrics'),
        hidden:[...document.querySelectorAll('.np-seek,.np-am-volume,.np-bottom,.np-controls,.np-dots')].every(n=>!n.getClientRects().length),
        ring:q('.np-land-ring').getBoundingClientRect().width===art.width,
        expected:q('.np-bottom-custom')?.dataset.bottomActions.split(' ').filter(k=>k!=='lyrics')
      };
    })()`);
    assert(state.split&&state.corners&&state.fullHeight&&state.passthrough&&state.tappable&&state.lyrics&&state.hidden&&state.ring,JSON.stringify(state));
    assert.deepEqual(state.transport.slice(1),['toggle','next']);
    assert(['previous','trash'].includes(state.transport[0]));
    assert.deepEqual(state.tools,apple?['soundEffects','playMode','comments','queue']:state.expected);
  }
  const target=apple?'queue':'comments';
  const selector='.np-land-tools [data-transport='+target+']';
  if(await c.evaluate("!!document.querySelector('"+selector+"')")){
    for(const pressed of ['true','false']){
      await tap(selector);await sleep(650);
      assert.equal(await c.evaluate("document.querySelector('"+selector+"').getAttribute('aria-pressed')"),pressed);
    }
  }
  await metrics(412,915);await sleep(500);
  assert(await c.evaluate("!document.querySelector('.np-land-controls').getClientRects().length&&!!document.querySelector('.np-seek').getClientRects().length"));
  assert.equal(await c.evaluate("document.querySelector('#np-visual').classList.contains('lyrics')"),initial);
  console.log('PASS: '+(apple?'Apple Music':'default')+' landscape layout, panel switching and portrait restoration');
}catch(error){
  console.log('FAIL: '+error.message.split('\n')[0]);
  process.exitCode=1;
}finally{
  await c.call('Emulation.clearDeviceMetricsOverride').catch(()=>{});
  c.close();
}

import assert from 'node:assert/strict';
import {connect} from './cdp.mjs';

const c=await connect();
try {
  // Exercise the actual WebView modules without changing playback or preferences.
  const result=await c.evaluate(`(async()=>{
    const {suppliedReadings,fillReadings}=await import('https://app.kumone.local/pronunciation.mjs');
    const texts=['今日は晴れです。','안녕하세요','我哋今日好開心','東京へ行く','Hello','한국어'];
    const lines=texts.map((text,i)=>({text,at:i*400}));
    const plan=lyricReadingPlan(texts,'',false);
    const supplied=suppliedReadings(lines,{
      romalrc:{lyric:'[00:01.20]old\\n[00:02.00]provided'},
      yromalrc:{lyric:'[1200,350](1200,350,0)timed'}
    });
    const auto=await fillReadings(lines,supplied,plan);
    const han=['你好'];
    const manual=await fillReadings([{text:han[0],at:0}],[null],lyricReadingPlan(han,'',true));
    return {readings:auto.map(r=>r?.text??null),manual:manual[0]?.text,
      plain:lyricReadingPlan(han,'',false),yue:lyricReadingPlan(han,'粤语版',false),
      ja:lyricReadingPlan(['東京'],'日语版',false)};
  })()`);
  assert.deepEqual(result.readings,['kyō wa hare desu.','annyeonghaseyo','ngo5 dei6 gam1 jat6 hou2 hoi1 sam1','timed',null,'provided']);
  assert.equal(result.manual,'nei5 hou2');
  assert.deepEqual(result.plain,['han']);
  assert.deepEqual(result.yue,['yue']);
  assert.deepEqual(result.ja,['ja']);
  console.log('PASS: WebView Japanese, Korean, Jyutping, language hints and partial timed readings');
}finally{c.close();}

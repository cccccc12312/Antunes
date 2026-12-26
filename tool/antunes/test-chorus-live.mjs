import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {connect} from './cdp.mjs';

const source=readFileSync(new URL('../../android/app/src/main/assets/app.js',import.meta.url),'utf8');
const section=source.slice(source.indexOf('const CHORUS_RING_PATH='),source.indexOf('function setupSeek()'));
const c=await connect();
try{
  // Reuse the WebView's live modules. Isolate controls and bridge fixtures from playback.
  const result=await c.evaluate(`(async()=>{
    const {fetchKugouChorus,parseKugouChorus}=await import('./chorus.mjs');
    const {aggRawArtists,aggNormKey,aggTrackDurationMs}=await import('./track-matching.mjs');
    const root=document.createElement('div'), $=s=>root.querySelector(s);
    root.innerHTML='<input type="range" id="seek" max="200000"><svg class="np-land-ring"><g class="chorus-ranges"></g><g class="chorus-dots"></g></svg>';
    const prefs={chorusPositioning:'region'},lyrics=[],api=async()=>({});
    const hash='A'.repeat(32), sample={name:'测试',artist:'样本',duration:200000};
    const response={status:1,data:[{start_time:'',end_time:''},{start_time:'76700',end_time:'137000'}]};
    const calls=[];
    const native=async(method,args)=>{
      calls.push(method);
      if(method==='extraSearch')return {songs:[
        {name:'测试 (Live)',artists:'样本',duration:200000,kugouHash:'B'.repeat(32)},
        {name:'测试',artists:'另一位',duration:200000,kugouHash:'C'.repeat(32)},
        {name:'测试',artists:'样本',duration:200500,kugouHash:hash}]};
      return args.hashes.join()===hash?response:{};
    };
    ${section}
    const controls=[];
    for(const platform of ['qq','qishui','bodian','kugou','netease']){
      await loadChorus({...sample,id:5,platform,kugouHash:platform==='kugou'?hash:null});
      controls.push([$('.np-seek-chorus-dot')?.style.left,$('.chorus-range')!=null,snapChorusFraction(.384,200000,.01).ms]);
    }
    const block=['第一行测试','第二行测试','第三行测试'];
    const times=[18000,22000,26000,78000,82000,86000];
    chorusSegments=[];chorusLyrics=lyrics;lyricChorusKey=chorusTrackKey;
    lyricChorus=estimateLyricChorus([...block,...block],times,100000);
    const starts=normalizedChorusEntries(100000).map(x=>x.startMs);
    chorusTrackKey='changed';
    const stale=normalizedChorusEntries(100000);
    return {controls,calls,starts,stale,invalid:parseKugouChorus(response,120000),
      noise:estimateLyricChorus(Array(6).fill('单行重复'),times,100000)};
  })()`);
  assert.deepEqual(result.controls,Array(5).fill(['38.35%',true,76700]));
  assert.equal(result.calls.filter(s=>s==='extraSearch').length,4);
  assert.deepEqual(result.starts,[18000,78000]);
  for(const key of ['stale','invalid','noise'])assert.deepEqual(result[key],[]);
  console.log('PASS: five catalogue routes, edition and artist checks, marker/range, ring, snapping, repeat fallback and stale result rejection (fixture bridge)');
}finally{c.close();}

import './chorus.js';
import {aggRawArtists,aggSameSong,aggTrackDurationMs} from './track-matching.mjs';

export function parseKugouChorus(res,duration){
  if(res?.status!==1||!Array.isArray(res.data))return [];
  for(const row of res.data){
    if(!/^\d+$/.test(row?.start_time)||!/^\d+$/.test(row?.end_time))continue;
    const startTime=Number(row.start_time),end=Number(row.end_time);
    if(!Number.isSafeInteger(end)||end<=startTime||duration>0&&(startTime>=duration||end>duration+1000))continue;
    return [{startTime,endTime:duration>0?Math.min(end,duration):end}];
  }
  return [];
}

export async function fetchKugouChorus(t,native){
  const duration=aggTrackDurationMs(t);
  let hashes=[t.kugouHash].filter(h=>/^[a-f0-9]{32}$/i.test(h));
  try{
    if(!hashes.length){
      const artist=aggRawArtists(t)[0];
      if(!artist||!t.name)return [];
      const result=await native('extraSearch',{query:t.name+' '+artist,type:1,limit:12,platform:'kugou'});
      const delta=x=>aggTrackDurationMs(x)&&duration?Math.abs(aggTrackDurationMs(x)-duration):Infinity;
      hashes=(result?.songs||[]).map(x=>({...x,artist:typeof x.artists==='string'?x.artists:x.artist}))
        .filter(x=>x.kugouHash&&aggRawArtists(x).length&&aggSameSong(t,x))
        .sort((a,b)=>delta(a)-delta(b)).map(x=>x.kugouHash).slice(0,2);
    }
    if(!hashes.length)return [];
    return parseKugouChorus(await native('kugouChorus',{hashes}),duration);
  }catch{return [];}
}

import './lyric-readings.js';
import {parseLyrics,parseVerbatim} from './core.mjs';

// Mutual nearest timestamps keep one reading from being reused on two fast lines.
export function suppliedReadings(lines,payload){
  const result=Array(lines.length).fill(null);
  function closest(rows,time){
    let lo=0,hi=rows.length;
    while(lo<hi){
      const mid=(lo+hi)>>1;
      if(rows[mid].at<time)lo=mid+1;else hi=mid;
    }
    return lo && (lo===rows.length || time-rows[lo-1].at<=rows[lo].at-time)?lo-1:lo;
  }
  for(const body of [payload.yromalrc?.lyric,payload.romalrc?.lyric]){
    if(!body||!lines.length)continue;
    const verbatim=parseVerbatim(body);
    const rows=(verbatim.length?verbatim:parseLyrics(body)).filter(r=>r.text.trim());
    rows.forEach((r,i)=>{
      const j=closest(lines,r.at);
      if(!result[j] && Math.abs(lines[j].at-r.at)<1500 && closest(rows,lines[j].at)===i && r.text.trim()!==lines[j].text.trim())result[j]=r;
    });
  }
  return result;
}

let japanese;
async function japaneseReader(){
  const [{openModel,read},{default:data}]=await Promise.all([import('./kirimoji/index.js'),import('./kirimoji/models/m.js')]);
  const model=await openModel(data);
  return text=>read(model,text,{script:'latin'});
}
export async function fillReadings(lines,provided,plan){
  const result=provided.slice();
  await Promise.all(['ja','ko','yue','nan'].map(async language=>{
    if(!plan.some((kind,i)=>kind===language&&!provided[i]))return;
    try{
      if(language==='ko')await import('./koroman.js');
      if(language==='yue')await import('./jyutping.js');
      if(language==='nan')await import('./tailo.js');
      const convert=language==='ja'?await (japanese??=japaneseReader()):text=>globalThis.lyricReading(text,language);
      const cache=new Map();
      for(const [i,line] of lines.entries()){
        if(provided[i]||plan[i]!==language)continue;
        if(!cache.has(line.text))cache.set(line.text,convert(line.text));
        const text=cache.get(line.text);
        if(text && text!==line.text)result[i]={at:line.at,text};
      }
    }catch(error){
      if(language==='ja')japanese=null;
      console.warn('注音加载失败',language,error);
    }
  }));
  return result;
}

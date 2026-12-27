package com.antunes.app;

import android.media.*;
import android.net.Uri;
import android.os.SystemClock;
import androidx.media3.datasource.DataSpec;
import androidx.media3.datasource.cache.*;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.function.BooleanSupplier;

/** Android fallback for the Core ML front end. No upstream or additional song files.
 * The detector sees only a bounded local PCM window. Uncertain pulses disable tempo matching. */
final class MixTempo {
    private static final class Cached extends MediaDataSource {
        final SimpleCache cache;
        final String key;
        final long size;
        Cached(SimpleCache c,String k) throws IOException {
            cache=c;key=k;size=ContentMetadata.getContentLength(c.getContentMetadata(k));
            if(size<=0)throw new IOException("unknown length");
        }
        public long getSize(){return size;}
        public void close(){}
        public int readAt(long pos,byte[] bytes,int off,int len) throws IOException {
            if(pos<0||pos>=size)return -1;
            int n=(int)Math.min(len,size-pos);
            if(n==0)return 0;
            if(!cache.isCached(key,pos,n))return -1;
            CacheDataSource ds=new CacheDataSource(cache,null);
            try{
                ds.open(new DataSpec.Builder().setUri(Uri.parse("cache://mix")).setKey(key).setPosition(pos).setLength(n).build());
                return ds.read(bytes,off,n);
            }finally{ds.close();}
        }
    }
    static final class Analysis {
        final double bpm,energy;
        final long introSkipMs;
        Analysis(double bpm,long introSkipMs){this(bpm,introSkipMs,0);}
        Analysis(double bpm,long introSkipMs,double energy){this.bpm=bpm;this.introSkipMs=introSkipMs;this.energy=energy;}
    }
    static double bpm(SimpleCache cache,String url,String key,boolean tail,BooleanSupplier valid){
        return analyze(cache,url,key,tail,0.42,false,valid).bpm;
    }
    static Analysis analyze(SimpleCache cache,String url,String key,boolean tail,double minConfidence,boolean detectIntro,BooleanSupplier valid){
        return analyze(cache,url,key,tail,minConfidence,detectIntro,valid,null);
    }
    static Analysis localStyleSample(android.content.Context context,String url,BooleanSupplier valid) {
        return analyze(null,url,null,false,.42,false,valid,context);
    }
    private static Analysis analyze(SimpleCache cache,String url,String key,boolean tail,double minConfidence,
                                    boolean detectIntro,BooleanSupplier valid,android.content.Context local) {
        if(url==null||!valid.getAsBoolean())return new Analysis(0,0);
        MediaExtractor e=new MediaExtractor();
        MediaCodec decoder=null;
        try{
            Uri uri=Uri.parse(url);
            if("file".equals(uri.getScheme()))e.setDataSource(uri.getPath());
            else if(local!=null && "content".equals(uri.getScheme())) e.setDataSource(local,uri,null);
            else if(local!=null) return new Analysis(0,0);
            else e.setDataSource(new Cached(cache,key==null?url:key));
            int index=0;
            while(index<e.getTrackCount()&&!e.getTrackFormat(index).getString(MediaFormat.KEY_MIME).startsWith("audio/"))index++;
            if(index==e.getTrackCount())return new Analysis(0,0);
            e.selectTrack(index);
            MediaFormat f=e.getTrackFormat(index);
            if(local!=null && f.containsKey(MediaFormat.KEY_DURATION))
                e.seekTo(Math.min(45_000_000L,f.getLong(MediaFormat.KEY_DURATION)/4),MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
            if(tail&&f.containsKey(MediaFormat.KEY_DURATION))e.seekTo(Math.max(0,f.getLong(MediaFormat.KEY_DURATION)-24000000L),MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
            decoder=MediaCodec.createDecoderByType(f.getString(MediaFormat.KEY_MIME));
            decoder.configure(f,null,null,0);decoder.start();
            int rate=f.getInteger(MediaFormat.KEY_SAMPLE_RATE),ch=f.getInteger(MediaFormat.KEY_CHANNEL_COUNT);
            int samples=0,count=0,loudFrames=0,introStartFrame=-1;
            double sum=0,last=0,energySum=0,peak=0;
            double[] onset=new double[1600];
            MediaCodec.BufferInfo info=new MediaCodec.BufferInfo();
            long deadline=SystemClock.elapsedRealtime()+5000;
            while(valid.getAsBoolean()&&count<onset.length&&SystemClock.elapsedRealtime()<deadline){
                int in=decoder.dequeueInputBuffer(2000);
                if(in>=0){
                    int n=e.readSampleData(decoder.getInputBuffer(in),0);
                    if(n<0)break;
                    decoder.queueInputBuffer(in,0,n,e.getSampleTime(),0);e.advance();
                }
                int out=decoder.dequeueOutputBuffer(info,2000);
                if(out==MediaCodec.INFO_OUTPUT_FORMAT_CHANGED){
                    MediaFormat pcm=decoder.getOutputFormat();
                    rate=pcm.getInteger(MediaFormat.KEY_SAMPLE_RATE);ch=pcm.getInteger(MediaFormat.KEY_CHANNEL_COUNT);
                    if(pcm.getInteger(MediaFormat.KEY_PCM_ENCODING,AudioFormat.ENCODING_PCM_16BIT)!=AudioFormat.ENCODING_PCM_16BIT)return new Analysis(0,0);
                }else if(out>=0){
                    ByteBuffer buf=decoder.getOutputBuffer(out).order(ByteOrder.nativeOrder());
                    if(ch<1||rate<100)return new Analysis(0,0);
                    for(int i=info.offset;i+2<=info.offset+info.size&&count<onset.length;i+=2*ch){
                        double v=buf.getShort(i)/32768.0;sum+=v*v;
                        if(++samples>=rate/100){
                            double energy=Math.log1p(1000*sum/samples);
                            if(!tail&&detectIntro&&introStartFrame<0){
                                if(energy>0.08){
                                    if(++loudFrames>=8)introStartFrame=Math.max(0,count-7);
                                }else loudFrames=0;
                            }
                            energySum+=energy;peak=Math.max(peak,energy);
                            onset[count++]=Math.max(0,energy-last);last=energy;sum=0;samples=0;
                        }
                    }
                    decoder.releaseOutputBuffer(out,false);
                }
            }
            long skipMs=(!tail&&detectIntro&&introStartFrame>30)?Math.min(15_000L,introStartFrame*10L):0L;
            return new Analysis(estimate(onset,count,minConfidence),skipMs, count>=800 && peak>0 ? energySum/count/peak : 0);
        }catch(Exception ignored){return new Analysis(0,0);}
        finally{if(decoder!=null)decoder.release();e.release();}
    }
    static double estimate(double[] x,int n){return estimate(x,n,0.42);}
    static double estimate(double[] x,int n,double minConfidence){
        if(n<800)return 0;
        double best=0;int lag=0;
        for(int d=33;d<=86;d++){
            double xy=0,xx=0,yy=0;
            for(int k=d;k<n;k++){xy+=x[k]*x[k-d];xx+=x[k]*x[k];yy+=x[k-d]*x[k-d];}
            double score=xy/Math.sqrt(xx*yy+1e-12);
            if(score>best){best=score;lag=d;}
        }
        return best>=minConfidence?6000.0/lag:0;
    }
    // MeloX AutoMixTransitionPlanner: octave alignment and configurable max bound.
    static double ratio(double a,double b){return ratio(a,b,0.05);}
    static double ratio(double a,double b,double maxAdjustment){
        if(!(a>0&&b>0))return 1;
        double aligned=b;
        for(double x:new double[]{b/2,b*2})if(Math.abs(a-x)<Math.abs(a-aligned))aligned=x;
        double rate=a/aligned;
        return Math.abs(rate-1)<=maxAdjustment?rate:1;
    }
}

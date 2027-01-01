package com.antunes.app;

import android.content.Context;
import android.os.SystemClock;
import androidx.media3.common.C;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.DefaultAudioSink;
import androidx.media3.exoplayer.audio.TeeAudioProcessor;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Arrays;

// Coda AudioSpectrum: 1024-sample Hann FFT, 50% overlap. The first four bands
// detect attacks; only the six background bands drive the artwork lenses.
final class ArtworkSpectrum implements TeeAudioProcessor.AudioBufferSink {
    // Some cover CDNs do not send CORS headers. Only the current track's own
    // artwork can be returned here, not an arbitrary URL supplied by the page.
    static String cover() throws Exception {
        PlaybackService.Engine service=PlaybackService.current;
        if(service==null)return "";
        org.json.JSONObject track=service.queue.optJSONObject(service.index);
        if(track==null)return "";
        String raw=track.optString("cover");
        if(raw.isEmpty()&&track.optJSONObject("album")!=null)raw=track.optJSONObject("album").optString("picUrl");
        if(!raw.startsWith("https://")&&!raw.startsWith("http://"))return "";
        java.net.URL url=new java.net.URL(raw.replaceFirst("^http:","https:"));
        java.net.HttpURLConnection c=(java.net.HttpURLConnection)url.openConnection();
        c.setConnectTimeout(6000); c.setReadTimeout(9000);
        c.setRequestProperty("Referer","https://music.163.com/");
        try(java.io.InputStream in=c.getInputStream()){
            byte[] data=Compat.readNBytes(in,10*1024*1024+1);
            if(data.length>10*1024*1024)return "";
            android.graphics.BitmapFactory.Options o=new android.graphics.BitmapFactory.Options();
            o.inJustDecodeBounds=true;
            android.graphics.BitmapFactory.decodeByteArray(data,0,data.length,o);
            int max=Math.max(o.outWidth,o.outHeight);
            o.inJustDecodeBounds=false;
            o.inSampleSize=1;
            while(max/o.inSampleSize>640)o.inSampleSize*=2;
            android.graphics.Bitmap bmp=android.graphics.BitmapFactory.decodeByteArray(data,0,data.length,o);
            if(bmp==null)return "";
            java.io.ByteArrayOutputStream out=new java.io.ByteArrayOutputStream();
            bmp.compress(android.graphics.Bitmap.CompressFormat.PNG,100,out);
            bmp.recycle();
            if(service!=PlaybackService.current||track!=service.queue.optJSONObject(service.index))return "";
            return "data:image/png;base64,"+android.util.Base64.encodeToString(out.toByteArray(),android.util.Base64.NO_WRAP);
        } finally { c.disconnect(); }
    }

    private static volatile long requestedUntil;
    private static final float[] published = new float[8];
    private static long sampleAt, peakAt;
    static String read() {
        long now=SystemClock.elapsedRealtime();
        requestedUntil=now+300;
        synchronized(published) {
            if(now-sampleAt>150) Arrays.fill(published,0);
            if(now-peakAt>150) published[6]=published[7]=0;
            String result=Arrays.toString(published);
            published[6]=published[7]=0;
            return result;
        }
    }

    private final PlaybackService.Engine owner;
    static DefaultRenderersFactory renderers(PlaybackService.Engine context) {
        return new DefaultRenderersFactory(context) {
            @Override protected AudioSink buildAudioSink(Context ctx, boolean floats, boolean params) {
                return new DefaultAudioSink.Builder(ctx)
                    .setEnableFloatOutput(floats).setEnableAudioTrackPlaybackParams(params)
                    .setAudioProcessors(new AudioProcessor[]{new TeeAudioProcessor(new ArtworkSpectrum(context))})
                    .build();
            }
        };
    }

    private static final int N=1024;
    private static final int[][] BANDS={
        {60,250,-44,-20},{250,800,-46,-26},{800,2500,-62,-36},{2500,8000,-72,-50},
        {40,120,-44,-18},{120,300,-44,-20},{300,800,-46,-26},{800,2000,-60,-34},
        {2000,5000,-68,-44},{5000,12000,-76,-54}
    };
    private final float[] ring=new float[N],win=new float[N],re=new float[N],im=new float[N],
        cos=new float[N/2],sin=new float[N/2],mag=new float[N/2],previous=new float[N/2],
        compressed=new float[N/2],lo=new float[10],hi=new float[10],level=new float[10],
        average=new float[4],deviation=new float[4],cooldown=new float[4];
    private int rate,channels,encoding,fill;
    private boolean primed;
    private long last;

    private ArtworkSpectrum(PlaybackService.Engine owner){
        this.owner=owner;
        for(int i=0;i<N;i++){
            double a=2*Math.PI*i/N;
            win[i]=(float)(Math.sqrt(2.0/3)*(1-Math.cos(a)));
            if(i<N/2){cos[i]=(float)Math.cos(a);sin[i]=(float)-Math.sin(a);}
        }
    }
    @Override public void flush(int sampleRateHz,int channelCount,int pcmEncoding){
        rate=sampleRateHz;channels=channelCount;encoding=pcmEncoding;
        fill=0;primed=false;
        Arrays.fill(level,0);Arrays.fill(previous,0);Arrays.fill(deviation,0);Arrays.fill(cooldown,0);
        for(int i=0;i<10;i++){lo[i]=BANDS[i][2];hi[i]=BANDS[i][3];}
    }
    @Override public void handleBuffer(ByteBuffer buffer){
        long now=SystemClock.elapsedRealtime();
        if(owner!=PlaybackService.current||now>requestedUntil||rate<=0||channels<=0)return;
        int bytes=encoding==C.ENCODING_PCM_16BIT?2:encoding==C.ENCODING_PCM_FLOAT?4:0;
        if(bytes==0)return;
        if(now-last>300)flush(rate,channels,encoding);
        last=now;
        // Tee supplies a read-only view. Absolute reads preserve its position.
        ByteBuffer src=buffer.order(ByteOrder.nativeOrder());
        int stride=bytes*channels;
        for(int i=src.position();i<=src.limit()-stride;i+=stride){
            int right=channels>1?i+bytes:i;
            float x=bytes==2?(src.getShort(i)+src.getShort(right))/65536f:(src.getFloat(i)+src.getFloat(right))*.5f;
            ring[fill++]=Float.isFinite(x)?x:0;
            if(fill==N){
                analyze(now);System.arraycopy(ring,N/2,ring,0,N/2);fill=N/2;
            }
        }
    }
    private static float ease(float dt,double seconds){return (float)(1-Math.exp(-dt/seconds));}
    private void analyze(long now){
        for(int i=0;i<N;i++){int j=Integer.reverse(i)>>>22;re[j]=ring[i]*win[i];im[j]=0;}
        for(int n=2;n<=N;n*=2)for(int base=0;base<N;base+=n)for(int i=0;i<n/2;i++){
            int a=base+i,b=a+n/2,k=i*N/n;
            float x=cos[k]*re[b]-sin[k]*im[b],y=cos[k]*im[b]+sin[k]*re[b];
            re[b]=re[a]-x;im[b]=im[a]-y;re[a]+=x;im[a]+=y;
        }
        for(int i=0;i<N/2;i++){
            mag[i]=(float)Math.sqrt(re[i]*re[i]+im[i]*im[i])/N;
            compressed[i]=(float)Math.log1p(mag[i]*1000);
        }
        float dt=(N/2f)/rate,bass=0,melody=0;
        for(int i=0;i<10;i++){
            int start=Math.max(1,BANDS[i][0]*N/rate),end=Math.min(N/2-1,BANDS[i][1]*N/rate);
            if(start>end)continue;
            float sum=0,flux=0;
            for(int k=start;k<=end;k++){
                sum+=mag[k];if(i<4)flux+=Math.max(0,compressed[k]-previous[k]);
            }
            float db=(float)(20*Math.log10(Math.max(1e-9,sum/(end-start+1))));
            if(i<4){
                flux/=end-start+1;
                cooldown[i]=Math.max(0,cooldown[i]-dt);
                if(!primed)average[i]=flux;
                float threshold=Math.max(.012f,average[i]+deviation[i]*1.5f);
                float onset=db>-70&&cooldown[i]==0&&flux>threshold?
                    Math.min(1,(flux-threshold)/Math.max(.05f,threshold*2)):0;
                if(onset>0)cooldown[i]=.08f;
                deviation[i]+=(Math.abs(flux-average[i])-deviation[i])*ease(dt,.45);
                average[i]+=(flux-average[i])*ease(dt,.45);
                if(i==0)bass=onset;else if(i<3)melody=Math.max(melody,onset);
            }
            if(db>-95){
                hi[i]+=db>hi[i]?(db-hi[i])*ease(dt,.15):-dt;
                lo[i]+=db<lo[i]?(db-lo[i])*ease(dt,.5):dt;
                if(hi[i]-lo[i]>42)lo[i]=hi[i]-42;
                if(hi[i]-lo[i]<6){float mid=(hi[i]+lo[i])*.5f;hi[i]=mid+3;lo[i]=mid-3;}
            }
            float target=hi[i]>-70?Math.max(0,Math.min(1,(db-lo[i])/(hi[i]-lo[i]))):0;
            level[i]+=(target-level[i])*ease(dt,target>level[i]?.03:.16);
        }
        primed=true;
        System.arraycopy(compressed,0,previous,0,N/2);
        synchronized(published){
            sampleAt=now;
            System.arraycopy(level,4,published,0,6);
            if(now-peakAt>150)published[6]=published[7]=0;
            if(bass>0||melody>0)peakAt=now;
            published[6]=Math.max(published[6],bass);published[7]=Math.max(published[7],melody);
        }
    }
}

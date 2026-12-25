// Coda-reference NowPlayingFluidBackground: MSL -> WebGL 2 / GLSL ES.
// Same normalized top-left artwork coordinates, cover layers, six lenses and grading.
const vertex = `#version 300 es
out vec2 uvScreen;
void main(){
    vec2 p=vec2((gl_VertexID<<1)&2, gl_VertexID&2);
    uvScreen=vec2(p.x,1.0-p.y);
    gl_Position=vec4(p*2.0-1.0,0.,1.);
}
`;
const fragment = `#version 300 es
precision highp float;
in vec2 uvScreen;
out vec4 fragColor;
struct Uniforms {
    vec2 size;
    float time, darkness, blend, contrast, energy, pulse;
    vec4 bandsLow, bandsHigh;
    float melodyPulse, melody, detail;
};
uniform Uniforms u;
uniform sampler2D current, previous;
    vec2 rotatePoint(vec2 p, float angle) {
        float s = sin(angle), c = cos(angle);
        return vec2(c * p.x + s * p.y, c * p.y - s * p.x);
    }
    // The kick and bass, already eased by the motion model, give the whole
    // picture a swell. It rises over a beat, never in a single frame.
    float lowSwell() {
        return u.bandsLow.x * 0.6 + u.bandsLow.y * 0.4;
    }
    /// The colours come only from here: the original design's free-rotating
    /// cover layers. Bands never tint or lighten them, they only bend them.
    vec3 coverLayers(sampler2D artTex, float t, vec2 uv) {
        vec2 point = (uv - 0.5) * u.size;
        float side = max(u.size.x, u.size.y);
        float zoom = 1.0 + u.energy * 0.02 + lowSwell() * 0.053 + u.pulse * 0.06 + u.melodyPulse * 0.03;
        // Independent, slow rotations reveal several regions of the same cover.
        // The diagonal-sized base never exposes a corner in either orientation.
        vec2 base = rotatePoint(point, t * 0.065) / (length(u.size) * zoom) + 0.5;
        vec3 color = texture(artTex, base).rgb;
        for (int i = 1; i < 3; ++i) {
            float angle = i == 1 ? -t * 0.085 + 1.7 : t * 0.055 + 3.8;
            vec2 offset = i == 1 ? vec2(-0.36, -0.27) : vec2(0.32, 0.30);
            offset += vec2(sin(t * 0.09 + float(i)), cos(t * 0.07 + float(i))) * (0.12 + u.melody * 0.045);
            vec2 sampleUV = rotatePoint(point / (side * zoom) - offset, angle) + 0.5;
            float edge = min(min(sampleUV.x, sampleUV.y), min(1.0 - sampleUV.x, 1.0 - sampleUV.y));
            float alpha = smoothstep(0.0, 0.24, edge) * 0.78;
            color = mix(color, texture(artTex, sampleUV).rgb, alpha);
        }
        return color;
    }
    // One soft lens per background band. Low bands are large and near the
    // bottom, high bands small and near the top. A band moves its region purely
    // through shape: the artwork under it magnifies, twists and stretches along
    // an ellipse while the lens drifts outward. With every band at rest the
    // picture is exactly the original artwork flow.
    const vec2 spotHome[6] = vec2[6](
        vec2(0.24, 0.82), vec2(0.78, 0.76), vec2(0.30, 0.48),
        vec2(0.72, 0.42), vec2(0.46, 0.20), vec2(0.82, 0.14)
    );
    const float spotRadius[6] = float[6]( 0.60, 0.54, 0.46, 0.42, 0.37, 0.32 );
    /// How strongly each band magnifies the artwork under its lens.
    const float spotLens[6] = float[6]( 0.413, 0.387, 0.333, 0.32, 0.307, 0.307 );
    /// How far each band twists it, in radians, alternating direction.
    const float spotTwist[6] = float[6]( 0.336, -0.304, 0.288, -0.288, 0.304, -0.32 );
    float spotLevel(int i) {
        return i < 4 ? u.bandsLow[i] : u.bandsHigh[i - 4];
    }
    vec2 spotCenter(int i, float level) {
        float phase = float(i) * 1.7;
        vec2 outward = normalize(spotHome[i] - 0.5);
        return spotHome[i] + vec2(sin(u.time * 0.07 + phase), cos(u.time * 0.06 + phase * 1.3)) * 0.07
            + outward * level * 0.12;
    }
    vec2 spotLensUV(vec2 screenUV) {
        vec2 aspect = u.size / min(u.size.x, u.size.y);
        vec2 shift = vec2(0.0);
        float pull = 0.0;
        for (int i = 0; i < 6; ++i) {
            float level = spotLevel(i);
            if (level < 0.001) continue;
            vec2 delta = (screenUV - spotCenter(i, level)) * aspect;
            // Stretched along a slowly turning axis: a loud band bends an ellipse.
            vec2 local = rotatePoint(delta, u.time * 0.05 + float(i) * 1.1);
            local *= vec2(1.0 / (1.0 + level * 0.60), 1.0 + level * 0.20);
            float radius = spotRadius[i] * (0.9 + level * 0.15);
            float falloff = exp(-dot(local, local) / (radius * radius)) * level;
            vec2 twisted = rotatePoint(delta, spotTwist[i] * falloff);
            float weight = falloff * spotLens[i];
            shift += (twisted * (1.0 - weight) - delta) / aspect;
            pull += weight;
        }
        // Where loud lenses overlap, cap the combined pull so the artwork never
        // folds over itself; it only magnifies harder.
        return screenUV + shift * min(1.0, 0.44 / max(pull, 0.001));
    }
    vec3 artworkComposition(sampler2D artTex, float t, vec2 lensUV, vec2 flowUV) {
        vec3 flow = coverLayers(artTex, t, flowUV);
        // Drift and tilt the softened cover without warping its large shapes.
        vec2 imageSize = vec2(textureSize(artTex,0));
        float shortSide = min(u.size.x, u.size.y);
        vec2 motifSize = imageSize / max(imageSize.x, imageSize.y) * shortSide * 1.42;
        float wide = smoothstep(1.0, 1.6, u.size.x / u.size.y);
        vec2 center = vec2(mix(0.5, 0.65, wide), 0.48);
        vec2 drift = vec2(sin(t * 0.27) * 0.085, sin(t * 0.21) * 0.055) * shortSide;
        float tilt = sin(t * 0.19) * 0.11;
        float breathing = 1.0 + u.energy * 0.013 + lowSwell() * 0.06 + u.pulse * 0.027;
        vec2 point = (lensUV - center) * u.size - drift;
        vec2 motifUV = rotatePoint(point, tilt) / (motifSize * breathing) + 0.5;
        // Feather the cover into the moving colors so its rectangular edge disappears.
        vec2 margin = min(motifUV, 1.0 - motifUV);
        vec2 feather = smoothstep(vec2(0.0), vec2(0.18), margin);
        return mix(flow, texture(artTex, motifUV).rgb, 0.54 * feather.x * feather.y);
    }
    vec3 flowAt(float t, vec2 lensUV) {
        vec2 uv = lensUV;
        vec2 p = uv - 0.5;
        // A continuous warp stretches the cover into broad folds at a steady
        // pace; the slow overall energy and the eased low end deepen it.
        // Kicks and melodic notes fold at about 60% of the original accents'
        // strength, eased by the motion model.
        float fold = 0.065 + u.energy * 0.02 + lowSwell() * 0.08
            + u.pulse * 0.06 + u.melody * 0.04 + u.melodyPulse * 0.028;
        // Treble adds a small local ripple, never whole-surface expansion.
        uv += vec2(sin(p.y * 7.0 + t * 0.31), cos(p.x * 6.0 - t * 0.27)) * (u.detail * 0.008);
        uv += vec2(sin(p.y * 4.8 + t * 0.13), cos(p.x * 4.1 - t * 0.11)) * fold;
        uv = rotatePoint(uv - 0.5, sin(t * 0.10) * 0.13 + u.pulse * 0.04) * 0.84 + 0.5;
        vec3 color;
        if (u.blend >= 0.999) color = artworkComposition(current, t, lensUV, uv);
        else if (u.blend <= 0.001) color = artworkComposition(previous, t, lensUV, uv);
        else color = mix(artworkComposition(previous, t, lensUV, uv),
                         artworkComposition(current, t, lensUV, uv), u.blend);
        return color;
    }
    void main() {
        // The band lenses bend both the flowing layers and the motif. Shading
        // below keeps using the unbent screen position, so it never pumps.
        vec2 lensUV = spotLensUV(uvScreen);
        // Blend poses, not elapsed seconds: long sessions must never rewind on pause.
        float activity = u.bandsHigh.z;
        vec3 color = flowAt(u.time, lensUV);
        if (activity < 1.0 && u.time > 0.0) {
            color = mix(flowAt(0.0, lensUV), color, activity);
        }
        float luminance = dot(color, vec3(0.299, 0.587, 0.114));
        color = clamp(luminance + (color - luminance) * 1.65, 0.0, 1.0);
        // The system appearance controls brightness, keeping the cover's hue.
        color *= mix(0.98, 0.73, u.darkness);
        // Compress near-white covers to leave room for the white player chrome.
        float peak = max(color.r, max(color.g, color.b));
        float brightness = dot(color, vec3(0.299, 0.587, 0.114));
        // In light appearance a saturated channel can stay brighter than a near-white region.
        float colorAllowance = 0.65 * (1.0 - u.darkness) * (1.0 - u.contrast);
        float highlight = mix(peak, brightness, colorAllowance);
        float ceiling = mix(0.80, 0.68, u.darkness) - u.contrast * 0.10;
        color *= min(1.0, ceiling / max(highlight, 0.001));
        float lightBottomShade = smoothstep(0.55, 1.0, uvScreen.y) * 0.05;
        float darkBottomShade = smoothstep(0.15, 1.0, uvScreen.y) * 0.14;
        float bottomShade = mix(lightBottomShade, darkBottomShade, u.darkness);
        float edgeShade = smoothstep(0.28, 0.75, length(uvScreen - 0.5)) * (0.10 * u.darkness);
        color *= 1.0 - bottomShade - edgeShade - u.contrast * 0.10;
        // Break up 8-bit output bands after all grading/shading. Screen-space
        // noise stays fixed when paused/reduced-motion and never flickers with time.
        float noise = fract(52.9829189 * fract(dot((uvScreen*u.size),
            vec2(0.06711056, 0.00583715)))) - 0.5;
        color = clamp(max(color, 0.015) + noise / 255.0, 0.0, 1.0);
        fragColor = vec4(color,1.0);
    }
`;

const rise=[.10,.10,.11,.11,.09,.09], fall=[.32,.30,.34,.34,.26,.22], settle=[.07,.07,.08,.08,.06,.06];
const zero=[0,0,0,0,0,0,0,0];
function ease(x,target,dt,up,down=up){
  return x+(target-x)*(1-Math.exp(-dt/(target>x?up:down)));
}
class Motion {
  activity=0; drive=0; time=0; bands=zero.slice(); envelopes=zero.slice();
  pulse=0; melodyPulse=0; pulseTarget=0; melodyTarget=0; melody=0; detail=0; energy=0;
  advance(dt,l,flowing){
    if(!Number.isFinite(dt)||dt<=0)return;
    dt=Math.min(.05,dt);
    const target=flowing?1:0, x=dt/(flowing?.115:.165), decay=Math.exp(-x);
    this.activity=target+(this.activity-target+(this.drive-target)*x)*decay;
    this.drive=target+(this.drive-target)*decay;
    if(Math.abs(target-this.activity)<.0005&&Math.abs(target-this.drive)<.0005){
      if(!flowing){Object.assign(this,new Motion());return;}
      this.activity=this.drive=1;
    }
    l=Array.from(zero,(_,i)=>flowing&&Number.isFinite(l?.[i])?Math.max(0,Math.min(1,l[i])):0);
    this.pulseTarget=Math.max(l[6],this.pulseTarget*Math.exp(-dt/.23));
    this.melodyTarget=Math.max(l[7],this.melodyTarget*Math.exp(-dt/.28));
    this.pulse=ease(this.pulse,this.pulseTarget,dt,.09,.14);
    this.melodyPulse=ease(this.melodyPulse,this.melodyTarget,dt,.09,.14);
    this.melody=ease(this.melody,l[2]*.35+l[3]*.65,dt,.22,.65);
    this.detail=ease(this.detail,(l[4]+l[5])*.5,dt,.18,.40);
    this.time+=dt*this.activity*1.47*(1+this.energy*.55+this.pulse*.16);
    let total=0;
    for(let i=0;i<6;i++){
      this.envelopes[i]=ease(this.envelopes[i],Math.max(0,l[i]-.12)/.88,dt,rise[i],fall[i]);
      this.bands[i]=ease(this.bands[i],this.envelopes[i],dt,settle[i]);
      total+=this.bands[i];
    }
    this.energy=ease(this.energy,total/6,dt,.8);
  }
  atRest(){return this.activity===0&&Math.max(this.energy,this.pulse,this.melodyPulse,this.melody,this.detail,...this.bands)<.001;}
}

function program(gl,source){
  const p=gl.createProgram();
  for(const [type,text] of [[gl.VERTEX_SHADER,vertex],[gl.FRAGMENT_SHADER,source]]){
    const sh=gl.createShader(type);
    gl.shaderSource(sh,text);gl.compileShader(sh);
    if(!gl.getShaderParameter(sh,gl.COMPILE_STATUS))throw Error(gl.getShaderInfoLog(sh));
    gl.attachShader(p,sh);gl.deleteShader(sh);
  }
  gl.linkProgram(p);
  if(!gl.getProgramParameter(p,gl.LINK_STATUS))throw Error(gl.getProgramInfoLog(p));
  return p;
}
function texture(gl,w,h,source){
  const t=gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D,t);
  for(const p of [gl.TEXTURE_WRAP_S,gl.TEXTURE_WRAP_T])gl.texParameteri(gl.TEXTURE_2D,p,gl.CLAMP_TO_EDGE);
  for(const p of [gl.TEXTURE_MIN_FILTER,gl.TEXTURE_MAG_FILTER])gl.texParameteri(gl.TEXTURE_2D,p,gl.LINEAR);
  gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,w,h,0,gl.RGBA,gl.UNSIGNED_BYTE,source);
  return t;
}
// 320 px longest edge, clamped, separable 14 px Gaussian in linear light.
// Store the intermediate in sRGB so the eight-bit path retains dark detail.
const blurSource=`#version 300 es
precision highp float;
uniform sampler2D src;
uniform vec2 stepUV;
out vec4 color;
void main(){
  vec2 uv=gl_FragCoord.xy/vec2(textureSize(src,0));
  vec3 sum=vec3(0.);
  float weights=0.;
  for(int i=-42;i<=42;i++){
    float t=float(i);
    float w=exp(-t*t/(2.*14.*14.));
    vec3 c=texture(src,uv+stepUV*t).rgb;
    sum+=w*mix(c/12.92,pow((c+.055)/1.055,vec3(2.4)),step(vec3(.04045),c));
    weights+=w;
  }
  vec3 linear=sum/weights;
  color=vec4(mix(12.92*linear,1.055*pow(linear,vec3(1./2.4))-.055,step(vec3(.0031308),linear)),1.);
}`;
function soften(gl,blur,image){
  const scale=Math.min(1,320/Math.max(image.width,image.height));
  const c=document.createElement('canvas');
  const w=c.width=Math.max(1,Math.round(image.width*scale)),h=c.height=Math.max(1,Math.round(image.height*scale));
  c.getContext('2d').drawImage(image,0,0,w,h);
  gl.useProgram(blur);gl.activeTexture(gl.TEXTURE0);
  let source=texture(gl,w,h,c);
  const fb=gl.createFramebuffer();
  gl.bindFramebuffer(gl.FRAMEBUFFER,fb);gl.viewport(0,0,w,h);
  for(const axis of [[1/w,0],[0,1/h]]){
    const target=texture(gl,w,h,null);
    gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,target,0);
    gl.bindTexture(gl.TEXTURE_2D,source);
    gl.uniform2f(gl.getUniformLocation(blur,'stepUV'),...axis);
    gl.drawArrays(gl.TRIANGLES,0,3);
    gl.deleteTexture(source);source=target;
  }
  gl.bindFramebuffer(gl.FRAMEBUFFER,null);gl.deleteFramebuffer(fb);
  return source;
}
function load(url){
  return new Promise((resolve,reject)=>{
    const img=new Image();img.crossOrigin='anonymous';
    img.onload=()=>resolve(img);img.onerror=()=>reject(Error('cover unavailable'));img.src=url;
  });
}

const reduce=matchMedia('(prefers-reduced-motion: reduce)');
const contrast=matchMedia('(prefers-contrast: more)');
const dark=()=>document.documentElement.dataset.theme==='dark'?1:0;
let surface;
// Same 12x12 sRGB sample and appearance gain as the iOS player.
function coverLightness(image){
  const tile=document.createElement('canvas');tile.width=tile.height=12;
  const ctx=tile.getContext('2d');ctx.drawImage(image,0,0,12,12);
  const p=ctx.getImageData(0,0,12,12).data;
  let sum=0;
  for(let i=0;i<p.length;i+=4)sum+=(p[i]*.299+p[i+1]*.587+p[i+2]*.114)*p[i+3]/255;
  return sum/(144*255);
}
class Surface {
  lightness=0;
  canvas=document.createElement('canvas');
  motion=new Motion(); frame=0; last=0; darkness=dark(); playing=false;
  constructor(){
    const gl=this.gl=this.canvas.getContext('webgl2',{alpha:false,antialias:false,depth:false,stencil:false});
    if(!gl)throw Error('WebGL2 unavailable');
    this.drawProgram=program(gl,fragment);
    this.blur=program(gl,blurSource);
    this.uniforms={};
    for(const name of ['size','time','blend','contrast','darkness','energy','pulse','bandsLow','bandsHigh','melodyPulse','melody','detail']){
      this.uniforms[name]=gl.getUniformLocation(this.drawProgram,'u.'+name);
    }
    gl.useProgram(this.drawProgram);
    gl.uniform1i(gl.getUniformLocation(this.drawProgram,'previous'),1);
    this.resize=new ResizeObserver(()=>this.request());
    this.canvas.addEventListener('webglcontextlost',e=>{
      e.preventDefault();this.root?.classList.remove('flow-ready');
    });
    this.canvas.addEventListener('webglcontextrestored',()=>{
      if(surface!==this)return;
      const {root,url,playing,native}=this;
      this.dispose();surface=null;
      mountFlow(root,url,playing,native);
    });
  }
  attach(root,url,playing,native){
    this.root=root;this.native=native;
    const slot=root.querySelector('.np-flow');
    if(this.canvas.parentNode!==slot){
      this.resize.disconnect();slot.replaceChildren(this.canvas);this.resize.observe(root);
      if(this.current)root.classList.add('flow-ready');
    }
    if(url!==this.url){
      this.url=url;
      if(url)this.prepare(url,++this.serial);
    }
    this.playing=playing;this.request();
  }
  serial=0;
  async prepare(url,serial){
    let img;
    try{img=await load(url);}
    catch{
      if(serial!==this.serial)return;
      try{
        const fallback=await this.native('artworkTexture');
        if(!fallback)return;
        img=await load(fallback);
      }catch{return;}
    }
    if(serial!==this.serial||surface!==this||this.gl.isContextLost())return;
    const texture=soften(this.gl,this.blur,img);
    this.lightness=coverLightness(img);
    if(this.previous)this.gl.deleteTexture(this.previous);
    this.previous=this.current;this.current=texture;
    this.started=performance.now();this.request();
  }
  request(){
    if(!this.frame&&this.current&&!document.hidden&&this.canvas.isConnected)
      this.frame=requestAnimationFrame(this.step);
  }
  step=now=>{
    this.frame=0;
    const {gl,canvas,root,motion,uniforms:u}=this;
    if(document.hidden||!canvas.isConnected||gl.isContextLost())return;
    if(this.last&&now-this.last<1000/68){this.request();return;}
    const dt=this.last?(now-this.last)/1000:0;
    this.last=now;
    const ink=this.lightness*(dark()?.73:.98)>.50?'black':'white';
    if(root.dataset.backdropInk!==ink)root.dataset.backdropInk=ink;
    const running=this.playing&&!reduce.matches;
    let levels=zero;
    if(running&&window.KumoneNative?.artworkLevels){
      try{levels=JSON.parse(window.KumoneNative.artworkLevels());}catch{}
    }
    if(reduce.matches){
      Object.assign(motion,new Motion());
    }
    motion.advance(dt,levels,running);
    this.darkness=reduce.matches?dark():ease(this.darkness,dark(),dt,.25);
    const width=root.clientWidth,height=root.clientHeight;
    if(!width||!height)return;
    const fit=Math.min(1,960/Math.max(width,height));
    const w=Math.max(1,Math.round(width*fit)),h=Math.max(1,Math.round(height*fit));
    if(canvas.width!==w||canvas.height!==h){canvas.width=w;canvas.height=h;}
    gl.viewport(0,0,w,h);
    gl.useProgram(this.drawProgram);
    const t=this.previous&&!reduce.matches?Math.max(0,Math.min(1,(now-this.started)/600)):1;
    gl.activeTexture(gl.TEXTURE0);gl.bindTexture(gl.TEXTURE_2D,this.current);
    gl.activeTexture(gl.TEXTURE1);gl.bindTexture(gl.TEXTURE_2D,this.previous||this.current);
    gl.uniform2f(u.size,width,height);
    gl.uniform1f(u.blend,t*t*(3-2*t));
    gl.uniform1f(u.darkness,this.darkness);gl.uniform1f(u.contrast,+contrast.matches);
    const gain=motion.activity;
    gl.uniform1f(u.time,motion.time);
    for(const key of ['energy','pulse','melodyPulse','melody','detail'])gl.uniform1f(u[key],motion[key]*gain);
    gl.uniform4f(u.bandsLow,...motion.bands.slice(0,4).map(v=>v*gain));
    gl.uniform4f(u.bandsHigh,motion.bands[4]*gain,motion.bands[5]*gain,gain,0);
    gl.drawArrays(gl.TRIANGLES,0,3);
    root.classList.add('flow-ready');
    if(t===1&&this.previous){gl.deleteTexture(this.previous);this.previous=null;}
    if(running||t<1||!motion.atRest()||Math.abs(this.darkness-dark())>.001)this.request();
    else this.last=0;
  };
  dispose(){
    this.serial++;cancelAnimationFrame(this.frame);this.resize.disconnect();
    this.root?.classList.remove('flow-ready');
    this.canvas.remove();
    const gl=this.gl;
    if(this.current)gl.deleteTexture(this.current);
    if(this.previous)gl.deleteTexture(this.previous);
    gl.deleteProgram(this.drawProgram);gl.deleteProgram(this.blur);
    gl.getExtension('WEBGL_lose_context')?.loseContext();
  }
}
export function mountFlow(root,url,playing,native){
  if(!root?.classList.contains('artwork-flow')){
    surface?.dispose();surface=null;return;
  }
  try{
    if(surface==null)surface=new Surface();
    surface.attach(root,url,playing,native);
  }catch(error){console.warn('Artwork flow:',error.message);}
}
export function updateFlow(playing){
  if(!surface||surface.playing===playing)return;
  surface.playing=playing;surface.request();
}
for(const query of [reduce,contrast])query.addEventListener('change',()=>surface?.request());
document.addEventListener('visibilitychange',()=>{if(surface){surface.last=0;surface.request();}});
new MutationObserver(()=>surface?.request()).observe(document.documentElement,{attributes:true,attributeFilter:['data-theme']});

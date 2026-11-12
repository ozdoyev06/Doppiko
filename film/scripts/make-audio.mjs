#!/usr/bin/env node
// Original Doppiko launch score. No samples, licensed tracks or runtime packages.
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
const ROOT=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const OUT=path.join(ROOT,'public','audio');fs.mkdirSync(OUT,{recursive:true});
const R=48000,SECONDS=42,N=R*SECONDS,TAU=2*Math.PI;
const ml=new Float64Array(N),mr=new Float64Array(N),sl=new Float64Array(N),sr=new Float64Array(N);
const clamp=(x,a=0,b=1)=>Math.max(a,Math.min(b,x));
const smooth=x=>{x=clamp(x);return x*x*(3-2*x);};
const hz=n=>440*2**((n-69)/12);
let seed=9102026;
const random=()=>{seed^=seed<<13;seed^=seed>>>17;seed^=seed<<5;return (seed>>>0)/4294967296*2-1;};
const pan=(v)=>[Math.cos((v+1)*Math.PI/4),Math.sin((v+1)*Math.PI/4)];
function put(at,samples,gain=1,p=0){const start=Math.round(at*R),[a,b]=pan(p);for(let i=0;i<samples.length;i++){const k=start+i;if(k>=0&&k<N){sl[k]+=samples[i]*gain*a;sr[k]+=samples[i]*gain*b;}}}
function pad(at,duration,notes,gain){
 const count=Math.round(duration*R),start=Math.round(at*R),env=new Float32Array(count);
 for(let i=0;i<count;i++){let t=i/R;env[i]=smooth(t/1.8)*smooth((duration-t)/2.8)*(.88+.12*Math.sin(TAU*.055*t-.6))*gain;}
 const amps=[.042,.022,.018,.015,.012];
 notes.forEach((note,j)=>{let f=hz(note),a=amps[j],pl=j*.67,pr=j*.67+.15,dl=TAU*f*(j? .99935:1)/R,dr=TAU*f*(j?1.00065:1)/R;
  for(let i=0;i<count;i++,pl+=dl,pr+=dr){const k=start+i;if(k<0||k>=N)continue;const vib=.003*Math.sin(TAU*(.11+j*.008)*i/R);let l=Math.sin(pl+vib)+.17*Math.sin(2*pl+.25)+.038*Math.sin(3*pl+.9);let r=Math.sin(pr+vib)+.17*Math.sin(2*pr+.25)+.038*Math.sin(3*pr+.9);const g=a*env[i];ml[k]+=(.82*l+.18*r)*g;mr[k]+=(.82*r+.18*l)*g;}
 });
}
[[-1.5,9,[38,50,57,60,64],.85],[3.6,10.8,[34,46,53,57,60],.86],[9.6,10.8,[43,55,58,62,65],.80],[15.6,11.8,[45,52,55,59,64],.82],[22.6,11.8,[34,46,53,57,62],.85],[29.6,11.8,[41,48,55,57,60],.88],[36.1,8.5,[38,50,57,62,64],.90]].forEach(a=>pad(...a));
function lowPulse(at,gain=.11){const dur=.42,n=Math.round(dur*R),s=new Float64Array(n);for(let i=0;i<n;i++){const t=i/R,phase=TAU*(53*t+(96-53)*.055*(1-Math.exp(-t/.055)));s[i]=Math.sin(phase)*smooth(t/.012)*Math.exp(-t/.12)*smooth((dur-t)/.05);}put(at,s,gain);}
function click(at,gain=.05,p=0){const dur=.085,n=Math.round(dur*R),s=new Float64Array(n);let low=0;for(let i=0;i<n;i++){const t=i/R;const white=random();low+=.42*(white-low);const v=.64*(white-low)+.22*Math.sin(TAU*1270*t)+.08*Math.sin(TAU*2260*t);s[i]=v*smooth(t/.0015)*Math.exp(-t/.014)*smooth((dur-t)/.012);}put(at,s,gain,p);}
function sweep(at,gain=.045){const dur=.8,n=Math.round(dur*R),s=new Float64Array(n);let lp=0,lo=0;for(let i=0;i<n;i++){const t=i/R;lp+=.22*(random()-lp);lo+=.015*(lp-lo);s[i]=(lp-lo)*Math.sin(Math.PI*t/dur)**2*(t/dur);}const start=Math.round(at*R);for(let i=0;i<n;i++){const k=start+i;if(k<0||k>=N)continue;sl[k]+=s[i]*gain;sr[k]+=(i>71?s[i-71]:0)*gain;}}
function resolve(at,note,gain,p){const dur=2.2,n=Math.round(dur*R),s=new Float64Array(n),f=hz(note);for(let i=0;i<n;i++){const t=i/R,env=smooth(t/.022)*Math.exp(-t/.63)*smooth((dur-t)/.3);s[i]=(Math.sin(TAU*f*t)+.16*Math.sin(TAU*f*2.003*t)+.035*Math.sin(TAU*f*4.008*t))*env;}put(at,s,gain,p);put(at+.11,s,gain*.19,-.45);put(at+.23,s,gain*.10,.45);}
const boundaries=[.8,5,11,17,24,31,37.5,40];
boundaries.forEach((t,i)=>{lowPulse(t,t<37?.105:.085);if(t<37.5)sweep(t-.3,.042);click(t+.02,.045,i%2?-.2:.2);});
[6.8,8.5,12.7,14.6,18.4,20,22.2,25.5,27,28.5,32.3,34.4,36].forEach((t,i)=>click(t,.024,i%2?-.25:.25));
[[.82,69,.032,-.15],[11.08,72,.023,.1],[24.08,74,.026,-.1],[37.55,74,.040,-.12],[37.68,81,.025,.16],[40.02,76,.024,.1]].forEach(a=>resolve(...a));
const fades=new Float64Array(N);let peak=0;
for(let i=0;i<N;i++){const t=i/R,f=smooth(t/.3)*smooth((SECONDS-t)/1.5);fades[i]=f;ml[i]*=f;mr[i]*=f;sl[i]*=f;sr[i]*=f;peak=Math.max(peak,Math.abs(ml[i]+sl[i]),Math.abs(mr[i]+sr[i]));}
const gain=Math.min(2.8,.68/peak),l=new Float64Array(N),r=new Float64Array(N);let dl=0,dr=0;
for(let i=0;i<N;i++){ml[i]*=gain;mr[i]*=gain;sl[i]*=gain;sr[i]*=gain;l[i]=.8*Math.tanh((ml[i]+sl[i])/.8);r[i]=.8*Math.tanh((mr[i]+sr[i])/.8);dl+=l[i];dr+=r[i];}
dl/=N;dr/=N;let max=0,sum=0,cross=0,l2=0,r2=0,bad=0;
for(let i=0;i<N;i++){l[i]=(l[i]-dl)*fades[i];r[i]=(r[i]-dr)*fades[i];max=Math.max(max,Math.abs(l[i]),Math.abs(r[i]));sum+=l[i]*l[i]+r[i]*r[i];l2+=l[i]*l[i];r2+=r[i]*r[i];cross+=l[i]*r[i];if(!Number.isFinite(l[i])||!Number.isFinite(r[i]))bad++;}
function write(name,L,Rt){const b=Buffer.alloc(44+N*4);b.write('RIFF');b.writeUInt32LE(36+N*4,4);b.write('WAVE',8);b.write('fmt ',12);b.writeUInt32LE(16,16);b.writeUInt16LE(1,20);b.writeUInt16LE(2,22);b.writeUInt32LE(R,24);b.writeUInt32LE(R*4,28);b.writeUInt16LE(4,32);b.writeUInt16LE(16,34);b.write('data',36);b.writeUInt32LE(N*4,40);for(let i=0;i<N;i++){b.writeInt16LE(Math.round(clamp(L[i],-.98,.98)*32767),44+i*4);b.writeInt16LE(Math.round(clamp(Rt[i],-.98,.98)*32767),46+i*4);}const file=path.join(OUT,name);fs.writeFileSync(file,b);return {bytes:b.length,sha256:createHash('sha256').update(b).digest('hex')};}
const files={'score.wav':write('score.wav',l,r),'music-bed.wav':write('music-bed.wav',ml,mr),'interface-sounds.wav':write('interface-sounds.wav',sl,sr)};
const rms=Math.sqrt(sum/(N*2));const metrics={title:'Doppiko / Quiet momentum',original:true,third_party_samples:false,generator:'dependency-free Node synthesis',duration_seconds:SECONDS,sample_rate:R,channels:2,bit_depth:16,peak_linear:+max.toFixed(6),peak_dbfs:+(20*Math.log10(max)).toFixed(2),rms_linear:+rms.toFixed(6),rms_dbfs:+(20*Math.log10(rms)).toFixed(2),stereo_correlation:+(cross/Math.sqrt(l2*r2)).toFixed(4),non_finite_samples:bad,first_sample:[l[0],r[0]],last_sample:[l[N-1],r[N-1]],scene_accents:boundaries,files};
fs.writeFileSync(path.join(OUT,'audio-analysis.json'),JSON.stringify(metrics,null,2)+'\n');console.log(JSON.stringify(metrics,null,2));
if(bad||max>=.8)process.exitCode=1;

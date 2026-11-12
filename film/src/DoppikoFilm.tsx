import React, {CSSProperties, useEffect, useState} from 'react';
import {AbsoluteFill, Audio, Easing, Img, Sequence as RemotionSequence, cancelRender, continueRender, delayRender, interpolate, spring, staticFile, useCurrentFrame, useVideoConfig} from 'remotion';
import {AgentPanel, ChatPanel, CursorMark, GuidanceCanvas, Hotkey, Workspace, font, palette} from './SceneUI';

const ease = Easing.bezier(0.22, 0.75, 0.18, 1);
const clamped = {extrapolateLeft: 'clamp' as const, extrapolateRight: 'clamp' as const};
const mix = (frame: number, range: number[], values: number[]) => interpolate(frame, range, values, {...clamped, easing: ease});
const settle = (frame: number, delay = 0) => spring({frame: Math.max(0, frame - delay), fps: 30, config: {damping: 26, stiffness: 150, mass: 0.9}});

// Author in30fps time units; the final60fps composition samples the exact
// same curves twice as often, preserving42seconds and real60fps motion.
const useFilmFrame = () => useCurrentFrame() * 30 / useVideoConfig().fps;
const FilmSequence: React.FC<{from:number;durationInFrames?:number;layout?:'none';children:React.ReactNode}> = ({from,durationInFrames,layout,children}) => {
  const factor=useVideoConfig().fps/30;
  return <RemotionSequence from={Math.round(from*factor)} durationInFrames={durationInFrames===undefined?undefined:Math.round(durationInFrames*factor)} layout={layout}>{children}</RemotionSequence>;
};

const fontCSS = `
@font-face{font-family:Inter;src:url('${staticFile('fonts/Inter-Variable.ttf')}') format('truetype');font-weight:100 900;font-display:block}
@font-face{font-family:Geist;src:url('${staticFile('fonts/Geist-Regular.ttf')}') format('truetype');font-weight:400;font-display:block}
@font-face{font-family:Geist;src:url('${staticFile('fonts/Geist-Medium.ttf')}') format('truetype');font-weight:500;font-display:block}
@font-face{font-family:Geist;src:url('${staticFile('fonts/Geist-SemiBold.ttf')}') format('truetype');font-weight:600;font-display:block}
@font-face{font-family:'DM Sans';src:url('${staticFile('fonts/DMSans-Variable.ttf')}') format('truetype');font-weight:100 1000;font-display:block}
*{box-sizing:border-box}body{margin:0}svg{shape-rendering:geometricPrecision}
`;

const Fonts: React.FC = () => {
  const [handle] = useState(() => delayRender('Loading local Doppiko film fonts'));
  useEffect(() => {
    Promise.all([document.fonts.load('500 72px Geist'), document.fonts.load('400 28px Inter'), document.fonts.load('500 100px "DM Sans"')])
      .then(() => document.fonts.ready).then(() => continueRender(handle)).catch(cancelRender);
  }, [handle]);
  return <style>{fontCSS}</style>;
};

const Horizon: React.FC<{strength?: number}> = ({strength = 1}) => <AbsoluteFill style={{pointerEvents: 'none'}}>
  <div style={{position: 'absolute', inset: '70% -10% -8%', opacity: 0.46 * strength,
    background: 'linear-gradient(100deg, #a3663b 0%, #75484d 30%, #3d355b 52%, #244e86 80%, #152742 100%)',
    maskImage: 'linear-gradient(to top, #000 0%, rgba(0,0,0,.55) 35%, transparent 100%)'}}/>
</AbsoluteFill>;

const Brand: React.FC<{size?: number; style?: CSSProperties}> = ({size = 40, style}) => <div style={{display: 'flex', alignItems: 'center', gap: size * 0.23, ...style}}>
  <CursorMark size={size * 0.83}/><span style={{fontFamily: font.brand, fontSize: size, fontWeight: 500, lineHeight: 1, letterSpacing: '-0.05em'}}>doppiko</span>
</div>;

const Reveal: React.FC<{text: string; delay?: number; size?: number; style?: CSSProperties}> = ({text, delay = 0, size = 90, style}) => {
  const f = useFilmFrame();
  let wordIndex = 0;
  return <div style={{fontFamily: font.display, fontWeight: 500, fontSize: size, lineHeight: 1.06, letterSpacing: '-0.045em', ...style}}>
    {text.split('\n').map((line, lineIndex) => <div key={lineIndex} style={{whiteSpace: 'nowrap'}}>{line.split(' ').map((word, i) => {
      const index = wordIndex++;
      const p = settle(f, delay + index * 3);
      return <span key={i} style={{display: 'inline-block', overflow: 'hidden', verticalAlign: 'top', marginRight: '0.20em', paddingBottom: '0.08em'}}>
        <span style={{display: 'inline-block', transform: `translateY(${(1 - p) * 112}%)`, opacity: mix(f, [delay + index * 3, delay + index * 3 + 12], [0, 1])}}>{word}</span>
      </span>;
    })}</div>)}
  </div>;
};

const Copy: React.FC<{children: React.ReactNode; delay?: number; style?: CSSProperties}> = ({children, delay = 16, style}) => {
  const f = useFilmFrame(); const p = settle(f, delay);
  return <div style={{fontFamily: font.ui, fontSize: 29, lineHeight: 1.55, color: palette.secondary, letterSpacing: '-0.02em', transform: `translateY(${(1-p)*18}px)`, opacity: mix(f,[delay,delay+18],[0,1]), ...style}}>{children}</div>;
};

const Eyebrow: React.FC<{children: React.ReactNode; style?: CSSProperties}> = ({children, style}) => <div style={{fontFamily: font.ui, fontSize: 17, color: '#b2b2b2', letterSpacing: '0.14em', textTransform: 'uppercase', fontWeight: 500, ...style}}>{children}</div>;

const Scene: React.FC<{children: React.ReactNode; length: number; first?: boolean; last?: boolean}> = ({children, length, first, last}) => {
  const f = useFilmFrame();
  const opacity = (first ? 1 : mix(f,[0,16],[0,1])) * (last ? 1 : mix(f,[length-17,length-1],[1,0]));
  return <AbsoluteFill style={{opacity, overflow: 'hidden'}}>{children}</AbsoluteFill>;
};

const PanelMotion: React.FC<{children: React.ReactNode; x: number; y: number; delay?: number; rotate?: number; scale?: number; style?: CSSProperties}> = ({children,x,y,delay=6,rotate=0,scale=1,style}) => {
  const f=useFilmFrame();const p=settle(f,delay);
  return <div style={{position:'absolute',left:x,top:y,transformOrigin:'50% 50%',transform:`translate(${(1-p)*95}px,${(1-p)*30}px) scale(${(.965+.035*p)*scale}) rotate(${rotate+(1-p)*1.7}deg)`,opacity:mix(f,[delay,delay+18],[0,1]),...style}}>{children}</div>;
};

const Pointer: React.FC<{x: number; y: number; click?: number; size?: number}> = ({x,y,click=0,size=40}) => <div style={{position:'absolute',left:x,top:y,pointerEvents:'none',zIndex:10}}>
  {click>0&&click<1 ? <div style={{position:'absolute',width:18+click*65,height:18+click*65,left:-(18+click*65)/2,top:-(18+click*65)/2,border:'1.5px solid rgba(255,255,255,.6)',borderRadius:'50%',opacity:1-click}}/>:null}
  <CursorMark size={size} style={{filter:'drop-shadow(0 2px 3px rgba(0,0,0,.3))',transform:'translate(-4px,-4px)'}}/>
</div>;

const Intro: React.FC = () => {
  const f=useFilmFrame();
  return <Scene length={166} first>
    <Horizon strength={mix(f,[0,90],[.2,1])}/>
    <div style={{position:'absolute',left:1190+mix(f,[0,150],[120,0]),top:120,width:900,height:1000,borderRadius:100,border:'1px solid rgba(255,255,255,.32)',background:'linear-gradient(135deg,rgba(255,255,255,.075),rgba(18,31,56,.22))',transform:'rotate(-7deg)',opacity:mix(f,[20,75],[0,1])}}/>
    <div style={{position:'absolute',left:140,top:230}}>
      <Brand size={92} style={{opacity:mix(f,[7,30],[0,1]),transform:`translateX(${mix(f,[0,45],[30,0])}px)`}}/>
      <Reveal text={'A little clarity.'} size={91} delay={21} style={{marginTop:65}}/>
      <Copy delay={46} style={{fontSize:32,marginTop:16}}>Right when you need it.</Copy>
    </div>
    <Eyebrow style={{position:'absolute',left:142,bottom:164,opacity:mix(f,[62,90],[0,1])}}>A LITTLE COMPANION FOR YOUR MAC</Eyebrow>
  </Scene>;
};

const ConversationStory: React.FC = () => {
  const f=useFilmFrame();
  const voice = f>=180;
  const v=f-180;
  const stage = !voice ? (f>85?1+((f-85)%28)/60:0) : v<40?1+v/80:v<90?2+(v-40)/70:v<146?3+(v-90)/75:4+(v-146)/100;
  const uiX=1090+mix(f,[0,42],[100,0]);
  const press=f>=45&&f<220;
  return <Scene length={376}>
    <Horizon strength={.72}/>
    <div style={{position:'absolute',left:140,top:150}}><Eyebrow>{voice?'02 / TALK IT THROUGH':'01 / RIGHT THERE'}</Eyebrow></div>
    <FilmSequence from={0} durationInFrames={196} layout="none">
      <div style={{position:'absolute',left:140,top:285,opacity:mix(f,[170,190],[1,0])}}>
        <Reveal text={'Your flow.\nOne shortcut\naway.'} size={86} delay={4}/>
        <Copy delay={25} style={{marginTop:24}}>No switching. No hunting.</Copy>
        <div style={{marginTop:36,transform:`scale(${press?.97:1})`,transformOrigin:'left center'}}><Hotkey active={press} keys={['Control','Option']}/></div>
      </div>
    </FilmSequence>
    <FilmSequence from={180} layout="none">
      <div style={{position:'absolute',left:140,top:315}}>
        <Reveal text={'Just ask.'} size={112} delay={3}/>
        <Copy delay={21} style={{marginTop:27,maxWidth:670}}>Speak naturally.<br/>Keep your flow.</Copy>
        <div style={{marginTop:44,opacity:mix(v,[85,115],[0,1]),fontFamily:font.ui,fontSize:21,color:'#999',display:'flex',gap:12,alignItems:'center'}}><div style={{width:5,height:5,borderRadius:5,background:'#bcbcbc'}}/>A question becomes a next step.</div>
      </div>
    </FilmSequence>
    <PanelMotion x={uiX} y={161} rotate={-1.1} delay={10}><ChatPanel stage={stage} width={590} motion={f/12}/></PanelMotion>
    {!voice&&f<120?<Pointer x={mix(f,[12,65],[690,1048])} y={mix(f,[12,65],[840,600])} click={0}/>:null}
  </Scene>;
};

const GuidanceStory: React.FC = () => {
  const f=useFilmFrame();const progress=mix(f,[30,157],[0,1]);
  return <Scene length={226}>
    <Horizon strength={.48}/>
    <Eyebrow style={{position:'absolute',left:140,top:113}}>03 / A CLEAR PATH</Eyebrow>
    <div style={{position:'absolute',left:140,top:164}}><Reveal text={'See the next step.'} size={77} delay={5}/></div>
    <PanelMotion x={344} y={320} rotate={-.6} delay={12}><GuidanceCanvas progress={progress} width={1280} height={680}/></PanelMotion>
    <Pointer x={mix(f,[10,65,158],[1740,1338,1274])} y={mix(f,[10,65,158],[760,628,595])} size={36}/>
  </Scene>;
};

const AgentStory: React.FC = () => {
  const f=useFilmFrame();const progress=interpolate(f,[33,167],[0,1],clamped);
  return <Scene length={226}>
    <Horizon strength={.68}/>
    <div style={{position:'absolute',left:140,top:165}}><Eyebrow>04 / A LITTLE LESS ROUTINE</Eyebrow></div>
    <div style={{position:'absolute',left:140,top:305}}>
      <Reveal text={'From intent\nto done.'} size={100} delay={3}/>
      <Copy delay={24} style={{marginTop:30,maxWidth:660}}>A plan you can follow.<br/>A result you can review.</Copy>
      <div style={{height:1,width:250,marginTop:50,background:'rgba(255,255,255,.15)',transformOrigin:'left',transform:`scaleX(${mix(f,[35,90],[0,1])})`}}/>
    </div>
    <PanelMotion x={1090} y={151} delay={9} rotate={1.1}><AgentPanel progress={progress} width={640}/></PanelMotion>
    <Pointer x={mix(f,[140,183],[1710,1635])} y={mix(f,[140,183],[910,748])} click={f>=187&&f<212?(f-187)/25:0}/>
  </Scene>;
};

const WorkspaceStory: React.FC = () => {
  const f=useFilmFrame();const zoom=mix(f,[0,165],[.92,1]);
  return <Scene length={211}>
    <Horizon strength={.32}/>
    <div style={{position:'absolute',left:140,top:100}}><Reveal text={'Make room for what matters.'} size={71} delay={6}/></div>
    <div style={{position:'absolute',right:142,top:120,opacity:mix(f,[12,38],[0,1])}}><Brand size={30}/></div>
    <div style={{position:'absolute',left:960,top:610,transform:`translate(-50%,-50%) perspective(2400px) rotateX(${mix(f,[0,140],[4,0])}deg) scale(${zoom})`,opacity:mix(f,[5,25],[0,1])}}><Workspace width={1180}/></div>
  </Scene>;
};

const End: React.FC = () => {
  const f=useFilmFrame();
  return <Scene length={135} last>
    <Horizon strength={1}/>
    <div style={{position:'absolute',left:1200,top:160,width:830,height:1000,borderRadius:100,border:'1px solid rgba(255,255,255,.28)',background:'linear-gradient(140deg,rgba(255,255,255,.075),rgba(28,38,65,.12))',transform:`translateX(${mix(f,[0,105],[70,0])}px) rotate(-7deg)`}}/>
    <div style={{position:'absolute',left:140,top:332}}>
      <div style={{transform:`translateY(${mix(f,[0,38],[25,0])}px)`,opacity:mix(f,[2,30],[0,1])}}><Brand size={117}/></div>
      <Copy delay={21} style={{marginTop:40,fontSize:35}}>A little clarity.<br/>Right when you need it.</Copy>
      <div style={{marginTop:42,fontFamily:font.ui,fontSize:18,letterSpacing:'.04em',color:'#9d9d9d',opacity:mix(f,[45,70],[0,1])}}>DESIGNED FOR MACOS</div>
    </div>
  </Scene>;
};

const Footer: React.FC = () => {
  const frame=useFilmFrame();
  const cuts=[0,150,330,510,720,930,1125];
  const chapter=cuts.filter(x=>x<=frame).length;
  return <div style={{position:'absolute',bottom:38,left:140,right:140,display:'flex',alignItems:'center',justifyContent:'space-between',fontFamily:font.ui,color:'#797979',fontSize:14,letterSpacing:'.08em',zIndex:30}}>
    <span>PRODUCT DEMO · DOPPIKO</span>
    <div style={{display:'flex',alignItems:'center',gap:19}}><div style={{width:110,height:1,background:'#2d2d2d'}}><div style={{height:1,width:`${Math.min(100,frame/1259*100)}%`,background:'#8d8d8d'}}/></div><span>{String(chapter).padStart(2,'0')} / 07</span></div>
  </div>;
};

export const DoppikoFilm: React.FC = () => <AbsoluteFill style={{background:palette.canvas,color:palette.text,fontFamily:font.ui}}>
  <Fonts/>
  <Audio src={staticFile('audio/score.wav')} volume={0.88}/>
  <FilmSequence from={0} durationInFrames={166}><Intro/></FilmSequence>
  <FilmSequence from={150} durationInFrames={376}><ConversationStory/></FilmSequence>
  <FilmSequence from={510} durationInFrames={226}><GuidanceStory/></FilmSequence>
  <FilmSequence from={720} durationInFrames={226}><AgentStory/></FilmSequence>
  <FilmSequence from={930} durationInFrames={211}><WorkspaceStory/></FilmSequence>
  <FilmSequence from={1125} durationInFrames={135}><End/></FilmSequence>
  <Footer/>
</AbsoluteFill>;

export const GeneratedKeyframe: React.FC<{index:number}> = ({index}) => {
  const f=useCurrentFrame();const {durationInFrames}=useVideoConfig();
  const files=['01-clarity.png','02-just-ask.png','03-next-step.png','04-intent-to-done.png'];
  return <AbsoluteFill style={{background:palette.canvas}}><Img src={staticFile(`keyframes/${files[index]}`)} style={{width:'100%',height:'100%',objectFit:'cover',transform:`scale(${mix(f,[0,durationInFrames-1],[1,1.018])})`}}/></AbsoluteFill>;
};

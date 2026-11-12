import React, {CSSProperties, ReactNode} from 'react';

/**
 * Film-ready, deterministic English views of Doppiko's native Dimension UI.
 * UI state is entirely controlled by props; there are no CSS animations, timers,
 * external assets or claims of a connected AI integration.
 */
export const palette = {
  canvas: '#0a0a0a',
  panel: '#161616',
  panelSoft: '#1c1c1c',
  text: '#ededed',
  secondary: '#c2c2c2',
  muted: '#8b8b8b',
  line: 'rgba(229,229,229,0.15)',
  frost: 'rgba(212,212,212,0.065)',
  white: '#ffffff',
  horizon: 'linear-gradient(115deg, #bc8557 0%, #9c666b 34%, #52679a 64%, #203a68 100%)',
};

export const font = {
  ui: 'Inter, Arial, sans-serif',
  display: 'Geist, Inter, Arial, sans-serif',
  brand: '"DM Sans", Inter, Arial, sans-serif',
  mono: '"SFMono-Regular", Consolas, monospace',
};

export const glass: CSSProperties = {
  background: 'rgba(25,25,25,0.96)',
  border: `1px solid ${palette.line}`,
  boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.025)',
  borderRadius: 24,
};

const clamp = (x: number, min = 0, max = 1) => Math.min(max, Math.max(min, x));

type IconName = 'up' | 'northeast' | 'right' | 'plus' | 'close' | 'ellipsis' | 'mic' | 'check' | 'sparkle' | 'note' | 'lock' | 'search' | 'sliders';

const Icon: React.FC<{name: IconName; size?: number; color?: string; strokeWidth?: number; style?: CSSProperties}> = ({name, size = 20, color = 'currentColor', strokeWidth = 1.5, style}) => {
  const base = {fill: 'none', stroke: color, strokeWidth, strokeLinecap: 'round' as const, strokeLinejoin: 'round' as const};
  let paths: ReactNode;
  switch (name) {
    case 'up': paths = <><path d="M12 19V5M6.5 10.5 12 5l5.5 5.5" {...base}/></>; break;
    case 'northeast': paths = <><path d="M6 18 18 6M7 6h11v11" {...base}/></>; break;
    case 'right': paths = <><path d="M4 12h15m-6-6 6 6-6 6" {...base}/></>; break;
    case 'plus': paths = <><path d="M12 5v14M5 12h14" {...base}/></>; break;
    case 'close': paths = <><path d="m6 6 12 12M18 6 6 18" {...base}/></>; break;
    case 'ellipsis': paths = <><circle cx="5" cy="12" r="1.4" fill={color}/><circle cx="12" cy="12" r="1.4" fill={color}/><circle cx="19" cy="12" r="1.4" fill={color}/></>; break;
    case 'mic': paths = <><rect x="9" y="3" width="6" height="12" rx="3" {...base}/><path d="M6 11v1a6 6 0 0 0 12 0v-1M12 18v3m-3 0h6" {...base}/></>; break;
    case 'check': paths = <><path d="m5 12 4.5 4.5L19 6" {...base}/></>; break;
    case 'sparkle': paths = <><path d="m12 2 2.5 7.5L22 12l-7.5 2.5L12 22l-2.5-7.5L2 12l7.5-2.5L12 2Z" {...base}/></>; break;
    case 'note': paths = <><rect x="4" y="3" width="16" height="18" rx="3" {...base}/><path d="M8 8h8M8 12h8M8 16h5" {...base}/></>; break;
    case 'lock': paths = <><rect x="6" y="10" width="12" height="11" rx="3" {...base}/><path d="M8 10V7a4 4 0 0 1 8 0v3" {...base}/></>; break;
    case 'search': paths = <><circle cx="10.5" cy="10.5" r="6.5" {...base}/><path d="m16 16 5 5" {...base}/></>; break;
    case 'sliders': paths = <><path d="M3 6h4m4 0h10M3 12h10m4 0h4M3 18h4m4 0h10" {...base}/><circle cx="9" cy="6" r="2" {...base}/><circle cx="15" cy="12" r="2" {...base}/><circle cx="9" cy="18" r="2" {...base}/></>; break;
  }
  return <svg width={size} height={size} viewBox="0 0 24 24" style={{flexShrink: 0, display: 'block', ...style}}>{paths}</svg>;
};

export const CursorMark: React.FC<{size?: number; color?: string; style?: CSSProperties}> = ({size = 32, color = palette.text, style}) => (
  <svg width={size} height={size} viewBox="0 0 40 40" style={{display: 'block', flexShrink: 0, overflow: 'visible', ...style}} aria-label="Doppiko cursor">
    {/* Original native companion's equilateral mark, shown in its rightward orientation. */}
    <path d="M6.1 3.7 35 20.2 7.4 37Z" fill={color}/>
  </svg>
);

const Brand: React.FC<{size?: number; markSize?: number}> = ({size = 26, markSize = 24}) => (
  <div style={{display: 'flex', alignItems: 'center', gap: 11, color: palette.text, flexShrink: 0}}>
    <CursorMark size={markSize}/><span style={{fontFamily: font.brand, fontSize: size, fontWeight: 500, letterSpacing: '-0.045em', lineHeight: 1}}>doppiko</span>
  </div>
);

const Pill: React.FC<{children: ReactNode; primary?: boolean; style?: CSSProperties}> = ({children, primary, style}) => (
  <div style={{display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: 11, borderRadius: 9999, padding: '13px 20px', fontFamily: font.ui, fontWeight: 500, fontSize: 18, color: primary ? '#161616' : palette.text, background: primary ? '#fff' : 'rgba(255,255,255,0.035)', border: `1px solid ${primary ? 'transparent' : palette.line}`, whiteSpace: 'nowrap', ...style}}>{children}</div>
);

const Eyebrow: React.FC<{children: ReactNode; style?: CSSProperties}> = ({children, style}) => (
  <div style={{fontFamily: font.ui, color: palette.secondary, fontSize: 14, fontWeight: 500, lineHeight: 1.4, letterSpacing: '0.11em', textTransform: 'uppercase', ...style}}>{children}</div>
);

const Wave: React.FC<{phase?: number; small?: boolean; color?: string}> = ({phase = 0, small = false, color = palette.text}) => (
  <div style={{display: 'flex', alignItems: 'center', gap: small ? 3 : 5, height: small ? 28 : 44}}>
    {Array.from({length: small ? 7 : 17}, (_, i) => {
      const count = small ? 7 : 17;
      const profile = Math.sin((i + 1) / (count + 1) * Math.PI);
      const height = (small ? 5 : 6) + profile * (small ? 19 : 34) * (0.57 + 0.43 * Math.sin(phase * 6 + i * 0.8));
      return <div key={i} style={{height, width: small ? 3 : 4, borderRadius: 4, background: color, opacity: 0.4 + profile * 0.6}}/>;
    })}
  </div>
);

export const Hotkey: React.FC<{active?: boolean; keys?: string[]}> = ({active = false, keys = ['⌃', '⌥']}) => (
  <div style={{display: 'inline-flex', gap: 9, padding: 10, border: `1px solid ${active ? 'rgba(255,255,255,0.45)' : palette.line}`, background: active ? 'rgba(255,255,255,0.07)' : 'rgba(20,20,20,0.92)', borderRadius: 26, fontFamily: font.ui}}>
    {keys.map((key, index) => <div key={`${key}-${index}`} style={{height: 62, minWidth: key.length > 2 ? 130 : 64, padding: '0 18px', display: 'flex', alignItems: 'center', justifyContent: 'center', borderRadius: 18, background: active ? '#fff' : 'rgba(255,255,255,0.055)', color: active ? '#111' : palette.text, fontSize: key.length > 2 ? 23 : 31, fontWeight: 500, boxShadow: active ? 'inset 0 -4px 0 rgba(0,0,0,0.12)' : 'inset 0 -3px 0 rgba(0,0,0,0.32)', border: `1px solid ${active ? '#fff' : 'rgba(255,255,255,0.1)'}`}}>{key}</div>)}
  </div>
);

export const AppWindow: React.FC<{children: ReactNode; title?: string; width?: number; style?: CSSProperties}> = ({children, title = 'Doppiko', width = 1200, style}) => (
  <div style={{width, overflow: 'hidden', borderRadius: 28, color: palette.text, fontFamily: font.ui, background: palette.canvas, border: `1px solid rgba(255,255,255,0.19)`, boxShadow: '0 24px 72px rgba(0,0,0,0.24)', ...style}}>
    <div style={{height: 42, display: 'flex', alignItems: 'center', padding: '0 18px', position: 'relative', borderBottom: `1px solid rgba(255,255,255,0.045)`, background: '#121212'}}>
      <div style={{display: 'flex', gap: 7}}>{['#6a6a6a', '#565656', '#444444'].map((color, i) => <div key={i} style={{width: 10, height: 10, background: color, borderRadius: 50, border: '1px solid rgba(255,255,255,0.12)'}}/>)}</div>
      <div style={{position: 'absolute', left: '50%', transform: 'translateX(-50%)', fontSize: 12, color: '#888', fontWeight: 500}}>{title}</div>
    </div>
    {children}
  </div>
);

export const ChatPanel: React.FC<{stage: number; width?: number; motion?: number}> = ({stage, width = 560, motion = stage}) => {
  const scale = width / 560;
  const phase = Math.floor(stage);
  const fraction = stage - phase;
  const reveal = (amount: number) => 1 - Math.pow(1 - clamp(amount), 3);
  const queryReveal = phase === 2 ? reveal(fraction / 0.20) : 1;
  const answerReveal = phase === 3 ? reveal(fraction / 0.20) : 1;
  const listen = phase === 1;
  const status = phase === 0 ? 'Ready when you are' : listen ? 'Listening…' : phase === 2 ? 'A moment of clarity' : phase === 3 ? 'Responding' : 'Ready for your next step';
  return <div style={{width, height: 700 * scale, display: 'flex', flexDirection: 'column', color: palette.text, fontFamily: font.ui, ...glass, borderRadius: 38 * scale, overflow: 'hidden'}}>
    <div style={{display: 'flex', alignItems: 'center', padding: `${27 * scale}px ${28 * scale}px`, gap: 13 * scale}}>
      <CursorMark size={25 * scale}/>
      <div style={{flex: 1}}><div style={{fontFamily: font.brand, fontWeight: 500, fontSize: 25 * scale, letterSpacing: '-0.04em'}}>doppiko</div><div style={{color: palette.muted, fontSize: 13 * scale, marginTop: 6 * scale}}>{status}</div></div>
      <Icon name="plus" size={19 * scale} color={palette.secondary}/><Icon name="ellipsis" size={22 * scale} color={palette.secondary} style={{marginLeft: 6 * scale}}/><Icon name="close" size={20 * scale} color={palette.secondary} style={{marginLeft: 6 * scale}}/>
    </div>
    <div style={{height: 1, background: palette.line, margin: `0 ${28 * scale}px`}}/>
    <div style={{flex: 1, padding: `${(phase <= 1 ? 25 : 29) * scale}px ${32 * scale}px`, display: 'flex', flexDirection: 'column', gap: (phase <= 1 ? 20 : 24) * scale}}>
      {phase <= 1 ? <>
        <Eyebrow style={{fontSize: 12 * scale, display: 'flex', alignItems: 'center', gap: 8 * scale}}><Icon name="sparkle" size={13 * scale}/> A LITTLE SPACE TO THINK</Eyebrow>
        <div style={{fontFamily: font.display, fontWeight: 500, fontSize: 40 * scale, lineHeight: 1.12, letterSpacing: '-0.04em'}}>What are we<br/>making today?</div>
        <div style={{color: palette.secondary, fontSize: 19 * scale, lineHeight: 1.55}}>One question. A fresh thought.<br/>A simpler next step.</div>
        {listen ? <div style={{marginTop: 14 * scale, display: 'flex', alignItems: 'center', gap: 18 * scale, color: palette.text}}><Wave phase={motion} small/><span style={{fontSize: 20 * scale}}>I'm listening.</span></div> : <div style={{marginTop: 8 * scale}}>{['Find a clear starting point', 'Try a small task together'].map((text, i) => <div key={text} style={{padding: `${14 * scale}px 0`, display: 'flex', alignItems: 'center', justifyContent: 'space-between', fontSize: 17 * scale, borderBottom: i === 0 ? `1px solid ${palette.line}` : undefined}}><span>{text}</span><span style={{fontSize: 13 * scale, color: palette.muted}}>0{i + 1} ↗</span></div>)}</div>}
      </> : <>
        <div style={{padding: `${18 * scale}px ${20 * scale}px`, borderRadius: 24 * scale, background: 'rgba(212,212,212,0.065)', opacity: queryReveal, transform: `translateY(${(1 - queryReveal) * 14 * scale}px)`}}>
          <Eyebrow style={{fontSize: 10 * scale, marginBottom: 10 * scale, color: palette.muted}}>YOU</Eyebrow>
          <div style={{fontSize: 20 * scale, lineHeight: 1.5, letterSpacing: '-0.015em'}}>Help me turn this brief<br/>into a clear plan.</div>
        </div>
        {phase >= 3 ? <div style={{padding: `3px ${3 * scale}px`, display: 'flex', flexDirection: 'column', gap: 15 * scale, opacity: answerReveal, transform: `translateY(${(1 - answerReveal) * 14 * scale}px)`}}>
          <Eyebrow style={{fontSize: 10 * scale, display: 'flex', alignItems: 'center', gap: 6 * scale, color: palette.muted}}><CursorMark size={12 * scale}/> DOPPIKO</Eyebrow>
          <div style={{fontSize: 23 * scale, lineHeight: 1.45, letterSpacing: '-0.025em'}}>Start with the outcome.<br/>Then choose the next step.</div>
          {phase >= 4 && <div style={{display: 'flex', flexDirection: 'column', gap: 15 * scale, marginTop: 4 * scale}}>{['Define the outcome', 'Keep only what matters', 'Make the first move'].map((text, i) => {
            const stepReveal = phase === 4 ? reveal((fraction - i * 0.10) / 0.16) : 1;
            return <div key={text} style={{display: 'flex', gap: 14 * scale, alignItems: 'center', fontSize: 17 * scale, opacity: stepReveal, transform: `translateY(${(1 - stepReveal) * 9 * scale}px)`}}><span style={{color: palette.muted, fontSize: 12 * scale}}>0{i + 1}</span><span>{text}</span></div>;
          })}</div>}
        </div> : <div style={{display: 'flex', gap: 10 * scale, color: palette.muted, fontSize: 17 * scale, alignItems: 'center', paddingLeft: 2 * scale}}><Wave phase={motion} small/><span>Finding the next step…</span></div>}
      </>}
    </div>
    <div style={{padding: `0 ${25 * scale}px ${23 * scale}px`}}>
      <div style={{display: 'flex', alignItems: 'center', gap: 12 * scale, padding: `${12 * scale}px ${12 * scale}px ${12 * scale}px ${16 * scale}px`, background: palette.frost, border: `1px solid ${palette.line}`, borderRadius: 999}}>
        <Icon name="mic" size={20 * scale} color={listen ? palette.text : palette.muted}/><span style={{fontSize: 17 * scale, color: listen ? palette.secondary : '#737373', flex: 1}}>{listen ? 'Hold to talk. Release to send.' : 'A thought, a question, a task…'}</span>
        <div style={{display: 'flex', alignItems: 'center', justifyContent: 'center', width: 35 * scale, height: 35 * scale, borderRadius: 50, background: phase >= 1 ? '#fff' : '#777', color: '#111'}}>{listen ? <div style={{width: 9 * scale, height: 9 * scale, background: '#111', borderRadius: 2}}/> : <Icon name="up" size={18 * scale}/>}</div>
      </div>
      <div style={{display: 'flex', alignItems: 'center', justifyContent: 'space-between', color: palette.muted, fontSize: 10 * scale, marginTop: 13 * scale, padding: `0 ${3 * scale}px`}}><span>Local interface demo</span><span>esc to close</span></div>
    </div>
  </div>;
};

const agentSteps = ['Read the task', 'Make a plan', 'Prepare the work', 'Ready for review'];

export const AgentPanel: React.FC<{progress: number; width?: number}> = ({progress, width = 620}) => {
  const p = clamp(progress);
  const scale = width / 620;
  const done = p >= 0.999;
  const completed = done ? 4 : Math.floor(p * 4);
  return <div style={{width, color: palette.text, fontFamily: font.ui, ...glass, borderRadius: 36 * scale, padding: 32 * scale}}>
    <div style={{display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 20 * scale}}><Brand size={26 * scale} markSize={24 * scale}/><span style={{fontSize: 13 * scale, color: palette.secondary, display: 'flex', gap: 7 * scale, alignItems: 'center'}}><span style={{width: 5, height: 5, background: done ? '#fff' : '#888', borderRadius: 5}}/>{done ? 'Ready' : 'Working'}</span></div>
    <div style={{height: 1, background: palette.line, margin: `${25 * scale}px 0 ${28 * scale}px`}}/>
    <Eyebrow style={{fontSize: 12 * scale, marginBottom: 13 * scale}}>A LITTLE LESS ROUTINE</Eyebrow>
    <div style={{fontSize: 37 * scale, fontFamily: font.display, fontWeight: 500, lineHeight: 1.15, letterSpacing: '-0.035em'}}>One task.<br/>A clear way forward.</div>
    <div style={{marginTop: 28 * scale, marginBottom: 20 * scale}}>{agentSteps.map((text, i) => {
      const isDone = i < completed;
      const active = !done && i === completed;
      return <div key={text} style={{display: 'flex', alignItems: 'center', gap: 17 * scale, height: 65 * scale, color: isDone || active ? palette.text : '#777'}}>
        <span style={{fontSize: 15 * scale, width: 24 * scale, color: active ? palette.text : palette.muted}}>0{i + 1}</span><span style={{flex: 1, fontSize: 23 * scale, letterSpacing: '-0.025em'}}>{text}</span>
        {isDone ? <Icon name="check" size={22 * scale}/> : active ? <svg width={24 * scale} height={24 * scale} viewBox="0 0 24 24"><circle cx="12" cy="12" r="9" fill="none" stroke="rgba(255,255,255,0.15)" strokeWidth="1.4"/><circle cx="12" cy="12" r="9" fill="none" stroke="#fff" strokeWidth="1.4" strokeDasharray={`${Math.max(0.12, (p * 4) % 1) * 56.55} 56.55`} transform="rotate(-90 12 12)"/></svg> : <span style={{width: 4 * scale, height: 4 * scale, borderRadius: 50, background: '#555', marginRight: 10 * scale}}/>}
      </div>;
    })}</div>
    <div style={{borderTop: `1px solid ${palette.line}`, paddingTop: 23 * scale, display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 15 * scale}}>
      <span style={{fontSize: 12 * scale, color: palette.muted}}>Local demo · no files are changed</span>
      <Pill primary={done} style={{fontSize: 14 * scale, padding: `${10 * scale}px ${16 * scale}px`}}>{done ? <><span>Review the plan</span><Icon name="northeast" size={15 * scale}/></> : 'Stop task'}</Pill>
    </div>
  </div>;
};

export const GuidanceCanvas: React.FC<{progress: number; width?: number; height?: number}> = ({progress, width = 1200, height = 700}) => {
  const p = clamp(progress);
  const sx = width / 1200;
  const sy = height / 700;
  const targetOpacity = clamp(p * 4);
  const lineProgress = clamp((p - 0.10) / 0.60);
  const bubbleOpacity = clamp((p - 0.35) / 0.18);
  return <AppWindow title="Project notes" width={width} style={{height, background: '#101010', borderRadius: 28 * sx}}>
    <div style={{height: height - 42, position: 'relative', display: 'flex', fontFamily: font.ui, color: palette.text}}>
      <div style={{width: 218 * sx, padding: `${29 * sy}px ${22 * sx}px`, borderRight: `1px solid ${palette.line}`, background: '#121212', flexShrink: 0}}>
        <div style={{display: 'flex', alignItems: 'center', gap: 9 * sx, fontSize: 17 * sx, marginBottom: 30 * sy}}><Icon name="note" size={20 * sx}/><span>Project notes</span></div>
        <Eyebrow style={{fontSize: 10 * sx, color: '#777', marginBottom: 15 * sy}}>WORKSPACE</Eyebrow>
        {['Launch brief', 'Draft outline', 'Next steps'].map((text, i) => <div key={text} style={{padding: `${11 * sy}px ${10 * sx}px`, borderRadius: 10 * sx, marginBottom: 5 * sy, fontSize: 14 * sx, background: i === 0 ? '#252525' : 'transparent', color: i === 0 ? palette.text : '#999'}}>{text}</div>)}
      </div>
      <div style={{padding: `${36 * sy}px ${54 * sx}px`, width: 730 * sx}}>
        <Eyebrow style={{fontSize: 11 * sx, color: '#888', marginBottom: 20 * sy}}>PROJECT / LAUNCH</Eyebrow>
        <div style={{fontFamily: font.display, fontSize: 42 * sx, fontWeight: 500, letterSpacing: '-0.035em', marginBottom: 16 * sy}}>Launch brief</div>
        <div style={{fontSize: 17 * sx, color: '#aaa', lineHeight: 1.55, marginBottom: 39 * sy}}>A small, useful release. A clear story.<br/>One place to begin.</div>
        <div style={{fontSize: 23 * sx, fontWeight: 500, marginBottom: 14 * sy, letterSpacing: '-0.025em'}}>The outcome</div>
        <div style={{fontSize: 19 * sx, color: palette.secondary, lineHeight: 1.6, maxWidth: 570 * sx}}>Help people understand what Doppiko does<br/>in one focused, thoughtful product film.</div>
        <div style={{height: 1, background: palette.line, margin: `${31 * sy}px 0`}}/>
        <div style={{fontSize: 22 * sx, fontWeight: 500, marginBottom: 15 * sy, letterSpacing: '-0.025em'}}>Keep it simple</div>
        {['Show the interaction.', 'Give every movement a purpose.', 'Leave room to think.'].map((text) => <div key={text} style={{fontSize: 17 * sx, color: '#999', lineHeight: 1.8, display: 'flex', gap: 12 * sx}}><span style={{color: '#666'}}>—</span>{text}</div>)}
      </div>
      <svg width={width} height={height - 42} viewBox={`0 0 ${width} ${height - 42}`} style={{position: 'absolute', inset: 0, overflow: 'visible', pointerEvents: 'none'}}>
        <rect x={255 * sx} y={216 * sy} width={619 * sx} height={146 * sy} rx={19 * sx} fill="none" stroke="rgba(255,255,255,0.9)" strokeWidth={1.4 * sx} opacity={targetOpacity} strokeDasharray={1600 * sx} strokeDashoffset={1600 * sx * (1 - clamp(p / .3))}/>
        <path d={`M ${874 * sx} ${328 * sy} C ${965 * sx} ${328 * sy}, ${981 * sx} ${207 * sy}, ${1060 * sx} ${207 * sy}`} fill="none" stroke="rgba(255,255,255,0.7)" strokeWidth={1.3 * sx} strokeLinecap="round" pathLength={1} strokeDasharray={1} strokeDashoffset={1 - lineProgress}/>
      </svg>
      <div style={{position: 'absolute', top: 160 * sy, right: 34 * sx, width: 250 * sx, opacity: bubbleOpacity, transform: `translateY(${(1 - bubbleOpacity) * 12 * sy}px)`, padding: `${20 * sy}px ${20 * sx}px`, ...glass, borderRadius: 22 * sx}}>
        <div style={{display: 'flex', alignItems: 'center', gap: 7 * sx, marginBottom: 12 * sy}}><CursorMark size={15 * sx}/><span style={{fontFamily: font.brand, fontSize: 17 * sx, fontWeight: 500}}>doppiko</span></div>
        <div style={{fontSize: 22 * sx, lineHeight: 1.3, letterSpacing: '-0.025em', marginBottom: 13 * sy}}>Start with<br/>the outcome.</div>
        <div style={{fontSize: 13 * sx, color: palette.secondary, lineHeight: 1.5}}>Everything else follows<br/>from this one decision.</div>
      </div>
      <div style={{position: 'absolute', bottom: 20 * sy, right: 24 * sx, display: 'flex', alignItems: 'center', gap: 7 * sx, fontSize: 10 * sx, color: '#6f6f6f'}}><Icon name="lock" size={11 * sx}/> Simulated guidance · interface preview</div>
    </div>
  </AppWindow>;
};

export const Workspace: React.FC<{width?: number; compact?: boolean}> = ({width = 1200, compact = false}) => {
  const scale = width / 1200;
  return <AppWindow title="Doppiko" width={width} style={{borderRadius: 28 * scale}}>
    <div style={{padding: `${24 * scale}px ${32 * scale}px ${30 * scale}px`, fontFamily: font.ui, color: palette.text}}>
      <div style={{...glass, borderRadius: 999, display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: `${10 * scale}px ${13 * scale}px ${10 * scale}px ${21 * scale}px`, marginBottom: 27 * scale}}>
        <Brand size={24 * scale} markSize={21 * scale}/>
        <div style={{display: 'flex', alignItems: 'center', gap: 27 * scale, fontSize: 14 * scale, color: palette.secondary}}><span style={{padding: `${10 * scale}px ${16 * scale}px`, background: palette.frost, color: palette.text, border: `1px solid ${palette.line}`, borderRadius: 999}}>Workspace</span><span>History</span><span>Settings</span></div>
        <Pill primary style={{fontSize: 13 * scale, padding: `${11 * scale}px ${17 * scale}px`}}>New conversation <Icon name="plus" size={14 * scale}/></Pill>
      </div>
      <div style={{display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 16 * scale}}><Eyebrow style={{fontSize: 10 * scale}}>YOUR PERSONAL WORKSPACE</Eyebrow><span style={{fontSize: 10 * scale, color: palette.secondary}}>• Local demo</span></div>
      <div style={{position: 'relative', overflow: 'hidden', borderRadius: 36 * scale, background: palette.horizon, minHeight: compact ? 260 * scale : 310 * scale, padding: `${31 * scale}px ${34 * scale}px`, border: '1px solid rgba(255,255,255,0.16)', display: 'flex', alignItems: 'center', gap: 30 * scale}}>
        <div style={{flex: 1}}>
          <div style={{fontFamily: font.display, fontSize: 47 * scale, fontWeight: 500, lineHeight: 1.04, letterSpacing: '-0.045em', color: '#fff'}}>Less noise.<br/>More clarity.</div>
          <div style={{fontSize: 15 * scale, lineHeight: 1.5, color: 'rgba(255,255,255,0.83)', marginTop: 21 * scale}}>A little companion for your questions,<br/>your next steps, and your focus.</div>
          <div style={{display: 'flex', alignItems: 'center', gap: 17 * scale, marginTop: 24 * scale}}><Pill primary style={{fontSize: 13 * scale, padding: `${12 * scale}px ${18 * scale}px`}}>Start a conversation <Icon name="northeast" size={13 * scale}/></Pill><span style={{fontFamily: font.mono, fontSize: 12 * scale, color: 'rgba(255,255,255,0.75)'}}>⌥ Space</span></div>
        </div>
        <div style={{width: 278 * scale, transform: 'rotate(-2deg)', padding: 22 * scale, borderRadius: 25 * scale, background: 'rgba(20,20,22,.9)', border: `1px solid rgba(255,255,255,0.20)`}}>
          <Brand size={17 * scale} markSize={14 * scale}/><div style={{height: 1, background: palette.line, margin: `${17 * scale}px 0 ${22 * scale}px`}}/>
          <div style={{fontFamily: font.display, fontSize: 26 * scale, fontWeight: 500, lineHeight: 1.15, letterSpacing: '-0.035em'}}>Where shall<br/>we begin?</div>
          <div style={{fontSize: 12 * scale, lineHeight: 1.5, marginTop: 15 * scale, color: palette.secondary}}>One question. One next step.<br/>A little more clarity.</div>
          <div style={{display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginTop: 20 * scale, background: palette.frost, border: `1px solid ${palette.line}`, padding: `${10 * scale}px ${12 * scale}px`, borderRadius: 999}}><Wave small phase={0.8}/><span style={{fontSize: 11 * scale, color: '#aaa', marginRight: 18 * scale}}>I'm here.</span><div style={{background: '#fff', color: '#111', width: 25 * scale, height: 25 * scale, display: 'flex', alignItems: 'center', justifyContent: 'center', borderRadius: 50}}><Icon name="up" size={12 * scale}/></div></div>
        </div>
      </div>
      {!compact && <div style={{display: 'flex', gap: 50 * scale, paddingTop: 26 * scale, alignItems: 'flex-start'}}>
        <div style={{width: 260 * scale, paddingTop: 7 * scale}}><div style={{fontFamily: font.display, fontSize: 29 * scale, fontWeight: 500, lineHeight: 1.16, letterSpacing: '-0.035em'}}>One small<br/>movement.</div><div style={{fontSize: 13 * scale, lineHeight: 1.6, color: palette.secondary, marginTop: 12 * scale}}>Less switching.<br/>More of what matters.</div></div>
        <div style={{flex: 1}}>{[['Talk it through', 'Start with a question. Voice or text.'], ['See the next step', 'A useful hint, right where you need it.'], ['Hand off the routine', 'A small task, ready for your review.']].map(([title, subtitle], i) => <div key={title} style={{display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: `${11 * scale}px 0`}}><div><div style={{fontSize: 16 * scale, fontWeight: 500, marginBottom: 6 * scale}}>{title}</div><div style={{fontSize: 12 * scale, color: palette.secondary}}>{subtitle}</div></div><div style={{fontSize: 12 * scale, display: 'flex', gap: 19 * scale, color: palette.secondary}}>0{i + 1}<Icon name="northeast" size={14 * scale}/></div></div>)}</div>
      </div>}
      <div style={{...glass, borderRadius: 24 * scale, marginTop: 23 * scale, padding: `${13 * scale}px ${18 * scale}px`, display: 'flex', alignItems: 'center', justifyContent: 'space-between'}}><div style={{display: 'flex', gap: 12 * scale, alignItems: 'center', color: '#939393', fontSize: 14 * scale}}><Icon name="note" size={17 * scale}/><span>Where shall we begin?</span></div><div style={{width: 31 * scale, height: 31 * scale, background: '#777', borderRadius: 50, color: '#111', display: 'flex', alignItems: 'center', justifyContent: 'center'}}><Icon name="up" size={17 * scale}/></div></div>
      <div style={{display: 'flex', justifyContent: 'space-between', fontSize: 9 * scale, color: '#7f7f7f', marginTop: 11 * scale}}><span>Only on your Mac. A local interface demo.</span><span>Doppiko / 0.2</span></div>
    </div>
  </AppWindow>;
};

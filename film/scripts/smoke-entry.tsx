import React from 'react';
import {AbsoluteFill, Composition, registerRoot, useCurrentFrame} from 'remotion';

const RuntimeSmoke = () => {
  const frame = useCurrentFrame();
  return <AbsoluteFill style={{backgroundColor:'#0a0a0a',color:'#ededed',fontFamily:'Arial, sans-serif',display:'flex',justifyContent:'center',alignItems:'center',fontSize:28}}>
    <div style={{opacity:Math.min(1,(frame+1)/5)}}>Doppiko renderer ready</div>
  </AbsoluteFill>;
};
registerRoot(() => <Composition id="RuntimeSmoke" component={RuntimeSmoke} durationInFrames={15} fps={30} width={640} height={360}/>);

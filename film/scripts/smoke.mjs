import path from 'node:path';
import fs from 'node:fs';
import {bundle} from '@remotion/bundler';
import {openBrowser,renderStill,renderMedia,selectComposition,getVideoMetadata} from '@remotion/renderer';
import {root,out} from './runtime.mjs';

const serveUrl=await bundle({entryPoint:path.join(root,'scripts/smoke-entry.tsx'),outDir:path.join(root,'.cache/smoke-bundle'),publicDir:path.join(root,'public')});
const browser=await openBrowser('chrome',{browserExecutable:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',logLevel:'warn'});
try {
 const composition=await selectComposition({serveUrl,id:'RuntimeSmoke',puppeteerInstance:browser});
 await renderStill({serveUrl,composition,puppeteerInstance:browser,output:path.join(out,'runtime-smoke.png'),frame:10,imageFormat:'png'});
 const outputLocation=path.join(out,'runtime-smoke.mp4');
 await renderMedia({serveUrl,composition,puppeteerInstance:browser,outputLocation,codec:'h264',concurrency:2,pixelFormat:'yuv420p',crf:22,x264Preset:'fast',logLevel:'warn'});
 const metadata=await getVideoMetadata(outputLocation);
 fs.writeFileSync(path.join(out,'runtime-smoke.json'),JSON.stringify(metadata,null,2));
 console.log('REMOTION_RUNTIME_SMOKE_OK',JSON.stringify(metadata));
} finally {await browser.close({silent:true});}

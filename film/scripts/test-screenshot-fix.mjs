import fs from 'node:fs';
import path from 'node:path';
import {renderMedia} from '@remotion/renderer';
import {createRuntime, out} from './runtime.mjs';
import {resolveProfile} from './render-profiles.mjs';

const startedAt = Date.now();
const profile = resolveProfile([`--profile=${process.env.REMOTION_TEST_PROFILE || 'master'}`]);
const concurrency = profile.concurrency;
const frameCount = Number(process.env.REMOTION_TEST_FRAMES || 30);
const startFrame = Number(process.env.REMOTION_TEST_START_FRAME || (profile.fps === 60 ? 880 : 440));
const sampleName = process.env.REMOTION_TEST_NAME || 'screenshot-fix-60-sample';
const runtime = await createRuntime({id: profile.compositionId});
const outputLocation = path.join(out, `${sampleName}.mp4`);
let last = -1;
try {
  await renderMedia({
    serveUrl: runtime.serveUrl,
    composition: runtime.composition,
    puppeteerInstance: runtime.browser,
    outputLocation,
    frameRange: [startFrame, startFrame + frameCount - 1],
    codec: 'h264',
    pixelFormat: 'yuv420p',
    colorSpace: 'bt709',
    crf: profile.crf,
    imageFormat: 'jpeg',
    jpegQuality: profile.jpegQuality,
    x264Preset: 'ultrafast',
    concurrency,
    scale: profile.scale,
    audioBitrate: '320k',
    logLevel: 'info',
    onBrowserLog: runtime.onBrowserLog,
    onProgress: ({progress, renderedFrames, encodedFrames}) => {
      const percent = Math.floor(progress * 100);
      if (percent >= last + 10 || percent === 100) {
        last = percent;
        console.log(`${percent}% · ${renderedFrames}/${frameCount} frames · ${encodedFrames} encoded`);
      }
    },
  });
  fs.writeFileSync(path.join(out, `${sampleName}.json`), JSON.stringify({
    file: outputLocation,
    frameRange: [startFrame, startFrame + frameCount - 1], fps: profile.fps,
    width: Math.round(1920 * profile.scale), height: Math.round(1080 * profile.scale),
    ...runtime.browserSettings,
    imageFormat: 'jpeg', jpegQuality: profile.jpegQuality, concurrency, x264Preset: 'ultrafast',
    elapsedSeconds: (Date.now() - startedAt) / 1000,
  }, null, 2));
  console.log(`Sample ready: ${outputLocation}`);
} finally {
  await runtime.browser.close({silent: true});
}

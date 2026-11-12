import fs from 'node:fs';
import path from 'node:path';
import {renderStill} from '@remotion/renderer';
import {createRuntime, out} from './runtime.mjs';

const supplied = process.argv.find((v) => v.startsWith('--frames='))?.split('=')[1];
const frames = supplied ? supplied.split(',').map(Number) : [90, 285, 450, 660, 900, 1170];
if (frames.some((f) => !Number.isInteger(f) || f < 0 || f >= 1260)) throw new Error('Frames must be integers from0 to1259.');
const names = ['introducing-doppiko', 'one-shortcut', 'talk-naturally', 'see-the-next-step', 'from-task-to-done', 'keep-your-flow'];
const stillsDirectory = path.join(out, 'stills');
fs.mkdirSync(stillsDirectory, {recursive: true});
const runtime = await createRuntime();
try {
  const manifest = [];
  for (let index = 0; index < frames.length; index++) {
    const frame = frames[index];
    const file = `${String(index + 1).padStart(2, '0')}-${names[index] || 'keyframe'}-f${String(frame).padStart(4, '0')}.png`;
    const output = path.join(stillsDirectory, file);
    await renderStill({
      serveUrl: runtime.serveUrl,
      composition: runtime.composition,
      puppeteerInstance: runtime.browser,
      output,
      imageFormat: 'png',
      frame,
      logLevel: 'warn',
      onBrowserLog: runtime.onBrowserLog,
    });
    const png = fs.readFileSync(output);
    if (png.readUInt32BE(16) !== 1920 || png.readUInt32BE(20) !== 1080) throw new Error(`Wrong dimensions: ${file}`);
    manifest.push({file, frame, time: frame / 30, width: 1920, height: 1080});
    console.log(`Still ${index + 1}/${frames.length}: ${output}`);
  }
  fs.writeFileSync(path.join(stillsDirectory, 'manifest.json'), JSON.stringify(manifest, null, 2));
} finally {
  await runtime.browser.close({silent: true});
}

import fs from 'node:fs';
import path from 'node:path';
import {renderStill, selectComposition} from '@remotion/renderer';
import {createRuntime, out} from './runtime.mjs';

const directory = path.join(out, 'generated-keyframes');
fs.mkdirSync(directory, {recursive: true});
const names = ['01-clarity.png', '02-just-ask.png', '03-next-step.png', '04-intent-to-done.png'];
// One bundle and browser for all four image compositions. Do not run while
// another export is bundling into the same .cache/remotion-bundle directory.
const runtime = await createRuntime({id: 'Keyframe01'});
try {
  const manifest = [];
  for (let index = 0; index < 4; index++) {
    const id = `Keyframe0${index + 1}`;
    const inputProps = {index};
    const composition = index === 0 ? runtime.composition : await selectComposition({
      serveUrl: runtime.serveUrl, id, inputProps, puppeteerInstance: runtime.browser, logLevel: 'warn',
    });
    const output = path.join(directory, names[index]);
    await renderStill({
      serveUrl: runtime.serveUrl, composition, inputProps, puppeteerInstance: runtime.browser,
      output, imageFormat: 'png', frame: 0, logLevel: 'warn', onBrowserLog: runtime.onBrowserLog,
    });
    const png = fs.readFileSync(output);
    if (png.readUInt32BE(16) !== 1920 || png.readUInt32BE(20) !== 1080) throw new Error(`Wrong dimensions: ${names[index]}`);
    manifest.push({file: names[index], composition: id, source: `public/keyframes/${names[index]}`, width: 1920, height: 1080});
    console.log(`Generated keyframe ${index + 1}/4: ${output}`);
  }
  fs.writeFileSync(path.join(directory, 'manifest.json'), JSON.stringify(manifest, null, 2));
} finally {
  await runtime.browser.close({silent: true});
}

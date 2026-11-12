import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {execFileSync} from 'node:child_process';
import {bundle} from '@remotion/bundler';
import {ensureBrowser, openBrowser, selectComposition} from '@remotion/renderer';

// A viewport capture returns black on this Mac's native headless Chrome. Keep
// surface capture unless explicitly testing the alternative capture path.
export const captureMode = process.env.REMOTION_CAPTURE_MODE || (process.env.DISABLE_FROM_SURFACE ? 'viewport' : 'surface');
if (captureMode === 'viewport') process.env.DISABLE_FROM_SURFACE = '1';
else delete process.env.DISABLE_FROM_SURFACE;

export const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
export const out = path.join(root, 'out');
export const compositionId = 'DoppikoLaunch';

let browserSettings;
export const resolveBrowserSettings = async () => {
  if (browserSettings) return browserSettings;
  const requestedBrowser = process.env.REMOTION_BROWSER_EXECUTABLE;
  const kind = process.env.REMOTION_BROWSER_KIND || (requestedBrowser ? 'custom' : 'pinned');
  const chromeMode = process.env.REMOTION_CHROME_MODE || (kind === 'pinned' ? 'headless-shell' : 'chrome-for-testing');
  const installed = kind === 'pinned' ? await ensureBrowser({chromeMode, logLevel: 'info'}) : null;
  const browserExecutable = requestedBrowser || (kind === 'native'
    ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : installed?.path);
  if (!browserExecutable) throw new Error('No browser executable available.');
  const chromiumOptions = process.env.REMOTION_GL ? {gl: process.env.REMOTION_GL} : {};
  browserSettings = {browserExecutable, chromeMode, chromiumOptions, forceDeviceScaleFactor: 1,
    browserVersion: execFileSync(browserExecutable, ['--version'], {encoding: 'utf8'}).trim(), capture: captureMode};
  return browserSettings;
};

export const createRuntime = async ({id = compositionId} = {}) => {
  fs.mkdirSync(out, {recursive: true});
  const options = await resolveBrowserSettings();
  console.log(`Bundling ${id}…`);
  const serveUrl = await bundle({
    entryPoint: path.join(root, 'src/index.ts'),
    publicDir: path.join(root, 'public'),
    outDir: path.join(root, '.cache/remotion-bundle'),
    enableCaching: true,
    onProgress: (p) => { if (p === 100) console.log('Bundle ready.'); },
  });
  const browser = await openBrowser('chrome', {
    browserExecutable: options.browserExecutable,
    chromeMode: options.chromeMode,
    forceDeviceScaleFactor: options.forceDeviceScaleFactor,
    chromiumOptions: options.chromiumOptions,
    logLevel: 'warn',
  });
  try {
    const composition = await selectComposition({
      serveUrl,
      id,
      puppeteerInstance: browser,
      logLevel: 'warn',
    });
    const expectedFps = id === 'DoppikoLaunch60' ? 60 : 30;
    const expectedFrames = /^Keyframe0[1-4]$/.test(id) ? 120 : expectedFps * 42;
    if (composition.width !== 1920 || composition.height !== 1080 || composition.fps !== expectedFps || composition.durationInFrames !== expectedFrames) {
      throw new Error(`Unexpected composition format: ${JSON.stringify(composition)}`);
    }
    const browserLog = path.join(out, 'browser-render.log');
    const onBrowserLog = (entry) => {
      fs.appendFileSync(browserLog, `${JSON.stringify(entry)}\n`);
    };
    return {serveUrl, browser, composition, onBrowserLog, browserSettings: options};
  } catch (error) {
    await browser.close({silent: true});
    throw error;
  }
};

import fs from 'node:fs';
import path from 'node:path';
import {spawn} from 'node:child_process';
import {getVideoMetadata, renderMedia} from '@remotion/renderer';
import {createRuntime, out, root, resolveBrowserSettings} from './runtime.mjs';
import {resolveProfile} from './render-profiles.mjs';
import {canReuseRender, sha256File, sourceFingerprint} from './render-cache.mjs';

const profile = resolveProfile();
const outputLocation = path.join(out, profile.outputName);
const manifestPath = path.join(out, `render-${profile.name}.json`);
const temporalReport = path.join(out, `temporal-${profile.name}.json`);
const startedAt = Date.now();
const settings = {...profile, ...await resolveBrowserSettings()};
const fingerprint = sourceFingerprint(settings);
fs.mkdirSync(out, {recursive: true});
if (!process.argv.includes('--force') && canReuseRender({manifestPath, fingerprint, outputLocation})) {
  console.log(`Reusing unchanged, temporally verified export: ${outputLocation}`);
  process.exit(0);
}
// Invalidate a prior success marker before replacing its media file.
fs.writeFileSync(manifestPath, JSON.stringify({cacheValid: false, fingerprint, settings, startedAt: new Date(startedAt).toISOString()}, null, 2));
console.log(`Profile ${profile.name}: ${Math.round(1920 * profile.scale)}×${Math.round(1080 * profile.scale)} · ${profile.fps}fps · ${profile.concurrency} workers · ${profile.x264Preset}`);
const runtime = await createRuntime({id: profile.compositionId});
const renderStartedAt = Date.now();
let lastReport = -1;
try {
  await renderMedia({
    serveUrl: runtime.serveUrl, composition: runtime.composition,
    puppeteerInstance: runtime.browser, outputLocation,
    codec: profile.codec, pixelFormat: profile.pixelFormat, colorSpace: profile.colorSpace,
    crf: profile.crf, jpegQuality: profile.jpegQuality, imageFormat: profile.imageFormat,
    x264Preset: profile.x264Preset, concurrency: profile.concurrency, scale: profile.scale,
    audioBitrate: profile.audioBitrate, hardwareAcceleration: profile.hardwareAcceleration,
    logLevel: 'info', onBrowserLog: runtime.onBrowserLog,
    onProgress: ({progress, renderedFrames, encodedFrames}) => {
      const percent = Math.floor(progress * 100);
      if (percent >= lastReport + 5 || percent === 100) {
        lastReport = percent;
        console.log(`${percent}% · ${renderedFrames}/${profile.fps * 42} rendered · ${encodedFrames} encoded · ${((Date.now() - renderStartedAt) / 1000).toFixed(1)}s`);
      }
    },
  });
} finally {
  await runtime.browser.close({silent: true});
}
const renderSeconds = (Date.now() - renderStartedAt) / 1000;
const metadata = await getVideoMetadata(outputLocation);
const width = Math.round(1920 * profile.scale);
const height = Math.round(1080 * profile.scale);
if (metadata.width !== width || metadata.height !== height || Math.abs(metadata.fps - profile.fps) > 0.01 || Math.abs(metadata.durationInSeconds - 42) > 0.1) {
  throw new Error(`Export format verification failed: ${JSON.stringify(metadata)}`);
}
console.log('Checking every decoded frame for captured screenshot corruption…');
const qaArguments = [path.join(root, 'scripts/check-video-temporal.py'), outputLocation, '--report', temporalReport];
if (process.env.FFMPEG_EXECUTABLE) qaArguments.push('--ffmpeg', process.env.FFMPEG_EXECUTABLE);
const qaExitCode = await new Promise((resolve, reject) => {
  const child = spawn(process.env.PYTHON_EXECUTABLE || 'python3', qaArguments, {stdio: 'inherit'});
  child.once('error', reject);
  child.once('exit', resolve);
});
const temporal = fs.existsSync(temporalReport) ? JSON.parse(fs.readFileSync(temporalReport, 'utf8')) : null;
const passed = qaExitCode === 0 && temporal?.passed === true && temporal.decodedFrames === profile.fps * 42;
const manifest = {
  cacheValid: passed, fingerprint, file: outputLocation, fileSha256: sha256File(outputLocation),
  width, height, fps: profile.fps, frames: profile.fps * 42, durationSeconds: 42,
  bytes: fs.statSync(outputLocation).size, settings, metadata,
  temporalReport, temporalReportSha256: temporal ? sha256File(temporalReport) : null,
  renderedAt: new Date().toISOString(), renderSeconds, elapsedSeconds: (Date.now() - startedAt) / 1000,
};
fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2));
if (!passed) throw new Error(`Temporal QA failed. The export is not eligible for cache reuse. Inspect ${temporalReport}`);
console.log(`Verified export: ${outputLocation} · render ${renderSeconds.toFixed(1)}s · total ${manifest.elapsedSeconds.toFixed(1)}s`);

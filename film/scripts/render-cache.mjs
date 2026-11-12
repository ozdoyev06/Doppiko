import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {root} from './runtime.mjs';

export const sha256File = (file) => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');

export const sourceFingerprint = (settings) => {
  const hash = crypto.createHash('sha256').update(JSON.stringify(settings));
  const visit = (relative) => {
    const absolute = path.join(root, relative);
    if (!fs.existsSync(absolute)) return;
    if (fs.statSync(absolute).isDirectory()) {
      for (const name of fs.readdirSync(absolute).sort()) visit(path.join(relative, name));
    } else hash.update(relative).update('\0').update(fs.readFileSync(absolute)).update('\0');
  };
  for (const input of ['src', 'public', 'scripts', 'package.json', 'package-lock.json', 'remotion.config.ts', 'tsconfig.json']) visit(input);
  return hash.digest('hex');
};

// A valid MP4 decoder cannot detect corrupted browser screenshots. This exact
// export must also have passed temporal QA before it is eligible for reuse.
export const canReuseRender = ({manifestPath, fingerprint, outputLocation}) => {
  try {
    const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
    if (!manifest.cacheValid || manifest.fingerprint !== fingerprint || manifest.fileSha256 !== sha256File(outputLocation)) return false;
    const report = JSON.parse(fs.readFileSync(manifest.temporalReport, 'utf8'));
    return manifest.temporalReportSha256 === sha256File(manifest.temporalReport)
      && report.passed === true && report.decodeExitCode === 0
      && report.tiledScreenshotCount === 0 && report.largeDiscontinuityCount === 0
      && report.decodedFrames === manifest.frames;
  } catch { return false; }
};

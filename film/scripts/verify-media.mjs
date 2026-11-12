import fs from 'node:fs';
import path from 'node:path';
import {getVideoMetadata} from '@remotion/renderer';
import {out} from './runtime.mjs';
import {resolveProfile} from './render-profiles.mjs';

const profile = resolveProfile();
const fps = profile.fps;
const suppliedFile = process.argv.find((arg) => arg.startsWith('--file='))?.slice(7);
const output = suppliedFile ? path.resolve(suppliedFile) : path.join(out, profile.outputName);
if (!fs.existsSync(output)) throw new Error(`Video not found: ${output}`);
const metadata = await getVideoMetadata(output);
if (metadata.width !== Math.round(1920 * profile.scale) || metadata.height !== Math.round(1080 * profile.scale)) throw new Error(`Wrong video size: ${JSON.stringify(metadata)}`);
if (Math.abs(metadata.durationInSeconds - 42) > 0.1) throw new Error(`Wrong duration: ${metadata.durationInSeconds}`);
if (Math.abs(metadata.fps - fps) > 0.01) throw new Error(`Wrong fps: ${metadata.fps}`);
fs.writeFileSync(path.join(out, `verified-${profile.name}-metadata.json`), JSON.stringify(metadata, null, 2));
console.log(JSON.stringify(metadata, null, 2));

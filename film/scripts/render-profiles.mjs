import os from 'node:os';

// More tabs are not automatically faster on a 2-core / 8 GB Intel Mac.
const logicalCpus = os.availableParallelism?.() || os.cpus().length;
export const recommendedConcurrency = Math.min(2, logicalCpus, os.totalmem() < 6 * 1024 ** 3 ? 1 : 2);

export const profiles = {
  fast: {compositionId: 'DoppikoLaunch', fps: 30, scale: 2 / 3, crf: 20, jpegQuality: 90,
    outputName: 'Doppiko-Launch-Fast-720p30.mp4'},
  review: {compositionId: 'DoppikoLaunch', fps: 30, scale: 1, crf: 20, jpegQuality: 90,
    outputName: 'Doppiko-Launch-Review-1080p30.mp4'},
  master: {compositionId: 'DoppikoLaunch60', fps: 60, scale: 1, crf: 16, jpegQuality: 95,
    outputName: 'Doppiko-Launch-Fixed-1080p60.mp4'},
  preview: {compositionId: 'DoppikoLaunch', fps: 30, scale: 2 / 3, crf: 22, jpegQuality: 85,
    outputName: 'Doppiko-Launch-Preview-720p30.mp4'},
};

export const resolveProfile = (args = process.argv.slice(2)) => {
  const explicit = args.find((arg) => arg.startsWith('--profile='))?.split('=')[1];
  const name = explicit || (args.includes('--60') ? 'master' : args.includes('--preview') ? 'preview' : 'fast');
  if (!profiles[name]) throw new Error(`Unknown render profile: ${name}. Use fast, review, master, or preview.`);
  const concurrency = Number(process.env.REMOTION_CONCURRENCY || recommendedConcurrency);
  if (!Number.isInteger(concurrency) || concurrency < 1 || concurrency > logicalCpus) {
    throw new Error(`REMOTION_CONCURRENCY must be an integer from 1 to ${logicalCpus}.`);
  }
  return {name, ...profiles[name], concurrency, imageFormat: 'jpeg', x264Preset: 'ultrafast',
    codec: 'h264', pixelFormat: 'yuv420p', colorSpace: 'bt709', audioBitrate: '320k', hardwareAcceleration: 'disable'};
};

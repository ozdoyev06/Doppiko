#!/usr/bin/env python3
"""Check decoded frames for screenshot tiling and large temporal discontinuities.

Uses only the Python standard library and FFmpeg. This supplements codec/decode
validation: a valid MP4 can still contain a corrupted captured browser frame.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

WIDTH, HEIGHT = 160, 90
FRAME_BYTES = WIDTH * HEIGHT


def inspect_metadata(ffmpeg, video):
    probe = subprocess.run([ffmpeg, '-hide_banner', '-i', str(video)], capture_output=True, text=True)
    match = re.search(r'(\d+(?:\.\d+)?) fps', probe.stderr)
    if not match:
        raise RuntimeError('Could not determine the video frame rate with FFmpeg.')
    return float(match.group(1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('video', type=Path)
    local_ffmpeg = Path(__file__).resolve().parents[2] / 'reference/python/imageio_ffmpeg/binaries/ffmpeg-macos-x86_64-v7.1'
    parser.add_argument('--ffmpeg', default=os.environ.get('FFMPEG_EXECUTABLE') or os.environ.get('FFMPEG_BINARY') or shutil.which('ffmpeg') or (str(local_ffmpeg) if local_ffmpeg.is_file() else None))
    parser.add_argument('--report', type=Path)
    parser.add_argument('--fps', type=float, help='Override metadata frame rate.')
    parser.add_argument('--start-frame', type=int, default=0, help='Original timeline offset for a rendered segment.')
    parser.add_argument('--jump-threshold', type=float, default=3.0, help='Mean pixel difference on the 0–255 grayscale scale.')
    parser.add_argument('--blank-contrast-threshold', type=float, default=0.15, help='Reject flat captures; Doppiko always has visible footer text. Use 0 for films with intentional blank frames.')
    args = parser.parse_args()
    if not args.ffmpeg:
        parser.error('Provide --ffmpeg /path/to/ffmpeg or set FFMPEG_EXECUTABLE.')
    if not args.video.is_file():
        parser.error(f'Video not found: {args.video}')
    fps = args.fps or inspect_metadata(args.ffmpeg, args.video)
    started = time.monotonic()
    command = [args.ffmpeg, '-hide_banner', '-nostdin', '-loglevel', 'error', '-i', str(args.video),
               '-an', '-vf', f'scale={WIDTH}:{HEIGHT}:flags=area', '-f', 'rawvideo', '-pix_fmt', 'gray', '-']
    error_log = tempfile.TemporaryFile()
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=error_log)
    metrics = []
    previous = None
    # The original corrupt surface repeated every 756 px horizontally at 1920 px.
    # At this analysis scale, that is exactly 63 px. Require visible content so
    # ordinary blank frames cannot be flagged as tiled screenshots.
    shift = 63
    while True:
        frame = process.stdout.read(FRAME_BYTES)
        if not frame:
            break
        if len(frame) != FRAME_BYTES:
            raise RuntimeError('Truncated decoded raw frame.')
        mean = sum(frame) / FRAME_BYTES
        contrast = sum(abs(value - mean) for value in frame) / FRAME_BYTES
        adjacent = None if previous is None else sum(abs(a - b) for a, b in zip(frame, previous)) / FRAME_BYTES
        repeated = sum(abs(frame[row * WIDTH + x] - frame[row * WIDTH + x + shift])
                       for row in range(HEIGHT) for x in range(WIDTH - shift)) / ((WIDTH - shift) * HEIGHT)
        metrics.append({'frame': len(metrics), 'timelineFrame': args.start_frame + len(metrics),
                        'timeSeconds': round((args.start_frame + len(metrics)) / fps, 6),
                        'mean': round(mean, 6), 'contrast': round(contrast, 6),
                        'adjacentMAD': None if adjacent is None else round(adjacent, 6),
                        'repeatShiftMAD': round(repeated, 6),
                        'tiledScreenshot': repeated < 0.8 and contrast > 0.3 and repeated / contrast < 0.15,
                        'blankCapture': contrast < args.blank_contrast_threshold})
        previous = frame
    code = process.wait()
    error_log.seek(0)
    error = error_log.read().decode('utf-8', errors='replace')
    error_log.close()
    if code:
        raise RuntimeError(f'FFmpeg decode failed ({code}): {error}')
    tiles = [m for m in metrics if m['tiledScreenshot']]
    blanks = [m for m in metrics if m['blankCapture']]
    jumps = [m for m in metrics if m['adjacentMAD'] is not None and m['adjacentMAD'] > args.jump_threshold]
    largest = sorted((m for m in metrics if m['adjacentMAD'] is not None), key=lambda m: m['adjacentMAD'], reverse=True)[:20]
    result = {
        'passed': bool(metrics) and not tiles and not jumps and not blanks,
        'decodeExitCode': code,
        'file': str(args.video.resolve()), 'fps': fps, 'decodedFrames': len(metrics),
        'analysisDimensions': [WIDTH, HEIGHT], 'elapsedSeconds': round(time.monotonic() - started, 3),
        'tiledScreenshotCount': len(tiles), 'tiledScreenshotFrames': [m['timelineFrame'] for m in tiles],
        'blankCaptureCount': len(blanks), 'blankCaptureFrames': [m['timelineFrame'] for m in blanks],
        'largeDiscontinuityCount': len(jumps), 'largeDiscontinuityThreshold': args.jump_threshold,
        'largeDiscontinuities': jumps, 'largestAdjacentChanges': largest,
        'limitations': ['Tiling detector targets the repeated 756 px browser surface found in the original export.',
                        'Large differences are review flags, not proof of defects: hard cuts can be intentional.',
                        'Flat-frame rejection assumes the persistent Doppiko footer; disable it for intentional blank frames.',
                        'This check supplements visual review and does not replace it.'],
        'perFrame': metrics,
    }
    report = args.report or args.video.with_name(args.video.stem + '-temporal.json')
    report.parent.mkdir(parents=True, exist_ok=True)
    report.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps({k: result[k] for k in ['passed', 'fps', 'decodedFrames', 'elapsedSeconds', 'tiledScreenshotCount', 'blankCaptureCount', 'largeDiscontinuityCount']}, indent=2))
    print(f'Report: {report}')
    return 0 if result['passed'] else 1


if __name__ == '__main__':
    sys.exit(main())

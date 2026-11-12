# Corrected export verification

Verified on 9 November 2026. The current master is `Doppiko-Launch-Fixed-1080p60.mp4`. The earlier `Doppiko-Launch-1080p60.mp4` link is also updated to the corrected file.

## What was fixed

The original MP4 was codec-valid but contained malformed browser screenshots: 238 frames with repeated image tiles and one blank frame. Metadata and a successful decode did not detect this visual defect. System Chrome 157 reproduced the problem. The matching official Chrome Headless Shell 134.0.6998.35 passed controlled 30-frame and 120-frame tests and was used to rebuild the entire master with Remotion 4.0.412. The scene animation and design are unchanged.

## Final master

| Property | Result |
| --- | --- |
| Video | 1920×1080, 60 fps, 2,520 frames |
| Duration | 42.000 seconds of video; 42.048-second container from AAC padding |
| Codec | H.264, yuv420p, BT.709 |
| Audio | AAC, 48 kHz, stereo |
| Final audio peak | -8.9 dBFS; no clipping |
| Full audio/video decode | Exit 0 with FFmpeg `-xerror`; no decode errors |
| Repeated screenshot tiles | 0 across all 2,520 frames |
| Blank captures | 0 across all 2,520 frames |
| Large temporal jumps | 0 across all 2,520 frames |
| File size | 24,182,715 bytes |
| SHA-256 | `d46825b70e0e561bf9800de2e6bafd10c8c74c8740723bf8cea6ee16eef32303` |

Exact final-video frames 901 and 2101, which were malformed in the original export, were visually inspected. Both now show the complete intended scene, readable text, and intact interface.

## Faster iteration

- `npm run render` and `npm run render:fast`: 720p / 30 fps review.
- `npm run render:review`: 1080p / 30 fps review.
- `npm run render:60` or `npm run render:master`: 1080p / 60 fps master.
- Reuse requires matching source/assets/settings/browser, video hash, and a successful all-frame verification report. Failed exports are never marked reusable.
- The corrected full master rendered in 548.0 seconds; total including startup and automatic temporal QA was 604.7 seconds on this 2-core Intel Mac.
- An actual unchanged master export returned in **2.60 seconds**, rendering zero new frames.

Runtime script syntax checks passed. A 30-frame test of the fast profile also passed at 1280×720 / 30 fps with zero tiled, blank, or discontinuous frames. The four generated-image exports remain 1920×1080, with distinct hashes and verified source matches. The portable source includes assets, licenses, original audio, prompts, and the reusable temporal checker. Python 3 and a full FFmpeg are required for decoded-frame QA.

The temporal checker targets the screenshot tiling found in this film, blank captures, and large discontinuities. It supplements visual review. Local evidence is in `out/temporal-master.json`, `out/full-decode-fixed.json`, `out/cache-hit.json`, and `out/flicker-qa/`. The portable archive includes a concise final verification report in `delivery/`.

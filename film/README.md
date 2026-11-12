# Doppiko launch film

An editable 42-second product film with English copy, a 1920×1080 / 60 fps master, and an original stereo score. The interface follows Doppiko's dark, Dimension-inspired design: frosted panels, restrained typography, white pill controls, and a dusk horizon.

## Preview and edit

Use Node.js and npm for the project. The decoded-frame verification also requires Python 3 and a full FFmpeg executable on `PATH`, or its path in `FFMPEG_EXECUTABLE`. This Mac already has the required FFmpeg; a fresh checkout must provide it separately.

```bash
npm ci --cache .cache/npm
npm run studio
```

Open http://localhost:3000 and select `DoppikoLaunch60`. Edit the film in `src/DoppikoFilm.tsx` and the product surfaces in `src/SceneUI.tsx`. Local fonts and assets are bundled in `public/`.

## Export

```bash
npm run typecheck
npm run render:fast     # 720p / 30 fps for checking changes
npm run render:review   # 1080p / 30 fps
npm run render:60       # 1080p / 60 fps final master
npm run keyframes
npm run stills
```

- `out/Doppiko-Launch-Fixed-1080p60.mp4`: H.264, 60 fps, yuv420p, BT.709, AAC stereo.
- `out/Doppiko-Launch-Fast-720p30.mp4`: the fast review export.
- `out/generated-keyframes/`: four image compositions exported at 1920×1080, with a manifest.
- `out/stills/`: editable-film control renders, with exact frame numbers and timestamps.
- `out/verified-master-metadata.json`: dimensions, duration, and frame-rate verification from `npm run verify:60`.

The `DoppikoLaunch60` master has 2,520 frames. `DoppikoLaunch` is a 30 fps / 1,260-frame version of the same 42-second film. Animation is sampled at the composition's actual frame rate. `npm run render` uses the fast 720p / 30 fps profile; `npm run render:master` is an alias for the full HD / 60 fps master.

Every video export runs a decoded-frame check for the repeated screenshot fragments found in the original render, blank captures, and large temporal jumps. A successful export is reused when the source files, assets, render settings, browser version, video hash, and verification report are unchanged. Add `-- --force` to render again; it does not disable verification. Render timing and exact settings are saved in `out/render-<profile>.json`.

For selected control frames, run `npm run stills -- --frames=90,285,450,660,870,1050,1170`. Frame numbers refer to the 30 fps composition. The standalone `Keyframe01`–`Keyframe04` compositions each last 120 frames at 30 fps.

## Deliverables

- `storyboard.json`: shot timings and English copy.
- `keyframe-prompts.md`: the full built-in ImageGen prompt set and references.
- `public/keyframes/`: four original generated direction images, 1672×941. Full HD exports preserve their proportions with a negligible edge crop.
- `public/audio/score.wav`: the original 42-second score. Separate music and interface stems, the generator, and `audio-cue-sheet.md` are included.
- `QA.md`: final export verification and visual review notes.
- [`captions/Doppiko-Launch.en.srt`](captions/Doppiko-Launch.en.srt): optional English captions.

The master uses editable English product UI layers based on the native app and the generated direction images. The four raster images also have their own standalone compositions. The workflow scenes are staged product demos, rather than recordings of live API calls. The native application now includes OpenAI integrations; see the [app README](../README.md) for current capabilities, setup, and limitations. No stock footage or third-party music is used. Font licenses and source URLs are included in `public/fonts/`; source attribution is in `public/licenses/`.

## Runtime notes

Remotion is pinned to 4.0.412 for this Intel Mac running macOS 14.8.7. Its compositor supports macOS 13 and later; the newer 4.0.542 compositor requires macOS 15. The pinned renderer emits a cosmetic diagnostic version warning; native PNG and full H.264 export were verified successfully.

Rendering uses the official Chrome Headless Shell version paired with the pinned Remotion renderer. It downloads once and remains cached locally. The system's newer Chrome produced intermittently tiled screenshots and must not be used for this project. Each render uses a fixed device scale of 1 and an isolated browser profile. Rendering defaults to at most two concurrent pages on this Mac. On macOS, `taskpolicy -a npm run render:60` avoids background CPU scheduling.

Fast exports reduce pixel count and frame count. The master retains 1920×1080 / 60 fps and the same animation. The ultrafast H.264 encoder preset reduces encoding time; cached successful exports skip both frame rendering and encoding.

All motion is deterministic and frame-driven. Use Remotion frames for animation rather than CSS animations or wall-clock timers.

## References

- [Rendering video](https://www.remotion.dev/docs/renderer/render-media)
- [Rendering stills](https://www.remotion.dev/docs/renderer/render-still)
- [Frame-based animation](https://www.remotion.dev/docs/animating-properties)

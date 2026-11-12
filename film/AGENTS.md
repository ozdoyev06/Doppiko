# Doppiko film workflow

- Use `npm run render:fast` for reviewing changes. It exports 720p / 30 fps with the same 42-second timing. Use `npm run render:review` when full HD review is needed.
- Export the final master with `npm run render:60` only after the requested changes are ready. It preserves 1920×1080 / 60 fps. Reuse an unchanged verified export; do not add `--force` routinely.
- Keep the pinned Remotion version and its matching official Chrome Headless Shell. The installed system Chrome produced tiled and blank screenshots in this project. Browser version 134.0.6998.35 was validated with Remotion 4.0.412 on this Mac.
- Keep animation frame-driven and deterministic. There are no required wall-clock animations or random effects.
- A successful codec decode is insufficient: `scripts/check-video-temporal.py` must pass for the entire final video. Review actual encoded frames when investigating a visual defect. The export script handles this check and only caches a passing result.
- Prefer short frame-range tests when changing renderer settings. Do not run competing browser renders against the shared bundle directory.
- Render settings and elapsed times are saved in `out/render-<profile>.json`. Update the portable source archive after source changes.
- Video work is contained in this directory. The native macOS app and its local demo state do not need rebuilding for film changes.

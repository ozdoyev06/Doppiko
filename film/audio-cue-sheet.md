# Doppiko — Quiet momentum

Original42-second instrumental score and interface sound design, synthesized for this film. No sampled tracks, copied melodies, vocals or external audio services.

## Deliverables

- `public/audio/score.wav` — final mix,48kHz stereo16-bit PCM.
- `public/audio/music-bed.wav` — warm suspended chord bed.
- `public/audio/interface-sounds.wav` — tactile clicks, rounded low pulses, soft transitions and final resolve.
- `public/audio/audio-analysis.json` — duration, level, sample-boundary and file-hash checks.
- `scripts/make-audio.mjs` — deterministic original synthesis; `make-audio.py` is a convenience launcher.

Use the final mix once, at volume1.0, from frame0. Remotion can reduce this to0.8–0.9 if dialog or voiceover is later added. The scene timing is intentional; avoid stacking an additional generic music bed.

| Time | Scene | Sound intention |
|---:|---|---|
|0.0–0.8|Opening breath|Soft300ms fade, low warm sustained texture|
|0.8|Brand appears|Rounded low pulse, restrained high resolve|
|5.0|Call the assistant|Small tactile accent with short stereo sweep|
|11.0|Talk naturally|Soft chord change and a sparse glass overtone|
|17.0|See the next step|Gentle boundary pulse; individual annotations receive quiet clicks|
|24.0|Delegate the task|Low pulse and suspended harmonic lift; checklist sounds remain light|
|31.0|Return to workspace|Warm widening chord, no dramatic drop|
|37.5|Final brand|Soft two-note suspended resolve|
|40.0–42.0|End hold|Quiet last accent;1.5-second fade to digital silence|

The pad uses slow overlapping envelopes and conservative upper harmonics. There is no kick/hi-hat loop, repeated notification-beep rhythm or loud cinematic impact. The synthetic sound does not imply live microphone capture.

Regenerate with `node scripts/make-audio.mjs` (or `python3 scripts/make-audio.py`) from the film directory. No npm or pip package, network connection or external sample library is required.

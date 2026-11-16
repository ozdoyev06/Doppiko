# Doppiko for macOS

**1.0.2 · build 51 · macOS 14+ · native Rust/AppKit**

Hold **Control + Option**, speak, and point at objects with your mouse. Release
the keys to transcribe the command with OpenAI and let Doppiko answer or carry out
the task. Text chat is also available. **Escape / Stop** cancels the current task
and releases owned input. **Option + Space** opens the top island for typing.
The two-key recording chord is configurable in Settings.

The app has a black native interface, San Francisco typography, SF Symbols,
streamed replies, local conversation history and a hovering top island. Pointing
gestures retain separate regions and chronology rather than one ambiguous line.
The system pointer performs actions; there is no separate fake clicking cursor.

## 1.0.2

Fixed a chat UI stall after a successful OpenAI response. Stream fragments now
share one chat paint per frame, and existing message views are retained instead
of rebuilding both transcripts for every token. UI queue processing has a frame
budget and scoped autorelease pools. An offline `--stream-check DIR` check sends
a burst through the real UI channel and verifies final-answer persistence.

## 1.0.1

Fixed first-request HTTP 400 failures: production prompt-cache keys now stay within
the API's 64-character limit. The HTTP client also bounds arbitrary cache keys and
reports the rejected parameter and sanitized server reason instead of suggesting
that every malformed request is a key/balance problem. Regression coverage checks
the actual agent key and a mocked provider rejection.

## Runtime

All Doppiko-owned production application/helper logic lives in `src/` and is Rust.
The host uses AppKit, CoreGraphics, Accessibility, AVFoundation and CoreAudio.
The offline wake worker links the pinned MIT whisper.cpp CPU library; this is a
third-party C/C++ dependency, not a Swift application or custom Objective-C++ bridge.
The old Swift sources and [previous README](migration/LEGACY_README.md) remain as
migration/reference material. `scripts/build.sh` does not invoke Swift tooling.

Capabilities include native screen/UI inspection, smooth system input, exact
text-edit backup and conflict-checked restore, non-overwriting file moves and undo,
a persistent drawing canvas, optional web search, and optional Komek.AI integration.
Komek remains a separate download for users who need head control; its camera is
not loaded into the Doppiko host.

## Long tasks and games

A keyboard lease is a short input plan, not the task duration. A request such as
“Play this game for 4 hours” retains that duration across short observed plans.
Only native-reported delivered control is credited; model/network/focus waiting
does not count as gameplay. There is no overall 75-second or per-round task cap.
Open-ended play continues until Stop, a genuine blocker, or the spending boundary.

When the target loses focus, owned keys are released and Doppiko waits locally
for the same verified game process. No model calls run just to wait. Returning to
the game produces a fresh observation and a new plan, rather than replaying old
keys. A one-time handoff from Doppiko's own window hides its UI before control;
an unrelated foreground app is not forced away. Lock, Escape, target exit and
physical takeover release input. A temporary power assertion prevents idle sleep
only while work is active, without changing system Energy settings.

Actual compatibility depends on each game's input/focus behavior. This does not
guarantee successful play in every game or make model/network latency disappear.

## Durable agent and memory

The local journal commits intent before mutation and the observed result after it.
Restart recovery reconciles uncertain effects before any further mutation.
Completion requires current evidence for the unfinished plan and latest change;
a promise or successful event dispatch is insufficient. Hidden canvas windows
retain their actual document PNG and revision for later inspection.

Conversation history, exact edit memory and file transaction IDs are distinct.
The model receives bounded recent call/result pairs and local summaries while
original goals and unresolved operations survive compaction. No paid background
summarizer is used. The journal periodically commits one atomic full checkpoint
to bound disk use during long sessions. Chat deletion writes a persistent fence
against late workers and removes its task/evidence memory.

File operations are scoped to Desktop, Documents, Downloads and Doppiko Workspace.
Folder access can be granted through Settings. Moves preserve leaf symlinks and
refuse overwrites; changed files are never blindly restored. Exact undo is scoped
to its conversation/transaction and native edit restores check for newer changes.

## OpenAI and cost

An OpenAI API key is stored only in macOS Keychain. Never put it in chat, source,
screenshots or commits. Existing Keychain/history/profile/spending migrate locally;
the original legacy history file is retained.

The default economical model is `gpt-5-nano` while available. Its announced
shutdown is **2026-12-11**; the retired selection switches to `gpt-6-luna` from
that date. Luna is also selectable manually. There is no hidden expensive model
fallback. Requests explicitly use Standard processing. See
[official pricing](https://developers.openai.com/api/docs/pricing) and
[shutdown dates](https://developers.openai.com/api/docs/deprecations).

Voice commands use `gpt-4o-mini-transcribe`; speech uses streamed
`gpt-4o-mini-tts` PCM with a bounded local cache. Only complete public answer
sentences are queued for early speech; cancelled generations cannot restart audio.
Speech charges are estimated because raw PCM responses do not report token usage.

Wake detection for “Doppiko / Doppika / Доппико / Доппика” runs locally, independently
of the interface language, with a checksum-verified ~31 MB model. The microphone
listens while this optional setting is on. Silence after the name makes no OpenAI
call. Push-to-talk has no fixed short recording cutoff and stops on key release.

Stable instructions/tool schemas use OpenAI prompt caching. Provider cache hits
are not guaranteed. Local result projection, tool selection and history compaction
reduce repeated context without a second model. Explicit online/current-information
requests can use built-in web search with clickable source links. Search costs
$0.01 per search plus model tokens, so it is not added to every game frame.
See [research and design decisions](migration/agent-research.md).

A persistent spending ledger reserves estimated cost before network dispatch and
settles reported usage afterward. Ambiguous interrupted requests retain a
conservative hold; rejected/unsent requests do not count as completed billing.
There is no artificial daily allowance. OpenAI balance/rate limits still apply.

## Build and verify

Requires Rust and an Apple C/C++ SDK/toolchain. The first build downloads and
checksum-verifies pinned whisper.cpp sources and, if absent, a pinned CMake tool.
Builds target the current Mac architecture; this repository does not claim a
prebuilt universal binary.

```sh
cargo test --locked --lib --jobs 2
./scripts/build.sh --qa --debug
./scripts/build.sh --launch
```

The script signs with an available Apple Development identity, falling back to
ad-hoc signing when none exists. Stable signing is needed for stable macOS
permission identity. Installation retains the previous app under
`~/Applications/Doppiko Builds/` and registers the app with Launch Services.
No running task is forcibly terminated by the build script.

Offline verification modes make no OpenAI requests:

```sh
dist/RustQA/Doppiko.app/Contents/MacOS/Doppiko --snapshot .build/ui-check
dist/RustQA/Doppiko.app/Contents/MacOS/Doppiko --native-check .build/native-check
```

Native checks use a disposable owned child window. They report unavailable TCC
checks as inconclusive without prompting and never post global test input or
modify user documents. Wake tests use recorded/synthetic fixtures; they are not
a guarantee of perfect recognition in every room/voice.

Migration acceptance and verification evidence: [parity checklist](migration/parity.json).
Dependency notices: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

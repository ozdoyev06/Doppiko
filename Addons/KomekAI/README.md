# Komek.AI Head Control 0.3.1 for macOS

A separate, optional Doppiko module for macOS 14+. Komek can also run on its own. It moves the system pointer using head motion and offers an optional dwell click, disabled by default.

The module uses AVFoundation and Apple Vision locally. It has no OpenAI integration, remote inference, downloadable model weights, exercise library, or speech recognizer. Doppiko does not bundle this application or its camera code in `Doppiko.app`.

## Download and install

Open the [Komek.AI 0.3.1 release](https://github.com/ozdoyev06/Doppiko/releases/tag/komek-v0.3.1). The repository is private: sign in to GitHub with an account that has access. Doppiko opens this page in the browser; GitHub credentials are not embedded in the application.

In Doppiko, choose **Дополнения → Установить пакет…**, then select the downloaded `KomekAI-0.3.1-macOS.zip` or a built `Komek.AI Head Control.app`. GitHub's source-code archives are not installation packages. The managed location is `~/Applications/Doppiko Add-ons/Komek.AI Head Control.app`. A standalone copy may instead be placed in `~/Applications` or `/Applications`.

The installer checks the bundle, code-signature integrity and archive paths, preserves macOS quarantine metadata, and keeps the previous installation if an update cannot be committed. It accepts a local package explicitly selected by the user, including an ad hoc or Apple Development build. This integrity check does not make such a build notarized or replace Gatekeeper. Stop Komek before updating it.

The current pilot uses **Apple Development** signing and contains an **Intel x86_64** binary. Apple silicon requires Rosetta or a native build from source. No Developer ID identity or publicly notarized installer is provided for this release. Gatekeeper is not disabled or bypassed; public distribution requires Developer ID signing and notarization.

## Start and stop

1. Open Komek from Doppiko's **Дополнения** page, Finder, or the Doppiko command **«Открой Комек АИ»**. The launcher intent is handled locally after text entry or speech recognition; a spoken request still uses Doppiko's normal OpenAI transcription. Opening the window does not start the camera or move the cursor.
2. Press **Начать** in Komek. Grant **Camera** and **Accessibility** to **Komek.AI Head Control** when requested. These are separate from Doppiko's permissions. Center your face and hold still for 30 stable valid samples to calibrate the neutral pose; elapsed time depends on the camera.
3. Move your head gently. Adjust sensitivity, smoothing, dead zone and axis inversion to fit the camera and your range of motion. Preferences persist locally.
4. **Control + Shift + K** pauses or resumes pointer control. **Пауза** is also available in the window and menu bar. Pausing leaves the explicitly started camera preview running; **Остановить** releases the camera.
5. Optional dwell click waits for about 1.7 seconds of pointer stability, clicks once, and rearms after moving away by about 48 px. It starts disabled. Losing the face, seeing multiple faces or receiving invalid tracking data suppresses pointer input and resets calibration/dwell state.
6. Closing the window leaves the menu-bar controls available. Use **Остановить** or **Quit** there to release the camera. The window can be reopened from the menu. Removing the module does not remove or disable Doppiko.

## Camera preview and privacy

The live preview is **not mirrored**. Landmarks are drawn over the same processed frame using the same orientation and aspect-fit rectangle, so the points correspond to the visible face. The horizontal movement signal comes from nose landmarks in that raw camera coordinate system; pitch uses Vision when available, with a local nose-position fallback. Missing horizontal landmarks pause input instead of silently changing control axes.

Camera analysis runs on the Mac. Komek does not send frames, face landmarks or pose measurements to Doppiko, OpenAI or another server, and does not record frames in normal use. Doppiko's screen-context feature is separate: a visible preview window can appear in a screen capture that the user submits through Doppiko. Preview delivery is bounded so old frames do not accumulate. Starting the module, receiving a URL or receiving a Doppiko coordination message never enables its camera automatically.

Camera access and Accessibility belong to the separate bundle `ai.komek.headcontrol`. Doppiko's microphone, screen-recording and Accessibility grants do not authorize Komek. A changed signing identity may require permission to be granted again in System Settings → Privacy & Security.

Version 0.3.1 checks the exact permission needed by the cursor driver with `CGPreflightPostEventAccess()`, rather than treating AX client trust as event-posting authorization. It requests access only on an explicit action, checks it again before moving/clicking, and clears an obsolete permission error when both required capabilities become available. Permissions becoming available never start tracking automatically.

If Settings shows an enabled entry but the current copy remains blocked, use **Перезапустить** in Komek's permissions section. The same installed bundle reopens idle. **Показать текущую копию** reveals the application that needs the grant; an old ad hoc development copy with the same name may have a different code identity. No TCC database or unrelated permissions are reset.

The read-only command below reports the camera, AX and event-posting checks independently, without opening a camera, posting events, displaying permission prompts or registering a hotkey:

```bash
open -n "dist/Komek.AI Head Control.app" --args --permissions-check /tmp/komek-permissions
```

It writes `permissions.json` with mode 0600. The internal relaunch helper validates its spawning parent and waits for that process to exit before reopening the same bundle, so a restart does not conflict with the emergency-pause shortcut.

`--cursor-check OUTPUT_DIRECTORY` is a separate, explicit input diagnostic. On an unlocked Mac with event-posting access, it calls the production cursor driver to move four pixels, checks the actual position and restores it only if no competing movement was observed. It never clicks or starts the camera. The private `cursor-check.json` distinguishes the OS permission checks from verified event delivery; `ready` alone does not establish delivery. A locked session skips cursor events.

## Two cursor roles and local coordination

Komek controls the **system pointer** with the head. Doppiko displays its own **animated AI cursor** while performing computer-use actions; both ultimately act on the same macOS system pointer.

The applications coordinate through local IPC using distributed start/end notifications. While Doppiko performs desktop automation, Komek suspends pointer movement and dwell click, discards the old motion state, and requires fresh calibration afterward. If Komek opens during an existing task, it asks the host for its current automation state. Notifications carry no camera frames or face landmarks and never start a stopped camera. This coordination is optional: head control also works when Doppiko is not running.

```text
Doppiko.app                         Komek.AI Head Control.app
  AI cursor and desktop actions       local camera + face landmarks
           │                                    │
           └──── local automation start/end ────┘
                                                │
                                  head-controlled system pointer
```

## Build separately

From the Doppiko repository root, with macOS 14+ and compatible Xcode Command Line Tools:

```bash
cd Addons/KomekAI
./scripts/swift.sh test --jobs 1
./build-mac.sh
open "dist/Komek.AI Head Control.app"
```

The build creates:

- `dist/Komek.AI Head Control.app`
- `dist/KomekAI-0.3.1-macOS.zip`
- `dist/SHA256SUMS.txt`

`build-mac.sh` builds for the current Mac's architecture. It chooses Developer ID first, then Apple Development, then ad hoc if neither is available. Set `KOMEK_SIGN_IDENTITY` to choose an identity explicitly. The camera entitlement is included with the hardened runtime; the script verifies the signature but does not notarize the result. A local Apple Development/ad hoc build is a pilot artifact, not a universal or publicly notarized distribution.

The main Doppiko build does not build or copy this module into its bundle. Komek's build and camera permissions remain separate.

## Verification and remaining checks

For 0.3.0, **23 math and safety-state tests passed**. They cover face coordinates, horizontal/vertical directions, inversion, filters, calibration, invalid samples, face loss, stalled frames, dwell-click state and display-boundary geometry. They do not exercise a physical camera, real head movement, Accessibility dialogs, actual pointer injection or interprocess cursor coordination.

For 0.3.1, all **30 tests passed**, including seven permission-state checks for differing AX/event-posting results, partial grants, revocation/regrant and clearing a stale message only once after access is available.

On the development Mac, re-adding the installed signed copy in System Settings repaired a stale enabled entry: the same installed bundle then reported camera, AX and event-posting access as authorized. The native restart button reopened that bundle idle, and its permission-request controls disappeared. No unrelated privacy grants were reset.

Native windows were inspected at normal and compact sizes. Synthetic pixel checks passed for wide and square previews: aspect-fit placement, landmark alignment, horizontal orientation and vertical orientation. Reproduce with:

```bash
"dist/Komek.AI Head Control.app/Contents/MacOS/KomekHead" --snapshot /tmp/komek-ui
"dist/Komek.AI Head Control.app/Contents/MacOS/KomekHead" --preview-check /tmp/komek-preview
```

`--snapshot` renders the native window at two sizes. `--preview-check` uses an asymmetric generated test image and independent pixel probes. These modes save only synthetic/UI output and do not open a camera, request permissions, inject cursor events or use the network.

The explicit `--camera-check OUTPUT_DIRECTORY` passed with a real camera: 1280×720, 64 preview frames, 39 frames with one detected face, up to 148 landmarks, no mirroring or capture errors. No real frames were saved, cursor events were not injected, and no network was used.

This mode allows up to 30 seconds for the first preview, then observes ten seconds. It reports configuration, running state, sample-buffer and analyzed-frame counts to distinguish device startup from analysis delays. Physical pointer control, latency, movement direction, fatigue, camera interruptions and multi-monitor boundaries still need hands-on testing on the target Mac; the camera and synthetic checks cannot establish those results.

## Origin and platform implementation

The motion-processing approach is adapted from the original Python Komek.AI design: neutral calibration, One Euro smoothing, dead zone, speed shaping, motion limits and face-loss protection. The Windows MediaPipe/OpenCV/PyAutoGUI pipeline was reimplemented with macOS AVFoundation, Apple Vision, Core Graphics and SwiftUI. It is not a byte-for-byte Python port; movement characteristics need on-device tuning.

## Apple documentation

- [Camera authorization on macOS](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos)
- [Vision face observations](https://developer.apple.com/documentation/vision/vnfaceobservation)
- [Accessibility authorization](https://developer.apple.com/documentation/applicationservices/1459186-axisprocesstrustedwithoptions)
- [Core Graphics events](https://developer.apple.com/documentation/coregraphics/cgevent)

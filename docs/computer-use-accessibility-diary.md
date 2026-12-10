# Computer Use accessibility diary

This file records implementation findings and verification evidence. It does not store screen contents, clicked labels, or user activity.

## 2026-12-10 — Native control meaning at click coordinates

### Finding

- Doppiko already sends OpenAI's built-in Responses `computer` tool call and returns the matching call ID with a fresh screenshot.
- The foreground application's Accessibility tree was already attached to the next model round, but `modelContext` stripped every `value` field. The reader only requested values for text roles, so button/toggle state and some native labels were absent even when macOS exposed them.
- A click receipt only contained coordinates. It did not identify the native AX element under that point.
- Replacing the API client with the Python/Node Computer Toolset would not grant macOS Accessibility semantics; those SDKs still require the app's own desktop driver and permission/session handling.

### Change

- Preserve bounded `AXValue` only for known non-editable control roles (buttons, menus, toggles, tabs, sliders, etc.). Keep editable values and protected subtrees out of the computer model context.
- Include AX help, selected/expanded state, enabled state, available actions, and screenshot-relative bounds. Preserve truncation and read-failure metadata so the model knows when the map is incomplete.
- During the cursor's travel animation, hit-test the upcoming click point through macOS Accessibility. Add the target's role/name/state/action to the completed click receipt when macOS exposes it. The click receipt explicitly describes the dispatched input; the following screenshot and fresh AX map remain the evidence of the actual result.
- Add request context explaining how to align the AX bounds with the screenshot while treating UI strings as untrusted page data.

### Verification

- Added policy regression cases for hidden button values, boolean control state, exact click-target summary, and editable-text exclusion.
- First `swift test --filter DesktopUIInspectionPolicyTests` attempt stopped because the nearly full system volume ran out of space while SwiftPM emitted its module cache. No tests completed in that attempt.
- Retrying with two build jobs compiled the application target, then stopped while emitting the XCTest module because the volume ran out of space. Swift emitted follow-on test type errors after that failure; no test cases executed, so those are not counted as valid test results.
- Production version 105 compiled, passed bundle/codesign verification, installed, and launched. `git diff --check` passed. The app build emitted existing deprecation/concurrency warnings elsewhere in the project.
- The targeted XCTest suite still needs a rerun on a Mac with enough free space; this check is explicitly unresolved.

### API integration decision

OpenAI's current Computer Use guide describes the SDK loop for Python/Node and requires the application to provide the desktop driver, execute actions, and return screenshots. Doppiko is a native Swift macOS app, so it keeps its Responses API transport and native `computer` tool wire adapter; the fix is to supply the app-only macOS Accessibility evidence alongside that tool. This avoids introducing a second runtime without improving the model's view of the Mac UI. See [OpenAI Computer Use](https://developers.openai.com/api/docs/guides/tools-computer-use) and [SDKs and CLI](https://developers.openai.com/api/docs/libraries).

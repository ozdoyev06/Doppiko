# Computer Use accessibility diary

This file records implementation findings and verification evidence. It does not store screen contents, clicked labels, or user activity.

## 2026-12-10 — Preserve the action chain and stop repeated clicks

### Finding

- `runActionTurn` replaced `previousCalls` with the latest model response each round. Earlier computer calls and their screenshots therefore disappeared from the next stateless Responses request; only short driver notes remained.
- The native Computer Use instruction block existed, but `runActionTurn` passed `instructions = ""` after a temporary diagnostic commit. The model therefore received no standing rule to track cumulative work or change strategy after an unchanged click.
- The API image policy intentionally retains one current computer screenshot. That makes an explicit ordered action ledger necessary for the earlier rounds in this stateless path.

### Change

- Add a bounded per-task action ledger with each native action, driver receipt, the accessible control under a click or keyboard focus, available native actions, and a safe Accessibility state-change summary. Typed text is never copied into it.
- Restore the app and language instructions on every response, and re-enable native Computer Use guidance. It now tells the model to use the cumulative action ledger and fresh screen together, avoid re-clicking the same semantic control without new evidence, and stop after a second failed route.
- Track repeated clicks by accessible control identity when available, otherwise by exact screenshot point. If one click leaves the target state and screenshot unchanged, suppress the next click on that same target, even if the model chooses another pixel, click count, or mouse button. Return the paired screenshot receipt so OpenAI can choose a different action. If it asks for that blocked click again, end with the concrete observed blocker instead of looping. A different action remains available.
- Keep the existing native OpenAI computer tool and the one-current-screenshot policy; no alternate computer-use service or text parser was introduced.

### Verification

- Added integration coverage for multi-round action-history continuity, restored instructions, immediate suppression of a repeated no-effect click, termination if the model repeats the blocked click, and allowing a materially different keyboard action.
- Added Accessibility coverage for recognizing one control at different coordinates, retaining its native name/actions/state, identifying keyboard focus, and comparing toggle state.
- `swiftc -frontend -parse` passed for every changed Swift source and test file; `git diff --check` passed.
- XCTest and full type checking could not be completed: the system volume fell to 32 MB free after the previous Xcode 15.4 type-check attempt filled it with module caches. I removed only module-cache files created by that attempt, restoring 120 MB. That compiler also reported the selected 15.4 SDK was built with a different Swift patch version. No test cases ran, so behavior remains unverified on a compiled app build.

### API reference

OpenAI's Responses documentation says stateless requests must preserve prior output items, and the Computer Use guide says to inspect the returned screenshot before choosing the next step. Doppiko keeps the current call/output pair protocol-valid and carries older action outcomes in the explicit per-task ledger because its computer-input policy allows only one screenshot image per request. See [conversation state](https://developers.openai.com/api/docs/guides/conversation-state) and [Computer Use](https://developers.openai.com/api/docs/guides/tools-computer-use).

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

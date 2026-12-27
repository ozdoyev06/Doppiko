# Doppiko for iPhone — interface preview 21

This branch builds a UI-only prototype for iOS 17 or later. It uses sample conversations and in-memory changes. The phone target has no Mac pairing, AI services, authentication, remote control, background tasks, notifications, recording or access to the prior conversation store. No Watch or widget targets are included.

Build DoppikoPhone in Xcode 26.3. The preview uses system symbols by default. An optional local Interface folder supplies themed artwork. It is outside the public repository. The app can open without it.

For UI review, the Debug scheme accepts -menu, -example, -voice, -tools, -settings and -dark. Combine -example with -voice or -dark to show a conversation.

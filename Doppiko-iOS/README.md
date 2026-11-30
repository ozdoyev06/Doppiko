# Doppiko for iPhone

The iPhone app pairs directly with Doppiko for Mac over the local network. It displays the Mac screen, task status, streamed answer text and recent conversation, and can submit text or a recorded voice command. Voice recording is compressed on the iPhone and sent to the paired Mac; the Mac transcribes it with the OpenAI account already configured in Doppiko. The iPhone app does not store an OpenAI key. Screen frames are refreshed once per second and identical frames are not resent.

Open Doppiko on Mac → Settings → iPhone companion, enter the displayed one-use code in the iPhone app, then use the microphone or message field. The pairing code rotates when accepted. Both devices must be on the same local network. The iPhone's microphone permission is requested only when recording begins; the Mac still needs its existing Screen Recording and OpenAI setup for the features you use.

## Build

The Xcode project is generated from `project.yml` with XcodeGen 2.42.0. The shared scheme is `DoppikoPhone`. The current bundle identifier in the project is `app.doppiko.phone`; it must be registered to the Doppiko Apple Developer team before signing or TestFlight upload.

GitHub Actions uses the macOS 26 runner and verifies Xcode 26 or newer before archiving the Release app for a generic iPhone device. It stores the unsigned `.xcarchive` as a build artifact, verifies that the app was built with iOS SDK 26 or newer, and launches the app in an iPhone Simulator while saving a first-screen screenshot. The archive still needs Apple signing before upload.

## Xcode Cloud and TestFlight

In App Store Connect, register the bundle identifier and create the iOS app record, connect the Doppiko GitHub repository to Xcode Cloud, then select the shared `DoppikoPhone` scheme. Create a pull request workflow to build changes and a `main` workflow to archive and distribute to internal TestFlight. Apple account access and the registered bundle identifier are required for that final connection and upload.

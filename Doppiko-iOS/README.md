# Doppiko for iPhone

## iPhone chat

Open the menu at the top left for chat history, search, settings and Mac controls. Long-press a local chat to pin, rename or delete it. The top-right menu switches between devices and opens a temporary chat. Opening another local conversation discards the temporary conversation. Temporary messages and attachments stay out of the local history file. This setting does not control API provider retention.

Standalone chat requires an OpenAI API key stored in the iOS Keychain. API usage can incur charges. Each turn sends up to 20 messages with their attached photos and text files to the Responses API. Regular chats also send custom instructions when configured. The plus button opens photo selection, UTF-8 file import (100 KB limit), web search and image generation. Tool availability depends on the API account. The mic button transcribes a recording into the draft through OpenAI. The waveform button starts a voice turn. Tap the checkmark to submit audio for transcription and send the transcript, then iOS speaks the reply. This is turn-based voice interaction.

## Mac companion

The iPhone app pairs directly with Doppiko for Mac over the local network. It displays the Mac screen, task status, streamed answer text and recent conversation, and can submit text or a recorded voice command. Voice recording is compressed on the iPhone and sent to the paired Mac; the Mac transcribes it with the OpenAI account already configured in Doppiko. Mac mode does not require an iPhone API key. Screen frames are refreshed once per second and identical frames are not resent.

Open Doppiko on Mac and keep it available on the local network. In the iPhone app, tap the discovered Mac; Doppiko on the Mac displays an animated six-digit code for 90 seconds. Enter it once on the phone. The devices then store a random, per-phone credential in their system Keychains and reconnect without asking for another code. Both devices must be on the same local network. The iPhone's microphone permission is requested only when recording begins; the Mac still needs its existing Screen Recording and OpenAI setup for the features you use. To revoke a paired phone, remove its Doppiko Keychain entry on the Mac or reset Doppiko's companion pairing data.

## Build

The Xcode project is generated from `project.yml` with XcodeGen 2.42.0. It targets iOS 17 as a minimum and builds against the installed iOS SDK; the iOS 26+ interface uses SwiftUI Liquid Glass where available. The shared scheme is `DoppikoPhone`. The current bundle identifier in the project is `app.doppiko.phone`; it must be registered to the Doppiko Apple Developer team before signing or TestFlight upload.

GitHub Actions uses the Xcode 27 runner and verifies the iOS 27 SDK before archiving the Release app for a generic iPhone device. It stores the unsigned `.xcarchive` as a build artifact, checks the SDK version, and launches the app in an iPhone Simulator while saving a first-screen screenshot. The archive still needs Apple signing before upload.

## Xcode Cloud and TestFlight

The repository's GitHub Actions workflow builds with Xcode 27 / iOS 27 SDK. Apple’s published Xcode Cloud release notes currently list Xcode 26.2 as the latest cloud image, so use GitHub Actions for an iOS 27 SDK archive unless Xcode Cloud exposes Xcode 27 in your account’s workflow selector. Xcode Cloud/TestFlight signing also requires the registered bundle identifier and Apple account access.

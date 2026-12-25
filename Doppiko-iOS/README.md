# Doppiko for iPhone

The iPhone app pairs directly with Doppiko for Mac over the local network. It displays the Mac screen, task status, streamed answer text and recent conversation, and can submit text or a recorded voice command. Voice recording is compressed on the iPhone and sent to the paired Mac; the Mac transcribes it with the OpenAI account already configured in Doppiko. The iPhone app does not store an OpenAI key. Screen frames are refreshed once per second and identical frames are not resent.

Open Doppiko on Mac and keep it available on the local network. In the iPhone app, tap the discovered Mac; Doppiko on the Mac displays an animated six-digit code for 90 seconds. Enter it once on the phone. The devices then store a random, per-phone credential in their system Keychains and reconnect without asking for another code. The iPhone's microphone permission is requested only when recording begins; the Mac still needs its existing Screen Recording and OpenAI setup for the features you use. To revoke a paired phone, remove its Doppiko Keychain entry on the Mac or reset Doppiko's companion pairing data.

## Connect from another network

Enable an authenticated private VPN on both devices. For personal use, [Tailscale Personal](https://tailscale.com/docs/how-to/quickstart) is one option. An existing [WireGuard](https://www.wireguard.com/quickstart/) tunnel works too if it already routes the iPhone to the Mac.

1. Keep Doppiko running on the Mac. Copy the Mac’s private VPN IPv4 address from the VPN app.
2. On iPhone, open **Connect to Mac → Enter address**. Enter the VPN address and request a code. Doppiko uses port **47629** when no port is entered.
3. Enter the code shown on the Mac. Pairing saves both the credential and the direct address. Subsequent connections reuse them, including after the iPhone changes Wi‑Fi or switches to cellular.

This connection requires no Doppiko relay or subscription. Keep the private VPN active on both devices. The bridge carries screen and input data through that tunnel. Do not forward TCP 47629 from your router to the public internet.


## Apple Watch

The `DoppikoWatch` target is a watchOS 9+ companion app. Tap the microphone button to start recording and tap again to stop and send (an accidental sub-second tap cancels the clip). On watchOS 11+ supported watches, the hardware Double Tap gesture triggers the same primary microphone button. The answer is shown in full in the Watch app.

OpenAI speech is synthesized on the paired iPhone (the API key never leaves the iPhone) and played in short phrases. In **Settings** on the Watch you can change:

- **Auto-speak** (default on);
- **Volume** 0–30 %, default 4 % for very quiet ear-level listening;
- **Words per phrase** 1–6, default 2;
- **Pause** 1–15 s (default 5 s), measured from the start of one phrase to the next;
- OpenAI voice (default `marin`).

The Watch UI uses pure black and muted greys to minimise emitted light; watchOS does not allow third-party apps to change the system display brightness. Camera capture still requires Doppiko open on the unlocked iPhone.


## Build

The Xcode project is generated from `project.yml` with XcodeGen 2.42.0. It targets iOS 17 as a minimum and builds against the installed iOS SDK; the iOS 26+ interface uses SwiftUI Liquid Glass where available. The shared scheme is `DoppikoPhone`. The current bundle identifier in the project is `app.doppiko.phone`; it must be registered to the Doppiko Apple Developer team before signing or TestFlight upload.

GitHub Actions uses the Xcode 27 runner and verifies the iOS 27 SDK before archiving the Release app for a generic iPhone device. It stores the unsigned `.xcarchive` as a build artifact, checks the SDK version, and launches the app in an iPhone Simulator while saving a first-screen screenshot. The archive still needs Apple signing before upload.

## Xcode Cloud and TestFlight

The repository's GitHub Actions workflow builds with Xcode 27 / iOS 27 SDK. Apple’s published Xcode Cloud release notes currently list Xcode 26.2 as the latest cloud image, so use GitHub Actions for an iOS 27 SDK archive unless Xcode Cloud exposes Xcode 27 in your account’s workflow selector. Xcode Cloud/TestFlight signing also requires the registered bundle identifier and Apple account access.

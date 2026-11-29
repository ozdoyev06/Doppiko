# Doppiko for iPhone

The iPhone app is built with Xcode 15 and distributed through Xcode Cloud.
The project is generated from `project.yml` with XcodeGen 2.42.0.

## Xcode Cloud

Connect the Doppiko GitHub repository in App Store Connect, create the Doppiko iOS app record using the registered identifier, and select the shared `DoppikoPhone` scheme. Use a Pull Request workflow for build and tests, then a main branch workflow for archive and internal TestFlight distribution.

Apple Developer portal registration and App Store Connect app creation are account operations and must use an identifier owned by the Doppiko team. The checked-in project uses `app.doppiko.phone` as a proposed identifier.

import ApplicationServices
import AVFoundation
import CoreGraphics

/// Capability checks belong to the current process. An AX client grant is
/// reported separately: Komek synthesizes CGEvents and does not read AX trees.
struct KomekPermissionState: Codable, Equatable {
    let cameraAuthorized: Bool
    let accessibilityTrusted: Bool
    let canPostEvents: Bool

    var cursorAuthorized: Bool { canPostEvents }
    var ready: Bool { cameraAuthorized && cursorAuthorized }

    /// Read-only checks. Never prompts, opens a camera, or posts an event.
    static func current() -> KomekPermissionState {
        KomekPermissionState(
            cameraAuthorized: AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
            accessibilityTrusted: AXIsProcessTrusted(),
            canPostEvents: CGPreflightPostEventAccess()
        )
    }
}

/// Clears a stale permission message once after the required capabilities
/// become available. Resolution is feedback only; it never starts tracking.
struct KomekPermissionFeedback {
    private(set) var hasPendingIssue = false

    mutating func markIssue() { hasPendingIssue = true }

    mutating func consumeResolved(by state: KomekPermissionState) -> Bool {
        guard hasPendingIssue && state.ready else { return false }
        hasPendingIssue = false
        return true
    }
}

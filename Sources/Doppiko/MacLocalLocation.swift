import CoreLocation
import Foundation

@MainActor
final class MacLocalLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<CLLocation?, Never>?
    private var timeout: Task<Void, Never>?

    func current() async -> String {
        guard CLLocationManager.locationServicesEnabled() else { return "macOS Location Services are disabled." }
        let location: CLLocation? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                self.continuation = continuation
                manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
                manager.delegate = self
                timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    self?.finish(nil)
                }
                requestIfAuthorized()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(nil) }
        }
        guard let location, !Task.isCancelled else {
            return "Current location unavailable. Ask for the user's city if it is needed."
        }
        let coordinate = location.coordinate
        return String(format: "Approximate current device location: latitude %.1f, longitude %.1f. Do not present this as an address.", coordinate.latitude, coordinate.longitude)
    }

    private func requestIfAuthorized() {
        guard continuation != nil else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorized, .authorizedAlways: manager.requestLocation()
        case .restricted, .denied: finish(nil)
        @unknown default: finish(nil)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self, self.manager.authorizationStatus != .notDetermined else { return }
            self.requestIfAuthorized()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fresh = locations.last { $0.horizontalAccuracy >= 0 && abs($0.timestamp.timeIntervalSinceNow) < 120 }
        Task { @MainActor [weak self] in self?.finish(fresh) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in self?.finish(nil) }
    }

    private func finish(_ location: CLLocation?) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        manager.stopUpdatingLocation()
        manager.delegate = nil
        continuation.resume(returning: location)
    }
}

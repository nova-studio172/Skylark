import AVFoundation
import CoreLocation
import Foundation
import UserNotifications

/// The system half of a website permission. A site's stored "allow"
/// is never enough on its own: the matching iOS authorization must
/// also be granted, and is requested here first when it has never
/// been asked for. Callers deny the website when this returns false.
@MainActor
final class SystemPermissionGate: NSObject, CLLocationManagerDelegate {
    static let shared = SystemPermissionGate()

    private let locationManager = CLLocationManager()
    private var locationContinuations: [CheckedContinuation<Bool, Never>] = []

    override init() {
        super.init()
        locationManager.delegate = self
    }

    /// Canonical kind names used in persisted site decisions.
    /// "geolocation" was the JS API name used by an earlier build.
    nonisolated static func normalizedKind(_ kind: String) -> String {
        kind == "geolocation" ? "location" : kind
    }

    /// Check (and if necessary request) the iOS authorization that
    /// backs a website permission kind.
    func requestSystemAccess(for kind: String) async -> Bool {
        switch Self.normalizedKind(kind) {
        case "camera":
            return await requestMediaAccess(.video)
        case "microphone":
            return await requestMediaAccess(.audio)
        case "cameraAndMicrophone":
            // If either side is already denied, do not prompt for the
            // other one only to fail the combined request anyway.
            let camera = AVCaptureDevice.authorizationStatus(for: .video)
            let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
            if camera == .denied || camera == .restricted
                || microphone == .denied || microphone == .restricted {
                return false
            }
            guard await requestMediaAccess(.video) else { return false }
            return await requestMediaAccess(.audio)
        case "location":
            return await requestLocationAccess()
        case "notifications":
            return await requestNotificationAccess()
        case "autoplay", "persistentStorage", "crossSiteCookies",
             "drm", "deviceServices", "localNetwork":
            // No iOS authorization backs these; the site decision
            // (per-site exception or global default) is the whole gate.
            return true
        default:
            return false
        }
    }

    /// Current system state without prompting, for
    /// `navigator.permissions.query` and notification delivery.
    /// Returns "granted", "denied" or "prompt".
    func systemState(for kind: String) async -> String {
        switch Self.normalizedKind(kind) {
        case "camera":
            return mediaState(.video)
        case "microphone":
            return mediaState(.audio)
        case "cameraAndMicrophone":
            let camera = mediaState(.video)
            let microphone = mediaState(.audio)
            if camera == "denied" || microphone == "denied" { return "denied" }
            return camera == "granted" && microphone == "granted"
                ? "granted" : "prompt"
        case "location":
            switch locationManager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways: return "granted"
            case .denied, .restricted: return "denied"
            default: return "prompt"
            }
        case "notifications":
            let settings = await UNUserNotificationCenter.current()
                .notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: return "granted"
            case .denied: return "denied"
            default: return "prompt"
            }
        case "autoplay", "persistentStorage", "crossSiteCookies",
             "drm", "deviceServices", "localNetwork":
            return "granted"
        default:
            return "denied"
        }
    }

    // MARK: - Camera / microphone

    private func mediaState(_ mediaType: AVMediaType) -> String {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized: return "granted"
        case .denied, .restricted: return "denied"
        default: return "prompt"
        }
    }

    private func requestMediaAccess(_ mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: mediaType) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    // MARK: - Location

    private func requestLocationAccess() async -> Bool {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                locationContinuations.append(continuation)
                locationManager.requestWhenInUseAuthorization()
            }
        default:
            return false
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard !locationContinuations.isEmpty else { return }
        let granted: Bool
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            granted = true
        case .denied, .restricted:
            granted = false
        default:
            return // Still not determined; keep waiting.
        }
        let continuations = locationContinuations
        locationContinuations = []
        for continuation in continuations {
            continuation.resume(returning: granted)
        }
    }

    // MARK: - Notifications

    private func requestNotificationAccess() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(
                options: [.alert, .sound, .badge])) ?? false
        default:
            return false
        }
    }
}


/// One row of Settings > Website Settings > Permissions, in the
/// reference order. `id` is the persisted kind name used in
/// per-site exceptions and global defaults ("allow"/"deny"/"ask").
struct SitePermissionKind: Identifiable {
    let id: String
    let label: String
    let icon: String
    /// Built-in default when the user has not chosen one.
    let defaultDecision: String

    static let all: [SitePermissionKind] = [
        .init(id: "autoplay", label: "Autoplay",
              icon: "play.circle", defaultDecision: "allow"),
        .init(id: "camera", label: "Camera",
              icon: "video", defaultDecision: "ask"),
        .init(id: "location", label: "Location",
              icon: "location", defaultDecision: "ask"),
        .init(id: "microphone", label: "Microphone",
              icon: "mic", defaultDecision: "ask"),
        .init(id: "notifications", label: "Notifications",
              icon: "bell.badge", defaultDecision: "ask"),
        .init(id: "persistentStorage", label: "Persistent Storage",
              icon: "internaldrive", defaultDecision: "ask"),
        .init(id: "crossSiteCookies", label: "Cross-Site Cookies",
              icon: "circle.grid.cross", defaultDecision: "ask"),
        .init(id: "drm", label: "DRM-Controlled Content",
              icon: "lock.rectangle", defaultDecision: "ask"),
        .init(id: "deviceServices", label: "Device Apps and Services",
              icon: "laptopcomputer", defaultDecision: "ask"),
        .init(id: "localNetwork", label: "Local Network Devices",
              icon: "wifi.router", defaultDecision: "ask"),
    ]

    static func kind(_ id: String) -> SitePermissionKind? {
        all.first { $0.id == SystemPermissionGate.normalizedKind(id) }
    }
}

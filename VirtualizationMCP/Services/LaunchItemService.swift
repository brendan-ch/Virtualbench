import Foundation
import ServiceManagement

/// Manages the launch-at-login registration for the app itself via
/// SMAppService. The system owns the persisted state; nothing is stored in
/// UserDefaults.
@MainActor
final class LaunchItemService {
    private let appService = SMAppService.mainApp

    /// Whether the app is currently registered to launch at login.
    var isEnabled: Bool {
        appService.status == .enabled
    }

    func enable() throws {
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == nil else {
            return
        }
        try appService.register()
    }

    func disable() throws {
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == nil else {
            return
        }
        try appService.unregister()
    }
}

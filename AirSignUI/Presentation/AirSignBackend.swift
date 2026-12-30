import AirSignCore
import Foundation

/// The UI consumes snapshots. The CLI and agent use the same AppManager directly.
protocol AirSignBackend: Sendable {
    func connectedDevices() async throws -> [Device]
    func list() async throws -> [AppStatus]
    func install(_ archive: URL, deviceID: String?, teamID: String?, bundleID: String?,
                 manualProfiles: URL?) async throws -> AppStatus
    func refresh(_ app: AppStatus) async throws -> AppStatus
    func serviceEnabled() async throws -> Bool
    func setServiceEnabled(_ enabled: Bool) async throws -> String
}

extension AppManager: AirSignBackend {
    func refresh(_ app: AppStatus) async throws -> AppStatus {
        guard let result = try await refresh(bundleID: app.bundleID, deviceID: app.udid).first else { throw AppError.noMatch }
        return result
    }

    func serviceEnabled() async throws -> Bool { try await BackgroundService.isEnabled() }

    func setServiceEnabled(_ enabled: Bool) async throws -> String {
        try await enabled ? BackgroundService.start() : BackgroundService.stop()
    }
}

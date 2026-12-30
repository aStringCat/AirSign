import AirSignCore
import Foundation
import Observation

@MainActor @Observable
final class AirSignModel {
    private let backend: any AirSignBackend
    private var reloadRequested = false
    private(set) var devices: [Device] = []
    private(set) var apps: [AppStatus] = []
    private(set) var checking = false
    private(set) var operation: String?
    private(set) var message: String?
    private(set) var error: String?
    private(set) var deviceError: String?
    private(set) var serviceError: String?
    private(set) var serviceEnabled: Bool?
    var selection: String?

    init(backend: any AirSignBackend = AppManager()) { self.backend = backend }

    var selected: Device? { devices.first { $0.udid == selection } }
    var busy: Bool { operation != nil }
    var canInstall: Bool { !busy && selected?.online == true }
    var visibleApps: [AppStatus] { apps.filter { $0.udid == selected?.udid } }

    func monitor() async {
        while !Task.isCancelled {
            await reload()
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
        }
    }

    func reload() async {
        // Every write schedules a fresh read on completion. Coalesce overlapping wake/activation events.
        guard !busy else { return }
        guard !checking else { reloadRequested = true; return }
        checking = true
        defer { checking = false }
        repeat {
            reloadRequested = false
            await readSnapshot()
        } while reloadRequested && !busy && !Task.isCancelled
        if reloadRequested && Task.isCancelled { Task { await reload() } }
    }

    private func readSnapshot() async {
        async let discovery = backend.connectedDevices()
        // A background signing job can hold the store. The next check reads its result.
        do { apps = try await backend.list() } catch AppError.busy {} catch { report(error.localizedDescription) }
        do {
            serviceEnabled = try await backend.serviceEnabled()
            serviceError = nil
        } catch {
            serviceEnabled = nil
            serviceError = error.localizedDescription
        }
        do {
            let updated = try await discovery
            try Task.checkCancellation()
            devices = updated
            deviceError = nil
            if selected == nil { selection = (updated.first(where: \.online) ?? updated.first)?.udid }
        } catch is CancellationError { return } catch { devices = []; deviceError = error.localizedDescription }
    }

    func install(_ file: URL, device: Device, team: String, bundle: String) async {
        await perform("正在签名并安装") {
            let result = try await backend.install(file, deviceID: device.udid,
                                                   teamID: team.isEmpty ? nil : team,
                                                   bundleID: bundle.isEmpty ? nil : bundle,
                                                   manualProfiles: nil)
            message = "已安装 \(result.name)"
        }
    }

    func refresh(_ app: AppStatus) async {
        await perform("正在续签 \(app.name)") {
            let result = try await backend.refresh(app)
            if let reason = result.failure { report(reason) } else { message = result.refreshMessage ?? "已安装 \(result.name)" }
        }
    }

    func setService(_ enable: Bool) async {
        await perform("正在配置后台续签") {
            serviceEnabled = nil
            message = try await backend.setServiceEnabled(enable)
        }
    }

    private func perform(_ progress: String, action: () async throws -> Void) async {
        guard !busy else { return }
        operation = progress
        clearFeedback()
        do { try await action() } catch { report(error.localizedDescription) }
        operation = nil
        await reload()
    }

    func report(_ text: String) { message = nil; error = text }
    func clearFeedback() { message = nil; error = nil }
}

@testable import AirSignCore
@testable import AirSignUI
import Foundation
import Testing

@MainActor
struct AirSignModelTests {
    @Test func failedDiscoveryClearsStaleSelectionAndRecovers() async {
        let backend = PreviewBackend()
        let model = AirSignModel(backend: backend)
        await model.reload()
        #expect(model.canInstall)
        #expect(model.visibleApps.count == 1)

        backend.deviceError = .unavailable
        await model.reload()
        #expect(model.selected == nil)
        #expect(model.deviceError != nil)
        #expect(!model.canInstall)
        #expect(model.visibleApps.isEmpty)

        backend.deviceError = nil
        await model.reload()
        #expect(model.deviceError == nil)
        #expect(model.selected?.udid == backend.device.udid)
        #expect(model.canInstall)
    }

    @Test func overlappingWakeRequestsAreCoalesced() async {
        let backend = PreviewBackend()
        let model = AirSignModel(backend: backend)
        backend.duringFirstQuery = {
            await model.reload()
            await model.reload()
        }
        await model.reload()
        #expect(backend.queries == 2)
        #expect(!model.checking)
    }

    @Test func serviceApprovalIsNotReportedAsDisabled() async {
        let backend = PreviewBackend()
        let model = AirSignModel(backend: backend)
        backend.requiresApproval = true
        await model.setService(true)
        #expect(model.serviceEnabled == nil)
        #expect(model.serviceError == ServiceError.approval.errorDescription)
        #expect(model.message == nil)
        #expect(!model.busy)
        backend.requiresApproval = false
        await model.setService(true)
        #expect(model.serviceEnabled == true)
        #expect(model.serviceError == nil)
        #expect(model.error == nil)
    }

    @Test func failedRefreshDoesNotShowPreviousSuccess() async {
        let backend = PreviewBackend()
        let model = AirSignModel(backend: backend)
        await model.refresh(backend.app)
        #expect(model.message == "已延长有效期")
        backend.failure = "未确认安装"
        await model.refresh(backend.app)
        #expect(model.message == nil)
        #expect(model.error == backend.failure)
        #expect(model.visibleApps.first?.refreshMessage == nil)
    }
}

@MainActor
private final class PreviewBackend: AirSignBackend {
    let device = Device(udid: "DEVICE", name: "Test", version: "27", transport: "localNetwork", online: true)
    var deviceError: DeviceError?
    var duringFirstQuery: (() async -> Void)?
    var queries = 0
    var failure: String?
    var requiresApproval = false
    var enabled = false
    var app: AppStatus {
        AppStatus(id: UUID(), name: "Test", originalID: "org.example.test", bundleID: "org.example.test",
                  version: "1", teamID: "TEAM", udid: device.udid, installedAt: nil, expiration: nil,
                  failure: failure, retryAt: nil, extended: true)
    }

    func connectedDevices() async throws -> [Device] {
        queries += 1
        if queries == 1 { await duringFirstQuery?(); duringFirstQuery = nil }
        if let deviceError { throw deviceError }
        return [device]
    }

    func list() async throws -> [AppStatus] { [app] }
    func refresh(_ app: AppStatus) async throws -> AppStatus { self.app }
    func install(_ archive: URL, deviceID: String?, teamID: String?, bundleID: String?,
                 manualProfiles: URL?) async throws -> AppStatus { app }

    func serviceEnabled() async throws -> Bool {
        if requiresApproval { throw ServiceError.approval }
        return enabled
    }

    func setServiceEnabled(_ enabled: Bool) async throws -> String {
        if requiresApproval { throw ServiceError.approval }
        self.enabled = enabled
        return "OK"
    }
}

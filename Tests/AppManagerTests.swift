@testable import AirSignCore
import Foundation
import Testing

struct AppManagerTests {
    private let original = "org.airsign.original"
    private let mapped = "org.airsign.test"
    private let team = "TESTTEAM01"
    private let device = "ABCDEF01"

    @Test func updateReusesIdentityAndPreservesLastConfirmedArchiveOnFailure() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = AppRunner()
        let manager = manager(root, runner)
        let initial = try archive(root, version: "1")
        let first = try await manager.install(initial, bundleID: mapped)
        #expect(first.originalID == original)
        #expect(first.bundleID == mapped)
        #expect(first.installedAt != nil)
        #expect(first.expiration != nil)
        let update = try archive(root, version: "2")
        await runner.rejectInstall(true)
        await #expect(throws: DeviceError.install) { try await manager.install(update) }
        let reopened = self.manager(root, runner)
        let saved = try #require(await reopened.list().first)
        #expect(saved.id == first.id)
        #expect(saved.version == "1")
        #expect(saved.installedAt == first.installedAt)
        #expect(saved.expiration == first.expiration)
        #expect(saved.failure == DeviceError.install.errorDescription)
        #expect(saved.retryAt != nil)
        let cached = try cacheFiles(root)
        #expect(cached.count == 2)
        #expect(try cached.contains(Data(contentsOf: initial)))
        #expect(try cached.contains(Data(contentsOf: update)))
        await runner.rejectInstall(false)
        let second = try await reopened.install(update)
        #expect(second.id == first.id)
        #expect(second.version == "2")
        #expect(second.bundleID == mapped)
        #expect(second.teamID == team)
        #expect(second.failure == nil)
        #expect(second.retryAt == nil)
        #expect(try cacheFiles(root) == [Data(contentsOf: update)])
        #expect(await runner.installIDs == [mapped, mapped, mapped])
        await #expect(throws: AppError.conflict) { try await reopened.install(update, teamID: "OTHERTEAM1") }
        #expect(await runner.installIDs.count == 3)
        #expect(try cacheFiles(root) == [Data(contentsOf: update)])
    }

    @Test(arguments: [DeviceError.install, .confirmation])
    func automaticRetryUsesPendingUpdateAfterRestart(_ failure: DeviceError) async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = AppRunner()
        let first = try await manager(root, runner).install(archive(root, version: "1"), bundleID: mapped)
        let update = try archive(root, version: "2")
        let bytes = try Data(contentsOf: update)
        await runner.rejectInstall(failure == .install)
        await runner.hideConfirmation(failure == .confirmation)
        await #expect(throws: failure) { try await manager(root, runner).install(update) }
        try FileManager.default.removeItem(at: update)
        do {
            let store = try AppStore(directory: root)
            let record = try #require(store.records().first)
            #expect(record.version == first.version)
            #expect(record.installedAt == first.installedAt)
            #expect(record.failure == failure.errorDescription)
            record.retryAt = .distantPast
            try store.save()
        }
        await runner.rejectInstall(false)
        await runner.hideConfirmation(false)
        let retry = try #require(await manager(root, runner).refresh(automatic: true).first)
        #expect(retry.id == first.id)
        #expect(retry.version == "2")
        #expect(retry.bundleID == mapped)
        #expect(retry.failure == nil)
        #expect(retry.expiration == first.expiration)
        #expect(retry.extended == false)
        #expect(await runner.installedVersion == "2")
        #expect(try cacheFiles(root) == [bytes])
    }

    @Test func missingPendingUpdateNeverFallsBackToAnOlderVersion() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = AppRunner()
        let manager = manager(root, runner)
        let initial = try archive(root, version: "1")
        _ = try await manager.install(initial)
        await runner.hideConfirmation(true)
        let update = try archive(root, version: "2")
        await #expect(throws: DeviceError.confirmation) { try await manager.install(update) }
        await runner.hideConfirmation(false)
        do {
            let store = try AppStore(directory: root)
            let pending = try #require(store.records().first?.pendingArchive)
            try FileManager.default.removeItem(at: store.archive(pending))
        }
        let result = try #require(await manager.refresh().first)
        #expect(result.failure == AppError.missingArchive.errorDescription)
        #expect(await runner.installIDs.count == 2)
        #expect(await runner.installedVersion == "2")
        #expect(try cacheFiles(root) == [Data(contentsOf: initial)])
    }

    @Test func failedConfirmationPersistsAndManualRetryUsesOriginalCache() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = AppRunner()
        let archive = try archive(root, version: "1")
        await runner.hideConfirmation(true)
        await #expect(throws: DeviceError.confirmation) { try await manager(root, runner).install(archive) }
        try FileManager.default.removeItem(at: archive)
        let reopened = manager(root, runner)
        let failure = try #require(await reopened.list().first)
        #expect(failure.installedAt == nil)
        #expect(failure.expiration == nil)
        #expect(failure.failure == DeviceError.confirmation.errorDescription)
        #expect(failure.retryAt != nil)
        #expect(try await reopened.refresh(automatic: true).isEmpty)
        #expect(await runner.installIDs.count == 1)
        await runner.hideConfirmation(false)
        let retry = try #require(await reopened.refresh().first)
        #expect(retry.id == failure.id)
        #expect(retry.installedAt != nil)
        #expect(retry.expiration != nil)
        #expect(retry.failure == nil)
        #expect(retry.retryAt == nil)
        #expect(await runner.installIDs == [original, original])
    }

    @Test func automaticRefreshWaitsForNewProfileAndOnlineDevice() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = AppRunner()
        let manager = manager(root, runner)
        let first = try await manager.install(archive(root, version: "1"))
        let unchanged = try #require(await manager.refresh(automatic: true).first)
        #expect(unchanged.failure == AppError.noNewProfile.errorDescription)
        #expect(unchanged.installedAt == first.installedAt)
        #expect(unchanged.expiration == first.expiration)
        #expect(await runner.signCount == 1)
        #expect(try await manager.refresh(automatic: true).isEmpty)
        await runner.goOffline(true)
        #expect(try await manager.connectedDevices().first?.online == false)
        let offline = try #require(await manager.refresh().first)
        #expect(offline.failure == DeviceError.offline.errorDescription)
        #expect(offline.installedAt == first.installedAt)
        #expect(offline.expiration == first.expiration)
        #expect(await runner.installIDs.count == 1)
        await runner.goOffline(false)
        await runner.renewProfile()
        let renewed = try #require(await manager.refresh().first)
        #expect(renewed.failure == nil)
        #expect(renewed.retryAt == nil)
        let newExpiration = try #require(renewed.expiration)
        let originalExpiration = try #require(first.expiration)
        #expect(newExpiration > originalExpiration)
        #expect(try await manager.refresh(automatic: true).isEmpty)
        #expect(await runner.installIDs.count == 2)
    }

    @Test func retryWindowBoundariesAndBackoff() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try TestBundle.create(root, path: "Test.app", id: original)
        let target = try #require(await CodeSigner(runner: SigningRunner()).inspect(app: app).first)
        let record = AppRecord(target: target, teamID: team, udid: device, archive: UUID(), manualProfiles: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(!RefreshScheduler.isDue(record, now: now))
        let expiration = now.addingTimeInterval(48 * 3600)
        RefreshScheduler.confirmed(record, expiration: expiration, now: now)
        #expect(!RefreshScheduler.isDue(record, now: now))
        #expect(RefreshScheduler.isDue(record, now: now.addingTimeInterval(1)))
        #expect(RefreshScheduler.isDue(record, now: expiration.addingTimeInterval(1)))
        for delay: TimeInterval in [300, 600, 1200, 2400, 4800, 9600, 19_200, 19_200] {
            RefreshScheduler.failed(record, reason: "failure", now: now, offline: false)
            #expect(record.retryAt == now.addingTimeInterval(delay))
            #expect(!RefreshScheduler.isDue(record, now: now.addingTimeInterval(delay - 1)))
            #expect(RefreshScheduler.isDue(record, now: now.addingTimeInterval(delay)))
        }
        let attempts = record.attempts
        RefreshScheduler.failed(record, reason: "offline", now: now, offline: true)
        #expect(record.attempts == attempts)
        #expect(record.retryAt == now.addingTimeInterval(300))
        RefreshScheduler.confirmed(record, expiration: expiration, now: now)
        #expect(record.attempts == 0)
        #expect(record.retryAt == nil)
        #expect(record.failure == nil)
    }

    @Test func lockGuardsConcurrentManagers() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = AppRunner()
        let manager = manager(root, runner)
        do {
            let store = try AppStore(directory: root)
            defer { withExtendedLifetime(store) {} }
            await #expect(throws: AppError.busy) { try await manager.refresh() }
            await #expect(throws: AppError.busy) { try await manager.list() }
        }
        #expect(try await manager.list().isEmpty)
    }

    private func manager(_ root: URL, _ runner: AppRunner) -> AppManager {
        let identity = DevelopmentIdentity(teamID: team, certificate: Data([1]), expiration: .distantFuture)
        let profiles = ProfileManager(runner: runner, identities: { [identity] }, verifyCMS: { $0 })
        return AppManager(directory: root, runner: runner, profiles: profiles)
    }

    private func archive(_ root: URL, version: String) throws -> URL {
        let directory = root.appendingPathComponent("source-" + version)
        let payload = directory.appendingPathComponent("Payload")
        _ = try TestBundle.create(payload, path: "Test.app", id: original, version: version)
        let path = directory.appendingPathComponent("Test.ipa")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", payload.path, path.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return path
    }

    private func cacheFiles(_ root: URL) throws -> [Data] {
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return try files.filter { $0.pathExtension == "ipa" }.map { try Data(contentsOf: $0) }
    }
}

private actor AppRunner: CommandRunning {
    private let signer = SigningRunner()
    private var expiration = Date().addingTimeInterval(24 * 3600)
    private var offline = false
    private var failure = false
    private var hidden = false
    private var apps: [[String: String]] = []
    private(set) var installIDs: [String] = []
    var installedVersion: String? { apps.first?["bundleVersion"] }
    var signCount: Int { get async { await signer.signed.count } }

    func rejectInstall(_ value: Bool) { failure = value }
    func hideConfirmation(_ value: Bool) { hidden = value }
    func goOffline(_ value: Bool) { offline = value }
    func renewProfile() { expiration = Date().addingTimeInterval(7 * 24 * 3600) }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> Data {
        if executable == "/usr/bin/codesign" {
            return try await signer.run(executable, arguments, timeout: timeout)
        }
        #expect(executable == "/usr/bin/xcrun")
        if arguments.first == "xcodebuild" {
            try writeProfile(arguments)
            return Data()
        }
        let output = try #require(arguments.firstIndex(of: "--json-output"))
        let file = try #require(arguments.dropFirst(output + 1).first)
        let result: [String: Any]
        switch Array(arguments.prefix(3)) {
        case ["devicectl", "list", "devices"]:
            result = ["devices": [[
                "hardwareProperties": ["osPlatform": "iOS", "udid": "ABCDEF01", "reality": "physical"],
                "connectionProperties": ["pairingState": "paired", "tunnelState": offline ? "disconnected" : "connected"],
                "deviceProperties": ["name": "Test", "osVersionNumber": "27.3"]
            ]]]
        case ["devicectl", "device", "info"]:
            result = ["apps": hidden ? [] : apps]
        case ["devicectl", "device", "install"]:
            let device = try #require(arguments.firstIndex(of: "--device"))
            let path = try #require(arguments.dropFirst(device + 2).first)
            let app = URL(fileURLWithPath: path)
            let plist = try Data(contentsOf: app.appendingPathComponent("Info.plist"))
            let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            let id = try #require(info?["CFBundleIdentifier"] as? String)
            let version = try #require(info?["CFBundleVersion"] as? String)
            installIDs.append(id)
            if failure { throw CommandError.failed("xcrun", 1) }
            apps = [["bundleIdentifier": id, "bundleVersion": version]]
            result = ["installedApplications": [["bundleID": id]]]
        default:
            Issue.record("Unexpected process invocation")
            throw CommandError.failed("xcrun", 1)
        }
        let response: [String: Any] = ["result": result, "info": ["outcome": "success"]]
        try JSONSerialization.data(withJSONObject: response).write(to: URL(fileURLWithPath: file))
        return Data()
    }

    private func writeProfile(_ arguments: [String]) throws {
        func setting(_ name: String) throws -> String {
            let prefix = name + "="
            let value = try #require(arguments.first { $0.hasPrefix(prefix) })
            return String(value.dropFirst(prefix.count))
        }
        let output = try URL(fileURLWithPath: setting("CONFIGURATION_BUILD_DIR"))
        let app = output.appendingPathComponent("Probe.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let team = try setting("DEVELOPMENT_TEAM")
        let id = try setting("PRODUCT_BUNDLE_IDENTIFIER")
        let grant: [String: Any] = [
            "TeamIdentifier": [team], "Platform": ["iOS"],
            "CreationDate": Date().addingTimeInterval(-60), "ExpirationDate": expiration,
            "ProvisionedDevices": ["ABCDEF01"], "DeveloperCertificates": [Data([1])],
            "Entitlements": [
                "application-identifier": team + "." + id,
                "com.apple.developer.team-identifier": team, "get-task-allow": true
            ] as [String: Any]
        ]
        let bytes = try PropertyListSerialization.data(fromPropertyList: grant, format: .binary, options: 0)
        try bytes.write(to: app.appendingPathComponent("embedded.mobileprovision"))
    }
}

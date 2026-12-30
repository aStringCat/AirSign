import Foundation
import OSLog

public enum AppError: LocalizedError {
    case busy, storage, conflict, noMatch, missingArchive, noNewProfile, interrupted

    public var errorDescription: String? {
        switch self {
        case .busy: "另一项 AirSign 操作正在进行，请稍后重试。"
        case .storage: "无法访问 AirSign 本地数据，请检查磁盘空间和目录权限。"
        case .conflict: "已有应用使用此标识，或团队与上次安装不一致。请核对目标设备及 Bundle ID。"
        case .noMatch: "找不到匹配的侧载记录。"
        case .missingArchive: "找不到原始 IPA，请重新导入。"
        case .noNewProfile: "签发的描述文件未延长有效期，等待下一次重试。"
        case .interrupted: "安装尚未确认，可能已中断。"
        }
    }
}

public actor AppManager {
    private let directory: URL
    private let devices: DeviceManager
    private let profiles: ProfileManager
    private let signer: CodeSigner
    private let log = Logger(subsystem: "org.airsign", category: "application")

    public init() {
        directory = URL.applicationSupportDirectory.appendingPathComponent("AirSign", isDirectory: true)
        devices = DeviceManager()
        profiles = ProfileManager()
        signer = CodeSigner()
    }

    init(directory: URL, runner: any CommandRunning, profiles: ProfileManager) {
        self.directory = directory
        self.profiles = profiles
        devices = DeviceManager(runner: runner)
        signer = CodeSigner(runner: runner)
    }

    public func connectedDevices() async throws -> [Device] {
        try await devices.devices()
    }

    public func list() throws -> [AppStatus] {
        let store = try AppStore(directory: directory)
        return try store.records().map(\.status)
    }

    public func install(_ archive: URL, deviceID: String? = nil, teamID: String? = nil,
                        bundleID: String? = nil, manualProfiles: URL? = nil) async throws -> AppStatus {
        let store = try AppStore(directory: directory)
        let device = try await devices.onlineDevice(deviceID)
        let records = try store.records().filter { $0.udid == device.udid }
        let cacheID = try store.cache(archive)
        var retained = false
        defer { if !retained { store.discard(cacheID) } }
        let work = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try IPA.extract(store.archive(cacheID), to: work.appendingPathComponent("extracted"))
        var mappedID = bundleID
        if mappedID == nil, !records.isEmpty, let original = try CodeSigner.info(app)["CFBundleIdentifier"] as? String {
            let matches = records.filter { $0.originalID == original }
            guard matches.count <= 1 else { throw AppError.conflict }
            mappedID = matches.first?.bundleID
        }
        let targets = try await signer.inspect(app: app, bundleID: mappedID)
        guard let target = targets.first else { throw CodeSignerError.invalidBundle }
        let previous = records.first { $0.bundleID.caseInsensitiveCompare(target.bundleID) == .orderedSame }
        let team = try profiles.teamID(teamID ?? previous?.teamID)
        if let previous {
            guard previous.originalID == target.originalID, previous.bundleID == target.bundleID,
                  previous.teamID == team else { throw AppError.conflict }
        } else {
            let installed = try await devices.installedBundleIDs(on: device)
            guard !installed.contains(where: { $0.caseInsensitiveCompare(target.bundleID) == .orderedSame })
            else { throw AppError.conflict }
        }
        let record = previous ?? AppRecord(target: target, teamID: team, udid: device.udid,
                                           archive: cacheID, manualProfiles: manualProfiles)
        let expiry = try await sign(targets, record: record, work: work, manual: manualProfiles)
        try store.stage(record, archive: cacheID, manual: manualProfiles)
        retained = true
        do {
            try await transfer(target, to: device, record: record, expiration: expiry, store: store)
            return record.status
        } catch {
            try saveFailure(error, record: record, store: store)
            throw error
        }
    }

    public func refresh(automatic: Bool = false, bundleID: String? = nil, deviceID: String? = nil,
                        manualProfiles: URL? = nil) async throws -> [AppStatus] {
        let store = try AppStore(directory: directory)
        let records = try store.records().filter {
            (bundleID == nil || $0.bundleID == bundleID) && (deviceID == nil || $0.udid == deviceID)
        }
        if records.isEmpty, bundleID != nil || deviceID != nil { throw AppError.noMatch }
        var results: [AppStatus] = []
        for record in records {
            try Task.checkCancellation()
            if automatic && !RefreshScheduler.isDue(record, now: Date()) { continue }
            do {
                let device = try await devices.onlineDevice(record.udid)
                let cacheID = record.pendingArchive ?? record.archive
                let archive = store.archive(cacheID)
                guard FileManager.default.fileExists(atPath: archive.path) else { throw AppError.missingArchive }
                let work = try Workspace.create()
                defer { try? FileManager.default.removeItem(at: work) }
                let app = try IPA.extract(archive, to: work.appendingPathComponent("extracted"))
                let targets = try await signer.inspect(app: app, bundleID: record.bundleID)
                let pendingUpdate = cacheID != record.archive
                guard let target = targets.first, target.originalID == record.originalID,
                      pendingUpdate || target.version == record.version else { throw AppError.conflict }
                let manual = manualProfiles ?? record.manualProfiles.map { URL(fileURLWithPath: $0) }
                let expiry = try await sign(targets, record: record, work: work, manual: manual,
                                            after: automatic && !pendingUpdate ? record.expiration : nil)
                try store.stage(record, archive: cacheID, manual: manual)
                try await transfer(target, to: device, record: record, expiration: expiry, store: store)
            } catch {
                try saveFailure(error, record: record, store: store)
                if error is CancellationError { throw error }
            }
            results.append(record.status)
        }
        return results
    }

    private func sign(_ targets: [SigningTarget], record: AppRecord,
                      work: URL, manual: URL?, after: Date? = nil) async throws -> Date {
        var grants: [String: DevelopmentProfile] = [:]
        for target in targets {
            let file = manual?.appendingPathComponent(target.bundleID + ".mobileprovision")
            grants[target.bundleID] = try await profiles.resolve(
                bundleID: target.bundleID, teamID: record.teamID, udid: record.udid, directory: work, manualProfile: file
            )
        }
        guard let expiry = grants.values.map(\.expiration).min(), expiry > Date() else { throw ProfileError.expired }
        if let after, expiry <= after { throw AppError.noNewProfile }
        try await signer.sign(targets: targets, profiles: grants)
        return expiry
    }

    private func transfer(_ target: SigningTarget, to device: Device, record: AppRecord,
                          expiration: Date, store: AppStore) async throws {
        try await devices.install(app: target.url, on: device, bundleID: target.bundleID, version: target.version)
        try store.confirm(record, target: target, expiration: expiration)
    }

    private func saveFailure(_ error: Error, record: AppRecord, store: AppStore) throws {
        let fallback: AppError = error is CancellationError ? .interrupted : .storage
        let reason = (error as? LocalizedError)?.errorDescription ?? fallback.localizedDescription
        let deviceError = error as? DeviceError
        RefreshScheduler.failed(record, reason: reason, now: Date(), offline: deviceError == .offline || deviceError == .locked)
        try store.save()
        log.error("安装或续签未完成。")
    }
}

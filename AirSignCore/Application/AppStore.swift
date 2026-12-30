import Darwin
import Foundation
import SwiftData

public struct AppStatus: Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let originalID: String
    public let bundleID: String
    public let version: String
    public let teamID: String
    public let udid: String
    public let installedAt: Date?
    public let expiration: Date?
    public let failure: String?
    public let retryAt: Date?
    public let extended: Bool?
}

public extension AppStatus {
    /// Presentation text shared by the window and the CLI.
    var refreshMessage: String? { failure == nil ? extended.map { $0 ? "已延长有效期" : "已覆盖安装，未延长有效期" } : nil }
}

@Model
final class AppRecord {
    @Attribute(.unique) var key: String
    var id = UUID()
    var name: String
    var originalID: String
    var bundleID: String
    var version: String
    var teamID: String
    var udid: String
    var archive: UUID
    var pendingArchive: UUID?
    var manualProfiles: String?
    var installedAt: Date?
    var expiration: Date?
    var failure: String?
    var retryAt: Date?
    var attempts = 0
    var extended: Bool?

    init(target: SigningTarget, teamID: String, udid: String, archive: UUID, manualProfiles: URL?) {
        key = udid + "/" + target.bundleID.lowercased()
        name = target.name
        originalID = target.originalID
        bundleID = target.bundleID
        version = target.version
        self.teamID = teamID
        self.udid = udid
        self.archive = archive
        self.manualProfiles = manualProfiles?.path
    }

    var status: AppStatus {
        AppStatus(id: id, name: name, originalID: originalID, bundleID: bundleID, version: version,
                  teamID: teamID, udid: udid, installedAt: installedAt, expiration: expiration,
                  failure: failure, retryAt: retryAt, extended: extended)
    }
}

/// Open a fresh context after acquiring the lock so a second process sees the latest commit.
final class AppStore {
    private let descriptor: Int32
    private let context: ModelContext
    private let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("operation.lock").path,
                      O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AppError.storage }
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw AppError.busy }
            let config = ModelConfiguration(url: directory.appendingPathComponent("AirSign.store"),
                                            cloudKitDatabase: .none)
            let container = try ModelContainer(for: AppRecord.self, configurations: config)
            context = ModelContext(container)
            context.autosaveEnabled = false
            descriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }

    deinit {
        // A concurrently spawned process can still hold a duplicate descriptor until exec.
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    func records() throws -> [AppRecord] {
        try context.fetch(FetchDescriptor<AppRecord>(sortBy: [SortDescriptor(\.key)]))
    }

    func archive(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".ipa")
    }

    func cache(_ source: URL) throws -> UUID {
        guard source.isFileURL, source.pathExtension.lowercased() == "ipa",
              let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize,
              (1...4 * 1024 * 1024 * 1024).contains(size) else { throw IPA.Error.invalidArchive }
        let id = UUID()
        let destination = archive(id)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return id
        } catch {
            discard(id)
            throw error
        }
    }

    func discard(_ id: UUID) { try? FileManager.default.removeItem(at: archive(id)) }

    // Commit the retry source before talking to the device. A lost reply may follow a successful install.
    func stage(_ record: AppRecord, archive id: UUID, manual: URL?) throws {
        if record.modelContext == nil { context.insert(record) }
        let superseded = record.pendingArchive
        if id != record.archive && id != superseded { record.attempts = 0 }
        record.pendingArchive = id == record.archive ? nil : id
        record.manualProfiles = manual?.path
        record.failure = AppError.interrupted.localizedDescription
        record.retryAt = nil
        try save()
        if let superseded, superseded != id { discard(superseded) }
    }

    func confirm(_ record: AppRecord, target: SigningTarget, expiration: Date) throws {
        let previous = record.archive
        record.archive = record.pendingArchive ?? previous
        record.pendingArchive = nil
        record.name = target.name
        record.version = target.version
        RefreshScheduler.confirmed(record, expiration: expiration, now: Date())
        try save()
        if previous != record.archive { discard(previous) }
    }

    func save() throws {
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}

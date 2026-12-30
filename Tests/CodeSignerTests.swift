@testable import AirSignCore
import Foundation
import MachO
import Testing

struct CodeSignerTests {
    private let original = "org.airsign.original"
    private let mapped = "org.airsign.test"
    private let team = "TESTTEAM01"

    @Test func signsLibrariesBeforeExtensionsAndMainApp() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try TestBundle.create(root, path: "Test.app", id: original)
        let ext = try TestBundle.create(app, path: "PlugIns/Widget.appex", id: original + ".widget")
        let framework = try TestBundle.create(ext, path: "Frameworks/Utility.framework", id: "org.airsign.utility")
        let library = framework.appendingPathComponent("Nested.dylib")
        try TestBundle.binary(type: MH_DYLIB).write(to: library)
        let runner = SigningRunner()
        let signer = CodeSigner(runner: runner)
        let targets = try await signer.inspect(app: app, bundleID: mapped)
        #expect(targets.map(\.bundleID) == [mapped, mapped + ".widget"])
        let profiles = try Dictionary(uniqueKeysWithValues: targets.map {
            ($0.bundleID, try profile($0.bundleID, in: root))
        })
        try await signer.sign(targets: targets, profiles: profiles)
        #expect(await runner.signed == [library.path, framework.path, ext.path, app.path])
        #expect(await runner.verified == [library.path, framework.path, ext.path, app.path, app.path])
        #expect(await runner.deepVerified == [app.path])
        for target in targets {
            let info = try Data(contentsOf: target.url.appendingPathComponent("Info.plist"))
            let values = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
            #expect(values?["CFBundleIdentifier"] as? String == target.bundleID)
        }
    }

    @Test func checksAllGrantsBeforeSigning() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try TestBundle.create(root, path: "Test.app", id: original)
        let ext = try TestBundle.create(app, path: "PlugIns/Widget.appex", id: original + ".widget", signed: true)
        let runner = SigningRunner()
        try await runner.setClaims(["aps-environment": "development"], for: ext)
        let signer = CodeSigner(runner: runner)
        let targets = try await signer.inspect(app: app, bundleID: mapped)
        let main = try profile(mapped, in: root)
        let widget = try profile(mapped + ".widget", in: root)
        await #expect(throws: CodeSignerError.incompatibleProfile) {
            try await signer.sign(targets: targets, profiles: [mapped: main])
        }
        await #expect(throws: CodeSignerError.incompatibleEntitlements) {
            try await signer.sign(targets: targets, profiles: [mapped: main, mapped + ".widget": widget])
        }
        #expect(await runner.signed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: app.appendingPathComponent("embedded.mobileprovision").path))
    }

    @Test func remapsDefaultKeychainGroupAndRejectsUnexpectedClaims() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try TestBundle.create(root, path: "Test.app", id: original, signed: true)
        let runner = SigningRunner()
        let signer = CodeSigner(runner: runner)
        let originalIdentifier = "OLDTEAM001." + original
        try await runner.setClaims([
            "application-identifier": originalIdentifier,
            "com.apple.developer.team-identifier": "OLDTEAM001",
            "keychain-access-groups": [originalIdentifier],
            "get-task-allow": false
        ], for: app)
        let targets = try await signer.inspect(app: app, bundleID: mapped)
        let grant = try profile(mapped, in: root)
        try await signer.sign(targets: targets, profiles: [mapped: grant])
        let claims = try await runner.claims(for: app)
        #expect(claims["keychain-access-groups"] == .array([.string(team + "." + mapped)]))
        #expect(claims["get-task-allow"] == nil)
        await runner.omitSignedClaims()
        await #expect(throws: CodeSignerError.verificationFailed) {
            try await signer.sign(targets: targets, profiles: [mapped: grant])
        }
    }

    @Test func rejectsProtectedAndMalformedImages() throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("binary")
        try TestBundle.binary(encrypted: true).write(to: url)
        #expect(throws: CodeSignerError.encrypted) { try CodeSignerMachO.inspect(url) }
        try TestBundle.binary(platform: PLATFORM_IOSSIMULATOR).write(to: url)
        #expect(throws: CodeSignerError.unsupportedBinary) { try CodeSignerMachO.inspect(url) }
        try TestBundle.binary().dropLast().write(to: url)
        #expect(throws: CodeSignerError.invalidBundle) { try CodeSignerMachO.inspect(url) }
        let plain = TestBundle.binary()
        let encrypted = TestBundle.binary(encrypted: true)
        let start = 8 + 2 * MemoryLayout<fat_arch>.size
        let architectures: [UInt32] = [
            FAT_MAGIC, 2,
            UInt32(CPU_TYPE_ARM64), 0, UInt32(start), UInt32(plain.count), 0,
            UInt32(CPU_TYPE_ARM64), 2, UInt32(start + plain.count), UInt32(encrypted.count), 0
        ]
        var fat = architectures.map(\.bigEndian).withUnsafeBytes { Data($0) }
        fat.append(plain)
        fat.append(encrypted)
        try fat.write(to: url)
        #expect(throws: CodeSignerError.encrypted) { try CodeSignerMachO.inspect(url) }
    }

    @Test func rejectsMismatchedExtensionIdentifiersAndUnlistedExecutables() async throws {
        let root = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try TestBundle.create(root, path: "Test.app", id: original)
        let ext = try TestBundle.create(app, path: "PlugIns/Widget.appex", id: "org.airsign.unrelated")
        let signer = CodeSigner(runner: SigningRunner())
        await #expect(throws: CodeSignerError.invalidBundleID) { try await signer.inspect(app: app) }
        try FileManager.default.removeItem(at: ext)
        try TestBundle.binary().write(to: app.appendingPathComponent("Hidden"))
        await #expect(throws: CodeSignerError.unsupportedBinary) { try await signer.inspect(app: app) }
    }

    private func profile(_ identifier: String, in root: URL) throws -> DevelopmentProfile {
        let file = root.appendingPathComponent("placeholder")
        try Data().write(to: file)
        return DevelopmentProfile(entitlements: [
            "application-identifier": .string(team + "." + identifier),
            "com.apple.developer.team-identifier": .string(team),
            "keychain-access-groups": .array([.string(team + ".*")]),
            "get-task-allow": .bool(true)
        ], file: file, teamID: team, identity: "mock", expiration: .distantFuture)
    }
}

enum TestBundle {
    static func create(_ root: URL, path: String, id: String, signed: Bool = false,
                       version: String = "1") throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let framework = url.pathExtension == "framework"
        let info: [String: Any] = [
            "CFBundlePackageType": framework ? "FMWK" : url.pathExtension == "app" ? "APPL" : "XPC!",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "CFBundleIdentifier": id,
            "CFBundleVersion": version,
            "CFBundleExecutable": "Executable"
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try plist.write(to: url.appendingPathComponent("Info.plist"))
        try binary(type: framework ? MH_DYLIB : MH_EXECUTE, signed: signed)
            .write(to: url.appendingPathComponent("Executable"))
        return url
    }

    static func binary(type: Int32 = MH_EXECUTE, signed: Bool = false,
                       encrypted: Bool = false, platform: Int32 = PLATFORM_IOS) -> Data {
        var commands: [UInt32] = [UInt32(LC_BUILD_VERSION), 24, UInt32(platform), 0, 0, 0]
        if encrypted { commands += [UInt32(LC_ENCRYPTION_INFO_64), 24, 0, 0, 1, 0] }
        if signed { commands += [UInt32(LC_CODE_SIGNATURE), 16, 72, 4] }
        let count = 1 + (signed ? 1 : 0) + (encrypted ? 1 : 0)
        let header: [UInt32] = [
            MH_MAGIC_64, UInt32(CPU_TYPE_ARM64), 0, UInt32(type), UInt32(count),
            UInt32(commands.count * 4), 0, 0
        ]
        var bytes = (header + commands).withUnsafeBytes { Data($0) }
        if signed { bytes.append(Data(count: 4)) }
        return bytes
    }
}

actor SigningRunner: CommandRunning {
    private(set) var signed: [String] = []
    private(set) var verified: [String] = []
    private(set) var deepVerified: [String] = []
    private var entitlements: [String: Data] = [:]
    private var omitClaims = false

    func setClaims(_ values: [String: Any], for url: URL) throws {
        entitlements[url.path] = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }

    func claims(for url: URL) throws -> [String: PlistValue] {
        let bytes = try #require(entitlements[url.path])
        let values = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
        return try #require(values).mapValues(PlistValue.init)
    }

    func omitSignedClaims() { omitClaims = true }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> Data {
        let path = try #require(arguments.last)
        if arguments.contains("--display") { return omitClaims ? Data() : entitlements[path] ?? Data() }
        if arguments.contains("--sign") {
            signed.append(path)
            if let index = arguments.firstIndex(of: "--entitlements") {
                entitlements[path] = try Data(contentsOf: URL(fileURLWithPath: arguments[index + 1]))
            }
        }
        if arguments.contains("--verify") {
            verified.append(path)
            if arguments.contains("--deep") { deepVerified.append(path) }
        }
        return Data()
    }
}

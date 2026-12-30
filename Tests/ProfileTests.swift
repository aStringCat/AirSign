import Foundation
import Testing
@testable import AirSignCore

private struct ProfileRunner: CommandRunning {
    let fail: Bool

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> Data {
        #expect(executable == "/usr/bin/xcrun")
        #expect(arguments.first == "xcodebuild")
        #expect(arguments.contains("-allowProvisioningUpdates"))
        #expect(arguments.contains("-allowProvisioningDeviceRegistration"))
        #expect(arguments.contains("DEVELOPMENT_TEAM=ABCDE12345"))
        #expect(arguments.contains("PRODUCT_BUNDLE_IDENTIFIER=org.example.probe"))
        #expect(arguments.contains("platform=iOS,id=ABCDEF01"))
        if fail { throw CommandError.failed("xcrun", 65) }
        let project = try #require(arguments.firstIndex(of: "-project"))
        let projectFile = URL(fileURLWithPath: arguments[project + 1]).appendingPathComponent("project.pbxproj")
        #expect(FileManager.default.fileExists(atPath: projectFile.path))
        let prefix = "CONFIGURATION_BUILD_DIR="
        let output = try #require(arguments.first { $0.hasPrefix(prefix) })
        let bundle = URL(fileURLWithPath: String(output.dropFirst(prefix.count))).appendingPathComponent("Probe.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data([1]).write(to: bundle.appendingPathComponent("embedded.mobileprovision"))
        return Data()
    }
}

struct ProfileTests {
    private let team = "ABCDE12345"
    private let bundle = "org.example.probe"
    private let device = "ABCDEF01"
    private let identity = DevelopmentIdentity(
        teamID: "ABCDE12345", certificate: Data([3]), expiration: Date().addingTimeInterval(3600)
    )

    private func manager(allowed: String = "ABCDE12345.org.example.probe", expires: TimeInterval = 7200,
                         devices: [String] = ["abcdef01"], certificate: Data = Data([3]),
                         fail: Bool = false) throws -> ProfileManager {
        let values: [String: Any] = [
            "TeamIdentifier": [team],
            "Platform": ["iOS"],
            "CreationDate": Date().addingTimeInterval(-120),
            "ExpirationDate": Date().addingTimeInterval(expires),
            "ProvisionedDevices": devices,
            "DeveloperCertificates": [certificate],
            "Entitlements": [
                "application-identifier": allowed,
                "com.apple.developer.team-identifier": team,
                "get-task-allow": true
            ] as [String: Any]
        ]
        let payload = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        return ProfileManager(runner: ProfileRunner(fail: fail), identities: { [identity] },
                              verifyCMS: { _ in payload })
    }

    @Test func automaticSigning() async throws {
        let directory = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = try manager()
        #expect(try manager.teamID(nil) == team)
        let profile = try await manager.resolve(bundleID: bundle, teamID: team, udid: device, directory: directory)
        #expect(profile.identity == identity.hash)
        #expect(profile.expiration == identity.expiration)
        #expect(profile.entitlements["get-task-allow"] == .bool(true))
        #expect(try Data(contentsOf: profile.file) == Data([1]))
    }

    @Test func manualProfileSkipsXcode() async throws {
        let directory = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("manual.mobileprovision")
        try Data([1]).write(to: file)
        let manager = try manager(allowed: team + ".org.example.*", fail: true)
        let profile = try await manager.resolve(bundleID: bundle, teamID: team, udid: device,
                                                directory: directory, manualProfile: file)
        #expect(profile.file != file)
        try Data([2]).write(to: file)
        #expect(try Data(contentsOf: profile.file) == Data([1]))
    }

    @Test func rejectMismatches() async throws {
        let directory = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: directory) }
        let invalid = [
            (try manager(allowed: team + ".org.examples.*"), ProfileError.identifier),
            (try manager(allowed: "ANOTHER123.org.example.probe"), .identifier),
            (try manager(expires: -5), .expired),
            (try manager(devices: ["FFFF"]), .device),
            (try manager(certificate: Data([0])), .identity),
            (try manager(fail: true), .automaticSigning)
        ]
        for (manager, failure) in invalid {
            await #expect(throws: failure) {
                try await manager.resolve(bundleID: bundle, teamID: team, udid: device, directory: directory)
            }
        }
    }

    @Test func invalidInputAndCMS() async throws {
        let directory = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProfileManager(runner: ProfileRunner(fail: true))
        let file = directory.appendingPathComponent("invalid.mobileprovision")
        try Data([1, 2, 3]).write(to: file)
        await #expect(throws: ProfileError.invalid) {
            try await manager.resolve(bundleID: bundle, teamID: team, udid: device,
                                      directory: directory, manualProfile: file)
        }
        await #expect(throws: ProfileError.invalidRequest) {
            try await manager.resolve(bundleID: bundle, teamID: team, udid: "ABC,platform=macOS", directory: directory)
        }
        #expect(throws: ProfileError.invalidRequest) { try manager.teamID("invalid") }
    }

    @Test func ambiguousTeam() throws {
        let manager = ProfileManager(
            runner: ProfileRunner(fail: true),
            identities: { [identity, DevelopmentIdentity(teamID: "12345ABCDE", certificate: Data([4]),
                                                         expiration: identity.expiration)] },
            verifyCMS: { $0 }
        )
        #expect(throws: ProfileError.team) { try manager.teamID(nil) }
        #expect(try manager.teamID(team) == team)
    }
}

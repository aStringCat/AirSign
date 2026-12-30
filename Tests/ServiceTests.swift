import Foundation
import ServiceManagement
import Testing
@testable import AirSignCore

private actor Launchctl: CommandRunning {
    var commands: [[String]] = []
    var registered = false
    let fail: String?

    init(fail: String? = nil, registered: Bool = false) {
        self.fail = fail
        self.registered = registered
    }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> Data {
        #expect(executable == "/bin/launchctl")
        commands.append(arguments)
        if arguments.first == fail { throw CommandError.failed("launchctl", 5) }
        switch arguments.first {
        case "print":
            if !registered { throw CommandError.failed("launchctl", 113) }
        case "bootstrap":
            registered = true
        case "bootout":
            registered = false
        default:
            Issue.record("意外的 launchctl 命令")
        }
        return Data()
    }
}

private func fixture(_ runner: Launchctl, status: SMAppService.Status = .enabled) throws -> (ServiceLaunchAgent, URL) {
    let directory = try Workspace.create()
    let agent = ServiceLaunchAgent(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                   directory: directory, runner: runner, legacyStatus: { _ in status })
    return (agent, directory.appendingPathComponent(BackgroundService.filename))
}

@Test func serviceStartStop() async throws {
    let runner = Launchctl()
    let (agent, file) = try fixture(runner)
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    _ = try await agent.start()
    _ = try await agent.start()
    let data = try Data(contentsOf: file)
    let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(plist["Label"] as? String == BackgroundService.label)
    #expect(plist["StartInterval"] as? Int == 300)
    #expect(plist["ProgramArguments"] as? [String] == [agent.executable.path])
    _ = try await agent.stop()
    _ = try await agent.stop()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    let domain = "gui/\(getuid())"
    let target = domain + "/" + BackgroundService.label
    #expect(await runner.commands == [
        ["print", target], ["bootstrap", domain, file.path], ["print", target], ["print", target],
        ["bootout", domain, file.path],
        ["print", target]
    ])
}

@Test func serviceRegistrationFailure() async throws {
    let (agent, file) = try fixture(Launchctl(fail: "bootstrap"))
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    await #expect(throws: ServiceError.registration) { try await agent.start() }
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func serviceRemovalFailure() async throws {
    let (agent, file) = try fixture(Launchctl(fail: "bootout"))
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    _ = try await agent.start()
    await #expect(throws: ServiceError.removal) { try await agent.stop() }
    #expect(FileManager.default.fileExists(atPath: file.path))
}

@Test func serviceForeignFile() async throws {
    let runner = Launchctl()
    let (agent, file) = try fixture(runner)
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    let data = Data("unrelated".utf8)
    try data.write(to: file)
    await #expect(throws: ServiceError.configuration) { try await agent.start() }
    await #expect(throws: ServiceError.configuration) { try await agent.stop() }
    #expect(try Data(contentsOf: file) == data)
    #expect(await runner.commands.isEmpty)
}

@Test func bundledApprovalIsDistinctFromDisabled() async throws {
    let runner = Launchctl()
    let (agent, _) = try fixture(runner)
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    await #expect(throws: ServiceError.approval) {
        try await agent.bundledEnabled(.requiresApproval)
    }
    #expect(try await agent.bundledEnabled(.requiresApproval, allowPendingApproval: true))
    #expect(try await agent.bundledEnabled(.enabled))
    #expect(try await !agent.bundledEnabled(.notFound))
    #expect(try await !agent.bundledEnabled(.notRegistered))
}

@Test func bundledServiceRejectsStandaloneConfiguration() async throws {
    let runner = Launchctl()
    let (agent, file) = try fixture(runner)
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    _ = try await agent.start()
    let data = try Data(contentsOf: file)
    await #expect(throws: ServiceError.configuration) { try await agent.bundledEnabled(.notRegistered) }
    await #expect(throws: ServiceError.configuration) { try await agent.bundledEnabled(.enabled) }
    #expect(try Data(contentsOf: file) == data)
    #expect(await runner.registered)
}

@Test func unknownRegistrationCannotBeClaimedOrStopped() async throws {
    let runner = Launchctl(registered: true)
    let (agent, file) = try fixture(runner)
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    await #expect(throws: ServiceError.configuration) { try await agent.isEnabled() }
    await #expect(throws: ServiceError.configuration) { try await agent.start() }
    await #expect(throws: ServiceError.configuration) { try await agent.stop() }
    await #expect(throws: ServiceError.configuration) { try await agent.bundledEnabled(.notFound) }
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(await runner.commands.allSatisfy { $0.first == "print" })
}

@Test func staleConfigurationDoesNotAuthorizeRemoval() async throws {
    let runner = Launchctl()
    let (agent, file) = try fixture(runner, status: .notRegistered)
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    _ = try await agent.start()
    await #expect(throws: ServiceError.configuration) { try await agent.isEnabled() }
    await #expect(throws: ServiceError.configuration) { try await agent.stop() }
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(await runner.registered)
}

@Test func standalonePendingApprovalCanBeStopped() async throws {
    let runner = Launchctl()
    let (agent, file) = try fixture(runner, status: .requiresApproval)
    defer { try? FileManager.default.removeItem(at: agent.directory) }
    _ = try await agent.start()
    await #expect(throws: ServiceError.approval) { try await agent.isEnabled() }
    await #expect(throws: ServiceError.approval) { try await agent.start() }
    _ = try await agent.stop()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(await !runner.registered)
}

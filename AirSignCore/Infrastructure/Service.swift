import Darwin
import Foundation
import ServiceManagement

public enum BackgroundService {
    static let label = "org.airsign.agent"
    static let filename = label + ".plist"

    public static func isEnabled() async throws -> Bool {
        let agent = try launchAgent()
        guard let service = try bundledService() else { return try await agent.isEnabled() }
        return try await agent.bundledEnabled(service.status)
    }

    public static func start() async throws -> String {
        let agent = try launchAgent()
        guard let service = try bundledService() else { return try await agent.start() }
        if try await !agent.bundledEnabled(service.status) {
            do {
                try service.register()
            } catch {
                if service.status == .requiresApproval { throw ServiceError.approval }
                let failure = error as NSError
                throw ServiceError.registrationCode(failure.domain, failure.code)
            }
        }
        switch service.status {
        case .enabled: return "后台续签已启用。"
        case .requiresApproval: throw ServiceError.approval
        default: throw ServiceError.registration
        }
    }

    public static func stop() async throws -> String {
        let agent = try launchAgent()
        guard let service = try bundledService() else { return try await agent.stop() }
        guard try await agent.bundledEnabled(service.status, allowPendingApproval: true) else {
            return "后台续签已停止。"
        }
        do {
            try await service.unregister()
        } catch {
            throw ServiceError.removal
        }
        return "后台续签已停止。"
    }

    private static func bundledService() throws -> SMAppService? {
        guard getuid() != 0, getuid() == geteuid() else { throw ServiceError.session }
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app" else { return nil }
        guard bundle.bundleIdentifier == "org.airsign" else { throw ServiceError.configuration }
        return SMAppService.agent(plistName: filename)
    }

    private static func launchAgent() throws -> ServiceLaunchAgent {
        guard let executable = Bundle.main.executableURL else { throw ServiceError.missingAgent }
        let sibling = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("AirSignAgent")
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return ServiceLaunchAgent(executable: sibling, directory: directory, runner: CommandRunner())
    }
}

enum ServiceError: LocalizedError, Equatable {
    case session, missingAgent, configuration, approval, registration, removal
    case registrationCode(String, Int)

    var errorDescription: String? {
        switch self {
        case .session: "请在当前用户的 macOS 图形会话中管理后台续签。"
        case .missingAgent: "找不到 AirSignAgent，请将它与 airsign 安装到同一目录。"
        case .configuration: "后台服务配置冲突，请检查现有的 AirSign 注册信息。"
        case .approval: "请在系统设置的「通用 → 登录项与扩展」中允许 AirSign 在后台运行。"
        case .registration: "后台续签注册失败，请检查应用签名、用户会话和后台运行权限。"
        case .registrationCode(let domain, let code): "后台续签注册失败（\(domain) \(code)）。请检查应用签名和后台运行权限。"
        case .removal: "后台续签停止失败，请检查当前用户的后台服务状态。"
        }
    }
}

struct ServiceLaunchAgent {
    let executable: URL
    let directory: URL
    let runner: any CommandRunning
    var legacyStatus: (URL) -> SMAppService.Status = SMAppService.statusForLegacyPlist(at:)

    private var domain: String { "gui/\(getuid())" }
    private var target: String { domain + "/" + BackgroundService.label }
    private var plist: URL { directory.appendingPathComponent(BackgroundService.filename) }

    private var configuration: NSDictionary {
        [
            "Label": BackgroundService.label,
            "ProgramArguments": [executable.path],
            "ProcessType": "Background",
            "RunAtLoad": true,
            "StartInterval": 300
        ]
    }

    private func hasConfiguration() throws -> Bool {
        let files = FileManager.default
        guard (try? files.destinationOfSymbolicLink(atPath: plist.path)) == nil else {
            throw ServiceError.configuration
        }
        guard files.fileExists(atPath: plist.path) else { return false }
        let values = try plist.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 16 * 1024,
              let data = try? Data(contentsOf: plist),
              let existing = try? PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary,
              existing == configuration else { throw ServiceError.configuration }
        return true
    }

    private func launchctl(_ arguments: [String]) async throws {
        _ = try await runner.run("/bin/launchctl", arguments, timeout: 20)
    }

    private func isRegistered() async throws -> Bool {
        do {
            try await launchctl(["print", target])
            return true
        } catch CommandError.failed(_, 113) {
            // launchctl: Could not find specified service.
            return false
        }
    }

    // Both installation modes share a launchd label. A label alone cannot prove ownership.
    func bundledEnabled(_ status: SMAppService.Status, allowPendingApproval: Bool = false) async throws -> Bool {
        if status == .requiresApproval && !allowPendingApproval { throw ServiceError.approval }
        guard try !hasConfiguration() else { throw ServiceError.configuration }
        switch status {
        case .enabled, .requiresApproval:
            return true
        case .notRegistered, .notFound:
            guard try await !isRegistered() else { throw ServiceError.configuration }
            return false
        @unknown default:
            throw ServiceError.configuration
        }
    }

    func isEnabled(allowPendingApproval: Bool = false) async throws -> Bool {
        let status = try hasConfiguration() ? legacyStatus(plist) : .notFound
        if status == .requiresApproval && !allowPendingApproval { throw ServiceError.approval }
        guard try await isRegistered() else { return false }
        guard status == .enabled || status == .requiresApproval else { throw ServiceError.configuration }
        return true
    }

    func start() async throws -> String {
        let files = FileManager.default
        guard files.isExecutableFile(atPath: executable.path) else { throw ServiceError.missingAgent }
        if try await isEnabled() {
            return "后台续签已注册。请在系统设置中检查后台运行权限。"
        }

        let exists = try hasConfiguration()
        if !exists {
            try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            let data = try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0)
            try data.write(to: plist, options: .withoutOverwriting)
        }
        do {
            try await launchctl(["bootstrap", domain, plist.path])
        } catch {
            if !exists { try files.removeItem(at: plist) }
            throw ServiceError.registration
        }
        return "后台续签已注册。请在系统设置中检查后台运行权限。"
    }

    func stop() async throws -> String {
        if try await isEnabled(allowPendingApproval: true) {
            do {
                try await launchctl(["bootout", domain, plist.path])
            } catch CommandError.failed(_, 113) {
                // The job can be absent if the system denied permission at login.
            } catch {
                throw ServiceError.removal
            }
        }
        if try hasConfiguration() { try FileManager.default.removeItem(at: plist) }
        return "后台续签已停止。"
    }
}

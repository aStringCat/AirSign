import Darwin
import Foundation
import OSLog

public protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> Data
}

public enum CommandError: LocalizedError, Sendable {
    case unavailable(String)
    case failed(String, Int32)
    case timeout(String)
    case outputTooLarge

    public var errorDescription: String? {
        switch self {
        case .unavailable(let tool): "无法启动 \(tool)，请检查 Xcode 安装和工具路径。"
        case .failed(let tool, let code): "\(tool) 执行失败，退出码 \(code)。"
        case .timeout(let tool): "\(tool) 执行超时。"
        case .outputTooLarge: "工具输出超出安全上限。"
        }
    }
}

enum Workspace {
    static func create() throws -> URL {
        let location = FileManager.default.temporaryDirectory
            .appendingPathComponent("AirSign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return location
    }
}

public struct CommandRunner: CommandRunning {
    private let developerDir: String?
    private let logger = Logger(subsystem: "org.airsign", category: "process")

    public init(developerDir: String? = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]) {
        let standard = "/Applications/Xcode.app/Contents/Developer"
        self.developerDir = developerDir ?? (FileManager.default.fileExists(atPath: standard) ? standard : nil)
    }

    public func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> Data {
        try Task.checkCancellation()
        let tool = URL(fileURLWithPath: executable).lastPathComponent
        let workspace = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let output = workspace.appendingPathComponent("stdout")
        guard FileManager.default.createFile(atPath: output.path, contents: nil,
                                            attributes: [.posixPermissions: 0o600]) else {
            throw CommandError.unavailable(tool)
        }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = workspace
        var environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "USER": NSUserName()
        ]
        environment["DEVELOPER_DIR"] = developerDir
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw CommandError.unavailable(tool)
        }

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(timeout)
        do {
            while process.isRunning {
                if clock.now >= deadline { throw CommandError.timeout(tool) }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            if process.isRunning { process.terminate() }
            let grace = clock.now + .seconds(1)
            while process.isRunning && clock.now < grace {
                await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw error
        }
        let status = process.terminationStatus
        logger.debug("工具 \(tool, privacy: .public) 退出码 \(status)")
        guard status == 0 else { throw CommandError.failed(tool, status) }
        guard try handle.seekToEnd() <= 16 * 1024 * 1024 else { throw CommandError.outputTooLarge }
        return try Data(contentsOf: output)
    }
}

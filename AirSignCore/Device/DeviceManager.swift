import Foundation

public struct Device: Sendable, Equatable {
    public enum Connection: Sendable, Equatable {
        case connected, locked, offline
    }

    public let udid: String
    public let name: String
    public let version: String
    public let transport: String
    public let family: String
    public fileprivate(set) var connection: Connection
    public var online: Bool { connection == .connected }
    public fileprivate(set) var passcodeRequired: Bool?

    init(udid: String, name: String, version: String, transport: String, online: Bool, family: String = "iOS") {
        self.udid = udid
        self.name = name
        self.version = version
        self.transport = transport
        self.family = family
        connection = online ? .connected : .offline
    }
}

public enum DeviceError: LocalizedError {
    case unavailable
    case response
    case offline
    case ambiguous
    case install
    case confirmation
    case locked

    public var errorDescription: String? {
        switch self {
        case .unavailable: "设备查询失败。请检查 Xcode、CoreDevice 服务及用户会话。"
        case .response: "devicectl 返回的 JSON 缺少有效结果。"
        case .offline: "目标设备离线或尚未配对。请检查 USB 或同一局域网连接。"
        case .ambiguous: "有多台在线设备，请用 --device 指定 UDID。"
        case .install: "设备拒绝安装或连接中断。请检查开发者模式、签名权限和设备配额。"
        case .confirmation: "未能回查安装结果，请检查设备上的应用及版本。"
        case .locked: "设备已锁定，请解锁后重试。"
        }
    }
}

public struct DeviceManager: Sendable {
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = CommandRunner()) {
        self.runner = runner
    }

    private struct Response<Result: Decodable>: Decodable {
        struct Info: Decodable { let outcome: String }
        let info: Info
        let result: Result?
    }

    private struct Devices: Decodable {
        struct Entry: Decodable {
            struct Hardware: Decodable {
                let platform: String?
                let osPlatform: String?
                let deviceType: String?
                let productFamily: String?
                let udid: String?
                let reality: String?
                let fidelity: String?
            }

            struct Connection: Decodable {
                let pairingState: String?
                let tunnelState: String?
                let state: String?
                let transportType: String?

                var tunnel: String? { state ?? tunnelState }
            }

            struct LegacyProperties: Decodable {
                let name: String?
                let osVersionNumber: String?
            }

            struct Properties: Decodable {
                struct State: Decodable { let name: String? }
                struct Software: Decodable {
                    struct Version: Decodable { let stringValue: String? }
                    let osVersionNumber: Version?
                }
                let hardware: Hardware?
                let connection: Connection?
                let state: State?
                let software: Software?
            }

            struct Capability: Decodable { let featureIdentifier: String? }

            let identifier: String?
            let properties: Properties?
            let hardwareProperties: Hardware?
            let connectionProperties: Connection?
            let deviceProperties: LegacyProperties?
            let capabilities: [Capability]?

            var connection: Connection? { properties?.connection ?? connectionProperties }

            func canProbe(explicit: Bool) -> Bool {
                guard let connection, connection.tunnel != "unavailable" else { return false }
                if explicit && connection.transportType != nil && connection.tunnel != "connected" { return true }
                return capabilities?.contains {
                    $0.featureIdentifier == "com.apple.coredevice.feature.connectdevice" ||
                    $0.featureIdentifier == "com.apple.coredevice.feature.getlockstate"
                } == true
            }

            var device: Device? {
                guard let hardware = properties?.hardware ?? hardwareProperties,
                      let connection,
                      ["iOS", "iPadOS"].contains(hardware.osPlatform ?? hardware.platform ?? ""),
                      (hardware.fidelity ?? hardware.reality) != "simulated",
                      connection.pairingState == "paired",
                      let udid = hardware.udid, !udid.isEmpty else { return nil }
                let family = hardware.productFamily ?? hardware.deviceType ?? "iOS"
                let name = properties?.state?.name ?? deviceProperties?.name ?? family
                let version = properties?.software?.osVersionNumber?.stringValue ?? deviceProperties?.osVersionNumber
                return Device(udid: udid, name: name,
                              version: version ?? "未知",
                              transport: connection.transportType ?? "未知",
                              online: connection.tunnel == "connected", family: family)
            }
        }

        let devices: [Entry]
    }

    private struct LockState: Decodable {
        let deviceIdentifier: String
        let passcodeRequired: Bool
        let unlockedSinceBoot: Bool
    }

    private struct Applications: Decodable {
        struct Entry: Decodable {
            let bundleIdentifier: String
            let bundleVersion: String?
        }
        let apps: [Entry]
    }

    private struct InstallResult: Decodable {
        struct Entry: Decodable { let bundleID: String }
        let installedApplications: [Entry]
    }

    private func request<Result: Decodable>(_ arguments: [String], timeout: Int = 20,
                                             grace: Int = 10) async throws -> Result {
        let work = try Workspace.create()
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("result.json")
        let options = ["--timeout", String(timeout), "--json-output", file.path]
        let failed: Bool
        do {
            _ = try await runner.run("/usr/bin/xcrun", ["devicectl"] + arguments + options,
                                     timeout: TimeInterval(timeout + grace))
            failed = false
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            failed = true
        }
        if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 * 1024,
           let data = try? Data(contentsOf: file) {
            let decoder = JSONDecoder()
            if !failed, let response = try? decoder.decode(Response<Result>.self, from: data),
               response.info.outcome == "success", let result = response.result {
                return result
            }
            if let failure = try? decoder.decode(Failure.self, from: data), failure.error.isLocked {
                throw DeviceError.locked
            }
        }
        if failed { throw arguments.contains("install") ? DeviceError.install : DeviceError.unavailable }
        throw DeviceError.response
    }

    private final class Failure: Decodable {
        struct Details: Decodable {
            let code: Int
            let domain: String
            let userInfo: Info?
            struct Info: Decodable { let NSUnderlyingError: Failure? }

            var isLocked: Bool {
                (domain == "com.apple.dt.CoreDeviceError" && code == 10003) ||
                userInfo?.NSUnderlyingError?.error.isLocked == true
            }
        }
        let error: Details
    }

    /// A paired device can be reachable with no active tunnel. A read-only lock-state
    /// query asks CoreDevice to establish one. Passive polling only reads the inventory.
    public func devices(reconnect: Bool = true) async throws -> [Device] {
        try await discover(udid: nil, reconnect: reconnect)
    }

    private func discover(udid: String?, reconnect: Bool) async throws -> [Device] {
        let result: Devices = try await request(["list", "devices"])
        return try await withThrowingTaskGroup(of: (Int, Device).self) { group in
            var devices: [Device] = []
            for entry in result.devices {
                guard let device = entry.device, udid == nil || udid == device.udid else { continue }
                let index = devices.count
                devices.append(device)
                guard reconnect && entry.canProbe(explicit: udid != nil) else { continue }
                group.addTask {
                    (index, try await probe(device, identifier: entry.identifier))
                }
            }
            // Keep the discovery order even when a wireless probe takes longer than a wired one.
            for try await (index, device) in group { devices[index] = device }
            return devices
        }
    }

    private func probe(_ device: Device, identifier: String?) async throws -> Device {
        var updated = device
        do {
            let lock: LockState = try await request(
                ["device", "info", "lockState", "--device", device.udid], timeout: 6, grace: 2
            )
            guard !lock.deviceIdentifier.isEmpty,
                  identifier == nil || identifier == lock.deviceIdentifier else { throw DeviceError.response }
            updated.passcodeRequired = lock.passcodeRequired
            updated.connection = !lock.passcodeRequired && lock.unlockedSinceBoot ? .connected : .locked
        } catch is CancellationError {
            throw CancellationError()
        } catch DeviceError.locked {
            updated.connection = .locked
        } catch {
            updated.connection = .offline
        }
        return updated
    }

    public func onlineDevice(_ udid: String?) async throws -> Device {
        let candidates = try await discover(udid: udid, reconnect: true)
        let matches = candidates.filter(\.online)
        guard let first = matches.first else {
            if candidates.contains(where: { $0.connection == .locked }) { throw DeviceError.locked }
            throw DeviceError.offline
        }
        guard matches.count == 1 else { throw DeviceError.ambiguous }
        return first
    }

    public func installedBundleIDs(on device: Device) async throws -> [String] {
        let result: Applications = try await request(["device", "info", "apps", "--device", device.udid,
                                                      "--include-all-apps"])
        return result.apps.map(\.bundleIdentifier)
    }

    func install(app: URL, on device: Device, bundleID: String, version: String) async throws {
        let result: InstallResult = try await request(
            ["device", "install", "app", "--device", device.udid, app.path], timeout: 180
        )
        guard result.installedApplications.contains(where: { $0.bundleID == bundleID }) else {
            throw DeviceError.confirmation
        }
        let check: Applications = try await request(
            ["device", "info", "apps", "--device", device.udid, "--bundle-id", bundleID]
        )
        guard check.apps.contains(where: {
            $0.bundleIdentifier == bundleID && $0.bundleVersion == version
        }) else { throw DeviceError.confirmation }
    }
}

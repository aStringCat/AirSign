import AirSignCore
import Foundation

@main
struct AirSign {
    static let usage = """
    airsign devices
    airsign install app.ipa [--device UDID] [--team TEAM_ID] [--bundle-id ID] [--profiles DIR]
    airsign list
    airsign refresh [--device UDID] [--bundle-id ID] [--profiles DIR]
    airsign service start | stop
    """

    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            let manager = AppManager()
            switch arguments {
            case ["devices"]:
                let devices = try await manager.connectedDevices()
                if devices.isEmpty { print("没有已配对的 iPhone 或 iPad。") }
                for device in devices {
                    let status = switch device.connection {
                    case .connected: "在线"
                    case .locked: "已锁定"
                    case .offline: "离线"
                    }
                    print(device.name, device.udid, device.version, device.transport, status)
                }
            case ["list"]:
                show(try await manager.list())
            case ["service", "start"]:
                print(try await BackgroundService.start())
            case ["service", "stop"]:
                print(try await BackgroundService.stop())
            case [], ["--help"], ["help"]:
                print(usage)
            default:
                if arguments.first == "install", arguments.count >= 2 {
                    let options = try parse(arguments.dropFirst(2), allowTeam: true)
                    let status = try await manager.install(
                        URL(fileURLWithPath: arguments[1]), deviceID: options["--device"],
                        teamID: options["--team"], bundleID: options["--bundle-id"],
                        manualProfiles: options["--profiles"].map { URL(fileURLWithPath: $0) }
                    )
                    show([status])
                } else if arguments.first == "refresh" {
                    let options = try parse(arguments.dropFirst(), allowTeam: false)
                    let results = try await manager.refresh(
                        bundleID: options["--bundle-id"], deviceID: options["--device"],
                        manualProfiles: options["--profiles"].map { URL(fileURLWithPath: $0) }
                    )
                    show(results)
                    if results.contains(where: { $0.failure != nil }) { exit(1) }
                } else {
                    throw InvalidUsage()
                }
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    struct InvalidUsage: LocalizedError {
        var errorDescription: String? { AirSign.usage }
    }

    private static func parse(_ arguments: ArraySlice<String>, allowTeam: Bool) throws -> [String: String] {
        var options: [String: String] = [:]
        var remaining = arguments
        while let key = remaining.popFirst() {
            guard ["--device", "--bundle-id", "--profiles"].contains(key) || (allowTeam && key == "--team"),
                  let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("--"),
                  options[key] == nil else { throw InvalidUsage() }
            options[key] = value
        }
        return options
    }

    private static func show(_ apps: [AppStatus]) {
        if apps.isEmpty { print("没有侧载记录。") }
        for app in apps {
            print(app.name, app.bundleID, app.version, app.teamID, app.udid)
            if let installed = app.installedAt, let expiry = app.expiration {
                print("  上次确认安装", installed.formatted(), "到期", expiry.formatted())
                if let message = app.refreshMessage { print("  \(message)") }
            }
            if let failure = app.failure { print("  失败", failure) }
            if let retry = app.retryAt { print("  下次重试", retry.formatted()) }
        }
    }
}

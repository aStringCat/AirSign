import Foundation
import Testing
@testable import AirSignCore

private struct DeviceRunner: CommandRunning {
    let response: String
    var fails = false
    var lockState: String?
    var timingOutDevice: String?

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> Data {
        #expect(executable == "/usr/bin/xcrun")
        #expect(arguments.first == "devicectl")
        let index = try #require(arguments.firstIndex(of: "--json-output"))
        let file = URL(fileURLWithPath: arguments[index + 1])
        if arguments.contains("lockState") {
            #expect(arguments.contains("6"))
            #expect(timeout == 8)
            if let timingOutDevice, arguments.contains(timingOutDevice) { throw CommandError.timeout("xcrun") }
            guard let lockState else { throw CommandError.failed("xcrun", 1) }
            try Data(lockState.utf8).write(to: file)
            return Data()
        }
        try Data(response.utf8).write(to: file)
        if fails { throw CommandError.failed("xcrun", 1) }
        return Data("ignored".utf8)
    }
}

private let sleepingDevices = """
{"info":{"outcome":"success"},"result":{"devices":[
  {"identifier":"tablet","capabilities":[{"featureIdentifier":"com.apple.coredevice.feature.connectdevice"}],
   "properties":{"hardware":{"osPlatform":"iOS","fidelity":"physical","udid":"a"},
     "connection":{"pairingState":"paired","state":"disconnected","transportType":"localNetwork"},
     "software":{"osVersionNumber":{"stringValue":"27.3.1"}},"state":{"name":"iPad"}}},
  {"identifier":"phone","capabilities":[],
   "properties":{"hardware":{"osPlatform":"iOS","udid":"b"},
     "connection":{"pairingState":"paired","state":"unavailable"}}}
]}}
"""

private func lockState(required: Bool, identifier: String = "tablet") -> String {
    """
    {"info":{"outcome":"success"},"result":{"deviceIdentifier":"\(identifier)",
     "passcodeRequired":\(required),"unlockedSinceBoot":true}}
    """
}

@Test func recoversPairedDeviceWithoutClaimingUnavailablePhone() async throws {
    let manager = DeviceManager(runner: DeviceRunner(response: sleepingDevices, lockState: lockState(required: false)))
    let passive = try await manager.devices(reconnect: false)
    #expect(passive.map(\.connection) == [.offline, .offline])
    #expect(passive.first?.passcodeRequired == nil)
    let devices = try await manager.devices()
    #expect(devices.map(\.connection) == [.connected, .offline])
    #expect(devices.first?.version == "27.3.1")
    #expect(devices.first?.transport == "localNetwork")
    #expect(try await manager.onlineDevice("a").online)
    await #expect(throws: DeviceError.offline) { try await manager.onlineDevice("b") }
}

@Test func detectsUnlockWithExistingTunnel() async throws {
    let connected = sleepingDevices.replacingOccurrences(of: "disconnected", with: "connected")
        .replacingOccurrences(of: "connectdevice", with: "getlockstate")
    let locked = DeviceManager(runner: DeviceRunner(response: connected, lockState: lockState(required: true)))
    #expect(try await locked.devices().first?.connection == .locked)
    await #expect(throws: DeviceError.locked) { try await locked.onlineDevice("a") }
    let unlocked = DeviceManager(runner: DeviceRunner(response: connected, lockState: lockState(required: false)))
    #expect(try await unlocked.devices().first?.connection == .connected)
}

@Test func failedOrMismatchedProbeCannotReportOnline() async throws {
    for response in [nil, "{}", lockState(required: false, identifier: "another")] {
        let manager = DeviceManager(runner: DeviceRunner(response: sleepingDevices, lockState: response))
        #expect(try await manager.devices().map(\.connection) == [.offline, .offline])
    }
}

@Test func timeoutOnOneDevicePreservesOtherDeviceAndInventoryOrder() async throws {
    let both = sleepingDevices.replacingOccurrences(of: "\"capabilities\":[]", with:
        """
        "capabilities":[{"featureIdentifier":"com.apple.coredevice.feature.getlockstate"}]
        """
    ).replacingOccurrences(of: "unavailable", with: "connected")
    let manager = DeviceManager(runner: DeviceRunner(
        response: both, lockState: lockState(required: false, identifier: "phone"), timingOutDevice: "a"
    ))
    let devices = try await manager.devices()
    #expect(devices.map(\.udid) == ["a", "b"])
    #expect(devices.map(\.connection) == [.offline, .connected])
    #expect(try await manager.onlineDevice(nil).udid == "b")
}

@Test func lockedDeviceReportsUnderlyingError() async {
    let json = """
    {"info":{"outcome":"failed"},"error":{"domain":"com.apple.dt.CoreDeviceError","code":12040,
      "userInfo":{"NSUnderlyingError":{"error":{"domain":"com.apple.dt.CoreDeviceError","code":10003}}}}}
    """
    for fails in [true, false] {
        let manager = DeviceManager(runner: DeviceRunner(response: json, fails: fails))
        await #expect(throws: DeviceError.locked) { try await manager.devices() }
    }
}

@Test func deviceQuery() async throws {
    let json = """
    {"info":{"outcome":"success"},"result":{"devices":[
      {"hardwareProperties":{"platform":"iOS","udid":"a"},"deviceProperties":{"name":"Phone"},
       "connectionProperties":{"pairingState":"paired","tunnelState":"connected","transportType":"wired"}},
      {"hardwareProperties":{"platform":"iPadOS","udid":"b"},"deviceProperties":{"osVersionNumber":"26.0"},
       "connectionProperties":{"pairingState":"paired","tunnelState":"disconnected","transportType":"localNetwork"}},
      {"hardwareProperties":{"platform":"iOS","udid":"c"},"deviceProperties":{},
       "connectionProperties":{"pairingState":"unpaired","tunnelState":"connected"}}
    ]}}
    """
    let manager = DeviceManager(runner: DeviceRunner(response: json))
    let devices = try await manager.devices()
    #expect(devices.map(\.udid) == ["a", "b"])
    #expect(devices.map(\.online) == [true, false])
    #expect(try await manager.onlineDevice(nil).udid == "a")
    await #expect(throws: DeviceError.offline) { try await manager.onlineDevice("b") }
}

@Test(arguments: ["{}", "{\"info\":{\"outcome\":\"failed\"},\"result\":{\"devices\":[]}}", "bad JSON"])
func deviceFailure(response: String) async {
    let manager = DeviceManager(runner: DeviceRunner(response: response))
    await #expect(throws: DeviceError.response) { try await manager.devices() }
}

@Test func failedInstallConfirmation() async {
    let json = """
    {"info":{"outcome":"success"},"result":{"installedApplications":[{"bundleID":"org.airsign.test"}],"apps":[]}}
    """
    let manager = DeviceManager(runner: DeviceRunner(response: json))
    let device = Device(udid: "a", name: "Phone", version: "26", transport: "wired", online: true)
    await #expect(throws: DeviceError.confirmation) {
        try await manager.install(app: URL(fileURLWithPath: "/tmp/Test.app"), on: device,
                                  bundleID: "org.airsign.test", version: "1")
    }
}

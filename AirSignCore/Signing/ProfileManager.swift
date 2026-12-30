import CryptoKit
import Foundation
import Security

public enum PlistValue: Sendable, Equatable, Codable {
    case string(String)
    case bool(Bool)
    case array([PlistValue])
    case dictionary([String: PlistValue])
    case integer(Int)
    case data(Data)
    case date(Date)
    case real(Double)

    public init(_ value: Any) throws {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if CFNumberIsFloatType(number as CFNumber) {
                self = .real(number.doubleValue)
            } else if let integer = Int(exactly: number) {
                self = .integer(integer)
            } else {
                throw ProfileError.invalid
            }
        case let string as String: self = .string(string)
        case let array as [Any]: self = .array(try array.map(PlistValue.init))
        case let dictionary as [String: Any]: self = .dictionary(try dictionary.mapValues(PlistValue.init))
        case let data as Data: self = .data(data)
        case let date as Date: self = .date(date)
        default: throw ProfileError.invalid
        }
    }

    public var value: Any {
        switch self {
        case .string(let string): string
        case .bool(let bool): bool
        case .array(let array): array.map(\.value)
        case .dictionary(let dictionary): dictionary.mapValues(\.value)
        case .integer(let integer): integer
        case .data(let data): data
        case .date(let date): date
        case .real(let real): real
        }
    }
}

public struct DevelopmentProfile: Sendable {
    public let entitlements: [String: PlistValue]
    public let file: URL
    public let teamID: String
    public let identity: String
    public let expiration: Date
}

public enum ProfileError: LocalizedError {
    case team, invalidRequest, automaticSigning, invalid, expired, device, identifier, identity, keychain

    public var errorDescription: String? {
        switch self {
        case .team: "无法确定唯一的开发团队。请用 --team 指定 Xcode 中的 10 位团队 ID。"
        case .invalidRequest: "签名请求中的 Bundle ID、团队 ID 或设备 UDID 无效。"
        case .automaticSigning: "Xcode 自动签名失败。请检查账号、团队、设备注册及 App ID 配额，或指定已有描述文件。"
        case .invalid: "描述文件格式或 Apple 签名无效，或该文件不适用于 iOS 开发。"
        case .expired: "描述文件已过期或尚未生效。"
        case .device: "描述文件未授权此设备。"
        case .identifier: "描述文件与目标 Bundle ID 或开发团队不匹配。"
        case .identity: "钥匙串中找不到描述文件授权的有效 Apple Development 签名身份。"
        case .keychain: "无法访问当前用户的钥匙串，请检查登录会话及钥匙串状态。"
        }
    }
}

public struct ProfileManager: Sendable {
    private let runner: any CommandRunning
    private let identities: @Sendable () throws -> [DevelopmentIdentity]
    private let verifyCMS: @Sendable (Data) throws -> Data

    public init(runner: any CommandRunning = CommandRunner()) {
        self.init(runner: runner, identities: DevelopmentIdentity.keychain, verifyCMS: Self.decodeCMS)
    }

    init(runner: any CommandRunning,
         identities: @escaping @Sendable () throws -> [DevelopmentIdentity],
         verifyCMS: @escaping @Sendable (Data) throws -> Data) {
        self.runner = runner
        self.identities = identities
        self.verifyCMS = verifyCMS
    }

    public func teamID(_ explicit: String?) throws -> String {
        if let explicit {
            guard Self.validTeam(explicit) else { throw ProfileError.invalidRequest }
            return explicit
        }
        let teams = Set(try identities().map(\.teamID))
        guard teams.count == 1, let team = teams.first else { throw ProfileError.team }
        return team
    }

    /// The returned profile is owned by the caller's private, disposable workspace.
    public func resolve(bundleID: String, teamID: String, udid: String, directory: URL,
                        manualProfile: URL? = nil) async throws -> DevelopmentProfile {
        guard CodeSigner.isValidBundleID(bundleID), Self.validTeam(teamID),
              !udid.isEmpty, udid.utf8.count <= 64,
              udid.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) ||
                  (97...102).contains($0) || $0 == 45 }) else {
            throw ProfileError.invalidRequest
        }
        let work = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let source: URL
        if let manualProfile {
            source = manualProfile
        } else {
            source = try await buildProbe(bundleID: bundleID, teamID: teamID, udid: udid, work: work)
        }
        guard source.isFileURL, let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, (1...8 * 1024 * 1024).contains(size) else {
            throw ProfileError.invalid
        }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: size + 1), data.count == size else {
            throw ProfileError.invalid
        }
        let payload = try verifyCMS(data)
        let file = work.appendingPathComponent("checked.mobileprovision")
        let profile = try validate(payload, file: file, bundleID: bundleID, teamID: teamID, udid: udid)
        try data.write(to: file, options: .withoutOverwriting)
        return profile
    }

    static func validTeam(_ teamID: String) -> Bool {
        teamID.utf8.count == 10 && teamID.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
    }

    private func buildProbe(bundleID: String, teamID: String, udid: String, work: URL) async throws -> URL {
        guard let resource = Bundle.module.url(forResource: "Probe", withExtension: nil) else {
            throw ProfileError.automaticSigning
        }
        let probe = work.appendingPathComponent("Probe", isDirectory: true)
        try FileManager.default.copyItem(at: resource, to: probe)
        let project = probe.appendingPathComponent("Probe.xcodeproj")
        let derived = work.appendingPathComponent("Derived")
        let products = work.appendingPathComponent("Products")
        let arguments = [
            "xcodebuild", "-project", project.path, "-scheme", "Probe", "-configuration", "Debug",
            "-sdk", "iphoneos", "-destination", "platform=iOS,id=\(udid)",
            "-derivedDataPath", derived.path, "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
            "-quiet", "build", "DEVELOPMENT_TEAM=\(teamID)", "PRODUCT_BUNDLE_IDENTIFIER=\(bundleID)",
            "CONFIGURATION_BUILD_DIR=\(products.path)", "CODE_SIGN_STYLE=Automatic"
        ]
        do {
            _ = try await runner.run("/usr/bin/xcrun", arguments, timeout: 240)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProfileError.automaticSigning
        }
        return products.appendingPathComponent("Probe.app/embedded.mobileprovision")
    }

    private func validate(_ payload: Data, file: URL, bundleID: String,
                          teamID: String, udid: String) throws -> DevelopmentProfile {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: payload, options: [], format: nil
        ) as? [String: Any],
              let platforms = plist["Platform"] as? [String], platforms.contains("iOS"),
              let start = plist["CreationDate"] as? Date, let end = plist["ExpirationDate"] as? Date,
              let entitlements = plist["Entitlements"] as? [String: Any],
              let certificates = plist["DeveloperCertificates"] as? [Data], !certificates.isEmpty else {
            throw ProfileError.invalid
        }
        let now = Date()
        guard start <= now, end > now else { throw ProfileError.expired }
        guard let devices = plist["ProvisionedDevices"] as? [String],
              devices.contains(where: { $0.caseInsensitiveCompare(udid) == .orderedSame }) else {
            throw ProfileError.device
        }
        let grants = try entitlements.mapValues(PlistValue.init)
        guard grants["get-task-allow"] == .bool(true) else { throw ProfileError.invalid }
        let identifier = teamID + "." + bundleID
        guard plist["TeamIdentifier"] as? [String] == [teamID],
              grants["com.apple.developer.team-identifier"] == .string(teamID),
              grants["application-identifier"]?.allows(identifier) == true else {
            throw ProfileError.identifier
        }
        guard let identity = try identities().first(where: {
            $0.teamID == teamID && $0.expiration > now && certificates.contains($0.certificate)
        }) else { throw ProfileError.identity }
        return DevelopmentProfile(entitlements: grants, file: file, teamID: teamID, identity: identity.hash,
                                  expiration: min(end, identity.expiration))
    }

    private static func decodeCMS(_ data: Data) throws -> Data {
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder,
              data.withUnsafeBytes({ bytes in
                  guard let address = bytes.baseAddress else { return errSecParam }
                  return CMSDecoderUpdateMessage(decoder, address, bytes.count)
              }) == errSecSuccess,
              CMSDecoderFinalizeMessage(decoder) == errSecSuccess else { throw ProfileError.invalid }
        var count = 0
        var status = CMSSignerStatus.unsigned
        var trust: SecTrust?
        var payload: CFData?
        var systemRoots: CFArray?
        guard CMSDecoderGetNumSigners(decoder, &count) == errSecSuccess, count == 1,
              CMSDecoderCopySignerStatus(decoder, 0, SecPolicyCreateBasicX509(), false,
                                         &status, &trust, nil) == errSecSuccess,
              status == .valid, let trust,
              SecTrustCopyAnchorCertificates(&systemRoots) == errSecSuccess,
              let roots = systemRoots as? [SecCertificate] else { throw ProfileError.invalid }
        let appleRoots = roots.filter {
            (SecCertificateCopySubjectSummary($0) as String?)?.hasPrefix("Apple Root CA") == true
        }
        guard !appleRoots.isEmpty,
              SecTrustSetAnchorCertificates(trust, appleRoots as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let signer = chain.first,
              let signerName = SecCertificateCopySubjectSummary(signer) as String?,
              ["Apple iPhone OS Provisioning Profile Signing", "Apple Provisioning Profile Signing"].contains(signerName),
              CMSDecoderCopyContent(decoder, &payload) == errSecSuccess, let payload else {
            throw ProfileError.invalid
        }
        return payload as Data
    }
}

struct DevelopmentIdentity: Sendable {
    let teamID: String
    let certificate: Data
    let expiration: Date

    // codesign accepts a certificate's SHA-1 fingerprint as an unambiguous identity selector.
    var hash: String {
        Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
    }

    static func keychain() throws -> [Self] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let identities = item as? [SecIdentity] else {
            throw ProfileError.keychain
        }
        let now = Date()
        return identities.compactMap { identity in
            var leaf: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf,
                  let name = SecCertificateCopySubjectSummary(leaf) as String?, name.hasPrefix("Apple Development:"),
                  let values = SecCertificateCopyValues(leaf, [
                    kSecOIDX509V1SubjectName, kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter
                  ] as CFArray, nil) as? [String: [String: Any]] else { return nil }
            let key = kSecPropertyKeyValue as String
            guard let start = values[kSecOIDX509V1ValidityNotBefore as String]?[key] as? Double,
                  let end = values[kSecOIDX509V1ValidityNotAfter as String]?[key] as? Double,
                  let subject = values[kSecOIDX509V1SubjectName as String]?[key] as? [[String: Any]],
                  let team = subject.first(where: {
                      $0[kSecPropertyKeyLabel as String] as? String == kSecOIDOrganizationalUnitName as String
                  })?[key] as? String,
                  ProfileManager.validTeam(team), start <= now.timeIntervalSinceReferenceDate,
                  end > now.timeIntervalSinceReferenceDate else { return nil }
            return Self(teamID: team, certificate: SecCertificateCopyData(leaf) as Data,
                        expiration: Date(timeIntervalSinceReferenceDate: end))
        }.sorted { $0.hash < $1.hash }
    }
}

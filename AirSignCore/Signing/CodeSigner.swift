import Foundation
import MachO

public enum CodeSignerError: LocalizedError, Equatable {
    case invalidBundle, invalidBundleID, unsupportedBinary, encrypted
    case incompatibleProfile, incompatibleEntitlements, verificationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidBundle: "应用包结构、Info.plist 或可执行文件无效。"
        case .invalidBundleID: "Bundle ID 无效、重复或扩展 ID 与主应用不匹配。"
        case .unsupportedBinary: "仅支持 iOS arm64 应用、扩展、框架和动态库。"
        case .encrypted: "应用包含受保护的代码，无法重新签名。"
        case .incompatibleProfile: "描述文件与目标、团队、证书或有效期不匹配。"
        case .incompatibleEntitlements: "应用请求的权限与描述文件不兼容。"
        case .verificationFailed: "重新签名后的权限与预期不一致。"
        }
    }
}

public struct SigningTarget: Sendable {
    public let bundleID: String
    public let originalID: String
    public let url: URL
    public let version: String
    public let name: String
    fileprivate let entitlements: [String: PlistValue]
    fileprivate let libraries: [URL]
}

public struct CodeSigner: Sendable {
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = CommandRunner()) {
        self.runner = runner
    }

    public static func isValidBundleID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 &&
        !value.hasPrefix(".") && !value.hasSuffix(".") && !value.contains("..") &&
        value.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46: true
            default: false
            }
        }
    }

    /// The caller owns an isolated, disposable extraction directory for the whole operation.
    public func inspect(app: URL, bundleID: String? = nil) async throws -> [SigningTarget] {
        guard app.isFileURL, app.pathExtension == "app" else { throw CodeSignerError.invalidBundle }
        let root = app
        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink == false else {
            throw CodeSignerError.invalidBundle
        }
        let layout = try BundleLayout(root: root)
        var targets: [SigningTarget] = []
        var identifiers = Set<String>()
        for url in [root] + layout.extensions {
            let info = try Self.info(url)
            let isRoot = url == root
            guard info["CFBundlePackageType"] as? String == (isRoot ? "APPL" : "XPC!"),
                  info["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneOS"],
                  let version = info["CFBundleVersion"] as? String, !version.isEmpty else {
                throw CodeSignerError.invalidBundle
            }
            guard let original = info["CFBundleIdentifier"] as? String, Self.isValidBundleID(original) else {
                throw CodeSignerError.invalidBundleID
            }
            var mapped = bundleID ?? original
            if let main = targets.first {
                guard original.hasPrefix(main.originalID + ".") else { throw CodeSignerError.invalidBundleID }
                mapped = main.bundleID + original.dropFirst(main.originalID.count)
            }
            guard Self.isValidBundleID(mapped), identifiers.insert(mapped.lowercased()).inserted else {
                throw CodeSignerError.invalidBundleID
            }
            let executable = try Self.executable(info, in: url)
            guard let binary = layout.binaries[executable], binary.type == UInt32(MH_EXECUTE) else {
                throw CodeSignerError.invalidBundle
            }
            let claims = binary.signed ? try await readEntitlements(url) : [:]
            let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? original
            let libraries = layout.libraries.filter { library in
                library.path.hasPrefix(url.path + "/") &&
                (!isRoot || !layout.extensions.contains { library.path.hasPrefix($0.path + "/") })
            }
            targets.append(SigningTarget(
                bundleID: mapped, originalID: original, url: url, version: version,
                name: name, entitlements: claims, libraries: libraries
            ))
        }
        return targets
    }

    public func sign(targets: [SigningTarget], profiles: [String: DevelopmentProfile]) async throws {
        guard let root = targets.first, root.url.pathExtension == "app",
              let main = profiles[root.bundleID] else { throw CodeSignerError.incompatibleProfile }
        // Validate every target before changing any files or using a signing identity.
        let plans = try targets.map { target in
            guard let profile = profiles[target.bundleID], profile.teamID == main.teamID,
                  profile.identity == main.identity, profile.expiration > Date() else {
                throw CodeSignerError.incompatibleProfile
            }
            let claims = try target.allowedEntitlements(profile)
            return (target: target, profile: profile, claims: claims)
        }
        let files = FileManager.default
        let temporary = try Workspace.create()
        defer { try? files.removeItem(at: temporary) }

        for plan in plans.reversed() {
            let target = plan.target
            for library in target.libraries {
                try await signCode(library, identity: main.identity, entitlements: nil)
            }
            let infoURL = target.url.appendingPathComponent("Info.plist")
            if target.originalID != target.bundleID {
                var info = try Self.info(target.url)
                info["CFBundleIdentifier"] = target.bundleID
                try Self.writePlist(info, to: infoURL)
            }
            let profileURL = target.url.appendingPathComponent("embedded.mobileprovision")
            try Data(contentsOf: plan.profile.file).write(to: profileURL, options: .atomic)
            let claimsURL = temporary.appendingPathComponent("entitlements.plist")
            try Self.writePlist(plan.claims.mapValues(\.value), to: claimsURL)
            try await signCode(target.url, identity: main.identity, entitlements: claimsURL)
            guard try await readEntitlements(target.url) == plan.claims else {
                throw CodeSignerError.verificationFailed
            }
        }
        _ = try await runner.run("/usr/bin/codesign", [
            "--verify", "--strict", "--deep", "--all-architectures", root.url.path
        ], timeout: 120)
    }

    private func signCode(_ url: URL, identity: String, entitlements: URL?) async throws {
        try Task.checkCancellation()
        var options = ["--force", "--sign", identity, "--timestamp=none"]
        if let entitlements {
            options += ["--generate-entitlement-der", "--entitlements", entitlements.path]
        }
        _ = try await runner.run("/usr/bin/codesign", options + [url.path], timeout: 120)
        _ = try await runner.run("/usr/bin/codesign", [
            "--verify", "--strict", "--all-architectures", url.path
        ], timeout: 120)
    }

    private func readEntitlements(_ url: URL) async throws -> [String: PlistValue] {
        let data = try await runner.run("/usr/bin/codesign", [
            "--display", "--entitlements", "-", "--xml", url.path
        ], timeout: 30)
        guard !data.isEmpty else { return [:] }
        guard let dictionary = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? [String: Any] else {
            throw CodeSignerError.incompatibleEntitlements
        }
        return try dictionary.mapValues(PlistValue.init)
    }

    static func info(_ bundle: URL) throws -> [String: Any] {
        let url = bundle.appendingPathComponent("Info.plist")
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 4 * 1024 * 1024,
              let info = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: url), options: [], format: nil
              ) as? [String: Any] else {
            throw CodeSignerError.invalidBundle
        }
        return info
    }

    fileprivate static func executable(_ info: [String: Any], in bundle: URL) throws -> URL {
        guard let name = info["CFBundleExecutable"] as? String, !name.isEmpty,
              name != ".", name != "..", !name.utf8.contains(47), !name.utf8.contains(58),
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CodeSignerError.invalidBundle
        }
        return bundle.appendingPathComponent(name, isDirectory: false)
    }

    private static func writePlist(_ values: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }
}

private struct BundleLayout {
    var extensions: [URL] = []
    var libraries: [URL] = []
    var binaries: [URL: CodeSignerMachO] = [:]

    init(root: URL) throws {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var pending = [root]
        while let directory = pending.popLast() {
            let children = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            for child in children {
                let values = try child.resourceValues(forKeys: keys)
                guard values.isSymbolicLink == false else { throw CodeSignerError.invalidBundle }
                // Foundation may return /private/var or /private/tmp for a /var or /tmp parent.
                let url = directory.appendingPathComponent(child.lastPathComponent,
                                                           isDirectory: values.isDirectory == true)
                let ext = url.pathExtension.lowercased()
                if url.lastPathComponent.lowercased() == "sc_info" { throw CodeSignerError.encrypted }
                if values.isDirectory == true {
                    switch ext {
                    case "appex":
                        guard directory.path == root.path + "/PlugIns" else {
                            throw CodeSignerError.unsupportedBinary
                        }
                        extensions.append(url)
                    case "framework":
                        libraries.append(url)
                    case "app", "xpc", "dylib":
                        throw CodeSignerError.unsupportedBinary
                    default:
                        break
                    }
                    pending.append(url)
                } else {
                    guard values.isRegularFile == true else { throw CodeSignerError.invalidBundle }
                    if let binary = try CodeSignerMachO.inspect(url) { binaries[url] = binary }
                    if ext == "dylib" { libraries.append(url) }
                }
            }
        }
        extensions.sort { $0.path < $1.path }
        libraries.sort { $0.pathComponents.count > $1.pathComponents.count }
        var expected = Set<URL>()
        for bundle in [root] + extensions + libraries {
            let isDylib = bundle.pathExtension.lowercased() == "dylib"
            let isLibrary = isDylib || bundle.pathExtension.lowercased() == "framework"
            let executable = isDylib ? bundle : try CodeSigner.executable(CodeSigner.info(bundle), in: bundle)
            guard expected.insert(executable).inserted, let binary = binaries[executable],
                  binary.type == UInt32(isLibrary ? MH_DYLIB : MH_EXECUTE) else {
                throw CodeSignerError.invalidBundle
            }
        }
        guard expected.count == binaries.count else { throw CodeSignerError.unsupportedBinary }
    }
}

private extension SigningTarget {
    func allowedEntitlements(_ profile: DevelopmentProfile) throws -> [String: PlistValue] {
        let appKey = "application-identifier"
        let teamKey = "com.apple.developer.team-identifier"
        let groupKey = "keychain-access-groups"
        let identifier = profile.teamID + "." + bundleID
        let grants = profile.entitlements
        guard grants[teamKey] == .string(profile.teamID), grants["get-task-allow"] == .bool(true),
              let appGrant = grants[appKey], appGrant.allows(identifier) else {
            throw CodeSignerError.incompatibleProfile
        }
        var claims = entitlements
        let original = claims[appKey]
        if let original {
            guard case .string(let value) = original, value.hasSuffix("." + originalID),
                  !value.contains("*") else { throw CodeSignerError.incompatibleEntitlements }
        }
        if let team = claims[teamKey] {
            guard case .string(let value) = team, original == .string(value + "." + originalID) else {
                throw CodeSignerError.incompatibleEntitlements
            }
        }
        // Development profiles allow debugging. Preserve the default denial when the app opts out.
        if claims["get-task-allow"] == .bool(false) { claims.removeValue(forKey: "get-task-allow") }
        claims[teamKey] = .string(profile.teamID)
        claims[appKey] = .string(identifier)
        if let groups = claims.removeValue(forKey: groupKey) {
            guard case .array(let values) = groups, case .array(let allowed) = grants[groupKey] else {
                throw CodeSignerError.incompatibleEntitlements
            }
            let mapped = try values.map { value -> PlistValue in
                guard case .string(let group) = value, !group.contains("*") else {
                    throw CodeSignerError.incompatibleEntitlements
                }
                let name = value == original ? identifier : group
                guard allowed.contains(where: { $0.allows(name) }) else {
                    throw CodeSignerError.incompatibleEntitlements
                }
                return .string(name)
            }
            claims[groupKey] = .array(mapped)
        }
        for (key, value) in claims where key != groupKey && key != appKey {
            guard grants[key] == value else { throw CodeSignerError.incompatibleEntitlements }
        }
        return claims
    }
}

extension PlistValue {
    func allows(_ identifier: String) -> Bool {
        guard case .string(let grant) = self else { return false }
        return grant == identifier || (grant.hasSuffix(".*") && identifier.hasPrefix(grant.dropLast()))
    }
}

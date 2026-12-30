import AirSignCore
import Foundation
import Testing

struct IPATests {
    private func withWorkspace(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    @Test func dittoArchivePreservesExecutableAndStreamsDeflate() throws {
        try withWorkspace { root in
            let bundle = root.appendingPathComponent("Payload/Test.app")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let executable = bundle.appendingPathComponent("Test")
            let bytes = Data(repeating: 0xab, count: 2 * 1024 * 1024)
            try bytes.write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let archive = root.appendingPathComponent("test.ipa")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--keepParent", root.appendingPathComponent("Payload").path, archive.path]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            let app = try IPA.extract(archive, to: root.appendingPathComponent("output"))
            let file = app.appendingPathComponent("Test")
            #expect(FileManager.default.isExecutableFile(atPath: file.path))
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test(arguments: ["../outside", "/absolute", "Payload/Test.app/../../outside",
                      "Payload/Test.app/a\\b", "Payload/Test.app/./file", "Payload/Test.app/a\0b",
                      "Payload/Test.app/../\u{0301}/file", "Payload/Test.app/a\\\u{0301}/file"])
    func rejectsUnsafePaths(_ name: String) throws {
        try withWorkspace { root in
            let archive = root.appendingPathComponent("test.ipa")
            try storedArchive(["Payload/Test.app/Test", name]).write(to: archive)
            #expect(throws: IPA.Error.unsafePath) {
                try IPA.extract(archive, to: root.appendingPathComponent("output"))
            }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("outside").path))
        }
    }

    @Test func rejectsLinksAndCaseCollisions() throws {
        try withWorkspace { root in
            let archive = root.appendingPathComponent("test.ipa")
            let output = root.appendingPathComponent("output")
            try storedArchive(["Payload/Test.app/Test"], mode: 0o120777).write(to: archive)
            #expect(throws: IPA.Error.unsupported) { try IPA.extract(archive, to: output) }
            try storedArchive(["Payload/Test.app/Test", "Payload/Test.app/test"]).write(to: archive)
            #expect(throws: IPA.Error.unsafePath) { try IPA.extract(archive, to: output) }
        }
    }

    @Test func rejectsInconsistentHeadersAndCorruption() throws {
        try withWorkspace { root in
            let archive = root.appendingPathComponent("test.ipa")
            let output = root.appendingPathComponent("output")
            let name = "Payload/Test.app/Test"
            var bytes = storedArchive([name])
            bytes[30] = 0x2f
            try bytes.write(to: archive)
            #expect(throws: IPA.Error.invalidArchive) { try IPA.extract(archive, to: output) }
            bytes = storedArchive([name])
            bytes[30 + name.utf8.count] = 0x62
            try bytes.write(to: archive)
            #expect(throws: IPA.Error.invalidArchive) { try IPA.extract(archive, to: output) }
        }
    }

    @Test func rejectsOversizedAndAmbiguousArchives() throws {
        try withWorkspace { root in
            let archive = root.appendingPathComponent("test.ipa")
            let output = root.appendingPathComponent("output")
            let paths = ["Payload/Test.app/Test", "Payload/Other.app/Test"]
            try storedArchive(paths).write(to: archive)
            #expect(throws: IPA.Error.invalidPayload) { try IPA.extract(archive, to: output) }
            try storedArchive(paths, size: 0x8000_0001).write(to: archive)
            #expect(throws: IPA.Error.limitExceeded) { try IPA.extract(archive, to: output) }
        }
    }

    // Minimal stored ZIP entries containing the byte "a", with independently mutable headers.
    private func storedArchive(_ names: [String], mode: UInt16 = 0o100755, size: UInt32 = 1) -> Data {
        func word<T: FixedWidthInteger>(_ value: T) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        var local = Data()
        var central = Data()
        for name in names {
            let path = Data(name.utf8)
            let offset = local.count
            var shared = Data([20, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            shared += word(UInt32(0xe8b7be43))
            shared += word(size)
            shared += word(size)
            shared += word(UInt16(path.count))
            shared += word(UInt16(0))
            local += Data([0x50, 0x4b, 3, 4])
            local += shared
            local += path
            local.append(0x61)
            central += Data([0x50, 0x4b, 1, 2, 20, 3])
            central += shared
            central += Data(count: 8)
            central += word(mode)
            central += word(UInt32(offset))
            central += path
        }
        var end = Data([0x50, 0x4b, 5, 6, 0, 0, 0, 0])
        end += word(UInt16(names.count))
        end += word(UInt16(names.count))
        end += word(UInt32(central.count))
        end += word(UInt32(local.count))
        end += word(UInt16(0))
        return local + central + end
    }
}

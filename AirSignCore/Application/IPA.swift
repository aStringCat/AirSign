import Compression
import Darwin
import Foundation

public struct IPA {
    public enum Error: LocalizedError {
        case invalidArchive, unsupported, limitExceeded, unsafePath, invalidPayload, unsafeDestination

        public var errorDescription: String? {
            switch self {
            case .invalidArchive: "IPA 文件损坏或 ZIP 记录不一致。"
            case .unsupported: "IPA 包含不支持的 ZIP 格式、加密条目、链接或特殊文件。"
            case .limitExceeded: "IPA 超出大小、条目数或路径长度限制。"
            case .unsafePath: "IPA 包含不安全或重复的路径。"
            case .invalidPayload: "IPA 必须包含一个 Payload/*.app 应用。"
            case .unsafeDestination: "解包目录必须是独立的空目录。"
            }
        }
    }

    private static let maxSize = 4 * 1024 * 1024 * 1024
    private static let maxEntries = 20_000

    /// The caller owns the private staging directory and must discard it on failure.
    public static func extract(_ archive: URL, to directory: URL) throws -> URL {
        guard archive.isFileURL, directory.isFileURL else { throw Error.unsafePath }
        let fd = open(archive.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Error.invalidArchive }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Error.invalidArchive
        }
        guard info.st_size <= maxSize else { throw Error.limitExceeded }
        let entries = try readDirectory(input, size: Int(info.st_size))
        let apps = Set(entries.compactMap { entry -> String? in
            guard entry.parts.first == "Payload", entry.parts.count >= 2,
                  entry.parts[1].hasSuffix(".app"), !entry.parts[1].hasPrefix("."),
                  entry.parts.count > 2 || entry.isDirectory else { return nil }
            return entry.parts[1]
        })
        guard apps.count == 1, let app = apps.first else { throw Error.invalidPayload }

        let files = FileManager.default
        if !files.fileExists(atPath: directory.path) {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
        }
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              try files.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw Error.unsafeDestination
        }
        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        let bundle = payload.appendingPathComponent(app, isDirectory: true)
        var directories: Set<String> = []
        for entry in entries {
            try Task.checkCancellation()
            guard entry.parts.first == "Payload", entry.parts.count >= 2,
                  entry.parts[1] == app, !entry.parts.contains(where: { $0.hasPrefix("._") }) else {
                continue
            }
            var path = directory
            for part in entry.parts.dropLast(entry.isDirectory ? 0 : 1) {
                path.appendPathComponent(part, isDirectory: true)
                if directories.insert(path.path).inserted, mkdir(path.path, 0o700) != 0 {
                    throw Error.unsafePath
                }
            }
            if !entry.isDirectory {
                path.appendPathComponent(entry.parts.last!, isDirectory: false)
                try entry.write(from: input, to: path)
            }
        }
        return bundle
    }

    private static func readDirectory(_ input: FileHandle, size: Int) throws -> [Entry] {
        // The last ZIP record has a fixed header and an optional 16-bit length comment.
        let tailSize = min(size, 22 + Int(UInt16.max))
        try input.seek(toOffset: UInt64(size - tailSize))
        let tail = try input.readExactly(tailSize)
        guard let marker = tail.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards),
              marker.lowerBound + 22 <= tailSize else { throw Error.invalidArchive }
        let end = tail.subdata(in: marker.lowerBound..<tailSize)
        let count = end.u16(10)
        let start = end.u32(16)
        let directoryEnd = size - end.count
        guard end.count == 22 + end.u16(20), end.u32(4) == 0, end.u16(8) == count,
              start + end.u32(12) == directoryEnd else { throw Error.invalidArchive }
        guard count <= maxEntries else { throw Error.limitExceeded }
        try input.seek(toOffset: UInt64(start))
        var entries: [Entry] = []
        var names: Set<String> = []
        var total = 0
        for _ in 0..<count {
            let entry = try Entry(input)
            total += entry.size
            guard total <= maxSize else { throw Error.limitExceeded }
            guard names.insert(entry.parts.joined(separator: "/").lowercased()).inserted else {
                throw Error.unsafePath
            }
            entries.append(entry)
        }
        guard try input.offset() == directoryEnd else { throw Error.invalidArchive }
        // Bind every central record to one nonoverlapping local record, including its descriptor.
        entries.sort { $0.offset < $1.offset }
        var next = 0
        for index in entries.indices {
            guard entries[index].offset == next else { throw Error.invalidArchive }
            next = try entries[index].validateLocalHeader(input)
        }
        guard next == start else { throw Error.invalidArchive }
        return entries
    }

    private struct Entry {
        let parts: [String]
        let isDirectory: Bool
        let executable: Bool
        let offset: Int
        let flags: Int
        let method: Int
        let size: Int
        let compressedSize: Int
        let crc: Int
        private var dataOffset = 0

        init(_ input: FileHandle) throws {
            let header = try input.readExactly(46)
            guard header.u32(0) == 0x02014b50, header.u16(34) == 0 else {
                throw Error.invalidArchive
            }
            flags = header.u16(8)
            method = header.u16(10)
            crc = header.u32(16)
            compressedSize = header.u32(20)
            size = header.u32(24)
            offset = header.u32(42)
            guard header.u16(6) <= 20, flags & ~0x080e == 0, method == 0 || method == 8 else {
                throw Error.unsupported
            }
            guard method != 0 || compressedSize == size else { throw Error.invalidArchive }
            let length = header.u16(28)
            guard length <= 1024 else { throw Error.limitExceeded }
            let name = try input.readExactly(length)
            try input.seek(toOffset: input.offset() + UInt64(header.u16(30) + header.u16(32)))
            guard let path = String(data: name, encoding: .utf8), !path.isEmpty,
                  !name.contains(0x3a), !name.contains(0x5c),
                  path.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw Error.unsafePath
            }
            // Split on the actual bytes consumed by POSIX, including '/' followed by a combining mark.
            isDirectory = name.last == 0x2f
            let plain = name.dropLast(isDirectory ? 1 : 0)
            parts = plain.split(separator: 0x2f, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            guard parts.count <= 64, parts.allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255
            }) else { throw Error.unsafePath }
            let mode = header.u16(40)
            let type = mode & 0o170000
            guard type == 0 || type == (isDirectory ? 0o040000 : 0o100000),
                  !isDirectory || size == 0 else { throw Error.unsupported }
            executable = mode & 0o111 != 0
        }

        mutating func validateLocalHeader(_ input: FileHandle) throws -> Int {
            try input.seek(toOffset: UInt64(offset))
            let header = try input.readExactly(30)
            let name = parts.joined(separator: "/") + (isDirectory ? "/" : "")
            guard header.u32(0) == 0x04034b50, header.u16(6) == flags, header.u16(8) == method,
                  try input.readExactly(header.u16(26)) == Data(name.utf8) else {
                throw Error.invalidArchive
            }
            dataOffset = Int(try input.offset()) + header.u16(28)
            let end = dataOffset + compressedSize
            if flags & 8 == 0 {
                guard header.u32(14) == crc, header.u32(18) == compressedSize,
                      header.u32(22) == size else { throw Error.invalidArchive }
                return end
            }
            try input.seek(toOffset: UInt64(end))
            let signature = try input.readExactly(4).u32(0)
            let length = signature == 0x08074b50 ? 16 : 12
            try input.seek(toOffset: UInt64(end + length - 12))
            let descriptor = try input.readExactly(12)
            guard descriptor.u32(0) == crc, descriptor.u32(4) == compressedSize,
                  descriptor.u32(8) == size else { throw Error.invalidArchive }
            return end + length
        }

        func write(from input: FileHandle, to url: URL) throws {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                          executable ? 0o700 : 0o600)
            guard fd >= 0 else { throw Error.unsafePath }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? output.close() }
            try input.seek(toOffset: UInt64(dataOffset))
            var bytesWritten = 0
            var checksum = UInt32.max
            func emit(_ data: Data) throws {
                try Task.checkCancellation()
                bytesWritten += data.count
                guard bytesWritten <= size else { throw Error.invalidArchive }
                for byte in data {
                    let index = Int((checksum ^ UInt32(byte)) & 0xff)
                    checksum = (checksum >> 8) ^ IPA.crcTable[index]
                }
                try output.write(contentsOf: data)
            }
            var remaining = compressedSize
            if method == 0 {
                while remaining > 0 {
                    let block = try input.readExactly(min(remaining, 64 * 1024))
                    remaining -= block.count
                    try emit(block)
                }
            } else {
                try inflate(input, emit: emit)
            }
            guard bytesWritten == size, Int(~checksum) == crc else { throw Error.invalidArchive }
        }

        private func inflate(_ input: FileHandle, emit: (Data) throws -> Void) throws {
            // Compression's ZLIB algorithm uses the raw DEFLATE framing used by ZIP.
            let capacity = 64 * 1024
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            var stream = compression_stream(dst_ptr: buffer, dst_size: capacity,
                                            src_ptr: buffer, src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
                    == COMPRESSION_STATUS_OK else { throw Error.invalidArchive }
            defer { compression_stream_destroy(&stream) }
            var remaining = compressedSize
            while remaining > 0 {
                try Task.checkCancellation()
                let block = try input.readExactly(min(remaining, capacity))
                remaining -= block.count
                let final = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let finished = try block.withUnsafeBytes { bytes in
                    stream.src_ptr = bytes.bindMemory(to: UInt8.self).baseAddress!
                    stream.src_size = bytes.count
                    repeat {
                        let before = stream.src_size
                        stream.dst_ptr = buffer
                        stream.dst_size = capacity
                        let status = compression_stream_process(&stream, final)
                        let produced = capacity - stream.dst_size
                        guard status != COMPRESSION_STATUS_ERROR else { throw Error.invalidArchive }
                        if produced > 0 { try emit(Data(bytes: buffer, count: produced)) }
                        if status == COMPRESSION_STATUS_END {
                            guard remaining == 0, stream.src_size == 0 else { throw Error.invalidArchive }
                            return true
                        }
                        guard produced > 0 || stream.src_size < before else { throw Error.invalidArchive }
                    } while stream.src_size > 0 || remaining == 0
                    return false
                }
                if finished { return }
            }
            throw Error.invalidArchive
        }
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = crc & 1 == 0 ? crc >> 1 : (crc >> 1) ^ 0xedb88320
        }
        return crc
    }
}

private extension FileHandle {
    func readExactly(_ count: Int) throws -> Data {
        guard let data = try read(upToCount: count), data.count == count else {
            throw IPA.Error.invalidArchive
        }
        return data
    }
}

private extension Data {
    func u16(_ offset: Int) -> Int {
        Int(withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian })
    }

    func u32(_ offset: Int) -> Int {
        Int(withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian })
    }
}

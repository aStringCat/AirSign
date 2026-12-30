import Foundation
import MachO

/// Examine load commands in every slice before invoking codesign. Never load executable code.
struct CodeSignerMachO {
    let type: UInt32
    let signed: Bool

    static func inspect(_ url: URL) throws -> Self? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length >= 4 else { return nil }
        let magic = try read(handle, at: 0, count: 4).load(as: UInt32.self)
        switch magic {
        case MH_MAGIC_64:
            return try slice(handle, offset: 0, size: length)
        case FAT_CIGAM, FAT_CIGAM_64:
            return try universal(handle, length: length, wide: magic == FAT_CIGAM_64)
        case MH_MAGIC, MH_CIGAM, MH_CIGAM_64, FAT_MAGIC, FAT_MAGIC_64:
            throw CodeSignerError.unsupportedBinary
        default:
            return nil
        }
    }

    private static func universal(_ handle: FileHandle, length: UInt64, wide: Bool) throws -> Self {
        let count = Int(try read(handle, at: 4, count: 4).load(as: UInt32.self).bigEndian)
        guard (1...32).contains(count) else { throw CodeSignerError.invalidBundle }
        let stride = wide ? MemoryLayout<fat_arch_64>.size : MemoryLayout<fat_arch>.size
        let table = try read(handle, at: 8, count: count * stride)
        var result: Self?
        var ranges: [Range<UInt64>] = []
        for index in 0..<count {
            let start = index * stride
            let offset: UInt64
            let size: UInt64
            if wide {
                let arch = table.load(at: start, as: fat_arch_64.self)
                guard arch.cputype.bigEndian == CPU_TYPE_ARM64 else {
                    throw CodeSignerError.unsupportedBinary
                }
                offset = arch.offset.bigEndian
                size = arch.size.bigEndian
            } else {
                let arch = table.load(at: start, as: fat_arch.self)
                guard arch.cputype.bigEndian == CPU_TYPE_ARM64 else {
                    throw CodeSignerError.unsupportedBinary
                }
                offset = UInt64(arch.offset.bigEndian)
                size = UInt64(arch.size.bigEndian)
            }
            guard offset >= UInt64(8 + table.count), offset <= length, size <= length - offset else {
                throw CodeSignerError.invalidBundle
            }
            let range = offset..<(offset + size)
            guard !ranges.contains(where: { $0.overlaps(range) }) else {
                throw CodeSignerError.invalidBundle
            }
            ranges.append(range)
            let image = try slice(handle, offset: offset, size: size)
            if let result, result.type != image.type || result.signed != image.signed {
                throw CodeSignerError.invalidBundle
            }
            result = image
        }
        guard let result else { throw CodeSignerError.invalidBundle }
        return result
    }

    private static func slice(_ handle: FileHandle, offset: UInt64, size: UInt64) throws -> Self {
        let headerSize = MemoryLayout<mach_header_64>.size
        guard size >= UInt64(headerSize) else { throw CodeSignerError.invalidBundle }
        let header = try read(handle, at: offset, count: headerSize).load(as: mach_header_64.self)
        guard header.magic == MH_MAGIC_64, header.cputype == CPU_TYPE_ARM64 else {
            throw CodeSignerError.unsupportedBinary
        }
        guard header.sizeofcmds <= 16 * 1024 * 1024, header.ncmds <= header.sizeofcmds / 8,
              UInt64(header.sizeofcmds) <= size - UInt64(headerSize) else {
            throw CodeSignerError.invalidBundle
        }
        let commands = try read(handle, at: offset + UInt64(headerSize), count: Int(header.sizeofcmds))
        var position = 0
        var iOS = false
        var signed = false
        for _ in 0..<header.ncmds {
            guard commands.count - position >= MemoryLayout<load_command>.size else {
                throw CodeSignerError.invalidBundle
            }
            let command = commands.load(at: position, as: load_command.self)
            let count = Int(command.cmdsize)
            guard count >= MemoryLayout<load_command>.size, count % 8 == 0,
                  count <= commands.count - position else {
                throw CodeSignerError.invalidBundle
            }
            switch Int32(bitPattern: command.cmd) {
            case LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64:
                let expected = command.cmd == UInt32(LC_ENCRYPTION_INFO_64)
                    ? MemoryLayout<encryption_info_command_64>.size : MemoryLayout<encryption_info_command>.size
                guard count == expected else {
                    throw CodeSignerError.invalidBundle
                }
                let info = commands.load(at: position, as: encryption_info_command.self)
                guard info.cryptid == 0 else { throw CodeSignerError.encrypted }
            case LC_BUILD_VERSION:
                guard count >= MemoryLayout<build_version_command>.size else {
                    throw CodeSignerError.invalidBundle
                }
                let build = commands.load(at: position, as: build_version_command.self)
                guard build.platform == UInt32(PLATFORM_IOS) else {
                    throw CodeSignerError.unsupportedBinary
                }
                iOS = true
            case LC_VERSION_MIN_IPHONEOS:
                guard count == MemoryLayout<version_min_command>.size else {
                    throw CodeSignerError.invalidBundle
                }
                iOS = true
            case LC_CODE_SIGNATURE:
                guard count == MemoryLayout<linkedit_data_command>.size, !signed else {
                    throw CodeSignerError.invalidBundle
                }
                let signature = commands.load(at: position, as: linkedit_data_command.self)
                guard signature.datasize > 0, UInt64(signature.dataoff) + UInt64(signature.datasize) <= size else {
                    throw CodeSignerError.invalidBundle
                }
                signed = true
            default:
                break
            }
            position += count
        }
        guard position == commands.count else { throw CodeSignerError.invalidBundle }
        guard iOS else { throw CodeSignerError.unsupportedBinary }
        return Self(type: header.filetype, signed: signed)
    }

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
            throw CodeSignerError.invalidBundle
        }
        return bytes
    }
}

private extension Data {
    func load<T>(at offset: Int = 0, as type: T.Type) -> T {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
    }
}

import Foundation

/// Streaming ZIP (stored entries): keeps media byte-for-byte and bounds memory for large recordings.
enum ZIPArchive {
    enum Failure: LocalizedError {
        case tooLarge
        var errorDescription: String? { "This selection exceeds the 4 GB ZIP limit. Export separate files or a smaller selection." }
    }
    static func write(_ files: [URL], relativeTo root: URL, to output: URL) throws {
        guard files.count <= Int(UInt16.max) else { throw Failure.tooLarge }
        _ = FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        var central = Data()
        for file in files {
            try Task.checkCancellation()
            let name = file.path.replacingOccurrences(of: root.path + "/", with: "")
            let encodedName = Data(name.utf8)
            let size = UInt64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            let offset = try handle.offset()
            guard size <= UInt64(UInt32.max), offset <= UInt64(UInt32.max), encodedName.count <= Int(UInt16.max) else { throw Failure.tooLarge }
            var local = Data()
            local.le(UInt32(0x04034b50)); local.le(UInt16(20)); local.le(UInt16(0x0808)); local.le(UInt16(0))
            local.le(UInt16(0)); local.le(UInt16(0x0021)); local.le(UInt32(0)); local.le(UInt32(0)); local.le(UInt32(0))
            local.le(UInt16(encodedName.count)); local.le(UInt16(0)); local.append(encodedName)
            try handle.write(contentsOf: local)
            let input = try FileHandle(forReadingFrom: file)
            var crc = UInt32.max
            do {
                while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    try Task.checkCancellation()
                    for byte in chunk { crc = table[Int((crc ^ UInt32(byte)) & 255)] ^ (crc >> 8) }
                    try handle.write(contentsOf: chunk)
                }
                try input.close()
            } catch { try? input.close(); throw error }
            crc ^= UInt32.max
            var descriptor = Data()
            descriptor.le(UInt32(0x08074b50)); descriptor.le(crc); descriptor.le(UInt32(size)); descriptor.le(UInt32(size))
            try handle.write(contentsOf: descriptor)
            central.le(UInt32(0x02014b50)); central.le(UInt16(20)); central.le(UInt16(20)); central.le(UInt16(0x0808)); central.le(UInt16(0))
            central.le(UInt16(0)); central.le(UInt16(0x0021)); central.le(crc); central.le(UInt32(size)); central.le(UInt32(size))
            central.le(UInt16(encodedName.count)); central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt16(0))
            central.le(UInt32(0)); central.le(UInt32(offset)); central.append(encodedName)
        }
        let start = try handle.offset()
        guard start + UInt64(central.count) <= UInt64(UInt32.max) else { throw Failure.tooLarge }
        try handle.write(contentsOf: central)
        var end = Data()
        end.le(UInt32(0x06054b50)); end.le(UInt16(0)); end.le(UInt16(0)); end.le(UInt16(files.count)); end.le(UInt16(files.count))
        end.le(UInt32(central.count)); end.le(UInt32(start)); end.le(UInt16(0))
        try handle.write(contentsOf: end)
    }
    private static let table: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = crc & 1 == 1 ? 0xedb88320 ^ (crc >> 1) : crc >> 1 }
        return crc
    }
}
private extension Data {
    mutating func le<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}

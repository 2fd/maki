/// CRC-64 with the polynomial of ECMA-182, reversed, and all bits inverted before and after: the one of `xz` and of `crc64.ECMA` in Go.
struct CRC64: Sendable {
    /// Eight tables, to take eight bytes at a time. Each one is the effect of a byte with one more zero byte after it than in the table before.
    private static let tables: [UInt64] = {
        var tables = [UInt64](repeating: 0, count: 8 * 256)
        for byte in 0..<256 {
            tables[byte] = (0..<8).reduce(UInt64(byte)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0xC96C_5795_D787_0F42 : value >> 1 }
        }
        for index in 256..<tables.count {
            let before = tables[index - 256]
            tables[index] = tables[Int(before & 0xFF)] ^ before >> 8
        }
        return tables
    }()

    private(set) var value: UInt64 = 0

    mutating func update(_ bytes: [UInt8]) {
        var crc = ~value
        Self.tables.withUnsafeBufferPointer { tables in
            bytes.withUnsafeBytes { bytes in
                let whole = bytes.count & ~7
                for offset in stride(from: 0, to: whole, by: 8) {
                    let word = crc ^ UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                    crc = 0
                    for index in 0..<8 { crc ^= tables[(7 - index) << 8 | Int(word >> UInt64(index * 8) & 0xFF)] }
                }
                for offset in whole..<bytes.count { crc = tables[Int((crc ^ UInt64(bytes[offset])) & 0xFF)] ^ crc >> 8 }
            }
        }
        value = ~crc
    }
}

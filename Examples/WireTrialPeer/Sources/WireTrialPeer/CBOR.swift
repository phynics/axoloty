// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// The deterministic CBOR subset that the trial's application payloads need.
indirect enum CBOR {
    case text(String)
    case uint(UInt64)
    case uuid([UInt8])
    case array([CBOR])
    case map([(String, CBOR)])

    var encoded: [UInt8] {
        switch self {
        case .text(let value): return Self.head(3, UInt64(value.utf8.count)) + Array(value.utf8)
        case .uint(let value): return Self.head(0, value)
        case .uuid(let bytes): return [0xD8, 0x25, 0x50] + bytes
        case .array(let items): return Self.head(4, UInt64(items.count)) + items.flatMap(\.encoded)
        case .map(let fields):
            let encodedFields = fields.map { (CBOR.text($0.0).encoded, $0.1.encoded) }
                .sorted { $0.0.lexicographicallyPrecedes($1.0) }
            return Self.head(5, UInt64(fields.count)) + encodedFields.flatMap { $0.0 + $0.1 }
        }
    }

    private static func head(_ major: UInt8, _ value: UInt64) -> [UInt8] {
        let type = major << 5
        switch value {
        case 0..<24: return [type | UInt8(value)]
        case 24...0xFF: return [type | 24, UInt8(value)]
        case 0x100...0xFFFF: return [type | 25, UInt8(value >> 8), UInt8(value & 0xFF)]
        case 0x1_0000...0xFFFF_FFFF:
            return [type | 26] + (0..<4).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
        default:
            return [type | 27] + (0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
        }
    }
}

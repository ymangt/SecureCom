import Foundation

nonisolated enum V3Error: Error, Equatable {
    case invalid, incompatible, destination, size, encoding
    case relayPullPending
    case response(Int, retryAfterSeconds: UInt32? = nil)
}

/// The service grammar has only ASCII strings, unsigned JSON-safe integers,
/// booleans, small objects and lists of at most two participants. Detect
/// duplicate decoded names before any keyed decoder can merge them.
nonisolated enum WireJSON {
    case object([String: WireJSON]), list([WireJSON]), text(String), number(UInt64), flag(Bool)

    static let limit = 16_384
    static let maxInteger: UInt64 = 9_007_199_254_740_991

    static func parse(_ data: Data) throws -> WireJSON {
        guard (1...limit).contains(data.count) else { throw V3Error.size }
        guard data.allSatisfy({ $0 < 128 }) else { throw V3Error.encoding }
        var parser = Parser(bytes: Array(data))
        let result = try parser.value(depth: 0)
        parser.space()
        guard parser.index == data.count else { throw V3Error.invalid }
        return result
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0
        var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func take(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            index += 1
            return true
        }
        mutating func space() {
            while let b = next, b == 32 || b == 9 || b == 10 || b == 13 { index += 1 }
        }

        mutating func string() throws -> String {
            let start = index
            guard take(34) else { throw V3Error.invalid }
            while let byte = next, byte >= 32 {
                index += 1
                if byte == 34 {
                    // Foundation handles JSON escapes and surrogate validation.
                    guard let s = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index])),
                          s.utf8.allSatisfy({ (32...126).contains($0) || $0 == 10 })
                    else { throw V3Error.invalid }
                    return s
                }
                if byte == 92, next != nil { index += 1 }
            }
            throw V3Error.invalid
        }

        mutating func value(depth: Int) throws -> WireJSON {
            space()
            guard depth <= 5, let byte = next else { throw V3Error.invalid }
            switch byte {
            case 123:
                index += 1
                var fields = [String: WireJSON]()
                space()
                if take(125) { return .object(fields) }
                repeat {
                    space()
                    let name = try string()
                    space()
                    guard (1...40).contains(name.utf8.count), fields[name] == nil, fields.count < 32,
                          take(58) else { throw V3Error.invalid }
                    fields[name] = try value(depth: depth + 1)
                    space()
                } while take(44)
                guard take(125) else { throw V3Error.invalid }
                return .object(fields)
            case 91:
                index += 1
                var items = [WireJSON]()
                space()
                if take(93) { return .list(items) }
                repeat {
                    guard items.count < 2 else { throw V3Error.invalid }
                    items.append(try value(depth: depth + 1))
                    space()
                } while take(44)
                guard take(93) else { throw V3Error.invalid }
                return .list(items)
            case 34: return .text(try string())
            case 48: index += 1; return .number(0)
            case 49...57:
                var value: UInt64 = 0
                while let digit = next, (48...57).contains(digit) {
                    value = value * 10 + UInt64(digit - 48)
                    guard value <= maxInteger else { throw V3Error.invalid }
                    index += 1
                }
                return .number(value)
            case 116, 102:
                let literal = byte == 116 ? "true" : "false"
                guard bytes[index...].starts(with: literal.utf8) else { throw V3Error.invalid }
                index += literal.utf8.count
                return .flag(byte == 116)
            default: throw V3Error.invalid
            }
        }
    }

    func text() throws -> String {
        guard case .text(let s) = self else { throw V3Error.invalid }
        return s
    }

    func uint(_ range: ClosedRange<UInt64> = 1...maxInteger) throws -> UInt64 {
        guard case .number(let n) = self, range.contains(n) else { throw V3Error.invalid }
        return n
    }

    func flag() throws -> Bool {
        guard case .flag(let b) = self else { throw V3Error.invalid }
        return b
    }

    func list() throws -> [WireJSON] {
        guard case .list(let a) = self else { throw V3Error.invalid }
        return a
    }
}

/// Every required field must be consumed exactly once. Reject leftovers at
/// every nesting level, including fields recognized on a different route.
nonisolated struct WireFields {
    private var values: [String: WireJSON]

    init(_ value: WireJSON) throws {
        guard case .object(let values) = value else { throw V3Error.invalid }
        self.values = values
    }

    mutating func optional(_ name: String) -> WireJSON? { values.removeValue(forKey: name) }

    mutating func take(_ name: String) throws -> WireJSON {
        guard let value = optional(name) else { throw V3Error.invalid }
        return value
    }

    func finish() throws {
        guard values.isEmpty else { throw V3Error.invalid }
    }
}

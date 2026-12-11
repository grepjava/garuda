//===----------------------------------------------------------------------===//
// Reading JSON without Codable.
//
// A type that conforms to `JSONReadable` reads itself in a single strict pass
// straight out of the request bytes: no pre-scan, no containers, no metadata,
// no existential boxes.
//===----------------------------------------------------------------------===//

import GarudaWire


/// A key just read from an object, as the bytes it is: matching one costs a
/// length and a comparison rather than a `String`.
public struct JSONName {
    @usableFromInline let base: UnsafePointer<UInt8>
    /// How many bytes the key is, as written.
    public let count: Int
    /// Whether the key is written with an escape in it, and so is not the
    /// name it spells. Rare, and `matches` handles it.
    public let escaped: Bool

    @inlinable
    init(base: UnsafePointer<UInt8>, count: Int, escaped: Bool) {
        self.base = base
        self.count = count
        self.escaped = escaped
    }

    /// Whether this key is `name`.
    @inlinable
    public func matches(_ name: StaticString) -> Bool {
        guard !escaped else { return spelledOut() == name.description }
        guard count == name.utf8CodeUnitCount else { return false }
        return count == 0 || memcmp(base, name.utf8Start, count) == 0
    }

    /// The name the key spells, escapes undone. For a message, for a
    /// dictionary, and for the rare escaped key.
    public var spelled: String {
        (try? JSONValue.text(base - 1, from: 0, to: count + 2)) ?? ""
    }

    /// The same, for the rare escaped key, where `matches` needs it.
    @usableFromInline
    func spelledOut() -> String { spelled }
}

/// Walks a JSON document in a single strict pass, validating syntax as it reads.
///
/// It owns nothing: the bytes belong to whoever lent them, a request body
/// most often, and must outlive it. Every read moves past what it read, or
/// throws and leaves the reader where the trouble is.
public struct JSONReader {
    @usableFromInline let base: UnsafePointer<UInt8>
    @usableFromInline let count: Int
    /// How far reading has got.
    public var index: Int
    /// Current container nesting depth (bounded by `JSONCoder.depthLimit == 64`).
    @usableFromInline var depth: Int = 0
    /// Bit `d` is set once container at nesting level `d` has read its first item,
    /// enforcing strict JSON comma placement without allocating a stack.
    @usableFromInline var commaMask: UInt64 = 0

    /// Reads the document in `base`, which is `count` bytes long.
    @inlinable
    public init(base: UnsafePointer<UInt8>, count: Int, at index: Int = 0) {
        self.base = base
        self.count = count
        self.index = index
    }

    /// Reads `type` out of `bytes`, which must be the whole document.
    public static func decode<T: JSONReadable>(_ type: T.Type = T.self,
                                               from bytes: Span<UInt8>) throws -> T {
        try bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else {
                throw JSONError.syntax(offset: 0)
            }
            return try decodeSinglePass(type, from: base, count: buffer.count)
        }
    }

    /// Reads `type` out of bytes lent by the engine in a single strict pass.
    public static func decode<T: JSONReadable>(_ type: T.Type = T.self,
                                               from base: UnsafePointer<UInt8>,
                                               count: Int) throws -> T {
        guard count > 0 else { throw JSONError.syntax(offset: 0) }
        return try decodeSinglePass(type, from: base, count: count)
    }

    /// Single-pass strict decode of a complete JSON document.
    @inline(__always)
    static func decodeSinglePass<T: JSONReadable>(_ type: T.Type = T.self,
                                                  from base: UnsafePointer<UInt8>,
                                                  count: Int) throws -> T {
        var reader = JSONReader(base: base, count: count)
        let value = try T(json: &reader)
        let end = reader.index
        reader.skipSpace()
        guard reader.index == count else { throw JSONError.trailingBytes(offset: end) }
        return value
    }

    // MARK: - Where reading is

    /// The byte reading is at, or nil at the end.
    @inlinable
    public var current: UInt8? { index < count ? base[index] : nil }

    /// Moves past spaces, tabs and newlines.
    @inlinable
    public mutating func skipSpace() {
        while index < count {
            let byte = base[index]
            guard byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D else { return }
            index &+= 1
        }
    }

    @inline(__always)
    @usableFromInline
    static func isValueStart(_ byte: UInt8) -> Bool {
        byte == 0x7B || byte == 0x5B || byte == 0x22 ||
        byte == 0x74 || byte == 0x66 || byte == 0x6E ||
        byte == 0x2D || (byte >= 0x30 && byte <= 0x39)
    }

    /// Moves past one whole value, whatever it is. For a key the type does
    /// not know: unknown members are ignored, as they are through Codable.
    public mutating func skipValue() throws {
        var scanner = JSONScanner(base: base, count: count, at: index)
        try scanner.skipValue(depth: depth)
        index = scanner.index
    }

    /// The error for a value that is not what the type needs.
    @inlinable
    public func mismatch(_ expected: String) -> JSONError {
        .typeMismatch(path: "", expected: expected)
    }

    @usableFromInline
    mutating func take(_ byte: UInt8) -> Bool {
        skipSpace()
        guard index < count, base[index] == byte else { return false }
        index &+= 1
        return true
    }

    // MARK: - Objects

    /// Opens an object, or throws where the value is not one.
    @inlinable
    public mutating func beginObject() throws {
        skipSpace()
        guard depth < JSONCoder.depthLimit else { throw JSONError.depthExceeded(offset: index) }
        guard index < count else { throw JSONError.syntax(offset: index) }
        guard base[index] == 0x7B else {
            if JSONReader.isValueStart(base[index]) { throw mismatch("an object") }
            throw JSONError.syntax(offset: index)
        }
        index &+= 1
        commaMask &= ~(UInt64(1) &<< depth)
        depth &+= 1
    }

    /// The next key of an object, or nil once the object has ended. What
    /// follows a key is read next, or passed over with `skipValue`.
    @inlinable
    public mutating func nextKey() throws -> JSONName? {
        skipSpace()
        guard index < count else { throw JSONError.syntax(offset: index) }
        let bit = UInt64(1) &<< (depth &- 1)
        if base[index] == 0x7D {
            index &+= 1
            depth &-= 1
            return nil
        }
        if (commaMask & bit) != 0 {
            guard base[index] == 0x2C else { throw JSONError.syntax(offset: index) }
            index &+= 1
            skipSpace()
            guard index < count, base[index] == 0x22 else { throw JSONError.syntax(offset: index) }
        } else {
            guard base[index] == 0x22 else { throw JSONError.syntax(offset: index) }
            commaMask |= bit
        }
        let start = index &+ 1
        var end = start
        var escaped = false
        while end < count {
            let b = base[end]
            if b == 0x22 { break }
            if b == 0x5C {
                escaped = true
                end = try skipEscapedKeyString()
                break
            }
            if b < 0x20 { throw JSONError.syntax(offset: end) }
            end &+= 1
        }
        guard end < count else { throw JSONError.syntax(offset: index) }
        index = end &+ 1
        skipSpace()
        guard index < count, base[index] == 0x3A else { throw JSONError.syntax(offset: index) }
        index &+= 1
        return JSONName(base: base + start, count: end &- start, escaped: escaped)
    }

    @usableFromInline
    mutating func skipEscapedKeyString() throws -> Int {
        var scanner = JSONScanner(base: base, count: count, at: index)
        try scanner.skipString()
        return scanner.index &- 1
    }

    // MARK: - Arrays

    /// Opens an array, or throws where the value is not one.
    @inlinable
    public mutating func beginArray() throws {
        skipSpace()
        guard depth < JSONCoder.depthLimit else { throw JSONError.depthExceeded(offset: index) }
        guard index < count else { throw JSONError.syntax(offset: index) }
        guard base[index] == 0x5B else {
            if JSONReader.isValueStart(base[index]) { throw mismatch("an array") }
            throw JSONError.syntax(offset: index)
        }
        index &+= 1
        commaMask &= ~(UInt64(1) &<< depth)
        depth &+= 1
    }

    /// Whether the array has another element, which is then read. Called
    /// before each one, including the first.
    @inlinable
    public mutating func nextElement() throws -> Bool {
        skipSpace()
        guard index < count else { throw JSONError.syntax(offset: index) }
        let bit = UInt64(1) &<< (depth &- 1)
        if base[index] == 0x5D {
            index &+= 1
            depth &-= 1
            return false
        }
        if (commaMask & bit) != 0 {
            guard base[index] == 0x2C else { throw JSONError.syntax(offset: index) }
            index &+= 1
            skipSpace()
            guard index < count, base[index] != 0x5D else { throw JSONError.syntax(offset: index) }
        } else {
            guard base[index] != 0x2C else { throw JSONError.syntax(offset: index) }
            commaMask |= bit
        }
        return true
    }

    // MARK: - Values

    /// Reads a value and names it in whatever goes wrong, so that a body
    /// refused for its shape says which member was wrong.
    @inlinable
    public mutating func read<T: JSONReadable>(_ type: T.Type = T.self,
                                               named name: StaticString) throws -> T {
        do {
            return try T(json: &self)
        } catch let error as JSONError {
            throw error.under(name.description)
        }
    }

    /// The same for an element of an array, named by its place in it.
    @inlinable
    public mutating func read<T: JSONReadable>(_ type: T.Type = T.self,
                                               at position: Int) throws -> T {
        do {
            return try T(json: &self)
        } catch let error as JSONError {
            throw error.under("[\(position)]")
        }
    }

    /// Whether the value is `null`, which is then read.
    @inlinable
    public mutating func takeNull() -> Bool {
        skipSpace()
        guard index &+ 4 <= count,
              base[index] == 0x6E, base[index &+ 1] == 0x75,
              base[index &+ 2] == 0x6C, base[index &+ 3] == 0x6C else { return false }
        index &+= 4
        return true
    }

    /// Reads a string.
    @inlinable
    public mutating func string() throws -> String {
        skipSpace()
        guard index < count else { throw JSONError.syntax(offset: index) }
        guard base[index] == 0x22 else {
            if base[index] == 0x6E, index &+ 4 <= count,
               base[index &+ 1] == 0x75, base[index &+ 2] == 0x6C, base[index &+ 3] == 0x6C {
                throw JSONError.valueNotFound(path: "", expected: "String")
            }
            if JSONReader.isValueStart(base[index]) { throw mismatch("a string") }
            throw JSONError.syntax(offset: index)
        }
        let start = index &+ 1
        var end = start
        while end < count {
            let b = base[end]
            if b >= 0x20 && b != 0x22 && b != 0x5C {
                end &+= 1
                continue
            }
            if b == 0x22 {
                let text = String(decoding: UnsafeBufferPointer(start: base + start,
                                                                count: end &- start), as: UTF8.self)
                index = end &+ 1
                return text
            }
            if b == 0x5C {
                return try stringWithEscapes()
            }
            throw JSONError.syntax(offset: end)
        }
        throw JSONError.syntax(offset: index)
    }

    /// A string with an escape in it, which is undone rather than copied.
    @usableFromInline
    mutating func stringWithEscapes() throws -> String {
        var scanner = JSONScanner(base: base, count: count, at: index)
        try scanner.skipString()
        let text = try JSONValue.text(base, from: index, to: scanner.index)
        index = scanner.index
        return text
    }

    /// Reads a whole number.
    @inlinable
    public mutating func integer<T: FixedWidthInteger>(_ type: T.Type = T.self) throws -> T {
        skipSpace()
        guard index < count else { throw JSONError.syntax(offset: index) }
        var at = index
        let negative = base[at] == 0x2D
        if negative { at &+= 1 }
        var magnitude: UInt64 = 0
        let digitsFrom = at
        var overflowed = false
        while at < count, base[at] >= 0x30, base[at] <= 0x39 {
            let (product, times) = magnitude.multipliedReportingOverflow(by: 10)
            let (sum, plus) = product.addingReportingOverflow(UInt64(base[at] &- 0x30))
            if times || plus { overflowed = true }
            magnitude = sum
            at &+= 1
        }
        let digitCount = at &- digitsFrom
        let leadingZero = digitCount > 1 && base[digitsFrom] == 0x30
        let fraction = at < count && (base[at] == 0x2E || base[at] == 0x65 || base[at] == 0x45)
        if digitCount > 0, !leadingZero, !overflowed, !fraction {
            index = at
            return try narrow(magnitude, negative: negative, to: T.self)
        }
        return try integerTheLongWay(T.self)
    }

    /// A number that the pass above would not take: too long for a UInt64,
    /// leading zero, fraction/exponent, or non-number.
    @usableFromInline
    mutating func integerTheLongWay<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let b = base[index]
        guard b == 0x2D || (b >= 0x30 && b <= 0x39) else {
            if b == 0x6E, index &+ 4 <= count,
               base[index &+ 1] == 0x75, base[index &+ 2] == 0x6C, base[index &+ 3] == 0x6C {
                throw JSONError.valueNotFound(path: "", expected: "\(type)")
            }
            if JSONReader.isValueStart(b) { throw mismatch("\(type)") }
            throw JSONError.syntax(offset: index)
        }
        let start = index
        try skipNumber()
        let (magnitude, negative) = try JSONValue.integer(base, count, at: start, [],
                                                          expected: "\(type)")
        return try narrow(magnitude, negative: negative, to: T.self)
    }

    /// The magnitude and sign just read, as the type that asked for them.
    @inlinable
    func narrow<T: FixedWidthInteger>(_ magnitude: UInt64, negative: Bool,
                                      to type: T.Type) throws -> T {
        if negative {
            guard T.isSigned, magnitude <= UInt64(T.max.magnitude) + 1,
                  let value = T(exactly: Int64(bitPattern: ~magnitude &+ 1)) else {
                throw JSONError.numberOutOfRange(path: "")
            }
            return value
        }
        guard let value = T(exactly: magnitude) else {
            throw JSONError.numberOutOfRange(path: "")
        }
        return value
    }

    /// Reads a number that may have a fraction or an exponent.
    public mutating func double() throws -> Double {
        skipSpace()
        guard index < count else { throw JSONError.syntax(offset: index) }
        let b = base[index]
        guard b == 0x2D || (b >= 0x30 && b <= 0x39) else {
            if b == 0x6E, index &+ 4 <= count,
               base[index &+ 1] == 0x75, base[index &+ 2] == 0x6C, base[index &+ 3] == 0x6C {
                throw JSONError.valueNotFound(path: "", expected: "Double")
            }
            if JSONReader.isValueStart(b) { throw mismatch("Double") }
            throw JSONError.syntax(offset: index)
        }
        var scanner = JSONScanner(base: base, count: count, at: index)
        try scanner.skipNumber()
        let end = scanner.index
        let text = String(decoding: UnsafeBufferPointer(start: base + index, count: end &- index),
                          as: UTF8.self)
        guard let value = Double(text), value.isFinite else {
            throw JSONError.numberOutOfRange(path: "")
        }
        index = end
        return value
    }

    /// Reads true or false.
    @inlinable
    public mutating func boolean() throws -> Bool {
        skipSpace()
        guard index < count else { throw JSONError.syntax(offset: index) }
        switch base[index] {
        case 0x74:
            guard index &+ 4 <= count,
                  base[index &+ 1] == 0x72, base[index &+ 2] == 0x75, base[index &+ 3] == 0x65 else {
                throw JSONError.syntax(offset: index)
            }
            index &+= 4
            return true
        case 0x66:
            guard index &+ 5 <= count,
                  base[index &+ 1] == 0x61, base[index &+ 2] == 0x6C,
                  base[index &+ 3] == 0x73, base[index &+ 4] == 0x65 else {
                throw JSONError.syntax(offset: index)
            }
            index &+= 5
            return false
        case 0x6E:
            guard index &+ 4 <= count,
                  base[index &+ 1] == 0x75, base[index &+ 2] == 0x6C, base[index &+ 3] == 0x6C else {
                throw JSONError.syntax(offset: index)
            }
            throw JSONError.valueNotFound(path: "", expected: "Bool")
        case 0x22, 0x7B, 0x5B, 0x2D, 0x30...0x39:
            throw mismatch("Bool")
        default:
            throw JSONError.syntax(offset: index)
        }
    }

    @usableFromInline
    mutating func skipNumber() throws {
        var scanner = JSONScanner(base: base, count: count, at: index)
        try scanner.skipNumber()
        index = scanner.index
    }
}

// MARK: - What can be read

/// A type that reads itself out of JSON bytes rather than through `Codable`.
///
/// `@JSON` writes the conformance; writing one by hand is the same work, with
/// a `JSONReader`.
public protocol JSONReadable: SendableMetatype {
    /// Reads one value, leaving the reader just past it.
    init(json reader: inout JSONReader) throws
}

extension String: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.string() }
}

extension Bool: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.boolean() }
}

extension Double: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.double() }
}

extension Float: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = Float(try reader.double()) }
}

extension Int: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension Int8: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension Int16: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension Int32: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension Int64: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension UInt: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension UInt8: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension UInt16: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension UInt32: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension UInt64: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws { self = try reader.integer() }
}

extension Optional: JSONReadable where Wrapped: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws {
        self = reader.takeNull() ? .none : .some(try Wrapped(json: &reader))
    }
}

extension Array: JSONReadable where Element: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws {
        try reader.beginArray()
        var elements: [Element] = []
        elements.reserveCapacity(8)
        var position = 0
        while try reader.nextElement() {
            elements.append(try reader.read(Element.self, at: position))
            position += 1
        }
        self = elements
    }
}

extension Dictionary: JSONReadable where Key == String, Value: JSONReadable {
    @inlinable
    public init(json reader: inout JSONReader) throws {
        try reader.beginObject()
        var pairs: [String: Value] = [:]
        while let key = try reader.nextKey() {
            let name = key.spelled
            do {
                pairs[name] = try Value(json: &reader)
            } catch let error as JSONError {
                throw error.under(name)
            }
        }
        self = pairs
    }
}

// MARK: - Naming what went wrong

extension JSONError {
    /// The same trouble, one step further in: a member's name or an index is
    /// put in front of the path the error already carries.
    @usableFromInline
    func under(_ step: String) -> JSONError {
        func join(_ path: String) -> String {
            if path.isEmpty { return step }
            if path.hasPrefix("[") { return step + path }
            return step + "." + path
        }
        switch self {
        case .typeMismatch(let path, let expected):
            return .typeMismatch(path: join(path), expected: expected)
        case .missingKey(let path):
            return .missingKey(path: join(path))
        case .valueNotFound(let path, let expected):
            return .valueNotFound(path: join(path), expected: expected)
        case .numberOutOfRange(let path):
            return .numberOutOfRange(path: join(path))
        case .invalidValue(let path, let reason):
            return .invalidValue(path: join(path), reason: reason)
        case .syntax, .depthExceeded, .trailingBytes:
            return self
        }
    }
}

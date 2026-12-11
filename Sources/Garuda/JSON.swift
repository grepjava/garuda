//===----------------------------------------------------------------------===//
// Garuda's JSON coder: the writer, the errors, and the way in.
//
// `Encodable` and `Decodable` are in the standard library, but `JSONEncoder`
// and `JSONDecoder` are Foundation, which Garuda does not link. So the coder
// is here: `JSONCoder.encode` writes a value's bytes, and `JSONCoder.decode` reads a
// type straight out of the request's bytes, without building a dictionary of
// everything first (JSONDecoding.swift).
//
// The writer streams. Containers are not closed when their encoder goes away,
// which a value type cannot tell us about; instead every write first closes
// whatever is open deeper than the level it writes at, and `finish` closes the
// rest. Nesting is bounded, so neither a hostile document nor a recursive
// value can run the stack out.
//===----------------------------------------------------------------------===//

import VegaWire
import GarudaWire


/// What a document, or a value, could not be.
public enum JSONError: Error, Equatable {
    /// The bytes are not JSON, at this offset.
    case syntax(offset: Int)
    /// More than `JSONCoder.depthLimit` objects and arrays deep.
    case depthExceeded(offset: Int)
    /// A complete value, and then more bytes.
    case trailingBytes(offset: Int)
    /// The value at `path` is not of the type the decoder asked for.
    case typeMismatch(path: String, expected: String)
    /// The object at `path` has no such key.
    case missingKey(path: String)
    /// The value at `path` is null, where one was needed.
    case valueNotFound(path: String, expected: String)
    /// A number that does not fit the type asked for.
    case numberOutOfRange(path: String)
    /// A value that cannot be written as JSON, such as an infinite Double.
    case invalidValue(path: String, reason: String)
}

public enum JSONCoder {
    /// How deeply objects and arrays may nest, reading or writing. Deep
    /// nesting is a cheap way to make a parser recurse until it dies, so it
    /// is bounded rather than trusted.
    public static let depthLimit = 64

    /// The JSON bytes for `value`.
    public static func encode(_ value: some Encodable) throws -> [UInt8] {
        // A type with a writer of its own writes itself. JSONFastPath.swift.
        if let bytes = try JSONFastPath.bytes(value) { return bytes }
        let writer = JSONWriter()
        defer { writer.destroy() }
        try value.encode(to: JSONEncoding(writer: writer, level: -1, key: nil, path: .root))
        return try writer.finish()
    }

    /// The JSON bytes for `value`, appended to `buffer`. For a response that
    /// is written straight into the connection's own buffer.
    static func encode(_ value: some Encodable, into buffer: inout ByteBuffer) throws {
        // A type with a writer of its own writes directly into `buffer`.
        let wroteFast = try withUnsafeMutablePointer(to: &buffer) { ptr in
            try JSONFastPath.write(value, into: ptr)
        }
        if wroteFast { return }
        let writer = JSONWriter()
        defer { writer.destroy() }
        try value.encode(to: JSONEncoding(writer: writer, level: -1, key: nil, path: .root))
        try writer.finish(into: &buffer)
    }

    /// Encodes `value` with `writer`, which is reset first and kept by the
    /// caller for the next document; `body` is lent the bytes.
    static func encode<R>(_ value: some Encodable, with writer: JSONWriter,
                          _ body: (UnsafePointer<UInt8>?, Int) throws -> R) throws -> R {
        if try JSONFastPath.write(value, into: &writer.fast) {
            defer { writer.trim() }
            let count = writer.fast.bufferPtr.pointee.readableBytes
            return try body(count > 0 ? UnsafePointer(writer.fast.bufferPtr.pointee.readPointer) : nil, count)
        }
        writer.reset()
        defer { writer.trim() }
        try value.encode(to: JSONEncoding(writer: writer, level: -1, key: nil, path: .root))
        return try writer.finish(body)
    }
}

// MARK: - The writer

/// Writes JSON into a buffer as the containers above it are used. Shared by
/// every encoder and container of one `encode`, which is why it is a class:
/// the containers are values, and they all write here.
final class JSONWriter {
    enum Kind: UInt8 {
        case object = 0x7B  // {
        case array = 0x5B   // [

        var closing: UInt8 { self == .object ? 0x7D : 0x5D }
    }

    @exclusivity(unchecked) private var buffer = ByteBuffer()
    @exclusivity(unchecked) var fast = JSONOutput()
    @exclusivity(unchecked) private var open: [Kind] = []
    @exclusivity(unchecked) private var wrote: [Bool] = []
    @exclusivity(unchecked) private var failure: JSONError? = nil

    var currentLevel: Int { open.count - 1 }

    func destroy() {
        buffer.destroy()
    }

    func reset() {
        buffer.clear()
        open.removeAll(keepingCapacity: true)
        wrote.removeAll(keepingCapacity: true)
        failure = nil
    }

    func trim() {
        if buffer.allocatedCapacity > 64 * 1024 { buffer.destroy() }
        if fast.allocatedCapacity > 64 * 1024 { fast = JSONOutput() }
    }

    func finish<R>(_ body: (UnsafePointer<UInt8>?, Int) throws -> R) throws -> R {
        try close()
        let count = buffer.readableBytes
        return try body(count > 0 ? UnsafePointer(buffer.readPointer) : nil, count)
    }

    @discardableResult
    func begin(_ kind: Kind, level: Int, key: String?) -> Int {
        guard open.count < JSONCoder.depthLimit else {
            record(.depthExceeded(offset: buffer.readableBytes))
            return level
        }
        prepare(level: level, key: key)
        buffer.reserve(1)
        buffer.writeByte(kind.rawValue)
        open.append(kind)
        wrote.append(false)
        return open.count - 1
    }

    func writeNull(level: Int, key: String?) {
        prepare(level: level, key: key)
        buffer.write("null")
    }

    func write(_ value: Bool, level: Int, key: String?) {
        prepare(level: level, key: key)
        if value { buffer.write("true") } else { buffer.write("false") }
    }

    func write(_ value: Int64, level: Int, key: String?) {
        prepare(level: level, key: key)
        writeInteger(value)
    }

    func write(_ value: UInt64, level: Int, key: String?) {
        prepare(level: level, key: key)
        writeUnsigned(value, negative: false)
    }

    func write(_ value: Double, level: Int, key: String?, path: @autoclosure () -> String) {
        guard value.isFinite else {
            record(.invalidValue(path: path(),
                                 reason: value.isNaN ? "NaN is not a JSON number"
                                                     : "infinity is not a JSON number"))
            return
        }
        prepare(level: level, key: key)
        var text = String(value)
        text.withUTF8 { buffer.write($0.baseAddress!, $0.count) }
    }

    func write(_ value: String, level: Int, key: String?) {
        prepare(level: level, key: key)
        writeString(value)
    }

    func finish() throws -> [UInt8] {
        try close()
        guard buffer.readableBytes > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: buffer.readPointer, count: buffer.readableBytes))
    }

    func finish(into out: inout ByteBuffer) throws {
        try close()
        guard buffer.readableBytes > 0 else { return }
        out.write(buffer.readPointer, buffer.readableBytes)
    }

    var isEmpty: Bool { buffer.readableBytes == 0 }

    func record(_ error: JSONError) {
        if failure == nil { failure = error }
    }

    private func close() throws {
        if let failure { throw failure }
        while !open.isEmpty { closeLast() }
    }

    private func closeLast() {
        let kind = open.removeLast()
        wrote.removeLast()
        buffer.reserve(1)
        buffer.writeByte(kind.closing)
    }

    private func prepare(level: Int, key: String?) {
        while open.count > level + 1 { closeLast() }
        if level >= 0 && level < wrote.count {
            buffer.reserve(1)
            if wrote[level] { buffer.writeByte(cComma) }
            wrote[level] = true
        }
        if let key {
            writeString(key)
            buffer.reserve(1)
            buffer.writeByte(cColon)
        }
    }

    private func writeInteger(_ value: Int64) {
        if value < 0 {
            writeUnsigned(UInt64(bitPattern: value).twosComplementMagnitude, negative: true)
        } else {
            writeUnsigned(UInt64(value), negative: false)
        }
    }

    private func writeUnsigned(_ value: UInt64, negative: Bool) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 21) { digits in
            var start = 21
            var v = value
            repeat {
                start -= 1
                digits[start] = UInt8(48 &+ (v % 10))
                v /= 10
            } while v > 0
            if negative {
                start -= 1
                digits[start] = cDash
            }
            buffer.write(digits.baseAddress! + start, 21 - start)
        }
    }

    private func writeString(_ value: String) {
        var value = value
        value.withUTF8 { bytes in
            buffer.reserve(bytes.count + 2)
            buffer.writeByte(0x22)
            if !bytes.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C }) {
                if let base = bytes.baseAddress { buffer.write(base, bytes.count) }
                buffer.reserve(1)
                buffer.writeByte(0x22)
                return
            }
            for byte in bytes {
                switch byte {
                case 0x22: buffer.write("\\\"")
                case 0x5C: buffer.write("\\\\")
                case 0x08: buffer.write("\\b")
                case 0x0C: buffer.write("\\f")
                case 0x0A: buffer.write("\\n")
                case 0x0D: buffer.write("\\r")
                case 0x09: buffer.write("\\t")
                case 0x00..<0x20:
                    buffer.write("\\u00")
                    buffer.reserve(2)
                    buffer.writeByte(hexDigit(byte >> 4))
                    buffer.writeByte(hexDigit(byte & 0xF))
                default:
                    buffer.reserve(1)
                    buffer.writeByte(byte)
                }
            }
            buffer.reserve(1)
            buffer.writeByte(0x22)
        }
    }

    private func hexDigit(_ value: UInt8) -> UInt8 {
        value < 10 ? 48 &+ value : 87 &+ value
    }
}

extension UInt64 {
    fileprivate var twosComplementMagnitude: UInt64 { ~self &+ 1 }
}

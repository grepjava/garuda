//===----------------------------------------------------------------------===//
// Writing JSON without Codable.
//
// The other half of JSONReading.swift. A type that conforms to
// `JSONWritable` appends its own bytes rather than going through an encoder,
// a container and a path for every member.
//
// `JSONOutput` writes directly into a `ByteBuffer` pointer: on the response
// hot path it borrows `Exchange.responseBody` directly (zero extra allocation
// and zero intermediate copy), and when constructed standalone it owns a
// `ByteBuffer` whose storage is freed automatically on deinit.
//===----------------------------------------------------------------------===//

import VegaWire
import GarudaWire

/// Heap owner for a standalone `JSONOutput`'s `ByteBuffer`, freeing the buffer
/// automatically when the `JSONOutput` goes out of scope.
final class JSONBufferStorage {
    let pointer: UnsafeMutablePointer<ByteBuffer>

    init(capacity: Int) {
        pointer = .allocate(capacity: 1)
        var buf = ByteBuffer()
        if capacity > 0 { buf.reserve(capacity) }
        pointer.initialize(to: buf)
    }

    deinit {
        pointer.pointee.destroy()
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }
}

/// The bytes of a document being written.
public struct JSONOutput {
    /// Keeps standalone storage alive; `nil` when borrowing an external `ByteBuffer`.
    private var owned: JSONBufferStorage?
    /// Target `ByteBuffer` written to with zero indirection branches.
    @usableFromInline var bufferPtr: UnsafeMutablePointer<ByteBuffer>
    /// The first thing found that cannot be written, if anything was. The
    /// document is refused rather than sent, as through Codable.
    public private(set) var problem: JSONError?
    /// The member being written, to name in that problem. A macro writes a
    /// key before each member, so this is the member's name without anyone
    /// keeping a path.
    @usableFromInline var lastKey: StaticString?

    /// What has been written so far.
    public var bytes: [UInt8] {
        let count = bufferPtr.pointee.readableBytes
        guard count > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: bufferPtr.pointee.readPointer, count: count))
    }

    /// Starts an empty document, with room for `capacity` bytes.
    public init(capacity: Int = 256) {
        let storage = JSONBufferStorage(capacity: capacity)
        self.owned = storage
        self.bufferPtr = storage.pointer
    }

    /// Writes directly into an existing caller-owned `ByteBuffer` without
    /// allocating or copying.
    @usableFromInline
    init(borrowing buffer: UnsafeMutablePointer<ByteBuffer>) {
        self.owned = nil
        self.bufferPtr = buffer
    }

    /// Empties it, keeping the room it has already taken.
    public mutating func reset() {
        bufferPtr.pointee.clear()
        problem = nil
        lastKey = nil
    }

    @usableFromInline
    var allocatedCapacity: Int { bufferPtr.pointee.allocatedCapacity }

    /// Records something that cannot be written. The first one is kept: it
    /// is the one that explains the rest.
    public mutating func note(_ error: JSONError) {
        if problem == nil { problem = error }
    }

    // MARK: - Shape

    /// `{`
    @inlinable
    public mutating func beginObject() {
        bufferPtr.pointee.reserve(1)
        bufferPtr.pointee.writeByte(0x7B)
    }

    /// `}`
    @inlinable
    public mutating func endObject() {
        bufferPtr.pointee.reserve(1)
        bufferPtr.pointee.writeByte(0x7D)
    }

    /// `[`
    @inlinable
    public mutating func beginArray() {
        bufferPtr.pointee.reserve(1)
        bufferPtr.pointee.writeByte(0x5B)
    }

    /// `]`
    @inlinable
    public mutating func endArray() {
        bufferPtr.pointee.reserve(1)
        bufferPtr.pointee.writeByte(0x5D)
    }

    /// `,`
    @inlinable
    public mutating func comma() {
        bufferPtr.pointee.reserve(1)
        bufferPtr.pointee.writeByte(0x2C)
    }

    /// `:`, for a key that was written as a string rather than a literal.
    @inlinable
    public mutating func colon() {
        bufferPtr.pointee.reserve(1)
        bufferPtr.pointee.writeByte(0x3A)
    }

    /// The comma before the next element of an array, where one is due.
    /// Called before each element, including the first.
    @inlinable
    public mutating func element() { separate() }

    @inline(__always)
    @usableFromInline
    var needsComma: Bool {
        let count = bufferPtr.pointee.readableBytes
        guard count > 0 else { return false }
        let last = bufferPtr.pointee.readPointer[count &- 1]
        return last != 0x7B && last != 0x5B
    }

    /// A comma, unless what was written last was an opening brace or
    /// bracket, or nothing at all.
    @inline(__always)
    @usableFromInline
    mutating func separate() {
        guard needsComma else { return }
        bufferPtr.pointee.reserve(1)
        bufferPtr.pointee.writeByte(0x2C)
    }

    /// A member's name and the colon after it, with the comma before it
    /// where one is due.
    @inlinable
    public mutating func key(_ name: StaticString) {
        lastKey = name
        let n = name.utf8CodeUnitCount
        let needComma = needsComma
        let total = n &+ (needComma ? 4 : 3)
        bufferPtr.pointee.reserve(total)
        var p = bufferPtr.pointee.writePointer
        if needComma {
            p.pointee = 0x2C
            p += 1
        }
        p.pointee = 0x22
        p += 1
        if n > 0 {
            p.initialize(from: name.utf8Start, count: n)
            p += n
        }
        p[0] = 0x22
        p[1] = 0x3A
        bufferPtr.pointee.advanceWriter(total)
    }

    // MARK: - Values

    /// `null`
    @inlinable
    public mutating func writeNull() {
        append("null")
    }

    /// `true` or `false`
    @inlinable
    public mutating func write(_ value: Bool) {
        append(value ? "true" : "false")
    }

    /// The bytes of a literal, which the compiler has already laid out.
    @inlinable
    public mutating func append(_ word: StaticString) {
        bufferPtr.pointee.write(word.utf8Start, word.utf8CodeUnitCount)
    }

    /// A whole number, written straight into the buffer rather than through
    /// a `String`. Inlinable down to a non-generic writer, so `@JSON` code in
    /// another module does not run it generically.
    @inlinable
    public mutating func write<T: FixedWidthInteger>(_ value: T) {
        if T.bitWidth <= 64 {
            writeInteger(UInt64(truncatingIfNeeded: value.magnitude), negative: value < 0)
        } else {
            writeWide(value)
        }
    }

    @usableFromInline
    mutating func writeInteger(_ magnitude: UInt64, negative: Bool) {
        if magnitude == 0 {
            bufferPtr.pointee.reserve(1)
            bufferPtr.pointee.writeByte(0x30)
            return
        }
        var buf: (UInt64, UInt64, UInt64) = (0, 0, 0)
        withUnsafeMutableBytes(of: &buf) { raw in
            let d = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var pos = 24
            var rest = magnitude
            while rest > 0 {
                pos &-= 1
                d[pos] = 0x30 &+ UInt8(truncatingIfNeeded: rest % 10)
                rest /= 10
            }
            if negative {
                pos &-= 1
                d[pos] = 0x2D
            }
            let count = 24 &- pos
            bufferPtr.pointee.write(d + pos, count)
        }
    }

    /// A whole number wider than 64 bits.
    @usableFromInline
    mutating func writeWide<T: FixedWidthInteger>(_ value: T) {
        if value == 0 {
            bufferPtr.pointee.reserve(1)
            bufferPtr.pointee.writeByte(0x30)
            return
        }
        bufferPtr.pointee.reserve(49)
        if value < 0 { bufferPtr.pointee.writeByte(0x2D) }
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 48) { digits in
            var written = 0
            var magnitude = value.magnitude
            while magnitude > 0 {
                digits[written] = 0x30 &+ UInt8(truncatingIfNeeded: magnitude % 10)
                magnitude /= 10
                written &+= 1
            }
            let p = bufferPtr.pointee.writePointer
            var i = written &- 1
            var out = 0
            while i >= 0 {
                p[out] = digits[i]
                i &-= 1
                out &+= 1
            }
            bufferPtr.pointee.advanceWriter(written)
        }
    }

    /// A number that may have a fraction. An infinity or a NaN is not a JSON
    /// number: it is remembered as a problem and the document is refused,
    /// which is what the Codable path does too.
    public mutating func write(_ value: Double) {
        guard value.isFinite else {
            note(.invalidValue(path: lastKey.map(String.init(describing:)) ?? "",
                               reason: value.isNaN ? "NaN is not a JSON number"
                                                   : "infinity is not a JSON number"))
            writeNull()
            return
        }
        var text = String(value)
        text.withUTF8 { utf8 in
            bufferPtr.pointee.write(utf8.baseAddress!, utf8.count)
        }
    }

    /// The same for a `Float`.
    public mutating func write(_ value: Float) {
        write(Double(value))
    }

    /// A string, quoted, with whatever needs escaping escaped.
    public mutating func write(_ value: String) {
        var text = value
        text.withUTF8 { utf8 in
            let count = utf8.count
            var i = 0
            while i < count {
                let byte = utf8[i]
                if byte >= 0x20 && byte != 0x22 && byte != 0x5C {
                    i &+= 1
                    continue
                }
                break
            }
            if i == count {
                bufferPtr.pointee.reserve(count &+ 2)
                let p = bufferPtr.pointee.writePointer
                p[0] = 0x22
                if count > 0 { (p + 1).initialize(from: utf8.baseAddress!, count: count) }
                p[count &+ 1] = 0x22
                bufferPtr.pointee.advanceWriter(count &+ 2)
                return
            }
            bufferPtr.pointee.reserve(count &+ 8)
            bufferPtr.pointee.writeByte(0x22)
            var start = 0
            while i < count {
                let byte = utf8[i]
                if byte >= 0x20 && byte != 0x22 && byte != 0x5C {
                    i &+= 1
                    continue
                }
                if i > start {
                    bufferPtr.pointee.write(utf8.baseAddress! + start, i &- start)
                }
                appendEscape(byte)
                i &+= 1
                start = i
            }
            if i > start {
                bufferPtr.pointee.write(utf8.baseAddress! + start, i &- start)
            }
            bufferPtr.pointee.reserve(1)
            bufferPtr.pointee.writeByte(0x22)
        }
    }

    private mutating func appendEscape(_ byte: UInt8) {
        switch byte {
        case 0x22: append(#"\""#)
        case 0x5C: append(#"\\"#)
        case 0x08: append(#"\b"#)
        case 0x0C: append(#"\f"#)
        case 0x0A: append(#"\n"#)
        case 0x0D: append(#"\r"#)
        case 0x09: append(#"\t"#)
        default:
            let hex: StaticString = "0123456789abcdef"
            bufferPtr.pointee.reserve(6)
            let p = bufferPtr.pointee.writePointer
            p[0] = 0x5C
            p[1] = 0x75
            p[2] = 0x30
            p[3] = 0x30
            p[4] = hex.utf8Start[Int(byte >> 4)]
            p[5] = hex.utf8Start[Int(byte & 0x0F)]
            bufferPtr.pointee.advanceWriter(6)
        }
    }
}

// MARK: - What can be written

/// A type that writes itself as JSON rather than through `Codable`.
///
/// `@JSON` writes the conformance; writing one by hand is the same work, with
/// a `JSONOutput`.
public protocol JSONWritable: SendableMetatype {
    /// Appends this value's JSON to `output`.
    func write(json output: inout JSONOutput)
}

extension JSONOutput {
    /// Writes a value that writes itself.
    @inlinable
    public mutating func write(_ value: some JSONWritable) {
        value.write(json: &self)
    }
}

extension Optional: JSONWritable where Wrapped: JSONWritable {
    public func write(json output: inout JSONOutput) {
        switch self {
        case .none: output.writeNull()
        case .some(let value): value.write(json: &output)
        }
    }
}

extension Array: JSONWritable where Element: JSONWritable {
    public func write(json output: inout JSONOutput) {
        output.beginArray()
        for value in self {
            output.element()
            value.write(json: &output)
        }
        output.endArray()
    }
}

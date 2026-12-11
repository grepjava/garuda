//===----------------------------------------------------------------------===//
// Finding a type's own JSON code, and using it.
//
// Nothing at a call site chooses between the two paths. `Body<Order>` and
// `JSON(receipt)` are written the same whether `Order` has a reader of its
// own or not; the coder asks, once per type, and takes whichever path the
// type has.
//===----------------------------------------------------------------------===//

import VegaWire

enum JSONFastPath {
    /// The reader a type has, or none, by type.
    private static let readers = TypeTable<any JSONReadable.Type> { $0 as? any JSONReadable.Type }
    /// The writer a type has, or none: its conformance, so writing calls
    /// through it without casting the value.
    private static let writers = TypeTable<any JSONWritable.Type> { $0 as? any JSONWritable.Type }

    /// The type's own reader, or nil where it has none.
    static func reader(for type: Any.Type) -> (any JSONReadable.Type)? {
        readers.value(for: type)
    }

    /// The type's own writer, or nil where it has none.
    static func writer(for type: Any.Type) -> (any JSONWritable.Type)? {
        writers.value(for: type)
    }

    /// The bytes `value` writes for itself, or nil for Codable to write it.
    static func bytes(_ value: some Any) throws -> [UInt8]? {
        var output = JSONOutput()
        return try write(value, into: &output) ? output.bytes : nil
    }

    /// Reads `T` with its own reader (single-pass), or returns nil for Codable to read it.
    static func read<T>(_ type: T.Type, from base: UnsafePointer<UInt8>, count: Int) throws -> T? {
        guard let reader = reader(for: T.self) else { return nil }
        return try read(T.self, using: reader, from: base, count: count)
    }

    /// Reads `T` using a pre-resolved reader conformance (zero `TypeTable` lookup).
    @inline(__always)
    static func read<T>(_ type: T.Type, using reader: any JSONReadable.Type,
                        from base: UnsafePointer<UInt8>, count: Int) throws -> T {
        try withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { slot in
            try reader.decodeJSON(from: base, count: count, into: UnsafeMutableRawPointer(slot.baseAddress!))
            return slot.baseAddress!.move()
        }
    }

    /// Writes `value` into `output` with its own writer, or answers false
    /// for Codable to write it.
    static func write<T>(_ value: T, into output: inout JSONOutput) throws -> Bool {
        guard let writer = writers.value(for: T.self) else { return false }
        try write(value, using: writer, into: &output)
        return true
    }

    /// Writes `value` directly into a `ByteBuffer` using its own writer,
    /// returning false if the type has no `JSONWritable` conformance.
    static func write<T>(_ value: T, into buffer: UnsafeMutablePointer<ByteBuffer>) throws -> Bool {
        guard let writer = writers.value(for: T.self) else { return false }
        try write(value, using: writer, into: buffer)
        return true
    }

    /// Writes `value` directly into a `ByteBuffer` using a pre-resolved writer
    /// conformance (zero `TypeTable` lookup, zero intermediate copy).
    @inline(__always)
    static func write<T>(_ value: T, using writer: any JSONWritable.Type,
                         into buffer: UnsafeMutablePointer<ByteBuffer>) throws {
        var output = JSONOutput(borrowing: buffer)
        let savedOffset = buffer.pointee.writerOffset
        withUnsafePointer(to: value) { writer.writeJSON(at: UnsafeRawPointer($0), into: &output) }
        if let problem = output.problem {
            buffer.pointee.truncate(to: savedOffset)
            throw problem
        }
    }

    /// Writes `value` into `output` using a pre-resolved writer conformance.
    @inline(__always)
    static func write<T>(_ value: T, using writer: any JSONWritable.Type,
                         into output: inout JSONOutput) throws {
        output.reset()
        withUnsafePointer(to: value) { writer.writeJSON(at: UnsafeRawPointer($0), into: &output) }
        if let problem = output.problem { throw problem }
    }
}

extension JSONWritable {
    fileprivate static func writeJSON(at p: UnsafeRawPointer, into output: inout JSONOutput) {
        p.assumingMemoryBound(to: Self.self).pointee.write(json: &output)
    }
}

extension JSONReadable {
    fileprivate static func decodeJSON(from base: UnsafePointer<UInt8>,
                                       count: Int, into destination: UnsafeMutableRawPointer) throws {
        destination.assumingMemoryBound(to: Self.self).initialize(
            to: try JSONReader.decodeSinglePass(Self.self, from: base, count: count))
    }
}

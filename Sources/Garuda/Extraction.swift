//===----------------------------------------------------------------------===//
// Typed extraction: what a handler asks for, taken from the request.
//
// A typed handler declares its inputs and gets them already decoded:
//
//     app.get("/user/:id") { (id: Path<Int>) in JSON(user(id.value)) }
//
// Extractors run in the connection's task before the handler is called,
// straight from the request's own bytes. Synchronous extractors pre-resolve
// their fast paths once at route registration time (`PreparedRequestExtractor`)
// so per-request extraction avoids async witness hops and metadata lookups.
//===----------------------------------------------------------------------===//

import GarudaWire

/// Something a handler can ask for by declaring it as a parameter.
///
/// Extraction may await -- a session read from a store, a body still
/// arriving -- and one that does not costs nothing for being able to.
public protocol RequestExtractor: SendableMetatype {
    /// Takes this value from the request. `parameter` is the index of the next
    /// path parameter not yet claimed; an extractor that reads one advances it.
    static func extract(from request: borrowing Request, parameter: inout Int) async throws -> Self
}

/// Internal fast path for extractors that run synchronously without suspending
/// and may pre-compute per-route dispatch state (slot caches, JSON readers,
/// validation checks) once when the route is registered.
@usableFromInline
protocol PreparedRequestExtractor: RequestExtractor {
    static func prepareSyncExtractor() -> (@Sendable (borrowing Request, inout Int, UnsafeMutableRawPointer) throws -> Void)?
}

/// Resolves a synchronous extractor closure for `E` once at route registration
/// time, or returns `nil` for extractors that may suspend.
@usableFromInline
func prepareSyncExtractor<E: RequestExtractor>(
    _ type: E.Type
) -> (@Sendable (borrowing Request, inout Int) throws -> E)? {
    func open<P: PreparedRequestExtractor>(_ p: P.Type) -> (@Sendable (borrowing Request, inout Int) throws -> E)? {
        guard let fn = p.prepareSyncExtractor() else { return nil }
        return { request, parameter in
            try withUnsafeTemporaryAllocation(of: E.self, capacity: 1) { slot in
                try fn(request, &parameter, UnsafeMutableRawPointer(slot.baseAddress!))
                return slot.baseAddress!.move()
            }
        }
    }
    guard let p = E.self as? any PreparedRequestExtractor.Type else { return nil }
    return open(p)
}

/// An extractor that claims a path parameter, so that a handler asking for
/// more of them than its pattern declares is found before the server starts
/// rather than by the request that asks (Application.swift, `problems()`).
protocol PathClaiming {}

/// A path parameter, in the order the pattern declares it: the first `Path` in
/// a handler's parameters takes `:id` in `/user/:id`, the second the next one.
/// Percent-escapes are undone before the value is made.
public struct Path<Value: LosslessStringConvertible>: RequestExtractor {
    public var value: Value

    @inlinable
    public init(_ value: Value) {
        self.value = value
    }

    @inlinable
    public static func extract(from request: borrowing Request,
                               parameter: inout Int) async throws -> Self {
        try extractSync(from: request, parameter: &parameter)
    }

    @inlinable
    static func extractSync(from request: borrowing Request,
                            parameter: inout Int) throws -> Self {
        let index = parameter
        parameter &+= 1
        guard index < request.parameterCount else {
            throw HTTPError(.internalServerError,
                            "the route has no path parameter \(index)")
        }
        return try Path(extractPathValue(Value.self, from: request, index: index))
    }
}

extension Path: PreparedRequestExtractor {
    @usableFromInline
    static func prepareSyncExtractor() -> (@Sendable (borrowing Request, inout Int, UnsafeMutableRawPointer) throws -> Void)? {
        @Sendable func run(_ request: borrowing Request, _ parameter: inout Int, _ out: UnsafeMutableRawPointer) throws {
            out.assumingMemoryBound(to: Path<Value>.self).initialize(
                to: try Path<Value>.extractSync(from: request, parameter: &parameter))
        }
        return run
    }
}

@usableFromInline
func extractPathValue<Value: LosslessStringConvertible>(
    _ type: Value.Type, from request: borrowing Request, index: Int
) throws -> Value {
    let span = request.parameterBytes(index)
    let escaped = request.exchange.pointee.head.flags.contains(.escapedPath)
    // Fast path for unescaped common types without String allocation / '%' scan.
    if !escaped {
        if Value.self == String.self {
            return unsafeBitCast(span.string, to: Value.self)
        }
        if Value.self == Int.self, let n = parseSignedPathInt(span) {
            return unsafeBitCast(n, to: Value.self)
        }
        if Value.self == Int32.self, let n = parseSignedPathInt(span), let v = Int32(exactly: n) {
            return unsafeBitCast(v, to: Value.self)
        }
        if Value.self == Int64.self, let n = parseSignedPathInt(span) {
            return unsafeBitCast(Int64(n), to: Value.self)
        }
    }
    let text = escaped ? percentDecoded(span.string) : span.string
    guard let value = Value(text) else {
        throw ExtractionError.pathNotConvertible(index: index, value: text,
                                                 expected: "\(Value.self)")
    }
    return value
}

@inline(__always)
private func parseSignedPathInt(_ span: ByteSpan) -> Int? {
    let count = span.count
    guard count > 0 else { return nil }
    var i = 0
    var negative = false
    if span.base[0] == 0x2D { // '-'
        negative = true
        i = 1
        if count == 1 { return nil }
    } else if span.base[0] == 0x2B { // '+'
        i = 1
        if count == 1 { return nil }
    }
    var acc: UInt64 = 0
    while i < count {
        let d = span.base[i] &- 0x30
        guard d <= 9 else { return nil }
        let (m, ov1) = acc.multipliedReportingOverflow(by: 10)
        let (s, ov2) = m.addingReportingOverflow(UInt64(d))
        if ov1 || ov2 { return nil }
        acc = s
        i &+= 1
    }
    if negative {
        if acc == UInt64(Int.max) &+ 1 { return Int.min }
        guard acc <= UInt64(Int.max) else { return nil }
        return -Int(acc)
    }
    guard acc <= UInt64(Int.max) else { return nil }
    return Int(acc)
}

/// The query string, decoded into a type: `?q=swift&page=3&tag=a&tag=b` fills
/// `q`, `page` and a `tag` array. A name that is absent is nil where the type
/// allows it, and missing where it does not.
public struct Query<Value: Decodable>: RequestExtractor {
    public var value: Value

    @inlinable
    public init(_ value: Value) {
        self.value = value
    }

    public static func extract(from request: borrowing Request,
                               parameter: inout Int) async throws -> Self {
        try extractSync(from: request, needsValidation: true)
    }

    @usableFromInline
    static func extractSync(from request: borrowing Request, needsValidation: Bool) throws -> Self {
        let items = request.withQuery { query in
            query.withUnsafeBufferPointer { bytes -> [(name: String, value: String)] in
                guard let base = bytes.baseAddress, bytes.count > 0 else { return [] }
                return QueryString.items(base, bytes.count)
            }
        }
        let value = try Value(from: QueryDecoding(items: items))
        if needsValidation { try Validation.check(value) }
        return Query(value)
    }
}

extension Query: PreparedRequestExtractor {
    @usableFromInline
    static func prepareSyncExtractor() -> (@Sendable (borrowing Request, inout Int, UnsafeMutableRawPointer) throws -> Void)? {
        let needsValidation = Validation.needsCheck(Value.self)
        return { request, _, out in
            out.assumingMemoryBound(to: Query<Value>.self).initialize(
                to: try Query<Value>.extractSync(from: request, needsValidation: needsValidation))
        }
    }
}

/// The request body, decoded from JSON.
public struct Body<Value: Decodable>: RequestExtractor {
    public var value: Value

    @inlinable
    public init(_ value: Value) {
        self.value = value
    }

    public static func extract(from request: borrowing Request,
                               parameter: inout Int) async throws -> Self {
        try request.withBody { bytes in
            guard bytes.count > 0 else { throw ExtractionError.noBody }
            let value = try JSONCoder.decode(Value.self, from: bytes)
            try Validation.check(value)
            return Body(value)
        }
    }
}

extension Body: PreparedRequestExtractor {
    @usableFromInline
    static func prepareSyncExtractor() -> (@Sendable (borrowing Request, inout Int, UnsafeMutableRawPointer) throws -> Void)? {
        let fastReader = JSONFastPath.reader(for: Value.self)
        let needsValidation = Validation.needsCheck(Value.self)
        return { request, _, out in
            let body: Body<Value> = try request.withBody { bytes in
                guard bytes.count > 0 else { throw ExtractionError.noBody }
                let value = try JSONCoder.decodePrepared(Value.self, fastReader: fastReader, from: bytes)
                if needsValidation { try Validation.check(value) }
                return Body(value)
            }
            out.assumingMemoryBound(to: Body<Value>.self).initialize(to: body)
        }
    }
}

/// What extraction itself can find wrong. A body or query that will not decode
/// throws `JSONError` or `QueryError` instead, which say which key is at fault.
public enum ExtractionError: Error, Equatable {
    /// A path parameter that is not the type the handler asked for.
    case pathNotConvertible(index: Int, value: String, expected: String)
    /// A body was needed and the request has none.
    case noBody
}

extension ExtractionError: ResponseError {
    public var status: HTTPStatus { .badRequest }

    public var reason: String? {
        switch self {
        case .pathNotConvertible(let index, let value, let expected):
            return "the path parameter at \(index) is \"\(value)\", which is not \(expected)"
        case .noBody:
            return "the request has no body"
        }
    }
}

/// `%XX` undone. A path keeps `+` as it is: only a query string means a space
/// by it.
func percentDecoded(_ text: String) -> String {
    guard text.utf8.contains(cPercent) else { return text }
    var out: [UInt8] = []
    out.reserveCapacity(text.utf8.count)
    let bytes = Array(text.utf8)
    var i = 0
    while i < bytes.count {
        if bytes[i] == cPercent, i + 2 < bytes.count {
            let high = hexValue(bytes[i + 1])
            let low = hexValue(bytes[i + 2])
            if high >= 0 && low >= 0 {
                out.append(UInt8(high << 4 | low))
                i += 3
                continue
            }
        }
        out.append(bytes[i])
        i += 1
    }
    return String(decoding: out, as: UTF8.self)
}

extension Path: PathClaiming {}

/// An extractor that may refuse, made optional: nil where it would have
/// refused, so the handler decides what a missing value means. A path
/// parameter it would have claimed is left for the next `Path`.
extension Optional: RequestExtractor where Wrapped: RequestExtractor {
    public static func extract(from request: borrowing Request, parameter: inout Int) async throws -> Wrapped? {
        let start = parameter
        do {
            return try await Wrapped.extract(from: request, parameter: &parameter)
        } catch {
            parameter = start
            return nil
        }
    }
}

extension Optional: PreparedRequestExtractor where Wrapped: RequestExtractor {
    @usableFromInline
    static func prepareSyncExtractor() -> (@Sendable (borrowing Request, inout Int, UnsafeMutableRawPointer) throws -> Void)? {
        guard let inner = Garuda.prepareSyncExtractor(Wrapped.self) else { return nil }
        return { request, parameter, out in
            let start = parameter
            let result: Wrapped?
            do {
                result = try inner(request, &parameter)
            } catch {
                parameter = start
                result = nil
            }
            out.assumingMemoryBound(to: Wrapped?.self).initialize(to: result)
        }
    }
}

/// An extractor that may refuse, with why: the error it would have answered
/// with, for the handler to look at.
extension Result: RequestExtractor where Success: RequestExtractor, Failure == any Error {
    public static func extract(from request: borrowing Request, parameter: inout Int) async throws -> Result {
        let start = parameter
        do {
            return .success(try await Success.extract(from: request, parameter: &parameter))
        } catch {
            parameter = start
            return .failure(error)
        }
    }
}

extension Result: PreparedRequestExtractor where Success: RequestExtractor, Failure == any Error {
    @usableFromInline
    static func prepareSyncExtractor() -> (@Sendable (borrowing Request, inout Int, UnsafeMutableRawPointer) throws -> Void)? {
        guard let inner = Garuda.prepareSyncExtractor(Success.self) else { return nil }
        return { request, parameter, out in
            let start = parameter
            let result: Result<Success, any Error>
            do {
                result = .success(try inner(request, &parameter))
            } catch {
                parameter = start
                result = .failure(error)
            }
            out.assumingMemoryBound(to: Result<Success, any Error>.self).initialize(to: result)
        }
    }
}

extension Path: Sendable where Value: Sendable {}
extension Query: Sendable where Value: Sendable {}
extension Body: Sendable where Value: Sendable {}

extension String {
    public func trimmingWhitespace() -> String {
        let scalars = unicodeScalars
        guard let start = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let end = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return "" }
        return String(scalars[start...end])
    }
}

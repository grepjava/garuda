//===----------------------------------------------------------------------===//
// What a typed handler may return.
//
// A handler that takes extractors returns a value rather than writing a
// response: `JSON(user)`, `HTML(page)`, a `String`, a status, a redirect. The
// connection writes it through the same response as everything else, so the
// framing, the server's headers and the content length are unchanged.
//
// `nil` is a 404: a handler whose answer is optional is saying "if there is
// one", and the absence is the ordinary not-found rather than a crash.
//===----------------------------------------------------------------------===//

/// A value that can be the whole response.
public protocol ResponseConvertible: SendableMetatype {
    func write(to response: borrowing Response) throws
}

/// Internal fast path for response types that can pre-resolve metadata (such as
/// `JSONFastPath.writer`) once at route registration time.
@usableFromInline
protocol PreparedResponseConvertible: ResponseConvertible {
    static func prepareWriter() -> (@Sendable (UnsafeRawPointer, borrowing Response) throws -> Void)?
}

/// Resolves a pre-bound writer for `R` once at route registration time.
@usableFromInline
func prepareResponseWriter<R: ResponseConvertible>(
    _ type: R.Type
) -> (@Sendable (R, borrowing Response) throws -> Void)? {
    func open<P: PreparedResponseConvertible>(_ p: P.Type) -> (@Sendable (R, borrowing Response) throws -> Void)? {
        guard let fn = p.prepareWriter() else { return nil }
        return { value, response in
            try withUnsafePointer(to: value) { ptr in
                try fn(UnsafeRawPointer(ptr), response)
            }
        }
    }
    guard let p = R.self as? any PreparedResponseConvertible.Type else { return nil }
    return open(p)
}

/// A value sent as JSON.
public struct JSON<Value: Encodable>: ResponseConvertible {
    public var value: Value
    public var status: HTTPStatus?

    public init(_ value: Value, status: HTTPStatus? = nil) {
        self.value = value
        self.status = status
    }

    public func write(to response: borrowing Response) throws {
        try response.send(status: status, json: value)
    }
}

extension JSON: PreparedResponseConvertible {
    @usableFromInline
    static func prepareWriter() -> (@Sendable (UnsafeRawPointer, borrowing Response) throws -> Void)? {
        let fastWriter = JSONFastPath.writer(for: Value.self)
        return { ptr, response in
            let v = ptr.assumingMemoryBound(to: JSON<Value>.self).pointee
            try response.sendPreparedJSON(status: v.status, value: v.value, fastWriter: fastWriter)
        }
    }
}

/// Markup sent as `text/html`. Whatever escaping the page needs is the
/// caller's: this does not touch the bytes.
public struct HTML: ResponseConvertible, Sendable {
    public var markup: String
    public var status: HTTPStatus?

    public init(_ markup: String, status: HTTPStatus? = nil) {
        self.markup = markup
        self.status = status
    }

    public func write(to response: borrowing Response) throws {
        response.send(status: status, html: markup)
    }
}

/// Text sent as `text/plain`, when the status is not the default. A plain
/// `String` returned from a handler is the same thing with a 200.
public struct Text: ResponseConvertible, Sendable {
    public var text: String
    public var status: HTTPStatus?

    public init(_ text: String, status: HTTPStatus? = nil) {
        self.text = text
        self.status = status
    }

    public func write(to response: borrowing Response) throws {
        response.send(status: status, text: text)
    }
}

/// Bytes, and what they are.
public struct Bytes: ResponseConvertible, Sendable {
    public var bytes: [UInt8]
    public var contentType: StaticString
    public var status: HTTPStatus?

    public init(_ bytes: [UInt8], contentType: StaticString = "application/octet-stream",
                status: HTTPStatus? = nil) {
        self.bytes = bytes
        self.contentType = contentType
        self.status = status
    }

    public func write(to response: borrowing Response) throws {
        response.send(status: status, bytes: bytes, contentType: contentType)
    }
}

/// A redirect. 302 unless another is asked for, since 301 and 308 are
/// remembered by clients and proxies.
public struct Redirect: ResponseConvertible, Sendable {
    public var location: String
    public var status: HTTPStatus

    public init(to location: String, status: HTTPStatus = .found) {
        self.location = location
        self.status = status
    }

    public func write(to response: borrowing Response) throws {
        response.redirect(to: location, status: status)
    }
}

extension String: ResponseConvertible {
    public func write(to response: borrowing Response) throws {
        response.send(text: self)
    }
}

extension HTTPStatus: ResponseConvertible {
    public func write(to response: borrowing Response) throws {
        response.send(status: self)
    }
}

extension Optional: ResponseConvertible where Wrapped: ResponseConvertible {
    public func write(to response: borrowing Response) throws {
        guard let self else { throw HTTPError.notFound }
        try self.write(to: response)
    }
}

extension Optional: PreparedResponseConvertible where Wrapped: ResponseConvertible {
    @usableFromInline
    static func prepareWriter() -> (@Sendable (UnsafeRawPointer, borrowing Response) throws -> Void)? {
        guard let inner = Garuda.prepareResponseWriter(Wrapped.self) else { return nil }
        return { ptr, response in
            guard let value = ptr.assumingMemoryBound(to: Wrapped?.self).pointee else {
                throw HTTPError.notFound
            }
            try inner(value, response)
        }
    }
}

extension JSON: Sendable where Value: Sendable {}

//===----------------------------------------------------------------------===//
// multipart/form-data bodies.
//
//     app.post("/upload") { (form: Multipart) in
//         guard let file = form.file("avatar") else { throw HTTPError.badRequest }
//         ...
//     }
//
// The whole body has arrived before the handler is called, up to the body
// limit (`--max-body`), so this is a parse over bytes the connection holds
// rather than a stream: the parts are cut out of the buffer and copied,
// because a handler keeps them past its request. Streaming uploads are a
// later step; until then the body limit is what bounds the work here, along
// with a cap on how many parts one body may have.
//===----------------------------------------------------------------------===//

import GarudaWire

/// One part of a multipart body.
public struct MultipartPart: Equatable, Sendable {
    /// The form field's name, from `Content-Disposition`.
    public var name: String
    /// The client's name for an uploaded file, when it sent one.
    public var filename: String?
    /// The part's own content type, when it declared one.
    public var contentType: String?
    /// The part's bytes, copied out of the request.
    public var bytes: [UInt8]

    /// The bytes as text, with invalid UTF-8 repaired.
    public var text: String { String(decoding: bytes, as: UTF8.self) }

    /// Whether the client sent this part as a file.
    public var isFile: Bool { filename != nil }
}

/// A `multipart/form-data` body, in the order the client sent it.
public struct Multipart: RequestExtractor, Sendable {
    /// How many parts one body may hold before it is refused.
    public static let partLimit = 1_000

    public var parts: [MultipartPart]

    public init(parts: [MultipartPart]) {
        self.parts = parts
    }

    /// The first part with this name.
    public subscript(name: String) -> MultipartPart? {
        parts.first { $0.name == name }
    }

    /// Every part with this name, in order, for a field that repeats.
    public func all(_ name: String) -> [MultipartPart] {
        parts.filter { $0.name == name }
    }

    /// The text of the first part with this name.
    public func text(_ name: String) -> String? {
        self[name]?.text
    }

    /// The first uploaded file with this name.
    public func file(_ name: String) -> MultipartPart? {
        parts.first { $0.name == name && $0.isFile }
    }

    public static func extract(from request: borrowing Request,
                               parameter: inout Int) async throws -> Self {
        let contentType = request.header("content-type") ?? ""
        guard mediaType(of: contentType) == "multipart/form-data" else {
            throw MultipartError.wrongContentType(contentType)
        }
        guard let boundary = boundary(of: contentType), !boundary.isEmpty else {
            throw MultipartError.noBoundary
        }
        guard isValidBoundary(boundary) else {
            throw MultipartError.malformed("the boundary is not one RFC 2046 allows")
        }
        let parts = try request.withBody { body in
            try body.withUnsafeBufferPointer { bytes -> [MultipartPart] in
                guard let base = bytes.baseAddress, bytes.count > 0 else {
                    throw MultipartError.malformed("the body is empty")
                }
                return try MultipartParser.parse(base, bytes.count, boundary: Array(boundary.utf8))
            }
        }
        return Multipart(parts: parts)
    }

    /// The `boundary=` parameter of a content type, quoted or not.
    static func boundary(of contentType: String) -> String? {
        headerParameter("boundary", in: Substring(contentType))
    }

    /// Whether RFC 2046 (section 5.1.1) allows this boundary: 1 to 70 of its
    /// `bchars`, the last of them not a space. A boundary holding characters
    /// that should have been quoted, such as `=`, is taken unquoted too,
    /// because clients send them that way.
    static func isValidBoundary(_ boundary: String) -> Bool {
        let bytes = boundary.utf8
        guard (1...70).contains(bytes.count), bytes.last != 0x20 else { return false }
        return bytes.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A,  // 0-9 A-Z a-z
                 0x27...0x29, 0x2B...0x2F,               // ' ( ) + , - . /
                 0x3A, 0x3D, 0x3F, 0x5F, 0x20:           // : = ? _ space
                return true
            default:
                return false
            }
        }
    }
}

/// A `name=value` parameter of a header value, with a quoted one's quotes
/// taken off and its `\` escapes undone.
///
/// The split into parameters is made outside quotes only. RFC 2183 gives
/// `filename` a quoted-string and RFC 7578 keeps it, so `filename="report;2026.txt"`
/// is a name a client may legitimately send; splitting on every `;` would cut
/// that value in half and read the rest of the name as a parameter of its own.
func headerParameter(_ wanted: String, in value: Substring) -> String? {
    var rest = value
    // What stands before the first parameter is the media type or the
    // disposition, which carries no quotes of its own.
    while let semicolon = unquotedIndex(of: ";", in: rest) {
        rest = rest[rest.index(after: semicolon)...]
        let parameter = rest[..<(unquotedIndex(of: ";", in: rest) ?? rest.endIndex)]
        guard let equals = parameter.firstIndex(of: "=") else { continue }
        let name = parameter[..<equals].trimmingASCIISpace().lowercased()
        guard name == wanted else { continue }
        return unquoted(parameter[parameter.index(after: equals)...].trimmingASCIISpace())
    }
    return nil
}

/// Where `character` first stands outside a quoted string, or nil.
private func unquotedIndex(of character: Character, in text: Substring) -> Substring.Index? {
    var quoted = false
    var escaped = false
    var i = text.startIndex
    while i < text.endIndex {
        let c = text[i]
        if escaped { escaped = false }
        else if quoted && c == "\\" { escaped = true }
        else if c == "\"" { quoted.toggle() }
        else if c == character && !quoted { return i }
        i = text.index(after: i)
    }
    return nil
}

/// A quoted-string with its quotes off and its `\` escapes undone, or the
/// text as it stands when it is not one.
private func unquoted(_ text: Substring) -> String {
    guard text.count >= 2, text.first == "\"", text.last == "\"" else { return String(text) }
    var out = ""
    var escaped = false
    for c in text.dropFirst().dropLast() {
        if escaped { out.append(c); escaped = false }
        else if c == "\\" { escaped = true }
        else { out.append(c) }
    }
    return out
}

/// What a multipart body can be wrong about.
public enum MultipartError: Error, Equatable {
    /// The body is not the kind this route takes.
    case wrongContentType(String)
    /// `multipart/form-data` with no `boundary` parameter.
    case noBoundary
    /// The body does not hold the parts its boundary promises.
    case malformed(String)
    /// More parts than `Multipart.partLimit`.
    case tooManyParts(limit: Int)
}

extension MultipartError: ResponseError {
    public var status: HTTPStatus {
        switch self {
        case .wrongContentType: return .unsupportedMediaType
        case .noBoundary, .malformed, .tooManyParts: return .badRequest
        }
    }

    public var reason: String? {
        switch self {
        case .wrongContentType(let given):
            let what = given.isEmpty ? "no content type" : "\"\(given)\""
            return "this route takes multipart/form-data, and the body has \(what)"
        case .noBoundary:
            return "the content type is multipart/form-data with no boundary"
        case .malformed(let why):
            return "the multipart body is malformed: \(why)"
        case .tooManyParts(let limit):
            return "the multipart body has more than \(limit) parts"
        }
    }
}

enum MultipartParser {
    /// Cuts a multipart body into its parts. Everything before the first
    /// boundary and after the closing one is preamble and epilogue, which RFC
    /// 2046 says to ignore.
    static func parse(_ base: UnsafePointer<UInt8>, _ count: Int,
                      boundary: [UInt8]) throws -> [MultipartPart] {
        // The delimiter as it appears in the body: "--" and the boundary.
        var delimiter: [UInt8] = [0x2D, 0x2D]
        delimiter.append(contentsOf: boundary)

        guard var current = findDelimiter(base, count, delimiter, from: 0) else {
            throw MultipartError.malformed("no boundary in the body")
        }
        var parts: [MultipartPart] = []
        while !current.closes {
            let at = current.end
            // The part ends at the next delimiter, and its headers end inside
            // it: a blank line past that delimiter is another part's.
            let next = findDelimiter(base, count, delimiter, from: at)
            let partEnd = next?.start ?? count
            // A blank line straight away is a part with no headers.
            if at + 1 < partEnd && base[at] == cCR && base[at + 1] == cLF {
                throw MultipartError.malformed("a part has no name")
            }
            guard let headersEnd = findHeadersEnd(base, partEnd, from: at) else {
                throw MultipartError.malformed("a part has no end to its headers")
            }
            let header = try headers(base, from: at, to: headersEnd)
            let bodyStart = headersEnd + 4
            guard let next else {
                throw MultipartError.malformed("a part has no closing boundary")
            }
            // The CRLF before the delimiter belongs to the framing, not the part.
            var bodyEnd = next.start
            if bodyEnd >= bodyStart + 2 && base[bodyEnd - 2] == cCR && base[bodyEnd - 1] == cLF {
                bodyEnd -= 2
            }
            guard parts.count < Multipart.partLimit else {
                throw MultipartError.tooManyParts(limit: Multipart.partLimit)
            }
            guard let name = header.name else {
                throw MultipartError.malformed("a part has no name")
            }
            parts.append(MultipartPart(
                name: name, filename: header.filename, contentType: header.contentType,
                bytes: Array(UnsafeBufferPointer(start: base + bodyStart,
                                                 count: bodyEnd - bodyStart))))
            current = next
        }
        return parts
    }

    /// Where the blank line ending a part's headers begins, or nil.
    private static func findHeadersEnd(_ base: UnsafePointer<UInt8>, _ count: Int,
                                       from start: Int) -> Int? {
        var i = start
        while i + 3 < count {
            if base[i] == cCR && base[i + 1] == cLF && base[i + 2] == cCR && base[i + 3] == cLF {
                return i
            }
            i += 1
        }
        return nil
    }

    private struct PartHeader {
        var name: String?
        var filename: String?
        var contentType: String?
    }

    /// The part's `Content-Disposition` and `Content-Type`.
    private static func headers(_ base: UnsafePointer<UInt8>, from start: Int,
                                to end: Int) throws -> PartHeader {
        var header = PartHeader()
        var lineStart = start
        while lineStart < end {
            var lineEnd = lineStart
            while lineEnd < end && base[lineEnd] != cCR { lineEnd += 1 }
            let line = String(decoding: UnsafeBufferPointer(start: base + lineStart,
                                                            count: lineEnd - lineStart),
                              as: UTF8.self)
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingASCIISpace().lowercased()
                let value = line[line.index(after: colon)...].trimmingASCIISpace()
                switch name {
                case "content-disposition":
                    header.name = headerParameter("name", in: value)
                    header.filename = headerParameter("filename", in: value)
                case "content-type":
                    header.contentType = String(value)
                default:
                    break
                }
            }
            lineStart = lineEnd + 2
        }
        return header
    }

    /// A boundary delimiter's line in the body.
    private struct Delimiter {
        /// Where its `--` begins.
        var start: Int
        /// Past its line ending, or the end of the body when it has none.
        var end: Int
        /// Whether it is the one that closes the body.
        var closes: Bool
    }

    /// The boundary delimiter that frames a line next at or after `from`. RFC
    /// 2046 gives the delimiter a line of its own: one that does not begin the
    /// body follows a CRLF, and every one, with the `--` that closes the body
    /// or without it, ends its line (see `endOfLine`); the closing one may end
    /// the body instead. The same bytes mid-line inside a part's content meet
    /// neither test, and are content: a file that happens to hold
    /// `--boundary--` within a line is stored whole rather than cut there.
    /// Content carrying the framing as well is the same bytes in the same place
    /// as a real delimiter, so it does end the part: framing alone cannot tell
    /// the two apart, which is why RFC 2046 puts choosing a boundary absent
    /// from the content on the sender.
    private static func findDelimiter(_ base: UnsafePointer<UInt8>, _ count: Int,
                                      _ delimiter: [UInt8], from: Int) -> Delimiter? {
        var at = from
        while let i = find(base, count, delimiter, from: at) {
            if i == 0 || (i >= 2 && base[i - 2] == cCR && base[i - 1] == cLF) {
                let after = i + delimiter.count
                let closes = after + 1 < count && base[after] == 0x2D && base[after + 1] == 0x2D
                if let end = endOfLine(base, count, from: closes ? after + 2 : after),
                   closes || base[end - 1] == cLF {
                    return Delimiter(start: i, end: end, closes: closes)
                }
            }
            at = i + 1
        }
        return nil
    }

    /// Past the line ending at `from`, or the end of the body, with nothing
    /// before it but the spaces and tabs RFC 2046 allows as transport padding;
    /// nil when anything else is there. `--boundary--junk` closes nothing.
    private static func endOfLine(_ base: UnsafePointer<UInt8>, _ count: Int,
                                  from: Int) -> Int? {
        var i = from
        while i < count && (base[i] == 0x20 || base[i] == 0x09) { i += 1 }
        if i == count { return i }
        return i + 1 < count && base[i] == cCR && base[i + 1] == cLF ? i + 2 : nil
    }

    /// Where `needle` next appears at or after `from`.
    private static func find(_ base: UnsafePointer<UInt8>, _ count: Int,
                             _ needle: [UInt8], from: Int) -> Int? {
        guard !needle.isEmpty, count >= needle.count else { return nil }
        let last = count - needle.count
        var i = from
        while i <= last {
            if base[i] == needle[0] {
                var k = 1
                while k < needle.count && base[i + k] == needle[k] { k += 1 }
                if k == needle.count { return i }
            }
            i += 1
        }
        return nil
    }
}

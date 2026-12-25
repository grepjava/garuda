import Testing
@testable import Garuda
import GarudaTesting
import GarudaWire

private struct Credentials: Codable, Equatable {
    var user: String
    var password: String
    var remember: Bool?
    var tag: [String]?
}

private struct Summary: Codable, Equatable {
    var names: [String]
    var title: String?
    var filename: String?
    var contentType: String?
    var size: Int
    var tags: [String]
}

private let formType = ("content-type", "application/x-www-form-urlencoded")

private func formApp() -> Application {
    let app = Application()
    app.post("/login") { (form: Form<Credentials>) in
        JSON(form.value)
    }
    app.post("/upload") { (form: Multipart) in
        JSON(Summary(names: form.parts.map(\.name),
                     title: form.text("title"),
                     filename: form.file("avatar")?.filename,
                     contentType: form.file("avatar")?.contentType,
                     size: form.file("avatar")?.bytes.count ?? 0,
                     tags: form.all("tag").map(\.text)))
    }
    app.post("/avatar") { (form: Multipart) in
        Bytes(form.file("avatar")?.bytes ?? [])
    }
    return app
}

/// A multipart body, framed as a client sends it.
private func multipart(boundary: String, _ parts: [(headers: String, bytes: [UInt8])]) -> [UInt8] {
    var out: [UInt8] = []
    for part in parts {
        out += Array("--\(boundary)\r\n\(part.headers)\r\n\r\n".utf8)
        out += part.bytes
        out += Array("\r\n".utf8)
    }
    out += Array("--\(boundary)--\r\n".utf8)
    return out
}

private func field(_ name: String, _ value: String) -> (headers: String, bytes: [UInt8]) {
    ("Content-Disposition: form-data; name=\"\(name)\"", Array(value.utf8))
}

@Suite("Forms and multipart", .serialized)
struct FormTests {
    @Test func aFormBodyDecodesIntoAType() throws {
        let client = formApp().test
        let response = try client.post("/login", body: "user=ada&password=secret",
                                       headers: [formType])
        #expect(response.status == .ok)
        #expect(try response.json(Credentials.self)
            == Credentials(user: "ada", password: "secret", remember: nil, tag: nil))
    }

    @Test func aFormIsEncodedTheWayAFormIsSent() throws {
        let client = formApp().test
        let response = try client.post("/login",
                                       body: "user=a+b&password=two%20words%21&remember=on&tag=x&tag=y",
                                       headers: [formType])
        #expect(try response.json(Credentials.self)
            == Credentials(user: "a b", password: "two words!", remember: true, tag: ["x", "y"]))
    }

    @Test func aFormMissingAFieldIs400() throws {
        let response = try formApp().test.post("/login", body: "user=ada", headers: [formType])
        #expect(response.status == .badRequest)
        #expect(try response.json(ErrorBody.self).error == "password is missing")
    }

    @Test func aBodySentAsSomethingElseIs415() throws {
        let client = formApp().test
        let asJSON = try client.post("/login", body: #"{"user":"ada"}"#,
                                     headers: [("content-type", "application/json")])
        #expect(asJSON.status == .unsupportedMediaType)
        #expect(try asJSON.json(ErrorBody.self).error
            == "this route takes application/x-www-form-urlencoded, and the body has \"application/json\"")

        let untyped = try client.post("/login", body: "user=ada")
        #expect(untyped.status == .unsupportedMediaType)
    }

    @Test func multipartPartsKeepTheirNamesFilesAndBytes() throws {
        // Binary that holds a line ending and something boundary-shaped, so
        // the parse cannot be fooled by either.
        var picture: [UInt8] = [0x89, 0x50, 0x4E, 0x47, cCR, cLF, 0x1A, 0x0A]
        picture += Array("--not-the-boundary".utf8)
        picture += [0x00, 0xFF]

        let boundary = "----GarudaTest7"
        let body = multipart(boundary: boundary, [
            field("title", "a picture"),
            ("Content-Disposition: form-data; name=\"avatar\"; filename=\"cat.png\"\r\n"
                + "Content-Type: image/png", picture),
            field("tag", "one"),
            field("tag", "two"),
        ])
        let client = formApp().test
        let headers = [("content-type", "multipart/form-data; boundary=\(boundary)")]
        let response = try client.post("/upload", body: body, headers: headers)
        #expect(response.status == .ok)
        #expect(try response.json(Summary.self) == Summary(
            names: ["title", "avatar", "tag", "tag"],
            title: "a picture",
            filename: "cat.png",
            contentType: "image/png",
            size: picture.count,
            tags: ["one", "two"]))

        // The bytes come back exactly as they went in.
        let echoed = try client.post("/avatar", body: body, headers: headers)
        #expect(echoed.body == picture)
    }

    @Test func boundaryBytesInsideAPartAreContent() throws {
        // A file that holds the delimiter without the framing that makes one:
        // RFC 2046 gives a delimiter a line of its own, so neither of these
        // ends the part, and cutting there would lose the rest of the file.
        // Where that stops is pinned by the test below.
        let boundary = "GarudaTest9"
        var file = Array("prefix--\(boundary)--suffix\r\n".utf8)
        file += Array("--\(boundary)tail\r\n".utf8)
        file += Array("end".utf8)

        let body = multipart(boundary: boundary, [
            ("Content-Disposition: form-data; name=\"avatar\"; filename=\"log.txt\"", file),
            field("title", "kept whole"),
        ])
        let client = formApp().test
        let headers = [("content-type", "multipart/form-data; boundary=\(boundary)")]
        #expect(try client.post("/avatar", body: body, headers: headers).body == file)
        #expect(try client.post("/upload", body: body, headers: headers)
            .json(Summary.self).title == "kept whole")
    }

    @Test func framedBoundaryBytesInsideAPartStillEndIt() throws {
        // The other side of the line drawn above. Content that carries a
        // delimiter's framing as well as its bytes is, byte for byte and
        // position for position, a delimiter; no parse reading framing alone
        // can say otherwise. RFC 2046 answers this by making it the sender's
        // job to pick a boundary the content does not hold, and every client
        // that matters picks a random one. So this is what the parse does, and
        // the guarantee above is about unframed occurrences only.
        let boundary = "GarudaTest10"
        let headers = [("content-type", "multipart/form-data; boundary=\(boundary)")]
        let client = formApp().test

        // A closing delimiter's framing: the part ends there, and the rest is
        // epilogue, which RFC 2046 says to ignore.
        let closing = Array("head\r\n--\(boundary)--\r\ntail".utf8)
        let closingBody = multipart(boundary: boundary, [
            ("Content-Disposition: form-data; name=\"avatar\"; filename=\"log.txt\"", closing),
        ])
        #expect(try client.post("/avatar", body: closingBody, headers: headers).body
            == Array("head".utf8))

        // A part delimiter's framing: what follows is read as the next part's
        // headers, finds no blank line, and the body is refused rather than
        // quietly truncated.
        let opening = Array("head\r\n--\(boundary)\r\ntail".utf8)
        let openingBody = multipart(boundary: boundary, [
            ("Content-Disposition: form-data; name=\"avatar\"; filename=\"log.txt\"", opening),
        ])
        #expect(try client.post("/avatar", body: openingBody, headers: headers).status
            == .badRequest)
    }

    @Test func aQuotedParameterKeepsWhatLooksLikeASeparator() throws {
        // RFC 2183 gives `filename` a quoted-string and RFC 7578 keeps it, so
        // a name holding a `;` or an escaped `\"` is one a client may send.
        // Splitting on every `;` cut the name in half and left the rest to be
        // read as a parameter of its own.
        let boundary = "GarudaTest11"
        let body = multipart(boundary: boundary, [
            ("Content-Disposition: form-data; name=\"avatar\"; filename=\"report;2026.txt\"",
             Array("contents".utf8)),
            ("Content-Disposition: form-data; name=\"quoted\"; filename=\"say \\\"hi\\\".txt\"",
             Array("x".utf8)),
        ])
        let response = try formApp().test.post(
            "/upload", body: body,
            headers: [("content-type", "multipart/form-data; boundary=\(boundary)")])
        #expect(response.status == .ok)
        let summary = try response.json(Summary.self)
        #expect(summary.names == ["avatar", "quoted"])
        #expect(summary.filename == "report;2026.txt")

        // The escaped quotes come off with the quoting, leaving the name the
        // client meant.
        let parts = try body.withUnsafeBufferPointer {
            try MultipartParser.parse($0.baseAddress!, $0.count, boundary: Array(boundary.utf8))
        }
        #expect(parts.last?.filename == "say \"hi\".txt")

        // And the boundary parameter is read the same way, past a quoted
        // parameter that holds a separator of its own.
        #expect(Multipart.boundary(of: "multipart/form-data; note=\"a;b\"; boundary=\(boundary)")
            == boundary)
    }

    @Test func aQuotedBoundaryIsRead() throws {
        let boundary = "simple-boundary"
        let body = multipart(boundary: boundary, [field("title", "quoted")])
        let response = try formApp().test.post(
            "/upload", body: body,
            headers: [("content-type", "multipart/form-data; charset=utf-8; boundary=\"\(boundary)\"")])
        #expect(try response.json(Summary.self).title == "quoted")
    }

    @Test func aMultipartBodyWithoutABoundaryIs400() throws {
        let response = try formApp().test.post(
            "/upload", body: Array("--x\r\n\r\n".utf8),
            headers: [("content-type", "multipart/form-data")])
        #expect(response.status == .badRequest)
        #expect(try response.json(ErrorBody.self).error
            == "the content type is multipart/form-data with no boundary")
    }

    @Test func aBoundaryRFC2046DoesNotAllowIs400() throws {
        let client = formApp().test
        func status(_ boundary: String, quoted: Bool) throws -> HTTPStatus {
            let value = quoted ? "\"\(boundary)\"" : boundary
            return try client.post(
                "/upload", body: multipart(boundary: boundary, [field("title", "x")]),
                headers: [("content-type", "multipart/form-data; boundary=\(value)")]).status
        }
        let longest = String(repeating: "b", count: 70)
        for quoted in [false, true] {
            #expect(try status("a@b", quoted: quoted) == .badRequest)
            #expect(try status(longest + "b", quoted: quoted) == .badRequest)
            #expect(try status(longest, quoted: quoted) == .ok)
            #expect(try status("----=_Part_1.2", quoted: quoted) == .ok)
        }
        #expect(try status("ends in a space ", quoted: true) == .badRequest)
        #expect(try status("aZ09'()+_,-./:=? b", quoted: true) == .ok)
    }

    @Test func theClosingBoundaryEndsItsLine() throws {
        let client = formApp().test
        let open = "--zz\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nvalue\r\n"
        func post(_ rest: String) throws -> TestResponse {
            try client.post("/upload", body: Array((open + rest).utf8),
                            headers: [("content-type", "multipart/form-data; boundary=zz")])
        }
        for end in ["--zz--", "--zz--\r\n", "--zz-- \t\r\n", "--zz--\r\nan epilogue"] {
            #expect(try post(end).json(Summary.self).title == "value")
        }
        for end in ["--zz--junk\r\n", "--zz--junk", "--zz-- junk\r\n", "--zz--\r", "--zz--\n"] {
            #expect(try post(end).status == .badRequest)
        }
        // A line that only starts like the closing one is the part's content.
        #expect(try post("--zz--junk\r\n--zz--\r\n").json(Summary.self).title
            == "value\r\n--zz--junk")
    }

    @Test func anyBoundaryMayBePadded() throws {
        let client = formApp().test
        let headers = [("content-type", "multipart/form-data; boundary=zz")]
        func part(_ name: String, _ value: String, padding: String) -> String {
            "--zz\(padding)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        // On the first boundary, and on one between two parts.
        for (first, second) in [(" \t", ""), ("", " \t"), ("\t", " ")] {
            let body = part("other", "o", padding: first)
                + part("title", "value", padding: second) + "--zz--\r\n"
            let sent = try client.post("/upload", body: Array(body.utf8), headers: headers)
            #expect(try sent.json(Summary.self).title == "value")
        }
        // A line with more than padding after the boundary is content.
        let body = part("title", "value", padding: "") + "--zz junk\r\n--zz--\r\n"
        #expect(try client.post("/upload", body: Array(body.utf8), headers: headers)
            .json(Summary.self).title == "value\r\n--zz junk")
    }

    @Test func aPartsHeadersEndBeforeTheNextBoundary() throws {
        let client = formApp().test
        let headers = [("content-type", "multipart/form-data; boundary=zz")]
        let good = "--zz\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nvalue\r\n--zz--\r\n"
        // No headers, no blank line after them, and nothing at all.
        for bad in ["--zz\r\n\r\nfoo\r\n",
                    "--zz\r\nContent-Disposition: form-data; name=\"a\"\r\n",
                    "--zz\r\n"] {
            let sent = try client.post("/upload", body: Array((bad + good).utf8), headers: headers)
            #expect(sent.status == .badRequest)
        }
        // A part with headers and no content is still a part.
        let empty = "--zz\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\n--zz--\r\n"
        #expect(try client.post("/upload", body: Array(empty.utf8), headers: headers)
            .json(Summary.self).title == "")
    }

    @Test func aMultipartBodyThatIsNotOneIs400() throws {
        let client = formApp().test
        let headers = [("content-type", "multipart/form-data; boundary=zz")]

        let noBoundary = try client.post("/upload", body: "nothing like a part", headers: headers)
        #expect(noBoundary.status == .badRequest)
        #expect(try noBoundary.json(ErrorBody.self).error
            == "the multipart body is malformed: no boundary in the body")

        // A part that opens and never closes.
        let unfinished = try client.post(
            "/upload",
            body: Array("--zz\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nvalue".utf8),
            headers: headers)
        #expect(unfinished.status == .badRequest)

        let wrongType = try client.post("/upload", body: "x=1", headers: [formType])
        #expect(wrongType.status == .unsupportedMediaType)
    }
}

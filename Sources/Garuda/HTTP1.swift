//===----------------------------------------------------------------------===//
// HTTP/1.1: one task per connection.
//
// The task owns the connection's read buffer and its exchange, and runs a
// loop: parse a head out of the bytes already read (reading more only when
// they hold no whole head), take the body, find the route, call the handler,
// write the response into the output buffer. Requests a client pipelines are
// answered in one batch -- the output is flushed only when the task is about
// to wait for more input, or the batch is full -- so a pipelining client
// costs one write per batch rather than one per request.
//
// Nothing is copied on the way in: the parser records offsets into the read
// buffer, and the handler reads the request through those. The buffer is
// not touched while a handler runs, so the request stays valid across every
// `await` in it.
//
// Every wait on the client is bounded: for the next request on an idle
// connection by the keep-alive timeout, for the rest of a head once it has
// begun by the request-head timeout (slowloris), for a body by the body
// timeout.
//===----------------------------------------------------------------------===//

import GarudaWire
import Vega
import VegaIO

/// What every connection is held to, worked out once from the config.
/// A class: async frames that pass it along each hold a reference, not a
/// copy of every field, which an idle connection would keep for as long as
/// it waits.
final class ConnectionLimits: Sendable {
    let readBufferSize: Int
    let maxHeadSize: Int
    let maxHeaders: Int
    let maxBodySize: Int
    let maxRequests: Int
    let pipelineDepth: Int
    let keepAliveTimeout: Duration
    /// --idle-buffers: see `Config.idleBufferDelay`.
    let idleBufferDelay: Duration?
    let requestHeadTimeout: Duration
    let bodyTimeout: Duration
    /// What a streamed body is held to (StreamingResponse.swift).
    let writeTimeout: Duration
    let writeHighWaterMark: Int
    let writeLowWaterMark: Int
    let eventKeepAlive: Duration
    /// --request-id, and the proxies whose ID is kept: nil when there are
    /// none, so a connection copies no list it would not read (RequestID.swift).
    let requestID: Bool
    let requestIDTrust: ForwardedTrust?
    /// The proxies whose forwarded headers are believed, nil when there are
    /// none (Forwarded.swift).
    let trust: ForwardedTrust?
    let traceContext: Bool
    /// --scheme https (Forwarded.swift).
    let assumeHTTPS: Bool
    /// --request-start-header: each request is stamped as it arrives.
    let requestStart: Bool
    /// --access-log, as text or JSON (Logging.swift).
    let accessLog: Bool
    let accessLogJSON: Bool
    /// HTTP/2's settings and limits (HTTP2.swift).
    let http2: HTTP2Limits
    /// --static-dir and --spa-fallback, or nil for neither (StaticFiles.swift).
    let site: StaticSite?
    /// --compress and --compress-min-size (Compression.swift).
    let compress: Bool
    let compressMinimum: Int
    /// --ws-* (WebSocket.swift).
    let websocket: WebSocketLimits
    /// HTTP/3's settings and limits (HTTP3.swift).
    let http3: HTTP3Limits
    /// What the server adds to every answer that does not set its own:
    /// Alt-Svc over TCP when HTTP/3 is served, Strict-Transport-Security over
    /// TLS with --hsts. Nil where there is nothing to add.
    let plainFields: ServerFields?
    let secureFields: ServerFields?
    let quicFields: ServerFields?

    init(_ config: ServerConfig) {
        websocket = WebSocketLimits(config)
        http2 = HTTP2Limits(config)
        http3 = HTTP3Limits(config)
        // A client cannot discover HTTP/3 by trying: there is no upgrade and
        // no well-known port. It is told on a connection it already has
        // (RFC 7838), for a day: long enough to be worth remembering, short
        // enough that turning HTTP/3 off is not a decision clients keep
        // honouring.
        let altSvc = config.http3Enabled ? Array("h3=\":\(config.quicPort ?? config.port)\"; ma=86400".utf8) : nil
        let hsts = config.hstsMaxAge.map { Array("max-age=\($0)".utf8) }
        plainFields = altSvc.map { ServerFields(altSvc: $0, hsts: nil) }
        secureFields = altSvc != nil || hsts != nil ? ServerFields(altSvc: altSvc, hsts: hsts) : nil
        // Over HTTP/3 itself an Alt-Svc would advertise what is in use.
        quicFields = hsts.map { ServerFields(altSvc: nil, hsts: $0) }
        site = StaticSite(config)
        compress = config.compress
        compressMinimum = config.compressMinimumLength
        readBufferSize = max(1024, config.readBufferSize)
        maxHeadSize = config.maxHeadSize
        maxHeaders = max(1, config.maxHeaders)
        maxBodySize = config.maxBodySize
        maxRequests = config.maxRequestsPerConnection
        pipelineDepth = max(1, config.pipelineDepth)
        keepAliveTimeout = config.keepAliveTimeout
        idleBufferDelay = config.idleBufferDelay
        requestHeadTimeout = config.requestHeadTimeout
        bodyTimeout = config.bodyTimeout
        writeTimeout = config.writeTimeout
        let highWaterMark = max(1, config.writeHighWaterMark)
        writeHighWaterMark = highWaterMark
        writeLowWaterMark = min(max(0, config.writeLowWaterMark), highWaterMark)
        eventKeepAlive = config.eventKeepAlive
        requestID = config.requestID
        requestIDTrust = config.requestID && !config.trust.isEmpty ? config.trust : nil
        trust = config.trust.isEmpty ? nil : config.trust
        traceContext = config.traceContext
        assumeHTTPS = config.assumeHTTPS
        requestStart = config.requestStartHeader
        accessLog = config.accessLog
        accessLogJSON = config.accessLogJSON
    }
}

/// Reads the first bytes of a request, for --request-start-header, and
/// notes in `parts.arrived` when they arrived. On a plaintext TCP stream
/// the read is a recvmsg that hands over the kernel's receive time with the
/// bytes (the listener has `receiveTimestamps`), which no clock read after
/// it can know: the request may have queued behind a busy thread, or in
/// the accept queue, for any time before this read was made. Elsewhere the
/// time it was read is the best there is.
func readArrival<S: AsyncReader & ~Copyable>(
    _ stream: borrowing S, _ parts: UnsafeMutablePointer<ConnectionParts>, timeout: Duration
) async throws(IOError) -> Int {
    let arrival = parts.pointee.arrival
    let n = try await Runtime.withIOTimeout(for: timeout) { () async throws(IOError) -> Int in
        try await stream.read(into: &parts.pointee.input, arrival: arrival)
    }
    if n > 0 { parts.pointee.arrived = arrival.pointee.microseconds ?? wallClockMicros() }
    return n
}

/// Header fields the server adds to an answer, worked out once.
final class ServerFields: Sendable {
    /// `h3=":443"; ma=86400`, or nil.
    let altSvc: [UInt8]?
    /// `max-age=N`, or nil.
    let hsts: [UInt8]?

    init(altSvc: [UInt8]?, hsts: [UInt8]?) {
        self.altSvc = altSvc
        self.hsts = hsts
    }
}

/// Output past this is flushed even in the middle of a pipelined batch.
let outputFlushThreshold = 64 * 1024
/// An answer this large, given as an array, is held rather than copied
/// (`Exchange.heldBody`): it is sent apart from its head either way.
let heldBodyMinimum = outputFlushThreshold

/// Serves HTTP/1.1 on `stream` until the client closes it, a request asks
/// for the connection to close, or it idles out. `secure`: the stream is TLS.
/// Gives the stream back, for the caller to close.
@discardableResult
func serveHTTP1<S: AsyncReader & AsyncWriter & ~Copyable>(
    _ stream: consuming S, app: CompiledApplication, limits: ConnectionLimits, peer: SocketPeer,
    secure: Bool = false, writer: (any HeldWriting.Type)? = nil
) async -> S {
    var upgrade: WebSocketUpgrade? = nil
    return await serveHTTP1(stream, parts: app.connections.take(limits: limits, peer: peer), app: app,
                            limits: limits, secure: secure, writer: writer, upgrade: &upgrade, upgradable: false)
}

/// The same, and a WebSocket upgrade a request was answered with is put in
/// `upgrade`, the stream handed back for it to be served on.
func serveHTTP1<S: AsyncReader & AsyncWriter & ~Copyable>(
    _ stream: consuming S, app: CompiledApplication, limits: ConnectionLimits, peer: SocketPeer,
    secure: Bool = false, writer: (any HeldWriting.Type)? = nil, upgrade: inout WebSocketUpgrade?
) async -> S {
    await serveHTTP1(stream, parts: app.connections.take(limits: limits, peer: peer), app: app, limits: limits,
                     secure: secure, writer: writer, upgrade: &upgrade, upgradable: true)
}

/// The same, on parts already taken, whose input may hold the connection's
/// first bytes: read while looking for the HTTP/2 preface (HTTP2.swift).
/// `upgradable`: the caller serves a WebSocket put in `upgrade`.
func serveHTTP1<S: AsyncReader & AsyncWriter & ~Copyable>(
    _ stream: consuming S, parts: UnsafeMutablePointer<ConnectionParts>, app: CompiledApplication,
    limits: ConnectionLimits, secure: Bool, writer: (any HeldWriting.Type)? = nil,
    upgrade: inout WebSocketUpgrade?, upgradable: Bool
) async -> S {
    let x = parts.pointee.exchange
    x.pointee.application = Unmanaged.passUnretained(app)
    // The exchange is reused from connection to connection: set every time.
    let canUpgrade = upgradable && limits.websocket.overHTTP1
    if canUpgrade || x.pointee.canUpgrade {
        x.pointee.canUpgrade = canUpgrade
        if canUpgrade { x.pointee.websocketLimits = limits.websocket }
    }
    if x.pointee.websocketsRefused != !limits.websocket.overHTTP1 {
        x.pointee.websocketsRefused = !limits.websocket.overHTTP1
    }
    // The exchange is reused from connection to connection: set both.
    x.pointee.secure = secure
    x.pointee.assumeHTTPS = limits.assumeHTTPS
    x.pointee.serverFields = secure ? limits.secureFields : limits.plainFields
    if x.pointee.trust != nil || limits.trust != nil { x.pointee.trust = limits.trust }
    if x.pointee.site != nil || limits.site != nil { x.pointee.site = limits.site }
    x.pointee.compress = limits.compress
    x.pointee.compressMinimum = limits.compressMinimum
    // Held inside the pooled ConnectionParts slot (zero per-connection malloc/free).
    let held = parts.pointee.borrowStreamSlot(for: S.self)
    held.initialize(to: stream)
    x.pointee.link = .http1(HeldStream(pointer: UnsafeMutableRawPointer(held), writer: writer ?? HeldWriter<S>.self),
                            parts, StreamLimits(limits))
    var connection = HTTP1Client(limits: limits, parts: parts, cache: app.connections,
                                     observing: limits.accessLog || !app.observers.isEmpty || app.metrics != nil
                                         || app.tracer != nil)
    await connection.run(held.pointee, app: app)
    x.pointee.link = .none
    if x.pointee.upgrade != nil {
        upgrade = x.pointee.upgrade
        x.pointee.upgrade = nil
    }
    return held.move()
}

struct HTTP1Client: ~Copyable {
    let limits: ConnectionLimits
    /// The buffers and the exchange, borrowed from the cache for the
    /// connection's life (ConnectionCache.swift).
    let parts: UnsafeMutablePointer<ConnectionParts>
    let cache: ConnectionCache
    /// Where the next request starts in `input`.
    var start = 0
    /// The exchange, where it stays for the connection's life: handlers are
    /// lent pointers to it.
    let x: UnsafeMutablePointer<Exchange>
    /// Responses in `output` not yet flushed.
    var batched = 0
    /// A body of at least `outputFlushThreshold` that `writeResponse` left
    /// in the exchange's buffer, for `serveOne` to send from there.
    var largeBody = 0
    var served = 0
    /// Something sees each answer -- the access log or `app.onResponse` --
    /// so requests are timed and reported (ResponseObservers.swift).
    let observing: Bool

    init(limits: ConnectionLimits, parts: UnsafeMutablePointer<ConnectionParts>, cache: ConnectionCache,
         observing: Bool = false) {
        self.limits = limits
        self.parts = parts
        self.cache = cache
        self.observing = observing
        x = parts.pointee.exchange
    }

    deinit {
        cache.give(parts, limits: limits)
    }

    mutating func run<S: AsyncReader & AsyncWriter & ~Copyable>(
        _ stream: borrowing S, app: CompiledApplication
    ) async {
        do {
            while try await serveOne(stream, app: app) {}
            try await flush(stream)
        } catch {
            // The client went away, timed out, or sent something that ended
            // the connection; whatever could be answered has been.
        }
    }

    // MARK: One request

    /// Serves the next request. False when the connection is done.
    mutating func serveOne<S: AsyncReader & AsyncWriter & ~Copyable>(
        _ stream: borrowing S, app: CompiledApplication
    ) async throws -> Bool {
        x.pointee.reset()
        guard try await readHead(stream) else { return false }
        if limits.requestStart {
            // Stamped by the read its first bytes came in, here or while the
            // protocol was being found (`opening`). A pipelined request has
            // none: its bytes were here before it was looked at.
            x.pointee.requestStart = parts.pointee.arrived != 0 ? parts.pointee.arrived : wallClockMicros()
            parts.pointee.arrived = 0
        }
        if let root = app.rootPath { stripRootPath(x, root) }

        let head = x.pointee.head
        // --no-websockets: an upgrade to a WebSocket is refused whatever
        // the route, as Garuda 1 refused it, rather than answered as the
        // plain GET a route that knows nothing of WebSockets takes it for.
        if head.flags.contains(.upgrade) && x.pointee.websocketsRefused && asksForWebSocket(x) {
            try await failAndClose(stream, status: 501)
            return false
        }
        // A route matched before its body was read, for its scope's body
        // limit; -1 when the dispatch matches (RequestLimits.swift).
        var matched: Int32 = -1
        // A body its route reads as it arrives (RequestBody.swift).
        var streamed: H1RequestBody? = nil
        if head.hasBody {
            let rule = app.hasBodyLimits ? bodyRule(app, matched: &matched) : BodyRule(limit: limits.maxBodySize)
            x.pointee.bodyLimit = rule.limit
            if rule.streamed {
                guard let body = try await beginStreamedBody(stream, limit: rule.limit) else { return false }
                streamed = body
            } else {
                guard try await readBody(stream, limit: rule.limit) else { return false }
            }
        }

        var keepAlive = head.isKeepAlive
        served &+= 1
        if limits.maxRequests > 0 && served >= limits.maxRequests { keepAlive = false }
        // Through --drain-delay: a client reconnecting is sent to a server
        // that is staying.
        if keepAlive && app.unready.load(ordering: .relaxed) { keepAlive = false }
        x.pointee.keepAlive = keepAlive

        // Before anything can answer, so every answer carries them.
        if limits.requestID { x.pointee.assignRequestID(trusting: limits.requestIDTrust) }
        if limits.traceContext { x.pointee.readTraceParent() }
        if observing { x.pointee.started = monotonicNanos() }

        streamed?.attach(true)
        await dispatchInline(x, app, matched: matched, observing: observing)
        if let body = streamed {
            body.attach(false)
            // The next request starts where the body ended. A body the
            // handler left unread, or one cut off, leaves nowhere to start.
            if !body.broken && body.skipRest() {
                x.pointee.consumedBody = body.consumed
            } else {
                keepAlive = false
                x.pointee.keepAlive = false
            }
        }
        // Something answered with the connection's end: the HTTPS redirect.
        if !x.pointee.keepAlive { keepAlive = false }

        if let upgrade = x.pointee.upgrade {
            // The connection is the WebSocket's from here: the 101, and
            // whatever followed the request is frames (WebSocket.swift).
            writeHTTP1Head(x, parts, keepAlive: true, framing: .none, upgrading: true)
            if observing { report(status: 101) }
            start &+= head.headEnd &+ x.pointee.consumedBody
            try await flush(stream)
            if start < parts.pointee.input.count {
                upgrade.leftover = parts.pointee.input.withUnsafeBytes { Array($0[start...]) }
            }
            return false
        }

        if let channel = x.pointee.channel {
            // Streamed: the head and most of the body have gone; the rest
            // and the end of it go with the next flush (StreamingResponse.swift).
            if await !channel.close(into: parts, failed: channel.handlerFailed) { keepAlive = false }
            if !x.pointee.keepAlive { keepAlive = false }
            if observing { report(status: x.pointee.status) }
        } else {
            // A handler's body is only sent when there is room for it to be
            // framed: never on HEAD, 1xx, 204 or 304.
            writeResponse(keepAlive: &keepAlive, omitBody: head.method == .head)
            if observing { report(status: x.pointee.status) }
            if largeBody > 0 {
                let count = largeBody
                largeBody = 0
                batched = 0
                let pending = parts.pointee.output.readableBytes
                let headBytes = pending > 0
                    ? UnsafeRawBufferPointer(start: parts.pointee.output.readPointer, count: pending)
                    : UnsafeRawBufferPointer(start: nil, count: 0)
                let base = x.pointee.heldBody.map { held in held.withUnsafeBytes { $0.baseAddress! } }
                    ?? UnsafeRawPointer(x.pointee.responseBody.readPointer)
                let bodyBytes = UnsafeRawBufferPointer(start: base, count: count)
                try await Runtime.withWriteStallTimeout(for: limits.writeTimeout) { () async throws(IOError) in
                    if headBytes.count > 0 {
                        try await stream.write(headBytes, bodyBytes)
                    } else {
                        try await stream.write(bodyBytes)
                    }
                }
                if parts.pointee.output.allocatedCapacity > max(limits.readBufferSize * 8, 128 * 1024) {
                    parts.pointee.output.destroy()
                } else {
                    parts.pointee.output.clear()
                }
            }
        }
        start &+= head.headEnd &+ x.pointee.consumedBody
        batched &+= 1

        if !keepAlive {
            try await flush(stream)
            return false
        }
        if batched >= limits.pipelineDepth || parts.pointee.output.readableBytes >= outputFlushThreshold {
            try await flush(stream)
        }
        return true
    }

    /// Finds the route and runs its handler (Dispatch.swift).
    mutating func dispatch(_ app: CompiledApplication, matched: Int32 = -1) async {
        await Garuda.dispatch(x, app, matched: matched, observing: observing)
    }

    // MARK: Reading

    /// Reads until `input` holds a whole head at `start`, and parses it into
    /// the x.pointee. False when the client closed the connection between
    /// requests or must be closed on.
    mutating func readHead<S: AsyncReader & AsyncWriter & ~Copyable>(_ stream: borrowing S) async throws -> Bool {
        while true {
            if start > 0 && start == parts.pointee.input.count {
                parts.pointee.input.clear()
                start = 0
            }
            let available = parts.pointee.input.count &- start
            if available > 0 {
                let base = parts.pointee.input.withUnsafeBytes { $0.baseAddress!.assumingMemoryBound(to: UInt8.self) } + start
                x.pointee.base = base
                switch HTTPParser.parse(base, available, maxHeadSize: limits.maxHeadSize,
                                        maxHeaders: limits.maxHeaders, headers: x.pointee.headers,
                                        head: &x.pointee.head) {
                case .complete:
                    return true
                case .failure(let error):
                    try await failAndClose(stream, status: error.status, headParsed: false)
                    return false
                case .incomplete:
                    // The parser starts from a fresh head, and parses all of
                    // it again once more has arrived: what it noted of this
                    // part -- a Host seen, a length -- would be noted twice.
                    x.pointee.head = HTTPRequestHead()
                }
            }
            // Waiting: whatever has been answered goes out first.
            try await flush(stream)
            if available >= limits.maxHeadSize {
                try await failAndClose(stream, status: 431, headParsed: false)
                return false
            }
            let timeout = available == 0 ? limits.keepAliveTimeout : limits.requestHeadTimeout
            let n: Int
            if available == 0 && !limits.requestStart, let delay = limits.idleBufferDelay {
                // The idle wait is called from here, not from `readHeld`: a
                // deeper async frame would stay with every idle connection.
                let held = min(delay, timeout)
                if held > .zero, let got = try await readHeld(stream, for: held, timeout: timeout) {
                    n = got
                } else {
                    n = try await receiveIdle(stream, timeout: timeout - held)
                }
            } else {
                makeRoom(for: limits.maxHeadSize)
                if available == 0 && limits.requestStart {
                    n = try await readArrival(stream, parts, timeout: timeout)
                } else {
                    n = try await Runtime.withIOTimeout(for: timeout) { () async throws(IOError) -> Int in
                        try await stream.read(into: &parts.pointee.input)
                    }
                }
            }
            if n == 0 { return false }
        }
    }

    /// Waits up to `held` for the next request with the buffers kept: the
    /// bytes read, 0 at the end of the stream, or nil once `held` has passed
    /// and the wait goes on in `receiveIdle`. When `held` is the whole
    /// `timeout`, its passing throws `.timedOut`.
    @inline(__always)
    mutating func readHeld<S: AsyncReader & ~Copyable>(
        _ stream: borrowing S, for held: Duration, timeout: Duration
    ) async throws(IOError) -> Int? {
        makeRoom(for: limits.maxHeadSize)
        let parts = self.parts
        do throws(IOError) {
            return try await Runtime.withIOTimeout(for: held) { () async throws(IOError) -> Int in
                try await stream.read(into: &parts.pointee.input)
            }
        } catch {
            // The delay's own deadline; a read it ends has read nothing.
            if error != .timedOut || held == timeout { throw error }
        }
        return nil
    }

    /// Waits for the next request holding no buffer: the read buffer and
    /// the output buffer go back while the client is quiet, and are taken
    /// again once its bytes come (Vega's `receive()` lends the storage they
    /// arrive in). The bytes received, 0 at the end of the stream.
    mutating func receiveIdle<S: AsyncReader & ~Copyable>(_ stream: borrowing S, timeout: Duration) async throws(IOError) -> Int {
        parts.pointee.input.clear()
        start = 0
        parts.pointee.input.releaseStorage()
        cache.parkOutput(&parts.pointee.output)
        let parts = self.parts, size = limits.readBufferSize
        let n: Int
        do throws(IOError) {
            n = try await Runtime.withIOTimeout(for: timeout) { () async throws(IOError) -> Int in
                let bytes = try await stream.receive()
                return bytes.withUnsafeBytes { received in
                    if received.count > 0 {
                        parts.pointee.input.reserveCapacity(Swift.max(received.count, size))
                        _ = parts.pointee.input.append(received)
                    }
                    return received.count
                }
            }
        } catch {
            restoreBuffers()
            throw error
        }
        restoreBuffers()
        return n
    }

    /// The buffers `receiveIdle` gave back, taken again.
    mutating func restoreBuffers() {
        if parts.pointee.input.capacity == 0 { parts.pointee.input.reserveCapacity(limits.readBufferSize) }
        cache.restoreOutput(&parts.pointee.output)
        rebase()
    }

    /// Reads the request's body, of at most `limit` bytes: in place for a
    /// Content-Length, decoded into the exchange for chunked. False when the
    /// request cannot be served.
    mutating func readBody<S: AsyncReader & AsyncWriter & ~Copyable>(_ stream: borrowing S, limit: Int) async throws -> Bool {
        let head = x.pointee.head
        if head.isChunked {
            return try await readChunkedBody(stream, limit: limit)
        }
        let length = head.contentLength
        guard length <= limit else {
            try await failAndClose(stream, status: 413)
            return false
        }
        let need = head.headEnd &+ length
        if parts.pointee.input.count &- start < need {
            try await sendContinueIfAsked(stream)
            compact()
            parts.pointee.input.reserveCapacity(need)
            while parts.pointee.input.count < need {
                let n = try await Runtime.withIOTimeout(for: limits.bodyTimeout) { () async throws(IOError) -> Int in
                    try await stream.read(into: &parts.pointee.input)
                }
                if n == 0 { return false }
            }
        }
        rebase()
        x.pointee.body = x.pointee.base + head.headEnd
        x.pointee.bodyCount = length
        x.pointee.consumedBody = length
        return true
    }

    mutating func readChunkedBody<S: AsyncReader & AsyncWriter & ~Copyable>(_ stream: borrowing S, limit: Int) async throws -> Bool {
        var decoder = ChunkedDecoder()
        var at = x.pointee.head.headEnd
        var asked = false
        while true {
            let base = parts.pointee.input.withUnsafeBytes { $0.baseAddress!.assumingMemoryBound(to: UInt8.self) } + start
            var consumed = 0
            let outcome = decoder.decode(base + at, parts.pointee.input.count &- start &- at, consumed: &consumed) { p, n in
                x.pointee.decodedBody.write(p, n)
            }
            at &+= consumed
            switch outcome {
            case .finished:
                // A body that arrived whole in one read never reached the
                // check below.
                if decoder.decodedBytes > limit {
                    try await failAndClose(stream, status: 413)
                    return false
                }
                rebase()
                x.pointee.body = x.pointee.decodedBody.readableBytes > 0
                    ? UnsafePointer(x.pointee.decodedBody.readPointer) : nil
                x.pointee.bodyCount = x.pointee.decodedBody.readableBytes
                x.pointee.consumedBody = at &- x.pointee.head.headEnd
                return true
            case .failure(let error):
                try await failAndClose(stream, status: error.status)
                return false
            case .needMore:
                if decoder.decodedBytes > limit {
                    try await failAndClose(stream, status: 413)
                    return false
                }
                if !asked {
                    try await sendContinueIfAsked(stream)
                    asked = true
                }
                // Discard bytes before `start` and already-decoded raw chunk bytes
                // between `headEnd` and `at`, keeping only the request head and
                // undecoded trailing bytes so peak memory stays 1x instead of 2x.
                compact()
                let headEnd = x.pointee.head.headEnd
                if at > headEnd {
                    parts.pointee.input.removeSubrange(from: headEnd, count: at &- headEnd)
                    at = headEnd
                }
                if parts.pointee.input.spareCapacity < 4096 { parts.pointee.input.reserveCapacity(parts.pointee.input.capacity * 2) }
                let n = try await Runtime.withIOTimeout(for: limits.bodyTimeout) { () async throws(IOError) -> Int in
                    try await stream.read(into: &parts.pointee.input)
                }
                if n == 0 { return false }
            }
        }
    }

    /// Readies a body the handler reads as it arrives, which it does from
    /// this connection, in this task: answers still batched go first, so a
    /// client that waits for them before sending more is not left waiting,
    /// and the head goes to the front of the read buffer with room behind it
    /// for the body. Nil, answered, when the request cannot be served.
    mutating func beginStreamedBody<S: AsyncReader & AsyncWriter & ~Copyable>(
        _ stream: borrowing S, limit: Int
    ) async throws -> H1RequestBody? {
        let head = x.pointee.head
        if !head.isChunked && head.contentLength > limit {
            try await failAndClose(stream, status: 413)
            return nil
        }
        guard case .http1(let held, _, _) = x.pointee.link else { return nil }
        try await flush(stream)
        compact()
        // Made large enough now: the buffer must not move while the handler
        // runs, with the head, and what middleware noted of it, in it.
        let room = head.headEnd &+ streamedBodyBuffer
        if parts.pointee.input.capacity < room {
            parts.pointee.input.reserveCapacity(room)
            rebase()
        }
        let body = x.pointee.h1Body ?? H1RequestBody(parts: parts)
        x.pointee.h1Body = body
        body.begin(held: held, reader: HeldReader<S>.self, limits: limits, limit: limit)
        x.pointee.bodySource = body
        x.pointee.touchedStream = true
        return body
    }

    /// `Expect: 100-continue`: the client is waiting to be told to send.
    mutating func sendContinueIfAsked<S: AsyncReader & AsyncWriter & ~Copyable>(_ stream: borrowing S) async throws {
        guard x.pointee.head.flags.contains(.expectContinue) else { return }
        parts.pointee.output.write("HTTP/1.1 100 Continue\r\n\r\n")
        try await flush(stream)
    }

    /// Moves the request at `start` to the front of `input`.
    mutating func compact() {
        guard start > 0 else { return }
        parts.pointee.input.consume(start)
        start = 0
        rebase()
    }

    /// Room in `input` for a head of up to `limit` bytes.
    mutating func makeRoom(for limit: Int) {
        if parts.pointee.input.spareCapacity > 0 { return }
        if start > 0 {
            compact()
            if parts.pointee.input.spareCapacity > 0 { return }
        }
        parts.pointee.input.reserveCapacity(min(max(parts.pointee.input.capacity * 2, 1024), limit + 1024))
        rebase()
    }

    /// Points the exchange at `input` again, after it may have moved.
    mutating func rebase() {
        x.pointee.base = parts.pointee.input.withUnsafeBytes { $0.baseAddress!.assumingMemoryBound(to: UInt8.self) } + start
    }

    // MARK: Writing

    /// Writes the exchange's response into `output`. `keepAlive` turns false
    /// when a body that disagrees with its declared length leaves the
    /// connection unable to frame another.
    mutating func writeResponse(keepAlive: inout Bool, omitBody: Bool) {
        // `Response.onSend` hooks see the answer once it is final, while it
        // can still change (ResponseHooks.swift).
        if !x.pointee.sendHooks.isEmpty { runSendHooks(x) }
        if x.pointee.touchedStream { cacheAnswer(x) }
        if x.pointee.compress && !x.pointee.noCompress { x.pointee.compressAnswer(omitBody: omitBody) }
        let framing = wholeFraming(x, omitBody: omitBody)
        if framing.misframed {
            // Bytes past the declared length would be read as the next
            // response, and a body short of it leaves the client waiting for
            // the rest: either way this is the last response the connection
            // carries, and its close is what tells the client it is cut short.
            keepAlive = false
            x.pointee.keepAlive = false
        }
        writeHTTP1Head(x, parts, keepAlive: keepAlive,
                       framing: framing.stated >= 0 ? .length(framing.stated) : .none)
        let count = framing.sending
        if count > 0 {
            // A large body is sent from where it is, after the head, rather
            // than copied behind it: a copy of a megabyte costs more than
            // the extra write.
            if count >= outputFlushThreshold {
                largeBody = count
            } else {
                x.pointee.settleHeldBody()
                parts.pointee.output.write(x.pointee.responseBody.readPointer, count)
            }
        }
    }

    /// Writes whatever `output` holds.
    mutating func flush<S: AsyncReader & AsyncWriter & ~Copyable>(_ stream: borrowing S) async throws {
        batched = 0
        let pending = parts.pointee.output.readableBytes
        guard pending > 0 else { return }
        let bytes = UnsafeRawBufferPointer(start: parts.pointee.output.readPointer, count: pending)
        // A client that stops taking the answer is given up on once none of
        // it has gone for the write timeout, as Garuda 1 closed a connection
        // stuck writing. Free until the socket is full: only then does the
        // wait get a timer.
        try await Runtime.withWriteStallTimeout(for: limits.writeTimeout) { () async throws(IOError) in
            try await stream.write(bytes)
        }
        if parts.pointee.output.allocatedCapacity > max(limits.readBufferSize * 8, 128 * 1024) {
            // One large answer -- a streamed body goes out of this buffer --
            // does not keep an oversized buffer on the connection, as Garuda
            // 1's did not: kept on each of many connections, it is memory the
            // cache has lost by the next answer, where one freed is handed
            // out again by the allocator while it is still in cache.
            parts.pointee.output.destroy()
        } else {
            parts.pointee.output.clear()
        }
    }

    /// Answers `status` to a request that cannot be read, and closes.
    mutating func failAndClose<S: AsyncReader & AsyncWriter & ~Copyable>(
        _ stream: borrowing S, status: Int, headParsed: Bool = true
    ) async throws {
        if observing { report(status: status, headParsed: headParsed) }
        parts.pointee.dates.refresh()
        HTTPResponseWriter.writeError(&parts.pointee.output, status: status, closeConnection: true,
                                      dateCache: parts.pointee.dates, serverName: "garuda")
        try await flush(stream)
    }
}

/// Writes the head of `x`'s response into the connection's output, the
/// body delimited as `framing` says, and commits it.
func writeHTTP1Head(_ x: UnsafeMutablePointer<Exchange>, _ parts: UnsafeMutablePointer<ConnectionParts>,
                    keepAlive: Bool, framing: H1Framing, upgrading: Bool = false) {
    x.pointee.committed = true
    parts.pointee.dates.refresh()
    parts.pointee.output.reserve(256 &+ x.pointee.responseHeaders.readableBytes)
    HTTPResponseWriter.writeStatusLine(&parts.pointee.output, status: x.pointee.status)
    let kinds = x.pointee.headerKinds
    if !kinds.contains(.date) { HTTPResponseWriter.writeDate(&parts.pointee.output, parts.pointee.dates) }
    if !kinds.contains(.server) { parts.pointee.output.write("Server: garuda\r\n") }
    if let fields = x.pointee.serverFields {
        if let altSvc = fields.altSvc, !kinds.contains(.altSvc) {
            parts.pointee.output.write("Alt-Svc: ")
            altSvc.withUnsafeBufferPointer { parts.pointee.output.write($0.baseAddress!, $0.count) }
            parts.pointee.output.writeCRLF()
        }
        if let hsts = fields.hsts, !kinds.contains(.hsts) {
            parts.pointee.output.write("Strict-Transport-Security: ")
            hsts.withUnsafeBufferPointer { parts.pointee.output.write($0.baseAddress!, $0.count) }
            parts.pointee.output.writeCRLF()
        }
    }
    // --request-id's, unless the handler set its own (RequestID.swift).
    if x.pointee.requestID.readableBytes > 0 && !kinds.contains(.requestID) {
        parts.pointee.output.write("X-Request-ID: ")
        parts.pointee.output.write(x.pointee.requestID.readableSpan)
        parts.pointee.output.writeCRLF()
    }
    let hasManaged = kinds.contains(.contentLength) || kinds.contains(.transferEncoding) || kinds.contains(.connection)
    x.pointee.forEachResponseHeader { name, value in
        if hasManaged {
            let kind = HTTPResponseWriter.classify(name)
            // The server frames the message and manages the connection.
            if kind == .contentLength || kind == .transferEncoding || kind == .connection { return }
        }
        HTTPResponseWriter.writeValidatedHeader(&parts.pointee.output, name: name, value: value)
    }
    switch framing {
    case .length(let count): HTTPResponseWriter.writeContentLength(&parts.pointee.output, count)
    case .chunked: HTTPResponseWriter.writeChunkedEncoding(&parts.pointee.output)
    case .none: break
    }
    if upgrading {
        parts.pointee.output.write("Connection: Upgrade\r\n")
    } else if !keepAlive {
        parts.pointee.output.write("Connection: close\r\n")
    } else if x.pointee.head.httpMinor == 0 {
        parts.pointee.output.write("Connection: keep-alive\r\n")
    }
    HTTPResponseWriter.endHead(&parts.pointee.output)
}

/// Whether the request's Upgrade names websocket.
func asksForWebSocket(_ x: UnsafeMutablePointer<Exchange>) -> Bool {
    let name: StaticString = "upgrade"
    guard let value = x.pointee.header(name.utf8Start, name.utf8CodeUnitCount), value.count >= 9 else { return false }
    let websocket: StaticString = "websocket"
    var i = 0
    while i &+ 9 <= value.count {
        if equalsIgnoringCase(value.base + i, websocket.utf8Start, 9) { return true }
        i &+= 1
    }
    return false
}

/// A `ResponseError` as the answer.
func answerError(_ x: UnsafeMutablePointer<Exchange>, _ error: any ResponseError) {
    guard !x.pointee.answered else { return }
    // A refused credential carries its WWW-Authenticate challenge, added only
    // now that it is the answer: an optional extractor that swallowed it
    // leaves no challenge on a response that went on (Authentication.swift).
    if let refused = error as? Unauthenticated {
        Response(x).addHeader("www-authenticate", refused.challenge)
    }
    Response(x).sendError(status: error.status, reason: error.reason, fields: error.fields)
}

/// Anything else a handler threw: a 500, with nothing about it told to the
/// client.
func answerFailure(_ x: UnsafeMutablePointer<Exchange>) {
    guard !x.pointee.answered else { return }
    x.pointee.responseHeaders.clear()
    x.pointee.headerKinds = []
    x.pointee.hasContentType = false
    x.pointee.answer(500, nil, 0)
}

extension HTTPMethod {
    /// The method as it is written on the wire.
    public var name: String {
        switch self {
        case .get: "GET"
        case .head: "HEAD"
        case .post: "POST"
        case .put: "PUT"
        case .delete: "DELETE"
        case .patch: "PATCH"
        case .options: "OPTIONS"
        case .connect: "CONNECT"
        case .trace: "TRACE"
        case .other: "OTHER"
        }
    }
}

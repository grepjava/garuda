//===----------------------------------------------------------------------===//
// One HTTP/3 connection: what the endpoint keeps on top of a QUIC connection.
//
// Most of what HTTP/2 needed a framing layer for, QUIC already does. There is
// no stream identifier in a frame, no flow control, no priority and no
// RST_STREAM: a frame belongs to the stream it arrived on, and the rest is the
// transport's business. What is left is a request on a bidirectional stream,
// headers compressed with QPACK, and a handful of unidirectional streams
// carrying settings and compressor state.
//
// The unidirectional streams are the awkward part, because a stream's type is
// its first varint and a stream can be opened long before anything is sent on
// it. A type nobody recognises is not an error -- it is how extensions arrive
// -- and the peer is told to stop sending on it.
//
// QPACK runs with a dynamic table of capacity zero, which is a promise as much
// as a limit: no header block on the connection ever waits for another stream,
// the head-of-line blocking HTTP/3 exists to remove. It also means encoding
// needs no state, so a request's task encodes its own answer.
//
// Everything here is the endpoint task's alone (HTTP3.swift), but for what a
// stream shares with its task, under the endpoint's lock (HTTP3Stream.swift).
// The defences are Garuda 1's: the frame and header limits, the critical
// streams, and the rapid-reset defence (CVE-2023-44487's shape over QUIC),
// which bounds the ratio of requests cancelled to requests answered.
//===----------------------------------------------------------------------===//

import VegaWire
@_spi(Garuda) import VegaHTTP3Core
@_spi(Garuda) import VegaQUICCore
import GarudaWire
import Synchronization
import Vega

final class H3Connection {
    unowned(unsafe) let endpoint: QUICEndpoint
    let quic: QUICConnectionState
    /// Where the peer is, and which of our addresses it wrote to: what the
    /// connection's datagrams are sent to and from.
    var peer: SocketAddress
    var local: SocketAddress?
    /// Other addresses packets have come from, by the transport's path
    /// identifier for each: where a move would go, or a probe came from.
    var paths: [(id: Int, peer: SocketAddress, local: SocketAddress?)] = []
    var nextPathID = 1
    let localCID: QUICConnectionID
    let originalDCID: QUICConnectionID
    /// On the endpoint's list of connections to look at.
    var touched = false
    /// On the endpoint's dirty-flush list.
    var inFlushDirty = false
    /// On the endpoint's dirty-reap list.
    var inReapDirty = false
    /// Index in `endpoint.live` for O(1) swap-remove.
    var liveIndex = -1
    /// Index in `endpoint.timerHeap`, or -1 when not scheduled.
    var timerHeapIndex = -1
    /// Deadline currently stored in `endpoint.timerHeap`.
    var timerDeadlineMs: UInt64 = .max

    // MARK: HTTP/3

    /// The handshake finished and the control streams are open.
    var began = false
    /// The connection has ended, as far as its requests are concerned.
    var closed = false
    /// The peer's address, as every request on the connection reports it.
    var remote = SocketPeer.none
    var decoder = QPACKDecoder()
    /// Cookie crumbs being joined.
    var cookies = ByteBuffer()

    /// Our unidirectional streams; `UInt64.max` until opened.
    var controlOut = UInt64.max
    var encoderOut = UInt64.max
    var decoderOut = UInt64.max
    /// The peer's, so a second of any kind can be refused.
    var peerControl = UInt64.max
    var peerEncoder = UInt64.max
    var peerDecoder = UInt64.max
    var settingsSeen = false

    /// Request streams the endpoint is not done with.
    var streams: [UInt64: H3Stream] = [:]
    var spare: [H3Stream] = []
    /// Every stream made, so they live as long as the connection.
    var made: [H3Stream] = []
    /// Request tasks running.
    var tasks = 0
    /// How many requests this peer may still cancel before it has had any
    /// answered.
    var resetBudget: Int
    /// The highest request stream taken, or -1.
    var highestRequest: Int64 = -1
    /// GOAWAY was sent: requests on this stream or later are refused.
    var goawayID = UInt64.max

    // MARK: WebTransport (HTTP3WebTransport.swift)

    /// Live sessions, by the identifier of their CONNECT stream.
    var sessions: [UInt64: WTSession] = [:]
    /// The streams that belong to them, ours and the peer's.
    var wtStreams: [UInt64: WTStream] = [:]
    /// Streams that named a session not seen yet: their prefix is read,
    /// what follows waits on the stream.
    var orphans: [UInt64: (session: UInt64, bidirectional: Bool, prefix: UInt64)] = [:]
    /// The largest datagram the peer takes, within what a packet carries;
    /// 0 when it takes none. Set as the connection begins.
    var datagramPayload = 0
    /// Under the endpoint's lock: sessions whose handler is running, the
    /// streams handlers have reserved and not yet had opened, the next index
    /// of each kind to reserve, and the peer's limit on each.
    @exclusivity(unchecked) var sessionCount = 0
    @exclusivity(unchecked) var opening: [WTStream] = []
    @exclusivity(unchecked) var nextLocalUni: UInt64 = 0
    @exclusivity(unchecked) var nextLocalBidi: UInt64 = 0
    @exclusivity(unchecked) var localLimitUni: UInt64 = 0
    @exclusivity(unchecked) var localLimitBidi: UInt64 = 0

    init(endpoint: QUICEndpoint, quic: QUICConnectionState, peer: SocketAddress, local: SocketAddress?,
         localCID: QUICConnectionID, originalDCID: QUICConnectionID) {
        self.endpoint = endpoint
        self.quic = quic
        self.peer = peer
        self.local = local
        self.localCID = localCID
        self.originalDCID = originalDCID
        resetBudget = endpoint.settings.resetBudget
        decoder.maximumFieldSectionSize = endpoint.settings.maxHeadSize
    }

    deinit {
        decoder.destroy()
        cookies.destroy()
    }

    var settings: HTTP3Limits { endpoint.settings }

    /// The most other addresses remembered: the transport keeps fewer.
    static let maxPaths = 8

    /// The path identifier for `address`, and whether it was made now.
    func path(for address: SocketAddress, local: SocketAddress?) -> (id: Int, made: Bool) {
        if let known = paths.first(where: { $0.peer == address }) { return (known.id, false) }
        if paths.count == H3Connection.maxPaths { paths.removeFirst() }
        let id = nextPathID
        nextPathID &+= 1
        paths.append((id, address, local))
        return (id, true)
    }

    func forgetPath(_ id: Int) {
        paths.removeAll { $0.id == id }
    }

    /// A connection error: CONNECTION_CLOSE with an HTTP/3 code.
    func fail(_ code: UInt64) {
        Log.debug("h3 connection error, code \(code)")
        quic.close(code, application: true)
    }

    // MARK: - Events

    /// Handles what the transport reported since the last look.
    func handleEvents(nowMs now: UInt64) {
        quic.drainEvents { event in
            switch event.kind {
            case .handshakeComplete:
                begin()
            case .streamReadable, .streamFinished:
                guard began, !closed else { return }
                let id = event.streamID
                // A WebTransport session's stream is bytes past its prefix.
                if !wtStreams.isEmpty, let st = wtStreams[id] { return readWT(st) }
                if QUICStreamKind.isServerInitiated(id) { return }
                if QUICStreamKind.isUnidirectional(id) {
                    readUnidirectional(id)
                } else {
                    readRequest(id, nowMs: now)
                }
            case .streamReset, .stopSending:
                guard began, !closed else { return }
                aborted(event.streamID, code: event.code, stop: event.kind == .stopSending)
            case .streamWritable:
                if let s = streams[event.streamID] {
                    pump(s)
                } else if !wtStreams.isEmpty, let st = wtStreams[event.streamID] {
                    pumpWT(st)
                }
            case .datagram:
                // WebTransport's.
                guard began, !closed else {
                    quic.incomingDatagrams.removeAll(keepingCapacity: true)
                    return
                }
                receiveDatagrams()
            case .closed:
                closeHTTP()
            case .pathValidated:
                // The peer has moved, and proved it: what is sent goes there
                // now.
                guard let moved = paths.first(where: { $0.id == Int(event.code) }) else { return }
                let portOnly = moved.peer.host == peer.host
                peer = moved.peer
                local = moved.local
                paths.removeAll()
                quic.movedToValidatedPath(portOnly: portOnly)
            case .pathFailed:
                forgetPath(Int(event.code))
            }
        }
        if !quic.events.isEmpty { endpoint.touch(self) }
        // MAX_STREAMS may have raised what handlers can open.
        if !sessions.isEmpty { refreshStreamLimits() }
    }

    // MARK: - Setting up

    /// The handshake is done: open our unidirectional streams and say what
    /// we accept.
    func begin() {
        guard !began else { return }
        // Only h3 is served. Anything else negotiated is a protocol this
        // server does not speak, and the transport says so.
        if quic.selectedALPN != h3ALPN {
            fail(HTTP3ErrorCode.generalProtocolError.rawValue)
            return
        }
        began = true
        remote = SocketPeer(address: peer.host, port: peer.port ?? 0)
        guard let control = quic.openStream(unidirectional: true) else {
            fail(HTTP3ErrorCode.streamCreationError.rawValue)
            return
        }
        controlOut = control
        var out = ByteBuffer(capacity: 64)
        defer { out.destroy() }
        var body = ByteBuffer(capacity: 32)
        defer { body.destroy() }
        // A dynamic table capacity of zero, and so no stream ever blocked on
        // one; and the header limit HTTP/1 and HTTP/2 hold a request to.
        body.writeVarint(HTTP3Setting.qpackMaxTableCapacity)
        body.writeVarint(0)
        body.writeVarint(HTTP3Setting.qpackBlockedStreams)
        body.writeVarint(0)
        body.writeVarint(HTTP3Setting.maxFieldSectionSize)
        body.writeVarint(UInt64(settings.maxHeadSize))
        // Extended CONNECT (RFC 9220): what carries WebSockets and
        // WebTransport over HTTP/3.
        body.writeVarint(HTTP3Setting.enableConnectProtocol)
        body.writeVarint(1)
        if quic.peerAllowsDatagrams {
            body.writeVarint(HTTP3Setting.h3Datagram)
            body.writeVarint(1)
            // Offered only alongside datagrams. A WebTransport session whose
            // datagrams cannot be carried is a session that works differently
            // from the one the client asked for, and saying so up front is
            // better than discovering it a message in.
            body.writeVarint(HTTP3Setting.webTransportMaxSessions)
            body.writeVarint(UInt64(wtMaxSessions))
            body.writeVarint(HTTP3Setting.enableWebTransport)
            body.writeVarint(1)
            datagramPayload = min(quic.maxDatagramPayload, wtDatagramCeiling)
        }
        out.writeVarint(HTTP3StreamType.control)
        out.writeVarint(HTTP3FrameType.settings)
        out.writeVarint(UInt64(body.readableBytes))
        out.write(body.readPointer, body.readableBytes)
        quic.send(control, out.readPointer, out.readableBytes, fin: false)

        // The QPACK streams carry nothing from us -- nothing is ever
        // inserted -- but a peer is entitled to expect them to exist.
        if let id = quic.openStream(unidirectional: true) {
            encoderOut = id
            sendType(HTTP3StreamType.qpackEncoder, on: id)
        }
        if let id = quic.openStream(unidirectional: true) {
            decoderOut = id
            sendType(HTTP3StreamType.qpackDecoder, on: id)
        }
        // What WebTransport handlers may open from here on.
        let uni = quic.localStreamsOpened(unidirectional: true)
        let bidi = quic.localStreamsOpened(unidirectional: false)
        endpoint.lock.withLock { _ in
            nextLocalUni = uni
            nextLocalBidi = bidi
        }
        refreshStreamLimits()
        if endpoint.stopping { goaway() }
    }

    private func sendType(_ type: UInt64, on id: UInt64) {
        var head = ByteBuffer(capacity: 8)
        defer { head.destroy() }
        head.writeVarint(type)
        quic.send(id, head.readPointer, head.readableBytes, fin: false)
    }

    // MARK: - Unidirectional streams

    func readUnidirectional(_ id: UInt64) {
        guard let stream = quic.stream(id) else { return }
        // Held for a session not accepted yet.
        if !orphans.isEmpty && orphans[id] != nil { return }
        if stream.released {
            // One we told to stop: whatever is still arriving is dropped.
            stream.receive.ready.clear()
            return
        }
        if id != peerControl && id != peerEncoder && id != peerDecoder {
            // Its first bytes: the type. Nothing is consumed until the whole
            // varint is there, so a type split across packets simply waits.
            let available = stream.receive.ready.readableBytes
            if available == 0 {
                // Ended, or reset, before it said what it was.
                if stream.receive.finished { quic.releaseStream(id) }
                return
            }
            var r = QUICReader(UnsafePointer(stream.receive.ready.readPointer), available)
            guard let type = r.varint() else { return }
            if type == HTTP3StreamType.webTransport {
                // A WebTransport session's: its identifier follows the type,
                // and the two together are the whole prefix.
                guard let sessionID = r.varint() else {
                    if available >= 16 { fail(HTTP3ErrorCode.generalProtocolError.rawValue) }
                    return
                }
                stream.receive.ready.consume(r.offset)
                return adopt(id, sessionID: sessionID, bidirectional: false, prefix: r.offset)
            }
            stream.receive.ready.consume(r.offset)
            switch type {
            case HTTP3StreamType.control:
                if peerControl != .max { return fail(HTTP3ErrorCode.streamCreationError.rawValue) }
                peerControl = id
            case HTTP3StreamType.qpackEncoder:
                if peerEncoder != .max { return fail(HTTP3ErrorCode.streamCreationError.rawValue) }
                peerEncoder = id
            case HTTP3StreamType.qpackDecoder:
                if peerDecoder != .max { return fail(HTTP3ErrorCode.streamCreationError.rawValue) }
                peerDecoder = id
            case HTTP3StreamType.push:
                // Only a server pushes.
                return fail(HTTP3ErrorCode.streamCreationError.rawValue)
            default:
                // An extension's stream, or a reserved type: the peer is told
                // we are not interested rather than left waiting, and the
                // stream is let go of, so its credit comes back.
                stream.receive.ready.clear()
                quic.stopSending(id, code: HTTP3ErrorCode.streamCreationError.rawValue)
                quic.releaseStream(id)
                return
            }
        }
        if id == peerControl {
            readControl(stream)
        } else if id == peerEncoder {
            // With a table capacity of zero the peer has only one thing it
            // may say here: Set Dynamic Table Capacity to zero, 0x20 (RFC
            // 9204 section 4.3.1). Anything else is an error, not noise.
            let ready = stream.receive.ready
            for i in 0..<ready.readableBytes where ready.readPointer[i] != 0x20 {
                return fail(HTTP3ErrorCode.qpackEncoderStreamError.rawValue)
            }
            stream.receive.ready.clear()
        } else if id == peerDecoder {
            // Acknowledgements for a table we never fill.
            stream.receive.ready.clear()
        }
        guard !quic.isClosed && quic.status != .closing else { return }
        // A critical stream may not end while the connection lasts.
        if stream.receive.finished && stream.receive.ready.readableBytes == 0 {
            return fail(HTTP3ErrorCode.closedCriticalStream.rawValue)
        }
        quic.extendStreamWindow(id, consumed: stream.receive.received &- UInt64(stream.receive.ready.readableBytes))
    }

    private func readControl(_ stream: QUICStreamState) {
        while true {
            let available = stream.receive.ready.readableBytes
            if available == 0 { break }
            let base = UnsafePointer(stream.receive.ready.readPointer)
            var r = QUICReader(base, available)
            guard let type = r.varint(), let length = r.varintAsInt() else { break }
            // A control frame is read whole; none of ours is large, and a
            // peer's that is cannot be one we want.
            if length > 64 * 1024 { return fail(HTTP3ErrorCode.excessiveLoad.rawValue) }
            if r.remaining < length { break }
            let header = r.offset
            if !settingsSeen && type != HTTP3FrameType.settings { return fail(HTTP3ErrorCode.missingSettings.rawValue) }
            switch type {
            case HTTP3FrameType.settings:
                if settingsSeen { return fail(HTTP3ErrorCode.frameUnexpected.rawValue) }
                if !applySettings(base + header, length) { return }
                settingsSeen = true
            case HTTP3FrameType.goaway:
                // A client's GOAWAY limits pushes, which this server never
                // makes; its requests go on being answered.
                break
            case HTTP3FrameType.maxPushID, HTTP3FrameType.cancelPush:
                break
            case HTTP3FrameType.data, HTTP3FrameType.headers, HTTP3FrameType.pushPromise:
                // These belong on a request stream and nowhere else.
                return fail(HTTP3ErrorCode.frameUnexpected.rawValue)
            default:
                if HTTP3FrameType.isReservedFromHTTP2(type) { return fail(HTTP3ErrorCode.frameUnexpected.rawValue) }
                // Unknown types are skipped: that is how new frames deploy.
            }
            stream.receive.ready.consume(header &+ length)
        }
    }

    /// False when the settings were refused and the connection with them.
    private func applySettings(_ p: UnsafePointer<UInt8>, _ n: Int) -> Bool {
        var r = QUICReader(p, n)
        var seen: [UInt64] = []
        while !r.isEmpty {
            guard let id = r.varint(), let value = r.varint() else {
                fail(HTTP3ErrorCode.frameError.rawValue)
                return false
            }
            // HTTP/2's identifiers are reserved, and a setting may be given
            // once (RFC 9114 section 7.2.4).
            if HTTP3Setting.isReservedFromHTTP2(id) || seen.contains(id) {
                fail(HTTP3ErrorCode.settingsError.rawValue)
                return false
            }
            seen.append(id)
            switch id {
            case HTTP3Setting.enableConnectProtocol, HTTP3Setting.h3Datagram:
                if value > 1 {
                    fail(HTTP3ErrorCode.settingsError.rawValue)
                    return false
                }
            default:
                // The QPACK table the peer allows us is never used; the field
                // section size it takes is advisory; the rest is ignorable.
                break
            }
        }
        return true
    }

    // MARK: - Request streams

    /// Reads what arrived on request stream `id`.
    func readRequest(_ id: UInt64, nowMs now: UInt64) {
        guard let stream = quic.stream(id) else { return }
        if !orphans.isEmpty && orphans[id] != nil { return }
        if stream.released {
            // Answered, refused or cancelled: what still arrives is dropped.
            stream.receive.ready.clear()
            return
        }
        var s = streams[id]
        if let current = s, current.isTunnel && current.inbound == nil {
            // A WebTransport session's CONNECT stream: capsules.
            return readSession(current, stream)
        }
        if s == nil && stream.receive.ready.readableBytes > 0 {
            // A bidirectional stream that opens with WEBTRANSPORT_STREAM is
            // not a request. Nothing is consumed until both varints are here.
            let available = stream.receive.ready.readableBytes
            var r = QUICReader(UnsafePointer(stream.receive.ready.readPointer), available)
            if let type = r.varint(), type == HTTP3FrameType.webTransportStream {
                guard let sessionID = r.varint() else {
                    if available >= 16 { fail(HTTP3ErrorCode.frameError.rawValue) }
                    return
                }
                stream.receive.ready.consume(r.offset)
                return adopt(id, sessionID: sessionID, bidirectional: true, prefix: r.offset)
            }
        }
        reading: while true {
            let available = stream.receive.ready.readableBytes
            if available == 0 { break }
            // Mid-frame: DATA, or a frame being skipped, continues into
            // whatever arrived.
            if let current = s, current.frameRemaining > 0 {
                let take = min(current.frameRemaining, available)
                if current.frameType == HTTP3FrameType.data {
                    if !appendBody(current, stream.receive.ready.readPointer, take, nowMs: now) { return }
                }
                stream.receive.ready.consume(take)
                current.frameRemaining &-= take
                continue
            }
            let base = UnsafePointer(stream.receive.ready.readPointer)
            var r = QUICReader(base, available)
            guard let type = r.varint(), let length = r.varintAsInt() else {
                // Two varints are sixteen bytes at most.
                if available >= 16 { return fail(HTTP3ErrorCode.frameError.rawValue) }
                break
            }
            let header = r.offset
            if HTTP3FrameType.isReservedFromHTTP2(type) { return fail(HTTP3ErrorCode.frameUnexpected.rawValue) }
            switch type {
            case HTTP3FrameType.headers:
                // A header block is decoded whole -- QPACK has no way to
                // resume -- so one too large to take is refused rather than
                // waited for: its stream's window would never let it arrive.
                if length > settings.maxHeadSize &* 2 {
                    if let current = s { abort(current, code: HTTP3ErrorCode.excessiveLoad.rawValue) } else {
                        refuse(id, code: HTTP3ErrorCode.excessiveLoad.rawValue)
                    }
                    return
                }
                if available &- header < length { break reading }
                if let current = s {
                    // A second HEADERS is the trailer section, and the last
                    // thing on the stream: nothing downstream wants it, but
                    // it still has to decode.
                    if current.trailersSeen || !current.receiving && !current.refused && !current.isTunnel {
                        return fail(HTTP3ErrorCode.frameUnexpected.rawValue)
                    }
                    var decoded = true
                    var tooLarge = false
                    do {
                        try decoder.decode(base + header, length) { _ in }
                    } catch QPACKError.tooLarge {
                        tooLarge = true
                    } catch {
                        decoded = false
                    }
                    // Too large is the request's failing, as its head's is.
                    if tooLarge { return abort(current, code: HTTP3ErrorCode.excessiveLoad.rawValue) }
                    if !decoded { return fail(HTTP3ErrorCode.qpackDecompressionFailed.rawValue) }
                    current.trailersSeen = true
                    stream.receive.ready.consume(header &+ length)
                } else {
                    guard let started = beginRequest(id, base + header, length, nowMs: now), started.inTable else {
                        // Refused, answered at once (413), or the connection
                        // failed: the rest of the stream is nobody's.
                        stream.receive.ready.clear()
                        return
                    }
                    stream.receive.ready.consume(header &+ length)
                    s = started
                    // A WebTransport session's: what follows waits for it.
                    if started.isTunnel && started.inbound == nil { return }
                }
            case HTTP3FrameType.data:
                guard let current = s else { return fail(HTTP3ErrorCode.frameUnexpected.rawValue) }
                if current.trailersSeen { return fail(HTTP3ErrorCode.frameUnexpected.rawValue) }
                stream.receive.ready.consume(header)
                current.frameType = type
                current.frameRemaining = length
            case HTTP3FrameType.settings, HTTP3FrameType.goaway, HTTP3FrameType.maxPushID,
                 HTTP3FrameType.cancelPush, HTTP3FrameType.pushPromise:
                return fail(HTTP3ErrorCode.frameUnexpected.rawValue)
            default:
                // Unknown frame types are skipped, which is what makes new
                // frames deployable. Before the request, one is skipped only
                // whole, and one larger than the window could never be.
                if let current = s {
                    stream.receive.ready.consume(header)
                    current.frameType = type
                    current.frameRemaining = length
                } else if available &- header >= length {
                    stream.receive.ready.consume(header &+ length)
                } else {
                    if header &+ length > settings.streamWindow { return refuse(id, code: HTTP3ErrorCode.excessiveLoad.rawValue) }
                    break reading
                }
            }
        }
        guard let current = s else {
            // Ended without a request (RFC 9114 section 4.1): nothing, or a
            // frame the end cut short.
            if stream.receive.finished { refuse(id, code: HTTP3ErrorCode.requestIncomplete.rawValue) }
            return
        }
        guard current.inTable else { return }
        if current.isTunnel {
            // The client's FIN is its side of the tunnel ending.
            if stream.receive.finished && stream.receive.ready.readableBytes == 0 {
                if current.frameRemaining > 0 { return fail(HTTP3ErrorCode.frameError.rawValue) }
                current.inbound?.end()
            }
            if let inbound = current.inbound { extendTunnel(current, inbound) }
            return
        }
        // A frame the stream's end cut short (RFC 9114 section 7.1).
        if stream.receive.finished && stream.receive.ready.readableBytes > 0 { return fail(HTTP3ErrorCode.frameError.rawValue) }
        if stream.receive.finished && stream.receive.ready.readableBytes == 0 && (current.receiving || current.refused) {
            if current.frameRemaining > 0 { return fail(HTTP3ErrorCode.frameError.rawValue) }
            if current.refused {
                current.refused = false
                return
            }
            // RFC 9114 section 4.1.2: a body that disagrees with the length
            // it declared is malformed.
            let head = current.x.pointee.head
            if head.flags.contains(.hasContentLength) && head.contentLength != current.received {
                return abort(current, code: HTTP3ErrorCode.messageError.rawValue)
            }
            if current.streaming {
                current.receiving = false
                current.pipe?.end()
                return
            }
            run(current)
            return
        }
        if current.streaming, let pipe = current.pipe {
            extendBody(current, pipe)
        } else {
            extend(stream, current)
        }
    }

    /// Opens a streamed body's window by what its handler has read: what
    /// arrived and is still in the pipe holds it back.
    private func extendBody(_ s: H3Stream, _ pipe: BodyPipe) {
        guard s.receiving, let stream = quic.stream(s.id), !stream.released else { return }
        let held = UInt64(stream.receive.ready.readableBytes &+ pipe.held)
        let received = stream.receive.received
        quic.extendStreamWindow(s.id, consumed: received > held ? received &- held : 0)
    }

    /// Opens the stream's window by what has been read: the body is the
    /// handler's once it is here, so a byte buffered is a byte consumed, and
    /// the body limit bounds the buffer.
    private func extend(_ stream: QUICStreamState, _ s: H3Stream?) {
        guard let s, s.receiving || s.refused else { return }
        quic.extendStreamWindow(s.id, consumed: stream.receive.received &- UInt64(stream.receive.ready.readableBytes))
    }

    /// Takes body bytes. False when the stream has been ended for them.
    private func appendBody(_ s: H3Stream, _ p: UnsafePointer<UInt8>, _ n: Int, nowMs now: UInt64) -> Bool {
        s.lastActivity = now
        if s.isTunnel {
            // A WebSocket's frames, for its task as they come; the exchange
            // is the task's now.
            s.inbound?.deliver(p, n)
            return true
        }
        s.received &+= n
        let head = s.x.pointee.head
        if head.flags.contains(.hasContentLength) && s.received > head.contentLength {
            abort(s, code: HTTP3ErrorCode.messageError.rawValue)
            return false
        }
        if s.streaming, let pipe = s.pipe {
            // Its handler's, as they come. Past the limit the rest is
            // counted and dropped, and the reader throws `tooLarge`.
            if s.received > s.bodyLimit {
                pipe.fail(.tooLarge)
            } else {
                _ = pipe.deliver(p, n, spent: n)
            }
            return true
        }
        // Answered already: the bytes are counted and checked, and dropped.
        if s.refused || !s.receiving { return true }
        // Cumulative: the limit is on the upload. The 413 may have ended the
        // stream already, and taken what was buffered on it.
        if s.received > s.bodyLimit {
            refuseBody(s)
            return s.inTable
        }
        if n > 0 { s.body.write(p, n) }
        return true
    }

    /// Fills a stream for the request in `block`. Nil when it was refused,
    /// or the connection failed.
    private func beginRequest(_ id: UInt64, _ block: UnsafePointer<UInt8>, _ length: Int,
                              nowMs now: UInt64) -> H3Stream? {
        // After GOAWAY, a request it said would not be served is not.
        if id >= goawayID || endpoint.stopping && goawayID == .max {
            refuse(id, code: HTTP3ErrorCode.requestRejected.rawValue)
            return nil
        }
        let s = take(id)
        var tooLarge = false
        let outcome = buildRequestHead(s.x, into: &s.head, cookies: &cookies, limits: endpoint.limits,
                                       acceptsConnectProtocol: true, major: 3) { field throws in
            do {
                try decoder.decode(block, length, field)
            } catch QPACKError.tooLarge {
                tooLarge = true
                throw QPACKError.tooLarge
            }
        }
        switch outcome {
        case .compression where tooLarge:
            // Past the field section size. With no dynamic table there is no
            // compressor state to lose, so it is this request's failing, not
            // the connection's: answered 431, as on HTTP/1.1, and whatever
            // follows on the stream dropped.
            streams[id] = s
            s.inTable = true
            if Int64(id) > highestRequest { highestRequest = Int64(id) }
            s.refused = true
            s.x.pointee.answer(431, nil, 0)
            endpoint.frameWhole(s, headParsed: false)
            endpoint.lock.withLock { _ in s.answerReady = true }
            pump(s)
            return s
        case .compression:
            recycle(s)
            fail(HTTP3ErrorCode.qpackDecompressionFailed.rawValue)
            return nil
        case .malformed:
            recycle(s)
            refuse(id, code: HTTP3ErrorCode.messageError.rawValue)
            return nil
        case .ok:
            break
        }
        if let root = endpoint.app.rootPath { stripRootPath(s.x, root) }
        streams[id] = s
        s.inTable = true
        if Int64(id) > highestRequest { highestRequest = Int64(id) }
        s.receiving = true
        s.lastActivity = now
        switch s.x.pointee.connectProtocol {
        case .none:
            break
        case .other:
            // An extended CONNECT for a protocol nothing here speaks.
            answerNow(s, status: 501)
            return s
        case .websocket, .webtransport:
            // The stream stays open as the tunnel it asks for, so waiting
            // for the end of its body would wait for ever: it is dispatched
            // now.
            runTunnel(s)
            return s
        }
        let app = endpoint.app
        let rule = app.hasBodyLimits ? bodyRule(s.x, app, endpoint.limits, matched: &s.matched)
            : BodyRule(limit: endpoint.limits.maxBodySize)
        s.bodyLimit = rule.limit
        // A declared length past the limit is refused before a byte of the
        // body is taken.
        let head = s.x.pointee.head
        if head.flags.contains(.hasContentLength) && head.contentLength > s.bodyLimit {
            refuseBody(s)
        } else if rule.streamed {
            runStreamed(s)
        }
        return s
    }

    /// A stream for request `id`, kept or new.
    private func take(_ id: UInt64) -> H3Stream {
        let s: H3Stream
        if let kept = spare.popLast() {
            s = kept
            s.x.pointee.remote = remote
        } else {
            let limits = endpoint.limits
            s = H3Stream(connection: self, endpoint: endpoint, maxHeaders: limits.maxHeaders)
            s.x.pointee.application = Unmanaged.passUnretained(endpoint.app)
            s.x.pointee.secure = true
            s.x.pointee.serverFields = limits.quicFields
            s.x.pointee.trust = limits.trust
            s.x.pointee.site = limits.site
            s.x.pointee.compress = limits.compress
            s.x.pointee.compressMinimum = limits.compressMinimum
            s.x.pointee.websocketLimits = limits.websocket
            made.append(s)
        }
        s.id = id
        s.isSpare = false
        // --request-start-header: the HEADERS frame is the request arriving.
        if endpoint.limits.requestStart { s.x.pointee.requestStart = wallClockMicros() }
        s.inTable = false
        s.taskActive = false
        s.receiving = false
        s.refused = false
        s.trailersSeen = false
        s.frameType = 0
        s.frameRemaining = 0
        s.received = 0
        s.matched = -1
        s.sendEnded = false
        s.headSent = false
        s.bodySent = 0
        s.isTunnel = false
        s.inbound = nil
        s.liveSession = nil
        s.streaming = false
        endpoint.lock.withLock { _ in
            s.reset = false
            s.cancelRequested = false
            s.task = nil
            s.taskDone = false
            s.answerReady = false
            s.bodyLength = 0
            s.streamed = false
            s.staged.clear()
            s.bodyEnded = false
            s.bodyFailed = false
            s.failCode = HTTP3ErrorCode.internalError.rawValue
            s.wt = nil
        }
        s.x.pointee.reset()
        s.head.clear()
        // A buffer a large body grew is not kept for every later stream.
        if s.body.allocatedCapacity > 1 << 20 { s.body.destroy() } else { s.body.clear() }
        return s
    }

    /// A body past its limit: answered 413, as on HTTP/1.1, and the client
    /// then told to stop sending the rest (RFC 9114 section 4.1.2).
    private func refuseBody(_ s: H3Stream) {
        s.refused = true
        answerNow(s, status: 413)
    }

    /// Answers `s` here with `status` and no body, before any task has it.
    private func answerNow(_ s: H3Stream, status: Int) {
        s.receiving = false
        s.x.pointee.answer(status, nil, 0)
        endpoint.frameWhole(s)
        endpoint.lock.withLock { _ in s.answerReady = true }
        pump(s)
    }

    /// An extended CONNECT: its handler runs in a pooled task now -- never
    /// the endpoint's own, since it lasts as long as the tunnel -- and what
    /// follows the HEADERS is the tunnel's.
    private func runTunnel(_ s: H3Stream) {
        s.receiving = false
        s.isTunnel = true
        if s.x.pointee.connectProtocol == .websocket {
            s.inbound = H3Inbound(stream: s, window: settings.streamWindow)
        }
        s.taskActive = true
        tasks &+= 1
        endpoint.pool.run(s)
    }

    /// A request whose route reads its body as it arrives: its handler runs
    /// in a pooled task now -- never the endpoint's own, which feeds it --
    /// with the body still to come through the stream's pipe.
    private func runStreamed(_ s: H3Stream) {
        let pipe = s.pipe ?? BodyPipe(.h3(Unmanaged.passUnretained(s)))
        s.pipe = pipe
        pipe.begin(window: nil)
        s.streaming = true
        s.x.pointee.bodySource = pipe
        s.x.pointee.touchedStream = true
        s.taskActive = true
        tasks &+= 1
        endpoint.pool.run(s)
    }

    /// The request is whole: its handler runs in a pooled task.
    private func run(_ s: H3Stream) {
        s.receiving = false
        let x = s.x
        if s.body.readableBytes > 0 {
            x.pointee.body = UnsafePointer(s.body.readPointer)
            x.pointee.bodyCount = s.body.readableBytes
            x.pointee.bodyLimit = s.bodyLimit
        }
        s.taskActive = true
        tasks &+= 1
        if endpoint.runsInline(s) {
            endpoint.inline.append(s)
        } else {
            endpoint.pool.run(s)
        }
    }

    // MARK: - Cancellation

    /// The peer reset stream `id`, or asked us to stop sending on it.
    func aborted(_ id: UInt64, code: UInt64, stop: Bool) {
        if !wtStreams.isEmpty, let st = wtStreams[id] { return abortedWT(st, stop: stop) }
        if !orphans.isEmpty && orphans[id] != nil {
            // Held for a session that never came: nobody will read it.
            orphans[id] = nil
            return refuse(id, code: HTTP3ErrorCode.webTransportSessionGone.rawValue)
        }
        if id == peerControl || id == peerEncoder || id == peerDecoder {
            // A critical stream: losing it loses the connection.
            return fail(HTTP3ErrorCode.closedCriticalStream.rawValue)
        }
        guard QUICStreamKind.isBidirectional(id) && QUICStreamKind.isClientInitiated(id) else {
            // A unidirectional stream not yet typed, or one already let go.
            if QUICStreamKind.isClientInitiated(id), let stream = quic.stream(id), !stream.released {
                stream.receive.ready.clear()
                quic.releaseStream(id)
            }
            return
        }
        guard let stream = quic.stream(id), !stream.released else { return }
        let s = streams[id]
        if let s, s.sendEnded { return }
        // A WebTransport session's CONNECT stream: losing it loses the
        // session, which is no rapid reset.
        if let s, s.isTunnel && s.inbound == nil { return abort(s, code: HTTP3ErrorCode.requestCancelled.rawValue) }
        // The same accounting HTTP/2 keeps, for the same attack. A request
        // costs a header decode and a task whatever happens to it afterwards,
        // and cancelling it hands the stream credit straight back, so a peer
        // that only ever cancels could keep the server busy while never
        // holding more than one stream open. Each answered request buys one
        // cancellation back; a cancellation of a request already answered is
        // a race, not a reset, and is charged nothing.
        resetBudget &-= 1
        if resetBudget <= 0 {
            Log.warning("h3 peer cancelled far more requests than it completed")
            return fail(HTTP3ErrorCode.excessiveLoad.rawValue)
        }
        if let s {
            abort(s, code: HTTP3ErrorCode.requestCancelled.rawValue)
        } else {
            refuse(id, code: HTTP3ErrorCode.requestCancelled.rawValue)
        }
    }

    /// Ends `s` now, both ways, its task cancelled and its answer dropped.
    func abort(_ s: H3Stream, code: UInt64) {
        endpoint.lock.withLock { _ in
            s.reset = true
            // A handler reading its body learns of it from the body, which
            // hands over what arrived first; its task is left to store it.
            if !s.streaming { s.task?.cancel() }
            s.resumeWaiters(false)
        }
        s.inbound?.fail()
        if s.streaming { s.pipe?.fail(.incomplete) }
        if !s.sendEnded {
            s.sendEnded = true
            quic.resetStream(s.id, code: code)
        }
        if let stream = quic.stream(s.id), !stream.receive.finished {
            quic.stopSending(s.id, code: code)
        }
        quic.stream(s.id)?.receive.ready.clear()
        finish(s)
    }

    /// Refuses stream `id` before it has a request: reset, told to stop
    /// sending, and let go of.
    func refuse(_ id: UInt64, code: UInt64) {
        quic.resetStream(id, code: code)
        if let stream = quic.stream(id) {
            if !stream.receive.finished { quic.stopSending(id, code: code) }
            stream.receive.ready.clear()
        }
        quic.releaseStream(id)
    }

    /// The endpoint is done with `s`'s QUIC stream: let it go, so the
    /// transport can retire it and give the peer its credit back.
    private func finish(_ s: H3Stream) {
        guard s.inTable else { return }
        s.inTable = false
        streams[s.id] = nil
        // A WebTransport session lasts as long as its CONNECT stream.
        if s.isTunnel, let session = s.liveSession ?? endpoint.lock.withLock({ _ in s.wt }) {
            endSession(session)
        }
        quic.releaseStream(s.id)
        if !s.taskActive { recycle(s) }
    }

    private func recycle(_ s: H3Stream) {
        guard !s.isSpare else { return }
        s.isSpare = true
        s.inTable = false
        spare.append(s)
    }

    // MARK: - Answers

    /// A task posted `s`: an answer, body bytes, an end, or its own end.
    func posted(_ s: H3Stream) {
        let (done, session, cancelled) = endpoint.lock.withLock { _ -> (Bool, WTSession?, Bool) in
            s.queued = false
            let cancelled = s.cancelRequested
            s.cancelRequested = false
            return (s.taskDone, s.wt, cancelled)
        }
        // `RequestBody.cancel`: the stream is reset as cancelled.
        if cancelled && s.inTable && !closed { abort(s, code: HTTP3ErrorCode.requestCancelled.rawValue) }
        if done && s.taskActive {
            s.taskActive = false
            tasks &-= 1
        }
        if s.inTable && !closed {
            // A WebSocket's session took some of what arrived, or a handler
            // some of its body.
            if let inbound = s.inbound { extendTunnel(s, inbound) }
            if s.streaming, let pipe = s.pipe { extendBody(s, pipe) }
            // A WebTransport session's streams, and what it sent.
            if let session { serviceSession(session, on: s) }
            pump(s)
        } else if !s.inTable && !s.taskActive {
            recycle(s)
        }
        if quic.hasOutput || quic.hasProbes { endpoint.markFlushDirty(self) }
        if quic.isClosed { endpoint.markReapDirty(self) }
    }

    /// Moves what `s` has to send onto its QUIC stream, as far as the
    /// stream's send budget allows -- the rest goes as acknowledgements free
    /// room, which the transport reports as the stream being writable -- and
    /// ends the stream once everything has gone.
    func pump(_ s: H3Stream) {
        guard s.inTable, !s.sendEnded, let stream = quic.stream(s.id) else { return }
        var room = settings.sendBudget &- stream.send.data.readableBytes
        let low = settings.low
        let (whole, streamed, ended, failed, clear, code) = endpoint.lock.withLock {
            _ -> (Bool, Bool, Bool, Bool, Bool, UInt64) in
            let staged = s.staged.readableBytes
            if staged > 0 && room > 0 {
                let n = min(room, staged)
                quic.send(s.id, s.staged.readPointer, n, fin: false)
                s.staged.consume(n)
                room &-= n
                // Fallen to the low-water mark: its writers may go on.
                if s.staged.readableBytes <= low { s.resumeWaiters(true) }
            }
            return (s.answerReady, s.streamed, s.bodyEnded, s.bodyFailed, s.staged.readableBytes == 0, s.failCode)
        }
        guard clear else { return }
        if whole {
            if !s.headSent {
                s.headSent = true
                quic.send(s.id, s.outHead.readPointer, s.outHead.readableBytes, fin: false)
            }
            let length = s.bodyLength
            if s.bodySent < length && room > 0 {
                let n = min(room, length &- s.bodySent)
                if let held = s.x.pointee.heldBody {
                    held.withUnsafeBufferPointer { buf in
                        if let base = buf.baseAddress {
                            quic.send(s.id, base + s.bodySent, n, fin: false)
                        }
                    }
                } else {
                    quic.send(s.id, s.x.pointee.responseBody.readPointer + s.bodySent, n, fin: false)
                }
                s.bodySent &+= n
            }
            // A body short of its declared length is reset, not ended: a FIN
            // would tell the client the truncated body was all of it.
            if s.bodySent == length { endSend(s, resetCode: s.short ? HTTP3ErrorCode.internalError.rawValue : nil) }
        } else if streamed && ended {
            // A body cut off part-way cannot be ended honestly.
            endSend(s, resetCode: failed ? code : nil)
        }
    }

    /// The answer has gone: FIN, or a reset for one cut short.
    private func endSend(_ s: H3Stream, resetCode: UInt64?) {
        s.sendEnded = true
        if let resetCode {
            quic.resetStream(s.id, code: resetCode)
        } else {
            quic.send(s.id, emptyBlock, 0, fin: true)
            // An answered request earns back one cancellation.
            if resetBudget < settings.resetBudget { resetBudget &+= 1 }
        }
        // Answered before the request was whole: the client is told to stop
        // sending the rest, without calling it an error.
        if let stream = quic.stream(s.id), !stream.receive.finished {
            quic.stopSending(s.id, code: HTTP3ErrorCode.noError.rawValue)
            stream.receive.ready.clear()
        }
        finish(s)
    }

    // MARK: - Time and the end

    /// Once a second: a request body that stopped arriving is given up on,
    /// as an HTTP/1 request whose body stalls is.
    func tick(nowMs now: UInt64) {
        guard began, !closed else { return }
        let limit = settings.bodyTimeoutMs
        var stalled: [H3Stream] = []
        for s in streams.values where s.receiving && now &- s.lastActivity > limit {
            // A body its handler has not read yet: the window is what
            // stopped the client.
            if s.streaming, let pipe = s.pipe, pipe.held > 0 { continue }
            stalled.append(s)
        }
        for s in stalled { abort(s, code: HTTP3ErrorCode.requestIncomplete.rawValue) }
        if !stalled.isEmpty { endpoint.touch(self) }
    }

    /// Shutdown: GOAWAY naming the first request that will not be served.
    func goaway() {
        guard began, !closed, goawayID == .max, controlOut != .max else { return }
        let id = highestRequest < 0 ? 0 : UInt64(highestRequest) &+ 4
        goawayID = id
        var frame = ByteBuffer(capacity: 16)
        defer { frame.destroy() }
        frame.writeVarint(HTTP3FrameType.goaway)
        frame.writeVarint(UInt64(quicVarintLength(id)))
        frame.writeVarint(id)
        quic.send(controlOut, frame.readPointer, frame.readableBytes, fin: false)
        // WebTransport sessions end now, cleanly: their handlers return, and
        // the connection can close once they have.
        closeSessions()
    }

    /// While shutting down: closes the connection once it has nothing left
    /// to answer, or now when `force`.
    func closeIfDone(force: Bool) {
        guard quic.status != .closing else { return }
        if !began {
            // Still shaking hands: there is nothing to wait for.
            quic.close(0)
            return
        }
        if force || (streams.isEmpty && tasks == 0 && settled) {
            closeHTTP()
            quic.close(HTTP3ErrorCode.noError.rawValue, application: true)
        }
    }

    /// Everything sent has been acknowledged -- GOAWAY, and every answer --
    /// and no request is left on the transport: a close now cuts nothing
    /// off. (A closing connection sends nothing but its close.)
    private var settled: Bool {
        if controlOut != .max, let control = quic.stream(controlOut), control.send.data.readableBytes > 0 {
            return false
        }
        for (id, _) in quic.streams where QUICStreamKind.isBidirectional(id) { return false }
        return true
    }

    /// The connection is over for its requests: every one is cancelled, and
    /// nothing more is sent on any.
    func closeHTTP() {
        guard !closed else { return }
        closed = true
        let open = Array(streams.values)
        streams.removeAll()
        endpoint.lock.withLock { _ in
            for s in open {
                s.reset = true
                s.task?.cancel()
                s.resumeWaiters(false)
                s.wt?.endLocked()
            }
        }
        sessions.removeAll()
        wtStreams.removeAll()
        orphans.removeAll()
        for s in open {
            s.inbound?.fail()
            s.inTable = false
            s.sendEnded = true
            if !s.taskActive { recycle(s) }
        }
    }

    /// The endpoint is going away with the connection still open.
    func abandon() {
        closeHTTP()
    }
}

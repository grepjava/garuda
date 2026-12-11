//===----------------------------------------------------------------------===//
// The Date header.
//
// Every response carries one, and formatting it per response would cost a
// date conversion on every request. A process-wide 4-slot ring buffer formats
// the IMF-fixdate at most once per second across all workers; each connection
// keeps a lightweight `DateCache` handle with zero heap allocation and zero
// per-connection formatting.
//===----------------------------------------------------------------------===//

import Synchronization

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#elseif os(Windows)
import ucrt
#endif

/// Process-wide ring of 4 cache-line-aligned 64-byte formatted `Date: ...\r\n`
/// slots, rotated at most once per second. A slot returned to a reader stays
/// immutable for at least 3 full seconds, so readers never take a lock.
@usableFromInline
final class SharedDateRing: @unchecked Sendable {
    @usableFromInline static let shared = SharedDateRing()

    private static let slotStride = 64
    private static let slotCount = 4

    @usableFromInline let storage: UnsafeMutablePointer<UInt8>
    @usableFromInline let cachedSecond = Atomic<Int64>(Int64.min)
    @usableFromInline let cachedSlot = Atomic<Int>(0)
    private let refreshLock = Mutex<Int>(0)

    private init() {
        storage = .allocate(capacity: Self.slotStride * Self.slotCount)
        let prefix: StaticString = "Date: "
        for s in 0..<Self.slotCount {
            let base = storage + s * Self.slotStride
            for i in 0..<6 { base[i] = prefix.utf8Start[i] }
            base[35] = 13
            base[36] = 10
        }
        let now = DateCache.unixSeconds()
        DateCache.format(now, into: storage + 6)
        cachedSlot.store(0, ordering: .relaxed)
        cachedSecond.store(now, ordering: .releasing)
    }

    deinit {
        storage.deallocate()
    }

    @inline(__always)
    @usableFromInline
    func pointer(for now: Int64) -> UnsafePointer<UInt8> {
        if now == cachedSecond.load(ordering: .acquiring) {
            return UnsafePointer(storage + (cachedSlot.load(ordering: .relaxed) &* 64))
        }
        return refreshSlow(now)
    }

    @inline(never)
    private func refreshSlow(_ now: Int64) -> UnsafePointer<UInt8> {
        refreshLock.withLock { current in
            if now == cachedSecond.load(ordering: .relaxed) {
                return UnsafePointer(storage + (current &* Self.slotStride))
            }
            let next = (current &+ 1) & (Self.slotCount &- 1)
            let base = storage + (next &* Self.slotStride)
            DateCache.format(now, into: base + 6)
            current = next
            cachedSlot.store(next, ordering: .relaxed)
            cachedSecond.store(now, ordering: .releasing)
            return UnsafePointer(base)
        }
    }
}

/// `Sun, 06 Nov 1994 08:49:37 GMT`: RFC 9110's IMF-fixdate, 29 bytes, stored
/// inside a pre-framed 37-byte `Date: <29 bytes>\r\n` header line.
public struct DateCache: ~Copyable {
    /// Pre-framed `Date: <29 bytes>\r\n` (37 bytes).
    public var headerBytes: UnsafePointer<UInt8>
    /// The 29-byte IMF-fixdate slice inside `headerBytes`.
    @inlinable public var bytes: UnsafePointer<UInt8> { headerBytes + 6 }
    @usableFromInline var lastSecond: Int64

    public init() {
        let now = DateCache.unixSeconds()
        self.lastSecond = now
        self.headerBytes = SharedDateRing.shared.pointer(for: now)
    }

    @inlinable public var count: Int { 29 }
    @inlinable public var headerCount: Int { 37 }

    /// Updates the pointer when the second has changed since the last call.
    @inlinable
    public mutating func refresh() {
        let now = DateCache.unixSeconds()
        if now != lastSecond {
            lastSecond = now
            headerBytes = SharedDateRing.shared.pointer(for: now)
        }
    }

    /// Seconds since the epoch, from the cheapest clock that has them.
    @inlinable
    public static func unixSeconds() -> Int64 {
        #if os(Linux)
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME_COARSE, &ts)
        return Int64(ts.tv_sec)
        #elseif canImport(Darwin)
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return Int64(ts.tv_sec)
        #else
        return Int64(time(nil))
        #endif
    }

    /// Writes the 29 bytes for `seconds` since the epoch at `out`.
    public static func format(_ seconds: Int64, into out: UnsafeMutablePointer<UInt8>) {
        let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
        let time = seconds - days * 86_400
        let (year, month, day) = CivilTime.date(days: days)
        // 1970-01-01 was a Thursday.
        let weekday = Int(((days % 7) + 11) % 7)
        let names: StaticString = "SunMonTueWedThuFriSat"
        let months: StaticString = "JanFebMarAprMayJunJulAugSepOctNovDec"
        func put(_ i: Int, _ b: UInt8) { out[i] = b }
        func two(_ i: Int, _ v: Int64) {
            out[i] = UInt8(48 + v / 10)
            out[i + 1] = UInt8(48 + v % 10)
        }
        for k in 0..<3 { put(k, names.utf8Start[weekday * 3 + k]) }
        put(3, 44); put(4, 32)                                  // ", "
        two(5, day)
        put(7, 32)
        for k in 0..<3 { put(8 + k, months.utf8Start[Int(month - 1) * 3 + k]) }
        put(11, 32)
        let y = max(0, min(9999, year))
        two(12, y / 100)
        two(14, y % 100)
        put(16, 32)
        two(17, time / 3600)
        put(19, 58)
        two(20, time / 60 % 60)
        put(22, 58)
        two(23, time % 60)
        put(25, 32); put(26, 71); put(27, 77); put(28, 84)      // " GMT"
    }
}

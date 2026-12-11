//===----------------------------------------------------------------------===//
// Shard state and lifecycle: what each shard builds before it serves, and
// what it does when it stops.
//
//     app.state { shard in try await PostgresPool.connect(url) }
//     app.onShardStart { start in
//         try await start.state(PostgresPool.self).migrate(migrations)
//     }
//     app.get("/user/:id") { (id: Path<Int>, db: State<PostgresPool>) in … }
//===----------------------------------------------------------------------===//

import Synchronization

/// The shard a factory or hook runs in.
public struct ShardInfo: Sendable {
    /// 0 for the first shard, and so on; 0 when serving in one process.
    public let index: Int
    /// How many shards the server has.
    public let count: Int
    /// The shard's worker threads.
    public let threads: Int

    public init(index: Int, count: Int, threads: Int) {
        self.index = index
        self.count = count
        self.threads = threads
    }
}

/// What a start or stop hook is handed: the shard, and its state.
public struct ShardContext: Sendable {
    public let shard: ShardInfo
    let services: ServiceTable

    /// What `app.state` built for `Value` in this shard.
    public func state<Value>(_ type: Value.Type) throws(HTTPError) -> Value {
        guard let value = services.find(Value.self) else { throw missingState(Value.self) }
        return value
    }
}

// MARK: - Registering

extension Application {
    /// Builds a value in each shard, before it accepts anything, for handlers
    /// that ask for `State<Value>` and middleware that calls `request.state`.
    public func state<Value: Sendable>(
        _ make: @escaping @Sendable (_ start: ShardContext) async throws -> Value,
        shutdown: (@Sendable (Value) async -> Void)? = nil
    ) {
        precondition(compiledApplication == nil, "state added after the application was compiled")
        let key = ObjectIdentifier(Value.self)
        precondition(!stateFactories.contains { $0.key == key },
                     "app.state registered \(Value.self) twice; one type is one value")
        var stop: (@Sendable (any Sendable) async -> Void)?
        if let shutdown {
            stop = { stored in
                if let value = stored as? Value { await shutdown(value) }
            }
        }
        let build: @Sendable (ShardContext) async throws -> (any Sendable, AnyObject) = { start in
            let v = try await make(start)
            return (v, TypedServiceBox(v))
        }
        stateFactories.append(StateFactory(key: key, name: "\(Value.self)", make: build, shutdown: stop))
    }

    /// Runs in each shard once its state is built and before it accepts a
    /// connection: a schema to migrate, a cache to warm. Hooks run in the
    /// order added; one that throws stops the shard.
    public func onShardStart(_ hook: @escaping @Sendable (_ start: ShardContext) async throws -> Void) {
        precondition(compiledApplication == nil, "hook added after the application was compiled")
        startHooks.append(hook)
    }

    /// Runs in each shard when it has stopped serving -- the requests in
    /// progress answered -- and before its state is shut down. Hooks run in
    /// the reverse of the order added.
    public func onShardStop(_ hook: @escaping @Sendable (_ stop: ShardContext) async -> Void) {
        precondition(compiledApplication == nil, "hook added after the application was compiled")
        stopHooks.append(hook)
    }
}

/// One `app.state` registration.
struct StateFactory: Sendable {
    let key: ObjectIdentifier
    let name: String
    let make: @Sendable (ShardContext) async throws -> (any Sendable, AnyObject)
    let shutdown: (@Sendable (any Sendable) async -> Void)?
}

/// Typed box allowing O(1) slot loads with zero existential dynamic cast.
final class TypedServiceBox<Value: Sendable>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

// MARK: - Building and finding

/// A shard's state by type: written while the shard starts, only read after.
final class ServiceTable: @unchecked Sendable {
    private var keys: UnsafeMutablePointer<ObjectIdentifier>
    private var values: UnsafeMutablePointer<any Sendable>
    private var boxes: UnsafeMutablePointer<AnyObject>
    private(set) var count = 0
    private var capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        keys = .allocate(capacity: self.capacity)
        values = .allocate(capacity: self.capacity)
        boxes = .allocate(capacity: self.capacity)
    }

    deinit {
        values.deinitialize(count: count)
        values.deallocate()
        boxes.deinitialize(count: count)
        boxes.deallocate()
        keys.deallocate()
    }

    /// Adds a value. Only while the shard starts, from one task.
    func add(_ key: ObjectIdentifier, _ value: any Sendable, box: AnyObject) {
        precondition(count < capacity, "more state than was registered")
        (keys + count).initialize(to: key)
        (values + count).initialize(to: value)
        (boxes + count).initialize(to: box)
        count += 1
    }

    @inline(__always)
    func slot(of key: ObjectIdentifier) -> Int {
        var i = 0
        while i < count {
            if keys[i] == key { return i }
            i &+= 1
        }
        return -1
    }

    @inline(__always)
    func value<Value: Sendable>(_ type: Value.Type, at slot: Int) -> Value {
        unsafeDowncast(boxes[slot], to: TypedServiceBox<Value>.self).value
    }

    @inline(__always)
    func find<Value>(_ type: Value.Type) -> Value? {
        let key = ObjectIdentifier(type)
        var i = 0
        while i < count {
            if keys[i] == key { return values[i] as? Value }
            i &+= 1
        }
        return nil
    }

    func value(at index: Int) -> (ObjectIdentifier, any Sendable) {
        (keys[index], values[index])
    }
}

extension CompiledApplication {
    /// Builds the state and runs the start hooks, in this shard. Throws what
    /// a factory or hook throws.
    func startShard(_ shard: ShardInfo) async throws {
        let context = ShardContext(shard: shard, services: services)
        startTracing()
        for factory in stateFactories {
            do {
                let (value, box) = try await factory.make(context)
                services.add(factory.key, value, box: box)
            } catch {
                throw ShardStartError(what: "app.state for \(factory.name)", error: error)
            }
        }
        for (i, hook) in startHooks.enumerated() {
            do {
                try await hook(context)
            } catch {
                throw ShardStartError(what: "onShardStart hook \(i + 1)", error: error)
            }
        }
        makeShardTracer(shard)
        startScheduledJobs(context)
    }

    /// Runs the stop hooks, then shuts the state down, newest first.
    func stopShard(_ shard: ShardInfo) async {
        let context = ShardContext(shard: shard, services: services)
        await stopScheduledJobs()
        for hook in stopHooks.reversed() { await hook(context) }
        for i in stride(from: services.count - 1, through: 0, by: -1) {
            let (key, value) = services.value(at: i)
            if let factory = stateFactories.first(where: { $0.key == key }), let shutdown = factory.shutdown {
                await shutdown(value)
            }
        }
    }
}

/// A shard that could not start, and why.
struct ShardStartError: Error, CustomStringConvertible {
    let what: String
    let error: any Error
    var description: String { "\(what) failed: \(error)" }
}

func missingState(_ type: Any.Type) -> HTTPError {
    HTTPError(.internalServerError, "no \(type) was registered with app.state")
}

/// Per-route cached slot index into `ServiceTable`. Resolved once on first request.
final class StateSlotCache: @unchecked Sendable {
    let slot = Atomic<Int>(-1)
}

// MARK: - Reaching it from a request

/// A value the shard built at start-up, asked for by its type:
///
///     app.get("/user/:id") { (id: Path<Int>, db: State<Database>) in … }
public struct State<Value: Sendable>: RequestExtractor, Sendable {
    public var value: Value

    public init(_ value: Value) {
        self.value = value
    }

    public static func extract(from request: borrowing Request, parameter: inout Int) async throws -> Self {
        State(try request.state(Value.self))
    }
}

extension State: PreparedRequestExtractor {
    @usableFromInline
    static func prepareSyncExtractor() -> (@Sendable (borrowing Request, inout Int, UnsafeMutableRawPointer) throws -> Void)? {
        let cache = StateSlotCache()
        let key = ObjectIdentifier(Value.self)
        return { request, _, out in
            let v: Value = try request.stateAtCachedSlot(Value.self, key: key, cache: cache)
            out.assumingMemoryBound(to: State<Value>.self).initialize(to: State(v))
        }
    }
}

protocol StateRequiring {
    static var requiredStateType: Any.Type { get }
}

extension State: StateRequiring {
    static var requiredStateType: Any.Type { Value.self }
}

/// The state type `E` requires, if any.
@usableFromInline
func requiredState<E: RequestExtractor>(_ type: E.Type) -> [Any.Type] {
    (type as? any StateRequiring.Type).map { [$0.requiredStateType] } ?? []
}

extension Request {
    /// What `app.state` built for `Value` in this shard: for middleware,
    /// which takes no extractors.
    public func state<Value>(_ type: Value.Type) throws(HTTPError) -> Value {
        guard let app = exchange.pointee.application,
              let value = app._withUnsafeGuaranteedRef({ $0.services.find(Value.self) }) else {
            throw missingState(Value.self)
        }
        return value
    }

    @inline(__always)
    func stateAtCachedSlot<Value: Sendable>(
        _ type: Value.Type, key: ObjectIdentifier, cache: StateSlotCache
    ) throws(HTTPError) -> Value {
        guard let app = exchange.pointee.application else { throw missingState(Value.self) }
        let s = cache.slot.load(ordering: .relaxed)
        if s >= 0 {
            return app._withUnsafeGuaranteedRef { compiled in
                if s < compiled.services.count {
                    return compiled.services.value(Value.self, at: s)
                }
                return nil
            } ?? {
                // Should never happen unless reused across a different app; fall back cleanly.
                let found = app._withUnsafeGuaranteedRef { $0.services.find(Value.self) }
                return found!
            }()
        }
        let resolved = app._withUnsafeGuaranteedRef { $0.services.slot(of: key) }
        guard resolved >= 0 else { throw missingState(Value.self) }
        cache.slot.store(resolved, ordering: .relaxed)
        return app._withUnsafeGuaranteedRef { $0.services.value(Value.self, at: resolved) }
    }
}

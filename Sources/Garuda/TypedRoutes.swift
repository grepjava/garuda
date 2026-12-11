//===----------------------------------------------------------------------===//
// Typed routes: handlers that declare their inputs and return their answers.
//
//     app.get("/user/:id") { (id: Path<Int>) in JSON(user(id.value)) }
//     app.post("/order") { (order: Body<Order>) in (HTTPStatus.created, JSON(receipt)) }
//
// Fixed-arity overloads (0..3 extractors) stay `nonisolated(nonsending)` to
// avoid the `@concurrent` executor hop workaround required by Swift 6.3
// parameter packs, and pre-resolve synchronous extractors and response writers
// once at route registration time so per-request dispatch avoids async witness
// hops and metadata table lookups.
//===----------------------------------------------------------------------===//

import GarudaWire

extension RouteBuilder {
    // MARK: - 0 extractors (nonisolated(nonsending), zero executor hop)

    @inlinable @discardableResult
    public func on<R: ResponseConvertible>(
        _ method: HTTPMethod, _ pattern: String,
        _ handler: @escaping @Sendable () async throws -> R
    ) -> OpenAPIOperation {
        let writeR = prepareResponseWriter(R.self)
        if let writeR {
            on(method, pattern) { _, response in
                try writeR(try await handler(), response)
            }
        } else {
            on(method, pattern) { _, response in
                try await handler().write(to: response)
            }
        }
        noteRoute(method, pattern, pathParameters: 0, states: [])
        let operation = OpenAPIOperation(method, pattern)
        operation.describeResponse(R.self)
        document(operation)
        return operation
    }

    // MARK: - 1 extractor (nonisolated(nonsending), sync extractor fast path)

    @inlinable @discardableResult
    public func on<E0: RequestExtractor, R: ResponseConvertible>(
        _ method: HTTPMethod, _ pattern: String,
        _ handler: @escaping @Sendable (E0) async throws -> R
    ) -> OpenAPIOperation {
        let sync0 = prepareSyncExtractor(E0.self)
        let writeR = prepareResponseWriter(R.self)
        if let sync0 {
            if let writeR {
                on(method, pattern) { request, response in
                    var parameter = 0
                    let v0 = try sync0(request, &parameter)
                    try writeR(try await handler(v0), response)
                }
            } else {
                on(method, pattern) { request, response in
                    var parameter = 0
                    let v0 = try sync0(request, &parameter)
                    try await handler(v0).write(to: response)
                }
            }
        } else {
            on(method, pattern) { request, response in
                var parameter = 0
                let v0 = try await E0.extract(from: request, parameter: &parameter)
                let res = try await handler(v0)
                if let writeR { try writeR(res, response) } else { try res.write(to: response) }
            }
        }
        noteRoute(method, pattern, pathParameters: pathClaims(E0.self), states: requiredState(E0.self))
        let operation = OpenAPIOperation(method, pattern)
        operation.describeExtractor(E0.self)
        operation.describeResponse(R.self)
        document(operation)
        return operation
    }

    // MARK: - 2 extractors (nonisolated(nonsending), sync extractor fast path)

    @inlinable @discardableResult
    public func on<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(
        _ method: HTTPMethod, _ pattern: String,
        _ handler: @escaping @Sendable (E0, E1) async throws -> R
    ) -> OpenAPIOperation {
        let sync0 = prepareSyncExtractor(E0.self)
        let sync1 = prepareSyncExtractor(E1.self)
        let writeR = prepareResponseWriter(R.self)
        if let sync0, let sync1 {
            if let writeR {
                on(method, pattern) { request, response in
                    var parameter = 0
                    let v0 = try sync0(request, &parameter)
                    let v1 = try sync1(request, &parameter)
                    try writeR(try await handler(v0, v1), response)
                }
            } else {
                on(method, pattern) { request, response in
                    var parameter = 0
                    let v0 = try sync0(request, &parameter)
                    let v1 = try sync1(request, &parameter)
                    try await handler(v0, v1).write(to: response)
                }
            }
        } else {
            on(method, pattern) { request, response in
                var parameter = 0
                let v0 = if let sync0 { try sync0(request, &parameter) }
                         else { try await E0.extract(from: request, parameter: &parameter) }
                let v1 = if let sync1 { try sync1(request, &parameter) }
                         else { try await E1.extract(from: request, parameter: &parameter) }
                let res = try await handler(v0, v1)
                if let writeR { try writeR(res, response) } else { try res.write(to: response) }
            }
        }
        noteRoute(method, pattern,
                  pathParameters: pathClaims(E0.self) + pathClaims(E1.self),
                  states: requiredState(E0.self) + requiredState(E1.self))
        let operation = OpenAPIOperation(method, pattern)
        operation.describeExtractor(E0.self)
        operation.describeExtractor(E1.self)
        operation.describeResponse(R.self)
        document(operation)
        return operation
    }

    // MARK: - 3 extractors (nonisolated(nonsending), sync extractor fast path)

    @inlinable @discardableResult
    public func on<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(
        _ method: HTTPMethod, _ pattern: String,
        _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R
    ) -> OpenAPIOperation {
        let sync0 = prepareSyncExtractor(E0.self)
        let sync1 = prepareSyncExtractor(E1.self)
        let sync2 = prepareSyncExtractor(E2.self)
        let writeR = prepareResponseWriter(R.self)
        if let sync0, let sync1, let sync2 {
            if let writeR {
                on(method, pattern) { request, response in
                    var parameter = 0
                    let v0 = try sync0(request, &parameter)
                    let v1 = try sync1(request, &parameter)
                    let v2 = try sync2(request, &parameter)
                    try writeR(try await handler(v0, v1, v2), response)
                }
            } else {
                on(method, pattern) { request, response in
                    var parameter = 0
                    let v0 = try sync0(request, &parameter)
                    let v1 = try sync1(request, &parameter)
                    let v2 = try sync2(request, &parameter)
                    try await handler(v0, v1, v2).write(to: response)
                }
            }
        } else {
            on(method, pattern) { request, response in
                var parameter = 0
                let v0 = if let sync0 { try sync0(request, &parameter) }
                         else { try await E0.extract(from: request, parameter: &parameter) }
                let v1 = if let sync1 { try sync1(request, &parameter) }
                         else { try await E1.extract(from: request, parameter: &parameter) }
                let v2 = if let sync2 { try sync2(request, &parameter) }
                         else { try await E2.extract(from: request, parameter: &parameter) }
                let res = try await handler(v0, v1, v2)
                if let writeR { try writeR(res, response) } else { try res.write(to: response) }
            }
        }
        noteRoute(method, pattern,
                  pathParameters: pathClaims(E0.self) + pathClaims(E1.self) + pathClaims(E2.self),
                  states: requiredState(E0.self) + requiredState(E1.self) + requiredState(E2.self))
        let operation = OpenAPIOperation(method, pattern)
        operation.describeExtractor(E0.self)
        operation.describeExtractor(E1.self)
        operation.describeExtractor(E2.self)
        operation.describeResponse(R.self)
        document(operation)
        return operation
    }

    // MARK: - Variadic fallback (4+ extractors and generic pack forwarders such as `offload`)

    @inlinable @discardableResult
    public func on<each E: RequestExtractor, R: ResponseConvertible>(
        _ method: HTTPMethod, _ pattern: String,
        _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R
    ) -> OpenAPIOperation {
        on(method, pattern) { request, response in
            var parameter = 0
            let values = HandOver((repeat try await (each E).extract(from: request, parameter: &parameter)))
            try await callTyped(handler, values).value.write(to: response)
        }
        var claims = 0
        var states: [any Any.Type] = []
        repeat claims += pathClaims((each E).self)
        repeat states += requiredState((each E).self)
        noteRoute(method, pattern, pathParameters: claims, states: states)
        let operation = OpenAPIOperation(method, pattern)
        repeat operation.describeExtractor((each E).self)
        operation.describeResponse(R.self)
        document(operation)
        return operation
    }

    // MARK: - HTTP method shorthands (0..3 nonsending + 4+ variadic)

    @inlinable @discardableResult public func get<R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable () async throws -> R) -> OpenAPIOperation { on(.get, pattern, handler) }
    @inlinable @discardableResult public func get<E0: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0) async throws -> R) -> OpenAPIOperation { on(.get, pattern, handler) }
    @inlinable @discardableResult public func get<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1) async throws -> R) -> OpenAPIOperation { on(.get, pattern, handler) }
    @inlinable @discardableResult public func get<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R) -> OpenAPIOperation { on(.get, pattern, handler) }
    @inlinable @discardableResult public func get<each E: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R) -> OpenAPIOperation { on(.get, pattern, handler) }

    @inlinable @discardableResult public func head<R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable () async throws -> R) -> OpenAPIOperation { on(.head, pattern, handler) }
    @inlinable @discardableResult public func head<E0: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0) async throws -> R) -> OpenAPIOperation { on(.head, pattern, handler) }
    @inlinable @discardableResult public func head<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1) async throws -> R) -> OpenAPIOperation { on(.head, pattern, handler) }
    @inlinable @discardableResult public func head<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R) -> OpenAPIOperation { on(.head, pattern, handler) }
    @inlinable @discardableResult public func head<each E: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R) -> OpenAPIOperation { on(.head, pattern, handler) }

    @inlinable @discardableResult public func post<R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable () async throws -> R) -> OpenAPIOperation { on(.post, pattern, handler) }
    @inlinable @discardableResult public func post<E0: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0) async throws -> R) -> OpenAPIOperation { on(.post, pattern, handler) }
    @inlinable @discardableResult public func post<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1) async throws -> R) -> OpenAPIOperation { on(.post, pattern, handler) }
    @inlinable @discardableResult public func post<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R) -> OpenAPIOperation { on(.post, pattern, handler) }
    @inlinable @discardableResult public func post<each E: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R) -> OpenAPIOperation { on(.post, pattern, handler) }

    @inlinable @discardableResult public func put<R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable () async throws -> R) -> OpenAPIOperation { on(.put, pattern, handler) }
    @inlinable @discardableResult public func put<E0: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0) async throws -> R) -> OpenAPIOperation { on(.put, pattern, handler) }
    @inlinable @discardableResult public func put<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1) async throws -> R) -> OpenAPIOperation { on(.put, pattern, handler) }
    @inlinable @discardableResult public func put<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R) -> OpenAPIOperation { on(.put, pattern, handler) }
    @inlinable @discardableResult public func put<each E: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R) -> OpenAPIOperation { on(.put, pattern, handler) }

    @inlinable @discardableResult public func delete<R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable () async throws -> R) -> OpenAPIOperation { on(.delete, pattern, handler) }
    @inlinable @discardableResult public func delete<E0: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0) async throws -> R) -> OpenAPIOperation { on(.delete, pattern, handler) }
    @inlinable @discardableResult public func delete<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1) async throws -> R) -> OpenAPIOperation { on(.delete, pattern, handler) }
    @inlinable @discardableResult public func delete<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R) -> OpenAPIOperation { on(.delete, pattern, handler) }
    @inlinable @discardableResult public func delete<each E: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R) -> OpenAPIOperation { on(.delete, pattern, handler) }

    @inlinable @discardableResult public func patch<R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable () async throws -> R) -> OpenAPIOperation { on(.patch, pattern, handler) }
    @inlinable @discardableResult public func patch<E0: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0) async throws -> R) -> OpenAPIOperation { on(.patch, pattern, handler) }
    @inlinable @discardableResult public func patch<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1) async throws -> R) -> OpenAPIOperation { on(.patch, pattern, handler) }
    @inlinable @discardableResult public func patch<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R) -> OpenAPIOperation { on(.patch, pattern, handler) }
    @inlinable @discardableResult public func patch<each E: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R) -> OpenAPIOperation { on(.patch, pattern, handler) }

    @inlinable @discardableResult public func options<R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable () async throws -> R) -> OpenAPIOperation { on(.options, pattern, handler) }
    @inlinable @discardableResult public func options<E0: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0) async throws -> R) -> OpenAPIOperation { on(.options, pattern, handler) }
    @inlinable @discardableResult public func options<E0: RequestExtractor, E1: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1) async throws -> R) -> OpenAPIOperation { on(.options, pattern, handler) }
    @inlinable @discardableResult public func options<E0: RequestExtractor, E1: RequestExtractor, E2: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @Sendable (E0, E1, E2) async throws -> R) -> OpenAPIOperation { on(.options, pattern, handler) }
    @inlinable @discardableResult public func options<each E: RequestExtractor, R: ResponseConvertible>(_ pattern: String, _ handler: @escaping @concurrent @Sendable (repeat each E) async throws -> R) -> OpenAPIOperation { on(.options, pattern, handler) }
}

/// A typed handler's values on their way to it and its answer on the way
/// back, used by the 4+ parameter variadic fallback.
@usableFromInline
struct HandOver<T>: @unchecked Sendable {
    @usableFromInline var value: T
    @inlinable init(_ value: T) { self.value = value }
}

/// `handler` applied to the values (variadic fallback).
@inlinable @concurrent
func callTyped<each E, R>(
    _ handler: @concurrent @Sendable (repeat each E) async throws -> R,
    _ values: HandOver<(repeat each E)>
) async throws -> HandOver<R> {
    HandOver(try await handler(repeat each values.value))
}

/// 1 when `E` takes a path parameter by position.
@usableFromInline
func pathClaims<E: RequestExtractor>(_ type: E.Type) -> Int {
    type is any PathClaiming.Type ? 1 : 0
}

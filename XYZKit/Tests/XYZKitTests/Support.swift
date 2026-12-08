import Foundation
@testable import XYZKit

/// Stands in for the network. Each route is "METHOD /path" and answers with a handler,
/// so a test can return a fixture, an error, or hold the request open.
final class FakeTransport: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, Data)

    private let lock = NSLock()
    private var routes: [String: Handler] = [:]
    private var _requests: [URLRequest] = []
    private var inFlight = 0
    private var _maxInFlight = 0

    var requests: [URLRequest] { lock.withLock { _requests } }
    var maxInFlight: Int { lock.withLock { _maxInFlight } }

    func requestCount(_ route: String) -> Int {
        requests.count(where: { Self.route(of: $0) == route })
    }

    func stub(_ route: String, handler: @escaping Handler) {
        lock.withLock { routes[route] = handler }
    }

    func stub(_ route: String, status: Int = 200, fixture: String) {
        let data = Fixture.data(fixture)
        stub(route) { _ in (status, data) }
    }

    /// A streamed route (Quick Exec): the handler returns the status and the body's lines, which a test can feed live.
    typealias LinesHandler = @Sendable (URLRequest) async throws -> (Int, AsyncThrowingStream<String, Error>)
    private var lineRoutes: [String: LinesHandler] = [:]

    func stubLines(_ route: String, handler: @escaping LinesHandler) {
        lock.withLock { lineRoutes[route] = handler }
    }

    var transport: HTTPTransport {
        HTTPTransport { request in try await self.handle(request) } lines: { request in
            let route = Self.route(of: request)
            let handler = self.lock.withLock {
                self._requests.append(request)
                return self.lineRoutes[route]
            }
            guard let handler else { throw URLError(.unsupportedURL) }
            let (status, lines) = try await handler(request)
            return (lines, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
    }

    private func handle(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let route = Self.route(of: request)
        let handler = lock.withLock {
            _requests.append(request)
            inFlight += 1
            _maxInFlight = max(_maxInFlight, inFlight)
            return routes[route]
        }
        defer { lock.withLock { inFlight -= 1 } }
        guard let handler else { throw URLError(.unsupportedURL) }
        let (status, body) = try await handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (body, response)
    }

    private static func route(of request: URLRequest) -> String {
        "\(request.httpMethod ?? "GET") \(request.url?.path() ?? "")"
    }
}

/// Something a test opens by hand: used as the poll sleep, or to hold a request open. `open` releases only those
/// already waiting, so a test must see `waits` rise before it opens. A waiter whose task is cancelled throws
/// CancellationError, as Task.sleep does, so a test's time limit can end a wait that would otherwise last for ever.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var _waits = 0

    /// How many times anything has waited on this gate.
    var waits: Int { lock.withLock { _waits } }

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = lock.withLock {
                    _waits += 1
                    if Task.isCancelled { return true }
                    waiters[id] = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }

    func open() {
        let current = lock.withLock {
            defer { waiters = [:] }
            return waiters.values
        }
        current.forEach { $0.resume() }
    }
}

final class InMemoryKeyStore: KeyStore {
    var key: String?
    var failure: Error?

    init(key: String? = nil) { self.key = key }

    func read() throws -> String? {
        if let failure { throw failure }
        return key
    }

    func write(_ key: String) throws {
        if let failure { throw failure }
        self.key = key
    }

    func remove() throws {
        if let failure { throw failure }
        key = nil
    }
}

enum Fixture {
    static func data(_ name: String) -> Data {
        let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!
        return try! Data(contentsOf: url)
    }
}

/// Lets the store's tasks run until `condition` holds, failing after about a second.
@MainActor
func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<1000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    struct Timeout: Error {}
    throw Timeout()
}

extension Task where Failure == Never {
    /// The task's value; a test cancelled by its time limit cancels the task too, so the wait cannot last for ever.
    var valueOrCancel: Success {
        get async { await withTaskCancellationHandler { await value } onCancel: { cancel() } }
    }
}

import Foundation
import Testing
@testable import XYZKit

/// Records the backoff waits; the poll's own 5 s wait is held on a gate so only the test drives ticks.
final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _waits: [Duration] = []
    var waits: [Duration] { lock.withLock { _waits } }
    func add(_ duration: Duration) { lock.withLock { _waits.append(duration) } }
}

/// One live event stream a test feeds by hand, and whether XYZ closed it.
final class LiveStream: @unchecked Sendable {
    let stream: AsyncThrowingStream<String, Error>
    let continuation: AsyncThrowingStream<String, Error>.Continuation
    private let lock = NSLock()
    private var _closedByReader = false
    var closedByReader: Bool { lock.withLock { _closedByReader } }

    init() {
        (stream, continuation) = AsyncThrowingStream.makeStream()
        continuation.onTermination = { [weak self] reason in
            if case .cancelled = reason { self?.lock.withLock { self?._closedByReader = true } }
        }
    }

    func send(_ event: String, _ json: String) {
        continuation.yield("id: 0-0")
        continuation.yield("event: \(event)")
        continuation.yield("data: \(json)")
    }
}

@MainActor
@Suite("Quick Exec", .timeLimit(.minutes(1)))
struct ExecTests {
    let fake = FakeTransport()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let pollGate = Gate()
    let sleeps = SleepLog()

    func connectedStore(detail: String = "sandbox-detail") async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        fake.stub("GET /sandbox/sbx_0001", fixture: detail)
        let gate = pollGate, log = sleeps, poll = BoxStore.pollInterval
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: keys, sleep: { duration in
            if duration == poll { try await gate.wait() } else { log.add(duration) }
        })
        store.start()
        try await eventually { pollGate.waits == 1 }
        return store
    }

    func stubExec(_ live: LiveStream) {
        fake.stubLines("POST /exec") { _ in (200, live.stream) }
    }

    @Test func streamsOutputAsItArrivesAndShowsTheExit() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)

        store.runCommand("npm run build", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_7f3a"}"#)
        try await eventually { store.execRuns["sbx_0001"]?.state == .running }
        live.send("stdout", #"{"data":"Compiled\n"}"#)
        try await eventually { store.execRuns["sbx_0001"]?.chunks.count == 1 }
        live.send("stderr", #"{"data":"warning: slow\n"}"#)
        live.send("exit", #"{"state":"exited","exitCode":0,"signal":null,"timedOut":false}"#)
        try await eventually { !store.isExecuting("sbx_0001") }

        let run = try #require(store.execRuns["sbx_0001"])
        #expect(run.state == .exited(code: 0, signal: nil))
        #expect(!run.isError)
        #expect(run.chunks == [.init(stream: .stdout, text: "Compiled\n"), .init(stream: .stderr, text: "warning: slow\n")])

        let request = try #require(fake.requests.last(where: { $0.url?.path() == "/exec" }))
        #expect(request.url?.absoluteString == "https://box--my-agent.zbox.sh/exec")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer bt_made_up_token_0001")
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        let body = try JSONDecoder().decode([String: String].self, from: try #require(request.httpBody))
        #expect(body == ["cmd": "npm run build", "cwd": "/root/workspace"])
    }

    @Test func nonZeroExitIsAnError() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)
        store.runCommand("false", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        live.send("exit", #"{"state":"exited","exitCode":2,"signal":null,"timedOut":false}"#)
        try await eventually { !store.isExecuting("sbx_0001") }
        #expect(store.execRuns["sbx_0001"]?.state == .exited(code: 2, signal: nil))
        #expect(store.execRuns["sbx_0001"]?.isError == true)
    }

    @Test func stopClosesTheStreamAndKeepsTheOutput() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)
        store.runCommand("sleep 600", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        live.send("stdout", #"{"data":"waiting\n"}"#)
        try await eventually { store.execRuns["sbx_0001"]?.chunks.count == 1 }

        store.stopCommand(on: "sbx_0001")
        try await eventually { !store.isExecuting("sbx_0001") }
        #expect(store.execRuns["sbx_0001"]?.state == .stopped)
        #expect(store.execRuns["sbx_0001"]?.chunks.count == 1)
        #expect(live.closedByReader)
    }

    @Test func onlyOneRunPerBoxAndOnlyOnARunningBox() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)
        store.runCommand("first", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        try await eventually { store.execRuns["sbx_0001"]?.state == .running }
        store.runCommand("second", on: "sbx_0001")
        #expect(store.execRuns["sbx_0001"]?.command == "first")
        #expect(fake.requestCount("POST /exec") == 1)

        store.runCommand("ls", on: "sbx_0002") // paused
        #expect(store.execRuns["sbx_0002"] == nil)
        store.stopCommand(on: "sbx_0001")
    }

    @Test func retriesA401AfterResumeWithAFreshTokenThenRuns() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        let attempts = SleepLog()
        fake.stubLines("POST /exec") { _ in
            attempts.add(.zero)
            if attempts.waits.count <= 3 {
                return (401, AsyncThrowingStream { $0.yield(#"{"error":"unauthorized"}"#); $0.finish() })
            }
            return (200, live.stream)
        }
        store.runCommand("uptime", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        live.send("exit", #"{"state":"exited","exitCode":0,"signal":null,"timedOut":false}"#)
        try await eventually { !store.isExecuting("sbx_0001") }

        #expect(store.execRuns["sbx_0001"]?.state == .exited(code: 0, signal: nil))
        #expect(fake.requestCount("POST /exec") == 4)
        #expect(fake.requestCount("GET /sandbox/sbx_0001") == 4)
        #expect(sleeps.waits == [.milliseconds(500), .seconds(1), .seconds(2)])
    }

    @Test func gives401UpAfterAboutTwentySeconds() async throws {
        let store = try await connectedStore()
        fake.stubLines("POST /exec") { _ in (401, AsyncThrowingStream { $0.finish() }) }
        store.runCommand("uptime", on: "sbx_0001")
        try await eventually { !store.isExecuting("sbx_0001") }

        guard case .failed = store.execRuns["sbx_0001"]?.state else { Issue.record("expected a failure"); return }
        let total = sleeps.waits.reduce(Duration.zero, +)
        #expect(total <= BoxStore.execRetryWindow && total >= .seconds(15))
        #expect(fake.requestCount("POST /exec") == sleeps.waits.count + 1)
    }

    @Test func neverRetriesOnceTheCommandStarted() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)
        store.runCommand("make", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        live.continuation.finish(throwing: URLError(.networkConnectionLost))
        try await eventually { !store.isExecuting("sbx_0001") }
        guard case .failed = store.execRuns["sbx_0001"]?.state else { Issue.record("expected a failure"); return }
        #expect(fake.requestCount("POST /exec") == 1)
        #expect(sleeps.waits.isEmpty)
    }

    @Test func outputIsCappedToTheNewest() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)
        store.runCommand("yes", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        let line = String(repeating: "y", count: 1023)
        for index in 0..<100 { live.send("stdout", #"{"data":"\#(line)\#(index % 10)"}"#) }
        live.send("stdout", #"{"data":"last"}"#)
        live.send("exit", #"{"state":"exited","exitCode":null,"signal":"INT","timedOut":false}"#)
        try await eventually { !store.isExecuting("sbx_0001") }

        let run = try #require(store.execRuns["sbx_0001"])
        #expect(run.chunks.reduce(0) { $0 + $1.text.utf8.count } <= ExecRun.outputCap)
        #expect(run.droppedOutput)
        #expect(run.chunks.last?.text == "last")
        #expect(run.isError)
    }

    @Test func unreachablePrivateBoxSaysToJoinTheTailnet() async throws {
        let store = try await connectedStore()
        let detail = String(decoding: Fixture.data("sandbox-detail"), as: UTF8.self)
            .replacingOccurrences(of: #""privateMode":false"#, with: #""privateMode":true"#)
            .replacingOccurrences(of: "box--my-agent", with: "box.my-agent")
        fake.stub("GET /sandbox/sbx_0001") { _ in (200, Data(detail.utf8)) }
        fake.stub("GET /challenge") { _ in throw URLError(.timedOut) }
        store.runCommand("ls", on: "sbx_0001")
        try await eventually { !store.isExecuting("sbx_0001") }

        guard case .failed(let message) = store.execRuns["sbx_0001"]?.state else { Issue.record("expected a failure"); return }
        #expect(message.contains("tailnet"))
        #expect(fake.requestCount("POST /exec") == 0)
    }

    @Test func reachablePrivateBoxRuns() async throws {
        let store = try await connectedStore()
        let detail = String(decoding: Fixture.data("sandbox-detail"), as: UTF8.self)
            .replacingOccurrences(of: #""privateMode":false"#, with: #""privateMode":true"#)
        fake.stub("GET /sandbox/sbx_0001") { _ in (200, Data(detail.utf8)) }
        fake.stub("GET /challenge") { _ in (200, Data()) }
        let live = LiveStream()
        stubExec(live)
        store.runCommand("ls", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        live.send("exit", #"{"state":"exited","exitCode":0,"signal":null,"timedOut":false}"#)
        try await eventually { !store.isExecuting("sbx_0001") }
        #expect(store.execRuns["sbx_0001"]?.state == .exited(code: 0, signal: nil))
    }

    // MARK: XYZ-015

    @Test func aBaseUrlThatIsNotHttpsIsRefusedBeforeTheTokenIsSent() async throws {
        let store = try await connectedStore()
        let detail = String(decoding: Fixture.data("sandbox-detail"), as: UTF8.self)
            .replacingOccurrences(of: "https://box--my-agent", with: "http://box--my-agent")
            .replacingOccurrences(of: #""privateMode":false"#, with: #""privateMode":true"#)
        fake.stub("GET /sandbox/sbx_0001") { _ in (200, Data(detail.utf8)) }
        fake.stub("GET /challenge") { _ in (200, Data()) }
        stubExec(LiveStream())
        store.runCommand("ls", on: "sbx_0001")
        try await eventually { !store.isExecuting("sbx_0001") }

        #expect(store.execRuns["sbx_0001"]?.state == .failed(BoxStore.notHttpsMessage))
        #expect(fake.requestCount("GET /challenge") == 0)
        #expect(fake.requestCount("POST /exec") == 0)
    }

    @Test func anErrorBodyStopsBeingReadAt4096Bytes() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        fake.stubLines("POST /exec") { _ in (500, live.stream) }
        store.runCommand("ls", on: "sbx_0001")
        // The Box keeps sending and never ends the body; XYZ must give up on its own.
        for _ in 0..<5 { live.continuation.yield(String(repeating: "e", count: 1024)) }
        try await eventually { !store.isExecuting("sbx_0001") }
        guard case .failed = store.execRuns["sbx_0001"]?.state else { Issue.record("expected a failure"); return }
        live.continuation.finish()
    }

    @Test func aLineOverTheCapEndsTheRunWithAClearMessage() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)
        store.runCommand("cat big", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        live.continuation.finish(throwing: HTTPTransport.LineTooLong())
        try await eventually { !store.isExecuting("sbx_0001") }
        #expect(store.execRuns["sbx_0001"]?.state == .failed("The Box sent more in one line than XYZ reads, so the run was ended."))
    }

    // MARK: XYZ-011

    @Test func removingTheKeyStopsARunInFlightAndDropsItsOutput() async throws {
        let store = try await connectedStore()
        let live = LiveStream()
        stubExec(live)
        store.runCommand("sleep 600", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_1"}"#)
        live.send("stdout", #"{"data":"secret output\n"}"#)
        try await eventually { store.execRuns["sbx_0001"]?.chunks.count == 1 }

        store.removeKey()
        #expect(store.execRuns.isEmpty)
        try await eventually { !store.isExecuting("sbx_0001") && live.closedByReader }
        #expect(store.execRuns.isEmpty)
    }

    @Test func removingTheKeyWhileTheTokenIsFetchedNeverSendsIt() async throws {
        let store = try await connectedStore()
        let held = Gate()
        let detail = Fixture.data("sandbox-detail")
        fake.stub("GET /sandbox/sbx_0001") { _ in
            try await held.wait()
            return (200, detail)
        }
        stubExec(LiveStream())
        store.runCommand("ls", on: "sbx_0001")
        try await eventually { held.waits == 1 }

        store.removeKey()
        held.open()
        try await eventually { !store.isExecuting("sbx_0001") }
        #expect(fake.requestCount("POST /exec") == 0)
        #expect(store.execRuns.isEmpty)
    }

    @Test func aRejectedKeyStopsRunsAndClearsKeptOutput() async throws {
        let store = try await connectedStore()
        let finished = LiveStream()
        stubExec(finished)
        store.runCommand("uptime", on: "sbx_0001")
        finished.send("start", #"{"id":"cmd_1"}"#)
        finished.send("stdout", #"{"data":"up 3 days\n"}"#)
        finished.send("exit", #"{"state":"exited","exitCode":0,"signal":null,"timedOut":false}"#)
        try await eventually { !store.isExecuting("sbx_0001") }
        let live = LiveStream()
        stubExec(live)
        store.runCommand("sleep 600", on: "sbx_0001")
        live.send("start", #"{"id":"cmd_2"}"#)
        try await eventually { store.execRuns["sbx_0001"]?.state == .running }

        fake.stub("GET /sandbox", status: 401, fixture: "error-unauthorized")
        pollGate.open()
        try await eventually { store.connection != .connected }
        #expect(store.execRuns.isEmpty)
        try await eventually { !store.isExecuting("sbx_0001") && live.closedByReader }
        #expect(store.execRuns.isEmpty)
    }
}

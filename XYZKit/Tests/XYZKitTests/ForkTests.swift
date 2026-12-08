import Foundation
import Testing
@testable import XYZKit

/// Fork driven the way the detail screen would: type a Name, press Fork, let polls tick, read the state.
@MainActor
@Suite("Fork", .timeLimit(.minutes(1)))
struct ForkTests {
    let fake = FakeTransport()
    let sleepGate = Gate()
    static let source = "sbx_0001"
    static let route = "POST /sandbox/sbx_0001/fork"

    func connectedStore() async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let gate = sleepGate
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: InMemoryKeyStore(key: "zb_test_saved"),
                             sleep: { _ in try await gate.wait() })
        store.start()
        try await eventually { sleepGate.waits == 1 }
        return store
    }

    /// Lets one poll tick run with the list Zipbox answers now.
    func tick(_ store: BoxStore, child: [String: Any]?) async throws {
        var list = try #require(JSONSerialization.jsonObject(with: Fixture.data("sandbox-list")) as? [[String: Any]])
        if let child { list.append(child) }
        let data = try JSONSerialization.data(withJSONObject: list)
        fake.stub("GET /sandbox") { _ in (200, data) }
        let waits = sleepGate.waits
        sleepGate.open()
        try await eventually { sleepGate.waits == waits + 1 }
    }

    static func child(phase: String, fork: [String: Any]?) -> [String: Any] {
        ["id": "sbx_0200", "name": "my-agent-2", "phase": phase, "allowedActions": [String](), "fork": fork ?? NSNull()]
    }

    func forkKeys() -> [String?] {
        fake.requests.filter { $0.url?.path() == "/sandbox/sbx_0001/fork" }.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
    }

    func failure(_ store: BoxStore) -> String? { store.actionFailures[Self.source]?.message }

    @Test func forkIsOfferedOnlyWhenAllowedAndAnInvalidNameIsNeverSent() async throws {
        let store = try await connectedStore()
        let byId = Dictionary(uniqueKeysWithValues: store.boxes.map { ($0.id, $0) })
        #expect(byId["sbx_0001"]!.allows(.fork) && byId["sbx_0002"]!.allows(.fork))
        #expect(!byId["sbx_0003"]!.allows(.fork))
        for name in ["", "abc", "My-box", "scraper-02"] {
            #expect(await store.fork(Self.source, name: name) == false)
        }
        #expect(store.nameProblem("scraper-02") == "You already have a Box with this Name.")
        #expect(forkKeys().isEmpty)
    }

    @Test func forkAsksToPauseAndResumeWithAKeyAndShowsTheNewBoxForking() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route, status: 202, fixture: "fork-accepted")
        #expect(await store.fork(Self.source, name: "my-agent-2"))

        let request = try #require(fake.requests.first { $0.url?.path() == "/sandbox/sbx_0001/fork" })
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer zb_test_saved")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(!(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "").isEmpty)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(body == ["name": "my-agent-2", "sourcePolicy": "pause_and_resume"])

        let child = try #require(store.boxes.first { $0.id == "sbx_0200" })
        #expect(child.phase.rawValue == "forking" && child.phase.tone == .transit)
        #expect(child.forkText == "Fork: queued")
        #expect(store.pendingActions.isEmpty && failure(store) == nil)
    }

    @Test func theListShowsTheForkProgressUntilTheNewBoxRuns() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route, status: 202, fixture: "fork-accepted")
        #expect(await store.fork(Self.source, name: "my-agent-2"))

        try await tick(store, child: Self.child(phase: "forking", fork: ["phase": "copying"]))
        var child = try #require(store.boxes.first { $0.id == "sbx_0200" })
        #expect(child.detailLine(now: Date()) == "Fork: copying")

        try await tick(store, child: Self.child(phase: "running", fork: nil))
        child = try #require(store.boxes.first { $0.id == "sbx_0200" })
        #expect(child.phase == .running && child.forkText == nil)

        // Finished, so the new Box leaving the list later is not reported as a failed Fork.
        try await tick(store, child: nil)
        #expect(failure(store) == nil)
    }

    @Test func aPollFetchedBeforeTheForkLandsCannotHideTheNewBox() async throws {
        let store = try await connectedStore()
        let listGate = Gate()
        fake.stub("GET /sandbox") { _ in
            try await listGate.wait()
            return (200, Fixture.data("sandbox-list"))
        }
        sleepGate.open()
        try await eventually { listGate.waits == 1 }
        fake.stub(Self.route, status: 202, fixture: "fork-accepted")
        #expect(await store.fork(Self.source, name: "my-agent-2"))
        listGate.open()
        try await eventually { sleepGate.waits == 2 }
        #expect(store.boxes.contains { $0.id == "sbx_0200" })
    }

    @Test func aSecondClickWhileInFlightSendsNothing() async throws {
        let store = try await connectedStore()
        let gate = Gate()
        fake.stub(Self.route) { _ in
            try await gate.wait()
            return (202, Fixture.data("fork-accepted"))
        }
        let first = Task { await store.fork(Self.source, name: "my-agent-2") }
        try await eventually { store.pendingActions[Self.source] == .fork && gate.waits == 1 }
        #expect(await store.fork(Self.source, name: "my-agent-2") == false)
        gate.open()
        #expect(await first.valueOrCancel)
        #expect(forkKeys().count == 1)
        #expect(store.boxes.count(where: { $0.id == "sbx_0200" }) == 1)
    }

    @Test func aRetryAfterALostAnswerReplaysTheSameKey() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route) { _ in throw URLError(.timedOut) }
        #expect(await store.fork(Self.source, name: "my-agent-2") == false)
        #expect(failure(store) == "XYZ could not reach Zipbox. Fork again to retry; it will not create a second Box.")
        fake.stub(Self.route) { _ in (503, Data()) }
        #expect(await store.fork(Self.source, name: "my-agent-2") == false)
        fake.stub(Self.route, status: 202, fixture: "fork-accepted")
        #expect(await store.fork(Self.source, name: "my-agent-2"))
        let keys = forkKeys()
        #expect(keys.count == 3 && keys[0] == keys[1] && keys[1] == keys[2])
    }

    @Test func aChangedNameOrAFinalRefusalGetsANewKey() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route) { _ in throw URLError(.timedOut) }
        _ = await store.fork(Self.source, name: "my-agent-2")
        _ = await store.fork(Self.source, name: "my-agent-3")
        fake.stub(Self.route) { _ in (409, ActionTests.error("name_taken", "Taken.")) }
        _ = await store.fork(Self.source, name: "my-agent-3")
        _ = await store.fork(Self.source, name: "my-agent-3")
        let keys = forkKeys()
        #expect(keys.count == 4)
        #expect(keys[0] != keys[1], "a different Name is a different Fork")
        #expect(keys[1] == keys[2], "the lost answer left the outcome open, so the retry replays it")
        #expect(keys[2] != keys[3], "a 409 is final, so the next click is a new Fork")
    }

    @Test(arguments: [
        (409, "name_taken", "This Name is taken. Choose another.", false),
        (409, "source_busy", "Zipbox is busy with this Box. Try the Fork again in a minute.", false),
        (402, "insufficient_credits", "Zipbox needs Credit to Fork a Box.", true),
        (400, "source_unsupported", "Zipbox says no.", false),
    ])
    func eachRefusalShowsItsOwnMessage(status: Int, code: String, message: String, needsCredit: Bool) async throws {
        let store = try await connectedStore()
        fake.stub(Self.route) { _ in (status, ActionTests.error(code, "Zipbox says no.")) }
        #expect(await store.fork(Self.source, name: "my-agent-2") == false)
        #expect(store.actionFailures[Self.source] == ActionFailure(message: message, needsCredit: needsCredit))
        #expect(!store.boxes.contains { $0.name == "my-agent-2" })
    }

    @Test func aForkThatFailsLaterShowsWhyOnTheSource() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route, status: 202, fixture: "fork-accepted")
        #expect(await store.fork(Self.source, name: "my-agent-2"))
        try await tick(store, child: Self.child(phase: "forking", fork: ["phase": "failed", "error": ["code": "copy_failed", "message": "The copy failed."]]))
        #expect(failure(store) == "The Fork my-agent-2 failed: The copy failed. Fork again to retry.")
    }

    @Test func aNewBoxThatVanishesMidForkCountsAsFailed() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route, status: 202, fixture: "fork-accepted")
        #expect(await store.fork(Self.source, name: "my-agent-2"))
        try await tick(store, child: Self.child(phase: "forking", fork: ["phase": "copying"]))
        #expect(failure(store) == nil)
        try await tick(store, child: nil)
        #expect(failure(store) == "The Fork my-agent-2 failed: Zipbox removed the new Box. Fork again to retry.")
    }
}

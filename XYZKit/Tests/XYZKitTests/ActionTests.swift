import Foundation
import Testing
@testable import XYZKit

/// Pause and Resume driven the way a row would: call the intent, let a poll tick, read the state.
@MainActor
@Suite("Pause and Resume", .timeLimit(.minutes(1)))
struct ActionTests {
    /// The two actions under test, with the Box each starts from in the sandbox-list fixture.
    enum Kind: String, CaseIterable, Sendable {
        case pause, resume

        var id: String { self == .pause ? "sbx_0001" : "sbx_0002" }
        var route: String { "POST /sandbox/\(id)/\(rawValue)" }
        var done: String { self == .pause ? "paused" : "running" }
        var transit: String { self == .pause ? "stopping" : "starting" }
    }

    let fake = FakeTransport()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let sleepGate = Gate()

    /// A connected store that has shown the fixture list once and is waiting for the next tick.
    func connectedStore() async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let gate = sleepGate
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: keys, sleep: { _ in try await gate.wait() })
        store.start()
        try await eventually { sleepGate.waits == 1 }
        return store
    }

    func perform(_ kind: Kind, on store: BoxStore) async {
        switch kind {
        case .pause: await store.pause(kind.id)
        case .resume: await store.resume(kind.id)
        }
    }

    nonisolated static func box(_ id: String, phase: String, actions: [String]) -> Data {
        let list = actions.map { "\"\($0)\"" }.joined(separator: ",")
        return Data(#"{"id":"\#(id)","name":"n","phase":"\#(phase)","allowedActions":[\#(list)],"boxToken":"secret"}"#.utf8)
    }

    nonisolated static func error(_ code: String, _ message: String) -> Data {
        Data(#"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"req_1","retryable":false,"docsUrl":"https://zipbox.ai/docs"}}"#.utf8)
    }

    func phase(_ id: String, in store: BoxStore) -> String? {
        store.boxes.first(where: { $0.id == id })?.phase.rawValue
    }

    @Test func rowsOfferOnlyTheAllowedActions() async throws {
        let store = try await connectedStore()
        let byId = Dictionary(uniqueKeysWithValues: store.boxes.map { ($0.id, $0) })
        #expect(byId["sbx_0001"]!.allows(.pause) && !byId["sbx_0001"]!.allows(.resume))
        #expect(byId["sbx_0002"]!.allows(.resume) && !byId["sbx_0002"]!.allows(.pause))
        #expect(byId["sbx_0003"]!.allows(.cancelTransition) && !byId["sbx_0003"]!.allows(.pause))
        #expect(byId["sbx_0004"]!.allowedActions == [Box.Action(rawValue: "teleport")])
    }

    @Test(arguments: Kind.allCases)
    func doneShowsTheReturnedBoxAtOnceAndThePollConfirmsIt(kind: Kind) async throws {
        let store = try await connectedStore()
        fake.stub(kind.route) { _ in (200, Self.box(kind.id, phase: kind.done, actions: [])) }
        await perform(kind, on: store)
        #expect(phase(kind.id, in: store) == kind.done)
        #expect(store.pendingActions.isEmpty)
        #expect(store.actionFailures.isEmpty)

        fake.stub("GET /sandbox") { _ in (200, Data("[\(String(decoding: Self.box(kind.id, phase: kind.done, actions: ["delete"]), as: UTF8.self))]".utf8)) }
        sleepGate.open()
        try await eventually { store.boxes.count == 1 }
        #expect(phase(kind.id, in: store) == kind.done)
        #expect(store.boxes[0].allows(Box.Action(rawValue: "delete")))
    }

    @Test(arguments: Kind.allCases)
    func inTransitShowsTheTransitPhaseAndOffersCancel(kind: Kind) async throws {
        let store = try await connectedStore()
        fake.stub(kind.route) { _ in (202, Self.box(kind.id, phase: kind.transit, actions: ["cancel_transition"])) }
        await perform(kind, on: store)
        let box = try #require(store.boxes.first(where: { $0.id == kind.id }))
        #expect(box.phase.tone == .transit)
        #expect(box.allows(.cancelTransition))
    }

    @Test(arguments: Kind.allCases)
    func cancelledRefetchesAndShowsWhereTheBoxLanded(kind: Kind) async throws {
        let store = try await connectedStore()
        fake.stub(kind.route) { _ in (202, Self.box(kind.id, phase: kind.transit, actions: ["cancel_transition"])) }
        await perform(kind, on: store)
        fake.stub("POST /sandbox/\(kind.id)/transition/cancel") { _ in (200, Data(#"{"outcome":"cleared","reason":null}"#.utf8)) }
        // Zipbox puts the Box back where it was, which is the fixture list.
        await store.cancelTransition(kind.id)
        #expect(phase(kind.id, in: store) == (kind == .pause ? "running" : "paused"))
        #expect(store.actionFailures.isEmpty)
    }

    @Test func aRefusedCancelShowsZipboxsReason() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/sbx_0003/transition/cancel") { _ in (200, Data(#"{"outcome":"refused","reason":"Too late to cancel."}"#.utf8)) }
        await store.cancelTransition("sbx_0003")
        #expect(store.actionFailures["sbx_0003"] == ActionFailure(message: "Too late to cancel."))
    }

    @Test(arguments: Kind.allCases)
    func failedShowsZipboxsMessageOnThatBoxOnly(kind: Kind) async throws {
        let store = try await connectedStore()
        fake.stub(kind.route) { _ in (409, Self.error("conflict", "The Box is busy.")) }
        await perform(kind, on: store)
        #expect(store.actionFailures == [kind.id: ActionFailure(message: "The Box is busy.")])
        #expect(store.pendingActions.isEmpty)
        #expect(store.boxes.count == 5)

        // The rest of the list keeps working: polling goes on and another Box can act.
        sleepGate.open()
        try await eventually { fake.requestCount("GET /sandbox") == 2 }
        fake.stub("POST /sandbox/sbx_0006/pause") { _ in (200, Self.box("sbx_0006", phase: "paused", actions: ["resume"])) }
        await store.pause("sbx_0006")
        #expect(phase("sbx_0006", in: store) == "paused")
        #expect(store.actionFailures.keys.sorted() == [kind.id])
    }

    @Test(arguments: Kind.allCases)
    func noCreditShowsTheMessageWithBilling(kind: Kind) async throws {
        let store = try await connectedStore()
        fake.stub(kind.route) { _ in (402, Self.error("insufficient_credits", "Your Credit is used up.")) }
        await perform(kind, on: store)
        #expect(store.actionFailures[kind.id] == ActionFailure(message: "Your Credit is used up.", needsCredit: true))
        #expect(ActionFailure.billing.absoluteString == "https://zipbox.ai/billing")
    }

    @Test(arguments: Kind.allCases)
    func offlineShowsAReadableMessage(kind: Kind) async throws {
        let store = try await connectedStore()
        fake.stub(kind.route) { _ in throw URLError(.notConnectedToInternet) }
        await perform(kind, on: store)
        #expect(store.actionFailures[kind.id] == ActionFailure(message: "XYZ could not reach Zipbox. Try again.", kind: .unreachable))
    }

    @Test func aSecondClickWhileInFlightSendsNothing() async throws {
        let store = try await connectedStore()
        let held = Gate()
        fake.stub(Kind.pause.route) { _ in
            try await held.wait()
            return (202, Self.box("sbx_0001", phase: "stopping", actions: []))
        }
        let first = Task { await store.pause("sbx_0001") }
        try await eventually { held.waits == 1 }
        #expect(store.pendingActions["sbx_0001"] == .pause)
        await store.pause("sbx_0001")
        #expect(fake.requestCount(Kind.pause.route) == 1)
        held.open()
        await first.valueOrCancel
        #expect(store.pendingActions.isEmpty)
    }

    @Test func aPollFetchedBeforeTheActionLandsCannotRevertIt() async throws {
        let store = try await connectedStore()
        let slowPoll = Gate()
        fake.stub("GET /sandbox") { _ in
            try await slowPoll.wait()
            return (200, Fixture.data("sandbox-list"))
        }
        sleepGate.open()
        try await eventually { slowPoll.waits == 1 }
        fake.stub(Kind.pause.route) { _ in (200, Self.box("sbx_0001", phase: "paused", actions: ["resume"])) }
        await store.pause("sbx_0001")
        // The held list still says running; it was fetched across the Pause and is dropped.
        slowPoll.open()
        try await eventually { sleepGate.waits == 2 }
        #expect(phase("sbx_0001", in: store) == "paused")
    }
}

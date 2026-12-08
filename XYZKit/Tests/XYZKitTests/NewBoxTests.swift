import Foundation
import Testing
@testable import XYZKit

/// New Box driven the way the form would: fill `newBox`, press Boot Box, read the state.
@MainActor
@Suite("New Box", .timeLimit(.minutes(1)))
struct NewBoxTests {
    let fake = FakeTransport()
    let sleepGate = Gate()
    static let route = "POST /sandbox/identity/claim"

    func connectedStore() async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let gate = sleepGate
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: InMemoryKeyStore(key: "zb_test_saved"),
                             sleep: { _ in try await gate.wait() })
        store.start()
        try await eventually { sleepGate.waits == 1 }
        store.newBox = NewBox(name: "staging-bot", tier: "m", mailbox: false)
        return store
    }

    func claimKeys() -> [String?] {
        fake.requests.filter { $0.url?.path() == "/sandbox/identity/claim" }.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
    }

    @Test(arguments: [
        ("abcd", nil), ("a-b2", nil), ("my-agent-01", nil), (String(repeating: "a", count: 55), nil),
        ("", "Enter a Name."),
        ("abc", "Use at least 4 characters."),
        (String(repeating: "a", count: 56), "Use at most 55 characters."),
        ("My-box", "Use only lowercase letters, digits and hyphens."),
        ("my_box", "Use only lowercase letters, digits and hyphens."),
        ("my box", "Use only lowercase letters, digits and hyphens."),
        ("1box", "Start with a letter."),
        ("-box", "Start with a letter."),
        ("box-", "End with a letter or digit."),
        ("my--box", "Use single hyphens, not two in a row."),
    ] as [(String, String?)])
    func nameFollowsZipboxsRules(name: String, problem: String?) {
        #expect(NewBox.nameProblem(name) == problem)
    }

    @Test func anInvalidOrListedNameIsNeverSent() async throws {
        let store = try await connectedStore()
        #expect(store.nameProblem("my-agent") == "You already have a Box with this Name.")
        store.newBox.name = "my-agent"
        #expect(await store.createBox() == false)
        store.newBox.name = "My-agent"
        #expect(await store.createBox() == false)
        #expect(claimKeys().isEmpty)
    }

    @Test func theTiersCarryTheirSpecs() {
        #expect(Tier.table.map(\.name) == ["Tiny", "Small", "Medium", "Large"])
        #expect(Tier.table.map(\.code) == ["xs", "s", "m", "l"])
        #expect(Tier.table.map(\.vcpus) == [1, 2, 4, 6])
        #expect(Tier.table.map(\.memoryGb) == [2, 4, 8, 16])
        #expect(Tier.table.map(\.diskGb) == [20, 80, 160, 320])
    }

    @Test func bootBoxSendsTheFormWithAnIdempotencyKeyAndShowsTheBoxStarting() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route, fixture: "claim-created")
        #expect(await store.createBox())

        let request = try #require(fake.requests.first { $0.url?.path() == "/sandbox/identity/claim" })
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer zb_test_saved")
        #expect(!(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "").isEmpty)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["name"] as? String == "staging-bot")
        #expect(body["tier"] as? String == "m")
        #expect(body["mailbox"] as? Bool == false)
        #expect(body["timeZone"] as? String == TimeZone.current.identifier)
        #expect(Set(body.keys) == ["name", "tier", "mailbox", "timeZone"], "never private, an image or an SSH key")

        let created = try #require(store.boxes.first { $0.id == "sbx_0100" })
        #expect(created.phase.rawValue == "starting")
        #expect(created.displayName == "staging-bot")
        #expect(store.createFailure == nil && !store.isCreating)
        #expect(store.newBox == NewBox(), "the form starts empty next time")
    }

    @Test func aPollFetchedBeforeTheCreateLandsCannotHideTheNewBox() async throws {
        let store = try await connectedStore()
        let listGate = Gate()
        fake.stub("GET /sandbox") { _ in
            try await listGate.wait()
            return (200, Fixture.data("sandbox-list"))
        }
        sleepGate.open()
        try await eventually { listGate.waits == 1 }
        fake.stub(Self.route, fixture: "claim-created")
        #expect(await store.createBox())
        listGate.open()
        try await eventually { sleepGate.waits == 2 }
        #expect(store.boxes.contains { $0.id == "sbx_0100" })
    }

    @Test func aRetryAfterALostAnswerReplaysTheSameKey() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route) { _ in throw URLError(.timedOut) }
        #expect(await store.createBox() == false)
        #expect(store.createFailure?.message == "XYZ could not reach Zipbox. Boot Box again to retry; it will not create a second Box.")
        #expect(store.newBox.name == "staging-bot")

        fake.stub(Self.route, fixture: "claim-created")
        #expect(await store.createBox())
        let keys = claimKeys()
        #expect(keys.count == 2 && keys[0] == keys[1])
    }

    @Test func aChangedRequestOrAFinalRefusalGetsANewKey() async throws {
        let store = try await connectedStore()
        fake.stub(Self.route) { _ in (503, Data()) }
        _ = await store.createBox()
        store.newBox.name = "staging-bot-2"
        _ = await store.createBox()
        fake.stub(Self.route) { _ in (402, ActionTests.error("insufficient_credits", "No credit.")) }
        _ = await store.createBox()
        _ = await store.createBox()
        let keys = claimKeys()
        #expect(keys.count == 4)
        #expect(keys[0] != keys[1], "a different Name is a different request")
        #expect(keys[1] == keys[2], "a 503 left the outcome open, so the retry replays it")
        #expect(keys[2] != keys[3], "a 402 is final, so the next click is a new request")
    }

    @Test func aSecondClickWhileInFlightSendsNothing() async throws {
        let store = try await connectedStore()
        let gate = Gate()
        fake.stub(Self.route) { _ in
            try await gate.wait()
            return (200, Fixture.data("claim-created"))
        }
        let first = Task { await store.createBox() }
        try await eventually { store.isCreating && gate.waits == 1 }
        #expect(await store.createBox() == false)
        gate.open()
        #expect(await first.valueOrCancel)
        #expect(claimKeys().count == 1)
        #expect(store.boxes.count(where: { $0.id == "sbx_0100" }) == 1)
    }

    @Test(arguments: [
        (409, "name_taken", "This Name is taken. Choose another.", false),
        (403, "machine_limit_reached", "Your account holds 250 Names, Zipbox's limit. Reuse the Name of a deleted Box.", false),
        (402, "insufficient_credits", "Zipbox needs Credit to boot a Box.", true),
        (400, "invalid_request", "Zipbox says no.", false),
    ])
    func eachRefusalShowsItsOwnMessageAndKeepsTheForm(status: Int, code: String, message: String, needsCredit: Bool) async throws {
        let store = try await connectedStore()
        fake.stub(Self.route) { _ in (status, ActionTests.error(code, "Zipbox says no.")) }
        #expect(await store.createBox() == false)
        #expect(store.createFailure == ActionFailure(message: message, needsCredit: needsCredit))
        #expect(store.newBox == NewBox(name: "staging-bot", tier: "m", mailbox: false))
        #expect(!store.boxes.contains { $0.name == "staging-bot" })
    }

    @Test func anExistingBoxHandedBackCountsAsATakenName() async throws {
        let store = try await connectedStore()
        let body = String(decoding: Fixture.data("claim-created"), as: UTF8.self)
            .replacingOccurrences(of: "\"created\": true", with: "\"created\": false")
        fake.stub(Self.route) { _ in (200, Data(body.utf8)) }
        #expect(await store.createBox() == false)
        #expect(store.createFailure?.message == "This Name is taken. Choose another.")
    }
}

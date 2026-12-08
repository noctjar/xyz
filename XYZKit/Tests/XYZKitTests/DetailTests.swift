import Foundation
import Testing
@testable import XYZKit

/// The detail screen's data and its Restart and Delete actions, driven the way the screen would.
@MainActor
@Suite("Box detail, restart and delete", .timeLimit(.minutes(1)))
struct DetailTests {
    let fake = FakeTransport()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let sleepGate = Gate()

    func connectedStore() async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let gate = sleepGate
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: keys, sleep: { _ in try await gate.wait() })
        store.start()
        try await eventually { sleepGate.waits == 1 }
        return store
    }

    static func box(_ json: String) throws -> Box {
        try JSONDecoder().decode(Box.self, from: Data(#"{"id":"sbx_9","name":"my-agent","phase":"running",\#(json)}"#.utf8))
    }

    func fixtureBox(_ id: String) throws -> Box {
        try #require(JSONDecoder().decode([Box].self, from: Fixture.data("sandbox-list")).first(where: { $0.id == id }))
    }

    // MARK: Network icon

    @Test(arguments: [
        (#""privateMode":false,"tailscale":null"#, Box.Network.none),
        (#""privateMode":false"#, .none),
        (#""tailscale":{"state":"joining"}"#, .none),
        (#""tailscale":{"state":"connected"}"#, .tailnet),
        (#""privateMode":true,"tailscale":{"state":"connected"}"#, .privateMode),
        (#""privateMode":true"#, .privateMode),
        (#""privateMode":true,"tailscale":{"state":"needsLogin"}"#, .needsAttention("needsLogin")),
        (#""tailscale":{"state":"needsApproval"}"#, .needsAttention("needsApproval")),
        (#""tailscale":{"state":"stopped"}"#, .needsAttention("stopped")),
        (#""tailscale":{"state":"failed"}"#, .needsAttention("failed")),
        (#""tailscale":{"state":"somethingNew","pending":true}"#, .none),
    ])
    func networkIconMapping(json: String, expected: Box.Network) throws {
        #expect(try Self.box(json).network == expected)
    }

    @Test func networkIconMeaningsDiffer() {
        let meanings = [Box.Network.none, .tailnet, .privateMode, .needsAttention("failed")].map(\.meaning)
        #expect(Set(meanings).count == 4)
        #expect(Box.Network.needsAttention("needsLogin").meaning.contains("needsLogin"))
    }

    // MARK: Links

    @Test func linkAddresses() throws {
        let box = try fixtureBox("sbx_0001")
        #expect(box.zipOSURL.absoluteString == "https://zipbox.ai/os/sbx_0001/")
        #expect(box.publicURL?.absoluteString == "https://my-agent.zbox.sh")
        #expect(box.mailbox == "my-agent@zbox.sh")
    }

    @Test func noNameOrDomainMeansNoAddressButZipOSStillOpens() throws {
        let box = try fixtureBox("sbx_0004")
        #expect(box.publicURL == nil)
        #expect(box.mailbox == nil)
        #expect(box.zipOSURL.absoluteString == "https://zipbox.ai/os/sbx_0004/")
    }

    // MARK: Resources

    @Test func resourcesShowSizeAndUseWithMemoryInGB() throws {
        let box = try fixtureBox("sbx_0001")
        #expect(box.sizeText == "2 vCPU · 4 GB · 80 GB")
        #expect(box.cpuText == "18%")
        #expect(box.memoryText == "1.7 GB") // 41.5% of 4096 MiB
        #expect(box.diskText == "12%")
    }

    @Test func pausedBoxHasSizeButNoUse() throws {
        let box = try fixtureBox("sbx_0002")
        #expect(box.sizeText == "4 vCPU · 8 GB · 160 GB")
        #expect(box.cpuText == nil && box.memoryText == nil && box.diskText == nil)
    }

    // MARK: Restart

    @Test func restartShowsTheReturnedBoxInTransit() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/sbx_0001/reset") { _ in (202, ActionTests.box("sbx_0001", phase: "starting", actions: [])) }
        await store.restart("sbx_0001")
        #expect(store.boxes.first(where: { $0.id == "sbx_0001" })?.phase.rawValue == "starting")
        #expect(store.actionFailures.isEmpty && store.pendingActions.isEmpty)
    }

    @Test func restartFailureShowsOnThatBox() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/sbx_0001/reset") { _ in (409, ActionTests.error("conflict", "Box is busy.")) }
        await store.restart("sbx_0001")
        #expect(store.actionFailures["sbx_0001"]?.message == "Box is busy.")
        #expect(store.boxes.first(where: { $0.id == "sbx_0001" })?.phase == .running)
    }

    // MARK: Delete

    @Test(arguments: [true, false])
    func deleteSendsTheBackupChoice(keepBackup: Bool) async throws {
        let store = try await connectedStore()
        fake.stub("DELETE /sandbox/sbx_0001") { _ in (200, Data(#"{"success":true}"#.utf8)) }
        #expect(await store.delete("sbx_0001", keepBackup: keepBackup))
        let request = try #require(fake.requests.last(where: { $0.httpMethod == "DELETE" }))
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Bool]
        #expect(body == ["archiveBeforeDestroy": keepBackup])
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test func deletedBoxShowsDeletingThenDisappearsWhenGone() async throws {
        let store = try await connectedStore()
        fake.stub("DELETE /sandbox/sbx_0001") { _ in (200, Data(#"{"success":true}"#.utf8)) }
        let deleting = ActionTests.box("sbx_0001", phase: "deleting", actions: [])
        fake.stub("GET /sandbox") { _ in (200, Data("[\(String(decoding: deleting, as: UTF8.self))]".utf8)) }
        #expect(await store.delete("sbx_0001", keepBackup: true))
        #expect(store.boxes.map(\.phase.rawValue) == ["deleting"])

        let gone = ActionTests.box("sbx_0001", phase: "gone", actions: [])
        fake.stub("GET /sandbox") { _ in (200, Data("[\(String(decoding: gone, as: UTF8.self))]".utf8)) }
        sleepGate.open()
        try await eventually { store.boxes.isEmpty }
    }

    @Test func refusedDeleteKeepsTheBoxAndShowsWhy() async throws {
        let store = try await connectedStore()
        fake.stub("DELETE /sandbox/sbx_0001") { _ in (402, ActionTests.error("insufficient_credits", "Add Credit to continue.")) }
        #expect(await store.delete("sbx_0001", keepBackup: true) == false)
        #expect(store.actionFailures["sbx_0001"]?.needsCredit == true)
        #expect(store.boxes.contains(where: { $0.id == "sbx_0001" }))
    }

    @Test func secondDeleteWhileOneRunsSendsNothing() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        fake.stub("DELETE /sandbox/sbx_0001") { _ in try await hold.wait(); return (200, Data(#"{"success":true}"#.utf8)) }
        let first = Task { await store.delete("sbx_0001", keepBackup: true) }
        // The DELETE must be held before the gate opens: opened earlier, it would hold the first delete for ever.
        try await eventually { store.pendingActions["sbx_0001"] == .delete && hold.waits == 1 }
        #expect(await store.delete("sbx_0001", keepBackup: false) == false)
        hold.open()
        #expect(await first.valueOrCancel)
        #expect(fake.requestCount("DELETE /sandbox/sbx_0001") == 1)
    }
}

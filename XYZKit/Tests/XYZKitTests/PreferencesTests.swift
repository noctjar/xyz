import Foundation
import Testing
@testable import XYZKit

@MainActor
@Suite("Running count preference and grace warning", .timeLimit(.minutes(1)))
struct PreferencesTests {
    let fake = FakeTransport()
    let sleepGate = Gate()

    func connectedStore() async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        fake.stub("GET /billing/summary", fixture: "billing-summary")
        let gate = sleepGate
        let store = BoxStore(
            client: ZipboxClient(transport: fake.transport),
            keyStore: InMemoryKeyStore(key: "zb_test_saved"),
            sleep: { _ in try await gate.wait() }
        )
        store.start()
        try await eventually { sleepGate.waits == 1 }
        return store
    }

    @Test func theMenuBarShowsTheRunningCountOnlyWhenTurnedOn() async throws {
        let store = try await connectedStore()
        #expect(store.runningCount > 0)
        #expect(store.menuBarCount(showCount: true) == "\(store.runningCount)")
        #expect(store.menuBarCount(showCount: false) == nil)
        #expect(store.menuBarAccessibilityLabel == "XYZ, \(store.runningCount) Boxes running")
    }

    @Test func noRunningBoxShowsTheMarkAlone() {
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: InMemoryKeyStore())
        #expect(store.menuBarCount(showCount: true) == nil)
        #expect(store.menuBarAccessibilityLabel == "XYZ, no Boxes running")
    }

    @Test func noGraceDeadlineShowsNoWarning() throws {
        let credit = try JSONDecoder().decode(Credit.self, from: Fixture.data("billing-summary"))
        #expect(credit.graceUntil == nil)
        #expect(credit.graceWarning(now: Date()) == nil)
    }

    @Test(arguments: [
        ("2026-11-28T12:00:00Z", "Credit is at $0.00. Zipbox pauses your running Boxes in 42 min."),
        ("2026-11-28T12:41:30Z", "Credit is at $0.00. Zipbox pauses your running Boxes in 1 min."),
        ("2026-11-28T12:43:00Z", "Credit is at $0.00. The grace hour is over; Zipbox is pausing your running Boxes."),
    ])
    func theGraceWarningShowsTheTimeLeft(now: String, text: String) throws {
        let credit = try JSONDecoder().decode(Credit.self, from: Fixture.data("billing-grace"))
        #expect(credit.graceWarning(now: try Date(now, strategy: .iso8601)) == text)
    }

    @Test func theStoreShowsTheGraceDeadlineFromZipboxAndClearsItAfterATopUp() async throws {
        let store = try await connectedStore()
        #expect(store.credit?.graceUntil == nil)

        fake.stub("GET /billing/summary", fixture: "billing-grace")
        sleepGate.open()
        try await eventually { store.credit?.graceUntil != nil }
        #expect(store.credit?.graceUntil == (try Date("2026-11-28T12:42:00Z", strategy: .iso8601)))

        fake.stub("GET /billing/summary", fixture: "billing-summary")
        try await eventually { sleepGate.waits == 2 }
        sleepGate.open()
        try await eventually { store.credit?.graceUntil == nil }
        #expect(store.credit?.formatted == "$24.87")
    }
}

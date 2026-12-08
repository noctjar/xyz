import Foundation
import Testing
@testable import XYZKit

@Suite("Box list", .timeLimit(.minutes(1)))
struct BoxListTests {
    /// sbx_0001 my-agent running s, sbx_0002 demo-day paused m, sbx_0003 research starting enterprise,
    /// sbx_0004 (no Name) hibernating xxxl, sbx_0006 scraper-02 running xs. The gone Box is dropped as the store does.
    let boxes = try! JSONDecoder().decode([Box].self, from: Fixture.data("sandbox-list")).filter { $0.phase != .gone }
    let now = try! Date.ISO8601FormatStyle().parse("2026-11-28T11:52:00Z")
    var box: [String: Box] { Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, $0) }) }

    @Test func runningBoxesSortFirstThenByName() {
        #expect(boxes.matching("").map(\.displayName) == ["my-agent", "scraper-02", "demo-day", "research", "sbx_0004"])
    }

    @Test func theFilterMatchesNameOrTier() {
        #expect(boxes.matching("AGENT").map(\.id) == ["sbx_0001"])
        #expect(boxes.matching("medium").map(\.id) == ["sbx_0002"])
        #expect(boxes.matching("tiny").map(\.id) == ["sbx_0006"])
        #expect(boxes.matching("xxxl").map(\.id) == ["sbx_0004"])
        #expect(boxes.matching(" ARCH ").map(\.id) == ["sbx_0003"])
        #expect(boxes.matching("a").map(\.id) == ["sbx_0001", "sbx_0006", "sbx_0002", "sbx_0003"])
        #expect(boxes.matching("nothing-like-this").isEmpty)
    }

    @Test func chipsCountAndNarrow() {
        let all = boxes.matching("")
        #expect(all.count(where: BoxChip.all.includes) == 5)
        #expect(all.filter(BoxChip.running.includes).map(\.id) == ["sbx_0001", "sbx_0006"])
        #expect(all.filter(BoxChip.paused.includes).map(\.id) == ["sbx_0002"])
        // Counts follow the text filter.
        #expect(boxes.matching("demo").count(where: BoxChip.running.includes) == 0)
    }

    @Test func pricesComeFromTheTierTable() {
        #expect(box["sbx_0001"]?.priceText == "$0.0137/hr")
        #expect(box["sbx_0006"]?.priceText == "$0.0068/hr")
        #expect(box["sbx_0002"]?.priceText == "$0/hr")
        #expect(Tier.named("l")?.pricePerHour == Decimal(string: "0.0548"))
    }

    /// The exact strings the New Box Tier cards showed and read out before XYZ-014.
    @Test func tierCardText() {
        #expect(Tier.table.map(\.priceLabel) == ["$0.0068/hr", "$0.0137/hr", "$0.0274/hr", "$0.0548/hr"])
        #expect(Tier.table.map(\.accessibilityLabel) == [
            "Tiny, 1 vCPU, 2 GB memory, 20 GB disk, $0.0068 an hour",
            "Small, 2 vCPU, 4 GB memory, 80 GB disk, $0.0137 an hour",
            "Medium, 4 vCPU, 8 GB memory, 160 GB disk, $0.0274 an hour",
            "Large, 6 vCPU, 16 GB memory, 320 GB disk, $0.0548 an hour",
        ])
    }

    @Test func anUnknownTierShowsItsRawCodeAndNoPrice() throws {
        let unknown = try JSONDecoder().decode(Box.self, from: Data(#"{"id":"b","name":"big","phase":"running","tier":"xxl"}"#.utf8))
        #expect(unknown.tierText == "xxl")
        #expect(unknown.priceText == nil)
        #expect(box["sbx_0003"]?.tierText == "enterprise")
    }

    @Test func durations() {
        #expect(box["sbx_0001"]?.durationText(now: now) == "4h 11m")
        #expect(box["sbx_0006"]?.durationText(now: now) == "18m")
        #expect(box["sbx_0002"]?.durationText(now: now) == "2d ago")
        // Starting has no duration; running without bridgeReadyAt hides it.
        #expect(box["sbx_0003"]?.durationText(now: now) == nil)
        #expect(Box.elapsed(3 * 86400 + 5 * 3600) == "3d 5h")
        #expect(Box.elapsed(3600 + 4 * 60) == "1h 04m")
        #expect(Box.elapsed(-30) == "0m")
        #expect(Box.ago(5 * 3600 + 59 * 60) == "5h ago")
    }

    @Test func aMissingOrBadDateHidesTheDuration() throws {
        let missing = try JSONDecoder().decode(Box.self, from: Data(#"{"id":"a","name":"a","phase":"paused","updatedAt":null}"#.utf8))
        let bad = try JSONDecoder().decode(Box.self, from: Data(#"{"id":"b","name":"b","phase":"running","bridgeReadyAt":"yesterday"}"#.utf8))
        #expect(missing.durationText(now: now) == nil)
        #expect(bad.durationText(now: now) == nil)
    }

    @Test func detailLines() {
        #expect(box["sbx_0001"]?.detailLine(now: now) == "4h 11m · Small · 18% CPU · $0.0137/hr")
        #expect(box["sbx_0001"]?.detailLine(now: now, cpu: false) == "4h 11m · Small · $0.0137/hr")
        #expect(box["sbx_0002"]?.detailLine(now: now) == "2d ago · Medium · $0/hr")
        #expect(box["sbx_0003"]?.detailLine(now: now) == "enterprise")
    }

    @Test(arguments: [
        ("24870000", "$24.87"),
        ("0", "$0.00"),
        ("1234567890", "$1,234.57"),
        ("9999", "$0.01"),
        ("-2500000", "-$2.50"),
    ])
    func creditIsDollarsAndCents(micro: String, text: String) throws {
        let credit = try JSONDecoder().decode(Credit.self, from: Data(#"{"balanceMicroUsd":"\#(micro)"}"#.utf8))
        #expect(credit.formatted == text)
    }

    @Test func creditThatIsNotANumberFailsToDecode() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Credit.self, from: Data(#"{"balanceMicroUsd":"lots"}"#.utf8))
        }
    }
}

@MainActor
@Suite("Box store refresh", .timeLimit(.minutes(1)))
struct BoxStoreRefreshTests {
    let fake = FakeTransport()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let sleepGate = Gate()

    func makeStore() -> BoxStore {
        let gate = sleepGate
        return BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: keys, sleep: { _ in try await gate.wait() })
    }

    @Test func itReadsCreditFromZipbox() async throws {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        fake.stub("GET /billing/summary", fixture: "billing-summary")
        let store = makeStore()
        store.start()
        try await eventually { store.credit != nil }
        #expect(store.credit?.formatted == "$24.87")
        #expect(store.lastRefresh != nil)
        #expect(!store.isStale)
    }

    @Test func offlineKeepsTheLastListAndMarksItStale() async throws {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        fake.stub("GET /billing/summary", fixture: "billing-summary")
        let store = makeStore()
        store.start()
        try await eventually { sleepGate.waits == 1 }
        let goodAt = try #require(store.lastRefresh)

        fake.stub("GET /sandbox") { _ in throw URLError(.notConnectedToInternet) }
        fake.stub("GET /billing/summary") { _ in throw URLError(.notConnectedToInternet) }
        sleepGate.open()
        try await eventually { store.isStale }
        #expect(store.boxes.count == 5)
        #expect(store.lastRefresh == goodAt)
        #expect(store.credit?.formatted == "$24.87")
        #expect(store.connection == .connected)

        fake.stub("GET /sandbox", fixture: "sandbox-list")
        try await eventually { sleepGate.waits == 2 }
        sleepGate.open()
        try await eventually { !store.isStale }
        #expect(try #require(store.lastRefresh) > goodAt)
    }

    @Test func aRejectedKeyReturnsToConnectAndStaysInTheKeychain() async throws {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        fake.stub("GET /billing/summary", fixture: "billing-summary")
        let store = makeStore()
        store.start()
        try await eventually { sleepGate.waits == 1 }

        fake.stub("GET /sandbox", status: 401, fixture: "error-unauthorized")
        sleepGate.open()
        try await eventually { store.connection != .connected }
        #expect(store.connection == .disconnected(message: "Zipbox no longer accepts the saved API key. Paste a new key to reconnect."))
        #expect(keys.key == "zb_test_saved")
        #expect(store.boxes.isEmpty)
        #expect(store.credit == nil)

        // Polling has stopped.
        sleepGate.open()
        try await Task.sleep(for: .milliseconds(20))
        #expect(fake.requestCount("GET /sandbox") == 2)
    }
}

import Foundation
import Testing
@testable import XYZKit

/// XYZ-027: an accepted Pause, Resume or Cancel is watched on each poll until the Box reaches the Phase it asked for.
@MainActor
@Suite("Did the action take effect", .timeLimit(.minutes(1)))
struct PauseWatchTests {
    let fake = FakeTransport()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let sleepGate = Gate()
    let alerts = FakeNotifier()
    let clock = TestClock()

    /// sbx_0001 "my-agent" runs and sbx_0002 "demo-day" is paused in the fixture list.
    func connectedStore(notifier: PauseNotifier? = nil) async throws -> BoxStore {
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        let gate = sleepGate
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: keys, sleep: { _ in try await gate.wait() })
        store.notifier = notifier ?? alerts.notifier
        let clock = clock
        store.now = { clock.date }
        store.start()
        try await eventually { sleepGate.waits == 1 }
        return store
    }

    /// The next poll answers with these Boxes, as (id, Phase); the call returns once that tick has been applied.
    func tick(_ rows: [(String, String)]) async throws {
        let list = rows.map { String(decoding: ActionTests.box($0.0, phase: $0.1, actions: []), as: UTF8.self) }
        let body = Data("[\(list.joined(separator: ","))]".utf8)
        fake.stub("GET /sandbox") { _ in (200, body) }
        let waits = sleepGate.waits
        sleepGate.open()
        try await eventually { sleepGate.waits == waits + 1 }
    }

    /// A Pause on my-agent that Zipbox accepts with 202 and the Box in stopping.
    func acceptedPause(_ store: BoxStore) async {
        fake.stub("POST /sandbox/sbx_0001/pause") { _ in (202, ActionTests.box("sbx_0001", phase: "stopping", actions: ["cancel_transition"])) }
        await store.pause("sbx_0001")
    }

    static let stillRunning = "my-agent is still running and still billing. The Pause did not take effect. Try again."
    static let offline = ActionFailure(message: "XYZ could not reach Zipbox. Try again.", kind: .unreachable)

    @Test func aPauseThatLandsRaisesNothing() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        try await tick([("sbx_0001", "stopping")])
        try await tick([("sbx_0001", "paused")])
        #expect(store.actionFailures.isEmpty)
        // The watch ended at paused: a later Resume from elsewhere is not this ticket's alarm (gap 4).
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures.isEmpty)
        #expect(alerts.posts.isEmpty)
    }

    @Test func aPauseBackInRunningShowsOnTheBoxAndNotifiesOnce() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        try await tick([("sbx_0001", "stopping")])
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures["sbx_0001"] == ActionFailure(message: Self.stillRunning))
        try await eventually { alerts.posts.count == 1 }
        #expect(alerts.posts[0].name == "my-agent" && alerts.posts[0].message == Self.stillRunning)
        // Later ticks that still show running post nothing more.
        try await tick([("sbx_0001", "running")])
        try await tick([("sbx_0001", "running")])
        await Task.yield()
        #expect(alerts.posts.count == 1)
        #expect(store.actionFailures["sbx_0001"] == ActionFailure(message: Self.stillRunning))
    }

    @Test func aPauseThatEndsInAFailedPhaseShowsOnTheBoxAndNotifies() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        try await tick([("sbx_0001", "stop_failed")])
        let message = "my-agent shows stop failed and may still be billing. The Pause did not take effect. Try again."
        #expect(store.actionFailures["sbx_0001"] == ActionFailure(message: message))
        try await eventually { alerts.posts.count == 1 }
        #expect(alerts.posts[0].message == message)
    }

    @Test func aPollFetchedBeforeThePauseLandedRaisesNoFalseAlarm() async throws {
        let store = try await connectedStore()
        let slowPoll = Gate()
        fake.stub("GET /sandbox") { _ in
            try await slowPoll.wait()
            return (200, Fixture.data("sandbox-list"))
        }
        sleepGate.open()
        try await eventually { slowPoll.waits == 1 }
        await acceptedPause(store)
        // The held list was fetched before the Pause and still shows my-agent running; it is dropped.
        slowPoll.open()
        try await eventually { sleepGate.waits == 2 }
        #expect(store.actionFailures.isEmpty)
        #expect(store.boxes.first { $0.id == "sbx_0001" }?.phase.rawValue == "stopping")
        try await tick([("sbx_0001", "paused")])
        #expect(store.actionFailures.isEmpty)
        #expect(alerts.posts.isEmpty)
    }

    @Test func aPauseStillStoppingAtTheDeadlineSaysSoAndClearsOnceItLands() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        clock.advance(BoxStore.pauseDeadline - 1)
        try await tick([("sbx_0001", "stopping")])
        #expect(store.actionFailures.isEmpty)
        clock.advance(1)
        try await tick([("sbx_0001", "stopping")])
        let message = "my-agent is still stopping after 2 minutes and may still be billing. The Pause has not finished yet."
        #expect(store.actionFailures["sbx_0001"] == ActionFailure(message: message))
        try await eventually { alerts.posts.count == 1 }
        #expect(alerts.posts[0].message == message)
        try await tick([("sbx_0001", "paused")])
        #expect(store.actionFailures.isEmpty)
    }

    @Test func aPauseBackInRunningAfterTheDeadlineSaysSoWithoutASecondNotification() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        clock.advance(BoxStore.pauseDeadline)
        try await tick([("sbx_0001", "stopping")])
        try await eventually { alerts.posts.count == 1 }
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures["sbx_0001"] == ActionFailure(message: Self.stillRunning))
        await Task.yield()
        #expect(alerts.posts.count == 1)
    }

    @Test(arguments: [false, true])
    func aBoxThatGoesAwayEndsTheWatchSilently(readsGone: Bool) async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        try await tick(readsGone ? [("sbx_0001", "gone")] : [])
        #expect(store.actionFailures.isEmpty)
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures.isEmpty)
        #expect(alerts.posts.isEmpty)
    }

    @Test func removingTheKeyEndsTheWatch() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        store.removeKey()
        fake.stub("GET /account/whoami", fixture: "whoami")
        fake.stub("GET /sandbox") { _ in (200, Data("[\(String(decoding: ActionTests.box("sbx_0001", phase: "running", actions: []), as: UTF8.self))]".utf8)) }
        await store.saveKey("zb_test_other")
        try await eventually { store.boxes.count == 1 }
        #expect(store.actionFailures.isEmpty)
        #expect(alerts.posts.isEmpty)
    }

    @Test func aResumeBackInPausedShowsOnTheBoxWithoutANotification() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/sbx_0002/resume") { _ in (202, ActionTests.box("sbx_0002", phase: "starting", actions: [])) }
        await store.resume("sbx_0002")
        try await tick([("sbx_0002", "paused")])
        #expect(store.actionFailures["sbx_0002"] == ActionFailure(message: "demo-day is still paused. The Resume did not take effect. Try again."))
        await Task.yield()
        #expect(alerts.posts.isEmpty)
        #expect(alerts.permissionRequests == 0)
    }

    @Test(arguments: [true, false])
    func aCancelThatDidNotTakeEffectShowsOnTheBox(ofPause: Bool) async throws {
        let store = try await connectedStore()
        let (id, route, transit, landed) = ofPause
            ? ("sbx_0001", "pause", "stopping", "paused")
            : ("sbx_0002", "resume", "starting", "running")
        fake.stub("POST /sandbox/\(id)/\(route)") { _ in (202, ActionTests.box(id, phase: transit, actions: ["cancel_transition"])) }
        if ofPause { await store.pause(id) } else { await store.resume(id) }
        fake.stub("POST /sandbox/\(id)/transition/cancel") { _ in (200, Data(#"{"outcome":"cancelling","reason":null}"#.utf8)) }
        fake.stub("GET /sandbox") { _ in (200, Data("[\(String(decoding: ActionTests.box(id, phase: transit, actions: []), as: UTF8.self))]".utf8)) }
        await store.cancelTransition(id)
        #expect(store.actionFailures.isEmpty)
        try await tick([(id, landed)])
        let message = ofPause
            ? "n finished pausing, so the Cancel did not take effect. It is paused and not billing."
            : "n finished resuming, so the Cancel did not take effect. It is running and billing."
        #expect(store.actionFailures[id] == ActionFailure(message: message))
        await Task.yield()
        #expect(alerts.posts.isEmpty)
    }

    @Test func aCancelThatTookEffectRaisesNothing() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        fake.stub("POST /sandbox/sbx_0001/transition/cancel") { _ in (200, Data(#"{"outcome":"cleared","reason":null}"#.utf8)) }
        // The fixture list shows my-agent running again, which is what the Cancel asked for.
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        await store.cancelTransition("sbx_0001")
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures.isEmpty)
        #expect(alerts.posts.isEmpty)
    }

    @Test func aFailedPauseLineClearsOnceAPollShowsTheBoxPaused() async throws {
        let store = try await connectedStore()
        fake.stub("POST /sandbox/sbx_0001/pause") { _ in throw URLError(.timedOut) }
        await store.pause("sbx_0001")
        #expect(store.actionFailures["sbx_0001"] == Self.offline)
        // The response was lost but Zipbox paused it.
        try await tick([("sbx_0001", "paused")])
        #expect(store.actionFailures.isEmpty)
        #expect(alerts.posts.isEmpty)
    }

    @Test func aDidNotTakeEffectLineClearsOnceAPollShowsTheBoxPaused() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures["sbx_0001"] != nil)
        try await tick([("sbx_0001", "paused")])
        #expect(store.actionFailures.isEmpty)
    }

    @Test func permissionIsAskedOnTheFirstPauseOnly() async throws {
        let store = try await connectedStore()
        #expect(alerts.permissionRequests == 0)
        await acceptedPause(store)
        try await eventually { alerts.permissionRequests == 1 }
        try await tick([("sbx_0001", "paused")])
        fake.stub("POST /sandbox/sbx_0002/resume") { _ in (200, ActionTests.box("sbx_0002", phase: "running", actions: [])) }
        await store.resume("sbx_0002")
        await acceptedPause(store)
        await Task.yield()
        #expect(alerts.permissionRequests == 1)
    }

    @Test(arguments: [false, true])
    func withoutPermissionTheBoxStillSaysSoAndNothingIsPosted(requestFails: Bool) async throws {
        let declined = FakeNotifier(granted: requestFails ? nil : false)
        let store = try await connectedStore(notifier: declined.notifier)
        await acceptedPause(store)
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures["sbx_0001"] == ActionFailure(message: Self.stillRunning))
        try await eventually { declined.permissionRequests == 1 }
        await Task.yield()
        #expect(declined.posts.isEmpty)
        // Nothing else broke: polling goes on and the line clears once the Box is paused.
        try await tick([("sbx_0001", "paused")])
        #expect(store.actionFailures.isEmpty)
    }

    @Test func theMenuBarLabelSaysWhenTheCountIsStale() async throws {
        let store = try await connectedStore()
        let fresh = store.menuBarAccessibilityLabel
        #expect(!fresh.contains("not updated"))
        let shown = try #require(store.lastRefresh)
        fake.stub("GET /sandbox") { _ in throw URLError(.notConnectedToInternet) }
        clock.advance(60)
        sleepGate.open()
        try await eventually { store.isStale && sleepGate.waits == 2 }
        #expect(store.menuBarAccessibilityLabel == "\(fresh), not updated since \(shown.formatted(date: .omitted, time: .shortened))")
        fake.stub("GET /sandbox", fixture: "sandbox-list")
        sleepGate.open()
        try await eventually { !store.isStale }
        #expect(store.menuBarAccessibilityLabel == fresh)
    }

    /// XYZ-029.01: the AppKit status item draws exactly this, so the mark dims, the count follows the preference, and the label goes along.
    @Test func theMenuBarItemDimsAndCountsFromTheStore() async throws {
        let store = try await connectedStore()
        let fresh = store.menuBarItem(showCount: true)
        #expect(fresh == .init(dimmed: false, sending: false, count: "2", accessibilityLabel: "XYZ, 2 Boxes running"))
        #expect(store.menuBarItem(showCount: false).count == nil)
        fake.stub("GET /sandbox") { _ in throw URLError(.notConnectedToInternet) }
        sleepGate.open()
        try await eventually { store.isStale && sleepGate.waits == 2 }
        let stale = store.menuBarItem(showCount: true)
        #expect(stale.dimmed)
        #expect(stale.count == "2")
        #expect(stale.accessibilityLabel == store.menuBarAccessibilityLabel)
        #expect(stale.accessibilityLabel.contains("not updated since"))
        try await tick([("sbx_0001", "running"), ("sbx_0002", "paused")])
        #expect(store.menuBarItem(showCount: true) == .init(dimmed: false, sending: false, count: "1", accessibilityLabel: "XYZ, 1 Box running"))
    }

    @Test func theMenuBarLabelSaysNotUpdatedBeforeAnyGoodRefresh() async throws {
        fake.stub("GET /sandbox") { _ in throw URLError(.notConnectedToInternet) }
        let store = BoxStore(client: ZipboxClient(transport: fake.transport), keyStore: keys, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        store.start()
        try await eventually { store.isStale }
        #expect(store.menuBarAccessibilityLabel == "XYZ, not updated")
    }
}

/// Records what the store would have shown as notifications. `granted` nil makes the permission request throw.
final class FakeNotifier: @unchecked Sendable {
    private let lock = NSLock()
    private var _posts: [(name: String, message: String)] = []
    private var _permissionRequests = 0
    private let granted: Bool?

    init(granted: Bool? = true) { self.granted = granted }

    var posts: [(name: String, message: String)] { lock.withLock { _posts } }
    var permissionRequests: Int { lock.withLock { _permissionRequests } }

    var notifier: PauseNotifier {
        PauseNotifier {
            self.lock.withLock { self._permissionRequests += 1 }
            guard let granted = self.granted else { throw URLError(.cancelled) }
            return granted
        } post: { name, message in
            self.lock.withLock { self._posts.append((name, message)) }
        }
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _date = Date(timeIntervalSince1970: 1_800_000_000)

    var date: Date { lock.withLock { _date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { _date += seconds } }
}

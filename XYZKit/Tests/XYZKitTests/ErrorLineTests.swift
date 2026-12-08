import Foundation
import Testing
@testable import XYZKit

/// XYZ-028: a line that only says the request did not get through goes at the next good refresh; a Pause that is
/// still running says so instead; a refusal stays; every line can be dismissed. Uses the XYZ-027 suite's helpers.
extension PauseWatchTests {
    static let didNotReach = ActionFailure(message: "my-agent is still running and still billing. The Pause did not reach Zipbox. Try again.")
    nonisolated static let offlineError: @Sendable () throws -> (Int, Data) = { throw URLError(.notConnectedToInternet) }

    /// Sends `action` on its Box with the request answering `answer`, and returns the Box id.
    func failing(_ action: String, _ answer: @escaping @Sendable () throws -> (Int, Data), on store: BoxStore) async -> String {
        let (id, route): (String, String) = switch action {
        case "pause": ("sbx_0001", "POST /sandbox/sbx_0001/pause")
        case "resume": ("sbx_0002", "POST /sandbox/sbx_0002/resume")
        case "cancel": ("sbx_0003", "POST /sandbox/sbx_0003/transition/cancel")
        case "restart": ("sbx_0001", "POST /sandbox/sbx_0001/reset")
        case "delete": ("sbx_0001", "DELETE /sandbox/sbx_0001")
        default: ("sbx_0001", "POST /sandbox/sbx_0001/fork")
        }
        fake.stub(route) { _ in try answer() }
        switch action {
        case "pause": await store.pause(id)
        case "resume": await store.resume(id)
        case "cancel": await store.cancelTransition(id)
        case "restart": await store.restart(id)
        case "delete": _ = await store.delete(id, keepBackup: true)
        default: _ = await store.fork(id, name: "my-agent-2")
        }
        return id
    }

    /// The Box sits where it was (a Resume from paused: still paused), so only the rule clears the line.
    @Test(arguments: [("resume", "paused"), ("cancel", "starting"), ("restart", "running"), ("delete", "running"), ("fork", "running")])
    func aCouldNotReachLineClearsAtTheNextGoodRefresh(action: String, phase: String) async throws {
        let store = try await connectedStore()
        let id = await failing(action, Self.offlineError, on: store)
        #expect(store.actionFailures[id]?.kind == .unreachable)
        try await tick([(id, phase)])
        #expect(store.actionFailures.isEmpty)
        #expect(alerts.posts.isEmpty)
    }

    @Test(arguments: [503, 429])
    func aServerErrorOrRateLimitClearsLikeCouldNotReach(status: Int) async throws {
        let store = try await connectedStore()
        let id = await failing("resume", { (status, ActionTests.error("unavailable", "Zipbox is busy.")) }, on: store)
        #expect(store.actionFailures[id] == ActionFailure(message: "Zipbox is busy.", kind: .unreachable))
        try await tick([(id, "paused")])
        #expect(store.actionFailures.isEmpty)
    }

    @Test(arguments: [0, 503, 429])
    func aPauseThatDidNotGetThroughThenStillRunningSaysItIsStillBilling(status: Int) async throws {
        let store = try await connectedStore()
        let id = await failing("pause", { status == 0 ? try Self.offlineError() : (status, Data()) }, on: store)
        try await tick([(id, "running")])
        #expect(store.actionFailures[id] == Self.didNotReach)
        try await eventually { alerts.posts.count == 1 }
        #expect(alerts.posts[0].name == "my-agent" && alerts.posts[0].message == Self.didNotReach.message)
        // It stays, even once the Box is paused from elsewhere, and posts nothing more.
        try await tick([(id, "running")])
        try await tick([(id, "paused")])
        await Task.yield()
        #expect(store.actionFailures[id] == Self.didNotReach)
        #expect(alerts.posts.count == 1)
        // The next action on that Box clears it.
        await acceptedPause(store)
        #expect(store.actionFailures.isEmpty)
    }

    @Test func aPauseThatDidNotGetThroughThenStillStoppingKeepsWaiting() async throws {
        let store = try await connectedStore()
        let id = await failing("pause", Self.offlineError, on: store)
        try await tick([(id, "stopping")])
        #expect(store.actionFailures[id] == Self.offline)
        try await tick([(id, "running")])
        #expect(store.actionFailures[id] == Self.didNotReach)
    }

    @Test(arguments: ["pause", "resume"])
    func aStaleRefreshClearsNothing(action: String) async throws {
        let store = try await connectedStore()
        let id = await failing(action, Self.offlineError, on: store)
        fake.stub("GET /sandbox") { _ in throw URLError(.notConnectedToInternet) }
        let waits = sleepGate.waits
        sleepGate.open()
        try await eventually { store.isStale && sleepGate.waits == waits + 1 }
        #expect(store.actionFailures[id] == Self.offline)
        await Task.yield()
        #expect(alerts.posts.isEmpty)
        // The good refresh after it does.
        try await tick([(id, action == "pause" ? "running" : "paused")])
        #expect(store.actionFailures[id] == (action == "pause" ? Self.didNotReach : nil))
    }

    @Test(arguments: ["pause", "resume"])
    func aPollFetchedBeforeTheFailureClearsNothing(action: String) async throws {
        let store = try await connectedStore()
        let slowPoll = Gate()
        fake.stub("GET /sandbox") { _ in
            try await slowPoll.wait()
            return (200, Fixture.data("sandbox-list"))
        }
        sleepGate.open()
        try await eventually { slowPoll.waits == 1 }
        let id = await failing(action, Self.offlineError, on: store)
        // The held list was fetched before the request failed; it is dropped.
        slowPoll.open()
        try await eventually { sleepGate.waits == 2 }
        #expect(store.actionFailures[id] == Self.offline)
        await Task.yield()
        #expect(alerts.posts.isEmpty)
    }

    @Test(arguments: [(409, "conflict", false), (402, "insufficient_credits", true)])
    func aRefusalStaysUntilTheNextAction(status: Int, code: String, needsCredit: Bool) async throws {
        let store = try await connectedStore()
        let id = await failing("resume", { (status, ActionTests.error(code, "Zipbox says no.")) }, on: store)
        let refusal = ActionFailure(message: "Zipbox says no.", needsCredit: needsCredit)
        try await tick([(id, "paused")])
        try await tick([(id, "paused")])
        #expect(store.actionFailures[id] == refusal)
        fake.stub("POST /sandbox/sbx_0002/resume") { _ in (200, ActionTests.box("sbx_0002", phase: "running", actions: [])) }
        await store.resume(id)
        #expect(store.actionFailures.isEmpty)
    }

    @Test func aForkRefusalStays() async throws {
        let store = try await connectedStore()
        let id = await failing("fork", { (409, ActionTests.error("source_busy", "Busy.")) }, on: store)
        try await tick([(id, "running")])
        #expect(store.actionFailures[id]?.message == "Zipbox is busy with this Box. Try the Fork again in a minute.")
    }

    @Test func aDecodingFailureIsNotACouldNotReach() async throws {
        let store = try await connectedStore()
        let id = await failing("restart", { (200, Data("{}".utf8)) }, on: store)
        let unreadable = ActionFailure(message: "XYZ could not read Zipbox's answer. Check the Box before trying again.")
        #expect(store.actionFailures[id] == unreadable)
        try await tick([(id, "running")])
        #expect(store.actionFailures[id] == unreadable)
    }

    @Test func dismissRemovesOnlyThatBoxsLine() async throws {
        let store = try await connectedStore()
        let refused: @Sendable () throws -> (Int, Data) = { (409, ActionTests.error("conflict", "Busy.")) }
        let first = await failing("restart", refused, on: store)
        let second = await failing("resume", refused, on: store)
        store.dismissFailure(first)
        #expect(store.actionFailures.keys.sorted() == [second])
    }

    @Test func dismissingACouldNotReachPauseEndsItsWatch() async throws {
        let store = try await connectedStore()
        let id = await failing("pause", Self.offlineError, on: store)
        store.dismissFailure(id)
        try await tick([(id, "running")])
        #expect(store.actionFailures.isEmpty)
        await Task.yield()
        #expect(alerts.posts.isEmpty)
    }

    @Test func dismissingKeepsTheWatchOnAnAcceptedPause() async throws {
        let store = try await connectedStore()
        await acceptedPause(store)
        clock.advance(BoxStore.pauseDeadline)
        try await tick([("sbx_0001", "stopping")])
        #expect(store.actionFailures["sbx_0001"] != nil)
        store.dismissFailure("sbx_0001")
        #expect(store.actionFailures.isEmpty)
        // The Pause then turns out not to have taken effect: the alarm is still raised.
        try await tick([("sbx_0001", "running")])
        #expect(store.actionFailures["sbx_0001"] == ActionFailure(message: Self.stillRunning))
    }
}

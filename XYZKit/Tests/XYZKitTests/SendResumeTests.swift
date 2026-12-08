import Foundation
import Testing
@testable import XYZKit

/// XYZ-029.07: resuming starts billing, so only the Resume press resumes a Box, and Pause when done pauses only
/// after a Send that fully arrived.
@MainActor
@Suite("Send to a paused Box (XYZ-029.07)", .timeLimit(.minutes(1)))
struct SendResumeTests {
    let box = FakeBox()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let pollGate = Gate()
    let temp = TempFolder()
    let notifier = FakeNotifier()

    static let resumeRoute = "POST /sandbox/sbx_0002/resume"
    static let pauseRoute = "POST /sandbox/sbx_0002/pause"

    /// demo-day (sbx_0002, Medium) as a list row.
    nonisolated static func demoDay(_ phase: String, _ actions: [String]) -> Data {
        let list = actions.map { "\"\($0)\"" }.joined(separator: ",")
        return Data(#"{"id":"sbx_0002","name":"demo-day","phase":"\#(phase)","tier":"m","allowedActions":[\#(list)]}"#.utf8)
    }

    /// sbx_0001 my-agent runs and sbx_0002 demo-day is paused in the fixture list.
    func connectedStore() async throws -> BoxStore {
        box.fake.stub("GET /sandbox", fixture: "sandbox-list")
        box.fake.stub("GET /files", fixture: "files-list")
        let detail = FakeBox.detail.replacingOccurrences(of: "sbx_0001", with: "sbx_0002").replacingOccurrences(of: "my-agent", with: "demo-day")
        box.fake.stub("GET /sandbox/sbx_0002") { _ in (200, Data(detail.utf8)) }
        box.fake.stub(Self.pauseRoute) { _ in (200, Self.demoDay("paused", ["resume"])) }
        let gate = pollGate, poll = BoxStore.pollInterval
        let store = BoxStore(client: ZipboxClient(transport: box.fake.transport), keyStore: keys, sleep: { duration in
            if duration == poll { try await gate.wait() }
        })
        store.notifier = notifier.notifier
        store.start()
        try await eventually { pollGate.waits == 1 }
        return store
    }

    /// The next poll lists my-agent running and demo-day in `phase`; returns once that tick has been applied.
    func tick(_ phase: String, _ actions: [String] = []) async throws {
        let mine = String(decoding: ActionTests.box("sbx_0001", phase: "running", actions: ["pause"]), as: UTF8.self)
        let body = Data("[\(mine),\(String(decoding: Self.demoDay(phase, actions), as: UTF8.self))]".utf8)
        box.fake.stub("GET /sandbox") { _ in (200, body) }
        let waits = pollGate.waits
        pollGate.open()
        try await eventually { pollGate.waits == waits + 1 }
    }

    func items() throws -> [URL] {
        try temp.write("src/one.txt", Data(repeating: 1, count: 300))
        return [temp.url("src/one.txt")]
    }

    func listed(_ store: BoxStore) -> Bool {
        if case .loaded = store.sendDraft?.listing { return true }
        return false
    }

    /// From demo-day's detail screen: Resume pressed (Zipbox answers running), then on the confirmation.
    func resumedAndConfirming(_ store: BoxStore, _ urls: [URL], pauseWhenDone: Bool) async throws {
        box.fake.stub(Self.resumeRoute) { _ in (200, Self.demoDay("running", ["pause"])) }
        store.openSend(urls, on: "sbx_0002")
        store.setPauseWhenDone(pauseWhenDone)
        await store.resumeForSend()
        try await eventually { listed(store) && store.sendDraft?.plan != nil }
        store.useSendDestination()
        #expect(store.sendDraft?.step == .confirm)
    }

    // MARK: Resume only on the press

    @Test func nothingResumesAPausedBoxUntilResumeIsPressed() async throws {
        let store = try await connectedStore()
        let urls = try items()
        store.openSend(urls)
        #expect(store.sendBoxes.map(\.id).prefix(3) == ["sbx_0001", "sbx_0006", "sbx_0002"], "paused Boxes come after running ones")
        let demo = try #require(store.boxes.first { $0.id == "sbx_0002" })
        #expect(store.sendUnavailableReason(demo) == nil)
        #expect(store.sendResumeWarning(demo)
                == "Choosing a Destination needs demo-day running. Resuming starts billing at $0.0274/hr, drawn from Credit until the Box is paused again.")

        // Choosing it, polls, Back, a drop, and opening it from its detail screen: none of them resume it.
        store.chooseSendBox("sbx_0002")
        #expect(store.sendDraft?.step == .resume)
        #expect(store.sendDraft?.pauseWhenDone == false, "Pause when done is ticked by default")
        try await tick("paused", ["resume"])
        store.addToSend(urls)
        store.useSendDestination()
        store.startSend()
        #expect(store.sendDraft?.step == .resume)
        #expect(store.sendBack())
        #expect(store.sendDraft?.step == .box)
        store.openSend(urls, on: "sbx_0002")
        #expect(store.sendDraft?.step == .resume && store.sendDraft?.boxFixed == true, "the Box step is skipped from the detail screen")
        try await tick("paused", ["resume"])
        #expect(!store.sendBack(), "Back from the Resume step started on the detail screen leaves")
        #expect(box.fake.requestCount(Self.resumeRoute) == 0, "a paused Box was resumed without the Resume press")
        #expect(box.fake.requestCount("GET /files") == 0 && box.writes.isEmpty)
        #expect(box.fake.requestCount("POST /exec") == 0, "a check ran on a paused Box")
        #expect(store.sendDraft?.resumedBox == nil)

        // The press resumes it once, and the Send goes on to the Destination without starting over.
        box.fake.stub(Self.resumeRoute) { _ in (200, Self.demoDay("running", ["pause"])) }
        await store.resumeForSend()
        #expect(box.fake.requestCount(Self.resumeRoute) == 1)
        #expect(store.sendDraft?.step == .destination)
        #expect(store.sendDraft?.urls == urls)
        try await eventually { listed(store) }
        #expect(store.sendDraft?.folder == SendDraft.firstDestination)
        // The confirmation's checks (XYZ-029.05) run only now, on the running Box, and resume nothing.
        try await eventually { store.sendDraft?.plan != nil }
        store.useSendDestination()
        try await eventually { box.fake.requestCount("POST /exec") > 0 }
        #expect(box.fake.requestCount(Self.resumeRoute) == 1)
    }

    @Test func aBoxThatComesUpLaterContinuesToTheDestinationThroughThe401Window() async throws {
        let store = try await connectedStore()
        box.fake.stub(Self.resumeRoute) { _ in (202, Self.demoDay("starting", ["cancel_transition"])) }
        // Just after a Resume the Box may not know its token yet.
        let answers = Answers([(401, Data(#"{"error":"unauthorized"}"#.utf8)), (200, Fixture.data("files-list"))])
        box.fake.stub("GET /files") { _ in answers.next() }
        store.openSend(try items(), on: "sbx_0002")
        await store.resumeForSend()
        #expect(store.sendDraft?.step == .resume, "the Destination step opened before the Box was running")
        try await tick("starting", ["cancel_transition"])
        #expect(store.sendDraft?.step == .resume)
        #expect(box.fake.requestCount("GET /files") == 0 && box.fake.requestCount("POST /exec") == 0, "the Box was used before it was running")
        try await tick("running", ["pause"])
        #expect(store.sendDraft?.step == .destination)
        try await eventually { listed(store) }
        #expect(box.fake.requestCount("GET /files") == 2)
        #expect(box.fake.requestCount(Self.resumeRoute) == 1)
    }

    @Test func aResumeThatFailsOrDoesNotTakeEffectStaysWithTheReasonAndSendsNothing() async throws {
        let store = try await connectedStore()
        box.fake.stub(Self.resumeRoute) { _ in (402, ActionTests.error("insufficient_credits", "Add Credit to resume this Box.")) }
        store.openSend(try items(), on: "sbx_0002")
        await store.resumeForSend()
        #expect(store.sendDraft?.step == .resume)
        #expect(store.actionFailures["sbx_0002"]?.message == "Add Credit to resume this Box.")
        #expect(store.actionFailures["sbx_0002"]?.needsCredit == true)
        #expect(store.sendPauseOffer == nil, "a Box still paused was offered a Pause")

        box.fake.stub(Self.resumeRoute) { _ in (202, Self.demoDay("starting", ["cancel_transition"])) }
        await store.resumeForSend()
        try await tick("paused", ["resume"])
        #expect(store.actionFailures["sbx_0002"]?.message == "demo-day is still paused. The Resume did not take effect. Try again.")
        #expect(store.sendDraft?.step == .resume)
        #expect(box.fake.requestCount("GET /files") == 0 && box.writes.isEmpty && box.scripts.isEmpty, "something was sent")
    }

    // MARK: Pause again on leaving

    @Test func leavingAfterAResumeOffersAPauseAndOnlyThen() async throws {
        let store = try await connectedStore()
        let urls = try items()
        store.openSend(urls, on: "sbx_0001")
        #expect(store.sendPauseOffer == nil, "a Box that was already running was offered a Pause")

        try await resumedAndConfirming(store, urls, pauseWhenDone: false)
        #expect(store.sendPauseOffer?.id == "sbx_0002")
        await store.pauseAfterSend("sbx_0002")
        #expect(box.fake.requestCount(Self.pauseRoute) == 1)

        // Still on its way up: the offer cancels the Resume instead.
        box.fake.stub(Self.resumeRoute) { _ in (202, Self.demoDay("starting", ["cancel_transition"])) }
        box.fake.stub("POST /sandbox/sbx_0002/transition/cancel") { _ in (200, Data(#"{"outcome":"cleared"}"#.utf8)) }
        store.openSend(urls, on: "sbx_0002")
        await store.resumeForSend()
        #expect(store.sendPauseOffer?.id == "sbx_0002")
        await store.pauseAfterSend("sbx_0002")
        #expect(box.fake.requestCount("POST /sandbox/sbx_0002/transition/cancel") == 1)
    }

    @Test func cancellingASendToAResumedBoxOffersAPauseOnceItEnds() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        try await resumedAndConfirming(store, try items(), pauseWhenDone: false)
        store.startSend()
        try await eventually { hold.waits == 1 }
        #expect(store.sendPauseOffer == nil, "a Pause was offered while the Send was running")
        store.cancelSend(on: "sbx_0002")
        try await eventually { store.sendDraft?.step == .done }
        #expect(store.sendPauseOffer?.id == "sbx_0002")
        #expect(box.fake.requestCount(Self.pauseRoute) == 0, "the Box was paused without being asked")
    }

    // MARK: Pause when done

    @Test func pauseWhenDonePausesAfterASendThatFullyArrivedAndOnlyWhenTicked() async throws {
        let store = try await connectedStore()
        try await resumedAndConfirming(store, try items(), pauseWhenDone: false)
        store.startSend()
        try await eventually { store.sendResults["sbx_0002"] != nil }
        #expect(store.sendResults["sbx_0002"]?.last?.succeeded == true)
        #expect(box.fake.requestCount(Self.pauseRoute) == 0, "unticked, but the Box was paused")
        #expect(store.sendPauseOffer == nil, "a Send that fully arrived offered a Pause")

        try await tick("paused", ["resume"])
        try await resumedAndConfirming(store, try items(), pauseWhenDone: true)
        store.startSend()
        try await eventually { box.fake.requestCount(Self.pauseRoute) == 1 }
        try await eventually { store.boxes.first { $0.id == "sbx_0002" }?.phase == .paused }
        #expect(store.actionFailures["sbx_0002"] == nil)
    }

    enum Ending: CaseIterable { case cancelled, failed, partial }

    @Test(arguments: Ending.allCases)
    func pauseWhenDoneNeverPausesAfterASendThatDidNotFullyArrive(_ ending: Ending) async throws {
        let store = try await connectedStore()
        let hold = Gate()
        var urls = try items()
        switch ending {
        case .cancelled:
            box.onWrite = { _, _ in
                try await hold.wait()
                return (200, Fixture.data("files-write"))
            }
        case .failed:
            box.onWrite = { _, _ in (403, Data(#"{"error":"Permission denied"}"#.utf8)) }
        case .partial:
            store.sendLimit = 4096
            try temp.write("src/big.bin", Data(repeating: 7, count: 5000))
            urls.append(temp.url("src/big.bin"))
        }
        try await resumedAndConfirming(store, urls, pauseWhenDone: true)
        store.startSend()
        if ending == .cancelled {
            try await eventually { hold.waits == 1 }
            store.cancelSend(on: "sbx_0002")
        }
        try await eventually { store.actionFailures["sbx_0002"] != nil }

        let result = try #require(store.sendResults["sbx_0002"]?.last)
        let why = switch ending {
        case .cancelled: "the Send was cancelled"
        case .failed: "the Send stopped"
        case .partial: "not everything arrived"
        }
        switch ending {
        case .cancelled: #expect(result.outcome == .cancelled)
        case .failed: #expect(result.outcome != .arrived && result.outcome != .cancelled)
        case .partial: #expect(result.outcome == .arrived && result.notArrived == ["big.bin"])
        }
        #expect(box.fake.requestCount(Self.pauseRoute) == 0, "Pause when done paused after a Send that did not fully arrive")
        #expect(store.actionFailures["sbx_0002"]?.message == "demo-day was not paused, because \(why). It is still running and billing.")
        try await eventually { notifier.posts.contains { $0.message.hasPrefix("demo-day was not paused") } }
        #expect(store.sendPauseOffer?.id == "sbx_0002", "the Box left running was not offered a Pause")
    }

    // MARK: With a queue (XYZ-029.06) and with the screen closed

    @Test func pauseWhenDoneWaitsForTheLastSendQueuedToTheBox() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        try await resumedAndConfirming(store, try items(), pauseWhenDone: true)
        store.startSend()
        try await eventually { hold.waits == 1 }
        // A second Send to the now running Box, which waits behind the first.
        try temp.write("src/two.txt", Data(repeating: 3, count: 200))
        store.openSend([temp.url("src/two.txt")], on: "sbx_0002")
        try await eventually { listed(store) && store.sendDraft?.plan != nil }
        store.useSendDestination()
        store.startSend()
        #expect(store.waitingSends(on: "sbx_0002") == 1)

        hold.open()
        try await eventually { hold.waits == 2 }
        #expect(store.sendResults["sbx_0002"]?.last?.succeeded == true)
        #expect(box.fake.requestCount(Self.pauseRoute) == 0, "Pause when done paused with a Send still queued to the Box")
        hold.open()
        try await eventually { store.sendJobs.isEmpty }
        try await eventually { box.fake.requestCount(Self.pauseRoute) == 1 }
    }

    @Test(arguments: [Ending.cancelled, .failed])
    func aResumedBoxLeftRunningAfterTheScreenClosedSaysSo(_ ending: Ending) async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            guard ending == .cancelled else { return (403, Data(#"{"error":"Permission denied"}"#.utf8)) }
            return (200, Fixture.data("files-write"))
        }
        try await resumedAndConfirming(store, try items(), pauseWhenDone: false)
        store.startSend()
        try await eventually { hold.waits == 1 }
        store.closeSend()
        if ending == .cancelled { store.cancelSend(on: "sbx_0002") } else { hold.open() }
        try await eventually { store.actionFailures["sbx_0002"] != nil }

        let why = ending == .cancelled ? "the Send was cancelled" : "the Send stopped"
        let message = "demo-day was not paused, because \(why). It is still running and billing."
        #expect(store.actionFailures["sbx_0002"]?.message == message)
        try await eventually { notifier.posts.contains { $0.message == message } }
        #expect(box.fake.requestCount(Self.pauseRoute) == 0)
    }

    @Test func aBoxPausedByHandDuringItsSendIsNotReportedAsStillBilling() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        try await resumedAndConfirming(store, try items(), pauseWhenDone: false)
        store.startSend()
        try await eventually { hold.waits == 1 }
        await store.pause("sbx_0002")
        store.cancelSend(on: "sbx_0002")
        try await eventually { store.sendJobs.isEmpty }
        #expect(store.actionFailures["sbx_0002"] == nil, "a paused Box was said to be still running")
        #expect(box.fake.requestCount(Self.pauseRoute) == 1)
    }
}

/// Answers in order, then the last one again.
final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [(Int, Data)]

    init(_ answers: [(Int, Data)]) { queue = answers }

    func next() -> (Int, Data) {
        lock.withLock { queue.count > 1 ? queue.removeFirst() : queue[0] }
    }
}

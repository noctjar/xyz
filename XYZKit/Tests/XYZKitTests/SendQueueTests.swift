import Foundation
import Testing
@testable import XYZKit

/// XYZ-029.06: one Send at a time per Box, side by side across Boxes. Uses the Send screen suite's helpers.
extension SendScreenTests {
    /// Writes wait on `hold` until it opens.
    func holdWrites() -> Gate {
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        return hold
    }

    /// The first Send (one.txt and site) writing on my-agent, held, and a second (two.txt) confirmed and started.
    func twoSendsToMyAgent(_ store: BoxStore, hold: Gate) async throws -> (first: SendDraft, second: SendDraft) {
        try await confirming(store, try items())
        store.startSend()
        let first = try #require(store.sendDraft)
        try await eventually { hold.waits == 1 }
        try temp.write("src/two.txt", Data(repeating: 3, count: 200))
        try await confirming(store, [temp.url("src/two.txt")])
        let waits = "A Send to my-agent is running. This one starts when it ends."
        #expect(store.sendWaitMessage(try #require(store.sendDraft)) == waits)
        store.startSend()
        let second = try #require(store.sendDraft)
        #expect(second.step == .sending)
        #expect(store.sendWaitMessage(second) == waits)
        #expect(store.sendWaitMessage(first) == nil)
        return (first, second)
    }

    @Test func aSecondSendToTheSameBoxWaitsForTheFirstAndSaysSo() async throws {
        let store = try await connectedStore()
        let hold = holdWrites()
        let (first, second) = try await twoSendsToMyAgent(store, hold: hold)

        #expect(store.sendsAhead(of: first) == 0)
        #expect(store.sendsAhead(of: second) == 1)
        #expect(store.waitingSends(on: "sbx_0001") == 1)
        #expect(box.writes.count == 1, "the second Send wrote while the first was sending")
        #expect(store.quitQuestion == "Quit XYZ and stop sending to my-agent?")
        let item = store.menuBarItem(showCount: true)
        #expect(item.sending)
        #expect(item.accessibilityLabel == "XYZ, 2 Boxes running, sending to my-agent")

        hold.open()
        try await eventually { hold.waits == 2 }
        #expect(store.sendResults["sbx_0001"]?.last?.message == "Sent 2 items to /root/workspace.")
        #expect(store.sendsAhead(of: second) == 0)
        #expect(store.waitingSends(on: "sbx_0001") == 0)
        #expect(store.runningSend(on: "sbx_0001") != nil)
        #expect(store.sendWaitMessage(second) == nil)

        hold.open()
        try await eventually { store.sendDraft?.step == .done }
        #expect(store.sendDraft?.result?.message == "Sent 1 item to /root/workspace.")
        #expect(store.sendResults["sbx_0001"]?.last?.message == "Sent 1 item to /root/workspace.")
        #expect(store.sendJobs.isEmpty && store.sendProgress.isEmpty)
        #expect(store.quitQuestion == nil)
        #expect(!store.menuBarItem(showCount: true).sending)
        try await eventually { notifier.posts.count == 2 }
    }

    @Test func sendsToDifferentBoxesRunSideBySide() async throws {
        let store = try await connectedStore()
        let hold = holdWrites()
        let list = String(decoding: Fixture.data("sandbox-list"), as: UTF8.self)
            .replacingOccurrences(of: #""phase": "paused""#, with: #""phase": "running""#)
        box.fake.stub("GET /sandbox") { _ in (200, Data(list.utf8)) }
        box.fake.stub("GET /sandbox/sbx_0002") { _ in (200, Data(FakeBox.detail.utf8)) }
        pollGate.open()
        try await eventually { pollGate.waits == 2 && store.boxes.first { $0.id == "sbx_0002" }?.phase == .running }

        try await confirming(store, try items())
        store.startSend()
        try await eventually { hold.waits == 1 }
        try temp.write("src/two.txt", Data(repeating: 3, count: 200))
        store.openSend([temp.url("src/two.txt")], on: "sbx_0002")
        try await eventually { listed(store) != nil && store.sendDraft?.plan != nil }
        store.useSendDestination()
        store.startSend()

        try await eventually { hold.waits == 2 }
        #expect(store.runningSend(on: "sbx_0001") != nil && store.runningSend(on: "sbx_0002") != nil)
        #expect(store.waitingSends(on: "sbx_0001") == 0 && store.waitingSends(on: "sbx_0002") == 0)
        #expect(store.quitQuestion == "Quit XYZ and stop sending to demo-day and my-agent?")
        #expect(store.menuBarItem(showCount: false).accessibilityLabel.hasSuffix(", sending to demo-day and my-agent"))

        hold.open()
        try await eventually { store.sendResults.count == 2 && store.sendJobs.isEmpty }
        #expect(store.sendResults.values.joined().filter(\.succeeded).count == 2)
    }

    @Test func cancellingAWaitingSendEndsItAtOnceWithNothingSent() async throws {
        let store = try await connectedStore()
        let hold = holdWrites()
        let (_, second) = try await twoSendsToMyAgent(store, hold: hold)

        store.cancelSend(second)
        let cancelled = "The Send to /root/workspace was cancelled. Nothing arrived. Did not arrive: two.txt."
        #expect(store.sendDraft?.step == .done)
        #expect(store.sendDraft?.result?.message == cancelled)
        #expect(store.sendResults["sbx_0001"]?.last?.message == cancelled)
        #expect(store.waitingSends(on: "sbx_0001") == 0)
        #expect(store.sendProgress["sbx_0001"] != nil, "the first Send's progress went with the second")

        hold.open()
        try await eventually { store.sendJobs.isEmpty }
        #expect(store.sendResults["sbx_0001"]?.last?.message == "Sent 2 items to /root/workspace.")
        #expect(box.writes.count == 1, "the cancelled Send wrote to the Box")
    }

    @Test func cancelOnTheBoxStopsTheRunningSendAndTheWaitingOneStarts() async throws {
        let store = try await connectedStore()
        let hold = holdWrites()
        let (_, second) = try await twoSendsToMyAgent(store, hold: hold)

        store.cancelSend(on: "sbx_0001")
        try await eventually { hold.waits == 2 }
        #expect(store.sendResults["sbx_0001"]?.last?.outcome == .cancelled)
        #expect(store.sendsAhead(of: second) == 0)
        #expect(store.sendDraft?.step == .sending)

        hold.open()
        try await eventually { store.sendDraft?.step == .done }
        #expect(store.sendDraft?.result?.succeeded == true)
        // The cancelled Send's report stays beside the later success, newest last, each dismissed on its own.
        let messages = store.sendResults["sbx_0001"]?.map(\.message)
        #expect(messages == ["The Send to /root/workspace was cancelled. Nothing arrived. Did not arrive: one.txt, site.",
                             "Sent 1 item to /root/workspace."])
        store.dismissSendResult("sbx_0001", at: 1)
        #expect(store.sendResults["sbx_0001"]?.map(\.outcome) == [.cancelled])
        store.dismissSendResult("sbx_0001", at: 0)
        #expect(store.sendResults["sbx_0001"] == nil)
    }

    @Test func removingTheKeyCancelsEverySendRunningOrWaiting() async throws {
        let store = try await connectedStore()
        let hold = holdWrites()
        _ = try await twoSendsToMyAgent(store, hold: hold)
        let tasks = try #require(store.sendJobs["sbx_0001"]).map(\.task)
        #expect(tasks.count == 2)

        store.removeKey()
        #expect(store.sendJobs.isEmpty && store.sendProgress.isEmpty && store.sendDraft == nil)
        for task in tasks { await task.valueOrCancel }
        #expect(tasks.filter(\.isCancelled).count == tasks.count)
        #expect(store.sendResults.isEmpty, "a result from the old key was shown")
        #expect(notifier.posts.isEmpty)
        #expect(box.writes.count == 1)
    }

    @Test func aRejectedKeyCancelsEverySend() async throws {
        let store = try await connectedStore()
        let hold = holdWrites()
        _ = try await twoSendsToMyAgent(store, hold: hold)
        let tasks = try #require(store.sendJobs["sbx_0001"]).map(\.task)

        box.fake.stub("GET /sandbox", status: 401, fixture: "error-unauthorized")
        pollGate.open()
        try await eventually { store.connection != .connected }
        #expect(store.sendJobs.isEmpty && store.sendProgress.isEmpty)
        #expect(store.sendDraft == nil, "a Send that had started was kept for the new key")
        for task in tasks { await task.valueOrCancel }
        #expect(tasks.filter(\.isCancelled).count == tasks.count)
        #expect(store.sendResults.isEmpty && notifier.posts.isEmpty)
    }

    // MARK: Pause during a Send (XYZ-031)

    @Test func aPollShowingTheBoxPausedEndsEverySendToItAtOnceWithoutTheUploadAnswering() async throws {
        let store = try await connectedStore()
        let hold = holdWrites()
        _ = try await twoSendsToMyAgent(store, hold: hold)
        let list = String(decoding: Fixture.data("sandbox-list"), as: UTF8.self)
            .replacing(#""phase": "running""#, with: #""phase": "paused""#, maxReplacements: 1)
        box.fake.stub("GET /sandbox") { _ in (200, Data(list.utf8)) }
        // The held write is never answered: only the poll can end the Sends.
        pollGate.open()
        try await eventually { store.sendJobs.isEmpty }

        let results = try #require(store.sendResults["sbx_0001"])
        #expect(results.map(\.outcome) == [.failed(ActionFailure(message: "The Box stopped running during the Send.", kind: .unreachable)),
                                           .failed(ActionFailure(message: "The Box is not running, so nothing was sent.", kind: .unreachable))])
        #expect(results[0].message.hasPrefix("The Send to /root/workspace stopped. The Box stopped running during the Send. "
                                             + "Nothing arrived. Did not arrive: one.txt, site."))
        #expect(results[1].message == "The Send to /root/workspace stopped. The Box is not running, so nothing was sent. "
                + "Nothing arrived. Did not arrive: two.txt.")
        #expect(store.sendDraft?.step == .done && store.sendProgress.isEmpty)
        #expect(hold.waits == 1 && box.writes.count == 1, "the waiting Send wrote to a paused Box")
        #expect(box.scripts(SendDelivery.removeScript).isEmpty, "a delete was sent to a Box that is not running")
        try await eventually { notifier.posts.count == 2 }
    }

    @Test func pauseWithNoSendToTheBoxPausesAtOnceWithoutAsking() async throws {
        let store = try await connectedStore()
        box.fake.stub("POST /sandbox/sbx_0001/pause") { _ in (200, ActionTests.box("sbx_0001", phase: "paused", actions: ["resume"])) }
        #expect(store.sendCutOffWarning(on: "sbx_0001") == nil, "Pause with no Send asked a question")
        #expect(await store.pauseUnlessSending("sbx_0001"), "Pause with no Send waited for an answer")
        #expect(box.fake.requestCount("POST /sandbox/sbx_0001/pause") == 1)
    }

    @Test func pauseWithASendRunningOrWaitingAsksFirstAndPausesOnlyOnceConfirmed() async throws {
        let store = try await connectedStore()
        box.fake.stub("POST /sandbox/sbx_0001/pause") { _ in (200, ActionTests.box("sbx_0001", phase: "paused", actions: ["resume"])) }
        let hold = holdWrites()
        _ = try await twoSendsToMyAgent(store, hold: hold)
        #expect(store.sendCutOffWarning(on: "sbx_0001")
            == "A Send to /root/workspace on my-agent is running and stops part way. 1 more is waiting.")
        #expect(store.sendCutOffWarning(on: "sbx_0002") == nil, "another Box's Pause asked about this Send")

        // Pressed, then cancelled: nothing is paused and the Sends carry on.
        #expect(await !store.pauseUnlessSending("sbx_0001"), "Pause with a Send went through without asking")
        #expect(box.fake.requestCount("POST /sandbox/sbx_0001/pause") == 0)
        #expect(store.runningSend(on: "sbx_0001") != nil && store.waitingSends(on: "sbx_0001") == 1)

        hold.open()
        try await eventually { hold.waits == 2 }
        #expect(store.sendCutOffWarning(on: "sbx_0001") == "A Send to /root/workspace on my-agent is running and stops part way.")

        // Confirmed: Pause on the question pauses at once, while the Send is still running.
        await store.pause("sbx_0001")
        #expect(box.fake.requestCount("POST /sandbox/sbx_0001/pause") == 1)
        hold.open()
        try await eventually { store.sendJobs.isEmpty }
        #expect(store.sendCutOffWarning(on: "sbx_0001") == nil)
    }
}

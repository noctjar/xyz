import Foundation
import Testing
@testable import XYZKit

/// A UserDefaults domain of its own, deleted when the test ends.
final class TempDefaults: @unchecked Sendable {
    let name = "xyz-tests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
}

@MainActor
@Suite("Send screen (XYZ-029.04)", .timeLimit(.minutes(1)))
struct SendScreenTests {
    let box = FakeBox()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let pollGate = Gate()
    let temp = TempFolder()
    let defaults = TempDefaults()
    let notifier = FakeNotifier()

    func connectedStore(listing: String = String(decoding: Fixture.data("files-list"), as: UTF8.self)) async throws -> BoxStore {
        box.fake.stub("GET /sandbox", fixture: "sandbox-list")
        box.fake.stub("GET /files") { _ in (200, Data(listing.utf8)) }
        let gate = pollGate, poll = BoxStore.pollInterval
        let store = BoxStore(client: ZipboxClient(transport: box.fake.transport), keyStore: keys, sleep: { duration in
            if duration == poll { try await gate.wait() }
        })
        store.destinations = defaults.defaults
        store.notifier = notifier.notifier
        store.start()
        try await eventually { pollGate.waits == 1 }
        return store
    }

    /// "one.txt" and the folder "site" with one file.
    func items() throws -> [URL] {
        try temp.write("src/one.txt", Data(repeating: 1, count: 300))
        try temp.write("src/site/a.txt", Data(repeating: 2, count: 300))
        return [temp.url("src/one.txt"), temp.url("src/site")]
    }

    func listed(_ store: BoxStore) -> FolderListing? {
        if case .loaded(let listing) = store.sendDraft?.listing { return listing }
        return nil
    }

    func folderRequests() -> [String] {
        box.fake.requests.filter { $0.url?.path() == "/files" }.compactMap {
            URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "path" }?.value
        }
    }

    /// On the confirmation for `urls` on my-agent, with the plan read.
    func confirming(_ store: BoxStore, _ urls: [URL]) async throws {
        store.openSend(urls, on: "sbx_0001")
        try await eventually { listed(store) != nil && store.sendDraft?.plan != nil }
        store.useSendDestination()
        #expect(store.sendDraft?.step == .confirm)
    }

    // MARK: Steps

    @Test func theBoxIsAskedForUnlessStartedFromItsDetailScreenAndOnlyARunningOrPausedBoxCanBeChosen() async throws {
        let store = try await connectedStore()
        let urls = try items()

        store.openSend(urls)
        #expect(store.sendDraft?.step == .box)
        #expect(store.sendDraft?.boxID == nil)
        #expect(store.sendBoxes.map(\.id) == ["sbx_0001", "sbx_0006", "sbx_0002", "sbx_0003", "sbx_0004"])
        let reasons = store.sendBoxes.map { store.sendUnavailableReason($0) }
        #expect(reasons[0] == nil && reasons[1] == nil)
        #expect(reasons[2] == nil, "a paused Box can be chosen (XYZ-029.07)")
        #expect(reasons[3] == "Starting. Only a running or paused Box can receive a Send.")
        store.chooseSendBox("sbx_0003")
        #expect(store.sendDraft?.step == .box, "a starting Box was chosen")
        #expect(folderRequests().isEmpty)

        store.chooseSendBox("sbx_0001")
        #expect(store.sendDraft?.step == .destination)
        #expect(store.sendBack())
        #expect(store.sendDraft?.step == .box)
        #expect(!store.sendBack(), "the Box step has no step before it")

        // From a running Box's detail screen the Box is not asked for, and Back leaves the screen.
        store.openSend(urls, on: "sbx_0001")
        #expect(store.sendDraft?.step == .destination)
        #expect(store.sendDraft?.boxID == "sbx_0001")
        #expect(!store.sendBack())

        // A starting Box's screen still asks.
        store.openSend(urls, on: "sbx_0003")
        #expect(store.sendDraft?.step == .box)
        #expect(store.sendDraft?.boxFixed == false)
    }

    // MARK: Destination picker

    @Test func thePickerListsTheWorkspaceFirstWithFoldersBeforeFiles() async throws {
        let store = try await connectedStore()
        store.openSend(try items(), on: "sbx_0001")
        try await eventually { listed(store) != nil }

        let listing = try #require(listed(store))
        #expect(listing.path == "/root/workspace")
        #expect(listing.entries.map(\.name) == ["Archive", "current", "site", "agent.sock", "notes.md"])
        #expect(listing.entries.map(\.isEnterable) == [true, true, true, false, false])
        #expect(!listing.truncated)

        let request = try #require(box.fake.requests.last { $0.url?.path() == "/files" })
        #expect(request.url?.absoluteString == "https://box--my-agent.zbox.sh/files?path=/root/workspace")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer bt_made_up_token_0001")

        store.openFolder("/root/workspace/site")
        #expect(store.sendDraft?.listing == .loading)
        try await eventually { listed(store)?.path == "/root/workspace/site" }
        // The Box's address and token are fetched once per screen, not per folder.
        #expect(box.fake.requestCount("GET /sandbox/sbx_0001") == 1)
    }

    @Test func aTruncatedListingSaysSo() async throws {
        let full = String(decoding: Fixture.data("files-list"), as: UTF8.self)
        let store = try await connectedStore(listing: full.replacingOccurrences(of: #""truncated":false"#, with: #""truncated":true"#))
        store.openSend(try items(), on: "sbx_0001")
        try await eventually { listed(store) != nil }
        #expect(listed(store)?.truncated == true)
    }

    @Test func listingFailuresAreShownInThePicker() async throws {
        let store = try await connectedStore()
        box.fake.stub("GET /files") { _ in (404, Data(#"{"error":"not found"}"#.utf8)) }
        store.openSend(try items(), on: "sbx_0001")
        try await eventually { store.sendDraft?.listing != .loading }
        #expect(store.sendDraft?.listing == .failed("There is no folder at this path on the Box."))
        store.useSendDestination()
        #expect(store.sendDraft?.step == .destination, "a folder that did not list became the Destination")

        box.fake.stub("GET /files") { _ in throw URLError(.notConnectedToInternet) }
        store.reloadFolder()
        try await eventually { store.sendDraft?.listing != .loading }
        #expect(store.sendDraft?.listing == .failed("XYZ could not reach the Box. Check the connection and try again."))
    }

    @Test func aPrivateBoxOffTheTailnetSaysSo() async throws {
        let store = try await connectedStore()
        let detail = FakeBox.detail.replacingOccurrences(of: #""privateMode":false"#, with: #""privateMode":true"#)
        box.fake.stub("GET /sandbox/sbx_0001") { _ in (200, Data(detail.utf8)) }
        box.fake.stub("GET /challenge") { _ in throw URLError(.timedOut) }
        store.openSend(try items(), on: "sbx_0001")
        try await eventually { store.sendDraft?.listing != .loading }
        #expect(store.sendDraft?.listing == .failed(BoxStore.tailnetMessage))
        #expect(box.fake.requestCount("GET /files") == 0, "the token went to a Box that cannot be reached")
    }

    @Test func typedPathsAreResolvedAndRelativeOnesRefused() async throws {
        #expect(SendDraft.normalized(" /root//workspace/./a/../b/ ") == "/root/workspace/b")
        #expect(SendDraft.normalized("/../..") == "/")
        #expect(SendDraft.normalized("root/workspace") == nil)
        #expect(SendDraft.normalized("") == nil)
        #expect(SendDraft.parent(of: "/root/workspace") == "/root")
        #expect(SendDraft.parent(of: "/root") == "/")
        #expect(SendDraft.parent(of: "/") == nil)

        let store = try await connectedStore()
        store.openSend(try items(), on: "sbx_0001")
        try await eventually { listed(store) != nil }
        store.openFolder("srv/www")
        #expect(store.sendDraft?.folderFailure == "Type a full path that starts with /.")
        #expect(store.sendDraft?.folder == "/root/workspace")
        store.openFolder("/srv//www/")
        #expect(store.sendDraft?.folderFailure == nil)
        try await eventually { listed(store)?.path == "/srv/www" }
        #expect(folderRequests() == ["/root/workspace", "/srv/www"])
    }

    @Test func aNewFolderIsMadeInsideTheShownFolderAndOpened() async throws {
        let store = try await connectedStore()
        box.fake.stub("POST /files/mutate", fixture: "files-mutate")
        store.openSend(try items(), on: "sbx_0001")
        try await eventually { listed(store) != nil }

        #expect(await !store.makeSendFolder(named: "  "))
        #expect(store.sendDraft?.folderFailure == "Type a name for the new folder.")
        #expect(await !store.makeSendFolder(named: "a/b"))
        #expect(store.sendDraft?.folderFailure == "A folder name cannot contain /.")
        #expect(await !store.makeSendFolder(named: ".."))
        #expect(box.fake.requestCount("POST /files/mutate") == 0)

        #expect(await store.makeSendFolder(named: " new site "))
        let request = try #require(box.fake.requests.last { $0.url?.path() == "/files/mutate" })
        #expect(request.url?.absoluteString == "https://box--my-agent.zbox.sh/files/mutate")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer bt_made_up_token_0001")
        let body = try JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
        #expect(body == ["action": "mkdir", "path": "/root/workspace/new site"])
        #expect(store.sendDraft?.folder == "/root/workspace/new site")
        try await eventually { listed(store)?.path == "/root/workspace/new site" }

        box.fake.stub("POST /files/mutate") { _ in (409, Data(#"{"error":"[Errno 17] File exists: '/root/workspace/new site/x'"}"#.utf8)) }
        #expect(await !store.makeSendFolder(named: "x"))
        #expect(store.sendDraft?.folderFailure == "Something with that name is already in this folder.")
        #expect(store.sendDraft?.folder == "/root/workspace/new site")
    }

    // MARK: Confirmation

    @Test func twoItemsWithTheSameNameAreRefusedByName() async throws {
        let store = try await connectedStore()
        try temp.write("a/site/x.txt", Data("x".utf8))
        try temp.write("b/site/y.txt", Data("y".utf8))
        try temp.write("b/other.txt", Data("o".utf8))
        try await confirming(store, [temp.url("a/site"), temp.url("b/site"), temp.url("b/other.txt")])

        let draft = try #require(store.sendDraft)
        #expect(draft.clashes == ["site"])
        let message = try #require(draft.clashMessage)
        #expect(message.text.contains("site (from \(temp.url("a").path(percentEncoded: false)) and \(temp.url("b").path(percentEncoded: false)))"))
        // The name and both folders are styled as inline code.
        #expect(message.names == ["site", temp.url("a").path(percentEncoded: false), temp.url("b").path(percentEncoded: false)])
        #expect(!draft.canSend)
        store.startSend()
        #expect(store.sendDraft?.step == .confirm)
        #expect(box.fake.requestCount("POST /exec") == 0 && box.writes.isEmpty, "something was sent")
    }

    @Test func tooLargeFilesAreListedAndTheRestCanStillBeSent() async throws {
        let store = try await connectedStore()
        store.sendLimit = 4096
        try temp.write("src/big.bin", Data(repeating: 7, count: 5000))
        try temp.write("src/small.txt", Data("s".utf8))
        try await confirming(store, [temp.url("src/big.bin"), temp.url("src/small.txt")])
        #expect(store.sendDraft?.tooLarge == [TooLargeFile(path: "big.bin", size: 5000, limit: 4096)])
        #expect(store.sendDraft?.canSend == true)
        // The size is what will be sent: the too-large file is not counted.
        #expect(store.sendDraft?.summary == "2 items, \(Int64(1).formatted(.byteCount(style: .file)))")

        try await confirming(store, [temp.url("src/big.bin")])
        #expect(store.sendDraft?.canSend == false, "a Send of nothing but a too-large file could start")
    }

    // MARK: Drop on the menu bar icon (XYZ-029.08)

    @Test func aDropAddsToAnOpenSendScreenUntilItSendsThenOpensANewOne() async throws {
        let store = try await connectedStore()
        let urls = try items()
        store.addToSend([urls[0]])
        #expect(store.sendDraft?.urls == [urls[0]] && store.sendDraft?.step == .box, "no screen open: a drop opens one")

        store.chooseSendBox("sbx_0001")
        store.openFolder("/root/workspace/site")
        try await eventually { store.sendDraft?.plan != nil }
        let id = store.sendDraft?.id
        store.addToSend([urls[1], urls[0]])
        #expect(store.sendDraft?.id == id)
        #expect(store.sendDraft?.urls == urls, "an item already chosen was added twice")
        #expect(store.sendDraft?.step == .destination && store.sendDraft?.boxID == "sbx_0001")
        #expect(store.sendDraft?.folder == "/root/workspace/site", "the Destination did not stay")
        try await eventually { store.sendDraft?.plan != nil }
        #expect(store.sendDraft?.plan?.topLevel == ["one.txt", "site"])

        store.addToSend([urls[0]])
        #expect(store.sendDraft?.plan != nil, "dropping only chosen items read them again")

        store.sendDraft?.step = .sending
        store.addToSend([urls[1]])
        #expect(store.sendDraft?.id != id, "a drop changed a Send already under way")
        #expect(store.sendDraft?.urls == [urls[1]] && store.sendDraft?.step == .box)
    }

    @Test func aDropWithNoKeyOrNoBoxToReceiveItSaysWhyAndKeepsTheItems() async throws {
        let unconnected = BoxStore(client: ZipboxClient(transport: box.fake.transport), keyStore: InMemoryKeyStore())
        unconnected.start()
        unconnected.addToSend(try items())
        #expect(unconnected.sendDraft?.urls.count == 2)
        #expect(unconnected.sendBlocker == "Connect a Zipbox API key to send. The chosen items stay until you do.")

        let store = try await connectedStore()
        store.addToSend(try items())
        #expect(store.sendBlocker == nil)

        box.fake.stub("GET /sandbox") { _ in
            (200, Data("[\(String(decoding: ActionTests.box("sbx_0002", phase: "starting", actions: []), as: UTF8.self))]".utf8))
        }
        pollGate.open()
        try await eventually { store.boxes.map(\.id) == ["sbx_0002"] }
        #expect(store.sendBlocker == "No Box can receive a Send right now. Only a running or paused Box can; when one is, choose it here.")
        #expect(store.sendDraft?.urls.count == 2)

        box.fake.stub("GET /sandbox") { _ in (200, Data("[]".utf8)) }
        try await eventually { pollGate.waits == 2 }
        pollGate.open()
        try await eventually { store.boxes.isEmpty }
        #expect(store.sendBlocker == "No Boxes yet. Use New Box to create one.")
    }

    // MARK: Sending

    @Test func aSendShowsProgressThenItsResultOnTheBoxAndOneNotification() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        try await confirming(store, try items())
        // Only the confirmation's read-only df may run before Send is pressed (XYZ-029.05).
        #expect(box.writes.isEmpty && box.scripts.allSatisfy { $0.text == SendChecks.spaceScript }, "something was sent before Send was pressed")

        store.startSend()
        #expect(store.sendDraft?.step == .sending)
        let box0001 = try #require(store.boxes.first { $0.id == "sbx_0001" })
        #expect(store.runningSend(on: "sbx_0001")?.destination == "/root/workspace")
        try await eventually { hold.waits == 1 }
        try await eventually { store.sendProgress["sbx_0001"].map { $0.totalBytes > 0 && $0.bytesSent == $0.totalBytes } == true }
        hold.open()
        try await eventually { store.sendResults["sbx_0001"] != nil }

        let result = try #require(store.sendResults["sbx_0001"]?.last)
        #expect(result.succeeded)
        #expect(result.message == "Sent 2 items to /root/workspace.")
        #expect(store.sendDraft?.step == .done)
        #expect(store.sendProgress.isEmpty)
        #expect(store.sendUnavailableReason(box0001) == nil)
        #expect(box.writes.first?.dir == "/root/workspace")
        try await eventually { notifier.posts.count == 1 }
        #expect(notifier.posts.first?.name == "my-agent")
        #expect(notifier.posts.first?.message == "Sent 2 items to /root/workspace.")

        store.dismissSendResult("sbx_0001", at: 0)
        #expect(store.sendResults["sbx_0001"] == nil)
    }

    @Test func leavingTheScreenKeepsTheSendGoing() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        try await confirming(store, try items())
        store.startSend()
        try await eventually { hold.waits == 1 }
        store.closeSend()
        #expect(store.sendDraft == nil)
        hold.open()
        try await eventually { store.sendResults["sbx_0001"] != nil }
        #expect(store.sendResults["sbx_0001"]?.last?.succeeded == true)
    }

    @Test func cancelStopsTheSendAndSaysWhatDidNotArrive() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        try await confirming(store, try items())
        store.startSend()
        try await eventually { hold.waits == 1 }
        store.cancelSend(on: "sbx_0001")
        try await eventually { store.sendResults["sbx_0001"] != nil }

        let result = try #require(store.sendResults["sbx_0001"]?.last)
        #expect(result.outcome == .cancelled)
        #expect(!result.succeeded)
        #expect(result.message == "The Send to /root/workspace was cancelled. Nothing arrived. Did not arrive: one.txt, site.")
        #expect(store.sendDraft?.step == .done)
    }

    @Test func removingTheKeyCancelsTheSendAndClearsSendState() async throws {
        let store = try await connectedStore()
        let hold = Gate()
        box.onWrite = { _, _ in
            try await hold.wait()
            return (200, Fixture.data("files-write"))
        }
        try await confirming(store, try items())
        store.startSend()
        try await eventually { hold.waits == 1 }
        let task = try #require(store.runningSend(on: "sbx_0001")?.task)

        store.removeKey()
        #expect(store.sendDraft == nil)
        #expect(store.sendProgress.isEmpty)
        #expect(store.sendJobs.isEmpty)
        await task.valueOrCancel
        #expect(task.isCancelled)
        #expect(store.sendResults.isEmpty, "a result from the old key was shown")
        #expect(notifier.posts.isEmpty)
    }

    // MARK: Remembered Destination

    @Test func theLastDestinationIsKeptPerBoxOnThisMacAndGoesWhenTheBoxLeavesTheList() async throws {
        let store = try await connectedStore()
        let urls = try items()
        store.openSend(urls, on: "sbx_0001")
        try await eventually { listed(store) != nil && store.sendDraft?.plan != nil }
        store.openFolder("/srv/www")
        try await eventually { listed(store)?.path == "/srv/www" }
        store.useSendDestination()
        store.startSend()
        try await eventually { store.sendResults["sbx_0001"] != nil }
        #expect(store.lastDestination(for: "sbx_0001") == "/srv/www")

        store.openSend(urls, on: "sbx_0001")
        #expect(store.sendDraft?.folder == "/srv/www")
        store.openSend(urls, on: "sbx_0006")
        #expect(store.sendDraft?.folder == "/root/workspace")
        // Kept nowhere but this Mac: no request to Zipbox carries it.
        let toZipbox = box.fake.requests.filter { $0.url?.host() == ZipboxClient.controlPlane.host() }
        #expect(!toZipbox.contains { ($0.url?.absoluteString ?? "").contains("srv") || String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("srv") })

        // The next list no longer holds my-agent (deleted here or elsewhere).
        let list = try JSONSerialization.jsonObject(with: Fixture.data("sandbox-list")) as! [[String: Any]]
        let rest = try JSONSerialization.data(withJSONObject: list.filter { $0["id"] as? String != "sbx_0001" })
        box.fake.stub("GET /sandbox") { _ in (200, rest) }
        pollGate.open()
        try await eventually { pollGate.waits == 2 }
        #expect(store.lastDestination(for: "sbx_0001") == nil)
        #expect(defaults.defaults.dictionary(forKey: BoxStore.destinationsKey)?.isEmpty == true)
    }

    // MARK: Result line

    @Test func theResultLineSaysWhatArrivedAndWhatDidNot() {
        func result(_ outcome: SendResult.Outcome, _ arrived: [String], _ notArrived: [String], leftover: String? = nil) -> SendResult {
            SendResult(destination: "/root/workspace", outcome: outcome, arrived: arrived, notArrived: notArrived, bytesSent: 0,
                       itemError: nil, leftover: leftover)
        }
        #expect(result(.arrived, ["site"], []).message == "Sent 1 item to /root/workspace.")
        #expect(result(.arrived, ["site"], []).succeeded)
        let partial = result(.arrived, ["site", "a"], ["big.iso"])
        #expect(partial.message == "Sent 2 of 3 items to /root/workspace. Did not arrive: big.iso.")
        #expect(!partial.succeeded)
        let failed = result(.failed(ActionFailure(message: "XYZ lost the connection to the Box, so the Send stopped.")), ["a"],
                            ["b", "c", "d", "e"], leftover: "/root/workspace/.xyz-send-1a2b3c4d-2.tar")
        #expect(failed.message == "The Send to /root/workspace stopped. XYZ lost the connection to the Box, so the Send stopped. "
                + "Arrived: a. Did not arrive: b, c, d and 1 more. XYZ could not delete its temporary file "
                + "/root/workspace/.xyz-send-1a2b3c4d-2.tar; delete it on the Box.")
        // A Box's own message without a full stop still reads as a sentence.
        #expect(result(.failed(ActionFailure(message: "No space left on device")), [], ["site"]).message
                == "The Send to /root/workspace stopped. No space left on device. Nothing arrived. Did not arrive: site.")
    }

    @Test func aPartlyArrivedItemIsNamedAsSuchAndNothingArrivedIsSaidOnlyWhenNothingWasUnpacked() {
        func result(_ outcome: SendResult.Outcome, _ arrived: [String], partly: [String], _ notArrived: [String]) -> SendResult {
            SendResult(destination: "/root/workspace", outcome: outcome, arrived: arrived, notArrived: notArrived, bytesSent: 0,
                       itemError: nil, leftover: nil, partlyArrived: partly)
        }
        let stopped = SendResult.Outcome.failed(ActionFailure(message: "The Box stopped running during the Send."))
        let all = result(stopped, ["a"], partly: ["big"], ["site"])
        #expect(all.message == "The Send to /root/workspace stopped. The Box stopped running during the Send. "
                + "Arrived: a. Partly arrived: big. Did not arrive: site.")
        #expect(all.sentence.names == ["a", "big", "site"])
        #expect(result(.cancelled, [], partly: ["big"], []).message == "The Send to /root/workspace was cancelled. Partly arrived: big.")
        #expect(result(.cancelled, [], partly: [], ["big"]).message
                == "The Send to /root/workspace was cancelled. Nothing arrived. Did not arrive: big.")
        let sent = result(.arrived, ["a"], partly: ["big"], [])
        #expect(sent.message == "Sent 1 of 2 items to /root/workspace. Partly arrived: big.")
        #expect(!sent.succeeded)
    }
}

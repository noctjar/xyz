import Foundation
import Testing
@testable import XYZKit

private let sampleDF = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 10000000 2000000 8000000 20% /\n"

@MainActor
@Suite("Send checks (XYZ-029.05)", .timeLimit(.minutes(1)))
struct SendChecksTests {
    let box = FakeBox()
    let keys = InMemoryKeyStore(key: "zb_test_saved")
    let pollGate = Gate()
    /// Stands in for the 5 second wait.
    let patience = Gate()
    let temp = TempFolder()

    init() {
        box.onStdout = { script in script.text == SendChecks.spaceScript ? sampleDF : "" }
    }

    func store(listing: String = String(decoding: Fixture.data("files-list"), as: UTF8.self)) async throws -> BoxStore {
        box.fake.stub("GET /sandbox", fixture: "sandbox-list")
        box.fake.stub("GET /files") { _ in (200, Data(listing.utf8)) }
        let gate = pollGate, poll = BoxStore.pollInterval
        let store = BoxStore(client: ZipboxClient(transport: box.fake.transport), keyStore: keys, sleep: { duration in
            if duration == poll { try await gate.wait() }
        })
        let patience = patience
        store.checkWait = { duration in
            #expect(duration == .seconds(5))
            try await patience.wait()
        }
        store.start()
        try await eventually { pollGate.waits == 1 }
        return store
    }

    func confirming(_ store: BoxStore, _ urls: [URL]) async throws {
        store.openSend(urls, on: "sbx_0001")
        try await eventually {
            if case .loaded = store.sendDraft?.listing, store.sendDraft?.plan != nil { true } else { false }
        }
        store.useSendDestination()
        #expect(store.sendDraft?.step == .confirm)
    }

    /// "one.txt" and the folder "site", which the fixture listing of /root/workspace already holds.
    func items() throws -> [URL] {
        try temp.write("src/one.txt", Data(repeating: 1, count: 300))
        try temp.write("src/site/a.txt", Data(repeating: 2, count: 300))
        return [temp.url("src/one.txt"), temp.url("src/site")]
    }

    // MARK: Parsing and names

    @Test func dfAvailableIsReadFromBeforeTheCapacityColumn() {
        #expect(SendChecks.freeBytes(df: sampleDF) == Int64(8_000_000) * 1024)
        #expect(SendChecks.freeBytes(df: "Filesystem 1024-blocks Used Available Capacity Mounted on\nmy disk 10 2 8 20% /mnt/a b\n") == Int64(8) * 1024)
        #expect(SendChecks.freeBytes(df: "df: /nope: No such file or directory\n") == nil)
        #expect(SendChecks.freeBytes(df: "") == nil)
    }

    @Test func namesAreComparedAfterUnicodeNormalisation() {
        let nfd = "cafe\u{0301}", nfc = "caf\u{00E9}"
        #expect(Array(nfd.utf8) != Array(nfc.utf8))
        #expect(SendChecks.existing([nfd, "new"], among: [nfc, "other"]) == [nfc])
        // The fallback asks the Box about both forms of each name, and any hit counts for the name.
        let forms = SendChecks.forms([nfd, "plain"])
        #expect(forms.map { Array($0.form.utf8) } == [Array(nfd.utf8), Array(nfc.utf8), Array("plain".utf8)])
        #expect(Set(forms.map(\.name)) == [nfc, "plain"])
    }

    // MARK: On the confirmation

    @Test func boxChecksArriveAndUnlockSend() async throws {
        let hold = Gate()
        box.onScript = { _ in
            try await hold.wait()
            return (200, 0, "")
        }
        let store = try await store()
        try await confirming(store, try items())

        // The listing the picker already has answers the names check at once; free space is still out.
        #expect(store.sendDraft?.replaced == ["site"])
        #expect(store.sendDraft?.pendingChecks == ["free space on the Box"])
        #expect(store.sendDraft?.checksLine == "Checking free space on the Box")
        #expect(store.sendDraft?.sendReady == false)
        #expect(store.sendDraft?.sendTitle == "Send")

        try await eventually { hold.waits == 1 }
        let df = try #require(box.scripts.first)
        #expect(df.argv == ["bash", "-c", #"df -Pk -- "$D""#])
        #expect(df.env == ["D": "/root/workspace"])
        hold.open()
        try await eventually { store.sendDraft?.pendingChecks.isEmpty == true }
        #expect(store.sendDraft?.checks?.freeSpace == .done(8_000_000 * 1024))
        #expect(store.sendDraft?.checksLine == nil)
        #expect(store.sendDraft?.sendReady == true)
        #expect(store.sendDraft?.sendTitle == "Send")
        #expect(store.sendDraft?.spaceWarning == nil)
        #expect(box.scripts.count == 1, "the names check ran a command although the listing was complete")
        let warning = try #require(store.sendDraft?.replaceWarning)
        #expect(warning.title == "1 item already in the Destination will be replaced")
        #expect(warning.detail.text == "site. Folders merge: files with the same name are replaced and the rest are left.")
        #expect(warning.detail.names == ["site"])
    }

    @Test func afterFiveSecondsSendBecomesSendAnywayWithTheMissingChecksNamed() async throws {
        let hold = Gate()
        box.onScript = { _ in
            try await hold.wait()
            return (200, 0, "")
        }
        let store = try await store()
        try await confirming(store, try items())
        try await eventually { patience.waits == 1 }
        #expect(store.sendDraft?.sendReady == false)

        patience.open()
        try await eventually { store.sendDraft?.checks?.overdue == true }
        #expect(store.sendDraft?.sendReady == true)
        #expect(store.sendDraft?.sendTitle == "Send Anyway")
        #expect(store.sendDraft?.checksLine == "Not checked yet: free space on the Box.")

        // Going back and choosing again starts the checks, and the wait, over.
        _ = store.sendBack()
        store.useSendDestination()
        #expect(store.sendDraft?.checks?.overdue == false)
        #expect(store.sendDraft?.sendTitle == "Send")
        hold.open()
    }

    @Test func aTruncatedListingFallsBackToOneCommandComparingNormalisedNames() async throws {
        let nfd = "cafe\u{0301}", nfc = "caf\u{00E9}"
        try temp.write("src/" + nfd, Data(count: 3))
        try temp.write("src/new.txt", Data(count: 3))
        let listing = #"{"path":"/root/workspace","entries":[{"name":"other","kind":"file"}],"truncated":true}"#
        // The Box holds the name in NFC: it answers with the index of each env name that is byte-for-byte NFC.
        box.onStdout = { script in
            guard script.text == SendChecks.existsScript else { return sampleDF }
            return script.env.filter { $0.key.hasPrefix("N") && Array($0.value.utf8) == Array(nfc.utf8) }
                .map { String($0.key.dropFirst()) + "\n" }.joined()
        }
        let store = try await store(listing: listing)
        try await confirming(store, [temp.url("src/" + nfd), temp.url("src/new.txt")])
        try await eventually { store.sendDraft?.pendingChecks.isEmpty == true }

        let exists = try #require(box.scripts.first { $0.text == SendChecks.existsScript })
        #expect(exists.argv.prefix(2) == ["bash", "-c"])
        #expect(exists.env["D"] == "/root/workspace")
        #expect(Set(exists.env.filter { $0.key != "D" }.values.map { Array($0.utf8) })
                == [Array(nfd.utf8), Array(nfc.utf8), Array("new.txt".utf8)])
        #expect(store.sendDraft?.replaced.map { $0.map { Array($0.utf8) } } == [Array(nfd.utf8)])
        #expect(box.scripts.count == 2)
    }

    @Test func aCompleteListingIsComparedAfterNormalisation() async throws {
        let nfd = "cafe\u{0301}"
        try temp.write("src/" + nfd, Data(count: 3))
        let listing = #"{"path":"/root/workspace","entries":[{"name":"café","kind":"directory"}],"truncated":false}"#
        let store = try await store(listing: listing)
        try await confirming(store, [temp.url("src/" + nfd)])
        #expect(store.sendDraft?.replaced?.count == 1)
    }

    @Test func aCheckThatFailsIsNotAvailableNotZero() async throws {
        box.onScript = { script in
            script.text == SendChecks.spaceScript ? (200, 1, "df: /root/workspace: Input/output error\n") : (200, 0, "")
        }
        let listing = #"{"path":"/root/workspace","entries":[],"truncated":true}"#
        box.onStdout = { script in script.text == SendChecks.existsScript ? "not a number\n" : "" }
        let store = try await store(listing: listing)
        try await confirming(store, try items())
        try await eventually { store.sendDraft?.pendingChecks.isEmpty == true }

        #expect(store.sendDraft?.checks?.freeSpace == .unavailable("The check failed on the Box: df: /root/workspace: Input/output error"))
        #expect(store.sendDraft?.checks?.existing == .unavailable("XYZ could not read the Box's answer."))
        #expect(store.sendDraft?.spaceWarning == nil)
        #expect(store.sendDraft?.replaced == nil, "a failed names check reads as nothing replaced")
        #expect(store.sendDraft?.unavailableChecks == "Free space on the Box: The check failed on the Box: df: /root/workspace: "
                + "Input/output error\nItems already in the Destination: XYZ could not read the Box's answer.")
        #expect(store.sendDraft?.sendReady == true, "a failed check is back, so it does not hold the Send")
    }

    @Test func anUnreachableBoxMakesTheChecksNotAvailable() async throws {
        let store = try await store()
        try await confirming(store, try items())
        box.fake.stubLines("POST /exec") { _ in throw URLError(.notConnectedToInternet) }
        _ = store.sendBack()
        store.useSendDestination()
        try await eventually { store.sendDraft?.checks?.freeSpace != .running }
        #expect(store.sendDraft?.checks?.freeSpace == .unavailable("XYZ could not reach the Box. Check the connection and try again."))
    }

    @Test func aSendThatWillNotFitWithOneArchiveWarnsButCanStillSend() async throws {
        // 8 KiB free; the Send is 12 000 bytes, plus room for one archive.
        box.onStdout = { _ in "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 100 92 8 92% /\n" }
        try temp.write("src/one.bin", Data(count: 6000))
        try temp.write("src/two.bin", Data(count: 6000))
        let store = try await store()
        try await confirming(store, [temp.url("src/one.bin"), temp.url("src/two.bin")])
        try await eventually { store.sendDraft?.checks?.freeSpace == .done(8192) }

        #expect(store.sendDraft?.bytesNeeded == 24_000)
        let warning = try #require(store.sendDraft?.spaceWarning)
        #expect(warning.title == "This Send may not fit on the Box")
        #expect(warning.detail.hasSuffix("free. You can still send."))
        #expect(store.sendDraft?.sendReady == true)
    }

    @Test func flaggedItemsCanBeLeftOutAndTheCountAndSizeFollow() async throws {
        try temp.write("src/app/main.js", Data(count: 100))
        try temp.write("src/app/node_modules/x/index.js", Data(count: 5000))
        try temp.write("src/app/.git/HEAD", Data(count: 20))
        try temp.write("src/.env", Data(count: 10))
        let store = try await store()
        try await confirming(store, [temp.url("src/app"), temp.url("src/.env")])

        let flagged = try #require(store.sendDraft?.plan?.flagged)
        #expect(flagged.map(\.path) == [".env", "app/.git", "app/node_modules"])
        #expect(flagged.map(\.category.reason) == ["May contain secrets", "Version control", "Heavy"])
        #expect(flagged.map(\.size) == [10, 20, 5000])
        #expect(store.sendDraft?.plan?.leftOut.isEmpty == true, "something is left out by default")
        #expect(store.sendDraft?.summary == "2 items, \(Int64(5130).formatted(.byteCount(style: .file)))")

        store.leaveOut("app/node_modules", true)
        store.leaveOut(".env", true)
        #expect(store.sendDraft?.summary == "1 item, \(Int64(120).formatted(.byteCount(style: .file)))")
        #expect(store.sendDraft?.plan?.items.contains { $0.path.hasPrefix("app/node_modules") || $0.path == ".env" } == false)
        store.leaveOut(".env", false)
        #expect(store.sendDraft?.summary == "2 items, \(Int64(130).formatted(.byteCount(style: .file)))")
        store.leaveOut("app/main.js", true)
        #expect(store.sendDraft?.plan?.leftOut == ["app/node_modules"], "an item that is not flagged was left out")
    }

    @Test func linksPointingOutsideAreCounted() async throws {
        try temp.write("src/site/a.txt", Data(count: 1))
        try temp.link("src/site/hosts", to: "/etc/hosts")
        try temp.link("src/site/up", to: "../../elsewhere")
        try temp.link("src/site/ok", to: "a.txt")
        let store = try await store()
        try await confirming(store, [temp.url("src/site")])
        let warning = try #require(store.sendDraft?.outsideLinksWarning)
        #expect(warning.title == "2 links point outside what is sent")
        #expect(warning.detail.text == "Links are sent as links, so these will not resolve on the Box: site/hosts, site/up.")
        #expect(warning.detail.names == ["site/hosts", "site/up"])
    }
}

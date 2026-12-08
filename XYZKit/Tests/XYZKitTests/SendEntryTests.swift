import Foundation
import Testing
@testable import XYZKit

// Finder's Services item (XYZ-029.09) goes through addToSend, as a drop on the icon does (XYZ-029.08).
extension SendScreenTests {
    @Test func itemsXYZCannotReadAreNamedAndTheRestCanStillBeSent() async throws {
        let store = try await connectedStore()
        try temp.write("src/locked/a.txt", Data(repeating: 1, count: 10))
        try temp.chmod("src/locked", 0o000)
        let urls = [temp.url("src/locked"), temp.url("src/gone.txt")] + (try items())

        store.addToSend(urls)
        #expect(store.sendDraft?.step == .box)
        try await eventually { store.sendDraft?.plan != nil }
        #expect(store.sendDraft?.plan?.errors == [
            SendItemError(path: "gone.txt", reason: .vanished),
            SendItemError(path: "locked", reason: .denied),
        ])
        #expect(store.sendDraft?.canSend == true, "the readable items can still be sent")
    }

    @Test func itemsThatArriveWhileAKeyIsCheckedAreThereOnceItIsAccepted() async throws {
        let store = BoxStore(client: ZipboxClient(transport: box.fake.transport), keyStore: InMemoryKeyStore(), sleep: { _ in
            try await Task.sleep(for: .seconds(3600))
        })
        store.start()
        let gate = Gate()
        box.fake.stub("GET /sandbox", fixture: "sandbox-list")
        box.fake.stub("GET /account/whoami") { _ in
            try await gate.wait()
            return (200, Fixture.data("whoami"))
        }
        let saving = Task { await store.saveKey("zb_test_new") }
        try await eventually { gate.waits == 1 }
        let urls = try items()

        store.addToSend(urls)
        #expect(store.connection == .checking)
        gate.open()
        await saving.value
        #expect(store.connection == .connected)
        #expect(store.sendDraft?.urls == urls)
        #expect(store.sendDraft?.step == .box)
    }

    /// At launch the saved key connects at once and the first list is what checks it.
    @Test func itemsChosenBeforeTheSavedKeyIsRejectedWaitForANewKey() async throws {
        let gate = Gate()
        box.fake.stub("GET /sandbox") { _ in
            try await gate.wait()
            return (401, Fixture.data("error-unauthorized"))
        }
        let store = BoxStore(client: ZipboxClient(transport: box.fake.transport), keyStore: keys, sleep: { _ in
            try await Task.sleep(for: .seconds(3600))
        })
        store.start()
        try await eventually { gate.waits == 1 }
        let urls = try items()

        store.addToSend(urls)
        gate.open()
        try await eventually { store.connection != .connected }
        #expect(store.sendDraft?.urls == urls, "the items were dropped with the rejected key")
        #expect(store.sendDraft?.step == .box)
        #expect(store.sendBlocker == "Connect a Zipbox API key to send. The chosen items stay until you do.")
    }
}

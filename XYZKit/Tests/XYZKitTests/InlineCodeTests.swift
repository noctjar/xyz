import Testing
@testable import XYZKit

@Suite("Inline code in sentences")
struct InlineCodeTests {
    func found(_ mark: String, _ sentence: String) -> String? {
        inlineCodeRange(of: mark, in: sentence).map { String(sentence[$0]) + "@\(sentence.distance(from: sentence.startIndex, to: $0.lowerBound))" }
    }

    @Test func aNameOrDestinationIsFoundOnlyWhereItStandsAlone() {
        #expect(found("demo-day", "demo-day is still paused. The Resume did not take effect.") == "demo-day@0")
        #expect(found("/root/workspace", "Sent 2 items to /root/workspace.") == "/root/workspace@16")
        // Inside a longer word or path it is not the mark; the next standalone occurrence is.
        #expect(found("n", "n is running") == "n@0")
        #expect(found("n", "running, then n stops") == "n@14")
        #expect(found("/root/workspace", "Arrived in /root/workspace/site, not /root/workspace.") == "/root/workspace@37")
        #expect(found("my-agent", "my-agent-2 is a copy") == nil)
        #expect(found("", "anything") == nil)
        #expect(found("box", "nothing here") == nil)
    }
}

@Suite("Item names in sentences")
struct ItemSentenceTests {
    func result(_ outcome: SendResult.Outcome, _ arrived: [String], _ notArrived: [String],
                item: SendItemError? = nil, leftover: String? = nil) -> SendResult {
        SendResult(destination: "/root/workspace", outcome: outcome, arrived: arrived, notArrived: notArrived,
                   bytesSent: 0, itemError: item, leftover: leftover)
    }

    @Test func everyNameIsMarkedOnlyWhereItIsAName() throws {
        // "Send" and "arrived" are also words of the sentence; "site" is a prefix of "site-old"; a space and an accent.
        let sent = result(.cancelled, ["Send", "arrived"], ["site", "site-old", "café notes"])
        let text = sent.message
        #expect(text == "The Send to /root/workspace was cancelled. Arrived: Send, arrived. Did not arrive: site, site-old, café notes.")
        #expect(sent.sentence.names == ["Send", "arrived", "site", "site-old", "café notes"])
        let items = sent.sentence.items
        let arrivedAt = try #require(text.range(of: "Arrived: ")).upperBound
        let missingAt = try #require(text.range(of: "Did not arrive: ")).upperBound
        #expect(items[0].lowerBound == arrivedAt, "the word Send was marked, not the item")
        #expect(items[2].lowerBound == missingAt)
        #expect(items.allSatisfy { $0.lowerBound >= arrivedAt })
    }

    @Test func moreThanThreeNamesMarkTheThreeShown() {
        let sent = result(.arrived, ["a"], ["n1", "n2", "n3", "n4", "n5"])
        #expect(sent.message == "Sent 1 of 6 items to /root/workspace. Did not arrive: n1, n2, n3 and 2 more.")
        #expect(sent.sentence.names == ["n1", "n2", "n3"])
    }

    @Test func theUnreadableFileAndTheLeftoverFileAreMarked() {
        let path = "site/read me.txt"
        let failure = ActionFailure(message: "XYZ could not read \(path), so the rest of the Send stopped.")
        let sent = result(.failed(failure), [], ["site"], item: SendItemError(path: path, reason: .denied),
                          leftover: "/root/workspace/.xyz-send-1.tar")
        #expect(sent.message == "The Send to /root/workspace stopped. XYZ could not read site/read me.txt, so the rest of the Send "
            + "stopped. Nothing arrived. Did not arrive: site. XYZ could not delete its temporary file /root/workspace/.xyz-send-1.tar; "
            + "delete it on the Box.")
        #expect(sent.sentence.names == [path, "site", "/root/workspace/.xyz-send-1.tar"])
        // A Box's message without its full stop, naming no file, stays plain.
        let plain = result(.failed(ActionFailure(message: "Disk full")), ["a"], ["b"])
        #expect(plain.message == "The Send to /root/workspace stopped. Disk full. Arrived: a. Did not arrive: b.")
        #expect(plain.sentence.names == ["a", "b"])
    }
}

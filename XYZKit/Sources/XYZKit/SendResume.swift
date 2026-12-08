import Foundation

// Send to a paused Box (XYZ-029.07): Resume first, only on the person's press, and offer to Pause after.
// Resuming starts billing, so nothing here resumes a Box except `resumeForSend`, which the Resume button calls.

extension BoxStore {
    /// What the Resume step says about billing, with the Tier's price when XYZ knows it.
    public func sendResumeWarning(_ box: Box) -> String {
        let price = box.tier.flatMap(Tier.named).map { " at \($0.priceLabel)" } ?? ""
        return "Choosing a Destination needs \(box.displayName) running. Resuming starts billing\(price), "
            + "drawn from Credit until the Box is paused again."
    }

    /// The person pressed Resume on the Send screen. Uses the Box's own Resume, so a Resume that fails or does not
    /// take effect shows its reason on the Box (and on this step) the usual way, and no Send starts.
    public func resumeForSend() async {
        guard let draft = sendDraft, draft.step == .resume, let id = draft.boxID else { return }
        // Marked before the call: a Resume that lands after the screen closed is still offered a Pause.
        sendDraft?.resumedBox = id
        await resume(id)
        continueSendAfterResume()
    }

    /// Called after each good poll and after a Resume: once the chosen Box is running, the Destination step opens.
    func continueSendAfterResume() {
        guard sendDraft?.step == .resume, let id = sendDraft?.boxID, boxes.first(where: { $0.id == id })?.phase == .running else { return }
        sendDraft?.step = .destination
        openFolder(lastDestination(for: id) ?? SendDraft.firstDestination)
    }

    /// The "Pause when done" checkbox, unticked by default.
    public func setPauseWhenDone(_ on: Bool) {
        sendDraft?.pauseWhenDone = on
    }

    /// The Box to offer a Pause for as the Send screen closes: it was resumed for this Send, nothing is sending to it,
    /// no Send to it is running or waiting, the Send did not fully arrive (or never started), and it is not paused or pausing.
    public var sendPauseOffer: Box? {
        guard let draft = sendDraft, let id = draft.resumedBox, draft.step != .sending, draft.result?.succeeded != true,
              sendJobs[id] == nil, pendingActions[id] != .pause, let box = boxes.first(where: { $0.id == id }), box.phase != .paused,
              box.allows(.pause) || box.allows(.cancelTransition) else { return nil }
        return box
    }

    /// The person answered Pause to the offer. A Box still on its way up has its Resume cancelled instead.
    public func pauseAfterSend(_ id: String) async {
        guard let box = boxes.first(where: { $0.id == id }) else { return }
        if box.allows(.pause) {
            await pause(id)
        } else if box.allows(.cancelTransition) {
            await cancelTransition(id)
        }
    }

    /// Called as each Send ends. Once the last Send queued to a Box resumed for a Send has ended: Pause when done
    /// pauses it only if every Send that asked for it fully arrived. Otherwise, if a Send it was resumed for did not
    /// fully arrive, the Box keeps running and its line and a notification say why, even with the Send screen closed.
    func settleResumedBox(_ result: SendResult, on id: String, name: String, draft: UUID) {
        guard var resumed = resumedForSends[id] else { return }
        if let asked = resumed.sends.removeValue(forKey: draft) {
            resumed.pauseWhenDone = resumed.pauseWhenDone || asked
            if !result.succeeded, resumed.why == nil {
                resumed.why = switch result.outcome {
                case .cancelled: "the Send was cancelled"
                case .failed: "the Send stopped"
                case .arrived: "not everything arrived"
                }
            }
        }
        resumedForSends[id] = resumed
        // Never while another Send to the Box is running or waiting: the decision waits for the last one.
        guard sendJobs[id] == nil else { return }
        resumedForSends[id] = nil
        // Paused or pausing already (the person pressed Pause): nothing to do or to warn about.
        guard boxes.first(where: { $0.id == id })?.phase == .running, pendingActions[id] != .pause else { return }
        if let why = resumed.why {
            let failure = ActionFailure(message: "\(name) was not paused, because \(why). It is still running and billing.")
            actionFailures[id] = failure
            notify(name, failure.message)
        } else if resumed.pauseWhenDone {
            Task { await pause(id) }
        }
    }

    /// The first listing after a Resume can meet a Box that does not know its token yet: a 401 is asked again
    /// within the window Quick Exec and delivery use.
    func listFolderRetrying(_ path: String, box: SendDelivery.BoxConnection) async throws -> FolderListing {
        var waited = Duration.zero
        var delay = Duration.milliseconds(500)
        while true {
            do {
                return try await client.listFolder(path, box: box)
            } catch let error as BoxAPIError where error.status == 401 && waited + delay <= Self.execRetryWindow {
                try await sleep(delay)
                waited += delay
                delay = min(delay * 2, .seconds(4))
            }
        }
    }
}

/// A Box resumed for a Send: the Sends that resumed it, still running or waiting, and whether each asked for Pause when
/// done; whether any did; and why one did not fully arrive.
struct ResumedForSend {
    var sends: [UUID: Bool] = [:]
    var pauseWhenDone = false
    var why: String?
}

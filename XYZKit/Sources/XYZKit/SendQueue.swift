import Foundation
import os

// One Send at a time per Box (XYZ-029.06): a second Send to the same Box waits for the one before it, and Sends to
// different Boxes run side by side. Jobs belong to the store, so they outlive the Send screen and the panel.

/// A confirmed Send, sending now (first on its Box) or waiting its turn.
public struct SendJob: Sendable {
    let draft: UUID
    let boxName: String
    public let destination: String
    /// The result of a Send cancelled before it began: nothing sent, every item named.
    let nothingArrived: SendResult
    /// Set before the task is cancelled when a poll shows the Box no longer running (SendDelivery.run).
    let stopped: OSAllocatedUnfairLock<Bool>
    let task: Task<Void, Never>
}

extension SendProgress {
    /// "1.2 MB of 4.2 MB", or "Preparing" before the archives are sized.
    public var text: String {
        totalBytes == 0 ? "Preparing"
            : "\(bytesSent.formatted(.byteCount(style: .file))) of \(totalBytes.formatted(.byteCount(style: .file)))"
    }
}

extension BoxStore {
    /// The Send sending to this Box now.
    public func runningSend(on id: String) -> SendJob? { sendJobs[id]?.first }

    /// How many Sends to this Box wait behind the one sending now.
    public func waitingSends(on id: String) -> Int { max((sendJobs[id]?.count ?? 0) - 1, 0) }

    /// How many Sends to its Box are ahead of this Send screen's; 0 once it is sending, or before it starts.
    public func sendsAhead(of draft: SendDraft) -> Int {
        guard let id = draft.boxID else { return 0 }
        return sendJobs[id]?.firstIndex { $0.draft == draft.id } ?? 0
    }

    /// What the Send screen says about Sends ahead of this one on its Box, on the confirmation and while it waits;
    /// nil when none are.
    public func sendWaitMessage(_ draft: SendDraft) -> String? {
        guard let id = draft.boxID, let name = runningSend(on: id)?.boxName else { return nil }
        let ahead = draft.step == .sending ? sendsAhead(of: draft) : sendJobs[id]?.count ?? 0
        switch ahead {
        case 0: return nil
        case 1: return "A Send to \(name) is running. This one starts when it ends."
        default: return "\(ahead) Sends to \(name) are ahead of this one. It starts when they end."
        }
    }

    /// The Names of Boxes with a Send running or waiting, sorted, for Quit and the menu bar item.
    public var sendingBoxNames: [String] {
        sendJobs.values.compactMap(\.first?.boxName).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// What Quit asks while anything is being sent, naming the Boxes; nil when nothing is.
    public var quitQuestion: String? {
        let names = sendingBoxNames
        return names.isEmpty ? nil : "Quit XYZ and stop sending to \(names.formatted(.list(type: .and)))?"
    }

    /// What Pause, Restart and Delete on the Box say first while a Send to it is running or waiting (XYZ-031); nil when
    /// none is, and the action goes ahead with no extra step.
    public func sendCutOffWarning(on id: String) -> String? {
        guard let job = runningSend(on: id) else { return nil }
        let waiting = switch waitingSends(on: id) {
        case 0: ""
        case 1: " 1 more is waiting."
        case let count: " \(count) more are waiting."
        }
        return "A Send to \(job.destination) on \(job.boxName) is running and stops part way.\(waiting)"
    }

    /// Pause on the row or the detail screen: pauses at once when no Send to the Box is running or waiting. Otherwise
    /// returns false without pausing, so the view asks first and its Pause answer calls `pause`. Pause when done and
    /// the Pause offer call `pause` directly and never ask.
    public func pauseUnlessSending(_ id: String) async -> Bool {
        guard sendCutOffWarning(on: id) == nil else { return false }
        await pause(id)
        return true
    }

    /// Runs `send` once every Send ahead of it on the Box has ended.
    func queueSend(_ draft: UUID, on id: String, name: String, destination: String, items: [String],
                   send: @escaping @MainActor (OSAllocatedUnfairLock<Bool>) async -> SendResult) {
        let ahead = sendJobs[id]?.last?.task
        let nothingArrived = SendResult(destination: destination, outcome: .cancelled, arrived: [], notArrived: items,
                                        bytesSent: 0, itemError: nil, leftover: nil)
        let stopped = OSAllocatedUnfairLock(initialState: false)
        // The task holds the store until the Send ends; the store lives as long as the app.
        let task = Task {
            await ahead?.value
            // Dropped while waiting (Cancel, or the key went): already reported, or not to be.
            guard sendJobs[id]?.first?.draft == draft else { return }
            var result = nothingArrived
            if !Task.isCancelled {
                sendProgress[id] = SendProgress(bytesSent: 0, totalBytes: 0, archive: 0, archiveCount: 0)
                result = await send(stopped)
            } else if stopped.withLock({ $0 }) {
                result.outcome = .failed(ActionFailure(message: SendDelivery.notRunning, kind: .unreachable))
            }
            finishSend(result, on: id, name: name, draft: draft)
        }
        sendJobs[id, default: []].append(SendJob(draft: draft, boxName: name, destination: destination,
                                                 nothingArrived: nothingArrived, stopped: stopped, task: task))
    }

    /// Called after each good poll. A Box that is not running (paused, deleted, restarting) cannot receive, and a
    /// paused Box leaves an upload hanging rather than closing it, so every Send to it, running or waiting, ends now
    /// as stopped without waiting on the network.
    func stopSendsToBoxesNotRunning() {
        for (id, jobs) in sendJobs where boxes.first(where: { $0.id == id })?.phase != .running {
            for job in jobs {
                job.stopped.withLock { $0 = true }
                job.task.cancel()
            }
        }
    }

    /// Cancel on the Box: stops the Send sending now. What already arrived stays, and the next one waiting starts.
    public func cancelSend(on id: String) {
        sendJobs[id]?.first?.task.cancel()
    }

    /// Cancel on the Send screen: a Send that is still waiting ends at once, having sent nothing.
    public func cancelSend(_ draft: SendDraft) {
        guard let id = draft.boxID, let index = sendJobs[id]?.firstIndex(where: { $0.draft == draft.id }),
              let job = sendJobs[id]?[index] else { return }
        job.task.cancel()
        if index > 0 { finishSend(job.nothingArrived, on: id, name: job.boxName, draft: draft.id) }
    }

    func finishSend(_ result: SendResult, on id: String, name: String, draft: UUID) {
        // A job no longer queued was cancelled while waiting, or its key went (clearSendState).
        guard let index = sendJobs[id]?.firstIndex(where: { $0.draft == draft }) else { return }
        sendJobs[id]?.remove(at: index)
        if sendJobs[id]?.isEmpty == true { sendJobs[id] = nil }
        if index == 0 { sendProgress[id] = nil }
        sendResults[id, default: []].append(result)
        if sendDraft?.id == draft {
            sendDraft?.result = result
            sendDraft?.step = .done
        }
        notify(name, result.message)
        settleResumedBox(result, on: id, name: name, draft: draft)
    }
}

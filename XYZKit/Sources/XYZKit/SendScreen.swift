import Foundation
import os

// The Send screen (XYZ-029.04): choose a Box, choose a Destination on it, confirm, send.

/// One entry of a folder on a Box, from `GET /files?path=`.
public struct FolderEntry: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case file, directory, symlink, other }

    public let name: String
    public let kind: Kind
    public var id: String { name }
    /// Folders can be entered, and so can links, which may point at one; files and anything else cannot.
    public var isEnterable: Bool { kind == .directory || kind == .symlink }
}

/// A folder on a Box as Zipbox lists it: at most `cap` entries, with `truncated` set when it left some out.
public struct FolderListing: Equatable, Sendable {
    public static let cap = 500

    public let path: String
    /// Folders and links first, then the rest, each in Finder's name order.
    public let entries: [FolderEntry]
    public let truncated: Bool
}

extension ZipboxClient {
    func listFolder(_ path: String, box: SendDelivery.BoxConnection) async throws -> FolderListing {
        var parts = URLComponents(url: box.base.appending(path: "files"), resolvingAgainstBaseURL: false)!
        parts.percentEncodedQueryItems = [URLQueryItem(name: "path", value: SendDelivery.queryEncoded(path))]
        var request = URLRequest(url: parts.url!, timeoutInterval: 20)
        request.setValue("Bearer \(box.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            throw BoxAPIError(status: response.statusCode, body: String(decoding: data.prefix(4096), as: UTF8.self))
        }
        struct Wire: Decodable {
            struct Entry: Decodable { let name: String; let kind: String }
            let entries: [Entry]
            let truncated: Bool?
        }
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let entries = wire.entries.map { FolderEntry(name: $0.name, kind: FolderEntry.Kind(rawValue: $0.kind) ?? .other) }
            .sorted { a, b in
                a.isEnterable != b.isEnterable ? a.isEnterable : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        return FolderListing(path: path, entries: entries, truncated: wire.truncated ?? false)
    }

    /// Zipbox's mkdir is not recursive: a missing parent answers 409.
    func makeFolder(_ path: String, box: SendDelivery.BoxConnection) async throws {
        var request = URLRequest(url: box.base.appending(path: "files/mutate"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(box.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["action": "mkdir", "path": path])
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            throw BoxAPIError(status: response.statusCode, body: String(decoding: data.prefix(4096), as: UTF8.self))
        }
    }
}

/// The Send screen's state, from the chosen items to the end of the Send.
public struct SendDraft: Equatable, Sendable {
    /// `resume`: a paused Box was chosen and waits for the person to press Resume (XYZ-029.07).
    public enum Step: Equatable, Sendable { case box, resume, destination, confirm, sending, done }

    public enum Folder: Equatable, Sendable {
        case loading
        case loaded(FolderListing)
        case failed(String)
    }

    public static let firstDestination = "/root/workspace"

    let id = UUID()
    public internal(set) var urls: [URL]
    /// Nil while the chosen items are being read (metadata only).
    public internal(set) var plan: SendPlan?
    /// Files too large to send, worked out with the plan.
    public internal(set) var tooLarge: [TooLargeFile] = []
    public internal(set) var boxID: String?
    /// Started from a Box's detail screen: that Box is not asked for.
    public let boxFixed: Bool
    public internal(set) var step: Step
    /// The folder the picker shows, which becomes the Destination.
    public internal(set) var folder = Self.firstDestination
    public internal(set) var listing = Folder.loading
    /// Why a typed path or a New Folder did not work.
    public internal(set) var folderFailure: String?
    public internal(set) var result: SendResult?
    /// The Box the person resumed for this Send, and their Pause when done choice (SendResume.swift).
    public internal(set) var resumedBox: String?
    public internal(set) var pauseWhenDone = false
    /// The confirmation's checks (XYZ-029.05, SendChecks.swift); nil until the confirmation opens with the plan read.
    public internal(set) var checks: SendChecks?

    /// Top-level names chosen more than once, which would land on the same path in the Destination.
    public var clashes: [String] {
        let names = plan?.allTopLevel ?? []
        var seen: [String] = []
        for name in names where names.count(where: { $0 == name }) > 1 && !seen.contains(name) { seen.append(name) }
        return seen
    }

    /// Names the clashing items and where each comes from on this Mac.
    public var clashMessage: ItemSentence? {
        guard let plan, !clashes.isEmpty else { return nil }
        var sentence = ItemSentence("Two chosen items have the same name and would land in the same place: ")
        for (index, name) in clashes.enumerated() {
            if index > 0 { sentence.append("; ") }
            sentence.append(item: name)
            sentence.append(" (from ")
            let folders = plan.allItems.filter { $0.path == name }.map { ($0.source as NSString).deletingLastPathComponent }
            for (index, folder) in folders.enumerated() {
                if index > 0 { sentence.append(" and ") }
                sentence.append(item: folder)
            }
            sentence.append(")")
        }
        sentence.append(". Rename one, or send them one at a time.")
        return sentence
    }

    /// True once the plan is read, no names clash, and something besides too-large files is left to send.
    public var canSend: Bool {
        guard let plan else { return false }
        return clashes.isEmpty && plan.items.count > tooLarge.count
    }

    /// "3 items, 4.2 MB", the size without files too large to send, or nil while the plan is read.
    public var summary: String? {
        plan.map { plan in
            let bytes = plan.totalBytes - tooLarge.reduce(0) { $0 + $1.size }
            return "\(Self.items(plan.topLevel.count)), \(bytes.formatted(.byteCount(style: .file)))"
        }
    }

    static func items(_ count: Int) -> String { count == 1 ? "1 item" : "\(count) items" }

    /// An absolute path with "." and ".." resolved and empty parts dropped, or nil when `typed` does not start with /.
    public static func normalized(_ typed: String) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/"), !text.contains("\0") else { return nil }
        var parts: [Substring] = []
        for part in text.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The folder above `path`, or nil at /.
    public static func parent(of path: String) -> String? {
        path == "/" ? nil : normalized(path + "/..")
    }

    public static func child(_ name: String, of path: String) -> String {
        path == "/" ? "/" + name : path + "/" + name
    }

    /// Why `name` cannot be a new folder's name, or nil when it can.
    public static func folderNameProblem(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Type a name for the new folder." }
        if name.contains("/") || name.contains("\0") { return "A folder name cannot contain /." }
        if name == "." || name == ".." { return "Choose another name." }
        return nil
    }
}

extension SendResult {
    /// Everything chosen arrived.
    public var succeeded: Bool { outcome == .arrived && notArrived.isEmpty && partlyArrived.isEmpty }

    /// What the line on the Box and the notification say.
    public var message: String { sentence.text }

    /// The message with the names of items and files marked as inline code.
    public var sentence: ItemSentence {
        var text = ItemSentence()
        let missing = partlyArrived.count + notArrived.count
        switch outcome {
        case .arrived where missing == 0: text.append("Sent \(SendDraft.items(arrived.count)) to \(destination).")
        case .arrived: text.append("Sent \(arrived.count) of \(SendDraft.items(arrived.count + missing)) to \(destination).")
        case .cancelled: text.append("The Send to \(destination) was cancelled.")
        case .failed(let failure):
            text.append("The Send to \(destination) stopped. ")
            // The file that stopped the Send (SendDelivery) is named at the start of the failure.
            let read = itemError.map { "XYZ could not read \($0.path)" }
            if let read, let path = itemError?.path, failure.message.hasPrefix(read + ",") {
                text.append("XYZ could not read ")
                text.append(item: path)
                text.append(String(failure.message.dropFirst(read.count)))
            } else {
                text.append(failure.message)
            }
            // A Box's own message may lack its full stop.
            if !failure.message.hasSuffix(".") { text.append(".") }
        }
        if outcome != .arrived {
            if arrived.isEmpty && partlyArrived.isEmpty {
                text.append(" Nothing arrived.")
            } else if !arrived.isEmpty {
                text.append(" Arrived: ")
                text.append(items: arrived)
                text.append(".")
            }
        }
        for (label, names) in [(" Partly arrived: ", partlyArrived), (" Did not arrive: ", notArrived)] where !names.isEmpty {
            text.append(label)
            text.append(items: names)
            text.append(".")
        }
        if let leftover {
            text.append(" XYZ could not delete its temporary file ")
            text.append(item: leftover)
            text.append("; delete it on the Box.")
        }
        return text
    }
}

extension BoxStore {
    /// Opens the Send screen for these files and folders. From a Box's detail screen, `boxID` preselects that Box;
    /// otherwise the Box is asked for. The items are read in the background while the person chooses.
    public func openSend(_ urls: [URL], on boxID: String? = nil) {
        closeSend()
        let fixed = boxID.flatMap { id in boxes.first { $0.id == id } }.map { sendUnavailableReason($0) == nil } ?? false
        let draft = SendDraft(urls: urls, boxFixed: fixed, step: .box)
        sendDraft = draft
        if fixed, let boxID { chooseSendBox(boxID) }
        readSendPlan()
    }

    /// A drop on the menu bar icon, or the Services item. The rule (XYZ-029.08): while the open Send screen has not
    /// started sending, the new items are added to it and its Box and Destination stay; otherwise a new Send screen
    /// opens. An item already chosen is not added twice.
    public func addToSend(_ urls: [URL]) {
        guard let draft = sendDraft, [.box, .resume, .destination, .confirm].contains(draft.step) else { return openSend(urls) }
        let chosen = Set(draft.urls.map(\.standardizedFileURL))
        let added = urls.filter { !chosen.contains($0.standardizedFileURL) }
        guard !added.isEmpty else { return }
        sendDraft?.urls += added
        sendDraft?.plan = nil
        sendDraft?.tooLarge = []
        readSendPlan()
    }

    /// Reads the chosen items in the background; an answer for items since changed is dropped.
    private func readSendPlan() {
        guard let draft = sendDraft else { return }
        let urls = draft.urls, limit = sendLimit
        Task { [weak self] in
            let (plan, tooLarge) = await Task.detached {
                let plan = SendPlan(urls)
                return (plan, plan.tooLarge(limit: limit))
            }.value
            guard let self, sendDraft?.id == draft.id, sendDraft?.urls == urls else { return }
            sendDraft?.plan = plan
            sendDraft?.tooLarge = tooLarge
            startSendChecks()
        }
    }

    /// Why no Send can go anywhere now, or nil when one can (or the list is still loading).
    public var sendBlocker: String? {
        if key == nil { return "Connect a Zipbox API key to send. The chosen items stay until you do." }
        guard lastRefresh != nil, !boxes.contains(where: { sendUnavailableReason($0) == nil }) else { return nil }
        if boxes.isEmpty { return "No Boxes yet. Use New Box to create one." }
        return "No Box can receive a Send right now. Only a running or paused Box can; when one is, choose it here."
    }

    /// Why a Box cannot receive a Send now, or nil when it can. A paused Box can, after the Resume step (XYZ-029.07).
    public func sendUnavailableReason(_ box: Box) -> String? {
        guard box.phase != .running, box.phase != .paused else { return nil }
        return "\(box.phase.rawValue.replacingOccurrences(of: "_", with: " ").capitalized). Only a running or paused Box can receive a Send."
    }

    /// Running Boxes first, then paused ones, then the rest, each in list order.
    public var sendBoxes: [Box] {
        boxes.filter { $0.phase == .running } + boxes.filter { $0.phase == .paused }
            + boxes.filter { $0.phase != .running && $0.phase != .paused }
    }

    public func chooseSendBox(_ id: String) {
        guard sendDraft != nil, let box = boxes.first(where: { $0.id == id }), sendUnavailableReason(box) == nil else { return }
        if pickerBox?.id != id { pickerBox = nil }
        sendDraft?.boxID = id
        sendDraft?.step = .resume
        continueSendAfterResume()
    }

    /// Shows the folder at a typed or chosen path in the picker.
    public func openFolder(_ typed: String) {
        guard sendDraft?.step == .destination else { return }
        guard let path = SendDraft.normalized(typed) else {
            sendDraft?.folderFailure = "Type a full path that starts with /."
            return
        }
        sendDraft?.folder = path
        sendDraft?.listing = .loading
        sendDraft?.folderFailure = nil
        loadFolder()
    }

    /// Lists the picker's folder again, after an error.
    public func reloadFolder() {
        guard let folder = sendDraft?.folder else { return }
        openFolder(folder)
    }

    private func loadFolder() {
        folderTask?.cancel()
        guard let key, let draft = sendDraft, let boxID = draft.boxID else { return }
        let path = draft.folder
        folderTask = Task { [weak self] in
            guard let self else { return }
            let state: SendDraft.Folder
            do {
                state = .loaded(try await listFolderRetrying(path, box: try await pickerConnection(boxID, key: key)))
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(pickerMessage(for: error))
            }
            guard !Task.isCancelled, self.key == key, sendDraft?.id == draft.id, sendDraft?.folder == path else { return }
            sendDraft?.listing = state
        }
    }

    /// Makes a folder inside the picker's folder and opens it. Returns true when the Box made it.
    @discardableResult
    public func makeSendFolder(named name: String) async -> Bool {
        guard let key, let draft = sendDraft, draft.step == .destination, let boxID = draft.boxID else { return false }
        if let problem = SendDraft.folderNameProblem(name) {
            sendDraft?.folderFailure = problem
            return false
        }
        let path = SendDraft.child(name.trimmingCharacters(in: .whitespacesAndNewlines), of: draft.folder)
        do {
            try await client.makeFolder(path, box: try await pickerConnection(boxID, key: key))
        } catch {
            guard self.key == key, sendDraft?.id == draft.id else { return false }
            sendDraft?.folderFailure = pickerMessage(for: error)
            return false
        }
        guard self.key == key, sendDraft?.id == draft.id else { return false }
        openFolder(path)
        return true
    }

    /// The picker's folder becomes the Destination, once it has listed.
    public func useSendDestination() {
        guard sendDraft?.step == .destination, case .loaded = sendDraft?.listing else { return }
        sendDraft?.step = .confirm
        startSendChecks()
    }

    /// One step back. False when there is no earlier step, so the screen closes.
    public func sendBack() -> Bool {
        switch sendDraft?.step {
        case .confirm:
            sendDraft?.step = .destination
        case .resume where sendDraft?.boxFixed == false, .destination where sendDraft?.boxFixed == false:
            folderTask?.cancel()
            sendDraft?.step = .box
        default:
            return false
        }
        return true
    }

    /// Closes the Send screen. A Send that is running goes on.
    public func closeSend() {
        folderTask?.cancel()
        folderTask = nil
        pickerBox = nil
        sendDraft = nil
    }

    /// Starts the confirmed Send. Nothing is sent before this.
    public func startSend() {
        guard let key, let draft = sendDraft, draft.step == .confirm, draft.canSend, let plan = draft.plan,
              let boxID = draft.boxID, let box = boxes.first(where: { $0.id == boxID }), sendUnavailableReason(box) == nil else { return }
        let destination = draft.folder, name = box.displayName, limit = sendLimit
        remember(destination, for: boxID)
        askNotificationPermission()
        sendDraft?.step = .sending
        if draft.resumedBox == boxID { resumedForSends[boxID, default: ResumedForSend()].sends[draft.id] = draft.pauseWhenDone }
        let delivery = SendDelivery(client: client, sleep: sleep)
        // A Send to a Box that is already being sent to waits its turn (XYZ-029.06).
        queueSend(draft.id, on: boxID, name: name, destination: destination, items: plan.topLevel) { stopped in
            await delivery.run(plan, to: destination, on: boxID, key: key, limit: limit, stopped: stopped) { progress in
                Task { @MainActor in self.showProgress(progress, on: boxID) }
            }
        }
    }

    public func dismissSendResult(_ id: String, at index: Int) {
        guard sendResults[id]?.indices.contains(index) == true else { return }
        sendResults[id]?.remove(at: index)
        if sendResults[id]?.isEmpty == true { sendResults[id] = nil }
    }

    private func showProgress(_ progress: SendProgress, on id: String) {
        // Progress hops here on separate tasks, so an older report may arrive after a newer one.
        guard let shown = sendProgress[id], progress.bytesSent >= shown.bytesSent else { return }
        sendProgress[id] = progress
    }

    /// Called from `disconnect()`: every Send stops and the screen's state goes.
    func clearSendState() {
        sendJobs.values.joined().forEach { $0.task.cancel() }
        sendJobs = [:]
        resumedForSends = [:]
        sendProgress = [:]
        sendResults = [:]
        closeSend()
    }

    func pickerConnection(_ id: String, key: String) async throws -> SendDelivery.BoxConnection {
        if let pickerBox, pickerBox.id == id { return pickerBox.connection }
        let connection = try await SendDelivery(client: client)
            .connect(id, key: key, notRunning: "The Box is not running, so its folders cannot be listed.")
        if sendDraft?.boxID == id { pickerBox = (id, connection) }
        return connection
    }

    func pickerMessage(for error: Error) -> String {
        let log = Logger(subsystem: bundleIdentifier, category: "Send")
        let wasPrivate = pickerBox?.connection.isPrivate == true
        // A token may have gone stale (the Box restarted): the next try asks Zipbox again.
        pickerBox = nil
        switch error {
        case let failure as ActionFailure:
            return failure.message
        case let error as BoxAPIError:
            log.error("Destination picker: the Box answered \(error.status)")
            if error.status == 404 { return "There is no folder at this path on the Box." }
            if error.status == 401 { return "The Box did not accept its token. Try again." }
            if error.message.contains("File exists") { return "Something with that name is already in this folder." }
            return error.message
        case let error as ZipboxError:
            log.error("Destination picker: Zipbox answered \(error.status) \(error.code, privacy: .public)")
            return error.message
        case is DecodingError:
            log.error("Destination picker: unreadable answer")
            return "XYZ could not read the Box's answer."
        default:
            log.error("Destination picker failed: \(String(describing: type(of: error)), privacy: .public)")
            return wasPrivate ? Self.tailnetMessage : "XYZ could not reach the Box. Check the connection and try again."
        }
    }

    // MARK: Remembered Destination, on this Mac only

    static let destinationsKey = "lastDestinations"

    public func lastDestination(for id: String) -> String? {
        (destinations?.dictionary(forKey: Self.destinationsKey) as? [String: String])?[id]
    }

    func remember(_ path: String, for id: String) {
        guard let destinations else { return }
        var all = destinations.dictionary(forKey: Self.destinationsKey) as? [String: String] ?? [:]
        all[id] = path
        destinations.set(all, forKey: Self.destinationsKey)
    }

    /// A Box that has left the list (deleted, here or elsewhere) loses its remembered Destination.
    func forgetDestinations(keeping ids: Set<String>) {
        guard let destinations, let all = destinations.dictionary(forKey: Self.destinationsKey) as? [String: String] else { return }
        let kept = all.filter { ids.contains($0.key) }
        if kept.count != all.count { destinations.set(kept, forKey: Self.destinationsKey) }
    }
}

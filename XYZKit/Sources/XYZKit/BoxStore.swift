import Foundation
import Observation
import os

/// The one object the views read. Views call its intents and render its state.
@MainActor @Observable
public final class BoxStore {
    public enum Connection: Equatable {
        case disconnected(message: String?)
        case checking
        case connected
    }

    public private(set) var connection: Connection = .disconnected(message: nil)
    /// True while a key is in the Keychain, including one Zipbox has rejected, so Connect can offer Remove key.
    public private(set) var hasStoredKey = false
    public private(set) var boxes: [Box] = []
    public private(set) var credit: Credit?
    /// When the list last came back from Zipbox; nil until the first good refresh.
    public private(set) var lastRefresh: Date?
    /// True while the latest refresh failed and `boxes` is the last good list.
    public private(set) var isStale = false

    public var runningCount: Int { boxes.count(where: { $0.phase == .running }) }

    /// The connected account's username, in memory only: never saved and never logged.
    public private(set) var username: String?

    /// The list header title: the username without a leading @, in title case, or "XYZ" when there is none.
    public var title: String { Self.title(for: username) }

    /// Upper cases the first letter of each word and lower cases the rest; spaces, hyphens and underscores split words.
    static func title(for username: String?) -> String {
        let trimmed = (username ?? "").trimmingCharacters(in: .whitespaces)
        let name = trimmed.hasPrefix("@") ? trimmed.dropFirst() : Substring(trimmed)
        guard !name.isEmpty else { return "XYZ" }
        var title = ""
        var startsWord = true
        for character in name {
            title += startsWord ? character.uppercased() : character.lowercased()
            startsWord = " -_".contains(character)
        }
        return title
    }

    /// The UserDefaults key of the "Show running count" preference, on by default.
    public nonisolated static let showRunningCountKey = "showRunningCount"

    /// The text beside the menu bar mark: "3" while Boxes run, nil (the mark alone) when none run or the count is turned off.
    public func menuBarCount(showCount: Bool) -> String? {
        showCount && runningCount > 0 ? "\(runningCount)" : nil
    }

    /// What VoiceOver reads for the menu bar item, which shows no app name. While the list is stale it says
    /// since when, because the count (and the dimmed mark) may be out of date.
    public var menuBarAccessibilityLabel: String {
        let count = switch runningCount {
        case 0: "XYZ, no Boxes running"
        case 1: "XYZ, 1 Box running"
        case let n: "XYZ, \(n) Boxes running"
        }
        guard isStale else { return count }
        guard let lastRefresh else { return "XYZ, not updated" }
        return "\(count), not updated since \(lastRefresh.formatted(date: .omitted, time: .shortened))"
    }

    /// Everything the menu bar item shows: the mark (dimmed while the list is stale, badged while a Send runs), the
    /// count beside it, and its label, which names the Boxes being sent to.
    public struct MenuBarItem: Equatable, Sendable {
        public let dimmed: Bool
        public let sending: Bool
        public let count: String?
        public let accessibilityLabel: String
    }

    public func menuBarItem(showCount: Bool) -> MenuBarItem {
        let names = sendingBoxNames
        let sending = names.isEmpty ? "" : ", sending to \(names.formatted(.list(type: .and)))"
        return MenuBarItem(dimmed: isStale, sending: !names.isEmpty, count: menuBarCount(showCount: showCount),
                           accessibilityLabel: menuBarAccessibilityLabel + sending)
    }

    public static let pollInterval: Duration = .seconds(5)

    let client: ZipboxClient
    private let keyStore: any KeyStore
    let sleep: @Sendable (Duration) async throws -> Void
    private(set) var key: String?
    /// The clock for `lastRefresh` and the Pause deadline; tests move it.
    var now: @Sendable () -> Date = { Date() }
    private var pollTask: Task<Void, Never>?
    /// The last Quick Exec run per Box id, and the task of the one in flight (QuickExec.swift).
    public internal(set) var execRuns: [String: ExecRun] = [:]
    var execTasks: [String: Task<Void, Never>] = [:]
    private let log = Logger(subsystem: bundleIdentifier, category: "BoxStore")

    public init(
        client: ZipboxClient,
        keyStore: any KeyStore,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.client = client
        self.keyStore = keyStore
        self.sleep = sleep
    }

    /// Call once at launch: connects with the saved key, if there is one.
    public func start() {
        deleteLegacyCache()
        do {
            guard let saved = try keyStore.read() else { return }
            hasStoredKey = true
            connect(with: saved)
        } catch {
            log.error("Reading the API key from the Keychain failed: \(String(describing: error), privacy: .public)")
            connection = .disconnected(message: "XYZ could not read the API key from the Keychain.")
        }
    }

    /// Checks the key with Zipbox and saves it to the Keychain only if Zipbox accepts it.
    public func saveKey(_ raw: String) async {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else {
            connection = .disconnected(message: "Paste a Zipbox API key first.")
            return
        }
        connection = .checking
        let account: Account
        do {
            account = try await client.whoami(key: candidate)
        } catch let error as ZipboxError where error.status == 401 || error.status == 403 {
            connection = .disconnected(message: "Zipbox rejected this API key. Check it and try again.")
            return
        } catch let error as ZipboxError {
            connection = .disconnected(message: "Zipbox could not check the key: \(error.message)")
            return
        } catch {
            log.error("Key check failed: \(String(describing: error), privacy: .public)")
            connection = .disconnected(message: "XYZ could not reach Zipbox to check the key.")
            return
        }
        do {
            try keyStore.write(candidate)
            hasStoredKey = true
        } catch {
            log.error("Writing the API key to the Keychain failed: \(String(describing: error), privacy: .public)")
            connection = .disconnected(message: "XYZ could not save the key to the Keychain.")
            return
        }
        connect(with: candidate, account: account)
    }

    /// Deletes the key from the Keychain and goes back to the Connect screen.
    public func removeKey() {
        let cacheCleared = disconnect()
        do {
            try keyStore.remove()
            hasStoredKey = false
            connection = .disconnected(message: cacheCleared ? nil : "XYZ disconnected, but could not clear its old network cache.")
        } catch {
            log.error("Removing the API key from the Keychain failed: \(String(describing: error), privacy: .public)")
            connection = .disconnected(message: "XYZ disconnected, but could not remove the key from the Keychain.")
        }
    }

    /// `account` is the key check's answer; without one (launch) the account is fetched once, after the first list.
    private func connect(with key: String, account: Account? = nil) {
        self.key = key
        username = account?.username
        connection = .connected
        pollTask?.cancel()
        // One request, then the wait, then the next: a slow request delays the next tick instead of overlapping it.
        pollTask = Task { [weak self] in
            var needsAccount = account == nil
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                if needsAccount {
                    needsAccount = false
                    await self.fetchUsername()
                }
                do { try await self.sleep(Self.pollInterval) } catch { return }
            }
        }
    }

    private func refresh() async {
        guard let key else { return }
        let seen = actionsApplied
        do {
            let fetched = try await client.listBoxes(key: key)
            // The key may have been removed or replaced while the request was in flight,
            // and a list fetched across an applied action may predate it.
            guard self.key == key, !Task.isCancelled, actionsApplied == seen else { return }
            boxes = fetched.filter { $0.phase != .gone }
            settleForks(fetched)
            settleWatches(fetched)
            continueSendAfterResume()
            stopSendsToBoxesNotRunning()
            lastRefresh = now()
            isStale = false
            dropIconsOfDeletedBoxes()
            forgetDestinations(keeping: Set(boxes.map(\.id)))
        } catch let error as ZipboxError where error.status == 401 {
            guard self.key == key else { return }
            reject()
            return
        } catch {
            // ponytail: retryable errors wait for the next tick and ignore Retry-After; at one call per 5 s that is well inside the limit.
            log.error("Box list refresh failed: \(String(describing: error), privacy: .public)")
            guard self.key == key else { return }
            isStale = true
        }
        do {
            let fetched = try await client.credit(key: key)
            guard self.key == key, !Task.isCancelled else { return }
            credit = fetched
        } catch {
            // The header keeps the last Credit; a rejected key is caught by the list call on the next tick.
            log.error("Credit refresh failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// A failure (offline) keeps the "XYZ" title and the connection; a rejected key is caught by the list call.
    private func fetchUsername() async {
        guard let key else { return }
        do {
            let account = try await client.whoami(key: key)
            guard self.key == key, !Task.isCancelled else { return }
            username = account.username
        } catch {
            log.error("Account lookup failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    // MARK: New Box (XYZ-001.05)

    /// What the New Box form shows; kept here so a failure or closing the popover keeps what was typed.
    public var newBox = NewBox()
    /// True while a create is in flight; Boot Box sends nothing more meanwhile.
    public private(set) var isCreating = false
    /// Why the last create failed, shown on the New Box form.
    public private(set) var createFailure: ActionFailure?
    /// The request whose outcome is not known yet and its idempotency key, replayed on a retry of the same request.
    private var openCreate: (request: NewBox, idempotencyKey: String)?

    /// Creates the Box in `newBox` and puts it in the list in its starting Phase. Returns true once Zipbox has created it.
    public func createBox() async -> Bool {
        let request = newBox
        guard let key, !isCreating, nameProblem(request.name) == nil else { return false }
        isCreating = true
        createFailure = nil
        defer { isCreating = false }
        let idempotencyKey = openCreate.flatMap { $0.request == request ? $0.idempotencyKey : nil } ?? UUID().uuidString
        openCreate = (request, idempotencyKey)
        do {
            let result = try await client.createBox(request, timeZone: TimeZone.current.identifier, idempotencyKey: idempotencyKey, key: key)
            openCreate = nil
            guard self.key == key else { return false }
            guard result.created else {
                createFailure = NewBox.taken
                return false
            }
            actionsApplied += 1
            boxes.removeAll { $0.id == result.box.id }
            boxes.append(result.box)
            newBox = NewBox()
            adoptNewBoxIcon(for: result.box.id)
            return true
        } catch {
            if !NewBox.outcomeUnknown(error) { openCreate = nil }
            guard self.key == key else { return false }
            createFailure = NewBox.failure(for: error)
            return false
        }
    }

    // MARK: Pause, Resume and Cancel (XYZ-001.03)

    /// The action in flight per Box id; the row disables its buttons while one runs.
    public private(set) var pendingActions: [String: Box.Action] = [:]
    /// The last failed action per Box id, shown on that Box until its next action.
    public internal(set) var actionFailures: [String: ActionFailure] = [:]
    /// Bumped whenever an action's result is applied, so an older poll list cannot revert it.
    private var actionsApplied = 0

    public func pause(_ id: String) async {
        askNotificationPermission()
        await act(.pause, on: id) { [client] key in try await client.pause(id, key: key) }
    }

    public func resume(_ id: String) async {
        await act(.resume, on: id) { [client] key in try await client.resume(id, key: key) }
    }

    /// Cancel returns no Box, so the list is refetched to show where the Box landed.
    public func cancelTransition(_ id: String) async {
        await act(.cancelTransition, on: id) { [client] key in
            let result = try await client.cancelTransition(id, key: key)
            if result.outcome == "refused" {
                throw ActionFailure(message: result.reason ?? "Zipbox can no longer cancel this change.")
            }
            return nil
        }
        if actionFailures[id] == nil { await refresh() }
    }

    /// Restart asks for confirmation in the view first; Zipbox returns the Box, usually in transit.
    public func restart(_ id: String) async {
        await act(.restart, on: id) { [client] key in try await client.restart(id, key: key) }
    }

    /// Delete asks for confirmation in the view first. `keepBackup` is sent as `archiveBeforeDestroy`.
    /// Returns true when Zipbox accepted it; the list is refetched so the Box shows `deleting` until it is gone.
    public func delete(_ id: String, keepBackup: Bool) async -> Bool {
        let accepted = await act(.delete, on: id) { [client] key in
            try await client.delete(id, keepBackup: keepBackup, key: key)
            return nil
        }
        if accepted { deletedFromXYZ.insert(id) }
        if accepted { await refresh() }
        return accepted
    }

    // MARK: Fork (XYZ-001.07)

    /// The Fork request per source id whose outcome is not known yet, replayed with the same idempotency key on a retry.
    private var openForks: [String: (name: String, idempotencyKey: String)] = [:]
    /// Forks accepted from XYZ, by new Box id, watched until they finish so a failure shows on the source.
    private var watchedForks: [String: (source: String, name: String, seen: Bool)] = [:]

    /// Forks `id` into a new Box called `name`, which goes into the list at once in its forking Phase.
    /// Returns true once Zipbox accepted it. A double click sends nothing more; a retry of the same Name reuses its key.
    public func fork(_ id: String, name: String) async -> Bool {
        guard pendingActions[id] == nil, nameProblem(name) == nil else { return false }
        let idempotencyKey = openForks[id].flatMap { $0.name == name ? $0.idempotencyKey : nil } ?? UUID().uuidString
        openForks[id] = (name, idempotencyKey)
        var child: Box?
        let accepted = await act(.fork, on: id) { [client] key in
            do {
                child = try await client.fork(id, name: name, idempotencyKey: idempotencyKey, key: key)
                openForks[id] = nil
            } catch {
                if !NewBox.outcomeUnknown(error) { openForks[id] = nil }
                throw ActionFailure.fork(error)
            }
            return nil
        }
        guard accepted else { return false }
        if let child {
            boxes.removeAll { $0.id == child.id }
            boxes.append(child)
            watchedForks[child.id] = (id, name, false)
        }
        return true
    }

    /// Stops watching Forks that finished, and shows on the source Box why one did not.
    private func settleForks(_ fetched: [Box]) {
        for (child, watch) in watchedForks {
            let row = fetched.first { $0.id == child }
            let failed = row?.fork?.phase == "failed" || row?.phase == .gone || (row == nil && watch.seen)
            if failed {
                actionFailures[watch.source] = .forkDidNotFinish(watch.name, row?.fork?.error?.message)
                watchedForks[child] = nil
            } else if let row {
                let done = row.fork == nil || row.fork?.phase == "complete" || row.fork?.phase == "cancelled"
                watchedForks[child] = done ? nil : (watch.source, watch.name, true)
            }
        }
    }

    @discardableResult
    private func act(_ action: Box.Action, on id: String, _ call: (String) async throws -> Box?) async -> Bool {
        guard let key, pendingActions[id] == nil else { return false }
        pendingActions[id] = action
        actionFailures[id] = nil
        let name = boxes.first { $0.id == id }?.displayName ?? id
        let goal = Watch.goal(of: action, after: watches.removeValue(forKey: id)?.action)
        defer { pendingActions[id] = nil }
        do {
            let updated = try await call(key)
            guard self.key == key else { return false }
            actionsApplied += 1
            if let updated, let index = boxes.firstIndex(where: { $0.id == id }) { boxes[index] = updated }
            if let goal, updated?.phase != goal.target {
                watches[id] = Watch(action: action, name: name, target: goal.target, undone: goal.undone, since: now())
            }
            return true
        } catch {
            guard self.key == key else { return false }
            // A poll already in flight predates this answer, so it must not clear or replace the line.
            actionsApplied += 1
            let failure = failure(for: error, action: action)
            actionFailures[id] = failure
            // The request may have landed anyway (a lost response): the line goes once a poll shows the goal reached.
            // One that did not get through is settled by the next good poll (XYZ-028).
            if goal != nil || failure.kind == .unreachable {
                watches[id] = Watch(action: action, name: name, target: goal?.target, undone: goal?.undone, since: now(), failure: failure, final: true)
            }
            return false
        }
    }

    // MARK: Did the action take effect (XYZ-027)

    /// How long a Box may sit in stopping after an accepted Pause before XYZ says the Pause has not finished.
    /// Zipbox's own wait holds about 50 s and a Pause usually lands within the request, so this is well past normal.
    public static let pauseDeadline: TimeInterval = 120

    /// An accepted (or failed) Pause, Resume or Cancel, watched on each poll until the Box reaches `target`.
    struct Watch {
        let action: Box.Action
        let name: String
        /// Nil for an action with no known goal (Restart, Delete, Fork), watched only to clear its line.
        let target: Phase?
        /// Seen after the action was accepted, this Phase means it did not take effect.
        let undone: Phase?
        let since: Date
        /// What this watch put on the Box, cleared once the Box reaches `target`.
        var failure: ActionFailure?
        /// True once the action is known not to have taken effect: nothing more is reported, only cleared.
        var final = false
        var notified = false

        /// Cancel is only watched when it cancels a Pause or Resume started from XYZ, since only then is its goal known.
        static func goal(of action: Box.Action, after previous: Box.Action?) -> (target: Phase, undone: Phase)? {
            switch (action, previous) {
            case (.pause, _), (.cancelTransition, .resume?): (.paused, .running)
            case (.resume, _), (.cancelTransition, .pause?): (.running, .paused)
            default: nil
            }
        }
    }

    /// Box id to its watched action. Polls dropped by the race guard in `refresh()` never reach it.
    private var watches: [String: Watch] = [:]

    /// The rule: after an accepted action, a poll that shows the Box in `undone` or in any failed Phase means the
    /// action did not take effect; a Pause still not paused `pauseDeadline` after it was accepted has not finished.
    /// A Box that leaves the list, or reads gone, ends its watch silently; so does removing the key.
    private func settleWatches(_ fetched: [Box]) {
        for (id, var watch) in watches {
            guard let row = fetched.first(where: { $0.id == id }), row.phase != .gone else {
                watches[id] = nil
                continue
            }
            if row.phase == watch.target {
                if actionFailures[id] == watch.failure { actionFailures[id] = nil }
                watches[id] = nil
                continue
            }
            // XYZ-028: the request did not get through, and this good poll shows where the Box is. A Pause still
            // running says so instead (money); one still on its way down keeps waiting.
            if watch.failure?.kind == .unreachable, actionFailures[id] == watch.failure {
                if watch.action != .pause {
                    actionFailures[id] = nil
                } else if row.phase == .running {
                    let failure = ActionFailure.pauseDidNotReach(watch.name)
                    actionFailures[id] = failure
                    notify(watch.name, failure.message)
                } else {
                    continue
                }
                watches[id] = nil
                continue
            }
            if watch.final { continue }
            if row.phase == watch.undone || row.phase.tone == .failed {
                watch.failure = .didNotTakeEffect(watch.action, name: watch.name, phase: row.phase)
                watch.final = true
            } else if watch.action == .pause, watch.failure == nil, now().timeIntervalSince(watch.since) >= Self.pauseDeadline {
                watch.failure = .pauseNotFinished(watch.name, after: Self.pauseDeadline)
            } else {
                continue
            }
            actionFailures[id] = watch.failure
            if watch.action == .pause, !watch.notified, let message = watch.failure?.message {
                watch.notified = true
                notify(watch.name, message)
            }
            watches[id] = watch
        }
    }

    // MARK: Notifications (XYZ-027)

    /// Set by the app; nil in tests that do not check notifications.
    public var notifier: PauseNotifier?
    /// The one permission request, started on the first Pause press; true when notifications may be posted.
    private var permission: Task<Bool, Never>?

    func askNotificationPermission() {
        guard permission == nil, let notifier else { return }
        permission = Task { [log] in
            do {
                let granted = try await notifier.requestPermission()
                if !granted { log.notice("Notifications are turned off for XYZ; a Pause that does not take effect shows on the Box only") }
                return granted
            } catch {
                log.error("Asking for notification permission failed: \(String(describing: error), privacy: .public)")
                return false
            }
        }
    }

    /// The in-app line is the guarantee; a notification that cannot be posted is logged and dropped.
    func notify(_ name: String, _ message: String) {
        guard let notifier, let permission else { return }
        Task { [log] in
            guard await permission.value else { return }
            do {
                try await notifier.post(name, message)
            } catch {
                log.error("Posting a notification failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func failure(for error: Error, action: Box.Action) -> ActionFailure {
        switch error {
        case let failure as ActionFailure:
            return failure
        case let error as ZipboxError:
            log.error("\(action.rawValue, privacy: .public) failed: \(error.status) \(error.code, privacy: .public)")
            return ActionFailure(message: error.message, needsCredit: error.status == 402 || error.code == "insufficient_credits",
                                 kind: ActionFailure.didNotGetThrough(error) ? .unreachable : .refusal)
        default:
            log.error("\(action.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            guard ActionFailure.didNotGetThrough(error) else {
                return ActionFailure(message: "XYZ could not read Zipbox's answer. Check the Box before trying again.")
            }
            return ActionFailure(message: "XYZ could not reach Zipbox. Try again.", kind: .unreachable)
        }
    }

    /// XYZ-028: removes this Box's line and nothing else. A watch kept only for that line goes quiet, since it acts
    /// only while the line is still its own; an accepted Pause keeps its watch, so one that then does not take
    /// effect is still reported.
    public func dismissFailure(_ id: String) {
        actionFailures[id] = nil
    }

    /// Zipbox no longer accepts the key: stop polling and go back to Connect. The key stays in the Keychain
    /// until the person replaces it, so a key that comes back (or a Zipbox hiccup) needs only a relaunch.
    /// Items chosen for a Send that has not started wait for the new key, as they do with no key (XYZ-029.09): a
    /// Services request at launch arrives before the first list shows whether the saved key still works.
    private func reject() {
        let waiting = sendDraft.flatMap { [.box, .resume, .destination, .confirm].contains($0.step) ? $0.urls : nil }
        disconnect()
        connection = .disconnected(message: "Zipbox no longer accepts the saved API key. Paste a new key to reconnect.")
        if let waiting { openSend(waiting) }
    }

    // MARK: Send (XYZ-029.04), see SendScreen.swift

    /// What the Send screen shows; nil when it is not open. Kept here so later entry points can open it with items.
    public internal(set) var sendDraft: SendDraft?
    /// How far the running Send to each Box has got, by Box id.
    public internal(set) var sendProgress: [String: SendProgress] = [:]
    /// How each ended Send to a Box ended, oldest first, each shown on that Box until dismissed, so a later Send
    /// never hides what did not arrive from an earlier one.
    public internal(set) var sendResults: [String: [SendResult]] = [:]
    /// The Sends per Box id, the one sending first and the rest waiting (SendQueue.swift). They belong to the store,
    /// so leaving the screen or closing the panel keeps them going.
    public internal(set) var sendJobs: [String: [SendJob]] = [:]
    /// Boxes resumed for a Send, by Box id, until their last queued Send ends (SendResume.swift).
    var resumedForSends: [String: ResumedForSend] = [:]
    @ObservationIgnored var folderTask: Task<Void, Never>?
    /// The picker's Box address and token, in memory only, fetched once per Send screen.
    @ObservationIgnored var pickerBox: (id: String, connection: SendDelivery.BoxConnection)?
    /// The largest archive; tests make it small.
    var sendLimit = SendPlan.archiveLimit
    /// The wait before Send Anyway (SendChecks.swift); tests hold it.
    var checkWait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Where the last Destination per Box is kept, on this Mac only. The app sets `.standard`; nil (tests) keeps nothing.
    public var destinations: UserDefaults?

    // MARK: Local icons (XYZ-001.08), see BoxStore+Icons.swift

    /// Local icons, kept on this Mac only. The app sets `LocalIcons.defaultFolder`; until then nothing is written
    /// outside a temporary folder, so a test never touches the real Application Support folder.
    public var icons = LocalIcons(folder: .temporaryDirectory.appending(path: "XYZ-icons-\(UUID().uuidString)"))
    /// Boxes deleted from XYZ whose Local icon goes once they leave the list.
    var deletedFromXYZ: Set<String> = []

    /// Stops everything that uses the key and forgets what it fetched. Returns false when the old cache could not be deleted.
    @discardableResult
    private func disconnect() -> Bool {
        pollTask?.cancel()
        pollTask = nil
        key = nil
        username = nil
        boxes = []
        // A cancelled run closes its stream and drops its Box token; each task clears its own entry once it has
        // unwound, so no new run on that Box can start (and be written to by the old one) before then.
        execTasks.values.forEach { $0.cancel() }
        execRuns = [:]
        clearSendState()
        clearListState()
        return deleteLegacyCache()
    }

    // MARK: Old network cache (XYZ-015)

    /// Builds before XYZ-015 sent requests through the shared URLSession, whose disk cache kept the Authorization header
    /// and Box tokens. The app sets `legacyCacheFolder`; until then nothing is deleted, so a test never touches ~/Library/Caches.
    public var legacyCache: URL?

    /// The app's own cache folder for its bundle id. Fixed here, never built from input.
    public static var legacyCacheFolder: URL {
        URL.cachesDirectory.appending(path: bundleIdentifier, directoryHint: .isDirectory)
    }

    @discardableResult
    private func deleteLegacyCache() -> Bool {
        guard let legacyCache else { return true }
        do {
            try FileManager.default.removeItem(at: legacyCache)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Nothing left behind.
        } catch {
            log.error("Deleting the old network cache failed: \(String(describing: type(of: error)), privacy: .public) \((error as NSError).code)")
            return false
        }
        return true
    }

    private func clearListState() {
        watches = [:]
        credit = nil
        lastRefresh = nil
        isStale = false
    }
}

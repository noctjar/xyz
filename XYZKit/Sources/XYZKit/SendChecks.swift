import Foundation

// The checks on the Send confirmation (XYZ-029.05). The Mac-side ones (count, size, flagged items, outside links)
// come with the plan; the Box-side ones (free space, names already there) run in the background once the
// confirmation opens. Every command run on the Box is read-only and gets its paths as environment variables.

/// One Box-side check's answer.
public enum CheckState<Value: Equatable & Sendable>: Equatable, Sendable {
    case running
    case done(Value)
    /// The check could not run, and why. Shown as not available, never as zero or as no warnings.
    case unavailable(String)

    public var value: Value? { if case .done(let value) = self { value } else { nil } }
    var isRunning: Bool { self == .running }
}

public struct SendChecks: Equatable, Sendable {
    /// After this the Send button unlocks as Send Anyway.
    public static let patience: Duration = .seconds(5)
    /// Free space: one df on the Destination.
    static let spaceScript = #"df -Pk -- "$D""#
    /// Names already there, for a Destination too big to list: prints the index of each N0, N1, ... that exists.
    static let existsScript = #"cd -- "$D" || exit 1; i=0; while v=N$i; [ -n "${!v+x}" ]; do { [ -e "${!v}" ] || [ -L "${!v}" ]; } && echo "$i"; i=$((i+1)); done; exit 0"#

    let id = UUID()
    /// Bytes free on the Destination's disk.
    public internal(set) var freeSpace = CheckState<Int64>.running
    /// The chosen top-level names, in NFC, that are already in the Destination.
    public internal(set) var existing = CheckState<Set<String>>.running
    /// The patience ran out with a check still running.
    public internal(set) var overdue = false

    static func nfc(_ name: String) -> String { name.precomposedStringWithCanonicalMapping }

    /// The names in `names` that are also in `listed`, compared in NFC: the Mac may hold NFD where the Box holds NFC.
    static func existing(_ names: [String], among listed: [String]) -> Set<String> {
        Set(names.map(nfc)).intersection(listed.map(nfc))
    }

    /// The "Available" column of `df -Pk`, in bytes. Found from the Capacity column, so a device name with spaces
    /// does not shift it.
    static func freeBytes(df output: String) -> Int64? {
        guard let line = output.split(whereSeparator: \.isNewline).last else { return nil }
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard let capacity = fields.firstIndex(where: { $0.hasSuffix("%") }), capacity >= 1,
              let kib = Int64(fields[capacity - 1]) else { return nil }
        return kib * 1024
    }

    /// Each name as given, in NFC and in NFD, so a name on the Box in either form is found.
    static func forms(_ names: [String]) -> [(form: String, name: String)] {
        names.flatMap { name in
            // By bytes: Swift's == already treats the two forms as equal.
            var seen: [String] = []
            for form in [name, nfc(name), name.decomposedStringWithCanonicalMapping]
            where !seen.contains(where: { $0.utf8.elementsEqual(form.utf8) }) { seen.append(form) }
            return seen.map { (form: $0, name: nfc(name)) }
        }
    }
}

extension FlagCategory {
    /// Why an item is flagged, as the confirmation says it.
    public var reason: String {
        switch self {
        case .dependencies: "Heavy"
        case .versionControl: "Version control"
        case .private: "May contain secrets"
        }
    }
}

extension SendDraft {
    /// The checks still running, as the confirmation names them.
    public var pendingChecks: [String] {
        var names: [String] = []
        if plan == nil { names.append("the chosen items") }
        if checks?.freeSpace.isRunning ?? true { names.append("free space on the Box") }
        if checks?.existing.isRunning ?? true { names.append("items already in the Destination") }
        return names
    }

    /// Send unlocks when every check is back, or as Send Anyway once the patience runs out.
    public var sendReady: Bool { canSend && (pendingChecks.isEmpty || checks?.overdue == true) }
    public var sendTitle: String { !pendingChecks.isEmpty && checks?.overdue == true ? "Send Anyway" : "Send" }

    /// The progress line under the confirmation, or nil once every check is back.
    public var checksLine: String? {
        guard !pendingChecks.isEmpty else { return nil }
        let names = Self.list(pendingChecks)
        return checks?.overdue == true ? "Not checked yet: \(names)." : "Checking \(names)"
    }

    /// The Send's own bytes plus room for one archive, which sits beside the files while it unpacks.
    // ponytail: ignores tar headers and disk block rounding; the df number is a little stale anyway, so it only warns.
    public var bytesNeeded: Int64? {
        plan.map { plan in
            let bytes = plan.totalBytes - tooLarge.reduce(0) { $0 + $1.size }
            return bytes + min(bytes, tooLarge.first?.limit ?? SendPlan.archiveLimit)
        }
    }

    /// The free space warning, when the Send plus one archive will not fit. Never blocks the Send.
    public var spaceWarning: (title: String, detail: String)? {
        guard let free = checks?.freeSpace.value, let needed = bytesNeeded, needed > free else { return nil }
        return ("This Send may not fit on the Box",
                "It needs about \(needed.formatted(.byteCount(style: .file))), the files plus room for one archive while it "
                    + "unpacks, and the Box has \(free.formatted(.byteCount(style: .file))) free. You can still send.")
    }

    /// Top-level items, in walk order, that will replace something of the same name in the Destination.
    public var replaced: [String]? {
        guard let existing = checks?.existing.value, let plan else { return nil }
        return plan.topLevel.filter { existing.contains(SendChecks.nfc($0)) }
    }

    /// The confirmation's "Already there" value: "None", "1 item", "3 items".
    public var alreadyThere: String? { replaced.map { $0.isEmpty ? "None" : Self.items($0.count) } }

    public var replaceWarning: (title: String, detail: ItemSentence)? {
        guard let replaced, !replaced.isEmpty else { return nil }
        var detail = ItemSentence()
        detail.append(items: replaced)
        detail.append(". Folders merge: files with the same name are replaced and the rest are left.")
        return ("\(Self.items(replaced.count)) already in the Destination will be replaced", detail)
    }

    public var outsideLinksWarning: (title: String, detail: ItemSentence)? {
        guard let links = plan?.outsideLinks, !links.isEmpty else { return nil }
        var detail = ItemSentence("Links are sent as links, so these will not resolve on the Box: ")
        detail.append(items: links.map(\.path))
        detail.append(".")
        return (links.count == 1 ? "1 link points outside what is sent" : "\(links.count) links point outside what is sent", detail)
    }

    /// The checks that could not run, with the reason for each.
    public var unavailableChecks: String? {
        var lines: [String] = []
        if case .unavailable(let why) = checks?.freeSpace { lines.append("Free space on the Box: \(why)") }
        if case .unavailable(let why) = checks?.existing { lines.append("Items already in the Destination: \(why)") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ names: [String]) -> String {
        names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }
}

extension BoxStore {
    /// Starts the confirmation's Box-side checks, once it is open and the plan is read. Starting again replaces the
    /// earlier run, whose answers are then dropped.
    func startSendChecks() {
        guard let key, let draft = sendDraft, draft.step == .confirm, let plan = draft.plan, let boxID = draft.boxID else { return }
        var checks = SendChecks()
        // The picker's listing of the Destination answers the names check, unless Zipbox cut it short.
        if case .loaded(let listing) = draft.listing, listing.path == draft.folder, !listing.truncated {
            checks.existing = .done(SendChecks.existing(plan.allTopLevel, among: listing.entries.map(\.name)))
        }
        sendDraft?.checks = checks
        let folder = draft.folder, wait = checkWait, delivery = SendDelivery(client: client)

        func update(_ change: (inout SendChecks) -> Void) {
            guard self.key == key, sendDraft?.checks?.id == checks.id else { return }
            change(&sendDraft!.checks!)
        }
        func run(_ script: String, env: [String: String]) async throws -> String {
            let ran = try await delivery.script(script, env: env, box: try await pickerConnection(boxID, key: key),
                                                deadline: delivery.deadlines.call)
            guard ran.code == 0 else { throw ActionFailure(message: "The check failed on the Box" + SendDelivery.reason(ran.stderr)) }
            return ran.stdout
        }
        func unreadable() -> ActionFailure { ActionFailure(message: "XYZ could not read the Box's answer.") }

        // Each task holds the store for at most a call's deadline (the wait, 5 seconds); the store lives as long as the app.
        Task {
            try? await wait(SendChecks.patience)
            update { $0.overdue = true }
        }
        Task {
            let state: CheckState<Int64>
            do {
                guard let bytes = SendChecks.freeBytes(df: try await run(SendChecks.spaceScript, env: ["D": folder])) else { throw unreadable() }
                state = .done(bytes)
            } catch {
                state = .unavailable(pickerMessage(for: error))
            }
            update { $0.freeSpace = state }
        }
        guard checks.existing.isRunning else { return }
        Task {
            let forms = SendChecks.forms(plan.allTopLevel)
            var env = ["D": folder]
            for (index, form) in forms.enumerated() { env["N\(index)"] = form.form }
            let state: CheckState<Set<String>>
            do {
                var found: Set<String> = []
                for line in try await run(SendChecks.existsScript, env: env).split(whereSeparator: \.isNewline) {
                    guard let index = Int(line), forms.indices.contains(index) else { throw unreadable() }
                    found.insert(forms[index].name)
                }
                state = .done(found)
            } catch {
                state = .unavailable(pickerMessage(for: error))
            }
            update { $0.existing = state }
        }
    }

    /// Leaves a flagged item (and everything under it) out of the Send, or puts it back. The count and size follow.
    public func leaveOut(_ path: String, _ leave: Bool) {
        guard let plan = sendDraft?.plan, sendDraft?.step == .confirm, plan.flagged.contains(where: { $0.path == path }) else { return }
        let next = plan.leavingOut(leave ? plan.leftOut.union([path]) : plan.leftOut.subtracting([path]))
        sendDraft?.plan = next
        sendDraft?.tooLarge = next.tooLarge(limit: sendLimit)
    }
}

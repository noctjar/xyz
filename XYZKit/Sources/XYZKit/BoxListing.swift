import Foundation

/// What the Box list shows on each row, and how it sorts and filters.
extension Box {
    /// The Tier name, or the raw code for a Tier outside the table.
    public var tierText: String? {
        tier.map { Tier.named($0)?.name ?? $0 }
    }

    /// The Tier's hourly price while running, $0/hr while paused, nothing otherwise or for an unknown Tier.
    public var priceText: String? {
        switch phase {
        case .running: tier.flatMap(Tier.named).map { "$\($0.pricePerHour)/hr" }
        case .paused: "$0/hr"
        default: nil
        }
    }

    /// Running for, measured from `bridgeReadyAt`; paused since, from `updatedAt`. Nil when the field is missing.
    public func durationText(now: Date) -> String? {
        switch phase {
        case .running: Self.date(bridgeReadyAt).map { Self.elapsed(now.timeIntervalSince($0)) }
        case .paused: Self.date(updatedAt).map { Self.ago(now.timeIntervalSince($0)) }
        default: nil
        }
    }

    /// The row's second line, such as "4h 12m · Small · 18% CPU · $0.0137/hr".
    /// The detail header leaves out CPU, which its Resources card shows.
    public func detailLine(now: Date, cpu: Bool = true) -> String {
        [forkText, durationText(now: now), tierText, cpu ? cpuPct.map { "\(Int($0.rounded()))% CPU" } : nil, priceText]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    static func date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static func elapsed(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds) / 60)
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h " + String(format: "%02dm", minutes % 60) }
        return "\(minutes / (24 * 60))d \(minutes % (24 * 60) / 60)h"
    }

    static func ago(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds) / 60)
        if minutes < 60 { return "\(minutes)m ago" }
        if minutes < 24 * 60 { return "\(minutes / 60)h ago" }
        return "\(minutes / (24 * 60))d ago"
    }
}

/// The All, Running and Paused chips. Boxes in other Phases appear under All only.
public enum BoxChip: String, CaseIterable, Sendable {
    case all = "All", running = "Running", paused = "Paused"

    public func includes(_ box: Box) -> Bool {
        switch self {
        case .all: true
        case .running: box.phase == .running
        case .paused: box.phase == .paused
        }
    }
}

extension [Box] {
    /// Boxes whose Name or Tier contains `query`, running first, then by Name.
    public func matching(_ query: String) -> [Box] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return filter { box in
            query.isEmpty
                || box.displayName.localizedStandardContains(query)
                || (box.tierText?.localizedStandardContains(query) ?? false)
        }
        .sorted { a, b in
            if (a.phase == .running) != (b.phase == .running) { return a.phase == .running }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }
}

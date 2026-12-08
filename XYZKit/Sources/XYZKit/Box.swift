public struct Box: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    /// Zipbox allows a null Name; `displayName` falls back to the id so a row is never blank.
    public let name: String?
    public let phase: Phase
    public let allowedActions: [Action]?

    public var displayName: String { name ?? id }

    // Read by the Box list (BoxListing.swift). Dates stay ISO 8601 strings so a bad one hides a duration, not the list.
    public private(set) var tier: String? = nil
    public private(set) var cpuPct: Double? = nil
    public private(set) var updatedAt: String? = nil
    public private(set) var bridgeReadyAt: String? = nil

    // Read by the detail screen and the network icon (BoxDetail.swift).
    public private(set) var domain: String? = nil
    public private(set) var machineSize: MachineSize? = nil
    public private(set) var memPct: Double? = nil
    public private(set) var diskPct: Double? = nil
    public private(set) var privateMode: Bool? = nil
    public private(set) var tailscale: Tailscale? = nil

    // Undocumented; read by the Box tile (LocalIcons.swift).
    public private(set) var imageUrl: String? = nil

    // Read by Fork (Fork.swift): the Fork still making this Box, null on every other Box.
    public private(set) var fork: ForkProgress? = nil
}

/// Kept as the raw string so a Phase XYZ does not know still decodes and shows its text.
public struct Phase: RawRepresentable, Decodable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let running = Phase(rawValue: "running")
    public static let paused = Phase(rawValue: "paused")
    public static let gone = Phase(rawValue: "gone")

    public enum Tone: Sendable {
        case running, transit, failed, paused, neutral
    }

    public var tone: Tone {
        switch rawValue {
        case _ where rawValue.hasSuffix("_failed"): .failed
        case "running": .running
        case "starting", "stopping", "resizing", "forking", "deleting": .transit
        case "paused": .paused
        default: .neutral
        }
    }
}

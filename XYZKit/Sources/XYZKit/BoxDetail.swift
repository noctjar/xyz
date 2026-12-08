import Foundation

extension Box {
    public struct MachineSize: Decodable, Equatable, Sendable {
        public let vcpus: Int
        public let memMib: Int
        public let diskGb: Int
    }

    public struct Tailscale: Decodable, Equatable, Sendable {
        /// `joining`, `connected`, `needsApproval`, `needsLogin`, `stopped`, `failed`, or a value XYZ does not know.
        public private(set) var state: String? = nil
    }

    /// How the Box is reachable, shown read-only as the icon after its Name.
    public enum Network: Equatable, Sendable {
        case none, tailnet, privateMode
        case needsAttention(String)

        /// The hover text.
        public var meaning: String {
            switch self {
            case .none: "Public: reachable from the internet"
            case .tailnet: "On your tailnet: reachable from the internet and your tailnet"
            case .privateMode: "Private: reachable only from your tailnet"
            case .needsAttention(let state): "Tailscale needs attention (\(state))."
            }
        }
    }

    public var network: Network {
        let state = tailscale?.state
        if let state, ["needsApproval", "needsLogin", "stopped", "failed"].contains(state) { return .needsAttention(state) }
        if privateMode == true { return .privateMode }
        if state == "connected" { return .tailnet }
        return .none
    }

    /// `https://zipbox.ai/os/{id}/`.
    public var zipOSURL: URL {
        let segment = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? ""
        return URL(string: "https://zipbox.ai/os/\(segment)/")!
    }

    /// `https://{name}.{domain}`; nil when Zipbox gives no Name or domain.
    public var publicURL: URL? {
        guard let name, let domain else { return nil }
        return URL(string: "https://\(name).\(domain)")
    }

    /// `{name}@{domain}`; nil when Zipbox gives no Name or domain.
    public var mailbox: String? {
        guard let name, let domain else { return nil }
        return "\(name)@\(domain)"
    }

    /// `2 vCPU · 4 GB · 80 GB`, or nil when Zipbox gives no size.
    public var sizeText: String? {
        guard let size = machineSize else { return nil }
        return "\(size.vcpus) vCPU · \(Self.gb(Double(size.memMib) / 1024)) GB · \(size.diskGb) GB"
    }

    public var cpuText: String? { cpuPct.map { "\(Int($0.rounded()))%" } }
    public var diskText: String? { diskPct.map { "\(Int($0.rounded()))%" } }

    /// Memory use in GB: `memPct` of `machineSize.memMib`.
    public var memoryText: String? {
        guard let memPct, let size = machineSize else { return nil }
        return "\(Self.gb(memPct / 100 * Double(size.memMib) / 1024)) GB"
    }

    private static func gb(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
    }
}

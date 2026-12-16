import Foundation
import NativeUSB
import SystemConfiguration

public struct ModemPort: Equatable, Sendable {
    public let registryID: UInt64
    public let name: String
}

public enum ModemLinkState: String, Sendable {
    case unknown, inactive, addressing, ready
}

public struct WakeLink: Equatable, Sendable {
    public let port: ModemPort
    public let state: ModemLinkState

    // An absent dynamic-store key is not evidence of a physical link failure.
    static func classify(active: Bool?, hasAddress: Bool) -> ModemLinkState {
        guard let active else { return .unknown }
        if !active { return .inactive }
        return hasAddress ? .ready : .addressing
    }

    public static func read() -> WakeLink? {
        var device = NMDevice()
        var name = [CChar](repeating: 0, count: 64)
        guard nm_devices(&device, 1) == 1,
              nm_ecm_name(device.registry_id, &name, name.count) == 1,
              let store = SCDynamicStoreCreate(nil, "LTEModemCompact.Wake" as CFString, nil, nil) else { return nil }
        let port = ModemPort(registryID: device.registry_id, name: String(cString: name))
        let physical = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(port.name)/Link" as CFString) as? [String: Any]
        let link = NetworkMonitor.link(port.name, store: store)
        return WakeLink(port: port, state: classify(active: physical?["Active"] as? Bool, hasAddress: link.hasAddress))
    }
}

// One attempt per sleep cycle. Only recover a previously usable, continuously
// identified port. A fresh USB enumeration means macOS is already reconnecting.
public struct WakeRecovery: Sendable {
    private let port: ModemPort
    private var inactiveSince: TimeInterval?
    private var finished = false
    public enum Decision: Equatable { case wait, stop, reconnect(ModemPort) }
    public init?(beforeSleep: WakeLink?) {
        guard let beforeSleep, beforeSleep.state == .ready else { return nil }
        port = beforeSleep.port
    }
    public mutating func observe(_ link: WakeLink?, elapsed: TimeInterval, busy: Bool) -> Decision {
        guard !finished, !busy, elapsed <= 35 else { finished = true; return .stop }
        guard let link else { inactiveSince = nil; return .wait }
        guard link.port == port else { finished = true; return .stop }
        // The first sample can be the cached pre-sleep address.
        if link.state == .ready && elapsed >= 6 { finished = true; return .stop }
        guard link.state == .inactive else { inactiveSince = nil; return .wait }
        if inactiveSince == nil { inactiveSince = elapsed }
        guard elapsed >= 12, elapsed - (inactiveSince ?? elapsed) >= 6 else { return .wait }
        finished = true
        return .reconnect(port)
    }
}

// A re-enumerated USB interface may have a new registry ID. ModemEngine
// checks the physical port and device identity again before permitting CFUN.
public struct RestartFallback: Sendable {
    public enum Decision: Equatable { case wait, stop, restart(ModemPort) }
    private var candidate: ModemPort?
    private var since: TimeInterval = 0
    private var finished = false
    public init() {}
    public mutating func observe(_ link: WakeLink?, elapsed: TimeInterval, busy: Bool) -> Decision {
        guard !finished, !busy, elapsed <= 45 else { finished = true; return .stop }
        guard let link else { candidate = nil; return .wait }
        if link.state == .ready || link.state == .addressing { finished = true; return .stop }
        guard link.state == .inactive else { candidate = nil; return .wait }
        if candidate != link.port { candidate = link.port; since = elapsed }
        guard elapsed >= 20, elapsed - since >= 10 else { return .wait }
        finished = true
        return .restart(link.port)
    }
}

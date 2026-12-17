import Foundation

/// One row of the full listening list: one process listening on one port (spec 2026-10-16-imux-port-view-design §3.3).
///
/// A process listening on several ports is split into several rows; multiple fds on the same port (dual-stack, multiple sockets) merge into one row.
public struct PortListEntry: Equatable, Sendable, Identifiable {
    public let port: Int
    public let listener: Listener
    /// Addresses on this port, de-duplicated in order of appearance (`*:3000`, `[::1]:3000`).
    public let addresses: [String]

    public var id: String { "\(port)-\(listener.pid)" }

    public init(port: Int, listener: Listener, addresses: [String]) {
        self.port = port; self.listener = listener; self.addresses = addresses
    }
}

/// Outcome of a full probe. Two fewer branches than the single-port one: "nobody listening" is just an empty list; not seeing other users' processes isn't reported
/// (full netstat gets nothing beyond the set of ports for a pid, where the single-port query would say that sentence).
public enum PortListingOutcome: Equatable, Sendable {
    case listeners([Listener])
    case probeUnavailable(reason: String)
}

public enum PortListing {
    /// The port number in the address text: after the last `:`. `*:3000`, `127.0.0.1:5432`, `[::1]:3000`.
    /// nil if it can't be extracted (`*:*` and the like); that address doesn't go into the list.
    public static func port(of address: String) -> Int? {
        guard let colon = address.lastIndex(of: ":") else { return nil }
        guard let value = Int(address[address.index(after: colon)...]), (1...65535).contains(value) else {
            return nil
        }
        return value
    }

    /// Split rows by (port, pid), ordered by port ascending, and by pid ascending on the same port.
    public static func entries(from listeners: [Listener]) -> [PortListEntry] {
        var rows: [PortListEntry] = []
        for listener in listeners {
            var byPort: [Int: [String]] = [:]
            var order: [Int] = []
            for address in listener.addresses {
                guard let port = port(of: address) else { continue }
                if byPort[port] == nil { order.append(port) }
                if !(byPort[port]?.contains(address) ?? false) { byPort[port, default: []].append(address) }
            }
            for port in order {
                rows.append(PortListEntry(port: port, listener: listener, addresses: byPort[port] ?? []))
            }
        }
        return rows.sorted { ($0.port, $0.listener.pid) < ($1.port, $1.listener.pid) }
    }
}

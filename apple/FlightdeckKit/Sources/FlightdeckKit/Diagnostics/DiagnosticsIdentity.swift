import Foundation
import HabAPI

/// What pass 2's first rule replaces in the app's export (diagnostics.md 8.3, 8.5): this device's
/// home folder, user name and host name, and each hab's label, endpoint user and host, host id and
/// device id, with the projects, sessions (names and titles), rounds and groups the app knows.
@MainActor
public enum DiagnosticsIdentity {
    public static func make(board: Board) -> DiagRedactor.Identity {
        var names: [String] = []
        func add(_ s: String?) {
            guard let s, !s.isEmpty else { return }
            names.append(s)
            // A host name's first label too.
            if let first = s.split(separator: ".").first, first.count < s.count { names.append(String(first)) }
        }
        add(NSUserName())
        add(hostName())
        for h in board.habs {
            add(h.configLabel)
            add(h.state.welcome?.host.id)
            add(h.state.welcome?.deviceId)
            add(h.state.store.host)
            if let e = endpointNames(h.endpoint) {
                add(e.user)
                add(e.host)
            }
            for p in h.state.store.projects.values { add(p.name) }
            for s in h.state.store.sessions.values {
                add(s.name)
                add(s.title)
            }
            for r in h.state.rounds.values { add(r.name) }
            for g in h.state.groups.values { add(g.title) }
        }
        return DiagRedactor.Identity(home: NSHomeDirectory(), names: names)
    }

    /// The user and host of a hab's endpoint as its transport names it: `ssh <host>` (the ssh
    /// carrier) or `ssh <user>@<host>[:port]` (the in-app carrier; an IPv6 host in brackets).
    /// Nil for `local` and any other form.
    static func endpointNames(_ endpoint: String) -> (user: String?, host: String)? {
        guard endpoint.hasPrefix("ssh ") else { return nil }
        var rest = Substring(endpoint.dropFirst(4))
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = rest[rest.index(after: at)...]
        }
        var host = String(rest)
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if let colon = host.lastIndex(of: ":"), host[host.index(after: colon)...].allSatisfy(\.isNumber),
                  !host[..<colon].contains(":") {
            // A port only after a host with no other colon: a bare IPv6 address keeps its last group.
            host = String(host[..<colon])
        }
        return host.isEmpty ? nil : (user, host)
    }

    static func hostName() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, buf.count) == 0 else { return "" }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

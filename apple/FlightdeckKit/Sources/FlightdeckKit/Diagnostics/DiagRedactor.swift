import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Pass 2 of the diagnostics bundle (diagnostics.md 8.3), as the app's export runs it (8.5). It
/// follows `internal/diagbundle/redact.go` rule for rule and in the same order, so a string reads
/// the same in a hab's bundle and in the app's export. Pass 1, by key, has no app side: `AppLog`
/// drops every private value before a line reaches `app.log` or the export (4.10).
///
/// A string is scanned as UTF-16 code units. Every rule tests ASCII only, and an ASCII character
/// is one unit, so the scan matches the Go code's scan of bytes.
public final class DiagRedactor: Sendable {
    /// The rules the manifest counts, in the order it prints them (the Go code's `Rules`). The app
    /// has no pass 1, so `name` and `path` stay at zero; they are listed so the manifests match.
    public static let rules = ["name", "path", "known-name", "private-ipv4", "cgnat-ipv4", "tailnet-ipv6",
                               "tailnet-name", "lan-name", "home-path", "ip", "git-remote", "email", "url", "pem",
                               "ssh-key", "fingerprint", "op-ref", "secret", "blob"]

    /// What the first rule knows of this device (8.3).
    public struct Identity: Sendable {
        /// This user's home folder: written as `~`.
        public var home: String
        /// Replaced by their token wherever they stand as a word, in any case: this device's host
        /// and user name, each hab's label, host, host id and device id, the projects and sessions
        /// the app knows.
        public var names: [String]

        public init(home: String = "", names: [String] = []) {
            self.home = home
            self.names = names
        }
    }

    /// The shortest name the first rule replaces: a shorter one would hit common words.
    public static let minName = 3

    private let salt: SymmetricKey
    private let home: [UInt16]
    /// The lower-case names, longest first, by their first unit.
    private let names: [UInt16: [[UInt16]]]
    private let counts = Mutex<[String: Int]>([:])

    /// A redactor with a new random salt, so a name gives one token within an export and another
    /// in the next.
    public convenience init(_ id: Identity) {
        self.init(id, salt: SymmetricKey(size: .bits256))
    }

    init(_ id: Identity, salt: SymmetricKey) {
        self.salt = salt
        var h = id.home
        while h.count > 1, h.hasSuffix("/") { h.removeLast() }
        home = Array(h.utf16)
        var seen = Set<String>()
        var byFirst: [UInt16: [[UInt16]]] = [:]
        for raw in id.names {
            let n = Self.asciiLower(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            guard n.utf16.count >= Self.minName, !seen.contains(n), n.utf16.contains(where: Self.isLetter),
                  !Self.reserved.contains(n) else { continue }
            seen.insert(n)
            let u = Array(n.utf16)
            byFirst[u[0], default: []].append(u)
        }
        for k in byFirst.keys { byFirst[k]?.sort { $0.count > $1.count } }
        names = byFirst
    }

    /// Words of a bundle's own fields that no name replaces (the Go code's `reservedWords`), and
    /// the app's own: its name, its log keys and levels, its log categories. A project named
    /// `flightdeck` must not turn the bundle id in every payload into a token.
    static let reserved: Set<String> = [
        "claude", "codex", "opencode", "hab", "holder", "gff", "gff-hab", "gff-hab-holder",
        "hook", "capcom", "engine", "app", "cli", "script", "debug", "info", "warn", "error", "legacy", "modhost",
        "trust", "speech", "peers", "rounds", "groups", "fixture", "session", "pane", "method", "kind", "trace",
        "harness", "event", "client", "client_id", "host", "label", "device", "was", "project", "branch", "title",
        "group", "path", "err", "text", "count", "dur", "epoch", "comp", "proc", "msg", "suppressed",
        "lvl", "cat", "notice", "fault", "flightdeck", "diagnostics", "metrickit",
        "actions", "activity", "approvals", "capcom-cards", "chat-scroll", "config", "console", "device-context",
        "conn", "lifecycle", "push", "rpc", "ssh", "terminal", "usage", "voice",
    ]

    /// The replacements per rule so far, every rule included.
    public var replacements: [String: Int] {
        counts.withLock { c in Dictionary(uniqueKeysWithValues: Self.rules.map { ($0, c[$0] ?? 0) }) }
    }

    func count(_ rule: String, _ n: Int = 1) {
        guard n > 0 else { return }
        counts.withLock { $0[rule, default: 0] += n }
    }

    /// A name's stand-in: `n:` and 8 hex digits of HMAC-SHA256 over the lower-case value.
    func token(_ v: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(Self.asciiLower(v).utf8), using: salt)
        return "n:" + mac.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: JSON

    /// Pass 2 on every string in a decoded JSON value, keys included. A key that names a secret
    /// (`secretKey`) loses its whole value, of any type, to `<secret>`, as the Go code's `Line`
    /// does: pass 2 alone sees the value without its key.
    public func json(_ v: Any) -> Any {
        switch v {
        case let s as String:
            return scrub(s)
        case let a as [Any]:
            return a.map { json($0) }
        case let d as [String: Any]:
            var out: [String: Any] = [:]
            for (k, e) in d {
                if Self.matches(R.secretAttr, k) {
                    out[scrub(k)] = "<secret>"
                    count("secret")
                    continue
                }
                out[scrub(k)] = json(e)
            }
            return out
        default:
            return v
        }
    }

    // MARK: Pass 2

    /// Pass 2 on one string: control sequences out, then each rule in order.
    public func scrub(_ input: String) -> String {
        var s = Self.clean(input)
        if s.isEmpty { return s }
        s = knownNames(s)
        s = ipv4(s)
        s = ipv6(s)
        s = replace(s, "tailnet-name", R.tailnetName) { _, _ in "<host>" }
        s = homePaths(s)
        // Git remotes before URLs and email: git@host:owner/repo would otherwise read as an address.
        s = gitRemotes(s)
        // URLs before email: user info such as user:pw@host would otherwise read as an address.
        s = urls(s)
        s = replace(s, "email", R.email) { _, _ in "<email>" }
        // LAN names after email, so user@nas.lan loses its user name too.
        s = lanNames(s)
        s = replace(s, "pem", R.pem) { _, _ in "<key>" }
        s = replace(s, "ssh-key", R.sshKey) { _, _ in "<key>" }
        s = replace(s, "fingerprint", R.fingerprint) { _, _ in "<key>" }
        s = replace(s, "op-ref", R.opRef) { _, _ in "<secret>" }
        s = secrets(s)
        return blobs(s)
    }

    /// The compiled patterns, as the Go code writes them.
    enum R {
        static func re(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
            // The patterns are constants; a bad one is a programming error the tests catch.
            try! NSRegularExpression(pattern: p, options: o)
        }

        static let tailnetName = re(#"\b(?:[a-z0-9-]+\.)+ts\.net\b"#, .caseInsensitive)
        static let email = re(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}"#)
        static let pem = re(#"-----BEGIN [A-Z0-9 ]+-----.*?(?:-----END [A-Z0-9 ]+-----|$)"#, .dotMatchesLineSeparators)
        static let sshKey = re(#"\b(?:ssh|ecdsa|sk-ssh|sk-ecdsa)-[A-Za-z0-9@.-]+\s+AAAA[A-Za-z0-9+/]+={0,3}"#)
        static let fingerprint = re(#"SHA256:[A-Za-z0-9+/]{20,}={0,2}"#)
        static let opRef = re(#"op://[^/\n"'<>]+/[^/\n"'<>]+/[^\s"'<>]+|op://[^\s"'<>]+"#)
        static let url = re(#"\b([a-zA-Z][a-zA-Z0-9+.-]*://)([^\s/?#@"'<>]*@)?([^\s?#"'<>]*)(\?[^\s#"'<>]*)?(#[^\s"'<>]*)?"#)
        static let bearer = re(#"\b(bearer\s+)([A-Za-z0-9._~+/=-]+)"#, .caseInsensitive)
        static let secretKey = re(#"(token|key|secret|password|passwd|authorization)[A-Za-z0-9_-]*(?:\\?["'])?\s*(?:[:=]|%3[ad])\s*"#, .caseInsensitive)
        static let secretFlag = re(#"(?:^|[\s"'=])--?[a-z0-9_-]*(?:token|secret|password|passwd|key)[a-z0-9_-]*[ \t]+"#, .caseInsensitive)
        static let scheme = re(#"^(?:basic|bearer|token|digest)\s+"#, .caseInsensitive)
        static let home = re(#"/(?:Users|home|var/home)/[A-Za-z0-9._-]+(?:/[^\s"'<>,;]*)?|/root(?:/[^\s"'<>,;]*)?|(?:/private)?/var/folders/[^/\s"'<>,;]+/[^/\s"'<>,;]+(?:/[^\s"'<>,;]*)?"#)
        static let ipv4 = re(#"[0-9]{1,3}(?:\.[0-9]{1,3}){3}"#)
        static let ipv6 = re(#"[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?:%[0-9A-Za-z]+)?"#)
        static let blob = re(#"[A-Za-z0-9+_=-]{32,}|[A-Za-z0-9+/]{40,}={0,2}"#)
        static let uuid = re(#"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#)
        static let lanName = re(#"\b(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:home\.arpa|localdomain|local|lan|home|internal)\b"#, .caseInsensitive)
        static let gitSCP = re(#"\b([A-Za-z0-9._-]+@[A-Za-z0-9.-]+:)(n:[0-9a-f]{8}|[A-Za-z0-9._~-]+)/(n:[0-9a-f]{8}|[A-Za-z0-9._~-]+)"#)
        static let gitURL = re(#"\b((ssh|git|git\+ssh|https?)://(?:[^\s/?#@"'<>]*@)?([A-Za-z0-9.-]+)(?::[0-9]+)?/)(n:[0-9a-f]{8}|[A-Za-z0-9._~-]+)/(n:[0-9a-f]{8}|[A-Za-z0-9._~-]+)"#)
        /// A key that names a secret: the word alone or as the key's last part, such as
        /// `token`, `api_key` or `session-password` (the Go code's `secretAttrRE`).
        static let secretAttr = re(#"^(?:.*[_.-])?(?:token|secret|password|passwd|authorization|api_?key|private_?key)$"#, .caseInsensitive)
        static let placeholder = re(#"^<(?:secret|ip|host|email|key|blob|path|value)>"#)
    }

    /// The public git forges whose https URLs name an owner and a repository first.
    static let forgeHosts: Set<String> = ["github.com", "gitlab.com", "bitbucket.org", "codeberg.org", "git.sr.ht"]

    private static func full(_ s: String) -> NSRange { NSRange(location: 0, length: (s as NSString).length) }

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: full(s)) != nil
    }

    /// Each match of re becomes f(match), counted under rule.
    private func replace(_ s: String, _ rule: String, _ re: NSRegularExpression,
                         _ f: (NSTextCheckingResult, NSString) -> String?) -> String {
        let ns = s as NSString
        let ms = re.matches(in: s, range: Self.full(s))
        if ms.isEmpty { return s }
        var out = ""
        var last = 0
        var n = 0
        for m in ms {
            guard let with = f(m, ns) else { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += with
            last = m.range.location + m.range.length
            n += 1
        }
        if n == 0 { return s }
        out += ns.substring(from: last)
        count(rule, n)
        return out
    }

    /// Each match of re that f takes: f gets the string's units and the match's bounds, and
    /// returns the rule and the replacement, or nil to keep the match.
    private func each(_ s: String, _ re: NSRegularExpression,
                      _ f: ([UInt16], Int, Int) -> (rule: String, with: String)?) -> String {
        let ms = re.matches(in: s, range: Self.full(s))
        if ms.isEmpty { return s }
        let u = Array(s.utf16)
        var out: [UInt16] = []
        var last = 0
        for m in ms {
            guard let r = f(u, m.range.location, m.range.location + m.range.length) else { continue }
            out += u[last..<m.range.location]
            out += Array(r.with.utf16)
            last = m.range.location + m.range.length
            count(r.rule)
        }
        if last == 0 { return s }
        out += u[last...]
        return String(decoding: out, as: UTF16.self)
    }

    /// Each name of the Identity where it stands as a word; the home folder becomes `~`.
    private func knownNames(_ s: String) -> String {
        let u = Array(s.utf16)
        let low = u.map(Self.lowerUnit)
        var out: [UInt16] = []
        var last = 0
        var n = 0
        var i = 0
        func startsWith(_ p: [UInt16], at i: Int) -> Bool {
            i + p.count <= low.count && Array(low[i..<(i + p.count)]) == p
        }
        func wordEnd(_ j: Int) -> Bool { j == u.count || !Self.isAlnum(u[j]) }
        let lowHome = home.map(Self.lowerUnit)
        while i < u.count {
            if i > 0, Self.isAlnum(u[i - 1]) { i += 1; continue }
            if !lowHome.isEmpty, startsWith(lowHome, at: i), wordEnd(i + lowHome.count) {
                out += u[last..<i]
                out.append(UInt16(UInt8(ascii: "~")))
                i += lowHome.count
                last = i
                n += 1
                continue
            }
            var hit = false
            for name in names[low[i]] ?? [] where startsWith(name, at: i) && wordEnd(i + name.count) {
                out += u[last..<i]
                out += Array(token(String(decoding: name, as: UTF16.self)).utf16)
                i += name.count
                last = i
                n += 1
                hit = true
                break
            }
            if !hit { i += 1 }
        }
        if n == 0 { return s }
        out += u[last...]
        count("known-name", n)
        return String(decoding: out, as: UTF16.self)
    }

    /// Dotted quads: the private and CGNAT ranges under their rules, every other address under ip.
    private func ipv4(_ s: String) -> String {
        each(s, R.ipv4) { u, i, j in
            if i > 0, Self.isDigit(u[i - 1]) || u[i - 1] == Self.dot { return nil }
            if j < u.count, Self.isDigit(u[j]) || u[j] == Self.dot && j + 1 < u.count && Self.isDigit(u[j + 1]) { return nil }
            // Four numbers of 0 to 255, any of them padded with zeros.
            let parts = String(decoding: u[i..<j], as: UTF16.self).split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4, parts.allSatisfy({ $0 <= 255 }) else { return nil }
            let (a, b) = (parts[0], parts[1])
            if a == 10 || a == 172 && (16...31).contains(b) || a == 192 && b == 168 { return ("private-ipv4", "<ip>") }
            if a == 100 && (64...127).contains(b) { return ("cgnat-ipv4", "<ip>") }
            return ("ip", "<ip>")
        }
    }

    /// IPv6 addresses: the tailnet range under its rule, every other under ip.
    private func ipv6(_ s: String) -> String {
        each(s, R.ipv6) { u, i, jIn in
            var j = jIn
            if i > 0, Self.isHex(u[i - 1]) || u[i - 1] == Self.colon || u[i - 1] == Self.dot { return nil }
            var m = String(decoding: u[i..<j], as: UTF16.self)
            var tail = ""
            var a = Self.parseIPv6(m)
            if a == nil, m.hasSuffix(":") {
                // "%s: %w" after an address: the match took the colon that follows it.
                m.removeLast()
                tail = ":"
                j -= 1
                a = Self.parseIPv6(m)
            }
            // A colon after the address ends it unless a hex digit follows.
            if j < u.count, Self.isAlnum(u[j]) || u[j] == Self.colon && j + 1 < u.count && Self.isHex(u[j + 1]) { return nil }
            guard let addr = a, m.contains(where: { $0 != ":" }) else { return nil }
            let tailnet: [UInt8] = [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
            if Array(addr.prefix(6)) == tailnet { return ("tailnet-ipv6", "<ip>" + tail) }
            return ("ip", "<ip>" + tail)
        }
    }

    /// The 16 bytes of an IPv6 address, with an optional zone; nil when it is not one.
    static func parseIPv6(_ s: String) -> [UInt8]? {
        let bare = s.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? s
        guard !bare.isEmpty, !bare.contains(".") else { return nil }
        var a = in6_addr()
        guard inet_pton(AF_INET6, bare, &a) == 1 else { return nil }
        return withUnsafeBytes(of: a) { Array($0) }
    }

    /// Another user's home folder and the path under it, where it starts a path.
    private func homePaths(_ s: String) -> String {
        each(s, R.home) { u, i, j in
            if i > 0, Self.isAlnum(u[i - 1]) || [".", "_", "-", "/"].map(Self.unit).contains(u[i - 1]) { return nil }
            let root = Array("/root".utf16)
            let k = i + root.count
            if k <= u.count, Array(u[i..<k]) == root, k < u.count, u[k] != Self.unit("/"),
               Self.isAlnum(u[k]) || [".", "_", "-"].map(Self.unit).contains(u[k]) {
                return nil // /rootfs, not /root
            }
            return ("home-path", "~/<path>")
        }
    }

    /// A URL's user info, query and fragment go.
    private func urls(_ s: String) -> String {
        replace(s, "url", R.url) { m, ns in
            func g(_ k: Int) -> String { m.range(at: k).location == NSNotFound ? "" : ns.substring(with: m.range(at: k)) }
            if g(2).isEmpty, g(4).isEmpty, g(5).isEmpty { return nil }
            return g(1) + g(3)
        }
    }

    /// A host name under a suffix only a local network resolves; a file name stays.
    private func lanNames(_ s: String) -> String {
        each(s, R.lanName) { u, i, j in
            if i > 0, u[i - 1] == Self.dot { return nil }
            if j + 1 < u.count, u[j] == Self.dot, Self.isAlnum(u[j + 1]) { return nil }
            return ("lan-name", "<host>")
        }
    }

    /// The owner and repository of a git remote become their tokens.
    private func gitRemotes(_ s: String) -> String {
        func part(_ v: String) -> String {
            if v.hasPrefix("n:") { return v }
            if v.hasSuffix(".git"), v.count > 4 { return token(String(v.dropLast(4))) + ".git" }
            return token(v)
        }
        var n = 0
        func run(_ s: String, _ re: NSRegularExpression, _ f: (NSTextCheckingResult, NSString) -> String?) -> String {
            let ns = s as NSString
            var out = ""
            var last = 0
            for m in re.matches(in: s, range: Self.full(s)) {
                guard let with = f(m, ns) else { continue }
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + with
                last = m.range.location + m.range.length
                n += 1
            }
            return last == 0 ? s : out + ns.substring(from: last)
        }
        var out = run(s, R.gitSCP) { m, ns in
            ns.substring(with: m.range(at: 1)) + part(ns.substring(with: m.range(at: 2))) + "/" + part(ns.substring(with: m.range(at: 3)))
        }
        out = run(out, R.gitURL) { m, ns in
            let scheme = ns.substring(with: m.range(at: 2)).lowercased()
            let host = ns.substring(with: m.range(at: 3)).lowercased()
            let repo = ns.substring(with: m.range(at: 5))
            if scheme == "http" || scheme == "https", !Self.forgeHosts.contains(host), !repo.hasSuffix(".git") { return nil }
            return ns.substring(with: m.range(at: 1)) + part(ns.substring(with: m.range(at: 4))) + "/" + part(repo)
        }
        count("git-remote", n)
        return out
    }

    /// The value after a bearer, after a secret's key and a separator, and after a flag that names
    /// a secret.
    private func secrets(_ input: String) -> String {
        var n = 0
        var s = input
        do {
            let ns = s as NSString
            var out = ""
            var last = 0
            for m in R.bearer.matches(in: s, range: Self.full(s)) {
                let v = ns.substring(with: m.range(at: 2))
                if Self.matches(R.placeholder, v) { continue }
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                out += ns.substring(with: m.range(at: 1)) + "<secret>"
                last = m.range.location + m.range.length
                n += 1
            }
            if last > 0 { s = out + ns.substring(from: last) }
        }
        for (re, flag) in [(R.secretKey, false), (R.secretFlag, true)] {
            let u = Array(s.utf16)
            let ns = s as NSString
            var out: [UInt16] = []
            var last = 0
            var pos = 0
            while pos < u.count {
                // The search starts at pos as at the string's start, as the Go code's s[pos:].
                guard let m = re.firstMatch(in: s, range: NSRange(location: pos, length: ns.length - pos)) else { break }
                let k = m.range.location + m.range.length
                guard let (v0, v1) = Self.secretValue(u, k, flag: flag) else {
                    pos = max(k, pos + 1)
                    continue
                }
                out += u[last..<v0]
                out += Array("<secret>".utf16)
                last = v1
                pos = v1
                n += 1
            }
            if last > 0 {
                out += u[last...]
                s = String(decoding: out, as: UTF16.self)
            }
        }
        count("secret", n)
        return s
    }

    /// The quotes a secret's value may stand in, longest first.
    static let secretQuotes: [[UInt16]] = [#"\""#, #"\'"#, "%22", "\"", "'"].map { Array($0.utf16) }

    /// The value that starts at k: within its quotes, else after an authorization scheme, up to
    /// white space, a quote, a backslash or `,;&`. nil for no value, or one a rule already wrote.
    static func secretValue(_ u: [UInt16], _ kIn: Int, flag: Bool) -> (Int, Int)? {
        var k = kIn
        func has(_ p: [UInt16], at i: Int) -> Bool { i + p.count <= u.count && Array(u[i..<(i + p.count)]) == p }
        func isPlaceholder(_ a: Int, _ b: Int) -> Bool {
            matches(R.placeholder, String(decoding: u[a..<b], as: UTF16.self))
        }
        if !flag {
            for q in secretQuotes where has(q, at: k) {
                let v0 = k + q.count
                var v1 = u.count
                var i = v0
                while i < u.count {
                    if has(q, at: i), q.count > 1 || u[i - 1] != unit("\\") {
                        v1 = i
                        break
                    }
                    i += 1
                }
                return v1 > v0 && !isPlaceholder(v0, v1) ? (v0, v1) : nil
            }
            let rest = String(decoding: u[k...], as: UTF16.self)
            if let m = R.scheme.firstMatch(in: rest, range: full(rest)) { k += m.range.length }
        }
        var v1 = k
        let stops = Set(" \t\r\n\"',;&\\".utf16)
        while v1 < u.count, !stops.contains(u[v1]) { v1 += 1 }
        if v1 == k || flag && u[k] == unit("-") || isPlaceholder(k, v1) { return nil }
        return (k, v1)
    }

    /// Runs of 32 or more base64, base64url or hex characters that hold a letter and a digit. A
    /// UUID is kept: it is an id Flightdeck minted.
    private func blobs(_ s: String) -> String {
        each(s, R.blob) { u, i, j in
            let m = Array(u[i..<j])
            let ms = String(decoding: m, as: UTF16.self)
            if Self.matches(R.uuid, ms) || !m.contains(where: Self.isLetter) || !m.contains(where: Self.isDigit) { return nil }
            let upper = m.contains { $0 >= 65 && $0 <= 90 }
            let lower = m.contains { $0 >= 97 && $0 <= 122 }
            if m.contains(Self.unit("/")), !(upper && lower) { return nil } // a path, not base64
            return ("blob", "<blob>")
        }
    }

    // MARK: Characters

    static func unit(_ c: Character) -> UInt16 { c.utf16.first! }
    static let dot = unit(".")
    static let colon = unit(":")

    static func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
    static func isLetter(_ c: UInt16) -> Bool { c >= 65 && c <= 90 || c >= 97 && c <= 122 }
    static func isAlnum(_ c: UInt16) -> Bool { isDigit(c) || isLetter(c) }
    static func isHex(_ c: UInt16) -> Bool { isDigit(c) || c >= 65 && c <= 70 || c >= 97 && c <= 102 }
    static func lowerUnit(_ c: UInt16) -> UInt16 { c >= 65 && c <= 90 ? c + 32 : c }
    static func asciiLower(_ s: String) -> String { String(decoding: s.utf16.map(lowerUnit), as: UTF16.self) }

    static func isControl(_ c: UInt16) -> Bool { c < 0x20 && c != 0x09 && c != 0x0a || c == 0x7f }

    /// Removes terminal control sequences and the C0 controls and DEL, keeping tab and newline.
    /// Where a removed run stood between two letters or digits, a space takes its place.
    static func clean(_ s: String) -> String {
        let u = Array(s.utf16)
        guard u.contains(where: isControl) else { return s }
        var out: [UInt16] = []
        var cut = false
        var i = 0
        while i < u.count {
            let c = u[i]
            if c == 0x1b {
                i = skipEscape(u, i)
                cut = true
                continue
            }
            if isControl(c) {
                i += 1
                cut = true
                continue
            }
            if cut, let p = out.last, isAlnum(p), isAlnum(c) { out.append(0x20) }
            cut = false
            out.append(c)
            i += 1
        }
        return String(decoding: out, as: UTF16.self)
    }

    /// The index after the escape sequence that starts at u[i], an ESC.
    static func skipEscape(_ u: [UInt16], _ start: Int) -> Int {
        var i = start + 1
        if i >= u.count { return i }
        switch u[i] {
        case unit("["):
            i += 1
            while i < u.count {
                if u[i] >= 0x40, u[i] <= 0x7e { return i + 1 }
                if u[i] < 0x20 || u[i] > 0x7e { return i }
                i += 1
            }
            return i
        case unit("]"), unit("P"), unit("X"), unit("^"), unit("_"):
            i += 1
            while i < u.count {
                if u[i] == 0x07 { return i + 1 }
                if u[i] == 0x1b, i + 1 < u.count, u[i + 1] == unit("\\") { return i + 2 }
                i += 1
            }
            return i
        default:
            while i < u.count, u[i] >= 0x20, u[i] <= 0x2f { i += 1 }
            if i < u.count { i += 1 }
            return i
        }
    }
}

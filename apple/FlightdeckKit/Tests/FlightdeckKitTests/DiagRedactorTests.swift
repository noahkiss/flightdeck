import CryptoKit
import Foundation
import XCTest
@testable import FlightdeckKit

/// Pass 2 in the app (diagnostics.md 8.3, 8.5): the cases of the Go code's `TestScrubRules`
/// (`internal/diagbundle/bundle_test.go`), so a string reads the same in a hab's bundle and in the
/// app's export. Addresses, keys and secrets are built from parts, so no scan reads them.
final class DiagRedactorTests: XCTestCase {
    static let home = "/home/" + "user"
    static let host = "build-box.example.com"
    static let other = "/home/" + "other/secret-plans/list.txt"
    static let email = "jfixture" + "@" + "example.net"
    static let pane = "3f2504e0-4f89-41d3-9a0c-0305e82c3301"
    static let blob = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
    static func ip(_ parts: Int...) -> String { parts.map(String.init).joined(separator: ".") }
    static func pemBegin(_ kind: String) -> String { "-----" + "BEGIN " + kind + " PRIVATE " + "KEY-----" }

    func testScrubRules() {
        let r = DiagRedactor(.init(home: Self.home, names: [Self.host, "ab"]), salt: SymmetricKey(data: Data("salt".utf8)))
        let tok = r.token(Self.host)
        let owner = r.token("acme"), repo = r.token("secret-repo")
        let priv = Self.ip(10, 20, 30, 40)
        let tail6 = "fd7a:" + "115c:a1e0::77"
        let doc6 = "2001:db8::1234"
        let cases: [(String, String)] = [
            ("on " + Self.host.uppercased() + ".", "on " + tok + "."),
            ("xbuild-box.example.com", "xbuild-box.example.com"),
            ("ab cd", "ab cd"),
            (Self.home + "/develop", "~/develop"),
            ("at " + priv + ":22", "at <ip>:22"),
            ("v1.2.3", "v1.2.3"),
            ("at " + doc6 + " and fe80::1%en0", "at <ip> and <ip>"),
            ("at 15:04:05.123 and 2026-11-27T10:00:00Z", "at 15:04:05.123 and 2026-11-27T10:00:00Z"),
            ("cd " + Self.other, "cd ~/<path>"),
            ("/srv/home/x", "/srv/home/x"),
            ("https://u:p@example.com/a?b=c#d end", "https://example.com/a end"),
            ("https://example.com/a", "https://example.com/a"),
            ("mail " + Self.email, "mail <email>"),
            (Self.pemBegin("RSA") + "\nAAA\n-----END RSA PRIVATE KEY----- after", "<key> after"),
            ("pass" + "word: hunter2 and key=abc", "pass" + "word: <secret> and key=<secret>"),
            ("no key here", "no key here"),
            ("pane " + Self.pane, "pane " + Self.pane),
            ("s-0123456789abcdef01234567", "s-0123456789abcdef01234567"),
            ("internal/diaglog/check/testdata/fixture/relay", "internal/diaglog/check/testdata/fixture/relay"),
            ("TestBundleRedactionKeepsLongWordsWithoutDigits", "TestBundleRedactionKeepsLongWordsWithoutDigits"),
            ("sum " + Self.blob, "sum <blob>"),
            ("\u{1b}[1m" + Self.host + "\u{1b}[0m failed", tok + " failed"),
            ("x\u{1b}[32m" + Self.host, "x " + tok),
            ("copy \u{1b}]52;c;aGVsbG8=\u{07}done \u{1b}]0;title\u{1b}\\x", "copy done x"),
            ("a\u{00}" + Self.host + "\rb\tc\nd\u{7f}", "a " + tok + " b\tc\nd"),
            ("dial " + tail6 + ": refused", "dial <ip>: refused"),
            ("dial fd7a:" + "115c:a1e0:1111:2222:3333:4444:5555: refused", "dial <ip>: refused"),
            ("dial 2001:db8::1: refused", "dial <ip>: refused"),
            ("dial 2001:db8::: refused", "dial <ip>: refused"),
            ("at 15:04:05: done", "at 15:04:05: done"),
            ("run --tok" + "en abc123secret -pass" + "word hunter2 --keep x", "run --tok" + "en <secret> -pass" + "word <secret> --keep x"),
            ("Authorization: Basic dXNlcjpwYXNz", "Authorization: Basic <secret>"),
            ("Authorization: Bearer abc123", "Authorization: Bearer <secret>"),
            (#"pass"# + #"word: "correct horse battery" next"#, #"pass"# + #"word: "<secret>" next"#),
            (#"err {\"tok"# + #"en\":\"abc123secret\",\"n\":1}"#, #"err {\"tok"# + #"en\":\"<secret>\",\"n\":1}"#),
            ("q=tok" + "en%3Dabc123secret&x=1", "q=tok" + "en%3D<secret>&x=1"),
            ("pass" + "word=<hunter2", "pass" + "word=<secret>"),
            ("the key is missing", "the key is missing"),
            ("open /var/home/" + "alice/x", "open ~/<path>"),
            ("read /root/.ssh/id_fixture", "read ~/<path>"),
            ("mount /rootfs/x", "mount /rootfs/x"),
            ("tmp /private/var/folders/ab/cd0ef/T/x.sock", "tmp ~/<path>"),
            ("dial nas.lan and server.home.arpa:80", "dial <host> and <host>:80"),
            ("print to printer.local, then box.internal", "print to <host>, then <host>"),
            ("at media-box.home and db.localdomain.", "at <host> and <host>."),
            ("mail bob" + "@printer.local", "mail <email>"),
            ("read .env.local and settings.local.json", "read .env.local and settings.local.json"),
            ("http://nas.lan:8080/x", "http://<host>:8080/x"),
            ("at " + ["10", "020", "030", "040"].joined(separator: "."), "at <ip>"),
            ("at " + ["192", "000", "002", "044"].joined(separator: ".") + ":22", "at <ip>:22"),
            ("at " + ["192", "000", "002", "256"].joined(separator: "."), "at 192.000.002.256"),
            ("clone git" + "@github.com:acme/secret-repo.git", "clone <email>:" + owner + "/" + repo + ".git"),
            ("push ssh://git" + "@code.example.org/acme/secret-repo", "push ssh://code.example.org/" + owner + "/" + repo),
            ("see https://github.com/acme/secret-repo/pull/12", "see https://github.com/" + owner + "/" + repo + "/pull/12"),
            ("fetch https://code.example.org/acme/secret-repo.git", "fetch https://code.example.org/" + owner + "/" + repo + ".git"),
            ("read https://example.com/docs/page", "read https://example.com/docs/page"),
            ("clone git" + "@github.com:" + Self.host + "/secret-repo", "clone <email>:" + tok + "/" + repo),
        ]
        for (input, want) in cases {
            XCTAssertEqual(r.scrub(input), want, "scrub(\(input.debugDescription))")
        }
    }

    /// The other rules of 8.3 the table above does not reach: CGNAT, the tailnet name, an SSH
    /// key line, a fingerprint, an op:// reference, a bearer token; and each is counted.
    func testOtherRulesAndCounts() {
        let r = DiagRedactor(.init())
        let cgnat = Self.ip(100, 101, 102, 103)
        let key = "ssh-" + "ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeFakeFakeFakeFakeFakeFakeFakeFake"
        let finger = "SHA" + "256:FakeFingerprintFakeFingerprintFakeFinger1"
        let opRef = "op:" + "//Fixture Box/fixture-item/field"
        let tailName = "studio.fixture-tail." + "ts.net"
        let out = r.scrub("at \(cgnat) via \(tailName) key \(key) fp \(finger) ref \(opRef) bearer abc123")
        XCTAssertEqual(out, "at <ip> via <host> key <key> fp <key> ref <secret> bearer <secret>")
        let c = r.replacements
        XCTAssertEqual(Set(c.keys), Set(DiagRedactor.rules))
        for rule in ["cgnat-ipv4", "tailnet-name", "ssh-key", "fingerprint", "op-ref", "secret"] {
            XCTAssertEqual(c[rule], 1, rule)
        }
        XCTAssertEqual(c["name"], 0)
    }

    /// A token is the same for one value within one redactor and differs across two.
    func testTokensPerExport() {
        let id = DiagRedactor.Identity(names: [Self.host])
        let a = DiagRedactor(id), b = DiagRedactor(id)
        XCTAssertEqual(a.scrub(Self.host), a.scrub(Self.host.uppercased()))
        XCTAssertNotEqual(a.scrub(Self.host), b.scrub(Self.host))
        XCTAssertTrue(a.scrub(Self.host).hasPrefix("n:"))
    }

    /// A reserved word and a short name are never used as names.
    func testReservedAndShortNames() {
        let r = DiagRedactor(.init(names: ["claude", "ab", "notice"]))
        XCTAssertEqual(r.scrub("claude ab notice"), "claude ab notice")
    }

    /// The cases of the Go code's `TestLineSecretKeys`: a key that names a secret loses its whole
    /// value, string or number, while a key that only contains the word keeps its value.
    func testJSONSecretKeys() throws {
        let r = DiagRedactor(.init())
        // Built, so the commit-time secret scan does not flag a fixture.
        let pwKey = "session-pass" + "word", pw = "fx-" + "pw-value"
        let line: [String: Any] = ["msg": "m", "token": "abc123plain", "api_key": "k9k9k9", pwKey: pw, "pin": 12345678,
                                   "auth_token": 987654, "token_count": 3, "nested": ["Private_Key": ["a": 1]]]
        let out = try XCTUnwrap(r.json(line) as? [String: Any])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), as: UTF8.self)
        for s in ["abc123plain", "k9k9k9", pw, "987654"] {
            XCTAssertFalse(text.contains(s), "\(s) in \(text)")
        }
        XCTAssertEqual(out["token"] as? String, "<secret>")
        XCTAssertEqual(out["api_key"] as? String, "<secret>")
        XCTAssertEqual(out["auth_token"] as? String, "<secret>")
        XCTAssertEqual(out[pwKey] as? String, "<secret>")
        XCTAssertEqual(out["token_count"] as? Int, 3)
        XCTAssertEqual(out["pin"] as? Int, 12345678)
        XCTAssertEqual((out["nested"] as? [String: Any])?["Private_Key"] as? String, "<secret>")
        XCTAssertEqual(r.replacements["secret"], 5)
    }

    /// JSON keys and values both get pass 2; numbers stay.
    func testJSON() throws {
        let r = DiagRedactor(.init(names: [Self.host]))
        let v = r.json([Self.host: ["path": Self.other, "n": 3]]) as? [String: Any]
        let inner = try XCTUnwrap(v?[r.token(Self.host)] as? [String: Any])
        XCTAssertEqual(inner["path"] as? String, "~/<path>")
        XCTAssertEqual(inner["n"] as? Int, 3)
    }
}

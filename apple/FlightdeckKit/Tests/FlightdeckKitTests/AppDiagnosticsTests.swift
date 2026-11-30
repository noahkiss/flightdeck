import Foundation
import XCTest
@testable import FlightdeckKit

/// The app's diagnostics (diagnostics.md 6.4, 8.5, test 14): MetricKit payloads kept within
/// their cap, and an export that holds `app.log` and the payloads, redacted. MetricKit itself
/// cannot be made to deliver in a test, so payload JSON goes to the store directly, as
/// `MetricKitCapture` hands it on. The payloads are written by hand, never a real one.
final class AppDiagnosticsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-diag-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A crash payload in MetricKit's JSON shape, with a home path and an address in its strings.
    static func payload(_ n: Int, extra: String = "") -> Data {
        let home = "/Users/" + "someone/Library/x"
        let addr = ["10", "1", "2", "3"].joined(separator: ".")
        return Data("""
        {"timeStampBegin":"2026-11-30 10:00:00","timeStampEnd":"2026-11-30 10:0\(n % 10):00","crashDiagnostics":[{
          "version":"1.0.0","callStackTree":{"callStackPerThread":true,"callStacks":[{"threadAttributed":true,
          "callStackRootFrames":[{"binaryUUID":"70B89F27-1634-3580-A695-57CDB41D7743","offsetIntoBinaryTextSegment":123456,
          "sampleCount":1,"binaryName":"Flightdeck","address":4307251200}]}]},
          "diagnosticMetaData":{"appBuildVersion":"42","osVersion":"iPhone OS 26.1","exceptionType":1,"signal":11,
          "terminationReason":"Namespace SIGNAL, Code 11 \(home) at \(addr)\(extra)","pid":\(100 + n)}}]}
        """.utf8)
    }

    func testStoreKeepsNewest20() throws {
        let store = MetricKitStore(folder: dir.appendingPathComponent("metrickit"))
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<25 {
            XCTAssertTrue(store.add(Self.payload(i), end: base.addingTimeInterval(Double(i) * 60)))
        }
        let files = store.files()
        XCTAssertEqual(files.count, 20)
        // The oldest five went: the first kept file is the sixth payload's.
        XCTAssertEqual(files.first?.lastPathComponent.prefix(16), MetricKitStore.stamp(base.addingTimeInterval(5 * 60)).prefix(16))
        let mode = try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testStoreKeepsAPayloadOnceAndRefusesNonJSON() {
        let store = MetricKitStore(folder: dir.appendingPathComponent("metrickit"))
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(store.add(Self.payload(1), end: t))
        XCTAssertFalse(store.add(Self.payload(1), end: t.addingTimeInterval(5)))
        // Two payloads in one second keep both.
        XCTAssertTrue(store.add(Self.payload(2), end: t))
        XCTAssertFalse(store.add(Data("not json".utf8), end: t))
        XCTAssertFalse(store.add(Data("[1]".utf8), end: t))
        XCTAssertEqual(store.count, 2)
    }

    /// Test 14: the export holds app.log and the payloads, with the bundle's manifest, and pass 2
    /// has run on both.
    func testExportHoldsAppLogAndPayloads() throws {
        let logURL = dir.appendingPathComponent("app.log")
        let file = AppLogFile(url: logURL)
        let log = AppLog(category: "conn", file: file)
        let host = "studio.example.org"
        log.error("connect to \(host) failed")
        log.notice("opened \(3) habs")
        file.flush()
        // A line from another writer with a home path, a line cut short and a long line.
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"t":"2026-11-30T10:00:00.000Z","lvl":"notice","cat":"x","msg":"read /Users/"# + "someone/notes\"}").utf8 + [0x0a]))
        try handle.write(contentsOf: Data(#"{"t":"2026-11-30T1"#.utf8 + [0x0a]))
        try handle.write(contentsOf: Data(repeating: 0x61, count: AppDiagnosticsExport.maxLine + 1) + Data([0x0a]))
        try handle.close()

        let store = MetricKitStore(folder: dir.appendingPathComponent("metrickit"))
        XCTAssertTrue(store.add(Self.payload(1), end: Date(timeIntervalSince1970: 1_800_000_000)))

        let versions = AppVersions(appVersion: "1.2.3", appBuild: "42", os: "iOS", osVersion: "26.1.0", arch: "arm64", model: "iPhone99,1")
        let unified = [AppLogLine(t: "2026-11-30T10:00:00.000Z", lvl: "error", cat: "conn", msg: "dial " + host + " refused")]
        let export = AppDiagnosticsExport(appLog: logURL, payloads: store, versions: versions, unified: { unified },
                                          identity: .init(home: "/Users/" + "someone", names: [host]))
        let out = dir.appendingPathComponent("out")
        let m = try export.write(to: out)

        let paths = m.files.map(\.path)
        XCTAssertTrue(paths.contains("app.log"))
        XCTAssertTrue(paths.contains("versions.json"))
        XCTAssertTrue(paths.contains("unified.log"))
        XCTAssertFalse(paths.contains("manifest.json")) // the manifest lists the files written before it
        XCTAssertEqual(paths.filter { $0.hasPrefix("metrickit/") }.count, 1)
        XCTAssertEqual(m.unparsedLines, 1)
        XCTAssertEqual(m.longLines, 1)
        XCTAssertEqual(Set(m.replacements.keys), Set(DiagRedactor.rules))
        // This device's home becomes ~ under the first rule; the address in the payload is counted.
        XCTAssertGreaterThan(m.replacements["known-name"] ?? 0, 0)
        XCTAssertEqual(m.replacements["private-ipv4"], 1)

        let appLog = try String(contentsOf: out.appendingPathComponent("app.log"), encoding: .utf8)
        XCTAssertTrue(appLog.contains("connect to <private> failed"))
        XCTAssertTrue(appLog.contains("opened 3 habs"))
        XCTAssertTrue(appLog.contains("read ~/notes"))
        XCTAssertFalse(appLog.contains("someone"))

        let unifiedOut = try String(contentsOf: out.appendingPathComponent("unified.log"), encoding: .utf8)
        XCTAssertFalse(unifiedOut.contains(host))

        let payloadPath = try XCTUnwrap(paths.first { $0.hasPrefix("metrickit/") })
        let payload = try String(contentsOf: out.appendingPathComponent(payloadPath), encoding: .utf8)
        XCTAssertFalse(payload.contains("someone"))
        XCTAssertFalse(payload.contains(["10", "1", "2", "3"].joined(separator: ".")))
        // The payload stays useful: binary UUIDs and offsets are kept.
        XCTAssertTrue(payload.contains("70B89F27-1634-3580-A695-57CDB41D7743"))
        XCTAssertTrue(payload.contains("123456"))

        let manifest = try JSONDecoder().decode(AppDiagnosticsExport.Manifest.self,
                                                from: Data(contentsOf: out.appendingPathComponent("manifest.json")))
        XCTAssertEqual(manifest, m)
        let v = try JSONDecoder().decode(AppVersions.self, from: Data(contentsOf: out.appendingPathComponent("versions.json")))
        XCTAssertEqual(v, versions)
    }

    /// The archive is one .zip with the folder in it; the folder itself goes.
    func testArchive() throws {
        let export = AppDiagnosticsExport(appLog: nil, payloads: nil,
                                          versions: AppVersions(appVersion: "1", appBuild: "1", os: "macOS", osVersion: "26.0.0", arch: "arm64", model: "x"),
                                          unified: { [] }, identity: .init())
        let zip = try export.archive(in: dir)
        XCTAssertEqual(zip.pathExtension, "zip")
        let head = try FileHandle(forReadingFrom: zip).read(upToCount: 2)
        XCTAssertEqual(head, Data("PK".utf8))
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(left, [zip.lastPathComponent])
        // A second export replaces the first.
        _ = try export.archive(in: dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 1)
    }

    /// A unified log line keeps public values and numbers; any other value is <private>, and
    /// AppLog's whole-line private copy goes.
    func testUnifiedLineFromParts() {
        typealias P = UnifiedLog.Part
        let line = UnifiedLog.compose([
            P(text: "", placeholder: "%{public}@", scalar: false, hasValue: true, value: "connect to <private> failed"),
            P(text: " | ", placeholder: "%{private}@", scalar: false, hasValue: true, value: "connect to studio failed"),
        ])
        XCTAssertEqual(line, "connect to <private> failed")
        // The store may withhold the private value: the placeholder still stands for one.
        let withheld = UnifiedLog.compose([
            P(text: "", placeholder: "%{public}@", scalar: false, hasValue: true, value: "x <private>"),
            P(text: " | ", placeholder: "%{private}@", scalar: false, hasValue: true, value: ""),
        ])
        XCTAssertEqual(withheld, "x <private>")
        let other = UnifiedLog.compose([
            P(text: "n=", placeholder: "%lld", scalar: true, hasValue: true, value: "3"),
            P(text: " host ", placeholder: "%@", scalar: false, hasValue: true, value: "studio"),
            P(text: " end", placeholder: "", scalar: false, hasValue: false, value: ""),
        ])
        XCTAssertEqual(other, "n=3 host <private> end")
    }

    /// The screen's count of recent errors: error and fault lines in app.log and its old file.
    func testRecentErrors() {
        let logURL = dir.appendingPathComponent("app.log")
        let file = AppLogFile(url: logURL)
        let log = AppLog(category: "x", file: file)
        log.error("a")
        log.fault("b")
        log.notice("c")
        file.flush()
        XCTAssertEqual(AppDiagnosticsCounts.recentErrors(appLog: logURL), 2)
        XCTAssertEqual(AppDiagnosticsCounts.recentErrors(appLog: nil), 0)
    }

    /// The first rule's names come from the board: each hab's label and its endpoint's user and
    /// host, in the forms both SSH carriers write, and a host name's first label.
    @MainActor
    func testIdentityFromBoard() {
        XCTAssertEqual(DiagnosticsIdentity.endpointNames("ssh studio.example.org")?.host, "studio.example.org")
        let inApp = DiagnosticsIdentity.endpointNames("ssh jfixture@studio.example.org:2222")
        XCTAssertEqual(inApp?.user, "jfixture")
        XCTAssertEqual(inApp?.host, "studio.example.org")
        XCTAssertEqual(DiagnosticsIdentity.endpointNames("ssh jfixture@[2001:db8::1]:2222")?.host, "2001:db8::1")
        XCTAssertNil(DiagnosticsIdentity.endpointNames("local"))

        let board = Board()
        board.register(id: "h1", label: "orchard desk", endpoint: "ssh jfixture@studio.example.org")
        let id = DiagnosticsIdentity.make(board: board)
        for n in ["orchard desk", "jfixture", "studio.example.org", "studio"] {
            XCTAssertTrue(id.names.contains(n), n)
        }
        let r = DiagRedactor(id)
        XCTAssertFalse(r.scrub("dial studio.example.org as jfixture for orchard desk").contains("studio"))
    }

    /// A name that is one of the app's own words (its name, a log category) is not used: the
    /// bundle id and the cat field of every line stay readable.
    func testAppWordsAreNotNames() throws {
        let r = DiagRedactor(.init(names: ["flightdeck", "diagnostics", "conn-x", "ssh"]))
        XCTAssertEqual(r.scrub("com.flightdeck.app diagnostics ssh"), "com.flightdeck.app diagnostics ssh")
    }

    /// The real unified log reader on this process: a line logged through AppLog comes back with
    /// its private value as <private> and without AppLog's whole-line copy. The store can lag, so
    /// the read is retried for a bounded time.
    func testUnifiedLogReadsThisRun() throws {
        let marker = "canary-" + UUID().uuidString.prefix(8).lowercased()
        let secret = "only-private-" + UUID().uuidString.prefix(8).lowercased()
        AppLog(category: "diagnostics-test", file: AppLogFile(url: dir.appendingPathComponent("x.log")))
            .error("unified \(word: marker) \(secret)")
        let deadline = Date().addingTimeInterval(10)
        var found: AppLogLine?
        while found == nil, Date() < deadline {
            found = UnifiedLog.currentRun().first { $0.msg.contains(marker) }
            if found == nil { Thread.sleep(forTimeInterval: 0.2) }
        }
        let line = try XCTUnwrap(found, "the line did not reach the unified log store")
        XCTAssertEqual(line.msg, "unified \(marker) <private>")
        XCTAssertEqual(line.lvl, "error")
        XCTAssertEqual(line.cat, "diagnostics-test")
    }

    func testRunMarker() throws {
        let suite = "fd-diag-" + UUID().uuidString
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        AppRunMarker.begin(defaults: d, build: "7", now: Date(timeIntervalSince1970: 0))
        XCTAssertNil(AppRunMarker.previous)
        AppRunMarker.begin(defaults: d, build: "8")
        let p = try XCTUnwrap(AppRunMarker.previous)
        XCTAssertEqual(p.build, "7")
        #if os(macOS)
        XCTAssertEqual(p.clean, false)
        AppRunMarker.end(defaults: d)
        AppRunMarker.begin(defaults: d, build: "9")
        XCTAssertEqual(AppRunMarker.previous?.clean, true)
        #endif
    }
}

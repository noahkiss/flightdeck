import Foundation
import Synchronization
import HabAPI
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

    /// The install UUID of an iOS container path in the payload fixture.
    static let installID = "5D1C0A2E-7B3F-4C8D-9E10-A1B2C3D4E5F6"
    /// The canaries an uncaught exception's message and arguments carry in the payload fixture.
    static let messageCanary = "canary-message-tide-tables"
    static let argumentCanary = "canary-argument-paper-lantern"

    /// A crash payload in MetricKit's JSON shape (the keys `MXDiagnosticPayload` and
    /// `MXCrashDiagnostic` write, `objectiveCexceptionReason` included), with a home path, an
    /// address, an iOS container path and an exception's message and arguments in its strings.
    /// `stamp` sets the local-time strings, which the store's hash leaves out.
    static func payload(_ n: Int, extra: String = "", stamp: String = "2026-11-30 10:00:00") -> Data {
        let home = "/Users/" + "someone/Library/x"
        let addr = ["10", "1", "2", "3"].joined(separator: ".")
        let image = "/private/var/containers/Bundle/Application/" + installID + "/Flightdeck.app/Flightdeck"
        return Data("""
        {"timeStampBegin":"\(stamp)","timeStampEnd":"\(stamp)","crashDiagnostics":[{
          "version":"1.0.0","callStackTree":{"callStackPerThread":true,"callStacks":[{"threadAttributed":true,
          "callStackRootFrames":[{"binaryUUID":"70B89F27-1634-3580-A695-57CDB41D7743","offsetIntoBinaryTextSegment":123456,
          "sampleCount":1,"binaryName":"Flightdeck","address":4307251200}]}]},
          "diagnosticMetaData":{"appBuildVersion":"42","osVersion":"iPhone OS 26.1","exceptionType":1,"signal":11,
          "objectiveCexceptionReason":{"composedMessage":"bad session \(messageCanary)","formatString":"bad session %@",
            "arguments":["\(argumentCanary)"],"exceptionType":"NSInvalidArgumentException","className":"NSException",
            "exceptionName":"NSInvalidArgumentException"},
          "virtualMemoryRegionInfo":"0x0 is not in any region; image \(image)",
          "terminationReason":"Namespace SIGNAL, Code 11 \(home) at \(addr)\(extra)","pid":\(100 + n)}}]}
        """.utf8)
    }

    func testStoreKeepsNewest20() throws {
        let store = MetricKitStore(folder: dir.appendingPathComponent("metrickit"))
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<25 {
            XCTAssertTrue(store.add(Self.payload(i), end: base.addingTimeInterval(Double(i) * 60)))
        }
        // A full store refuses a payload older than every kept one: the cap would remove it at
        // once, and MetricKit can deliver it again at each launch.
        XCTAssertFalse(store.add(Self.payload(99), end: base))
        let files = store.files()
        XCTAssertEqual(files.count, 20)
        // The oldest five went: the first kept file is the sixth payload's.
        XCTAssertEqual(files.first?.lastPathComponent.prefix(16), MetricKitStore.stamp(base.addingTimeInterval(5 * 60)).prefix(16))
        let mode = try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testStoreKeepsAPayloadOnceAndRefusesNonJSON() throws {
        let store = MetricKitStore(folder: dir.appendingPathComponent("metrickit"))
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(store.add(Self.payload(1), end: t))
        XCTAssertFalse(store.add(Self.payload(1), end: t))
        // Delivered again with other local-time strings and its keys in another order: still once.
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.payload(1, stamp: "2026-11-30 19:00:00")) as? [String: Any])
        let reordered = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
        XCTAssertFalse(store.add(reordered, end: t))
        // The same crash on another day is a new payload.
        XCTAssertTrue(store.add(Self.payload(1), end: t.addingTimeInterval(86400)))
        // Two payloads in one second keep both.
        XCTAssertTrue(store.add(Self.payload(2), end: t))
        XCTAssertFalse(store.add(Data("not json".utf8), end: t))
        XCTAssertFalse(store.add(Data("[1]".utf8), end: t))
        XCTAssertEqual(store.count, 3)
    }

    /// Test 14: the export holds app.log and the payloads, with the bundle's manifest, and pass 2
    /// has run on both.
    func testExportHoldsAppLogAndPayloads() throws {
        let logURL = dir.appendingPathComponent("app.log")
        let file = AppLogFile(url: logURL)
        // The old file, as a rotation left it.
        try Data(#"{"t":"2026-11-30T09:00:00.000Z","lvl":"error","cat":"conn","msg":"old line from /Users/"#.utf8
                 + Data("someone/x\"}\n".utf8)).write(to: file.oldURL)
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
        let export = AppDiagnosticsExport(appLog: file, payloads: store, versions: versions, unified: { unified },
                                          identity: .init(home: "/Users/" + "someone", names: [host]))
        let out = dir.appendingPathComponent("out")
        let m = try export.write(to: out)

        let paths = m.files.map(\.path)
        XCTAssertTrue(paths.contains("app.log"))
        XCTAssertTrue(paths.contains("app.log.1"))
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
        let oldLog = try String(contentsOf: out.appendingPathComponent("app.log.1"), encoding: .utf8)
        XCTAssertTrue(oldLog.contains("old line from ~/x"))
        XCTAssertFalse(oldLog.contains("someone"))

        let unifiedOut = try String(contentsOf: out.appendingPathComponent("unified.log"), encoding: .utf8)
        XCTAssertFalse(unifiedOut.contains(host))

        let payloadPath = try XCTUnwrap(paths.first { $0.hasPrefix("metrickit/") })
        let payload = try String(contentsOf: out.appendingPathComponent(payloadPath), encoding: .utf8)
        XCTAssertFalse(payload.contains("someone"))
        XCTAssertFalse(payload.contains(["10", "1", "2", "3"].joined(separator: ".")))
        // The payload stays useful: binary UUIDs and offsets are kept.
        XCTAssertTrue(payload.contains("70B89F27-1634-3580-A695-57CDB41D7743"))
        XCTAssertTrue(payload.contains("123456"))
        // An exception's message and arguments go; its format string and names stay.
        XCTAssertFalse(payload.contains(Self.messageCanary))
        XCTAssertFalse(payload.contains(Self.argumentCanary))
        XCTAssertTrue(payload.contains("bad session %@"))
        XCTAssertTrue(payload.contains("NSInvalidArgumentException"))
        XCTAssertTrue(payload.contains(#""className" : "NSException""#))
        // An iOS container path loses its install UUID, and keeps the image's name in the bundle.
        XCTAssertFalse(payload.contains(Self.installID))
        XCTAssertTrue(payload.contains("<container>/Flightdeck.app/Flightdeck"))
        XCTAssertGreaterThan(m.replacements["home-path"] ?? 0, 0)
        // The export's folders are the owner's alone.
        let mode = try FileManager.default.attributesOfItem(atPath: out.appendingPathComponent("metrickit").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)

        let manifest = try JSONDecoder().decode(AppDiagnosticsExport.Manifest.self,
                                                from: Data(contentsOf: out.appendingPathComponent("manifest.json")))
        XCTAssertEqual(manifest, m)
        let v = try JSONDecoder().decode(AppVersions.self, from: Data(contentsOf: out.appendingPathComponent("versions.json")))
        XCTAssertEqual(v, versions)
    }

    /// versions.json gives the previous run without the marker's internal `open`.
    func testVersionsLeaveOutOpen() throws {
        let versions = AppVersions(appVersion: "1", appBuild: "1", os: "iOS", osVersion: "26.1.0", arch: "arm64", model: "x",
                                   previousRun: AppRunMarker.Run(build: "7", started: "2026-11-30T10:00:00.000Z", clean: nil))
        let text = String(decoding: try AppDiagnosticsExport.encode(versions), as: UTF8.self)
        XCTAssertTrue(text.contains(#""build" : "7""#))
        XCTAssertFalse(text.contains("open"))
        XCTAssertFalse(text.contains("clean"))
    }

    static let bareExport = AppDiagnosticsExport(
        appLog: nil, payloads: nil,
        versions: AppVersions(appVersion: "1", appBuild: "1", os: "macOS", osVersion: "26.0.0", arch: "arm64", model: "x"),
        unified: { [] }, identity: .init())

    /// The archive is one .zip with the folder in it; the folder itself goes. Its entries are
    /// the export's files under the folder's name, with no AppleDouble or `__MACOSX` entries.
    func testArchive() throws {
        let export = Self.bareExport
        let zip = try export.archive(in: dir)
        XCTAssertEqual(zip.pathExtension, "zip")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(left, [zip.lastPathComponent])
        let folder = zip.deletingPathExtension().lastPathComponent
        let names = try Self.zipEntries(Data(contentsOf: zip))
        let files = Set(names.filter { !$0.hasSuffix("/") })
        XCTAssertEqual(files, Set(["versions.json", "unified.log", "manifest.json"].map { folder + "/" + $0 }))
        for n in names {
            XCTAssertTrue(n.hasPrefix(folder + "/"), n)
            XCTAssertFalse(n.contains("__MACOSX") || n.split(separator: "/").contains { $0.hasPrefix("._") }, n)
        }
        // A second export replaces the first.
        _ = try export.archive(in: dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 1)
    }

    /// Exports at once run one after the other: each succeeds, and one zip is left.
    func testConcurrentArchives() throws {
        let export = Self.bareExport
        let dir = self.dir!
        let failures = Mutex(0)
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do { _ = try export.archive(in: dir) } catch { failures.withLock { $0 += 1 } }
        }
        XCTAssertEqual(failures.withLock { $0 }, 0)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(left.first.map { ($0 as NSString).pathExtension }, "zip")
    }

    /// An export that cannot write throws and leaves no folder and no zip.
    func testArchiveFailureLeavesNothing() throws {
        let parent = dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        XCTAssertThrowsError(try Self.bareExport.archive(in: parent))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [])
    }

    /// The entry names of a zip, from its central directory.
    static func zipEntries(_ d: Data) throws -> [String] {
        let b = [UInt8](d)
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        guard let end = stride(from: b.count - 22, through: 0, by: -1).first(where: { u32($0) == 0x0605_4b50 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var names: [String] = []
        var p = u32(end + 16)
        for _ in 0..<u16(end + 10) {
            guard u32(p) == 0x0201_4b50 else { throw CocoaError(.fileReadCorruptFile) }
            let n = u16(p + 28), extra = u16(p + 30), comment = u16(p + 32)
            names.append(String(decoding: b[(p + 46)..<(p + 46 + n)], as: UTF8.self))
            p += 46 + n + extra + comment
        }
        return names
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
        // A bare IPv6 address has no port: its last group stays.
        XCTAssertEqual(DiagnosticsIdentity.endpointNames("ssh fe80::1")?.host, "fe80::1")
        XCTAssertNil(DiagnosticsIdentity.endpointNames("local"))

        let board = Board()
        board.register(id: "h1", label: "orchard desk", endpoint: "ssh jfixture@studio.example.org")
        var state = HabState()
        state.store = HabStore(StructureResult(
            host: HostInfo(id: "bench-host"), panes: [],
            projects: [Fixture.project("p1", name: "tide-tables", sessions: ["s1"])], seq: 1,
            sessions: [Fixture.session("s1", name: "lantern-work", pane: nil, project: "p1", title: "fix the harbour map")]))
        state.rounds = ["r1": Round(createdAt: "2026-11-01T00:00:00Z", id: "r1", mode: .fresh, name: "nightly-ledger",
                                    project: "p1", prompt: "go", revision: 1,
                                    trigger: RoundTrigger(at: "2026-11-05T09:00:00Z", kind: .once, zone: "UTC"),
                                    updatedAt: "2026-11-01T00:00:00Z")]
        board.update("h1", state)
        let id = DiagnosticsIdentity.make(board: board)
        for n in ["orchard desk", "jfixture", "studio.example.org", "studio", "bench-host", "tide-tables", "lantern-work",
                  "fix the harbour map", "nightly-ledger"] {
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

    /// The marker as begin and end keep it; `swap` leaves the process's `previous` alone, so this
    /// test cannot clash with one that reads it.
    func testRunMarker() throws {
        let suite = "fd-diag-" + UUID().uuidString
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertNil(AppRunMarker.swap(defaults: d, build: "7", now: Date(timeIntervalSince1970: 0)))
        let p = try XCTUnwrap(AppRunMarker.swap(defaults: d, build: "8", now: Date()))
        XCTAssertEqual(p.build, "7")
        #if os(macOS)
        XCTAssertEqual(p.clean, false)
        AppRunMarker.end(defaults: d)
        XCTAssertEqual(AppRunMarker.swap(defaults: d, build: "9", now: Date())?.clean, true)
        #else
        XCTAssertNil(p.clean)
        #endif
    }

    /// Every log category the app's code names is a reserved word, so a host or project named
    /// like one never turns a line's `cat` into a token.
    func testLogCategoriesAreReserved() throws {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let re = try NSRegularExpression(pattern: #"AppLog\(category: "([^"]+)""#)
        var found = Set<String>()
        let files = FileManager.default.enumerator(at: apple, includingPropertiesForKeys: nil)
        while let f = files?.nextObject() as? URL {
            guard f.pathExtension == "swift", !f.path.contains("/.build/"), !f.path.contains("/Tests/") else { continue }
            let text = try String(contentsOf: f, encoding: .utf8)
            for m in re.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
                found.insert((text as NSString).substring(with: m.range(at: 1)))
            }
        }
        XCTAssertGreaterThan(found.count, 5, "the scan found too few categories under \(apple.lastPathComponent)")
        for c in found.sorted() {
            XCTAssertTrue(DiagRedactor.reserved.contains(c), "log category \(c) is not reserved")
        }
        XCTAssertTrue(DiagRedactor.reserved.contains("conn"))
    }
}

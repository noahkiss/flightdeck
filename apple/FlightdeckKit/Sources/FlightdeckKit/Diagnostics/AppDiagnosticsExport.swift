import Foundation
import OSLog
import Synchronization

/// "Export app diagnostics" (diagnostics.md 8.5): the bundle's layout from the app's side. The
/// folder holds `manifest.json`, `versions.json`, `app.log` and its old file, `unified.log` (the
/// current run's unified log lines, `notice` and above) and `metrickit/` (the payloads). Pass 2
/// runs on every string; nothing else from the app's container enters it.
public struct AppDiagnosticsExport: Sendable {
    /// The manifest's format version.
    public static let format = 1
    /// The longest line read from a log file; a longer one is left out and counted (8.3).
    public static let maxLine = 64 << 10

    /// The app's log file: `app.log`, and its old file `app.log.1` beside it. Nil: no file.
    public var appLog: AppLogFile?
    public var payloads: MetricKitStore?
    public var versions: AppVersions
    /// The current run's unified log lines. A test passes its own.
    public var unified: @Sendable () -> [AppLogLine]
    public var identity: DiagRedactor.Identity
    public var now: @Sendable () -> Date

    public init(appLog: AppLogFile?, payloads: MetricKitStore?, versions: AppVersions,
                unified: @escaping @Sendable () -> [AppLogLine], identity: DiagRedactor.Identity,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.appLog = appLog
        self.payloads = payloads
        self.versions = versions
        self.unified = unified
        self.identity = identity
        self.now = now
    }

    /// The app's own sources: its `app.log`, its payload store, this process's unified log.
    public static func standard(identity: DiagRedactor.Identity) -> AppDiagnosticsExport {
        AppDiagnosticsExport(appLog: AppLogFile.shared, payloads: .standard, versions: .current,
                             unified: { UnifiedLog.currentRun() }, identity: identity)
    }

    public struct Manifest: Codable, Equatable, Sendable {
        public struct File: Codable, Equatable, Sendable {
            public var path: String
            public var size: Int
        }

        public struct LeftOut: Codable, Equatable, Sendable {
            public var item: String
            public var why: String
        }

        public var format: Int
        public var created: String
        public var files: [File]
        public var replacements: [String: Int]
        public var unparsedLines: Int
        public var longLines: Int
        public var leftOut: [LeftOut]

        enum CodingKeys: String, CodingKey {
            case format, created, files, replacements
            case unparsedLines = "unparsed_lines"
            case longLines = "long_lines"
            case leftOut = "left_out"
        }
    }

    /// The folder's name: `flightdeck-app-diagnostics-<yyyymmdd-hhmm>`, in local time as the
    /// hab's bundle names its own.
    public func folderName() -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: now())
        return String(format: "flightdeck-app-diagnostics-%04d%02d%02d-%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0)
    }

    /// Gathers the export into `dir`, a new or empty folder, and returns its manifest.
    @discardableResult
    public func write(to dir: URL) throws -> Manifest {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let r = DiagRedactor(identity)
        var files: [Manifest.File] = []
        var leftOut: [Manifest.LeftOut] = []
        var unparsed = 0
        var long = 0

        func put(_ path: String, _ data: Data) throws {
            let url = dir.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            guard fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            files.append(.init(path: path, size: data.count))
        }

        // versions.json holds version words only, and is kept.
        try put("versions.json", Self.encode(versions))

        // app.log and its old file: each line's strings and keys get pass 2. Both are read on the
        // writer's queue, so a rotation cannot fall between the two reads.
        if let log = appLog {
            let (old, current) = log.contents()
            for (data, name) in [(old, "app.log.1"), (current, "app.log")] {
                guard let data else {
                    if name == "app.log" { leftOut.append(.init(item: name, why: "no file")) }
                    continue
                }
                var out = Data()
                for line in data.split(separator: 0x0a, omittingEmptySubsequences: true) {
                    if line.count > Self.maxLine { long += 1; continue }
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                        unparsed += 1
                        continue
                    }
                    out.append(try Self.jsonLine(r.json(obj)))
                }
                try put(name, out)
            }
        } else {
            leftOut.append(.init(item: "app.log", why: "the app opened no log file"))
        }

        // The current run's unified log lines.
        var u = Data()
        for l in unified() {
            let line = AppLogLine(t: l.t, lvl: l.lvl, cat: r.scrub(l.cat), msg: r.scrub(l.msg))
            u.append(try Self.jsonLine(line))
        }
        try put("unified.log", u)

        // The MetricKit payloads.
        // The MetricKit payloads: exception text and container paths go first (`metricKit`),
        // then pass 2.
        if let store = payloads {
            for (name, data) in store.read() {
                guard let data else {
                    leftOut.append(.init(item: "metrickit/" + name, why: "not readable"))
                    continue
                }
                guard let obj = try? JSONSerialization.jsonObject(with: data) else {
                    leftOut.append(.init(item: "metrickit/" + name, why: "not JSON"))
                    continue
                }
                let clean = try JSONSerialization.data(withJSONObject: r.json(Self.metricKit(obj, r)),
                                                       options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
                try put("metrickit/" + name, clean + Data([0x0a]))
            }
        }

        let manifest = Manifest(format: Self.format, created: ISOTime.format(now()), files: files,
                                replacements: r.replacements, unparsedLines: unparsed, longLines: long,
                                leftOut: leftOut)
        try put("manifest.json", Self.encode(manifest))
        return manifest
    }

    /// One export at a time in this process: two windows exporting at once would otherwise
    /// remove each other's folder or zip.
    private static let archiving = Mutex(())

    /// Writes the export as a .zip in `parent` and returns its URL. The folder it zips goes when
    /// the archive is made, pass or fail, and so does a zip left part-written. An earlier export
    /// in `parent` is removed first, so the temporary folder holds one at most. Exports run one at
    /// a time.
    public func archive(in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
        try Self.archiving.withLock { _ in
            let fm = FileManager.default
            for old in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] where old.hasPrefix("flightdeck-app-diagnostics-") {
                try? fm.removeItem(at: parent.appendingPathComponent(old))
            }
            let name = folderName()
            let dir = parent.appendingPathComponent(name, isDirectory: true)
            let zip = parent.appendingPathComponent(name + ".zip")
            defer { try? fm.removeItem(at: dir) }
            do {
                try write(to: dir)
                // The file coordinator zips a folder for reading "for uploading"; its zip is
                // temporary, so it is copied out inside the block.
                var inner: Error?
                var outer: NSError?
                NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &outer) { tmp in
                    do { try fm.copyItem(at: tmp, to: zip) } catch { inner = error }
                }
                if let e = outer ?? inner { throw e }
            } catch {
                try? fm.removeItem(at: zip)
                throw error
            }
            return zip
        }
    }

    /// What goes from a MetricKit payload before pass 2 (diagnostics.md 8.5). An uncaught
    /// Objective-C exception's message and arguments (`composedMessage`, each of `arguments`,
    /// under `diagnosticMetaData.objectiveCexceptionReason`) become `<value>`: they hold text the
    /// app passed in, never only constants and ids. Its `formatString`, `exceptionName`,
    /// `exceptionType` and `className` stay. In every string, an iOS container's path up to its
    /// UUID becomes `<container>`, counted under `home-path`: the UUID names this install.
    static func metricKit(_ v: Any, _ r: DiagRedactor) -> Any {
        switch v {
        case let s as String:
            return containerPaths(s, r)
        case let a as [Any]:
            return a.map { metricKit($0, r) }
        case let d as [String: Any]:
            var out: [String: Any] = [:]
            for (k, e) in d {
                switch k {
                case "composedMessage" where e is String:
                    out[k] = "<value>"
                case "arguments":
                    out[k] = (e as? [Any]).map { $0.map { _ in "<value>" } } ?? "<value>"
                default:
                    out[k] = metricKit(e, r)
                }
            }
            return out
        default:
            return v
        }
    }

    /// The prefix of a path in an iOS app's bundle, data or group container, up to and with the
    /// container's UUID.
    static let container = try! NSRegularExpression(
        pattern: #"(?:/private)?/var/(?:containers|mobile/Containers)/(?:Bundle|Data|Shared)/(?:Application|AppGroup|PluginKitPlugin)/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#)

    static func containerPaths(_ s: String, _ r: DiagRedactor) -> String {
        let range = NSRange(location: 0, length: (s as NSString).length)
        let n = container.numberOfMatches(in: s, range: range)
        guard n > 0 else { return s }
        r.count("home-path", n)
        return container.stringByReplacingMatches(in: s, range: range, withTemplate: "<container>")
    }

    static func encode<T: Encodable>(_ v: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try e.encode(v) + Data([0x0a])
    }

    static func jsonLine(_ v: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]) + Data([0x0a])
    }

    static func jsonLine(_ l: AppLogLine) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(l) + Data([0x0a])
    }
}

/// `versions.json`: the app's version and build, the OS and the CPU, and the previous run's
/// marker. Words and numbers only.
public struct AppVersions: Codable, Equatable, Sendable {
    public var appVersion: String
    public var appBuild: String
    public var os: String
    public var osVersion: String
    public var arch: String
    public var model: String
    public var previousRun: AppRunMarker.Run?

    enum CodingKeys: String, CodingKey {
        case os, arch, model
        case appVersion = "app_version"
        case appBuild = "app_build"
        case osVersion = "os_version"
        case previousRun = "previous_run"
    }

    public init(appVersion: String, appBuild: String, os: String, osVersion: String, arch: String, model: String,
                previousRun: AppRunMarker.Run? = nil) {
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.os = os
        self.osVersion = osVersion
        self.arch = arch
        self.model = model
        self.previousRun = previousRun
    }

    public static var current: AppVersions {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let os = "macOS"
        let modelKey = "hw.model"
        #else
        let os = "iOS"
        let modelKey = "hw.machine"
        #endif
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return AppVersions(appVersion: info["CFBundleShortVersionString"] as? String ?? "",
                           appBuild: info["CFBundleVersion"] as? String ?? "",
                           os: os, osVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
                           arch: arch, model: sysctlString(modelKey), previousRun: AppRunMarker.previous)
    }

    static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// The app's run marker in its defaults (diagnostics.md 6.4): the build and start of this run,
/// and whether it ended cleanly. On the Mac a quit clears it, so a marker still open at the next
/// launch is an unclean end, logged once. On iOS the system ends background apps, so an unclean
/// end is common and not recorded: a crash shows as a MetricKit payload.
public enum AppRunMarker {
    /// The previous run as `versions.json` gives it.
    public struct Run: Codable, Equatable, Sendable {
        public var build: String
        public var started: String
        /// The run ended with a quit. Nil on iOS, which records no unclean end.
        public var clean: Bool?
    }

    /// The marker as the defaults hold it: open until the Mac app quits.
    struct Stored: Codable {
        var build: String
        var started: String
        var open: Bool
    }

    static let key = "flightdeck.diagnostics.run"
    private static let last = Mutex<Run?>(nil)

    /// The previous run's marker, as read at launch.
    public static var previous: Run? { last.withLock { $0 } }

    /// Reads the previous run's marker and writes this run's. Call once, at launch.
    public static func begin(defaults: UserDefaults = .standard, build: String = AppVersions.current.appBuild,
                             now: Date = Date()) {
        let prev = swap(defaults: defaults, build: build, now: now)
        last.withLock { $0 = prev }
    }

    /// Returns the previous run's marker and writes this run's. A test calls it directly, so it
    /// leaves the process's `previous` alone.
    static func swap(defaults: UserDefaults, build: String, now: Date) -> Run? {
        let stored = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        var prev = stored.map { Run(build: $0.build, started: $0.started, clean: nil) }
        #if os(macOS)
        if let s = stored {
            prev?.clean = !s.open
            if s.open { AppLog(category: "diagnostics").notice("the previous run ended without a quit") }
        }
        #endif
        let run = Stored(build: build, started: ISOTime.format(now), open: true)
        defaults.set(try? JSONEncoder().encode(run), forKey: key)
        return prev
    }

    /// Marks this run as ended cleanly. The Mac app calls it when it quits.
    public static func end(defaults: UserDefaults = .standard) {
        guard var run = defaults.data(forKey: key).flatMap({ try? JSONDecoder().decode(Stored.self, from: $0) }) else { return }
        run.open = false
        defaults.set(try? JSONEncoder().encode(run), forKey: key)
    }
}

/// The current run's unified log lines of the app's subsystem, `notice` and above (diagnostics.md
/// 4.10, 8.5). Each value the line marked private is `<private>`, as in `app.log`, whatever the
/// store returns: the line is rebuilt from its parts.
public enum UnifiedLog {
    /// The most lines an export reads.
    public static let maxLines = 5000

    public static func currentRun() -> [AppLogLine] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let entries = try? store.getEntries(matching: NSPredicate(format: "subsystem == %@", AppLog.subsystem)) else {
            return []
        }
        var out: [AppLogLine] = []
        for case let e as OSLogEntryLog in entries {
            let lvl: String
            switch e.level {
            case .notice: lvl = "notice"
            case .error: lvl = "error"
            case .fault: lvl = "fault"
            default: continue
            }
            let parts = e.components.map { c in
                Part(text: c.formatSubstring, placeholder: c.placeholder, scalar: Self.isScalar(c.argumentCategory),
                     // A placeholder whose value the store withheld still stands for a value.
                     hasValue: c.argumentCategory != .undefined || !c.placeholder.isEmpty,
                     value: c.argumentStringValue ?? "")
            }
            out.append(AppLogLine(t: ISOTime.format(e.date), lvl: lvl, cat: e.category, msg: compose(parts)))
            if out.count > maxLines { out.removeFirst() }
        }
        return out
    }

    static func isScalar(_ c: OSLogMessageComponent.ArgumentCategory) -> Bool {
        switch c {
        case .int64, .uInt64, .double: return true
        default: return false
        }
    }

    /// One part of a log line: its literal text, then an argument with its placeholder.
    struct Part: Equatable {
        var text: String
        var placeholder: String
        var scalar: Bool
        var hasValue: Bool
        var value: String
    }

    /// The line from its parts. An argument is kept when its placeholder says public, or when it
    /// is a number that does not say private, as the unified log's own defaults are; any other is
    /// `<private>`. `AppLog` writes the whole line as a private last argument after " | ", which
    /// goes.
    static func compose(_ parts: [Part]) -> String {
        var s = ""
        for p in parts {
            s += p.text
            guard p.hasValue else { continue }
            let pub = p.placeholder.contains("public") || p.scalar && !p.placeholder.contains("private")
            s += pub ? p.value : "<private>"
        }
        if s.hasSuffix(" | <private>") { s.removeLast(" | <private>".count) }
        return s
    }
}

/// What the Diagnostics screen counts (diagnostics.md 8.5).
public enum AppDiagnosticsCounts {
    /// The `error` and `fault` lines in `app.log` and its old file.
    public static func recentErrors(appLog: URL?) -> Int {
        guard let log = appLog else { return 0 }
        AppLogFile.shared?.flush()
        var n = 0
        for url in [log.appendingPathExtension("1"), log] {
            guard let data = FileManager.default.contents(atPath: url.path) else { continue }
            for line in data.split(separator: 0x0a) {
                guard let l = try? JSONDecoder().decode(AppLogLine.self, from: Data(line)) else { continue }
                if l.lvl == "error" || l.lvl == "fault" { n += 1 }
            }
        }
        return n
    }
}

import CryptoKit
import Foundation
import MetricKit
import Synchronization

/// The app's diagnostics folder: `Flightdeck/diagnostics/` under Application Support, which holds
/// `app.log` and `metrickit/` (diagnostics.md 4.10, 6.4).
public enum AppDiagnosticsFolder {
    public static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Flightdeck/diagnostics", isDirectory: true)
    }
}

/// MetricKit's diagnostic payloads as JSON files in `diagnostics/metrickit/`, the newest 20
/// (diagnostics.md 6.4, 11). A file is named for the payload's end time and the first 8 hex
/// digits of its SHA-256, so the names sort by time and a payload delivered twice is kept once.
/// The cap goes by name, never by a file's dates.
public final class MetricKitStore: Sendable {
    public static let defaultCap = 20

    public let folder: URL
    public let cap: Int
    private let lock = Mutex(())

    public init(folder: URL, cap: Int = MetricKitStore.defaultCap) {
        self.folder = folder
        self.cap = cap
    }

    /// The store at the app's default place.
    public static var standard: MetricKitStore? {
        AppDiagnosticsFolder.url.map { MetricKitStore(folder: $0.appendingPathComponent("metrickit", isDirectory: true)) }
    }

    /// Keeps one payload's JSON, ended at `end`. It returns false for data that is not a JSON
    /// object and for a payload already kept.
    @discardableResult
    public func add(_ json: Data, end: Date) -> Bool {
        guard (try? JSONSerialization.jsonObject(with: json)) is [String: Any] else { return false }
        let hash = SHA256.hash(data: json).prefix(4).map { String(format: "%02x", $0) }.joined()
        let name = Self.stamp(end) + "-" + hash + ".json"
        return lock.withLock { _ in
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let kept = files()
            if kept.contains(where: { $0.lastPathComponent.hasSuffix("-" + hash + ".json") }) { return false }
            let url = folder.appendingPathComponent(name)
            guard fm.createFile(atPath: url.path, contents: json, attributes: [.posixPermissions: 0o600]) else { return false }
            let all = files()
            for old in all.prefix(max(0, all.count - cap)) { try? fm.removeItem(at: old) }
            return true
        }
    }

    /// The kept payload files, oldest first.
    public func files() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
            .map { folder.appendingPathComponent($0) }
    }

    public var count: Int { files().count }

    /// `yyyyMMdd'T'HHmmss'Z'` in UTC: sorts as text.
    static func stamp(_ d: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}

/// Subscribes to MetricKit at launch and keeps each diagnostic payload: crash, hang, CPU
/// exception, disk-write exception (diagnostics.md 6.4). Daily metric payloads are not kept: the
/// subscriber implements only the diagnostic callback. `MXMetricManager` is marked to be
/// deprecated in favour of `MetricManager`, which needs a later deployment target.
public final class MetricKitCapture: NSObject, MXMetricManagerSubscriber, Sendable {
    let store: MetricKitStore

    private static let started = Mutex<MetricKitCapture?>(nil)

    init(store: MetricKitStore) {
        self.store = store
    }

    /// Starts the capture once per process: keeps the payloads MetricKit already holds for this
    /// app, then subscribes for the ones it delivers later.
    @discardableResult
    public static func start(store: MetricKitStore? = .standard) -> MetricKitCapture? {
        guard let store else { return nil }
        return started.withLock { c in
            if let c { return c }
            let capture = MetricKitCapture(store: store)
            let manager = MXMetricManager.shared
            capture.keep(manager.pastDiagnosticPayloads)
            manager.add(capture)
            c = capture
            return capture
        }
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        keep(payloads)
    }

    private func keep(_ payloads: [MXDiagnosticPayload]) {
        let log = AppLog(category: "diagnostics")
        var n = 0
        for p in payloads where store.add(p.jsonRepresentation(), end: p.timeStampEnd) {
            n += 1
        }
        if n > 0 { log.notice("kept \(n) MetricKit payloads") }
    }
}

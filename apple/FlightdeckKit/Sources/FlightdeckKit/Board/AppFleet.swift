import FlightdeckShared
import Foundation
import HabAPI
#if os(iOS)
import UIKit
#endif
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Builds the app's fleet: demo habs with `-FlightdeckDemo YES`, else the
/// habs from the config file (the Mac), else none.
public enum AppFleet {
    @MainActor
    public static func make(defaults: UserDefaults = .standard, environment env: [String: String] = ProcessInfo.processInfo.environment) -> Fleet {
        let fleet = Fleet()
        let log = AppLog(category: "config")
        let demo = DemoFleet.isRequested(defaults)
        fleet.usage = usageCenter(demo: demo)
        fleet.confirms = confirmCenter(fleet)
        // A network change retries every hab at once (app.md 10.2).
        fleet.watchNetwork(NetworkWatch.system())
        if demo {
            log.info("demo mode")
            fleet.isDemo = true
            // Nothing of a demo run is saved (app.md 3.9), drafts included: the fleet's store
            // stays in memory.
            addDemoCenters(to: fleet, defaults: defaults)
            Task { await DemoFleet.populate(fleet) }
            return fleet
        }
        let config: HabListConfig
        do {
            config = try HabListConfig.load(environment: env)
        } catch {
            log.error("hab config unreadable, using the local hab only: \(kind: error) \(error)")
            config = .localOnly
        }
        for (i, h) in config.habs.enumerated() {
            do {
                let t = try h.transport(environment: env)
                fleet.add(HabConnection(id: h.id(index: i), transport: t, clientLabel: clientLabel, clientVersion: version), label: h.label)
            } catch {
                log.notice("hab \(i + 1) skipped: \(kind: error) \(error)")
            }
        }
        fleet.drafts = DraftStore(defaults: defaults)
        addSSH(to: fleet, environment: env)
        pruneUsage(fleet)
        addPush(to: fleet, environment: env)
        // Sessions for Shortcuts and Spotlight, and the needs-you widget (app.md 3.19, 15.4).
        fleet.directory = SessionDirectory(defaults: defaults)
        fleet.needsYou = NeedsYouPublisher(reload: reloadNeedsYou)
        addSettings(to: fleet, defaults: defaults)
        addDeviceContext(to: fleet, defaults: defaults)
        return fleet
    }

    /// Demo mode's approval and settings centers: answers go through each demo hab's live
    /// connection, found by its host id; nothing reaches the device's own notifications.
    @MainActor
    static func addDemoCenters(to fleet: Fleet, defaults: UserDefaults) {
        let answerer = ApprovalAnswerer(
            live: { [weak fleet] host in
                fleet?.connections.first { c in fleet?.board.habs.first { $0.id == c.id }?.state.welcome?.host.id == host }
            },
            oneShot: { _ in throw TransportError("demo habs answer only while the app is open") },
            clientLabel: clientLabel
        )
        fleet.approvals = ApprovalCenter(board: fleet.board, answerer: answerer, defaults: defaults)
        addSettings(to: fleet, defaults: defaults)
    }

    /// Capcom's personal tools (capcom-service.md 8.1, 8.5): the device context reporter with
    /// CoreLocation and EventKit, and the card writer. A put goes on the live connection of the
    /// home hab; in the background, on a one-shot connection to the last home seen.
    @MainActor
    static func addDeviceContext(to fleet: Fleet, defaults: UserDefaults) {
        fleet.capcom.cards.writer = SystemEventWriter()
        fleet.capcom.cards.label = clientLabel
        let r = DeviceContextReporter(prefs: CapcomPrefs(defaults: defaults), location: SystemLocationSource(), calendar: SystemCalendarSource())
        let answerer = fleet.approvals?.answerer
        r.send = { [weak fleet] p in
            guard let fleet else { return false }
            if await fleet.sendDeviceContextLive(p) { return true }
            guard !fleet.isActive, let host = fleet.deviceContextHome, let answerer else { return false }
            return await BackgroundWork.run("device context") {
                (try? await answerer.call(host: host, HabMethods.deviceContextPut, p)) != nil
            }
        }
        fleet.capcom.deviceContext = r
        r.launch()
    }

    /// How long `confirm.answer` may take: a confirm returns once the hab ran
    /// the start, which it gives 60 s (capcom.md 6.4).
    static let confirmAnswerTimeout: Duration = .seconds(75)

    /// Confirmation cards (capcom.md 6.1): answers and the target list go
    /// through each hab's live connection.
    @MainActor
    static func confirmCenter(_ fleet: Fleet) -> ConfirmCenter {
        ConfirmCenter(board: fleet.board, answer: { [weak fleet] habID, p in
            guard let conn = fleet?.connections.first(where: { $0.id == habID }) else {
                throw TransportError("that hab is no longer in the app")
            }
            return try await conn.call(HabMethods.confirmAnswer, p, timeout: confirmAnswerTimeout)
        }, list: { [weak fleet] habID in
            guard let conn = fleet?.connections.first(where: { $0.id == habID }) else {
                throw TransportError("that hab is no longer in the app")
            }
            return try await conn.call(HabMethods.confirmList, ConfirmListParams())
        })
    }

    /// Settings and levels (app.md 20): the hab-side writes go through each
    /// hab's connection; the app-side rows read and write where they live.
    @MainActor
    static func addSettings(to fleet: Fleet, defaults: UserDefaults) {
        let center = SettingsCenter(defaults: defaults) { [weak fleet] habID, params in
            guard let conn = fleet?.connections.first(where: { $0.id == habID }) else {
                throw TransportError("that hab is no longer in the app")
            }
            return try await conn.call(HabMethods.settingsSet, params)
        }
        let voice = fleet.voice.settings
        center.ports[SettingsRegistry.voiceYesAllows] = AppSettingPort(
            get: { .bool(voice.value.yesAllows) },
            set: { v in if case .bool(let b) = v { voice.value.yesAllows = b } }
        )
        #if os(iOS)
        if let ssh = fleet.ssh {
            center.ports[SettingsRegistry.sshRequireFaceID] = AppSettingPort(
                get: { .bool(ssh.faceID) },
                set: { v in if case .bool(let b) = v { try await ssh.setFaceID(b) } }
            )
        }
        #endif
        fleet.settings = center
    }

    /// Usage readings and alerts. Demo mode posts no notification and keeps
    /// its readings and alert marks in a defaults suite of its own, cleared
    /// at each start, so the widget and the real alert state never see them.
    @MainActor
    static func usageCenter(demo: Bool) -> UsageCenter {
        guard demo, let d = UserDefaults(suiteName: demoUsageSuite) else {
            return UsageCenter(notifier: SystemUsageNotifier())
        }
        d.removePersistentDomain(forName: demoUsageSuite)
        let c = UsageCenter(notifier: NoopUsageNotifier(), defaults: d)
        c.reloadWidgets = {}
        return c
    }

    static let demoUsageSuite = "flightdeck.demo.usage"

    /// Drops readings seeded from the snapshot whose hab is no longer in the
    /// app (a config edit or a removed SSH entry between launches).
    @MainActor
    static func pruneUsage(_ fleet: Fleet) {
        fleet.usage?.book.retain(habIDs: Set(fleet.connections.map(\.id)))
    }

    /// The in-app SSH carrier's habs. iPhone and iPad make the device key on
    /// first start. The Mac keeps the system ssh as its default; it loads its
    /// key only when an entry needs it.
    @MainActor
    static func addSSH(to fleet: Fleet, environment env: [String: String]) {
        let listURL = SSHHabList.path(environment: env)
        let ssh = SSHSetup(keys: DeviceKeys(store: KeychainStore()), listURL: listURL, fleet: fleet, clientLabel: clientLabel, clientVersion: version)
        fleet.ssh = ssh
        #if os(iOS)
        ssh.loadKey()
        #endif
        ssh.connectAll()
    }

    /// Push registration, the approval center and the notification actions
    /// (app.md 7, 8). The actions are installed at launch, so iOS finds the
    /// delegate when an action wakes the app in the background.
    @MainActor
    static func addPush(to fleet: Fleet, environment env: [String: String]) {
        let book = HabBook(url: HabBook.path(environment: env))
        fleet.book = book
        // A connection whose hab another connection reaches stays off the board (app.md 10.5).
        fleet.noteDevices(from: book)
        fleet.push = PushRegistrar()
        let keys = fleet.ssh?.keys
        let listURL = SSHHabList.path(environment: env)
        let answerer = ApprovalAnswerer(
            live: { [weak fleet] host in
                guard let fleet, let e = book.entry(host: host) else { return nil }
                return fleet.connections.first { $0.id == e.connection }
            },
            oneShot: { host in
                try oneShotTransport(host: host, book: book, keys: keys, listURL: listURL, environment: env)
            },
            clientLabel: clientLabel
        )
        let center = ApprovalCenter(board: fleet.board, answerer: answerer)
        center.post = { title, body, meta in await HabActions.post(title, body, meta: meta) }
        center.withdraw = { ids in await HabActions.withdraw(requests: ids) }
        center.lockedSigning = { host in lockedSigning(host: host, book: book, keys: keys, listURL: listURL) }
        fleet.approvals = center
        let actions = HabActions(keys: keys, listURL: listURL)
        actions.approvals = center
        actions.usage = fleet.usage?.book
        actions.capcom = fleet.capcom
        actions.rounds = fleet.rounds
        actions.onScreen = { [weak fleet] meta in fleet?.onScreen(meta) ?? false }
        actions.install()
        fleet.keepAlive.append(actions)
        #if os(iOS)
        let tracker = LiveActivityTracker(board: fleet.board, push: fleet.push!, caller: answerer, host: SystemActivities())
        fleet.activities = tracker
        ActivityAnswerBridge.handler = { hab, pane, request, allow in
            await activityAnswer(center: center, tracker: tracker, hab: hab, pane: pane, request: request, allow: allow)
        }
        #endif
    }

    /// Allow or Deny from the Live Activity: answer, then drop the buttons.
    @MainActor
    static func activityAnswer(center: ApprovalCenter, tracker: LiveActivityTracker, hab: String, pane: String, request: String, allow: Bool) async {
        guard let o = await center.answerFromActivity(host: hab, pane: pane, request: request, allow: allow) else { return }
        await tracker.answered(pane: pane, request: request, outcome: o)
        // The needs-you widget's Deny runs here too: an answer that landed, or a request already
        // closed, leaves the widget at once, though no connection may be up to say so (15.4).
        switch o {
        case .answered, .refused, .probablyAnswered: NeedsYouPublisher.drop(request: request, reload: reloadNeedsYou)
        case .failed, .unreachable: break
        }
    }

    /// Asks the needs-you widget to reload.
    static func reloadNeedsYou() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: NeedsYouSnapshot.widgetKind)
        #endif
    }

    /// With the device locked, whether the key of the hab a push named can
    /// sign (app.md 16.4). Before the first unlock the app's files cannot
    /// be read either, so an entry that cannot be found asks the Keychain.
    /// A hab outside the in-app SSH carrier is left to the dial to report.
    static func lockedSigning(host: String, book: HabBook, keys: DeviceKeys?, listURL: URL?) -> LockedSigning {
        guard let keys else { return .ready }
        guard let e = book.entry(host: host),
              let list = try? SSHHabList.load(from: listURL) else {
            return keys.storeReadable() ? .ready : .beforeFirstUnlock
        }
        guard e.connection.hasPrefix("nio:") else { return .ready }
        let id = String(e.connection.dropFirst(4))
        guard let entry = list.habs.first(where: { $0.id == id }) else { return .ready }
        return keys.lockedSigning(keyID: entry.keyID, entry: entry.moveMark)
    }

    /// A transport for one call to the hab a push named, from the hab book.
    static func oneShotTransport(host: String, book: HabBook, keys: DeviceKeys?, listURL: URL?, environment env: [String: String]) throws -> Transport {
        guard let e = book.entry(host: host) else {
            throw TransportError("\(host) is not a hab this app has connected to")
        }
        if e.connection.hasPrefix("nio:") {
            let id = String(e.connection.dropFirst(4))
            guard let keys, let entry = try SSHHabList.load(from: listURL).habs.first(where: { $0.id == id }) else {
                throw TransportError("that hab is no longer in the app")
            }
            if (try? keys.signingSource(keyID: entry.keyID, entry: entry.moveMark))?.requiresBiometry == true {
                // No Face ID prompt in the background: fail fast, never hang.
                throw TransportError("the SSH key needs Face ID: open Flightdeck to answer")
            }
            return try entry.transport(keys: keys)
        }
        let config = (try? HabListConfig.load(environment: env)) ?? .localOnly
        for (i, h) in config.habs.enumerated() where h.id(index: i) == e.connection {
            return try h.transport(environment: env)
        }
        throw TransportError("that hab is no longer in the app")
    }

    /// This device's hello label: its kind and a short id kept in the app's defaults, such as
    /// "iPhone 3F2A". Each device needs its own: the hab keys device context and card answers
    /// by it (capcom-service.md 8.1, 8.5).
    @MainActor static var clientLabel: String { DeviceLabel.label(kind: DeviceLabel.kind) }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}

/// A distinct, stable label for this device: the kind of device and four hex characters made
/// once and kept. It names nothing personal.
public enum DeviceLabel {
    static let suffixKey = "flightdeck.device_label_suffix"

    @MainActor
    public static var kind: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }

    public static func label(kind: String, defaults: UserDefaults = .standard) -> String {
        var suffix = defaults.string(forKey: suffixKey) ?? ""
        if suffix.count != 4 || suffix.contains(where: { !$0.isHexDigit }) {
            suffix = String(format: "%04X", UInt16.random(in: .min ... .max))
            defaults.set(suffix, forKey: suffixKey)
        }
        return "\(kind) \(suffix)"
    }
}

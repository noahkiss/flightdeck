import Foundation
import HabAPI

/// Every hab connection and the board they feed, plus the lifecycle rule:
/// connected while visible, disconnected in the background (app.md 12.1).
///
/// - iPhone and iPad: visible while the scene is active.
/// - Mac: visible while any window is open.
@MainActor
public final class Fleet {
    public let board: Board
    public private(set) var connections: [HabConnection] = []
    /// Demo or test habs kept alive with the fleet.
    public var keepAlive: [AnyObject] = []
    public private(set) var isActive = false
    /// Demo habs fill the board: `-FlightdeckDemo YES`, or "Look around with demo data" on
    /// first run (app.md 3.9). First run and the push prompt stay away.
    public var isDemo = false
    /// Open terminal views; their data connections follow the lifecycle too.
    public let terminals = TerminalRegistry()
    /// The in-app SSH carrier's keys and hab entries; nil in demo mode.
    public var ssh: SSHSetup?
    /// Push registration with every hab (app.md 8.1); nil in demo mode.
    public var push: PushRegistrar?
    /// The approval sheet and answers from outside the app (app.md 7).
    public var approvals: ApprovalCenter?
    /// Host id to connection, for answers from the background.
    public var book: HabBook?

    /// The connection of a hab in the app, by host id.
    public func connection(_ id: String) -> HabConnection? { connections.first { $0.id == id } }
    /// The session's Live Activity (app.md 9); iPhone and iPad only.
    public var activities: LiveActivityTracker?
    /// Usage readings, alerts and the widget snapshot (app.md 14, 15).
    public var usage: UsageCenter?
    /// Files opened from another app on their way to a session (app.md 4.4).
    public let files = SendFileCenter()
    /// Settings and levels (app.md 20).
    public var settings: SettingsCenter?
    /// Confirmation cards (capcom.md 6.1).
    public var confirms: ConfirmCenter?
    /// The sessions App Intents and Spotlight know (app.md 3.19); nil in demo mode.
    public var directory: SessionDirectory?
    /// The needs-you widget's snapshot (app.md 15.4); nil in demo mode.
    public var needsYou: NeedsYouPublisher?
    /// Routes from App Intents, until a window takes them (app.md 3.19).
    public let routes = AppRoutes()
    /// Opens Capcom with context attached (capcom.md 8.2, 8.4).
    public private(set) lazy var capcom = CapcomCenter(habs: .init(
        connection: { [weak self] id in self?.connections.first { $0.id == id } },
        chat: { [unowned self] t in self.chat(for: t) },
        label: { [weak self] id in self?.board.habs.first { $0.id == id }?.label ?? id },
        online: { [weak self] id in self?.board.habs.first { $0.id == id }?.state.status == .online },
        device: { [weak self] d in self?.habID(device: d) },
        allOnline: { [weak self] in self?.board.habs.allSatisfy { $0.state.status == .online } ?? true },
        statuses: { [weak self] in self?.board.habs.map { ($0.id, $0.state.status) } ?? [] },
        hasCapcom: { [weak self] id in
            self?.board.habs.first { $0.id == id }?.state.welcome?.capabilities.contains(CapcomChip.capability) ?? false
        }))

    /// New session: the form's choices and the start (app.md 3.10).
    public private(set) lazy var newSessions = NewSessionCenter(
        board: board,
        connection: { [weak self] id in self?.connections.first { $0.id == id } })
    /// Close, rename and restart from a row (app.md 3.11).
    public private(set) lazy var sessionActions = SessionActionCenter(
        board: board,
        connection: { [weak self] id in self?.connections.first { $0.id == id } })
    /// Rounds on every hab (rounds.md 10, app.md 21).
    public private(set) lazy var rounds = RoundCenter(
        board: board, defaults: roundDefaults,
        connection: { [weak self] id in self?.connections.first { $0.id == id } },
        alwaysOn: { [weak self] in self?.capcom.alwaysOn ?? [] })
    /// Agent groups on every hab (groups.md 5.4).
    public private(set) lazy var groups = GroupCenter(
        board: board,
        connection: { [weak self] id in self?.connections.first { $0.id == id } },
        device: { [weak self] d in self?.habID(device: d) })
    /// Where the rounds center keeps the board filter; tests set their own before first use.
    public var roundDefaults: UserDefaults = .standard

    /// The hab with this device id: a live welcome's, else the hab book's.
    func habID(device: String) -> String? {
        if let h = board.habs.first(where: { $0.state.welcome?.deviceId == device }) { return h.id }
        guard let c = book?.entry(device: device)?.connection, connections.contains(where: { $0.id == c }) else { return nil }
        return c
    }
    /// The app icon or Dock tile badge (app.md 7.9); nil sets none.
    public var badge: AppBadge? {
        didSet { badgeChanged() }
    }

    /// Hands the board's needs-you count to the badge.
    public func badgeChanged() {
        badge?.update(board.needsYouCount, active: isActive, online: board.onlineCount, habs: board.habs.count)
    }
    /// `session.focus` reports for the session views on screen (app.md 8.6).
    public private(set) lazy var focus: FocusReporter = makeFocus()

    private func makeFocus() -> FocusReporter {
        FocusReporter { [weak self] habID, params in
            guard let conn = self?.connections.first(where: { $0.id == habID }) else { return }
            _ = try? await conn.call(HabMethods.sessionFocus, params)
        }
    }

    /// Voice mode and dictation (app.md 13). Its connection hold keeps the
    /// session's hab connected in the background while voice mode is open.
    public private(set) lazy var voice: VoiceKit = {
        let k = VoiceKit()
        k.hold = { [weak self] id, on in self?.holdForVoice(id, on) }
        return k
    }()

    /// Habs voice mode keeps connected in the background, with a count per hab.
    public private(set) var voiceHolds: [String: Int] = [:]

    /// Holds or releases a hab's connection for voice mode (app.md 13.1, the
    /// one exception to 12.1). A release in the background closes it then.
    public func holdForVoice(_ habID: String, _ on: Bool) {
        let n = max(0, voiceHolds[habID, default: 0] + (on ? 1 : -1))
        voiceHolds[habID] = n == 0 ? nil : n
        guard n == 0, !on, !isActive, !wanted, let c = connections.first(where: { $0.id == habID }) else { return }
        Task { await c.stop() }
    }

    private var consumers: [Task<Void, Never>] = []
    private var windows = 0
    private var check: Task<Void, Never>?
    private var wanted = false
    private var transition: Task<Void, Never>?
    let log = AppLog(category: "lifecycle")
    /// The network watch (app.md 10.2), while one runs.
    var networkWatch: Task<Void, Never>?
    /// How many times every hab was retried at once (a network change, pull to refresh).
    public private(set) var retries = 0

    /// Retries every hab's connection now, skipping its backoff wait (app.md 10.2). With
    /// `probe`, a connection that looks online pings and reconnects when the ping goes unanswered.
    public func retryAll(probe: Bool = false) async {
        retries += 1
        for c in connections where !parked.contains(c.id) {
            await c.retryNow()
            if probe { await c.probe() }
        }
    }

    /// How long after going to the background the open-stream check runs.
    public var checkDelay: Duration = .seconds(10)
    /// The last result of that check: open streams after the delay.
    public private(set) var lastBackgroundCheck: Int?

    public init(board: Board) {
        self.board = board
    }

    public convenience init() {
        self.init(board: Board())
    }

    // MARK: - Twins: one hab reached by two connections (app.md 10.5)

    /// Twin connection id to the id of the connection kept for its hab. A twin reaches the same
    /// hab (the same device id) as the kept connection: it stays off the board, and nothing else
    /// in the app hears from it.
    public private(set) var twins: [String: String] = [:]
    /// Twins that are stopped: their kept connection has welcomed. The lifecycle skips them.
    public private(set) var parked: Set<String> = []
    /// Each connection's hab device id: its last welcome's, else the one stored for it.
    private var devices: [String: String] = [:]
    /// Connections that have welcomed since launch.
    private var welcomed: Set<String> = []
    /// Each connection's own label, as added.
    private var ownLabels: [String: String] = [:]

    /// Notes the device ids the hab book holds for connections that have none yet, so a twin
    /// stays off the board before it connects. A welcome's device id replaces it.
    public func noteDevices(from book: HabBook) {
        for c in connections where devices[c.id] == nil {
            if let d = book.entry(connection: c.id)?.device, !d.isEmpty { devices[c.id] = d }
        }
        resolveTwins()
    }

    /// Groups the connections by device id. Each group keeps the first added that has
    /// welcomed, else the first added; the rest are twins. A twin is stopped only once its kept
    /// connection has welcomed, so a stored id never keeps the one working entry from dialling.
    /// The kept hab shows its own label, else the first label among its twins.
    private func resolveTwins() {
        var groups: [String: [HabConnection]] = [:]
        for c in connections {
            if let d = devices[c.id] { groups[d, default: []].append(c) }
        }
        var next: [String: String] = [:]
        var nextParked: Set<String> = []
        for members in groups.values where members.count > 1 {
            let kept = members.first { welcomed.contains($0.id) } ?? members[0]
            for m in members where m.id != kept.id {
                next[m.id] = kept.id
                if welcomed.contains(kept.id) { nextParked.insert(m.id) }
            }
        }
        let old = twins, oldParked = parked
        twins = next
        parked = nextParked
        for c in connections where next[c.id] != nil && old[c.id] == nil { hideTwin(c) }
        for c in connections where old[c.id] != nil && next[c.id] == nil {
            board.register(id: c.id, label: ownLabels[c.id], endpoint: c.transport.endpoint)
            Task { @MainActor [weak self] in
                let st = await c.state
                if let self, self.twins[c.id] == nil { self.board.update(c.id, st) }
            }
        }
        for c in connections where nextParked.contains(c.id) && !oldParked.contains(c.id) {
            Task { await c.stop() }
        }
        for c in connections where oldParked.contains(c.id) && !nextParked.contains(c.id) && isActive {
            Task { await c.start() }
        }
        for c in connections where next[c.id] == nil {
            let label = ownLabels[c.id] ?? connections.lazy.filter { next[$0.id] == c.id }.compactMap { self.ownLabels[$0.id] }.first
            board.setLabel(id: c.id, label: label)
        }
        if next != old {
            badgeChanged()
            publishSessions()
        }
    }

    /// A connection became a twin: off the board and out of every center.
    private func hideTwin(_ conn: HabConnection) {
        log.info("connection \(conn.id) reaches the same hab as \(self.twins[conn.id] ?? ""): kept off the board")
        board.unregister(id: conn.id)
        push?.forget(id: conn.id)
        book?.forget(connection: conn.id)
        usage?.book.forget(habID: conn.id)
        settings?.forget(habID: conn.id)
        capcom.forget(habID: conn.id)
    }

    /// Adds a hab connection and feeds its states to the board. `device` is the hab's device
    /// id when it is stored with the entry (a pairing), so a twin is known before it connects.
    public func add(_ conn: HabConnection, label: String?, device: String? = nil) {
        connections.append(conn)
        if let label { ownLabels[conn.id] = label }
        board.register(id: conn.id, label: label, endpoint: conn.transport.endpoint)
        if let device, !device.isEmpty { devices[conn.id] = device }
        resolveTwins()
        let b = board
        consumers.append(Task { @MainActor [weak self] in
            var lastSnapshot = 0
            var lastCatalog = 0
            for await s in conn.updates {
                if let self, let d = s.welcome?.deviceId, !d.isEmpty,
                   self.devices[conn.id] != d || !self.welcomed.contains(conn.id) {
                    self.devices[conn.id] = d
                    self.welcomed.insert(conn.id)
                    self.resolveTwins()
                }
                // A twin's states go nowhere.
                if self?.twins[conn.id] != nil { continue }
                b.update(conn.id, s)
                self?.settings?.update(habID: conn.id, label: b.habs.first { $0.id == conn.id }?.label ?? conn.id, state: s)
                self?.refreshChats(habID: conn.id)
                if let u = self?.usage {
                    u.update(habID: conn.id, label: b.habs.first { $0.id == conn.id }?.label ?? conn.id, state: s)
                }
                // Each connection applies one snapshot first: a new count while
                // online is a new connection, with a client that knows nothing.
                if s.status == .online, s.snapshots != lastSnapshot {
                    lastSnapshot = s.snapshots
                    self?.connectionOnline(conn, s)
                } else if s.status != .online {
                    self?.push?.connectionOffline(id: conn.id)
                }
                // The hab's own catalog changed: read the Capcom home again (app.md 4.10).
                if s.catalogChanges != lastCatalog {
                    lastCatalog = s.catalogChanges
                    if s.status == .online {
                        let id = conn.id, g = s.catalogGeneration
                        Task { @MainActor [weak self] in
                            await self?.capcom.catalogChanged(id, generation: g)
                            await self?.deviceContextHomeCheck()
                        }
                    }
                }
                self?.approvals?.boardChanged()
                self?.confirms?.boardChanged()
                self?.capcom.boardChanged()
                self?.rounds.boardChanged()
                self?.activities?.boardChanged()
                self?.badgeChanged()
                self?.publishSessions()
            }
        })
        if isActive, !parked.contains(conn.id) {
            Task { await conn.start() }
        }
    }

    /// Stops a hab's connection and removes it and its rows. Its twins are their own habs again.
    public func remove(id: String) async {
        guard let i = connections.firstIndex(where: { $0.id == id }) else { return }
        let conn = connections.remove(at: i)
        consumers.remove(at: i).cancel()
        devices[id] = nil
        welcomed.remove(id)
        ownLabels[id] = nil
        resolveTwins()
        await conn.stop()
        board.unregister(id: id)
        push?.forget(id: id)
        book?.forget(connection: id)
        usage?.book.forget(habID: id)
        settings?.forget(habID: id)
        capcom.forget(habID: id)
        drafts.forget(habID: id)
        badgeChanged()
        publishSessions()
    }

    /// A connection reached online: note its host id for background answers,
    /// register for push, then repeat the focus the new client does not know.
    /// The registration binds this client to the device id, so the focus
    /// report after it counts for the device (hab-logic-api.md 3.9, Presence).
    private func connectionOnline(_ conn: HabConnection, _ s: HabState) {
        guard let w = s.welcome else { return }
        let label = board.habs.first { $0.id == conn.id }?.label ?? w.host.id
        book?.record(host: w.host.id, connection: conn.id, label: label, device: w.deviceId)
        push?.connectionOnline(conn, welcome: w)
        let id = conn.id
        Task { @MainActor [weak self] in
            await self?.push?.settle(id: id)
            self?.focus.connectionOnline(habID: id)
        }
        Task { @MainActor [weak self] in
            await self?.settings?.connectionOnline(habID: id)
        }
        // Where Capcom runs, for the Capcom view (app.md 4.10); the home takes this device's
        // context (capcom-service.md 8.1).
        Task { @MainActor [weak self] in
            await self?.capcom.habOnline(id)
            await self?.deviceContextHomeCheck(online: id)
        }
    }

    /// The host id of the Capcom home a put last reached: the background put's target.
    static let deviceContextHomeKey = "capcom.device_context.home"
    public var deviceContextHome: String? { roundDefaults.string(forKey: Self.deviceContextHomeKey) }
    /// The home the reporter last sent its whole context to on coming online.
    private var deviceContextHab: String?

    /// The Capcom home that takes device context: the hab the catalogs name as home, online,
    /// with `device-context` in its welcome. A hab that runs a Capcom engine without the mark
    /// lists the capability too, so the capability alone is not enough.
    func deviceContextConnection() async -> HabConnection? {
        guard case .ready(let id) = capcom.entry, let c = connection(id),
              await c.isWelcomed, await c.has(capability: DeviceContextReporter.capability) else { return nil }
        return c
    }

    /// Sends the whole context when the home comes online or moves (capcom-service.md 8.1).
    func deviceContextHomeCheck(online: String? = nil) async {
        guard let r = capcom.deviceContext, let c = await deviceContextConnection() else { return }
        guard c.id == online || c.id != deviceContextHab else { return }
        deviceContextHab = c.id
        await r.homeOnline()
    }

    /// Sends a `device.context.put` on the live connection of the Capcom home; false when it is
    /// not online or the call failed. A hab that lost the mark meanwhile refuses it with
    /// `unavailable`, which is no failure to show: the next home gets it. The hab never passes
    /// it to a peer, so no other hab gets it.
    public func sendDeviceContextLive(_ p: DeviceContextPutParams) async -> Bool {
        guard let c = await deviceContextConnection() else { return false }
        do {
            _ = try await c.call(HabMethods.deviceContextPut, p)
            if let host = await c.state.welcome?.host.id {
                roundDefaults.set(host, forKey: Self.deviceContextHomeKey)
            }
            return true
        } catch {
            return false
        }
    }

    /// Connects every hab (visible) or closes every connection (background).
    /// Returns once every connection has started or closed. Calls run one after
    /// another, and the last wanted state wins, so a quick background and
    /// foreground never leaves some habs stopped.
    public func setActive(_ active: Bool) async {
        wanted = active
        let previous = transition
        let t = Task { @MainActor in
            await previous?.value
            await self.converge()
        }
        transition = t
        await t.value
    }

    /// Applies `wanted` until it holds; a call that arrived meanwhile changes it.
    private func converge() async {
        while wanted != isActive {
            let active = wanted
            isActive = active
            check?.cancel()
            if active {
                log.info("foreground: connecting \(self.connections.count) habs")
                for c in connections where !parked.contains(c.id) { await c.start() }
                for c in connections where !parked.contains(c.id) { await c.retryNow() }
                terminals.setActive(true)
                focus.setActive(true)
                Task { @MainActor [weak self] in await self?.capcom.deviceContext?.appOpened() }
            } else {
                // Tell the habs the session left the screen before the
                // connections close; a hab that misses it drops the focus
                // with the connection anyway.
                focus.setActive(false)
                // iOS may end the app in the background: write what was typed now.
                drafts.flush()
                await Self.within(.seconds(1)) { await self.focus.flush() }
                terminals.setActive(false)
                for c in connections where voiceHolds[c.id] == nil { await c.stop() }
                // iOS may suspend the app before the delayed check runs, so log the count now too.
                log.notice("background: closed \(self.connections.count) habs, \(self.openStreams()) open streams")
                let delay = checkDelay
                check = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: delay)
                    guard let self, !Task.isCancelled, !self.isActive else { return }
                    let n = self.openStreams()
                    self.lastBackgroundCheck = n
                    self.log.notice("background check: \(n) open streams \(delay.components.seconds) s after going to the background")
                }
            }
        }
    }

    /// Runs `work`, giving up on it after `limit`.
    static func within(_ limit: Duration, _ work: @escaping @MainActor @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await work() }
            g.addTask { try? await Task.sleep(for: limit) }
            await g.next()
            g.cancelAll()
        }
    }

    /// iPhone and iPad: the scene phase decides. `inactive` (a sheet from the
    /// system, the app switcher) keeps the connections; it only starts the
    /// Live Activity, which ActivityKit allows only while the app is in front.
    public func scene(active: Bool?) {
        guard let active else {
            // On its way out the scene turns inactive first: the last moment
            // ActivityKit lets the app start a Live Activity (app.md 9.1).
            if isActive { Task { await activities?.start() } }
            return
        }
        Task { await setActive(active) }
    }

    /// Mac: a window opened.
    public func windowOpened() {
        windows += 1
        if windows == 1 { Task { await setActive(true) } }
    }

    /// Mac: a window closed. The last one disconnects every hab.
    public func windowClosed() {
        windows = max(0, windows - 1)
        if windows == 0 { Task { await setActive(false) } }
    }

    /// Mac: the board windows open now, so the menu bar's Open Flightdeck (app.md 3.17) opens
    /// one only when none is.
    public private(set) var boardWindows = 0

    public func boardWindowOpened() { boardWindows += 1 }

    public func boardWindowClosed() { boardWindows = max(0, boardWindows - 1) }

    /// Finds a hab's connection by id, for views opened from a board row.
    public var lookup: HabConnectionLookup {
        HabConnectionLookup { [weak self] id in self?.connections.first { $0.id == id } }
    }

    // MARK: - Chat

    private final class WeakChat {
        weak var model: ChatModel?
        init(_ m: ChatModel) { model = m }
    }

    private var chats: [WeakChat] = []

    /// The chat model of a session, shared while any view holds it. A session is one model
    /// whatever pane a caller names with it.
    public func chat(for target: SessionTarget) -> ChatModel {
        chats.removeAll { $0.model == nil }
        if let m = chats.first(where: { w in
            guard let t = w.model?.target else { return false }
            if let s = target.session { return t.habID == target.habID && t.session == s }
            return t == target
        })?.model { return m }
        let conn = connections.first { $0.id == target.habID }
        let m = ChatModel(target: target, connection: conn)
        m.onSent = { [weak self] t in self?.activities?.noteSent(t) }
        m.capcom = capcom
        m.show = chatShow
        if let h = board.habs.first(where: { $0.id == target.habID }) {
            m.update(ChatContext.of(target, hab: h))
        }
        chats.append(WeakChat(m))
        return m
    }

    /// What the chat views show (app.md 4.11), kept on the device.
    public private(set) lazy var chatShow = ChatShowStore()
    /// The composer's draft per session (app.md 4.2). In memory until the app gives it its
    /// defaults (`AppFleet.make`), so a test never writes the runner's own.
    public var drafts = DraftStore(defaults: nil)

    private func refreshChats(habID: String) {
        guard let h = board.habs.first(where: { $0.id == habID }) else { return }
        // An online hab lists every session it has: overrides of the rest go (app.md 4.11).
        if h.state.status == .online {
            chatShow.prune(habID: habID, sessions: Set(h.state.store.sessions.keys), panes: Set(h.state.store.panes.keys))
            drafts.prune(habID: habID, sessions: Set(h.state.store.sessions.keys), panes: Set(h.state.store.panes.keys))
        }
        for w in chats {
            guard let m = w.model, m.target.habID == habID else { continue }
            m.update(ChatContext.of(m.target, hab: h))
        }
    }

    /// Streams still open: real carriers (sockets and pipes) plus fake ones.
    public func openStreams() -> Int {
        var n = OpenStreams.live
        for c in connections {
            if let f = c.transport as? FakeTransport { n += f.openStreams }
        }
        return n
    }
}

import Foundation
import HabAPI
import Observation

public struct BoardSection: Identifiable, Hashable, Sendable {
    public var kind: BoardSectionKind
    public var rows: [BoardRow]
    public var id: String { kind.rawValue }
}

/// One merged model over every hab. Each hab's state comes from its own
/// connection; seq is never compared across habs (hab-logic-api.md 7.9).
@MainActor
@Observable
public final class Board {
    public struct Hab: Identifiable, Sendable, Equatable {
        public var id: String
        /// The label from config, or a twin connection's (`Fleet.twins`); nil uses the hab's host id.
        public var configLabel: String?
        public var endpoint: String
        public var state = HabState()

        /// The label every row of this hab shows.
        public var label: String { configLabel ?? state.welcome?.host.id ?? state.store.host ?? id }
    }

    public private(set) var habs: [Hab] = []
    public private(set) var sections: [BoardSection] = []

    /// Called when the owner opens a row. Chat and terminal views attach here.
    @ObservationIgnored public var onOpen: ((SessionTarget) -> Void)?

    @ObservationIgnored private var seen: Set<String> = []
    /// When each row entered its current rank, so a row moves only when its group changes.
    @ObservationIgnored private var entered: [String: (rank: BoardRank, at: Date)] = [:]
    @ObservationIgnored private let now: () -> Date

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Adds a hab, in config order.
    public func register(id: String, label: String?, endpoint: String) {
        guard !habs.contains(where: { $0.id == id }) else { return }
        habs.append(Hab(id: id, configLabel: label, endpoint: endpoint))
        rebuild()
    }

    /// Sets the label a hab shows in place of its host id; nil shows the host id.
    public func setLabel(id: String, label: String?) {
        guard let i = habs.firstIndex(where: { $0.id == id }), habs[i].configLabel != label else { return }
        habs[i].configLabel = label
        rebuild()
    }

    /// Removes a hab and its rows.
    public func unregister(id: String) {
        habs.removeAll { $0.id == id }
        rebuild()
    }

    /// Replaces one hab's state.
    public func update(_ id: String, _ state: HabState) {
        guard let i = habs.firstIndex(where: { $0.id == id }) else { return }
        guard habs[i].state != state else { return }
        habs[i].state = state
        rebuild()
    }

    /// How many rows each window opened, so a waiting restore sees any open in its own window
    /// (app.md 3.12). Opens with no window count under nil.
    public private(set) var opensByWindow: [UUID?: Int] = [:]

    /// How many rows `window` opened.
    public func opens(in window: UUID?) -> Int { opensByWindow[window] ?? 0 }

    /// Opens a row: marks a `done` seen, then calls `onOpen`. `window` is the window it opens
    /// in, for that window's restore.
    public func open(_ row: BoardRow, window: UUID? = nil) {
        noteOpen(window: window)
        markSeen(row)
        onOpen?(row.target)
    }

    /// Counts an open in `window` that opened no row (a row's approval sheet).
    public func noteOpen(window: UUID?) {
        opensByWindow[window, default: 0] += 1
    }

    // MARK: - Read and unread (app.md 3.16)

    /// A `done` row: unseen ones are unread.
    public func canMark(_ row: BoardRow) -> Bool { row.state == .done && row.seenKey != nil }

    /// Marks a `done` row read, as opening it does.
    public func markSeen(_ row: BoardRow) {
        guard canMark(row), let k = row.seenKey, !seen.contains(k) else { return }
        seen.insert(k)
        rebuild()
    }

    /// Puts a read `done` row back in Needs you.
    public func markUnseen(_ row: BoardRow) {
        guard canMark(row), let k = row.seenKey, seen.contains(k) else { return }
        seen.remove(k)
        rebuild()
    }

    /// Marks every unread `done` row read.
    public func markAllSeen() {
        let keys = rows.filter { $0.rank == .doneUnseen }.compactMap(\.seenKey)
        guard !keys.isEmpty else { return }
        seen.formUnion(keys)
        rebuild()
    }

    /// Unread `done` rows on the board.
    public var unreadCount: Int { rows.filter { $0.rank == .doneUnseen }.count }

    public var rows: [BoardRow] { sections.flatMap(\.rows) }

    /// Sessions that need the owner, plus confirmations that wait for an
    /// answer, across online habs (the app badge; app.md 7.9).
    public var needsYouCount: Int {
        let online = Set(habs.filter { $0.state.status == .online }.map(\.id))
        let rows = sections.first { $0.kind == .needsYou }?.rows.filter { online.contains($0.target.habID) }.count ?? 0
        return rows + waitingConfirmations
    }

    /// Open confirmations that are not records, across online habs.
    public var waitingConfirmations: Int {
        habs.filter { $0.state.status == .online }.reduce(0) { $0 + $1.state.confirmations.open.filter(\.asks).count }
    }

    public var onlineCount: Int { habs.filter { $0.state.status == .online }.count }

    private func rebuild() {
        var all: [BoardRow] = []
        let t = now()
        // A member's group lives on its home hab, which may be another hab than the member's.
        var groups: [String: String] = [:]
        for h in habs {
            for g in h.state.groups.values { groups[g.id] = g.title }
        }
        for h in habs {
            // A hab whose revision does not fit shows "update needed"; its rows are hidden, not stale.
            if case .updateNeeded = h.state.status { continue }
            var rows = BoardRows.build(habID: h.id, host: h.label, store: h.state.store, seen: seen, rounds: h.state.rounds, groups: groups)
            if h.state.status == .offline {
                for i in rows.indices {
                    rows[i].offline = true
                    rows[i].offlineSince = h.state.lostAt
                }
            }
            all += rows
        }
        var keep: [String: (rank: BoardRank, at: Date)] = [:]
        for r in all {
            if let e = entered[r.id], e.rank == r.rank {
                keep[r.id] = e
            } else if entered[r.id] == nil {
                // First sight: order by the hab's own stamp when it has one.
                keep[r.id] = (r.rank, r.since ?? t)
            } else {
                keep[r.id] = (r.rank, t)
            }
        }
        entered = keep
        all.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            let ea = keep[a.id]!.at, eb = keep[b.id]!.at
            if ea != eb { return ea > eb }
            return a.id < b.id
        }
        var out: [BoardSection] = []
        for kind in BoardSectionKind.allCases {
            let rows = all.filter { $0.rank.section == kind }
            if !rows.isEmpty { out.append(BoardSection(kind: kind, rows: rows)) }
        }
        sections = out
    }
}

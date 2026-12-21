import CoreGraphics

/// What a session view shows (app.md 3.8, 11): the chat, the terminal, or both side by side.
/// The owner picks it with the Chat | Terminal | Both switch; each window remembers the last pick.
public enum SessionLayout: String, CaseIterable, Identifiable, Sendable {
    case chat = "Chat"
    case terminal = "Terminal"
    case both = "Both"

    public var id: String { rawValue }

    /// The narrowest column that holds chat and terminal side by side (iPad). A Mac window
    /// always holds both.
    public static let bothMin: CGFloat = 900

    /// The layouts the switch offers. The phone and the Capcom view show one at a time; an iPad
    /// column narrower than `bothMin` too. `width` nil: the Mac, where both always fit.
    public static func offered(compact: Bool, capcom: Bool, width: CGFloat?) -> [SessionLayout] {
        if compact || capcom { return [.chat, .terminal] }
        if let width, width < bothMin { return [.chat, .terminal] }
        return allCases
    }

    /// The layout a session view opens in. A session with no agent (a plain shell) opens in
    /// the terminal (app.md 11.1). The phone and the Capcom view open in the chat. Otherwise the
    /// window's last pick, and with none the device's default: Chat on the Mac, Both on iPad.
    public static func opening(saved: String, compact: Bool, capcom: Bool, shell: Bool, mac: Bool) -> SessionLayout {
        if shell { return .terminal }
        if compact || capcom { return .chat }
        if let s = SessionLayout(rawValue: saved) { return s }
        return mac ? .chat : .both
    }

    /// What shows for a pick: the pick when the switch offers it; Both shows the chat while the
    /// column is too narrow for it.
    public static func shown(_ pick: SessionLayout, offered: [SessionLayout]) -> SessionLayout {
        offered.contains(pick) ? pick : .chat
    }
}

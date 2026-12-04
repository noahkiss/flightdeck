import XCTest
@testable import FlightdeckKit

/// A session window's customisable toolbar (app.md 3.13): one id per window kind, fixed items,
/// and controls that turn off instead of leaving.
final class SessionToolbarTests: XCTestCase {
    func testEachWindowKindHasItsOwnID() {
        XCTAssertEqual(SessionToolbar.id(capcom: true), "session.capcom")
        XCTAssertEqual(SessionToolbar.id(capcom: false), "session.agent")
    }

    func testItemsAreFixedPerKind() {
        XCTAssertEqual(SessionToolbar.items(capcom: true).map(\.rawValue),
                       ["view", "new-conversation", "voice", "console", "show-in-chat", "files", "friction"])
        XCTAssertEqual(SessionToolbar.items(capcom: false).map(\.rawValue),
                       ["view", "voice", "console", "show-in-chat", "files", "friction"])
    }

    /// What used to leave the toolbar now turns off: friction before the hab says it takes
    /// notes, the switch and console on the Capcom service, console on a console.
    func testControlsTurnOffInsteadOfLeaving() {
        var c = ChatContext()
        XCTAssertFalse(SessionToolbar.enabled(.friction, context: c, session: true, show: true))
        c.takesFriction = true
        XCTAssertTrue(SessionToolbar.enabled(.friction, context: c, session: true, show: true))
        XCTAssertTrue(SessionToolbar.enabled(.console, context: c, session: true, show: true))
        XCTAssertFalse(SessionToolbar.enabled(.console, context: c, session: false, show: true))
        XCTAssertFalse(SessionToolbar.enabled(.showInChat, context: c, session: true, show: false))
        var console = c
        console.isConsole = true
        XCTAssertFalse(SessionToolbar.enabled(.console, context: console, session: true, show: true))
        var service = c
        service.isCapcom = true
        service.isCapcomService = true
        for item in [SessionToolbar.Item.view, .console, .showInChat] {
            XCTAssertFalse(SessionToolbar.enabled(item, context: service, session: true, show: true), item.rawValue)
        }
        XCTAssertTrue(SessionToolbar.enabled(.newConversation, context: service, session: true, show: true))
    }

    /// The Chat | Terminal | Both switch (app.md 3.8, 11): what it offers, what a session
    /// opens in, and what shows when Both does not fit.
    func testLayoutChoice() {
        XCTAssertEqual(SessionLayout.offered(compact: true, capcom: false, width: nil), [.chat, .terminal], "the phone")
        XCTAssertEqual(SessionLayout.offered(compact: false, capcom: true, width: nil), [.chat, .terminal], "the Capcom view")
        XCTAssertEqual(SessionLayout.offered(compact: false, capcom: false, width: nil), [.chat, .terminal, .both], "the Mac")
        XCTAssertEqual(SessionLayout.offered(compact: false, capcom: false, width: 900), [.chat, .terminal, .both])
        XCTAssertEqual(SessionLayout.offered(compact: false, capcom: false, width: 899), [.chat, .terminal], "a narrow iPad column")

        // The Mac opens in the chat, iPad in both, until the window remembers a pick.
        XCTAssertEqual(SessionLayout.opening(saved: "", compact: false, capcom: false, shell: false, mac: true), .chat)
        XCTAssertEqual(SessionLayout.opening(saved: "", compact: false, capcom: false, shell: false, mac: false), .both)
        XCTAssertEqual(SessionLayout.opening(saved: "Terminal", compact: false, capcom: false, shell: false, mac: true), .terminal)
        XCTAssertEqual(SessionLayout.opening(saved: "Both", compact: false, capcom: false, shell: false, mac: true), .both)
        XCTAssertEqual(SessionLayout.opening(saved: "junk", compact: false, capcom: false, shell: false, mac: true), .chat)
        // A plain shell opens in the terminal; the phone and the Capcom view in the chat.
        XCTAssertEqual(SessionLayout.opening(saved: "Both", compact: false, capcom: false, shell: true, mac: true), .terminal)
        XCTAssertEqual(SessionLayout.opening(saved: "Both", compact: true, capcom: false, shell: false, mac: false), .chat)
        XCTAssertEqual(SessionLayout.opening(saved: "Terminal", compact: false, capcom: true, shell: false, mac: true), .chat)

        // Both in a column too narrow for it shows the chat; the pick stays.
        XCTAssertEqual(SessionLayout.shown(.both, offered: [.chat, .terminal]), .chat)
        XCTAssertEqual(SessionLayout.shown(.both, offered: SessionLayout.allCases), .both)
        XCTAssertEqual(SessionLayout.shown(.terminal, offered: [.chat, .terminal]), .terminal)
    }
}

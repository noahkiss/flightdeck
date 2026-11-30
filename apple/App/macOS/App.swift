import AppKit
import FlightdeckKit
import FlightdeckQuickEntry
import SwiftUI

@main
struct FlightdeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var fleet: Fleet
    /// Quick entry for Capcom (app.md 3.18): its shortcut works with or without a window.
    @State private var quickEntry: QuickEntryController

    init() {
        // app.log opens first, so the fleet's first lines reach it (diagnostics.md 4.10).
        AppLogFile.open()
        // The run marker and MetricKit's payloads (diagnostics.md 6.4).
        AppRunMarker.begin()
        MetricKitCapture.start()
        let fleet = AppFleet.make()
        _fleet = State(initialValue: fleet)
        _quickEntry = State(initialValue: QuickEntryController(fleet: fleet))
        // Shortcuts, Siri and Spotlight reach the fleet (app.md 3.19).
        IntentHost.install(fleet)
    }
    /// The needs-you menu bar extra shows (app.md 3.17).
    @AppStorage(MenuBarSetting.key) private var menuBarShown = true

    /// The menu bar extra writes its binding back on every update, even with the same value. A
    /// write to `@AppStorage` invalidates the App, which updates the extra again: the main
    /// thread spins and no task on the main actor runs. Only a real change is written.
    private var menuBarInserted: Binding<Bool> {
        Binding(get: { menuBarShown }, set: { if $0 != menuBarShown { menuBarShown = $0 } })
    }

    var body: some Scene {
        WindowGroup(id: FlightdeckScene.board) {
            FlightdeckRoot(fleet: fleet)
                // Links and Handoff go to an open board window, not a new one (app.md 3.15).
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .task {
                    appDelegate.fleet = fleet
                    // The Dock tile badge (app.md 7.9); empty at 0.
                    if fleet.badge == nil {
                        fleet.badge = AppBadge { n in
                            NSApp.dockTile.badgeLabel = AppBadge.label(n)
                            return true
                        }
                    }
                }
        }
        .commands {
            FlightdeckCommands(fleet: fleet, askCapcom: { quickEntry.show() })
            // View › Show Toolbar and Customize Toolbar… (app.md 3.13).
            ToolbarCommands()
        }
        // A session in its own window (app.md 3.14); it takes no links.
        WindowGroup(id: FlightdeckScene.session, for: SessionLink.self) { $link in
            SessionWindowRoot(fleet: fleet, link: link)
                // A launch may restore only session windows: the quit flush needs the fleet too.
                .task { appDelegate.fleet = fleet }
        }
        .handlesExternalEvents(matching: [])
        // The Settings window, ⌘, (app.md 3.8).
        Settings {
            FlightdeckSettings(fleet: fleet) { QuickEntrySettings() }
        }
        // Needs you in the menu bar (app.md 3.17); Settings turns it off.
        MenuBarExtra(isInserted: menuBarInserted) {
            NeedsYouMenu(fleet: fleet, askCapcom: { quickEntry.show() })
        } label: {
            NeedsYouMenuBarLabel(board: fleet.board)
        }
        .menuBarExtraStyle(.menu)
    }
}

/// Writes what was typed before the app quits (app.md 4.2): the draft store saves after a
/// pause, which a quit would cut short. A logout or force quit may skip the quit call, so the
/// app also writes when it goes to the background.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var fleet: Fleet?

    func applicationWillResignActive(_ notification: Notification) {
        fleet?.drafts.flush()
    }

    func applicationWillTerminate(_ notification: Notification) {
        fleet?.drafts.flush()
        // A quit is a clean end (diagnostics.md 6.4).
        AppRunMarker.end()
    }
}

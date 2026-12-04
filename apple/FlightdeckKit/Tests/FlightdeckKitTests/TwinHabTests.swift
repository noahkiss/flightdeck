import Foundation
import HabAPI
import XCTest
@testable import FlightdeckKit

/// One hab reached by two connections (app.md 10.5): the Mac's local socket and a paired
/// entry for the same host. The board, the badge count and usage show it once.
@MainActor
final class TwinHabTests: XCTestCase {
    private func usageDefaults() -> UserDefaults {
        let name = "flightdeck.tests.twins"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func account(_ key: String, _ pct: Int) -> UsageAccount {
        UsageAccount(harness: "claude", key: key, label: "Max 5x", windows: [
            UsageWindow(name: "5h", readAt: Fixture.stamp(Date()), resetsAt: Fixture.stamp(Date().addingTimeInterval(3600)), usedPct: pct),
        ])
    }

    /// Both connections welcome with the same device id: the first added stays, under the
    /// paired entry's label; the second never shows.
    func testTwoConnectionsToOneHabShowOnce() async {
        let hab = await sampleHab("desk-host")
        await hab.put(Fixture.agent(pane: "%1", harness: "claude", state: .blocked, kind: .question))
        await hab.setUsage([account("k", 30)])
        let fleet = Fleet()
        fleet.usage = UsageCenter(notifier: RecordingNotifier(), defaults: usageDefaults())
        fleet.add(HabConnection(id: "local", transport: hab.transport(), timing: fastTiming()), label: nil)
        fleet.add(HabConnection(id: "paired", transport: hab.transport(), timing: fastTiming()), label: "desk")
        await fleet.setActive(true)
        await eventually("online") { fleet.board.onlineCount >= 1 }
        await eventually("one hab") { fleet.board.habs.count == 1 }
        await eventually("one connection") { await hab.connectionCount == 1 }
        await eventually("usage") { fleet.usage?.book.accounts["k"] != nil }

        XCTAssertEqual(fleet.board.habs.map(\.id), ["local"], "the first added is kept")
        XCTAssertEqual(fleet.board.habs.first?.label, "desk", "the paired label beats the host id")
        XCTAssertEqual(fleet.board.rows.count, 2)
        XCTAssertEqual(Set(fleet.board.rows.map(\.host)), ["desk"])
        XCTAssertEqual(fleet.board.needsYouCount, 1)
        XCTAssertEqual(fleet.habID(device: hab.deviceID), "local", "Capcom and groups find one hab")
        XCTAssertEqual(fleet.usage?.book.accounts.count, 1)
        XCTAssertEqual(fleet.usage?.book.accounts["k"]?.habLabel, "desk")
        XCTAssertEqual(fleet.usage?.book.onlineHabs, ["local"])
        await fleet.setActive(false)
    }

    /// A device id stored with the entry and in the hab book: the twin never shows. Once the
    /// kept connection welcomes, the twin is stopped and a retry leaves it stopped. Removing the
    /// kept connection brings the twin back as its own hab.
    func testStoredDeviceIDsKeepTheTwinOff() async {
        let hab = await sampleHab("desk-host")
        let book = HabBook(url: nil)
        book.record(host: "desk-host", connection: "local", label: "desk-host", device: hab.deviceID)
        let fleet = Fleet()
        fleet.add(HabConnection(id: "local", transport: hab.transport(), timing: fastTiming()), label: nil)
        fleet.add(HabConnection(id: "paired", transport: hab.transport(), timing: fastTiming()), label: "desk", device: hab.deviceID)
        fleet.noteDevices(from: book)
        XCTAssertEqual(fleet.twins, ["paired": "local"])
        XCTAssertEqual(fleet.parked, [], "nothing stopped before the kept connection welcomes")
        XCTAssertEqual(fleet.board.habs.map(\.id), ["local"])
        XCTAssertEqual(fleet.board.habs.first?.label, "desk")

        await fleet.setActive(true)
        await eventually("online") { fleet.board.onlineCount == 1 }
        await eventually("parked") { fleet.parked == ["paired"] }
        await eventually("one connection") { await hab.connectionCount == 1 }
        XCTAssertEqual(fleet.board.habs.map(\.id), ["local"])
        await fleet.retryAll()
        try? await Task.sleep(for: .milliseconds(150))
        let m = await hab.connectionCount
        XCTAssertEqual(m, 1, "a retry skips the parked twin")

        await fleet.remove(id: "local")
        XCTAssertEqual(fleet.twins, [:])
        XCTAssertEqual(fleet.parked, [])
        XCTAssertEqual(fleet.board.habs.map(\.id), ["paired"])
        await eventually("twin online") { fleet.board.onlineCount == 1 }
        XCTAssertEqual(fleet.board.habs.first?.label, "desk")
        XCTAssertEqual(fleet.board.rows.count, 2)
        await fleet.setActive(false)
    }

    /// The first entry never connects; a later one with the same stored device id does. The
    /// working one is kept and shows online; the broken one is stopped.
    func testAStoredIDNeverHidesTheWorkingEntry() async {
        let hab = await sampleHab("desk-host")
        let fleet = Fleet()
        fleet.add(HabConnection(id: "stale", transport: BrokenTransport(endpoint: "ssh old", error: "no route"), timing: fastTiming()),
                  label: "desk", device: hab.deviceID)
        fleet.add(HabConnection(id: "paired", transport: hab.transport(), timing: fastTiming()), label: nil, device: hab.deviceID)
        XCTAssertEqual(fleet.board.habs.map(\.id), ["stale"])
        await fleet.setActive(true)
        await eventually("online") { fleet.board.onlineCount == 1 }
        XCTAssertEqual(fleet.board.habs.map(\.id), ["paired"])
        XCTAssertEqual(fleet.twins, ["stale": "paired"])
        XCTAssertEqual(fleet.parked, ["stale"])
        XCTAssertEqual(fleet.board.habs.first?.label, "desk", "the twin's label still names the hab")
        await eventually("rows") { fleet.board.rows.count == 2 }
        await fleet.setActive(false)
    }

    /// An empty device id names no hab: two such habs stay apart.
    func testEmptyDeviceIDsNeverJoin() async {
        let a = await sampleHab("desk-host")
        let b = await sampleHab("build-host")
        let fleet = Fleet()
        fleet.add(HabConnection(id: "a", transport: a.transport(), timing: fastTiming()), label: nil, device: "")
        fleet.add(HabConnection(id: "b", transport: b.transport(), timing: fastTiming()), label: nil, device: "")
        XCTAssertEqual(fleet.twins, [:])
        XCTAssertEqual(fleet.board.habs.count, 2)
    }

    /// A stored device id that is out of date: the welcomes split the pair, and both habs show.
    func testStaleStoredDeviceIDSplitsOnWelcome() async {
        let a = await sampleHab("desk-host")
        let b = await sampleHab("build-host")
        let fleet = Fleet()
        fleet.add(HabConnection(id: "a", transport: a.transport(), timing: fastTiming()), label: nil, device: "SHA256:old")
        fleet.add(HabConnection(id: "b", transport: b.transport(), timing: fastTiming()), label: "build", device: "SHA256:old")
        XCTAssertEqual(fleet.board.habs.count, 1)
        await fleet.setActive(true)
        await eventually("both online") { fleet.board.onlineCount == 2 }
        XCTAssertEqual(fleet.twins, [:])
        XCTAssertEqual(fleet.board.habs.map(\.id), ["a", "b"])
        XCTAssertEqual(fleet.board.habs.map(\.label), ["desk-host", "build"], "each hab keeps its own label")
        XCTAssertEqual(fleet.board.rows.count, 4)
        await fleet.setActive(false)
    }

    /// The control: two habs with their own device ids stay two habs.
    func testDifferentHabsStayApart() async {
        let a = await sampleHab("desk-host")
        let b = await sampleHab("build-host")
        let fleet = Fleet()
        fleet.add(HabConnection(id: "a", transport: a.transport(), timing: fastTiming()), label: nil)
        fleet.add(HabConnection(id: "b", transport: b.transport(), timing: fastTiming()), label: "build")
        await fleet.setActive(true)
        await eventually("both online") { fleet.board.onlineCount == 2 }
        XCTAssertEqual(fleet.twins, [:])
        XCTAssertEqual(fleet.board.habs.map(\.label), ["desk-host", "build"])
        XCTAssertEqual(fleet.board.rows.count, 4)
        await fleet.setActive(false)
    }
}

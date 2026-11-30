import HabAPI
import SwiftUI

/// Settings → Diagnostics (diagnostics.md 8.5, 10.3): the app's version and build, its MetricKit
/// payloads and recent errors, each hab's connection as the app knows it, what the app keeps and
/// where, and "Export app diagnostics", which offers the archive to the share sheet.
struct DiagnosticsPage: View {
    let fleet: Fleet
    @State private var payloads = 0
    @State private var errors = 0
    @State private var exporting = false
    @State private var archive: URL?
    @State private var failed = false
    /// Read once per refresh, off the main actor: it calls sysctl and reads the run marker.
    @State private var versions: AppVersions?

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: versions.map { "\($0.appVersion) (\($0.appBuild))" } ?? "")
                LabeledContent("Crash and hang reports", value: "\(payloads)")
                LabeledContent("Recent app errors", value: "\(errors)")
            } header: {
                Text("This app")
            } footer: {
                Text("Flightdeck sends no diagnostics anywhere. This device keeps the app's own log, without names or paths, and the last 20 crash and hang reports from the system, in the app's Application Support folder. Each computer keeps its own logs: run gff-hab bundle there.")
            }
            Section("Computers") {
                if fleet.board.habs.isEmpty {
                    Text("No paired computer.")
                        .foregroundStyle(.secondary)
                }
                ForEach(fleet.board.habs) { h in
                    LabeledContent(h.label, value: Self.status(h))
                }
            }
            Section {
                Button {
                    export()
                } label: {
                    if exporting {
                        ProgressView()
                    } else {
                        Text("Export app diagnostics")
                    }
                }
                .disabled(exporting)
                if let archive {
                    ShareLink(item: archive) {
                        Label("Share \(archive.lastPathComponent)", systemImage: "square.and.arrow.up")
                    }
                }
                if failed {
                    Text("The export failed.")
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("Makes one .zip with this app's log, its crash and hang reports, and the current run's log lines, with names, addresses, paths and secrets replaced. Review the files before you share them.")
            }
            #if DEBUG
            Section {
                Button("Crash the app", role: .destructive) {
                    fatalError("forced crash from the Diagnostics page (debug build)")
                }
            } footer: {
                Text("Debug builds only. Run the app without the debugger, crash it, and open it again: the system delivers the crash report at a later launch.")
            }
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle("Diagnostics")
        .task { await refresh() }
    }

    /// A hab's connection and its gff-hab release, as the app knows them: the app has no
    /// `gff-hab status` over the API (diagnostics.md 8.5).
    static func status(_ h: Board.Hab) -> String {
        let state: String
        switch h.state.status {
        case .online: state = "Online"
        case .connecting: state = "Connecting"
        case .offline: state = "Offline"
        case .stopped: state = "Stopped"
        case .updateNeeded: state = "Update needed"
        }
        guard let w = h.state.welcome else { return state }
        let v = w.version ?? w.build
        return v.isEmpty ? state : state + " · " + v
    }

    private func refresh() async {
        let log = AppLogFile.shared?.url
        let (p, e, v) = await Task.detached {
            (MetricKitStore.standard?.count ?? 0, AppDiagnosticsCounts.recentErrors(appLog: log), AppVersions.current)
        }.value
        payloads = p
        errors = e
        versions = v
    }

    private func export() {
        exporting = true
        failed = false
        archive = nil
        let job = AppDiagnosticsExport.standard(identity: DiagnosticsIdentity.make(board: fleet.board))
        Task {
            let result = await Task.detached { () -> URL? in
                do {
                    return try job.archive()
                } catch {
                    AppLog(category: "diagnostics").error("export failed: \(kind: error)")
                    return nil
                }
            }.value
            archive = result
            failed = result == nil
            exporting = false
            await refresh()
        }
    }
}

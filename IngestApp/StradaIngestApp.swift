import StradaMAMCore
import SwiftUI
import StradaMAMMedia

/// StradaXR Ingest: lists the clips on every connected card, drive and iPhone, copies the ones
/// ticked to storage with every copy checked, and makes proxies in the StradaXR A.I. MAM library.
@main
struct StradaIngestApp: App {
    @State private var model = IngestModel()
    @State private var checkingUpdates = false

    private struct ProjectLaunch: Identifiable {
        let id = UUID()
        let link: SAMIngestLink
    }
    @State private var launch: ProjectLaunch?
    @State private var launchProblem: String?

    var body: some Scene {
        Window("StradaXR Ingest", id: "ingest") {
            IngestView()
                .environment(model)
                .onOpenURL { url in
                    guard !model.isStationMode else {
                        launchProblem = "Use Scan and Copy on this ingest station. SAM HOST can register media from NEXIS after it verifies."
                        return
                    }
                    guard let link = SAMIngestLink(url) else { launchProblem = "Open StradaXR Ingest from an S.A.M. project."; return }
                    guard launch == nil, model.stage != .copying else { launchProblem = "Finish the current operation and close its project window, then connect again."; return }
                    launch = ProjectLaunch(link:link)
                }
                .sheet(item:$launch) { item in ProjectIngestView(link:item.link, phones:model.phones) }
                .alert("Project Ingest", isPresented:Binding(get:{ launchProblem != nil },set:{ if !$0 { launchProblem = nil } })) {
                    Button("OK") { launchProblem = nil }
                } message: { Text(launchProblem ?? "") }
                .frame(minWidth: 980, minHeight: 600)
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    checkingUpdates = true
                    Task { await AppUpdates.check(.ingest); checkingUpdates = false }
                }
                .disabled(checkingUpdates || model.isBusy || launch != nil)
            }
            CommandMenu("Editor") {
                ForEach(EditorTarget.allCases, id: \.self) { target in
                    Button("Export Proxies for \(target.displayName)…") { model.sendProxies(to: target) }
                        .disabled(launch != nil || model.isBusy || model.batchAssetIDs.isEmpty)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Add Source Folder…") { model.addFolder() }
                    .keyboardShortcut("o")
                    .disabled(launch != nil || model.isBusy)
                Button("Choose Destination…") { model.chooseDestination() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(launch != nil || model.isBusy || model.isStationMode)
                Divider()
                Button("Scan") { Task { await model.scan() } }
                    .keyboardShortcut("r")
                    .disabled(launch != nil || !model.canScan)
                Button("Copy") { model.copy() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(launch != nil || !model.canCopy)
            }
        }
    }
}

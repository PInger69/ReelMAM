import StradaMAMCore
import StradaMAMRemote
import SwiftUI

extension Notification.Name {
    /// Posted on the main thread when S.A.M. begins quitting; players let go of their media.
    static let samWillQuit = Notification.Name("SAMWillQuit")
}

/// Holds the quit until every read of shared storage has returned. Tested on SAM HOST Prime: a
/// process that exits while a thread is inside a NEXIS read is left stuck "exiting" until the Mac
/// restarts (Force Quit cannot end it, and it keeps the host's port); one whose reads have
/// returned exits cleanly. Readers stop at their next step once quitting begins.
final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if HostQuiesce.isStopping && HostQuiesce.running == 0 { return .terminateNow }
        NotificationCenter.default.post(name: .samWillQuit, object: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let began = Date()
            let stopped = HostQuiesce.stop(waitingUpTo: 20)
            // Players and image readers release their files asynchronously after they are told to stop.
            Thread.sleep(forTimeInterval: 0.5)
            NSLog("S.A.M. quit: background storage work %@ after %.1fs", stopped ? "stopped" : "still running",
                  Date().timeIntervalSince(began))
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}

@main
struct StradaMAMApp: App {
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @State private var remote = RemoteSharingModel()
    @State private var ingest = ContinuousIngestModel()
    @State private var cuts = CutsModel()
    @State private var checkingUpdates = false

    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("S.A.M.", id: "studio") {
            StudioDesktopView()
                .environment(model)
                .environment(cuts)
                .environment(remote)
                .preferredColorScheme(.dark)
                .onReceive(DistributedNotificationCenter.default().publisher(for: AppNames.catalogDidChange)) { _ in
                    model.reload()
                }
                .task {
                    cuts.attach(model)
                    remote.attach(model)
                    ingest.attach(model)
                    remote.runRequestedHostProjectBatch()
                    await remote.showDesktop()
                }
                .task { await remote.watchForLocalOwnerWorkspaces() }
                .frame(minWidth: 1000, minHeight: 640)
        }
        .defaultSize(width: 1560, height: 940)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    checkingUpdates = true
                    Task { await AppUpdates.check(.studio); checkingUpdates = false }
                }
                .disabled(checkingUpdates)
            }
            CommandMenu("Studio") {
                Button("Open in Browser") { Task { await remote.openStudioBrowser() } }
                Button("Host Controls…") { openWindow(id: "host-controls") }
                Divider()
                Button("Reload Workspace") { NotificationCenter.default.post(name: .samReloadWorkspace, object: nil) }
                    .keyboardShortcut("r", modifiers: .command)
            }
            CommandMenu("Host Library") {
                Button("Open Host Controls…") { openWindow(id: "host-controls") }
                Divider()
                Menu("Generate Missing Proxies") {
                    ForEach(ProxyPreset.allCases, id: \.self) { preset in
                        Button(preset.displayName) { model.makeMissingProxies(preset: preset) }
                    }
                }
                Menu("Send Library Clips to Editor") { SendToEditorMenu().environment(model) }
                Menu("Hand Off Library Rough Cut") { RoughCutHandoffMenu(cuts: cuts) }
                    .disabled(cuts.open?.cuts.isEmpty != false)
                Button("New Library Rough Cut") { openWindow(id: "host-controls"); cuts.newSequence() }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Project…") { Task { await remote.showDesktop(view: "new") } }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Projects") { Task { await remote.showDesktop(view: "projects") } }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Divider()
                Menu("Host Library Tools") {
                    Button("Import Media…") { model.presentImportPanel() }
                        .keyboardShortcut("i", modifiers: [.command, .shift])
                    Button("Find Source for Proxy or Timeline…") { model.presentRecallPanel() }
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                    Button("Locate Missing Originals…") { model.presentLocateMissingPanel() }
                }
            }
        }
        Window("Host Controls", id: "host-controls") {
            ContentView()
                .environment(model)
                .environment(cuts)
                .environment(remote)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1000, minHeight: 640)
        }
        Settings {
            TabView {
                SettingsView()
                    .tabItem { Label("General", systemImage: "gearshape") }
                LabelRulesView()
                    .tabItem { Label("Picture Labels", systemImage: "tag") }
                DialogueAndStorageView()
                    .tabItem { Label("Dialogue & Storage", systemImage: "waveform") }
                WatchFoldersView()
                    .tabItem { Label("Watch Folders", systemImage: "folder.badge.gearshape") }
                AccountSettingsView()
                    .tabItem { Label("Accounts", systemImage: "person.badge.key") }
                RemoteSharingView()
                    .tabItem { Label("Remote Sharing", systemImage: "network") }
            }
            .environment(model)
            .environment(remote)
            .environment(ingest)
            .frame(width: 680, height: 640)
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("catalogLibraryFolder") private var catalogLibraryFolder = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Toggle("Make a proxy for every clip as it is imported", isOn: $model.makesProxiesOnImport)
            Picker("Proxy format", selection: $model.defaultPreset) {
                ForEach(ProxyPreset.allCases, id: \.self) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            Picker("New proxies go to", selection: $model.proxyNaming) {
                ForEach(ProxyNaming.allCases, id: \.self) { naming in
                    Text(naming.displayName).tag(naming)
                }
            }
            .pickerStyle(.radioGroup)
            Section("Ingest library") {
                LabeledContent("Catalog on next launch", value: catalogLibraryFolder.isEmpty ? "Default local library" : catalogLibraryFolder)
                Button("Choose Ingest Library…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.prompt = "Choose"
                    panel.message = "Choose the folder containing the Ingest Catalog.sqlite file, then relaunch MAM."
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    let catalog = url.appendingPathComponent("Catalog.sqlite")
                    guard FileManager.default.fileExists(atPath: catalog.path) else {
                        model.alert = "That folder has no Catalog.sqlite. Choose the library already used by StradaXR Ingest."
                        return
                    }
                    catalogLibraryFolder = url.path
                }
                if !catalogLibraryFolder.isEmpty {
                    Button("Use Default Local Library on Next Launch") { catalogLibraryFolder = "" }
                }
            }
            Section("Editors on other computers") {
                Toggle("Write editor files with the other computer's paths", isOn: $model.editorIsOnAnotherComputer)
                ForEach($model.pathMappings) { $mapping in
                    HStack {
                        TextField("On this Mac", text: $mapping.macPrefix, prompt: Text("/Volumes/Media"))
                        Image(systemName: "arrow.right")
                        TextField("On the editor's computer", text: $mapping.editorPrefix, prompt: Text("Z:\\Media or /mnt/media"))
                        Button {
                            model.pathMappings.removeAll { $0.id == mapping.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                    .labelsHidden()
                }
                Button("Add Path Mapping") {
                    model.pathMappings.append(PathMapping(macPrefix: "", editorPrefix: ""))
                }
            }
            Section("External A.I.") {
                Text("After the on-device analysis, each enabled service is sent the clip's name, technical details, transcript and tags as JSON — never the media — and may reply with a summary and extra tags.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                ForEach($model.analysisHooks) { $hook in
                    HStack {
                        Toggle("Enabled", isOn: $hook.isEnabled)
                        TextField("Name", text: $hook.name, prompt: Text("Name"))
                            .frame(width: 110)
                        TextField("Address", text: $hook.url, prompt: Text("https://…"))
                        HookTokenField(hookID: hook.id)
                            .frame(width: 110)
                        Button {
                            Keychain.setToken("", for: hook.id)
                            model.analysisHooks.removeAll { $0.id == hook.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                    .labelsHidden()
                }
                Button("Add External A.I. Service") { model.analysisHooks.append(AnalysisHook()) }
            }
            Text("Every proxy keeps its source's name, timecode, duration, frame rate and audio layout, so Premiere Pro, DaVinci Resolve and Final Cut Pro can attach it to the original.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(20)
    }
}

/// Edits a hook's access token, which is kept in the keychain rather than in preferences.
struct HookTokenField: View {
    let hookID: String
    @State private var token = ""

    var body: some View {
        SecureField("Token", text: $token, prompt: Text("Token"))
            .onAppear { token = Keychain.token(for: hookID) ?? "" }
            .onChange(of: token) { _, value in Keychain.setToken(value, for: hookID) }
    }
}

import AppKit
import SwiftUI

@main struct SAMClientApp: App {
    @State private var hostURL = Self.localOwnerSession() ?? Self.savedHostURL()
    @AppStorage("samClientAppearance") private var appearance: ClientAppearance = .system

    private enum ClientAppearance: String, CaseIterable {
        case system = "Follow System"
        case light = "Light"
        case dark = "Dark"

        var colorScheme: ColorScheme? {
            switch self {
            case .system: nil
            case .light: .light
            case .dark: .dark
            }
        }
    }

    private static func savedHostURL() -> URL? {
        let address = UserDefaults.standard.string(forKey: "samHostAddress") ?? "https://sam.stradaxr.com"
        guard var parts = URLComponents(string: address), let host = parts.host,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.scheme == "https" || (parts.scheme == "http" && host == "localhost") else { return nil }
        parts.path = "/"; parts.queryItems = [URLQueryItem(name: "view", value: "projects")]
        return parts.url
    }

    private static func localOwnerSession() -> URL? {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--sam-local-workspace"),
              arguments.indices.contains(flag + 1) else { return nil }
        let id = arguments[flag + 1]
        guard let ticket = LocalWorkspaceTicket.open(id, flags: O_RDONLY, size: 1...2048) else { return nil }
        defer { try? ticket.close() }
        guard let data = try? ticket.readToEnd(), let url = URL(string: String(decoding: data, as: UTF8.self)),
              url.scheme == "http", url.host == "localhost", url.port != nil, url.path == "/join",
              url.user == nil, url.password == nil, url.fragment?.isEmpty == false else { return nil }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sam-workspace-" + id)
        try? FileManager.default.removeItem(at: path)
        return url
    }
    var body: some Scene {
        WindowGroup("S.A.M.") {
            SAMConnectionView(hostURL: $hostURL)
                .preferredColorScheme(appearance.colorScheme)
                .frame(minWidth: 1000,minHeight: 640)
        }
        .defaultSize(width: 1440,height: 900)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    guard hostURL?.scheme == "https" else {
                        AppUpdates.show("Host update unavailable", detail: "Connect to your S.A.M. workspace over HTTPS and sign in with your verified account to get its installer.")
                        return
                    }
                    NotificationCenter.default.post(name: .samDownloadHostUpdate, object: nil)
                }
            }
            CommandGroup(after: .toolbar) {
                Menu("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(ClientAppearance.allCases, id: \.self) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    .pickerStyle(.inline)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Connect to Host…") { hostURL = nil }
                Button("Reload Workspace") { NotificationCenter.default.post(name: .samReloadWorkspace, object: nil) }
                    .keyboardShortcut("r",modifiers:.command)
            }
        }
    }
}

struct SAMConnectionView: View {
    @Binding var hostURL: URL?
    @AppStorage("samHostAddress") private var address = "https://sam.stradaxr.com"
    @State private var problem: String?
    var body: some View {
        if let hostURL {
            StudioWebView(url:hostURL,problem:$problem,offersHostUpdate:true)
                .overlay(alignment:.bottom) {
                    if let problem {
                        HStack { Text(problem); Button("Change Host") { self.hostURL=nil } }
                            .padding().background(.regularMaterial)
                    }
                }
        } else {
            VStack(alignment:.leading,spacing:18) {
                Text("S.A.M.").font(.largeTitle.bold())
                Text("Connect to your host").font(.title2)
                Text("Sign in to your studio account to access projects. Your Mac keeps its own local metadata and proxy cache; SAM HOST remains the authoritative server.")
                    .foregroundStyle(.secondary)
                TextField("https://your-sam-host",text:$address).textFieldStyle(.roundedBorder).onSubmit(connect)
                Button("Connect",action:connect).buttonStyle(.borderedProminent)
                if let problem {Text(problem).foregroundStyle(.red)}
            }.padding(36).frame(maxWidth:520)
        }
    }
    private func connect() {
        let text=address.trimmingCharacters(in:.whitespacesAndNewlines)
        guard var parts=URLComponents(string:text), let host=parts.host,
              parts.user==nil,parts.password==nil,parts.query==nil,parts.fragment==nil,
              (parts.path.isEmpty || parts.path=="/"),
              parts.scheme=="https" || (parts.scheme=="http" && host=="localhost") else {
            problem="Enter the host's HTTPS address, without a path, password or invite token.";return
        }
        parts.path="/";parts.queryItems=[URLQueryItem(name:"view",value:"projects")]
        problem=nil;hostURL=parts.url
    }
}

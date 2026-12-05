import SwiftUI
import WebKit

@main
struct SAMReviewApp: App {
    var body: some Scene {
        WindowGroup { ReviewConnection() }
    }
}

struct ReviewConnection: View {
    @AppStorage("samReviewHost") private var savedHost = ""
    @State private var address = ""
    @State private var origin: URL?
    @State private var message: String?
    @State private var sampleOpen = false
    @State private var reload = 0
    @FocusState private var editing: Bool

    var body: some View {
        NavigationStack {
            Group {
                if let origin {
                    VStack(spacing: 0) {
                        if let message {
                            HStack {
                                Text(message).font(.callout)
                                Spacer()
                                Button("Retry") { self.message = nil; reload += 1 }
                            }.padding().background(.bar)
                        }
                        ReviewWebView(origin: origin, reload: reload, message: $message).id(origin)
                    }
                } else {
                    Form {
                        Section {
                            TextField("https://studio.example.com", text: $address)
                                .accessibilityLabel("Host address")
                                .keyboardType(.URL).textInputAutocapitalization(.never)
                                .autocorrectionDisabled().focused($editing)
                                .submitLabel(.go).onSubmit(connect)
                            Button("Connect", action: connect)
                                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        } header: { Text("S.A.M. host") } footer: {
                            Text("Enter the address from your studio administrator, then sign in to see your projects.")
                        }
                        Section {
                            Button("Try a sample project") { sampleOpen = true }
                        } footer: {
                            Text("Review three camera tests and save your own selects on this device.")
                        }
                        if let message { Text(message).foregroundStyle(.red) }
                    }
                }
            }
            .navigationTitle(origin?.host ?? "S.A.M. Review")
            .navigationBarTitleDisplayMode(origin == nil ? .large : .inline)
            .toolbar {
                if origin != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Reload project workspace") { message = nil; reload += 1 }
                            Button("Try a sample project") { sampleOpen = true }
                            Button("Change host") { origin = nil; savedHost = ""; message = nil }
                        } label: { Label("Connection", systemImage: "ellipsis.circle") }
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $sampleOpen) {
            NavigationStack {
                SampleProjectView()
                    .navigationTitle("Camera tests")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close sample") { sampleOpen = false }
                        }
                    }
            }
        }
        .onAppear {
            if origin == nil, !savedHost.isEmpty { address = savedHost; connect() }
        }
    }

    private func connect() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: text), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else {
            message = "Enter the HTTPS host address without a path or invite code."
            return
        }
        var secure = parts.scheme?.lowercased() == "https"
        #if DEBUG && targetEnvironment(simulator)
        secure = secure || (parts.scheme == "http" && host == "localhost")
        #endif
        guard secure else { message = "A secure HTTPS connection is required."; return }
        editing = false
        message = nil
        savedHost = url.absoluteString
        origin = url
    }
}

private struct ReviewWebView: UIViewRepresentable {
    let origin: URL
    let reload: Int
    @Binding var message: String?

    func makeCoordinator() -> Coordinator { Coordinator(origin: origin, message: $message) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.accessibilityLabel = "Project workspace"
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.loaded != reload else { return }
        coordinator.loaded = reload
        if view.url != nil { view.reload(); return }
        var url = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        url.path = "/"
        url.queryItems = [URLQueryItem(name: "view", value: "projects")]
        view.load(URLRequest(url: url.url!))
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        view.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let origin: URL
        @Binding var message: String?
        var loaded: Int?

        init(origin: URL, message: Binding<String?>) {
            self.origin = origin
            _message = message
        }
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, url.scheme == origin.scheme,
                  url.host?.lowercased() == origin.host?.lowercased(),
                  (url.port ?? (url.scheme == "https" ? 443 : 80)) == (origin.port ?? (origin.scheme == "https" ? 443 : 80)),
                  url.user == nil, url.password == nil else {
                if action.navigationType == .linkActivated { message = "This link opens outside the connected S.A.M. host." }
                decisionHandler(.cancel)
                return
            }
            if action.targetFrame == nil { view.load(action.request); decisionHandler(.cancel); return }
            decisionHandler(.allow)
        }
        func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if response.isForMainFrame,
               !response.canShowMIMEType || (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true {
                message = "Use S.A.M. on your editing workstation to download this file."
                decisionHandler(.cancel)
            } else { decisionHandler(.allow) }
        }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { message = "The workspace closed. Retry to reconnect." }
        private func failed(_ error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            message = error.localizedDescription
        }
    }
}

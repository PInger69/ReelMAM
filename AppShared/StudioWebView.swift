import AppKit
import CryptoKit
import Darwin
import SwiftUI
import WebKit

extension Notification.Name {
    static let samReloadWorkspace = Notification.Name("com.stradaxr.sam.reloadWorkspace")
    static let samDownloadHostUpdate = Notification.Name("com.stradaxr.sam.downloadHostUpdate")
}

/// SAM HOST Prime, the studio's source of truth, and the one certificate the apps accept for it
/// without each Mac having to trust it. Any other address or certificate gets normal TLS checks.
/// A new certificate on Prime needs a new fingerprint here.
struct PinnedHost: Sendable {
    let host: String
    let port: Int
    let certificateSHA256: String

    static let samPrime = PinnedHost(host: "10.1.0.113", port: 8443,
        certificateSHA256: "bc62de91de9d138da83b9ca06391e6376e7d0f1c564980716821148b22363866")

    var workspace: URL { URL(string: "https://\(host):\(port)/?view=projects")! }

    func credential(for challenge: URLAuthenticationChallenge) -> URLCredential? {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == host, space.port == port, let trust = space.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return nil }
        let found = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        return found == certificateSHA256 ? URLCredential(trust: trust) : nil
    }
}

/// Only the macOS account that owns a local request file can receive its sign-in link.
enum LocalWorkspaceTicket {
    private static let prefix = "sam-workspace-"

    static func requests() -> [String] {
        let temporary = FileManager.default.temporaryDirectory
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []
        return entries.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let id = String(name.dropFirst(prefix.count))
            return UUID(uuidString: id)?.uuidString == id ? id : nil
        }
    }

    static func open(_ id: String, flags: Int32, size: ClosedRange<off_t>) -> FileHandle? {
        guard let uuid = UUID(uuidString: id), id == uuid.uuidString else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + id)
        let fd = Darwin.open(url.path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        var disk = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &disk) == 0, disk.f_flags & UInt32(MNT_LOCAL) != 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              info.st_uid == geteuid(), info.st_nlink == 1, size.contains(info.st_size),
              flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0, size.contains(info.st_size)
        else { return nil }
        return file
    }
}

struct StudioWebView: NSViewRepresentable {
    private static let appSettingsHandler = "samAppSettings"
    /// Show in Finder and Export to… from the clip selection. Replies to the page with what happened.
    static let filesHandler = "samFiles"

    let url: URL
    @Binding var problem: String?
    @Environment(\.colorScheme) private var colorScheme
    private let openAppSettings: (() -> Void)?
    private let offersHostUpdate: Bool
    private let pinnedHost: PinnedHost

    init(url: URL, problem: Binding<String?>, offersHostUpdate: Bool = false, pinnedHost: PinnedHost = .samPrime,
         openAppSettings: (() -> Void)? = nil) {
        self.url = url
        self.pinnedHost = pinnedHost
        self._problem = problem
        self.offersHostUpdate = offersHostUpdate
        self.openAppSettings = openAppSettings
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Separate app cookie store; authenticate through the host's normal /join flow.
        // Do not extract or copy credentials from the user's browser.
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        // Lets the served pages know they are inside the desktop app, to hide browser-only links.
        config.applicationNameForUserAgent = "SAMDesktop"
        if openAppSettings != nil {
            config.userContentController.add(context.coordinator, name: Self.appSettingsHandler)
        }
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: Self.filesHandler)
        let view = WKWebView(frame: .zero, configuration: config)
        applyAppearance(to: view)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        context.coordinator.webView = view
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        applyAppearance(to: view)
        if context.coordinator.requestedURL != url {
            context.coordinator.requestedURL = url
            context.coordinator.problem(nil)
            view.load(URLRequest(url: url))
        }
    }

    private func applyAppearance(to view: WKWebView) {
        let name: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
        if view.appearance?.name != name { view.appearance = NSAppearance(named: name) }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: appSettingsHandler)
        view.configuration.userContentController.removeScriptMessageHandler(forName: filesHandler, contentWorld: .page)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler,
                                         WKScriptMessageHandlerWithReply {
        var parent: StudioWebView
        var requestedURL: URL?
        weak var webView: WKWebView?
        private var reloadObserver: NSObjectProtocol?
        private var updateObserver: NSObjectProtocol?
        private var checkingHostUpdate = false
        private var updateDownload: WKDownload?
        private var updateInstaller: VerifiedInstaller?
        /// Export to…: one original downloads at a time into the folder the person chose.
        private struct ExportItem { let request: URLRequest; let destination: URL; let bytes: Int64 }
        private var exportQueue: [ExportItem] = []
        private var exportActive: (download: WKDownload, item: ExportItem)?
        private var exportFolder: URL?
        private var exportDone = 0
        private var exportFailed: [String] = []

        init(_ parent: StudioWebView) {
            self.parent = parent
            super.init()
            reloadObserver = NotificationCenter.default.addObserver(forName: .samReloadWorkspace, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let view = self.webView else { return }
                    // After a failed first load there is no page to reload.
                    if view.url != nil { view.reload() }
                    else if let url = self.requestedURL { view.load(URLRequest(url: url)) }
                }
            }
            if parent.offersHostUpdate {
                updateObserver = NotificationCenter.default.addObserver(forName: .samDownloadHostUpdate, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in await self?.downloadHostUpdate() }
                }
            }
        }
        deinit {
            if let reloadObserver { NotificationCenter.default.removeObserver(reloadObserver) }
            if let updateObserver { NotificationCenter.default.removeObserver(updateObserver) }
            updateInstaller?.removeTemporaryFiles()
        }

        func problem(_ text: String?) { DispatchQueue.main.async { self.parent.problem = text } }
        private func local(_ url: URL) -> Bool {
            url.scheme == parent.url.scheme && url.host == parent.url.host && url.port == parent.url.port
                && (url.scheme == "https" || (url.scheme == "http" && url.host == "localhost"))
        }

        private func downloadHostUpdate() async {
            guard let webView, webView.window?.isKeyWindow == true, !checkingHostUpdate, updateDownload == nil else { return }
            guard let origin = webView.url, local(origin),
                  let endpoint = URL(string: "/v1/downloads/desktop", relativeTo: origin)?.absoluteURL,
                  endpoint.scheme == "https" else {
                AppUpdates.show("Host update unavailable", detail: "Open your S.A.M. workspace over HTTPS and sign in with your verified account.")
                return
            }
            checkingHostUpdate = true
            defer { checkingHostUpdate = false }
            do {
                // Use this WebKit session's verified host account without reading its cookies.
                let check = try await webView.callAsyncJavaScript(
                    "const reply = await fetch('/v1/downloads/desktop', {method:'HEAD', cache:'no-store'}); return reply.status;",
                    arguments: [:], contentWorld: .defaultClient
                ) as? Int
                guard let current = webView.url, local(current) else { return }
                guard check == 200 else {
                    let message = (check == 401 || check == 403)
                        ? "Sign in with your verified account before downloading an installer."
                        : "The host has no installer available. Try again after your administrator publishes it."
                    AppUpdates.show("Host update unavailable", detail: message)
                    return
                }
                guard AppUpdates.confirmDownload() else { return }
                updateInstaller = try VerifiedInstaller(name: "S.A.M-Client.pkg")
                let download = await webView.startDownload(using: URLRequest(url: endpoint))
                updateDownload = download
                download.delegate = self
            } catch {
                AppUpdates.show("Host update unavailable", detail: "The S.A.M. workspace could not provide its installer. Try again when you are connected.")
            }
        }

        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let pinned = parent.pinnedHost.credential(for: challenge)
            completionHandler(pinned == nil ? .performDefaultHandling : .useCredential, pinned)
        }
        func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                      completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let pinned = parent.pinnedHost.credential(for: challenge)
            completionHandler(pinned == nil ? .performDefaultHandling : .useCredential, pinned)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == StudioWebView.appSettingsHandler,
                  message.webView === webView, message.frameInfo.isMainFrame,
                  let origin = message.frameInfo.request.url, local(origin),
                  message.body as? String == "open" else { return }
            parent.openAppSettings?()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            guard message.name == StudioWebView.filesHandler, message.webView === webView, message.frameInfo.isMainFrame,
                  let origin = message.frameInfo.request.url, local(origin),
                  let body = message.body as? [String: Any], let action = body["action"] as? String else {
                replyHandler(nil, "Unavailable"); return
            }
            switch action {
            case "reveal":
                let paths = (body["paths"] as? [String] ?? []).prefix(500).filter { $0.hasPrefix("/") && !$0.contains("\0") }
                let found = paths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
                if !found.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(found) }
                replyHandler(["shown": found.count, "missing": paths.count - found.count], nil)
            case "export":
                guard exportActive == nil, exportQueue.isEmpty else { replyHandler(nil, "An export is already running."); return }
                let items = (body["items"] as? [[String: Any]] ?? []).compactMap { entry -> (URL, String, Int64)? in
                    guard let path = entry["path"] as? String, path.hasPrefix("/v1/projects/"),
                          let url = URL(string: path, relativeTo: origin)?.absoluteURL, local(url),
                          let name = entry["name"] as? String, !name.isEmpty,
                          let bytes = (entry["bytes"] as? NSNumber)?.int64Value, bytes > 0 else { return nil }
                    return (url, (name as NSString).lastPathComponent, bytes)
                }
                guard !items.isEmpty else { replyHandler(nil, "Nothing to export."); return }
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.prompt = "Export Here"
                panel.message = "Choose where to copy \(items.count == 1 ? "this source file" : "these \(items.count) source files")."
                guard panel.runModal() == .OK, let folder = panel.url else { replyHandler(["cancelled": true], nil); return }
                var planned = Set<String>()
                exportQueue = items.map { url, name, bytes in
                    var destination = folder.appendingPathComponent(name)
                    var copy = 2
                    // Never overwrite: a file already there, or one earlier in this export, gets a numbered name.
                    while FileManager.default.fileExists(atPath: destination.path) || planned.contains(destination.path) {
                        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                        destination = folder.appendingPathComponent(stem + " \(copy)" + (ext.isEmpty ? "" : "." + ext))
                        copy += 1
                    }
                    planned.insert(destination.path)
                    return ExportItem(request: URLRequest(url: url), destination: destination, bytes: bytes)
                }
                exportFolder = folder
                exportDone = 0
                exportFailed = []
                replyHandler(["started": items.count, "folder": folder.lastPathComponent], nil)
                Task { await startNextExport() }
            default:
                replyHandler(nil, "Unavailable")
            }
        }

        private func startNextExport() async {
            guard let webView, exportActive == nil else { return }
            guard !exportQueue.isEmpty else { finishExport(); return }
            let item = exportQueue.removeFirst()
            let download = await webView.startDownload(using: item.request)
            download.delegate = self
            exportActive = (download, item)
        }

        private func finishExport() {
            guard let folder = exportFolder else { return }
            exportFolder = nil
            let alert = NSAlert()
            alert.messageText = exportFailed.isEmpty ? "Export finished" : "Export finished with problems"
            var detail = "\(exportDone) \(exportDone == 1 ? "file" : "files") copied to \(folder.path)."
            if !exportFailed.isEmpty { detail += "\n\nNot copied: " + exportFailed.joined(separator: ", ") }
            alert.informativeText = detail
            alert.addButton(withTitle: "Show in Finder")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
        }

        private func exportEnded(_ download: WKDownload, error: Error?) -> Bool {
            guard let active = exportActive, active.download === download else { return false }
            exportActive = nil
            let item = active.item
            let size = (try? item.destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            if error == nil, size == item.bytes {
                exportDone += 1
            } else {
                // A partial or wrong-sized copy is not left behind looking complete.
                try? FileManager.default.removeItem(at: item.destination)
                exportFailed.append(item.destination.lastPathComponent)
            }
            Task { await startNextExport() }
            return true
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if local(url) || url.scheme == "blob" || url.absoluteString == "about:blank" {
                decisionHandler(action.shouldPerformDownload ? .download : .allow)
            } else {
                if action.navigationType == .linkActivated, action.sourceFrame.isMainFrame,
                   let source = action.sourceFrame.request.url, local(source), url.scheme == "stradaxr-ingest", url.host == "project" {
                    NSWorkspace.shared.open(url)
                } else if action.navigationType == .linkActivated, ["https", "http", "mailto"].contains(url.scheme ?? "") {
                    NSWorkspace.shared.open(url)
                }
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(response.canShowMIMEType ? .allow : .download)
        }
        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }
        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
            if download === updateDownload {
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, let url = http.url,
                      local(url), url.path == "/v1/downloads/desktop",
                      (1...1_073_741_824).contains(http.expectedContentLength) else {
                    updateDownload = nil
                    updateInstaller?.removeTemporaryFiles()
                    updateInstaller = nil
                    completionHandler(nil)
                    AppUpdates.show("Host update unavailable", detail: "The host did not send the expected installer.")
                    return
                }
                completionHandler(updateInstaller?.file)
                return
            }
            if let active = exportActive, active.download === download {
                let ok = (response as? HTTPURLResponse)?.statusCode == 200 && response.expectedContentLength == active.item.bytes
                    && !FileManager.default.fileExists(atPath: active.item.destination.path)
                completionHandler(ok ? active.item.destination : nil)
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = (suggestedFilename as NSString).lastPathComponent
            panel.canCreateDirectories = true
            panel.begin { answer in completionHandler(answer == .OK ? panel.url : nil) }
        }
        func downloadDidFinish(_ download: WKDownload) {
            if exportEnded(download, error: nil) { return }
            guard download === updateDownload, let installer = updateInstaller else { return }
            updateDownload = nil
            updateInstaller = nil
            Task {
                defer { installer.removeTemporaryFiles() }
                do {
                    let file = try await Task.detached(priority: .utility) { try installer.save() }.value
                    AppUpdates.finished(file)
                } catch {
                    AppUpdates.show("Update unavailable", detail: UpdateFailure.invalidPackage.localizedDescription)
                }
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            if exportEnded(download, error: error) { return }
            if download === updateDownload {
                updateDownload = nil
                updateInstaller?.removeTemporaryFiles()
                updateInstaller = nil
                if (error as NSError).code != NSURLErrorCancelled {
                    AppUpdates.show("Host update unavailable", detail: "The installer download did not finish. Try again.")
                }
            } else if (error as NSError).code != NSURLErrorCancelled {
                problem(error.localizedDescription)
            }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { problem(nil) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { problem(error.localizedDescription) }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { problem(error.localizedDescription) }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            problem("The workspace renderer stopped. Reconnect to reopen it; saved project data remains on the host.")
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url, local(url) { webView.load(action.request) }
            else if let url = action.request.url, action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
            return nil
        }
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.begin { answer in completionHandler(answer == .OK ? panel.urls : nil) }
        }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let alert = NSAlert(); alert.messageText = message; alert.runModal(); completionHandler()
        }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let alert = NSAlert(); alert.messageText = message
            alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            let alert = NSAlert(); alert.messageText = prompt
            let field = NSTextField(string: defaultText ?? "")
            field.frame = NSRect(x: 0, y: 0, width: 320, height: 24); alert.accessoryView = field
            alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
            completionHandler(alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }
}

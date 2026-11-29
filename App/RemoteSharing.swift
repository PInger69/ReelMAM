import AppKit
import Foundation
import Observation
import StradaMAMCore
import StradaMAMMedia
import StradaMAMRemote

/// Drives the Remote Sharing tab: whether the proxy server is on, the editors who may connect,
/// and the audit trail. Lives for the whole run of the app, so sharing carries on with the
/// Settings window closed. All the work is done by `RemoteHub`.
@MainActor @Observable
final class RemoteSharingModel {
    enum Status: Equatable {
        case off
        case starting
        case on(RemoteRunning)
        case failed(String)
    }

    struct Invite: Equatable {
        var name: String
        var link: String
    }

    var transport: RemoteTransport {
        didSet { UserDefaults.standard.set(transport.rawValue, forKey: "remoteTransport"); restartIfSharing() }
    }
    /// What editors type or click: the public address of the tunnel, relay or this Mac.
    var publicHost: String {
        didSet { UserDefaults.standard.set(publicHost, forKey: "remotePublicHost") }
    }
    var port: Int {
        didSet { UserDefaults.standard.set(port, forKey: "remotePort") }
    }
    /// Ask Let's Encrypt for a certificate browsers trust, instead of using one made here.
    var trustedCertificate: Bool {
        didSet { UserDefaults.standard.set(trustedCertificate, forKey: "remoteTrustedCertificate") }
    }
    /// The owner's own agreement to Let's Encrypt's terms. Nothing is requested without it.
    var agreedToCertificateTerms: Bool {
        didSet { UserDefaults.standard.set(agreedToCertificateTerms, forKey: "remoteCertificateTermsAgreed") }
    }
    /// Where Let's Encrypt writes if a certificate is about to run out. Optional.
    var certificateContact: String {
        didSet { UserDefaults.standard.set(certificateContact, forKey: "remoteCertificateContact") }
    }
    /// The port on this Mac that the public port 80 arrives at.
    var challengePort: Int {
        didSet { UserDefaults.standard.set(challengePort, forKey: "remoteChallengePort") }
    }
    /// Why the last automatic renewal failed, if it did.
    private(set) var renewalProblem: String?
    private(set) var wantsSharing: Bool {
        didSet { UserDefaults.standard.set(wantsSharing, forKey: "remoteSharing") }
    }
    private(set) var status: Status = .off
    private(set) var editors: [EditorSummary] = []
    private(set) var recent: [AuditRecord] = []
    private(set) var entryCount = 0
    private(set) var report: RemoteHub.AuditReport?
    var lastInvite: Invite?
    /// Something that stopped an action, shown beside the control that caused it.
    var problem: String?
    /// Nil until the app has a catalogue and the media tools to verify editorial proxies.
    private(set) var unavailableReason: String? = "Starting…"

    private var hub: RemoteHub?
    private var hostProjectBatchTask: Task<Void, Never>?
    private static let workerKey = "samVisualWorkerEndpoint"
    private(set) var activeWorker: ComfyWorkerEndpoint
    var workerAddress: String
    private(set) var testingWorker = false
    private(set) var workerMessage: String?
    private(set) var visualStatus = "Checking the visual index…"
    private var visualTask: Task<Void, Never>?
    private var posterTask: Task<Void, Never>?
    private var faceTask: Task<Void, Never>?

    private weak var appModel: AppModel?
    private var notedAnchor: AuditAnchor?
    private static let passphraseAccount = "remote-certificate"

    init() {
        let defaults = UserDefaults.standard
        let address = defaults.string(forKey: Self.workerKey) ?? ComfyWorkerEndpoint.local.url.absoluteString
        let endpoint = (try? ComfyWorkerEndpoint(address)) ?? .local
        activeWorker = endpoint
        workerAddress = endpoint.url.absoluteString
        transport = defaults.string(forKey: "remoteTransport").flatMap(RemoteTransport.init(rawValue:)) ?? .relayPassthrough
        publicHost = defaults.string(forKey: "remotePublicHost") ?? ""
        port = defaults.object(forKey: "remotePort") as? Int ?? 8443
        trustedCertificate = defaults.bool(forKey: "remoteTrustedCertificate")
        agreedToCertificateTerms = defaults.bool(forKey: "remoteCertificateTermsAgreed")
        certificateContact = defaults.string(forKey: "remoteCertificateContact") ?? ""
        challengePort = defaults.object(forKey: "remoteChallengePort") as? Int ?? 80
        wantsSharing = defaults.bool(forKey: "remoteSharing")
        notedAnchor = defaults.data(forKey: "remoteNotedAnchor").flatMap { try? JSONDecoder().decode(AuditAnchor.self, from: $0) }
    }

    var isSharing: Bool {
        if case .on = status { return true }
        return false
    }

    /// The folder proxies are served from: wherever new proxies are written.
    var proxyFolder: String? { appModel?.library?.proxyRoot }

    // MARK: Setting up

    func runRequestedHostProjectBatch() {
        let arguments = ProcessInfo.processInfo.arguments
        guard hostProjectBatchTask == nil, let position = arguments.firstIndex(of: "--sam-project-batch"),
              let path = arguments.dropFirst(position + 1).first, path.hasPrefix("/") else { return }
        guard let hub else {
            appModel?.alert = unavailableReason ?? "S.A.M. could not open the project batch."
            return
        }
        let plan = URL(fileURLWithPath: path)
        hostProjectBatchTask = Task.detached(priority: .utility) { [weak self] in
            do { try await hub.runHostProjectBatch(planURL: plan) }
            catch {
                let message = "Project batch stopped. " + error.localizedDescription
                await MainActor.run { self?.appModel?.alert = message }
            }
        }
    }

    /// Called once the app has opened its catalogue. Picks sharing back up if it was on.
    func attach(_ model: AppModel) {
        guard hub == nil else { return }
        appModel = model
        guard let library = model.library, let tools = library.tools else {
            unavailableReason = "Sharing uses FFprobe to check the editorial media. Install the FFmpeg tools (brew install ffmpeg) and reopen the app."
            return
        }
        do {
            let support = AppNames.libraryFolder(
                in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
                .appendingPathComponent("Remote")
            let renderer = RemoteProxyRenderer(tools: tools, cacheRoot: support.appendingPathComponent("Editorial Delivery").path, mode: .editorial)
            hub = try RemoteHub(directory: support.path, catalog: model.catalog, provider: renderer, workerEndpoint: activeWorker,
                                verifyVisualProxy: { try renderer.verifyForVisualSearch($0, $1) }, automaticTranscription: true)
            hub?.chooseProjectFolder = { action in
                DispatchQueue.main.sync {
                    NSApp.activate(ignoringOtherApps: true)
                    let chooser = NSOpenPanel()
                    chooser.canChooseFiles = false
                    chooser.canChooseDirectories = true
                    chooser.prompt = action
                    chooser.message = action == "Add Source Folder" ? "Choose a folder on this Mac. Click Scan in the Project when ready." : "Choose a separate storage destination for this Project’s metadata snapshot."
                    return chooser.runModal() == .OK ? chooser.url : nil
                }
            }
            hub?.chooseProjectFolders = {
                DispatchQueue.main.sync {
                    NSApp.activate(ignoringOtherApps: true)
                    let chooser = NSOpenPanel()
                    chooser.canChooseFiles = false
                    chooser.canChooseDirectories = true
                    chooser.allowsMultipleSelection = true
                    chooser.prompt = "Add Folders"
                    chooser.message = "Choose source folders on this Mac. Use Command-click to select several folders; add folders from other locations in another selection. Existing sources stay in the project."
                    return chooser.runModal() == .OK ? chooser.urls : nil
                }
            }
            hub?.projectInviteHost = { UserDefaults.standard.string(forKey: "remotePublicHost") ?? "" }
            restoreAccountService()
            if let hub {
                posterTask = Task(priority: .utility) { [weak self] in
                    while !Task.isCancelled, let root = self?.proxyFolder {
                        let advanced = (try? await hub.indexPendingPosters(proxyRoot: root)) ?? false
                        try? await Task.sleep(for: advanced ? .seconds(1) : .seconds(30))
                    }
                }
            }
            if let hub {
                faceTask = Task(priority: .utility) { [weak self] in
                    while !Task.isCancelled, let root = self?.proxyFolder {
                        let advanced = (try? await hub.indexPendingFaces(proxyRoot: root)) ?? false
                        if !advanced { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                    }
                }
            }
            if let hub {
                visualTask = Task { [weak self] in
                    while !Task.isCancelled {
                        guard let root = self?.proxyFolder else { return }
                        let work = Task.detached(priority: .utility) { try hub.indexVisualCatalogs(proxyRoot: root) }
                        var moreWork = false
                        do {
                            let progress = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                            self?.visualStatus = progress.message
                            moreWork = progress.moreWork
                        } catch is CancellationError {
                            return
                        } catch {
                            self?.visualStatus = "Waiting for the configured ComfyUI worker. Indexing will retry."
                        }
                        try? await Task.sleep(for: moreWork ? .seconds(1) : .seconds(30))
                    }
                }
            }
            unavailableReason = nil
            refresh()
            if wantsSharing { start() }
        } catch {
            unavailableReason = "Remote sharing could not open its records: \(error.localizedDescription)"
        }
    }

    func applyWorker() async {
        guard !testingWorker, let visual = hub?.visual else { return }
        let candidate: ComfyWorkerEndpoint
        do { candidate = try ComfyWorkerEndpoint(workerAddress) }
        catch { workerMessage = error.localizedDescription; return }
        testingWorker = true
        workerMessage = "Checking text and image search on the worker…"
        defer { testingWorker = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try VisualSearchService.testWorker(candidate)
            }.value
            visual.useWorker(candidate)
            activeWorker = candidate
            workerAddress = candidate.url.absoluteString
            UserDefaults.standard.set(workerAddress, forKey: Self.workerKey)
            workerMessage = "Connected. Text and image checks passed."
        } catch {
            workerMessage = "Could not verify both Strada search nodes. Check the worker address, model and network connection. The active worker is still " + activeWorker.url.absoluteString
        }
    }

    private func config() -> RemoteConfig? {
        guard let root = proxyFolder else { return nil }
        var passphrase = Keychain.token(for: Self.passphraseAccount) ?? ""
        if passphrase.isEmpty {
            passphrase = UUID().uuidString + UUID().uuidString
            Keychain.setToken(passphrase, for: Self.passphraseAccount)
        }
        var config = RemoteConfig(transport: transport, publicHost: publicHost, port: UInt16(clamping: port),
                                  proxyRoots: [root], certificatePassphrase: passphrase)
        if trustedCertificate, transport.usesTLS {
            config.certificate = .letsEncrypt(contact: certificateContact, agreedToTerms: agreedToCertificateTerms)
            config.challengePort = UInt16(clamping: challengePort)
        }
        return config
    }

    // MARK: Sharing

    func setSharing(_ on: Bool) {
        wantsSharing = on
        on ? start() : stop()
    }

    private func restartIfSharing() {
        if wantsSharing, hub != nil { start() }
    }

    func start() {
        guard let hub, let config = config() else { return }
        problem = nil
        status = .starting
        Task {
            do {
                status = .on(try await hub.start(config))
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        hub?.stop()
        status = .off
    }

    private(set) var openingBrowser = false

    private(set) var desktopURL: URL?
    private(set) var desktopProblem: String?

    /// Both surfaces enter the same authenticated workspace; the catalogue is owned by this host.
    func studioWorkspaceURL(view: String? = nil) async throws -> URL {
        guard let hub, let root = proxyFolder else {
            throw IngestProblem(unavailableReason ?? "The studio catalog is still opening.")
        }
        let portKey = "studioBrowserLastPort"
        let preferredPort = UInt16(exactly: UserDefaults.standard.integer(forKey: portKey)) ?? 0
        let url = try await hub.studioBrowserURL(proxyRoot: root, preferredPort: preferredPort)
        if let port = url.port { UserDefaults.standard.set(port, forKey: portKey) }
        var address = URLComponents(url: url, resolvingAgainstBaseURL: false)
        address?.queryItems = [URLQueryItem(name: "view", value: view ?? "projects")]
        guard let result = address?.url else { throw URLError(.badURL) }
        return result
    }

    func showDesktop(view: String? = nil) async {
        desktopProblem = nil
        do { desktopURL = try await studioWorkspaceURL(view: view) }
        catch { desktopProblem = error.localizedDescription }
    }

    func openStudioBrowser(view: String? = nil) async {
        guard !openingBrowser else { return }
        openingBrowser = true
        defer { openingBrowser = false }
        do {
            let url = try await studioWorkspaceURL(view: view)
            if !NSWorkspace.shared.open(url) { throw URLError(.cannotOpenFile) }
        } catch { appModel?.alert = error.localizedDescription }
    }

    func watchForLocalOwnerWorkspaces() async {
        while !Task.isCancelled {
            for request in LocalWorkspaceTicket.requests() {
                await deliverLocalOwnerWorkspace(request)
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func deliverLocalOwnerWorkspace(_ request: String) async {
        guard let hub, let root = proxyFolder,
              let file = LocalWorkspaceTicket.open(request, flags: O_WRONLY, size: 0...0) else { return }
        defer { try? file.close() }
        let port = UInt16(exactly: UserDefaults.standard.integer(forKey: "studioBrowserLastPort")) ?? 0
        guard let url = try? await hub.localOwnerWorkspaceLink(proxyRoot: root, preferredPort: port) else { return }
        try? file.write(contentsOf: Data(url.absoluteString.utf8))
    }

    private(set) var accountConfigurationMessage = "Email account sign-in has not been configured."

    func restoreAccountService() {
        guard let hub else { return }
        hub.requireAccountSignIn=UserDefaults.standard.bool(forKey: "samAccountsEnabled")
        guard hub.requireAccountSignIn else { hub.accountService=nil;return }
        do {
            guard let data=UserDefaults.standard.data(forKey:"samSMTPSettings"),
                  let smtp=try? JSONDecoder().decode(AccountSMTPSettings.self,from:data),smtp.valid,
                  let owner=UserDefaults.standard.string(forKey:"samAccountOwnerEmail"),HostAccountStore.normalizeEmail(owner) != nil else {throw HostAccountError.unavailable}
            let password=Keychain.token(for:"sam-account-smtp") ?? ""
            guard smtp.username.isEmpty || !password.isEmpty else {throw HostAccountError.unavailable}
            let support=AppNames.libraryFolder(in:FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0])
            let remote=support.appendingPathComponent("Remote")
            let key=try AuditLog.loadOrCreateKey(at:remote.appendingPathComponent("accounts.key").path)
            let users=try HostAccountStore(path:remote.appendingPathComponent("accounts.sqlite").path,key:key)
            let host=UserDefaults.standard.string(forKey:"remotePublicHost") ?? ""
            let publicURL=host.isEmpty ? nil : URL(string:"https://"+host)
            let installer=support.appendingPathComponent("Distribution/S.A.M-Client.pkg")
            hub.accountService=HostAccountService(users:users,grants:hub.grants,
                sender:{name,email,code in try smtp.sendCode(name:name,email:email,code:code,password:password)},
                installer:installer,ownerEmail:owner,publicURL:publicURL)
            accountConfigurationMessage="Individual account sign-in is enabled. Users must verify their email before downloading the client."
        } catch {
            hub.accountService=nil
            accountConfigurationMessage="Account setup needs attention. Check the email sender, credentials and owner email."
        }
    }

    func applyAccounts(smtp: AccountSMTPSettings, password: String, ownerEmail: String) async {
        guard smtp.valid,let owner=HostAccountStore.normalizeEmail(ownerEmail) else {accountConfigurationMessage="Enter valid mail-server settings and the owner's email.";return}
        if !password.isEmpty {Keychain.setToken(password,for:"sam-account-smtp")}
        guard smtp.username.isEmpty || !(Keychain.token(for:"sam-account-smtp") ?? "").isEmpty else {
            accountConfigurationMessage="Save the mail-server credential in Keychain first.";return
        }
        guard let data=try? JSONEncoder().encode(smtp) else {return}
        UserDefaults.standard.set(data,forKey:"samSMTPSettings")
        UserDefaults.standard.set(owner,forKey:"samAccountOwnerEmail")
        UserDefaults.standard.set(true,forKey:"samAccountsEnabled")
        restoreAccountService()
        hub?.resetStudioBrowser()
        restartIfSharing()
        await showDesktop()
    }

    // MARK: Editors

    func invite(name: String, days: Int?) {
        guard let hub, let config = config() else { return }
        do {
            let (grant, link) = try hub.invite(name: name, expiresInDays: days, config: config)
            lastInvite = Invite(name: grant.name, link: link.webURL.absoluteString)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        refresh()
    }

    func revoke(_ editor: EditorSummary) {
        do { try hub?.grants.revoke(id: editor.id) } catch { problem = error.localizedDescription }
        refresh()
    }

    func resetInitials(_ editor: EditorSummary) {
        do { try hub?.grants.resetInitials(id: editor.id) } catch { problem = error.localizedDescription }
        refresh()
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Audit trail

    func refresh() {
        guard let hub else { return }
        editors = (try? hub.editors()) ?? editors
        recent = (try? hub.audit.entries(limit: 40)) ?? recent
        entryCount = (try? hub.audit.count()) ?? entryCount
        // A renewal changes the certificate's date while sharing stays on.
        if case .on = status, let running = hub.running { status = .on(running) }
        renewalProblem = hub.renewalProblem
    }

    func verify() {
        guard let hub else { return }
        do {
            report = try hub.verifyAudit(against: notedAnchor)
        } catch {
            report = RemoteHub.AuditReport(entries: 0, ok: false, message: error.localizedDescription, anchor: nil)
        }
        refresh()
    }

    /// The anchor text to keep somewhere the log cannot reach, and remembered here so the next
    /// verification checks that nothing before it has gone.
    func noteAnchor() {
        guard let anchor = report?.anchor ?? (try? hub?.audit.anchor()) ?? nil else { return }
        notedAnchor = anchor
        UserDefaults.standard.set(try? JSONEncoder().encode(anchor), forKey: "remoteNotedAnchor")
        copy("StradaXR audit log: entry \(anchor.seq), seal \(anchor.hash)")
    }

    var notedAnchorText: String? { notedAnchor.map { "entry \($0.seq)" } }

    func export() {
        guard let hub else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "StradaXR audit log.jsonl"
        panel.message = "One line per entry, oldest first."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try hub.exportAudit(to: url) } catch { problem = error.localizedDescription }
    }
}

extension RemoteTransport {
    var displayName: String {
        switch self {
        case .relayPassthrough: return "Through a relay that passes the connection straight through"
        case .tunnel: return "Through a tunnel that adds its own certificate (Cloudflare Tunnel)"
        case .direct: return "Directly to this Mac"
        }
    }

    var explanation: String {
        switch self {
        case .relayPassthrough:
            return "This Mac makes the connection out to your relay server, which hands editors' encrypted traffic to it untouched, so the relay cannot read anything. Browsers will warn about this Mac's own certificate, so editors in a browser need a certificate their browser trusts installed on the relay path first. Nothing listens beyond this Mac itself."
        case .tunnel:
            return "A tunnel program on this Mac forwards a public address to a plain local port and supplies the certificate editors' browsers trust. The tunnel company sees the traffic. Check that its terms allow carrying this much video before relying on it. This is the setting that works with a browser today."
        case .direct:
            return "Editors connect straight to this Mac over your own internet line, and nobody else carries the video. It needs a domain name pointed at your public address and your router sending port 443 to this Mac. Turn on the trusted certificate below so browsers open it without a warning."
        }
    }
}

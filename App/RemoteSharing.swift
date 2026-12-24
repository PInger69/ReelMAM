import AppKit
import CryptoKit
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
    private var reviewTask: Task<Void, Never>?
    private var faceTask: Task<Void, Never>?
    private var pictureTagTask: Task<Void, Never>?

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
                reviewTask = Task(priority: .utility) { [weak self] in
                    while !Task.isCancelled, let root = self?.proxyFolder {
                        let advanced = (try? await hub.prepareNextReview(proxyRoot: root)) ?? false
                        try? await Task.sleep(for: advanced ? .milliseconds(200) : .seconds(30))
                    }
                }
            }
            if let hub {
                pictureTagTask = Task.detached(priority: .background) {
                    while !Task.isCancelled {
                        let advanced = (try? await hub.tagPendingPictures()) ?? false
                        try? await Task.sleep(for: advanced ? .milliseconds(200) : .seconds(30))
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
    private(set) var accountSignInConfigured = false
    private(set) var testingAccountMail = false
    private(set) var accountMailMessage: String?
    private static let legacyAccountCredential = "sam-account-smtp"

    private struct AccountMailCheck: Equatable {
        let smtp: AccountSMTPSettings
        let owner: String
        let credential: SHA256.Digest

        init(smtp: AccountSMTPSettings, owner: String, password: String) {
            self.smtp = smtp
            self.owner = owner
            self.credential = SHA256.hash(data: Data(password.utf8))
        }
    }
    private var accountMailCheck: AccountMailCheck?

    private var savedAccountSMTP: AccountSMTPSettings? {
        UserDefaults.standard.data(forKey: "samSMTPSettings").flatMap {
            try? JSONDecoder().decode(AccountSMTPSettings.self, from: $0)
        }
    }

    private func accountService(hub: RemoteHub, smtp: AccountSMTPSettings?, password: String, owner: String) throws -> HostAccountService {
        let support = AppNames.libraryFolder(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
        let remote = support.appendingPathComponent("Remote")
        let key = try AuditLog.loadOrCreateKey(at: remote.appendingPathComponent("accounts.key").path)
        let users = try HostAccountStore(path: remote.appendingPathComponent("accounts.sqlite").path, key: key)
        let host = UserDefaults.standard.string(forKey: "remotePublicHost") ?? ""
        let publicURL = host.isEmpty ? nil : URL(string: "https://" + host)
        let installer = support.appendingPathComponent("Distribution/S.A.M-Client.pkg")
        let sender: HostAccountService.Sender?
        if let smtp {
            sender = { name, email, code in try smtp.sendCode(name: name, email: email, code: code, password: password) }
        } else { sender = nil }
        return HostAccountService(users: users, grants: hub.grants, sender: sender,
                                  installer: installer, ownerEmail: owner, publicURL: publicURL, studioWideAccess: true,
                                  manualRegistration: UserDefaults.standard.bool(forKey: "samManualRegistrationEnabled"),
                                  // On unless switched off: defaults write com.stradaxr.mam samOpenRegistrationEnabled -bool NO
                                  openRegistration: UserDefaults.standard.object(forKey: "samOpenRegistrationEnabled") as? Bool ?? true)
    }

    func restoreAccountService() {
        guard let hub else { return }
        hub.requireAccountSignIn = UserDefaults.standard.bool(forKey: "samAccountsEnabled")
        guard hub.requireAccountSignIn else {
            hub.accountService = nil
            accountSignInConfigured = false
            accountConfigurationMessage = "Email account sign-in has not been configured."
            return
        }
        do {
            guard let smtp = savedAccountSMTP, smtp.valid,
                  let owner = UserDefaults.standard.string(forKey: "samAccountOwnerEmail").flatMap(HostAccountStore.normalizeEmail)
            else { throw HostAccountError.unavailable }
            let password = smtp.username.isEmpty ? "" : (Keychain.token(for: smtp.credentialReference ?? Self.legacyAccountCredential) ?? "")
            guard smtp.username.isEmpty || !password.isEmpty else { throw HostAccountError.unavailable }
            hub.accountService = try accountService(hub: hub, smtp: smtp, password: password, owner: owner)
            accountSignInConfigured = true
            accountConfigurationMessage = "Individual sign-in is enabled for studio owner \(owner)."
        } catch {
            // Stored password credentials remain usable during an email configuration outage.
            if let owner = UserDefaults.standard.string(forKey: "samAccountOwnerEmail").flatMap(HostAccountStore.normalizeEmail) {
                hub.accountService = try? accountService(hub: hub, smtp: nil, password: "", owner: owner)
            } else { hub.accountService = nil }
            accountSignInConfigured = false
            accountConfigurationMessage = UserDefaults.standard.bool(forKey: "samManualRegistrationEnabled")
                ? "Email/password registration is enabled with manual administrator approval. Email delivery is not configured for password recovery."
                : "Registration and password recovery need a tested email sender. Existing password accounts can still sign in."
        }
    }

    func clearAccountMailTest() {
        accountMailCheck = nil
        accountMailMessage = nil
    }

    private func accountMailCandidate(smtp: AccountSMTPSettings, password: String, ownerEmail: String) -> (owner: String, password: String)? {
        guard smtp.valid, let owner = HostAccountStore.normalizeEmail(ownerEmail) else {
            accountMailMessage = "Enter valid mail-server settings and the studio owner's email."
            return nil
        }
        let credential: String
        if smtp.username.isEmpty {
            credential = ""
        } else if !password.isEmpty {
            credential = password
        } else {
            credential = Keychain.token(for: savedAccountSMTP?.credentialReference ?? Self.legacyAccountCredential) ?? ""
        }
        guard (smtp.username.isEmpty || !credential.isEmpty),
              !credential.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            accountMailMessage = "Enter the mail-server credential for the SMTP username."
            return nil
        }
        return (owner, credential)
    }

    func testAccountMail(smtp: AccountSMTPSettings, password: String, ownerEmail: String) async -> Bool {
        guard !testingAccountMail else { return false }
        clearAccountMailTest()
        guard let candidate = accountMailCandidate(smtp: smtp, password: password, ownerEmail: ownerEmail) else { return false }
        testingAccountMail = true
        defer { testingAccountMail = false }
        do {
            try await Task.detached(priority: .utility) {
                try smtp.sendDeliveryTest(to: candidate.owner, password: candidate.password)
            }.value
            accountMailCheck = AccountMailCheck(smtp: smtp, owner: candidate.owner, password: candidate.password)
            accountMailMessage = "The relay accepted the test email to \(candidate.owner). Check for it before enabling sign-in."
            return true
        } catch {
            accountMailMessage = "The test email could not be sent. Check the SMTP server, TLS, sender and credential."
            return false
        }
    }

    func applyAccounts(smtp: AccountSMTPSettings, password: String, ownerEmail: String) async -> Bool {
        guard !testingAccountMail, let candidate = accountMailCandidate(smtp: smtp, password: password, ownerEmail: ownerEmail) else { return false }
        guard accountMailCheck == AccountMailCheck(smtp: smtp, owner: candidate.owner, password: candidate.password) else {
            accountMailMessage = "Send a test email with these settings before saving."
            return false
        }
        guard let hub else {
            accountMailMessage = "Wait for the studio workspace to open before saving."
            return false
        }
        do {
            let service = try accountService(hub: hub, smtp: smtp, password: candidate.password, owner: candidate.owner)
            let previousReference = savedAccountSMTP?.credentialReference
            var saved = smtp
            if !smtp.username.isEmpty {
                saved.credentialReference = password.isEmpty ? previousReference : Self.legacyAccountCredential + "-" + UUID().uuidString
            }
            let data = try JSONEncoder().encode(saved)
            if let reference = saved.credentialReference, reference != previousReference {
                // Store the replacement separately so a failed Keychain write preserves the saved configuration.
                Keychain.setToken(candidate.password, for: reference)
                guard Keychain.token(for: reference) == candidate.password else { throw HostAccountError.unavailable }
            }
            UserDefaults.standard.set(data, forKey: "samSMTPSettings")
            UserDefaults.standard.set(candidate.owner, forKey: "samAccountOwnerEmail")
            UserDefaults.standard.set(true, forKey: "samAccountsEnabled")
            hub.requireAccountSignIn = true
            hub.accountService = service
            accountSignInConfigured = true
            accountConfigurationMessage = "Individual sign-in is enabled for studio owner \(candidate.owner)."
            clearAccountMailTest()
            if let previousReference, previousReference != saved.credentialReference {
                Keychain.setToken("", for: previousReference)
            }
        } catch {
            accountMailMessage = "The sign-in settings could not be saved. Check the host's account storage and Keychain."
            return false
        }
        hub.resetStudioBrowser()
        restartIfSharing()
        await showDesktop()
        return true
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

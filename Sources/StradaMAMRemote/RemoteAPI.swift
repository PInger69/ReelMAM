// Apple platforms only: this code is built on CryptoKit, Network and Security.
#if canImport(CryptoKit) && canImport(Network)
import Foundation
import Darwin
import GRDB
import StradaMAMCore

// MARK: Router

/// The read-only API editors talk to. Pure request-in, response-out, so it is tested without
/// a network and served unchanged by `RemoteServer`.
///
/// What it can reach: catalogue metadata, and proxy files that are registered in the
/// catalogue, finished, verified against their source, and inside a configured proxy folder.
/// There is no route that takes a file path, and nothing that returns an original.
public final class RemoteAPI: @unchecked Sendable {
    public static let apiVersion = 1
    public var accountService: HostAccountService?
    public var requireAccountSignIn = false

    public let catalog: Catalog
    public let grants: GrantStore
    public let serverName: String
    var ingest = ProjectIngestService()
    let proxyRoots: [String]
    var studioCast: StudioCast?
    var projects: StudioProjects?
    var projectOwner: ProjectAdministration?
    var activeProject: StudioProject?
    var activeRole: ProjectRole?
    var canPairResolvePanel = false
    var isLocalResolvePanel = false
    var resolvePanelHTTPSOrigin: URL?
    var canPairAccountResolvePanel = false
    var hasLocalAccountResolvePanelListener = false
    var mediaStatusRoots: [String]?
    private let throttle = AuthThrottle()
    let visual: VisualSearchService?
    let delivery: ProxyDeliveryPolicy
    public let audit: AuditLog
    /// Set when editors reach the server over HTTPS (any tunnel, relay or TLS mode), so the
    /// browser only ever sends its sign-in cookie over an encrypted connection.
    public var cookieSecure = false
    /// Pages and manifests are capped so one request cannot ask for the whole library.
    public var maxPage = 1000
    public var maxManifest = 20_000

    public init(catalog: Catalog, grants: GrantStore, proxyRoots: [String], delivery: ProxyDeliveryPolicy,
                audit: AuditLog, serverName: String = "StradaXR A.I. MAM", visual: VisualSearchService? = nil) {
        self.visual = visual
        self.delivery = delivery
        self.audit = audit
        self.catalog = catalog
        self.grants = grants
        self.serverName = serverName
        self.proxyRoots = proxyRoots.map { Self.canonical($0) }
    }

    static func canonical(_ path: String) -> String {
        var resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if !resolved.hasSuffix("/") { resolved += "/" }
        return resolved
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    func json<T: Encodable>(_ value: T) -> HTTPResponse {
        guard let data = try? Self.encoder.encode(value) else { return .error(500, "encoding failed") }
        return HTTPResponse(status: 200, headers: [("Content-Type", "application/json"),
                                                   ("Cache-Control", "private, no-store"),
                                                   ("X-Content-Type-Options", "nosniff")], body: .data(data))
    }

    // MARK: Entry point

    /// `peer` identifies the caller for throttling failed sign-ins (the tunnel's forwarded
    /// client address when there is one, the socket address otherwise).
    public func handle(_ request: HTTPRequest, peer: String, now: Date = Date()) -> HTTPResponse {
        // Read-only, apart from the few writes an editor's own session makes: locking their
        // initials and signing in or out of the browser app.
        var writes: Set<String> = ["/v1/me/initials", "/v1/session", "/v1/session/end"]
        if studioCast != nil { writes.formUnion(["/v1/cast/scan", "/v1/cast/name", "/v1/cast-bins/save", "/v1/cast-bins/speaker"]) }
        let components = request.path.split(separator: "/").map(String.init)
        let management = components.starts(with: ["v1", "projects"]) && (projectOwner != nil || accountService != nil)
        let projectBin = components.starts(with: ["v1", "p"]) && Array(components.dropFirst(3)) == ["cast-bins","save"]
        let resource = components.starts(with: ["v1", "p"]) ? Array(components.dropFirst(3)) : Array(components.dropFirst())
        let projectCastWrite = studioCast != nil && components.starts(with: ["v1","p"]) &&
            [["cast","scan-project"], ["cast","review-match"], ["cast","label-appearance"], ["cast","prepare-identities"], ["cast","scan"], ["cast","name"], ["cast-bins","speaker"]].contains(resource)
        let projectReview = projects != nil && resource.count == 3 && resource.first == "assets" && ["review","playback","tags","clock"].contains(resource.last ?? "")
        let panelPairing = components.starts(with: ["v1", "p"]) && resource == ["resolve-panel"]
        let accountWrite = components.starts(with: ["v1","auth"]) || components.starts(with: ["v1","account"])
        let isWrite = request.method == "POST" && (request.path.hasPrefix("/v1/ingest/") || accountWrite || writes.contains(request.path) || management || projectReview || projectCastWrite || projectBin || panelPairing || (projects != nil && request.path == "/v1/cast-bins/save"))
        guard request.method == "GET" || request.method == "HEAD" || isWrite else {
            return .error(405, "read-only service", extra: [("Allow", "GET, HEAD")])
        }
        // A page on another website can make a browser send a POST, but cannot add this header
        // without the server's say-so, which it never gives. So no cross-site writes.
        if request.method == "POST", request.headers["x-stradaxr"] != "1" {
            return .error(400, "missing X-StradaXR header")
        }
        if request.path.hasPrefix("/v1/ingest/") { return ingestRequest(request, now: now) }
        if let response = accountPublicRoute(request, peer: peer, now: now) { return response }
        if !request.body.isEmpty && !request.path.hasPrefix("/v1/account/") { return .error(400,"Unexpected request body") }
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // The one unauthenticated route, for the tunnel's health check. Says nothing about the library.
        if parts == ["healthz"] {
            return HTTPResponse(status: 200, headers: [("Content-Type", "text/plain")], body: .data(Data("ok".utf8)))
        }
        // The browser app itself: the same files for everyone, with no library data in them.
        if request.method != "POST", let page = WebApp.assets[request.path] {
            let data = Data(page.body.utf8)
            return HTTPResponse(status: 200, headers: [("Content-Type", page.contentType)] + WebApp.securityHeaders,
                                body: request.method == "HEAD" ? .headOnly(length: UInt64(data.count)) : .data(data))
        }
        if request.path == "/v1/session/end" {
            guard request.method == "POST" else { return .error(405, "use POST") }
            if let token = request.bearerToken ?? Self.cookie("sx",in:request.headers["cookie"]),
               let session = try? grants.authenticate(token:token),session.accountID != nil {
                do {try grants.revoke(id:session.id)}catch{return .error(503,"Could not revoke the session. Please retry sign-out.")}
            }
            return HTTPResponse(status: 200, headers: [("Set-Cookie", sessionCookie("", maxAge: 0)),
                                                       ("Cache-Control", "no-store"), ("Content-Type", "application/json")], body: .data(Data("{}".utf8)))
        }
        guard parts.first == "v1" else { return .error(404, "not found") }

        // Native clients send a bearer token; the browser app's page sends its cookie.
        let token = request.bearerToken ?? Self.cookie("sx", in: request.headers["cookie"])
        let grant: EditorGrant?
        do {
            grant = try token.flatMap { try grants.authenticate(token: $0, now: now) }
        } catch {
            return .error(503, "unavailable")
        }
        guard var grant else {
            if throttle.isBlocked(peer, now: now) {
                // Past the limit nothing more is written: a flood must not be able to fill the log.
                return .error(429, "too many failed attempts", extra: [("Retry-After", "300")])
            }
            throttle.recordFailure(peer, now: now)
            // A revoked or expired token still says whose it was.
            let known = try? token.flatMap { try grants.owner(ofToken: $0) }
            let why = known == nil ? (token == nil ? "no token" : "unknown token")
                : (known?.revokedAt != nil ? "revoked token" : "expired token")
            do {
                try audit.append(AuditEvent(kind: .signInFailed, grantID: known?.id, editor: known?.name,
                                            initials: known?.initials, method: request.method, path: request.path,
                                            status: 401, peer: peer, detail: why), at: now)
            } catch {
                return .error(503, "unavailable")
            }
            return .error(401, "invalid or revoked token", extra: [("WWW-Authenticate", "Bearer")])
        }

        if (requireAccountSignIn || accountService != nil) && grant.accountID == nil {
            return .error(403,"Register and sign into your own account. Shared studio invite sessions are no longer accepted.")
        }
        if let accountID = grant.accountID {
            guard let service = accountService, let user = try? service.users.user(accountID) else { return .error(403,"Account unavailable") }
            if grant.initials == nil {
                do {
                    switch try grants.lockInitials(id: grant.id, user.sessionInitials) {
                    case .locked(let initials), .alreadyLocked(let initials), .conflict(let initials):
                        grant.initials = initials
                    case .invalid: return .error(503, "unavailable")
                    }
                } catch { return .error(503, "unavailable") }
            }
        }
        var response: HTTPResponse
        do {
            let route = Array(parts.dropFirst())
            if grant.isAccountResolvePanel {
                let authorizedOrigin = grant.isLocalAccountResolvePanel
                    ? localAccountResolvePanelOrigin(request) : secureResolvePanelOrigin
                if request.bearerToken != nil, authorizedOrigin != nil,
                   canUseAccountResolvePanel(route, request: request, grant: grant) {
                    response = try projectRoute(route, request, grant: grant, token: token ?? "")
                } else {
                    response = .error(403, "This Resolve panel connection only reads its paired project.")
                }
            } else {
                response = try accountAuthenticatedRoute(request, grant: grant) ?? projectRoute(route, request, grant: grant, token: token ?? "")
            }
        } catch {
            response = .error(500, "internal error")
        }
        // Every authenticated request is written to the audit log *before* anything is sent.
        // If the entry cannot be stored, the request is refused rather than served unrecorded.
        let query = request.query.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        let seq: Int64
        do {
            seq = try audit.append(AuditEvent(kind: .request, grantID: grant.id, editor: grant.name, initials: grant.initials,
                                              method: request.method, path: request.path,
                                              query: query.isEmpty ? nil : query, status: response.status,
                                              bytes: Int64(response.body.length), range: request.headers["range"],
                                              peer: peer), at: now)
        } catch {
            return .error(503, "unavailable")
        }
        // And again when the bytes have really gone: how many, and whether the download finished.
        switch response.body {
        case .data, .file, .openedFile:
            let log = audit, editor = grant, status = response.status
            response.onFinish = { sent, completed in
                _ = try? log.append(AuditEvent(kind: .transfer, grantID: editor.id, editor: editor.name,
                                               initials: editor.initials, method: request.method, path: request.path,
                                               status: status, bytes: sent, peer: peer, ref: seq,
                                               detail: completed ? "complete" : "interrupted"))
            }
        default:
            break
        }
        return response
    }

    func sessionCookie(_ token: String, maxAge: Int) -> String {
        "sx=\(token); Path=/; HttpOnly; SameSite=Strict; Max-Age=\(maxAge)" + (cookieSecure ? "; Secure" : "")
    }

    static func cookie(_ name: String, in header: String?) -> String? {
        header?.split(separator: ";").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix(name + "=") }
            .map { String($0.dropFirst(name.count + 1)) }
    }

    private func sessionProfile(_ grant: EditorGrant) throws -> RemoteMe {
        let workspaceAccount = grant.projectID == nil ? grant.accountID : nil
        let admin = try workspaceAccount.flatMap { id in try accountService?.users.user(id) }
            .map { $0.email == accountService?.ownerEmail } ?? false
        return RemoteMe(studioWideAccess: accountService?.studioWideAccess, accountID: grant.accountID, canApproveAccounts: admin, canManageCurrentProject: projectOwner != nil,
                 canManageProjects: projectOwner != nil || workspaceAccount != nil,
                 projectName: activeProject?.name, projectID: activeProject?.id ?? grant.projectID,
                 projectRole: activeRole, canResolveOriginal: isLocalResolvePanel ? true : nil,
                 canPairResolvePanel: canPairAccountResolvePanel ? true : nil,
                 canNameFaces: studioCast != nil, name: grant.name, initials: grant.initials)
    }

    func route(_ parts: [String], _ request: HTTPRequest, grant: EditorGrant, token: String) throws -> HTTPResponse {
        switch parts {
        case ["session"]:
            // Trades the invite's token for a cookie the page's scripts cannot read, so the
            // browser can authenticate video playback and downloads too.
            guard request.method == "POST" else { return .error(405, "use POST", extra: [("Allow", "POST")]) }
            var response = json(try sessionProfile(grant))
            response.headers.append(("Set-Cookie", sessionCookie(token, maxAge: 30 * 86_400)))
            return response
        case ["me"]:
            return json(try sessionProfile(grant))
        case ["me", "initials"]:
            guard request.method == "POST" else { return .error(405, "use POST", extra: [("Allow", "POST")]) }
            switch try grants.lockInitials(id: grant.id, request.query["value"] ?? "") {
            case .locked, .alreadyLocked:
                let updated = try grants.grant(id: grant.id) ?? grant
                return json(try sessionProfile(updated))
            case .conflict:
                return .error(409, "initials are already locked; ask the owner to reset them")
            case .invalid:
                return .error(400, "initials must be 2 to 4 letters or digits")
            }
        case ["info"]:
            return json(RemoteInfo(name: serverName, apiVersion: Self.apiVersion,
                                   scanning: try activeProject.flatMap { try projects?.isScanning($0.id) },
                                   sourceRemovalRevision: try activeProject.flatMap { _ in try catalog.db.read { try String.fetchOne($0, sql: "SELECT value FROM catalogSetting WHERE key='sourceRemovalRevision'") } },
                                   posterCount: try activeProject.map { _ in try catalog.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM clipPoster") ?? 0 } },
                                   posterRevision: try catalog.db.read { try String.fetchOne($0, sql: "SELECT value FROM catalogSetting WHERE key='posterRevision'") },
                                   assetCount: try catalog.browseableAssetCount(),
                                   editor: grant.name))
        case let path where path.first == "cast-bins":
            guard grant.initials != nil else { return .error(428, "set initials first") }
            return try castBinRoute(Array(path.dropFirst()), request)
        case ["assets"]:
            return try listAssets(request)
        case ["manifest"]:
            guard activeRole != .viewer else { return .error(403, "editor access required") }
            return try manifest(request)
        case ["bins"]:
            return try bins()
        case let path where path.first == "cast":
            return try faceRoute(path, request, grant: grant)
        case ["visual-search"]:
            guard grant.initials != nil else { return .error(428, "set initials first") }
            let referenceID = request.query["similar"]
            let seconds = request.query["at"].flatMap(Double.init)
            if let referenceID {
                guard request.method == "GET" else { return .error(405, "use GET", extra: [("Allow", "GET")]) }
                guard request.query["q"] == nil, UUID(uuidString: referenceID) != nil,
                      let seconds, seconds.isFinite, seconds >= 0 else {
                    return .error(400, "choose a clip and a valid frame time")
                }
            }
            guard let visual else { return json(VisualResults(message: "Visual search is offline.")) }
            let query = (request.query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if referenceID == nil {
                guard !query.isEmpty, query.count <= 512 else { return .error(400, "use 1 to 512 characters") }
            }
            var allowed: Set<String>?
            if request.query["bin"] != nil || request.query["day"] != nil
                || ClipReviewField.allCases.contains(where: { request.query[$0.rawValue] != nil })
                || (referenceID != nil && request.query["mediaKind"] != nil) {
                var scope = request.query
                scope.removeValue(forKey: "q")
                allowed = Set(try matchingAssets(scope, offset: 0, limit: Int.max).assets.map(\.id))
            }
            if let referenceID, let seconds {
                return json(try visual.similar(assetID: referenceID, seconds: seconds, proxyRoots: proxyRoots, allowed: allowed))
            }
            return json(try visual.search(query, proxyRoots: proxyRoots, allowed: allowed))
        case ["search"]:
            return try search(request)
        case let p where p.count == 3 && p[0] == "assets" && ["review","tags","clock"].contains(p[2]):
            guard request.method == "POST" else { return .error(405, "use POST") }
            guard activeProject != nil, activeRole == .editor || (projectOwner != nil && grant.projectID == nil) else {
                return .error(403, "project editor access required")
            }
            guard let reviewer = grant.initials ?? (projectOwner != nil ? grant.name : nil) else { return .error(428, "set initials first") }
            if p[2] == "clock" {
                guard let asset = try catalog.asset(id: p[1]), asset.mediaKind == .video else { return .error(404, "Clip unavailable") }
                guard MasterAudio.usesClock(asset) else { return .error(400, "Only CAM A, CAM B and CAM C clips that keep clock time can be corrected.") }
                let text = (request.query["start"] ?? "").trimmingCharacters(in: .whitespaces)
                var seconds: Double?
                if !text.isEmpty {
                    let typed = text.replacingOccurrences(of: ";", with: ":")
                    let separated = asset.dropFrame ? typed.split(separator: ":").prefix(3).joined(separator: ":") + ";" + (typed.split(separator: ":").last ?? "") : typed
                    guard typed.split(separator: ":").count == 4, (Int(typed.prefix { $0 != ":" }) ?? 24) < 24,
                          let start = Timecode(separated, rate: asset.frameRate),
                          start.description.split(whereSeparator: { ":;".contains($0) }).map({ Int($0) }) == typed.split(separator: ":").map({ Int($0) }) else {
                        return .error(400, "Enter the start as hours, minutes, seconds and frames, such as 13:21:54:00.")
                    }
                    // Saving what is already shown must not round a correction measured finer than a frame.
                    if try catalog.clockCorrection(forAsset: asset.id)?.startTimecode(of: asset) == start { return json(["corrected": true]) }
                    seconds = Double(start.frames - asset.startTimecodeFrames) / ClockCorrection.framesPerSecond(asset)
                }
                guard try catalog.setClockCorrection(assetID: asset.id, seconds: seconds, by: reviewer) != nil else { return .error(404, "Clip unavailable") }
                return json(["corrected": seconds.map { $0 != 0 } ?? false])
            }
            if p[2] == "tags", let found = request.query["reject"] {
                guard let kind = TagKind(rawValue: request.query["kind"] ?? "") else { return .error(400, "Choose a tag to remove") }
                do { try catalog.rejectPictureTag(assetID: p[1], kind: kind, label: found, by: reviewer); return json(["removed": found]) }
                catch ClipReviewError.missing { return .error(404, "Clip unavailable") }
                catch ClipReviewError.invalid { return .error(400, "Choose a tag to remove") }
            }
            if p[2] == "tags" {
                guard let label = request.query["label"], let raw = request.query["seconds"], let seconds = Double(raw) else { return .error(400,"Enter a tag and clip time") }
                do { return json(try catalog.addReviewTag(assetID:p[1],label:label,seconds:seconds)) }
                catch ClipReviewError.missing { return .error(404,"Clip unavailable") }
                catch ClipReviewError.invalid { return .error(400,"Invalid tag or clip time") }
            }
            guard let field = ClipReviewField(rawValue: request.query["field"] ?? ""),
                  let value = request.query["value"], let previous = request.query["previous"] else { return .error(400, "invalid clip mark") }
            do { return json(try catalog.updateReview(assetID: p[1], field: field, from: previous, to: value, reviewer: reviewer)) }
            catch ClipReviewError.missing { return .error(404, "clip unavailable") }
            catch ClipReviewError.conflict { return .error(409, "Another editor changed this mark. Review their choice and try again.") }
            catch ClipReviewError.invalid { return .error(400, "invalid clip mark") }
        case let p where p.count == 3 && p[0] == "assets" && p[2] == "poster":
            guard let jpeg = try browserPoster(for: p[1]) else { return .error(404, "thumbnail unavailable") }
            return HTTPResponse(status: 200, headers: [("Content-Type","image/jpeg"), ("Cache-Control","private, no-cache"),
                ("X-Content-Type-Options","nosniff")], body: request.method == "HEAD" ? .headOnly(length: UInt64(jpeg.count)) : .data(jpeg))
        case let p where p.count == 3 && p[0] == "assets" && p[2] == "scrub":
            guard request.method == "GET" else { return .error(405, "use GET", extra: [("Allow", "GET")]) }
            guard grant.initials != nil else { return .error(428, "set initials first") }
            return try thumbnailScrub(id: p[1])
        case let p where p.count == 3 && p[0] == "assets" && p[2] == "audio-peaks":
            guard request.method == "GET" else { return .error(405, "use GET", extra: [("Allow", "GET")]) }
            return try audioPeaks(id: p[1], request: request, grant: grant)
        case let p where p.count == 3 && p[0] == "assets" && ["transcription", "captions.vtt", "captions.srt", "transcript.pdf", "transcript.docx"].contains(p[2]):
            return try transcriptionRoute(id: p[1], resource: p[2], request: request)
        case let p where p.count == 3 && p[0] == "assets" && p[2] == "playback":
            return try browserPlayback(id: p[1], request: request, grant: grant)
        case let p where p.count == 3 && p[0] == "assets" && ["original","daily"].contains(p[2]):
            if canPreviewOriginal && projectOwner == nil && grant.initials == nil {
                return .error(428, "choose your initials first")
            }
            return try serveOriginal(id: p[1], daily: p[2] == "daily", request: request)
        case let p where p.count == 2 && p[0] == "assets":
            return try assetDetail(id: p[1])
        case let p where p.count == 2 && p[0] == "proxies":
            return try serveProxy(id: p[1], request: request, grant: grant)
        default:
            return .error(404, "not found")
        }
    }
}
#endif

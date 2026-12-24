#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore

struct ProjectAdministration {
    let grants: GrantStore
    let choose: (@Sendable (String) -> URL?)?
    let inviteHost: (@Sendable () -> String)?
    var chooseMany: (@Sendable () -> [URL]?)? = nil
}

extension StudioProject {
    func proxyRoots(ingest: ProjectIngestService, fallback: [String]) -> [String] {
        [ingest.directory(id).path] + (managedPreviewRoot.map { [$0] + fallback } ?? fallback)
    }
}

extension RemoteAPI {
    /// The clips a project action applies to: `ids=…`, or `all=1` with the clip filters, search and `exclude=…`.
    func selectedClips(_ q: [String: String], project: StudioProject, registry: StudioProjects) throws -> [Asset] {
        let projectCatalog = try registry.catalog(project.id)
        let selected: [Asset]
        if let all = q["all"] {
            guard all == "1", q["ids"] == nil else { throw ProjectError.invalid }
            let excluded = Set((q["exclude"] ?? "").split(separator: ",").map(String.init))
            guard excluded.allSatisfy({ UUID(uuidString: $0) != nil }) else { throw ProjectError.invalid }
            let scoped = RemoteAPI(catalog: projectCatalog, grants: grants, proxyRoots: [], delivery: delivery, audit: audit)
            let hits = try q["q"].flatMap { $0.isEmpty ? nil : try projectCatalog.searchResults($0, limit: 5000).hits }
            selected = try scoped.matchingAssets(q, offset: 0, limit: Int.max, hits: hits).assets.filter { !excluded.contains($0.id) }
        } else {
            let ids = Set((q["ids"] ?? "").split(separator: ",").map(String.init))
            guard q["exclude"] == nil, !ids.isEmpty, ids.allSatisfy({ UUID(uuidString: $0) != nil }) else { throw ProjectError.invalid }
            selected = try projectCatalog.db.read { try Asset.fetchAll($0, keys: ids) }
            guard selected.count == ids.count else { throw ProjectError.missing }
        }
        return selected
    }

    // Called only after authentication. Legacy and project grants use separate catalogs.
    func projectRoute(_ path: [String], _ request: HTTPRequest, grant: EditorGrant, token: String) throws -> HTTPResponse {
        if let id = grant.accountID {
            guard let accountService, try accountService.users.user(id) != nil else { return .error(403,"Account unavailable") }
        }
        if path.first == "projects" {
            guard let projects, grant.projectID == nil, projectOwner != nil || grant.accountID != nil else { return .error(403, "project account required") }
            let owner = projectOwner ?? ProjectAdministration(grants: grants, choose: nil, inviteHost: nil)
            do { return try manage(Array(path.dropFirst()), request, projects, owner, grant: grant) }
            catch let error as ProjectError {
                let status = error == .missing ? 404 : (error == .busy || error == .duplicate || error == .nameChanged ? 409 : 400)
                return .error(status, error.localizedDescription)
            }
        }
        let explicit = path.first == "p"
        if explicit && path.count < 3 { return .error(404, "project unavailable") }
        let id = explicit ? path[1] : grant.projectID
        guard let id else {
            if grant.accountID != nil && ![["me"],["session"],["me","initials"]].contains(path) {
                return .error(403,"Choose a project from your workspace")
            }
            return try route(path, request, grant: grant, token: token)
        }
        if let assigned = grant.projectID, assigned != id { return .error(403, "project access required") }
        guard let projects, let project = try? projects.project(id) else { return .error(403,"project access required") }
        var accountMembership: HostAccountStore.ProjectMembership?
        if let accountID = grant.accountID {
            accountMembership = try accountService?.membership(userID: accountID, projectID: id)
            guard let accountMembership else { return .error(403,"project access required") }
            if grant.isAccountResolvePanel {
                guard accountMembership.canEdit, accountMembership.id == grant.projectMembershipID else {
                    return .error(403, "The Resolve panel's project access has ended.")
                }
            }
        } else {
            guard projectOwner != nil || (id == grant.projectID && grant.projectRole != nil) else { return .error(403,"project access required") }
            if let service = accountService, try service.users.projectHasOwner(id) { return .error(403,"Sign into the account that owns this project") }
        }
        let resource = explicit ? Array(path.dropFirst(2)) : path
        let accountRole = accountMembership?.role
        var localOrigin: URLComponents?
        if accountRole == "owner", let service = accountService, let email = service.ownerEmail,
           let accountID = grant.accountID, let origin = localAccountResolvePanelOrigin(request),
           try service.users.user(accountID)?.email == email {
            localOrigin = origin
        }
        if grant.isLocalAccountResolvePanel && localOrigin == nil {
            return .error(403, "This Resolve panel's local project access has ended.")
        }
        let pairingOrigin = localOrigin ?? secureResolvePanelOrigin
        let canPairAccount = grant.projectID == nil && accountMembership?.canEdit == true && pairingOrigin != nil
        if explicit && resource == ["resolve-panel"] {
            guard request.method == "POST", request.query.isEmpty else { return .error(405, "use POST") }
            guard canPairAccount, let accountMembership, let pairingOrigin else {
                return .error(403, "Sign into the project at the studio HTTPS address or on SAM HOST to connect Resolve.")
            }
            return try pairAccountResolvePanel(grant: grant, projectID: project.id,
                                               membershipID: accountMembership.id, origin: pairingOrigin)
        }
        // These routes read only the project database on the studio SSD. Even resolving a
        // proxy root per thumbnail can block the entire bin when a network volume is slow.
        let catalogOnly = resource == ["me"] || resource == ["info"] || resource == ["bins"]
            || (resource == ["assets"] && request.query["view"] == "catalog")
            || (resource.count == 3 && resource.first == "assets" &&
                ["poster", "review", "clock", "transcription", "captions.vtt", "captions.srt",
                 "transcript.pdf", "transcript.docx"].contains(resource.last ?? ""))
        let projectRoots = mediaRoots(for: project)
        let roots = catalogOnly ? [] : projectRoots
        let catalog = try projects.catalog(id)
        let scopedVisual = resource == ["visual-search"] ? visual?.inCatalog(catalog) : nil
        let scoped = RemoteAPI(catalog: catalog, grants: grants, proxyRoots: roots,
                               delivery: delivery, audit: audit, serverName: project.name, visual: scopedVisual)
        scoped.projects = projects
        scoped.activeProject = project
        scoped.mediaStatusRoots = projectRoots
        scoped.activeRole = accountRole == "owner" ? .editor : accountRole.flatMap(ProjectRole.init(rawValue:)) ?? grant.projectRole
        scoped.accountService = accountService
        if grant.projectID == nil {
            scoped.projectOwner = grant.accountID != nil
                ? (accountRole == "owner" ? ProjectAdministration(grants: grants, choose: nil, inviteHost: nil) : nil)
                : projectOwner
        }
        scoped.isLocalResolvePanel = grant.isLocalAccountResolvePanel ||
            (canPairResolvePanel && !grant.isAccountResolvePanel && grant.projectID == id && grant.projectRole == .editor)
        scoped.canPairAccountResolvePanel = canPairAccount
        if let studioCast, grant.projectID == nil, scoped.projectOwner != nil {
            scoped.studioCast = projects.faceScanner(for: id, using: studioCast)
        }
        scoped.cookieSecure = cookieSecure
        if let reply = try scoped.resolvePanelRoute(resource, request) { return reply }
        return try scoped.route(resource, request, grant: grant, token: token)
    }

    private func mediaRoots(for project: StudioProject) -> [String] {
        project.proxyRoots(ingest: ingest, fallback: proxyRoots)
    }

    private func accessibleProjects(_ registry: StudioProjects, grant: EditorGrant) throws -> [StudioProject] {
        let all = try registry.projects()
        if let accountID = grant.accountID, let accountService {
            if accountService.studioWideAccess { return all }
            let ids = try accountService.users.projectIDs(userID: accountID)
            return all.filter { ids.contains($0.id) }
        }
        return try all.filter { try accountService?.users.projectHasOwner($0.id) != true }
    }

    private struct Member: Encodable { let id, name: String; let role: ProjectRole?; var email: String? = nil }
    private struct RecoveryStatus: Codable {
        let directory, checked: String
        let captured, error: String?
    }
    private struct Settings: Encodable {
        let recovery: RecoveryStatus?
        let project: StudioProject
        let sources: [ProjectSource]
        let members: [Member]
        let previews: PreviewProgress
        let newFootage: NewFootageReport
        let transcription: ProjectTranscription.Progress
        let clipCount: Int
        let metadataFolder, proxyFolder: String
        let canManageStorage: Bool
        let sourceRoots: [String]
    }
    private func manage(_ path: [String], _ request: HTTPRequest, _ registry: StudioProjects, _ owner: ProjectAdministration, grant: EditorGrant) throws -> HTTPResponse {
        let accountID = grant.accountID
        let q = request.query
        if path.isEmpty {
            if request.method == "POST" {
                let project = try registry.create(name: q["name"] ?? "", customer: q["customer"] ?? "")
                if let accountID, let accountService { try accountService.users.assignOwner(userID: accountID,projectID: project.id) }
                return json(project)
            }
            return json(try accessibleProjects(registry, grant: grant))
        }
        if path == ["media-status"] {
            guard request.method == "GET" else { return .error(405, "use GET") }
            let visible = try accessibleProjects(registry, grant: grant)
            return json(registry.mediaStatus.report(for: visible, registry: registry, roots: mediaRoots(for:)))
        }
        let project = try registry.project(path[0])
        if let accountID {
            guard try accountService?.users.role(userID: accountID,projectID: project.id) == "owner" else { return .error(403,"Project owner access required") }
        } else if try accountService?.users.projectHasOwner(project.id) == true { return .error(403,"Sign into this project's owner account") }
        if path.count == 1, request.method != "POST" {
            var storageAllowed=accountID == nil
            if let accountID,let email=try accountService?.users.user(accountID)?.email {storageAllowed=email == accountService?.ownerEmail}
            let members:[Member]
            if accountID != nil,let service=accountService {
                members=try service.users.members(projectID:project.id).map {Member(id:$0.id,name:$0.name,role:ProjectRole(rawValue:$0.role),email:$0.email)}
            } else {
                members=try owner.grants.all().filter {$0.projectID==project.id && $0.isValid(at:Date())}.map {Member(id:$0.id,name:$0.name,role:$0.projectRole)}
            }
            let statusFile = registry.directory.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("NEXIS Recovery Status.json")
            let recovery = storageAllowed ? (try? JSONDecoder().decode(RecoveryStatus.self, from: Data(contentsOf: statusFile))) : nil
            let projectCatalog = try registry.catalog(project.id)
            let recoveredIDs = try projectCatalog.activeRecoveredClipIDs()
            return json(Settings(recovery: recovery, project: project, sources: try registry.sources(project.id), members: members,
                                 previews: try registry.previews.status(project.id, excludingRecovered: recoveredIDs),
                                 newFootage: NewFootageWatch.start(registry).report(projectID: project.id, sources: try registry.sources(project.id).map(\.path)),
                                 transcription: try registry.transcription.status(projectID: project.id),
                                 clipCount: try projectCatalog.browseableAssetCount(),
                                 metadataFolder: registry.directory.path, proxyFolder: project.managedPreviewRoot ?? proxyRoots.first ?? "",
                                 canManageStorage: storageAllowed, sourceRoots: try accountID.flatMap { try accountService?.users.sourceRoots(for: $0) } ?? []))
        }
        if path.count == 2, path[1] == "source-file", request.method == "GET" {
            // Export to…: the original itself, for the project's owner, as a download.
            guard let id = q["asset"], UUID(uuidString: id) != nil,
                  let asset = try registry.catalog(project.id).asset(id: id) else { return .error(404, "Clip unavailable") }
            guard try registry.sources(project.id).contains(where: { asset.sourcePath.hasPrefix($0.path == "/" ? "/" : $0.path + "/") })
            else { return .error(404, "Source outside project") }
            return serveSourceFile(asset, request: request)
        }
        guard path.count == 2, request.method == "POST" else { return .error(405, "use the project controls") }
        var sourcePath = q["path"]
        if let accountID, let service = accountService, try service.users.user(accountID)?.email != service.ownerEmail {
            if ["preview-storage","backup"].contains(path[1]) { return .error(403,"Host administrator access required") }
            if path[1] == "folder" {
                guard let path = q["path"], !path.contains("\0"), path.hasPrefix("/") else {
                    return .error(403,"Choose a folder within your assigned source libraries")
                }
                let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
                guard try service.users.sourceRoots(for: accountID).contains(where: { canonical == $0 || canonical.hasPrefix($0 + "/") })
                else { return .error(403,"Choose a folder within your assigned source libraries") }
                sourcePath = canonical
            }
        }
        if accountID != nil, ["invite","revoke"].contains(path[1]) {
            return .error(403,"Use account invitations tied to a verified email")
        }
        switch path[1] {
        case "resolve-panel":
            guard canPairResolvePanel, projectOwner != nil,
                  let host = request.headers["host"], host.hasPrefix("localhost:"),
                  let port = UInt16(host.dropFirst("localhost:".count)), port > 0 else {
                return .error(403, "Use Project Settings on SAM HOST to connect this Resolve panel.")
            }
            let issued = try grants.invite(name: "Resolve panel", expiresAt: Date().addingTimeInterval(8 * 3600),
                                          projectID: project.id, projectRole: .editor)
            _ = try grants.lockInitials(id: issued.grant.id, "SAM")
            return json(["link": "http://localhost:\(port)/join#\(issued.token)"])
        case "rename":
            guard let previous = q["previous"], let name = q["name"] else { throw ProjectError.invalid }
            return json(["name": try registry.rename(project.id, from: previous, to: name)])
        case "ingest":
            return json(["ticket":ingest.ticket(project: project.id, grant: grant.id), "name":project.name])
        case "original-sharing":
            guard let value=q["enabled"], ["0","1"].contains(value) else { throw ProjectError.invalid }
            try registry.setOriginalSharing(value == "1", project: project.id)
        case "folder":
            struct FolderReply: Encodable {
                let results: [ProjectFolderResult]
                let cancelled: Bool
            }
            let picked: [URL]
            if let raw = sourcePath, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard path.hasPrefix("/"), !path.contains("\0") else { throw ProjectError.folder }
                picked = [URL(fileURLWithPath: path)]
            } else if let chooseMany = owner.chooseMany {
                guard let urls = chooseMany(), !urls.isEmpty else { return json(FolderReply(results: [], cancelled: true)) }
                picked = urls
            } else if let choose = owner.choose {
                guard let url = choose("Add Source Folder") else { return json(FolderReply(results: [], cancelled: true)) }
                picked = [url]
            } else { throw ProjectError.folder }
            let results = try registry.addFolders(picked, to: project.id)
            // Adding a folder again is how removed clips come back: the next scan catalogues them.
            let projectCatalog = try registry.catalog(project.id)
            for result in results where result.status != "failed" { try projectCatalog.restoreRemovedSources(under: result.path) }
            return json(FolderReply(results: results, cancelled: false))
        case "remove-folder":
            return json(["removedClips": try registry.removeFolder(q["source"] ?? "", from: project.id)])
        case "backup":
            guard let folder = owner.choose?("Save Project Metadata Backup") else { return json(["cancelled": true]) }
            return json(["savedTo": try registry.backup(project.id, to: folder).path])
        case "preview-storage":
            guard let path = q["path"], path.hasPrefix("/") else { throw ProjectError.folder }
            try registry.setPreviewRoot(URL(fileURLWithPath: path), project: project.id)
        case "previews":
            guard let root = project.managedPreviewRoot ?? proxyRoots.first else { throw ProjectError.folder }
            return json(["queued": try registry.previews.enqueue(project: project.id, assetID: q["asset"], root: root, registry: registry)])
        case "check-new-footage":
            NewFootageWatch.start(registry).check(registry)
            return json(["checked": true])
        case "sync-proxy-links":
            guard let root = project.managedPreviewRoot else {
                return .error(409, "Choose managed proxy storage in Project Settings before recording proxy links.")
            }
            return json(try ProxyLinks.sync(projectID: project.id, root: root, catalog: try registry.catalog(project.id)))
        case "cancel-proxies":
            return json(["cancelled": try registry.previews.cancelQueued(project: project.id)])
        case "generate-proxies":
            guard let root = try project.managedPreviewRoot ?? registry.ensurePreviewRoot(project) else {
                return .error(409, "Choose managed proxy storage in Project Settings before generating proxies.")
            }
            let selected = try selectedClips(q, project: project, registry: registry)
            let queued = try registry.previews.enqueue(project: project.id, assetID: nil, root: root,
                                                       registry: registry, projectVideos: selected)
            // Clips someone asks for by hand go ahead of the automatic queue.
            if q["front"] == "1" { try registry.previews.moveToFront(project: project.id, assetIDs: selected.map(\.id)) }
            let pending = try registry.previews.pendingCount(project: project.id, assetIDs: selected.map(\.id))
            return json(["queued": queued, "alreadyQueued": max(0, pending - queued)])
        case "remove-clips":
            let removal = try registry.removeClips(try selectedClips(q, project: project, registry: registry).map(\.id),
                                                   from: project.id, by: grant.name)
            return json(["removed": removal.removed.count, "locked": removal.locked.count])
        case "remove-bin":
            guard let bin = q["bin"], !bin.isEmpty else { throw ProjectError.invalid }
            let removal = try registry.removeBin(bin, from: project.id, by: grant.name)
            return json(["removed": removal.removed, "locked": removal.locked, "folder": removal.folder ? 1 : 0])
        case "lock-clips":
            guard let value = q["locked"], ["0","1"].contains(value) else { throw ProjectError.invalid }
            let ids = try selectedClips(q, project: project, registry: registry).map(\.id)
            return json(["changed": try registry.catalog(project.id).setLocked(ids, locked: value == "1", by: grant.name)])
        case "clip-paths":
            // Where the selected files sit on the host, for Show in Finder in the desktop app.
            guard let kind = q["kind"], ["source","proxy"].contains(kind), q["all"] == nil else { throw ProjectError.invalid }
            let projectCatalog = try registry.catalog(project.id)
            var paths: [String] = []
            for asset in try selectedClips(q, project: project, registry: registry).prefix(500) {
                if kind == "source" { paths.append(asset.sourcePath); continue }
                if let proxy = try projectCatalog.proxies(forAsset: asset.id)
                    .first(where: { $0.status == .ready && $0.mismatch == nil }) { paths.append(proxy.path) }
            }
            return json(["paths": paths])
        case "scan":
            try registry.startScan(project: project.id, sourceID: q["source"] ?? "")
        case "invite":
            let name = (q["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 120, let role = ProjectRole(rawValue: q["role"] ?? "") else { throw ProjectError.invalid }
            let host = owner.inviteHost?().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !host.isEmpty, let components = URLComponents(string: "https://" + host), components.host != nil,
                  components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
                  components.path.isEmpty, var link = components.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            else { return .error(409, "Set the studio public address in Remote Sharing before creating an invite.") }
            let (_, token) = try owner.grants.invite(name: name, projectID: project.id, projectRole: role)
            link.path = "/join"
            link.fragment = token
            return json(["link": link.url!.absoluteString])
        case "revoke":
            guard let member = try owner.grants.grant(id: q["member"] ?? ""), member.projectID == project.id else { throw ProjectError.missing }
            try owner.grants.revoke(id: member.id)
        default: return .error(404, "unknown project action")
        }
        return json(["saved": true])
    }
}
#endif

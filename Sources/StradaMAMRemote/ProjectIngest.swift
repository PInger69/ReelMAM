#if os(macOS)
import Foundation
import StradaMAMCore
import GRDB
import StradaMAMMedia

/// Tickets and worker sessions are restricted to one project and the lifetime of the originating login.
final class ProjectIngestService: @unchecked Sendable {
    struct Access {
        let project, grant: String
        let expiry: Date
    }
    private let lock = NSLock()
    private var tickets: [String: Access] = [:]
    private var sessions: [String: Access] = [:]
    let cache: URL
    private let requireVolume: Bool
    init(cache: URL? = nil) {
        self.cache = cache ?? URL(fileURLWithPath: "/Volumes/SAM_CACHE")
        self.requireVolume = cache == nil
    }
    func ready() -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .volumeURLKey]
        guard let values = try? cache.resourceValues(forKeys: keys), values.isDirectory == true,
              !requireVolume || values.volume?.standardizedFileURL.path == cache.standardizedFileURL.path else { return false }
        return FileManager.default.isWritableFile(atPath: cache.path)
    }
    func createJobFolder(_ folder: URL) throws {
        var parent = cache
        guard folder.path.hasPrefix(parent.path + "/"), ready() else { throw CocoaError(.fileNoSuchFile) }
        for component in folder.path.dropFirst(parent.path.count + 1).split(separator:"/") {
            parent.appendPathComponent(String(component), isDirectory:true)
            do { try FileManager.default.createDirectory(at:parent, withIntermediateDirectories:false) }
            catch let error as CocoaError where error.code == .fileWriteFileExists { }
            let info = try parent.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
        }
    }
    func directory(_ project: String) -> URL {
        cache.appendingPathComponent("Ingest").appendingPathComponent(project)
    }
    func ticket(project: String, grant: String, now: Date = Date()) -> String {
        lock.withLock {
            tickets = tickets.filter { $0.value.expiry > now }
            let ticket = GrantStore.makeToken()
            tickets[GrantStore.hash(ticket)] = Access(project: project, grant: grant, expiry: now.addingTimeInterval(120))
            return ticket
        }
    }
    func connect(_ ticket: String, now: Date) -> (String, Access)? {
        lock.withLock {
            guard let parent = tickets.removeValue(forKey: GrantStore.hash(ticket)), parent.expiry > now else { return nil }
            sessions = sessions.filter { $0.value.expiry > now }
            let key = GrantStore.makeToken()
            let access = Access(project: parent.project, grant: parent.grant, expiry: now.addingTimeInterval(48*3600))
            sessions[GrantStore.hash(key)] = access
            return (key, access)
        }
    }
    func access(_ key: String, now: Date) -> Access? {
        lock.withLock {
            guard let access = sessions[GrantStore.hash(key)], access.expiry > now else { return nil }
            return access
        }
    }
    // Jobs are keyed by the project, sender and content revision. A worker can resume after a host restart.
    // Only server-generated hashes become filesystem components.
    func job(_ clip: ProjectIngestClip, access: Access, owner: String) -> String {
        let identity = [owner, access.project, clip.workstation.uuidString, clip.asset.sourcePath,
                        clip.asset.fingerprint ?? "", clip.proxySHA256 ?? "metadata"].joined(separator: "\u{0}")
        return GrantStore.hash(identity)
    }
    func receipt(_ clip: ProjectIngestClip) -> String {
        "clip-" + GrantStore.hash([clip.workstation.uuidString, clip.asset.sourcePath, clip.asset.fingerprint ?? ""].joined(separator:"\u{0}")) + ".json"
    }
    private var busy: Set<String> = []
    func exclusive(_ id: String, _ work: () throws -> HTTPResponse) rethrows -> HTTPResponse {
        guard lock.withLock({ busy.insert(id).inserted }) else { return .error(409,"Another request is writing this clip") }
        defer { _ = lock.withLock { busy.remove(id) } }
        return try work()
    }
}

extension RemoteAPI {
    func ingestRequest(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        guard let projects, request.method == "POST", let key = request.bearerToken else { return .error(401,"Open Ingest from your project") }
        let action = String(request.path.dropFirst("/v1/ingest/".count))
        let exchange = action == "connect" ? ingest.connect(key, now: now) : nil
        guard let access = exchange?.1 ?? (action == "connect" ? nil : ingest.access(key, now: now)),
              let grant = try? grants.grant(id: access.grant), grant.isValid(at: now),
              let project = try? projects.project(access.project) else { return .error(403,"Reopen Ingest from the project") }
        if let accountID = grant.accountID {
            guard let accounts = accountService?.users, (try? accounts.user(accountID)) != nil,
                  (try? accounts.role(userID: accountID, projectID: project.id)) == "owner" else { return .error(403,"Project owner access required") }
        } else if requireAccountSignIn || accountService != nil || projectOwner == nil || grant.projectID != nil {
            return .error(403,"Sign into this project")
        }
        if let exchange { return json(["session":exchange.0, "project":project.id, "name":project.name]) }
        guard ingest.ready() else { return .error(503,"Mount the private SAM_CACHE workspace on the S.A.M. host") }
        if action == "status" { return json(["ready":true]) }
        let owner = grant.accountID ?? "studio-owner"
        do {
            let root = ingest.directory(project.id)
            let ownerRoot = root.appendingPathComponent(GrantStore.hash(owner))
            if action == "begin" || action == "lookup" {
                let clip = try JSONDecoder().decode(ProjectIngestClip.self, from: request.body)
                guard Self.validManifest(clip) else { return .error(400,"Invalid clip metadata") }
                if action == "lookup" {
                    let receipt = ownerRoot.appendingPathComponent(ingest.receipt(clip))
                    if let record = try? Data(contentsOf: receipt),
                       let entry = try? JSONDecoder().decode([String:String].self, from:record), let id = entry["asset"],
                       let catalog = try? projects.catalog(project.id), let saved = try catalog.asset(id:id),
                       saved.fingerprint == clip.asset.fingerprint,
                       try clip.asset.mediaKind != .video || !clip.asset.decodePath.canRender || catalog.proxies(forAsset:id).contains(where:{
                           $0.status == .ready && $0.mismatch == nil && FileManager.default.isReadableFile(atPath:$0.path)
                       }) { return json(["asset":id]) }
                    let asset = try projectAsset(clip, project:project, registry:projects, catalog:projects.catalog(project.id))
                    return json(["renderID":asset.id])
                }
                let job = ingest.job(clip, access: access, owner: owner)
                return try ingest.exclusive(ownerRoot.path + job) {
                    let folder = ownerRoot.appendingPathComponent(job)
                    try ingest.createJobFolder(folder)
                    let manifest = folder.appendingPathComponent("source.json")
                    if !FileManager.default.fileExists(atPath: manifest.path) { try request.body.write(to: manifest, options: .atomic) }
                    let final = folder.appendingPathComponent(clip.proxyFilename)
                    let bytes = FileManager.default.fileExists(atPath: final.path) ? Self.ingestSize(final) : Self.ingestSize(folder.appendingPathComponent("preview.partial"))
                    return json(["job":job, "offset":String(bytes)])
                }
            }
            guard let job = request.headers["x-ingest-job"], Self.hexDigest(job) else { return .error(400,"Invalid ingest job") }
            let folder = ownerRoot.appendingPathComponent(job)
            let manifest = folder.appendingPathComponent("source.json")
            let clip = try JSONDecoder().decode(ProjectIngestClip.self, from: Data(contentsOf: manifest))
            guard ingest.job(clip, access: access, owner: owner) == job else { return .error(403,"Ingest job unavailable") }
            return try ingest.exclusive(ownerRoot.path + job) {
                let partial = folder.appendingPathComponent("preview.partial")
                let final = folder.appendingPathComponent(clip.proxyFilename)
                if action == "chunk" {
                    return try appendChunk(request, to:partial, expectedSize:clip.proxyBytes)
                }
                guard action == "finish" else { return .error(404,"Unknown ingest action") }
                if clip.proxyBytes > 0, let failure = try verifyIngestProxy(clip, partial:partial, final:final) { return failure }
                let catalog = try projects.catalog(project.id)
                var asset = try projectAsset(clip, project: project, registry: projects, catalog: catalog)
                guard asset.id == clip.asset.id else { return .error(409,"The project clip changed. Retry ingest.") }
                asset.rating = 0
                asset.notes = ""
                asset.importedAt = Date()
                let saved = try catalog.save(asset, preservingReview:true, requiringID:asset.id)
                if clip.proxyBytes > 0 {
                    let proxy = ProxyRecord(id: job, assetID: saved.id, path: final.path, preset: .remoteHEVC, status: .ready)
                    guard try catalog.publish(proxy, for: saved) else { return .error(409,"The source changed during ingest") }
                    projects.queueTranscriptionForPublishedProxy(projectID: project.id, assetID: saved.id, catalog: catalog)
                    let roots = project.proxyRoots(ingest: ingest, fallback: proxyRoots).map(Self.canonical)
                    projects.makeIngestPoster(for:saved, roots:roots, catalog:catalog)
                }
                try JSONEncoder().encode(["asset":saved.id]).write(to:ownerRoot.appendingPathComponent(ingest.receipt(clip)), options:.atomic)
                try audit.append(AuditEvent(kind: .admin, grantID: grant.id, editor: grant.name, method: "POST", path: "ingest/finish", detail: project.id + "/" + saved.id))
                return json(["asset":saved.id])
            }
        } catch is DecodingError { return .error(400,"Invalid clip manifest") }
        catch { return .error(409,"Could not complete ingest. Check the private workspace and retry.") }
    }
    private static func validManifest(_ clip: ProjectIngestClip) -> Bool {
        let a = clip.asset
        guard a.sourcePath.hasPrefix("/"), a.sourcePath.rangeOfCharacter(from:.controlCharacters) == nil, a.sourcePath.utf8.count < 4096,
              !a.sourcePath.split(separator:"/").contains(where:{ $0 == "." || $0 == ".." }),
              a.fileName == (a.sourcePath as NSString).lastPathComponent, !a.fileName.isEmpty,
              a.fileSize > 0, let fingerprint = a.fingerprint, SourceFingerprint.size(of: fingerprint) == a.fileSize,
              a.frameRateDen > 0, a.frameRateNum > 0, a.frameRateNum <= 1_000_000, a.frameRateDen <= 1_000_000,
              (0...32000).contains(a.width), (0...32000).contains(a.height),
              (0...10_000_000_000).contains(a.durationFrames), (-10_000_000_000...10_000_000_000).contains(a.startTimecodeFrames), (0...256).contains(a.audioChannels),
              a.pixelAspectNum > 0, a.pixelAspectNum <= 65535, a.pixelAspectDen > 0, a.pixelAspectDen <= 65535,
              a.bookmark == nil, clip.proxyBytes >= 0,
              clip.proxyBytes == 0 ? clip.proxySHA256 == nil : Self.hexDigest(clip.proxySHA256)
        else { return false }
        return true
    }

    private func appendChunk(_ request: HTTPRequest, to partial: URL, expectedSize: Int64) throws -> HTTPResponse {
        guard let raw = request.headers["x-ingest-offset"], let offset = Int64(raw),
              offset == Self.ingestSize(partial), !request.body.isEmpty,
              request.body.count <= HTTPRequestParser.ingestChunkBytes,
              offset <= expectedSize - Int64(request.body.count) else { return .error(409,"Reopen this upload at its saved offset") }
        if offset == 0 && !FileManager.default.fileExists(atPath: partial.path) {
            try Data().write(to: partial, options: .withoutOverwriting)
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: request.body)
        return json(["offset":offset + Int64(request.body.count)])
    }

    private func verifyIngestProxy(_ clip: ProjectIngestClip, partial: URL, final: URL) throws -> HTTPResponse? {
        let existing = FileManager.default.fileExists(atPath: final.path)
        let file = existing ? final : partial
        guard Self.ingestSize(file) == clip.proxyBytes else { return .error(409,"The proxy upload is incomplete") }
        guard try ProjectIngestClip.checksum(file) == clip.proxySHA256 else {
            if !existing { try FileManager.default.removeItem(at: partial) }
            return .error(422,"Proxy read-back checksum failed. Retry the upload.")
        }
        if let tools = FFmpegTools.locate() {
            let probe = try tools.probeIngestProxy(path:file.path)
            guard let proxy = probe.asset(path:file.path), probe.embeddedAssetID == clip.asset.id,
                  ProxyVerifier.mismatch(source:clip.asset, proxy:proxy) == nil else {
                return .error(422,"The received proxy does not match the source clip metadata")
            }
        }
        if !existing { try FileManager.default.moveItem(at: partial, to: final) }
        return nil
    }

    private func projectAsset(_ clip: ProjectIngestClip, project: StudioProject, registry projects: StudioProjects,
                              catalog: Catalog) throws -> Asset {
        var asset = clip.asset
        // A workstation path is recall metadata. It cannot authorize reads on the host.
        let sources = try projects.sources(project.id)
        let sourceURL = URL(fileURLWithPath: asset.sourcePath).standardizedFileURL.resolvingSymlinksInPath()
        let registered = sources.contains { source in
            let folder = URL(fileURLWithPath:source.path).standardizedFileURL
            return folder.path == folder.resolvingSymlinksInPath().path && sourceURL.path.hasPrefix(folder.path + "/")
        }
        let verifiedLibrary = ["/Volumes/XR","/Volumes/XRTERRA-NAS"].contains {
            sourceURL.path.hasPrefix($0 + "/SAM Originals/" + project.id + "/")
        }
        if (registered || verifiedLibrary), SourceFingerprint.compute(path: sourceURL.path) == asset.fingerprint {
            asset = asset.relocated(to: sourceURL.path)
        } else { asset = asset.relocated(to: "sam-workstation://" + clip.workstation.uuidString + asset.sourcePath) }
        let path = asset.sourcePath
        if let existing = try catalog.db.read({ try Asset.filter(Column("sourcePath") == path).fetchOne($0) }) {
            asset.id = existing.id
        } else if let fp = asset.fingerprint, let existing = try catalog.assets(withFingerprint:fp).first(where:{
            !FileManager.default.fileExists(atPath:$0.sourcePath)
        }) {
            asset.id = existing.id
        } else {
            let hash = Array(GrantStore.hash(project.id + "\u{0}" + path).prefix(32))
            asset.id = [0..<8,8..<12,12..<16,16..<20,20..<32].map { String(hash[$0]) }.joined(separator:"-").uppercased()
        }
        return asset
    }
    private static func ingestSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath:url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }
    private static func hexDigest(_ value: String?) -> Bool {
        guard let value, value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
#endif

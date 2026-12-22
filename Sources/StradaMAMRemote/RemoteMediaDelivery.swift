// Apple platforms only: this code is built on CryptoKit, Network and Security.
#if canImport(CryptoKit) && canImport(Network)
import Foundation
import Darwin
import GRDB
import StradaMAMCore
import StradaMAMMedia

extension RemoteAPI {
    // MARK: Proxies

    /// Smaller, more streamable presets first. The remote preset leads this list.
    static func rank(_ preset: ProxyPreset) -> Int {
        switch preset {
        case .remoteHEVC: return 0
        case .h264_720: return 1
        case .h264_1080: return 2
        case .proResProxyHalf: return 3
        case .proResProxy1080: return 4
        }
    }

    static func preferredProxy(_ lhs: ProxyRecord, _ rhs: ProxyRecord) -> Bool {
        let left = rank(lhs.preset), right = rank(rhs.preset)
        if left != right { return left < right }
        let suffix = "-" + ResolvePreviewEncoder.editorialColorProfile
        let leftManaged = URL(fileURLWithPath: lhs.path).pathComponents.contains { $0.hasSuffix(suffix) }
        let rightManaged = URL(fileURLWithPath: rhs.path).pathComponents.contains { $0.hasSuffix(suffix) }
        if leftManaged != rightManaged { return leftManaged }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.id < rhs.id
    }

    struct ServablePath {
        var path: String
        var size: UInt64
        var modified: UInt64
        var inode: UInt64
        var posterRevision: String { "\(size)-\(modified)-\(inode)" }
    }

    /// The file behind a proxy record, only if it is safe to hand out.
    func servable(_ proxy: ProxyRecord) -> ServablePath? {
        Self.servable(proxy, in: catalog, roots: proxyRoots)
    }

    static func servable(_ proxy: ProxyRecord, in catalog: Catalog, roots: [String]) -> ServablePath? {
        guard proxy.status == .ready, proxy.mismatch == nil else { return nil }
        let resolved = URL(fileURLWithPath: proxy.path).resolvingSymlinksInPath().path
        guard roots.contains(where: { resolved.hasPrefix($0) }) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? UInt64 else { return nil }
        // Belt and braces: never a file the catalogue knows as a camera original.
        let isOriginal = (try? catalog.db.read {
            try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM asset WHERE sourcePath IN (?, ?))",
                              arguments: [proxy.path, resolved])
        }) ?? true
        guard !isOriginal, (try? catalog.hasConflictingProxyPath(proxy.path, assetID: proxy.assetID)) == false else { return nil }
        let modified = ((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).bitPattern
        return ServablePath(path: resolved, size: size, modified: modified, inode: attributes[.systemFileNumber] as? UInt64 ?? 0)
    }

    func etag(_ proxy: ProxyRecord, _ file: ServablePath) -> String { Self.etag(proxy, file) }

    static func etag(_ proxy: ProxyRecord, _ file: ServablePath) -> String {
        "\"\(proxy.id)-\(file.size)-\(file.modified)-\(file.inode)\""
    }

    func serveProxy(id: String, request: HTTPRequest, grant: EditorGrant, forReview: Bool = false) throws -> HTTPResponse {
        let pair = try catalog.db.read { db -> (ProxyRecord, Asset)? in
            guard let record = try ProxyRecord.fetchOne(db, key: id),
                  let asset = try Asset.fetchOne(db, key: record.assetID) else { return nil }
            return (record, asset)
        }
        guard let (record, asset) = pair, let clean = servable(record) else { return .error(404, "not found") }
        var file = clean
        var tag = etag(record, clean)
        switch delivery {
        case .off:
            break
        case .required(let provider):
            // Attribute media access before preparing or serving any file.
            guard grant.initials != nil else {
                return .error(428, "choose your initials first (POST /v1/me/initials)")
            }
            switch forReview ? provider.reviewSource(for: record, asset: asset) : provider.state(for: record, asset: asset) {
            case .preparing:
                return HTTPResponse(status: 202, headers: [("Content-Type", "application/json"), ("Retry-After", "1")],
                                    body: .data(Data(#"{"status":"preparing"}"#.utf8)))
            case .failed:
                return .error(503, "could not prepare your copy", extra: [("Retry-After", "60")])
            case .ready(let path):
                // Direct delivery uses the catalogued file and its existing range/cache validator.
                if URL(fileURLWithPath: path).resolvingSymlinksInPath().path == clean.path { break }
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let size = attributes[.size] as? UInt64 else { return .error(503, "could not prepare your copy") }
                file = ServablePath(path: path, size: size,
                                    modified: ((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).bitPattern,
                                    inode: attributes[.systemFileNumber] as? UInt64 ?? 0)
                tag = "\"\(record.id)-delivery-\(size)-\(file.modified)-\(file.inode)\""
            }
        }
        let mime = record.fileName.lowercased().hasSuffix(".mp4") ? "video/mp4" : "video/quicktime"
        return mediaResponse(file: file, handle: nil, tag: tag, mime: mime, name: record.fileName, asset: asset, request: request)
    }

    var canPreviewOriginal: Bool { projectOwner != nil || activeProject?.shareOriginals == true }

    static func browserVideoType(_ asset: Asset) -> String? {
        let ext = URL(fileURLWithPath: asset.sourcePath).pathExtension.lowercased()
        if asset.mediaKind == .audio {
            switch ext {
            case "wav","wave","bwf": return "audio/wav"
            case "mp3","mp2": return "audio/mpeg"
            case "mov","mp4","m4a","m4b": return "audio/mp4"
            case "aac": return "audio/aac"
            case "flac": return "audio/flac"
            case "oga","ogg","opus": return "audio/ogg"
            case "webm": return "audio/webm"
            case "aif","aiff","aifc": return "audio/aiff"
            default: return nil
            }
        }
        // DNxHD/HR MOVs contain picture tracks WebKit may reject or play as audio only.
        if ["dnxhd","dnxhr","avdn","avdh"].contains(asset.videoCodec?.lowercased() ?? "") { return nil }
        switch ext {
        case "mp4","m4v": return "video/mp4"
        case "mov":
            return ["h264","avc1","hevc","hvc1","hev1","av01","av1","mpeg4"].contains(asset.videoCodec?.lowercased() ?? "") ? "video/mp4" : "video/quicktime"
        case "webm": return "video/webm"
        case "ogg","ogv": return "video/ogg"
        default: return nil
        }
    }

    func serveOriginal(id: String, daily: Bool, request: HTTPRequest, reviewInput: Bool = false) throws -> HTTPResponse {
        guard canPreviewOriginal, let selected = try catalog.asset(id: id),
              let asset = daily ? try matchedDaily(for: id) : selected, let mime = Self.browserVideoType(asset) ?? (reviewInput ? "application/octet-stream" : nil),
              try summaries(for: [selected]).first?.proxy == nil else { return .error(404, "original unavailable") }
        if let project = activeProject {
            guard let folders = try projects?.sources(project.id), folders.contains(where: {
                asset.sourcePath.hasPrefix($0.path == "/" ? "/" : $0.path + "/")
            }) else { return .error(404, "source outside project") }
        }
        // Open once and serve this descriptor. A replaced directory or symlink cannot redirect a range request.
        // Foundation presents these system-owned aliases even after resolving a file URL.
        let path = asset.sourcePath
        let physicalPath = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = open(physicalPath, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .error(404, "source offline") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size == asset.fileSize else { return .error(409, "source changed; rescan") }
        let modified = Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1e9
        if activeProject != nil, try projects?.scannedFileMatches(asset, modified: modified) != true {
            return .error(409, "source changed; rescan")
        }
        let file = ServablePath(path: asset.sourcePath, size: UInt64(metadata.st_size), modified: modified.bitPattern, inode: metadata.st_ino)
        let tag = "\"original-\(asset.id)-\(file.size)-\(file.modified)-\(file.inode)\""
        return mediaResponse(file: file, handle: handle, tag: tag, mime: mime, name: asset.fileName, asset: asset, request: request)
    }

    /// The camera original as a download, opened once and checked against its catalogue record.
    func serveSourceFile(_ asset: Asset, request: HTTPRequest) -> HTTPResponse {
        let path = asset.sourcePath
        let physicalPath = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = open(physicalPath, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .error(404, "Source offline") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size == asset.fileSize else { return .error(409, "Source changed; rescan") }
        let modified = Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1e9
        let file = ServablePath(path: path, size: UInt64(metadata.st_size), modified: modified.bitPattern, inode: metadata.st_ino)
        let tag = "\"source-\(asset.id)-\(file.size)-\(file.modified)-\(file.inode)\""
        return mediaResponse(file: file, handle: handle, tag: tag, mime: "application/octet-stream", name: asset.fileName,
                             asset: asset, request: request, disposition: "attachment")
    }

    func browserPlayback(id: String, request: HTTPRequest, grant: EditorGrant) throws -> HTTPResponse {
        guard let cache = projects?.browserPlayback, let asset = try catalog.asset(id: id), asset.mediaKind == .video
        else { return .error(404, "Video unavailable") }
        // Recheck authorization and source identity on every request, including cache hits.
        let read = HTTPRequest(method: "GET", path: request.path)
        let source: HTTPResponse
        switch request.query["input"] {
        case "proxy":
            guard let proxy = try summaries(for: [asset]).first?.proxy else { return .error(404, "Proxy unavailable") }
            source = try serveProxy(id: proxy.id, request: read, grant: grant,
                                    forReview: request.query["profile"] == "compact-v1")
        case "original", "daily":
            guard canPreviewOriginal else { return .error(404, "Playback unavailable") }
            if projectOwner == nil && grant.initials == nil { return .error(428, "Choose your initials first") }
            let daily = request.query["input"] == "daily"
            guard daily || !FormatIdentity.isResolveRenderedRAW(formatName: asset.formatName) else { return .error(409, "Prepare this RAW clip in Resolve.") }
            source = try serveOriginal(id: id, daily: daily, request: read, reviewInput: true)
        default: return .error(400, "Unknown playback source")
        }
        guard source.status == 200 else { return source }
        guard let validator = source.header("ETag") else { return .error(409, "Media identity unavailable") }
        let input: FileHandle
        switch source.body {
        case .openedFile(let handle, _, _): input = handle
        case .file(let path, _, let size):
            let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { return .error(404, "Proxy offline") }
            input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size == size else { return .error(409, "Proxy changed") }
        default: return .error(404, "Media unavailable")
        }
        let key = Self.reviewKey(project: activeProject?.id, asset: asset, validator: validator)
        let compact = request.query["profile"] == "compact-v1"
        guard request.query["profile"] == nil || (compact && ["proxy","original","daily"].contains(request.query["input"] ?? "")) else { return .error(400,"Unknown review profile") }
        let prepare = request.method == "POST"
        var master: MasterAudio.Track?
        if let wanted = request.query["master"] {
            guard compact, request.query["input"] == "proxy", let proxy = try reviewProxy(for: asset),
                  let match = try masterAudio(for: asset).first(where: { $0.audio.id == wanted }),
                  let track = try MasterAudio.track(match, clip: asset, proxyPath: proxy.path, catalog: catalog, roots: proxyRoots,
                                                      forMaking: prepare)
            else { return .error(404, "Master audio unavailable") }
            master = track
        }
        switch try cache.file(key: master.map { Self.masterKey(key, $0) } ?? key, input: input, prepare: prepare,
                              profile: compact ? .compactV1 : .standard, master: master, pictureKey: key) {
        case .preparing: return HTTPResponse(status: 202, headers: [("Retry-After","2"), ("Cache-Control","no-store")])
        case .failed(let message): return .error(503, message)
        case .ready(let handle, let size):
            if prepare { return json(["status":"ready"]) }
            var st = stat()
            guard fstat(handle.fileDescriptor, &st) == 0 else { return .error(404, "Preview unavailable") }
            let file = ServablePath(path: "", size: size, modified: 0, inode: st.st_ino)
            return mediaResponse(file: file, handle: handle, tag: "\"review-\(st.st_ino)-\(size)\"", mime: "video/mp4",
                                 name: compact ? "Compact review.mp4" : "Browser preview.mp4", asset: asset, request: request)
        }
    }

    static func reviewKey(project: String?, asset: Asset, validator: String) -> String {
        [project ?? "studio", asset.id, asset.editorSourceRevision ?? "", validator].joined(separator: "|")
    }

    static func masterKey(_ key: String, _ track: MasterAudio.Track) -> String { key + "|master-v1|" + track.revision }

    private func reviewProxy(for asset: Asset) throws -> ServablePath? {
        try catalog.proxies(forAsset: asset.id).sorted(by: Self.preferredProxy).lazy.compactMap { self.servable($0) }.first
    }

    /// The day's recordings for a camera A, B or C clip, from folders this project still includes.
    func masterAudio(for asset: Asset) throws -> [MasterAudio.Match] {
        guard let project = activeProject, let projects else { return [] }
        let matches = try MasterAudio.matches(for: asset, in: catalog)
        guard !matches.isEmpty else { return [] }
        let folders = try projects.sources(project.id).map { $0.path == "/" ? "/" : $0.path + "/" }
        return matches.filter { match in folders.contains { match.audio.sourcePath.hasPrefix($0) } }
    }

    /// Makes a clip's compact review before anyone asks for it, and returns when it is made.
    /// The key is the one the player's request produces, so the player finds the copy ready.
    static func prepareReviewAhead(for asset: Asset, project: String?, catalog: Catalog, roots: [String],
                                   delivery: ProxyDeliveryProvider, cache: BrowserPlayback,
                                   freeSpaceFloor: Int64? = nil) async throws -> Bool {
        // One at a time, and not while someone is waiting to watch.
        while !cache.isIdle { try await Task.sleep(for: .seconds(1)) }
        guard let (record, file) = try catalog.proxies(forAsset: asset.id).sorted(by: preferredProxy)
            .lazy.compactMap({ proxy in servable(proxy, in: catalog, roots: roots).map { (proxy, $0) } }).first
        else { return false }
        let key = reviewKey(project: project, asset: asset, validator: etag(record, file))
        // The clip's own copy comes first; the next sweep then puts the day's master audio under the same picture.
        var master: MasterAudio.Track?
        if !cache.wantsAhead(key: key, floor: freeSpaceFloor) {
            guard project != nil, cache.finishedAhead(key: key), let match = try MasterAudio.matches(for: asset, in: catalog).first,
                  let wanted = try MasterAudio.track(match, clip: asset, proxyPath: file.path, catalog: catalog, roots: roots, forMaking: false),
                  cache.wantsAhead(key: masterKey(key, wanted), floor: freeSpaceFloor),
                  let track = try MasterAudio.track(match, clip: asset, proxyPath: file.path, catalog: catalog, roots: roots) else { return false }
            master = track
        }
        let output = master.map { masterKey(key, $0) } ?? key
        // The proxy is verified exactly as it is before it is streamed.
        var state = delivery.reviewSource(for: record, asset: asset)
        while case .preparing = state {
            try await Task.sleep(for: .seconds(1))
            state = delivery.reviewSource(for: record, asset: asset)
        }
        guard case .ready(let path) = state, URL(fileURLWithPath: path).resolvingSymlinksInPath().path == file.path else { return false }
        let physical = file.path.hasPrefix("/var/") || file.path.hasPrefix("/tmp/") ? "/private" + file.path : file.path
        let fd = open(physical, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard case .preparing = try cache.file(key: output, input: input, prepare: true, profile: .compactV1, ahead: true,
                                                   master: master, pictureKey: key)
        else { return false }
        while cache.isPending(key: output) { try await Task.sleep(for: .seconds(1)) }
        return cache.finishedAhead(key: output)
    }

    private func mediaResponse(file: ServablePath, handle: FileHandle?, tag: String, mime: String,
                               name: String, asset: Asset, request: HTTPRequest, disposition: String = "inline") -> HTTPResponse {
        var headers: [(String, String)] = [
            ("Content-Type", mime), ("Accept-Ranges", "bytes"), ("ETag", tag),
            ("Cache-Control", "private, max-age=0"), ("X-Content-Type-Options", "nosniff"),
            ("Content-Disposition", disposition + "; filename=\"\(Self.safeName(name))\""),
            ("X-Strada-Asset", asset.id),
        ]
        if let revision = asset.editorSourceRevision { headers.append(("X-Strada-Source-Revision", revision)) }
        if request.headers["if-none-match"] == tag, request.headers["range"] == nil {
            return HTTPResponse(status: 304, headers: [("ETag", tag)])
        }
        // A resumed download whose file changed underneath it must start over, not splice.
        var range = ByteRange.parse(request.headers["range"], size: file.size)
        if let ifRange = request.headers["if-range"], ifRange != tag { range = .whole }
        func body(_ offset: UInt64, _ length: UInt64) -> HTTPBody {
            if request.method == "HEAD" { return .headOnly(length: length) }
            if let handle { return .openedFile(handle, offset: offset, length: length) }
            return .file(path: file.path, offset: offset, length: length)
        }
        switch range {
        case .unsatisfiable:
            return HTTPResponse(status: 416, headers: [("Content-Range", "bytes */\(file.size)")])
        case .partial(let start, let end):
            let length = end - start + 1
            headers.append(("Content-Range", "bytes \(start)-\(end)/\(file.size)"))
            return HTTPResponse(status: 206, headers: headers,
                                body: body(start, length))
        case .whole:
            return HTTPResponse(status: 200, headers: headers,
                                body: body(0, file.size))
        }
    }

    static func safeName(_ name: String) -> String {
        String(name.unicodeScalars.map { $0.value < 32 || $0 == "\"" || $0 == "\\" || $0.value > 126 ? "_" : Character($0) })
    }
}
#endif

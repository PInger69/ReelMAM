import Foundation
import GRDB
import StradaMAMCore
import StradaMAMMedia

struct PanelError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct LibrarySnapshot: Encodable {
    let catalogPath: String
    let clips: [PanelClip]
}

struct PanelClip: Encodable {
    let manifestClip: EditorProxyManifest.Clip
    let asset: Asset?
    let review: ClipReview?
    let proxyID: String?

    private enum Fields: String, CodingKey { case sourceRevision, startTimecode, review, proxyID }

    func encode(to encoder: Encoder) throws {
        // Keep the existing manifest fields at the top level for older panels.
        try manifestClip.encode(to: encoder)
        var fields = encoder.container(keyedBy: Fields.self)
        try fields.encodeIfPresent(asset?.editorSourceRevision, forKey: .sourceRevision)
        try fields.encodeIfPresent(asset?.startTimecode.description, forKey: .startTimecode)
        try fields.encode(review, forKey: .review)
        try fields.encodeIfPresent(proxyID, forKey: .proxyID)
    }
}

struct Original: Encodable {
    let path: String
    let assetID: String
    let sourceRevision: String?
    let startTimecode: String
    let startTimecodeFrames: Int
    let dropFrame: Bool
    let rateNumerator: Int
    let rateDenominator: Int
    let durationFrames: Int
    let audioChannels: Int
    let review: ClipReview?

    init(asset: Asset, review: ClipReview?) {
        path = asset.sourcePath
        assetID = asset.id
        sourceRevision = asset.editorSourceRevision
        startTimecode = asset.startTimecode.description
        startTimecodeFrames = asset.startTimecodeFrames
        dropFrame = asset.dropFrame
        rateNumerator = asset.frameRateNum
        rateDenominator = asset.frameRateDen
        durationFrames = asset.durationFrames
        audioChannels = asset.audioChannels
        self.review = review
    }
}

struct AssetReview: Encodable {
    struct Look: Encodable {
        let mode: ClipLook.Mode
        let conversion: LookConversion?
        let lutName: String?

        init(_ stored: ClipLook) {
            mode = stored.mode
            conversion = stored.conversion
            lutName = stored.lutPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        }
    }

    let review: ClipReview?
    let notes: String
    let rating: Int
    let markers: [Marker]
    let tags: [SceneTag]
    let frameRateNum: Int
    let frameRateDen: Int
    let durationFrames: Int
    let look: Look?

    init(db: Database, asset: Asset, review: ClipReview?) throws {
        self.review = review
        notes = asset.notes
        rating = asset.rating
        frameRateNum = asset.frameRateNum
        frameRateDen = asset.frameRateDen
        durationFrames = asset.durationFrames
        markers = try db.tableExists(Marker.databaseTableName)
            ? Marker.filter(Column("assetID") == asset.id).order(Column("inFrame"), Column("id")).fetchAll(db) : []
        let hasUserTags = try db.tableExists(SceneTag.databaseTableName)
            && db.columns(in: SceneTag.databaseTableName).contains(where: { $0.name == "userEdited" })
        tags = hasUserTags
            ? try SceneTag.filter(Column("assetID") == asset.id && Column("userEdited") == true)
                .order(Column("startSeconds"), Column("id")).fetchAll(db) : []
        look = try db.tableExists(ClipLook.databaseTableName)
            ? ClipLook.fetchOne(db, key: asset.id).map(Look.init) : nil
    }

    private enum CodingKeys: String, CodingKey {
        case review, notes, rating, markers, tags, frameRateNum, frameRateDen, durationFrames, look
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(review, forKey: .review)
        try fields.encode(notes, forKey: .notes)
        try fields.encode(rating, forKey: .rating)
        try fields.encode(markers, forKey: .markers)
        try fields.encode(tags, forKey: .tags)
        try fields.encode(frameRateNum, forKey: .frameRateNum)
        try fields.encode(frameRateDen, forKey: .frameRateDen)
        try fields.encode(durationFrames, forKey: .durationFrames)
        try fields.encodeIfPresent(look, forKey: .look)
    }
}

struct ProxyRevision: Encodable {
    let available: Bool
    var proxyID: String? = nil
    var proxyPath: String? = nil
}

struct ProxyKey: Hashable {
    let assetID: String
    let path: String
}

struct PanelMetadata {
    var reviews: [String: ClipReview] = [:]
    var proxyIDs: [ProxyKey: String] = [:]
}

func send<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try FileHandle.standardOutput.write(contentsOf: encoder.encode(value))
}

func panelMetadata(in catalog: Catalog, for ids: [String]) throws -> PanelMetadata {
    guard !ids.isEmpty else { return PanelMetadata() }
    return try catalog.db.read { db in
        var metadata = PanelMetadata()
        let hasReviewTable = try db.tableExists(ClipReview.databaseTableName)
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = ids[start..<min(start + 500, ids.count)]
            let parameters = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let arguments = StatementArguments(chunk)
            if hasReviewTable {
                let marks = try ClipReview.filter(sql: "assetID IN (\(parameters))", arguments: arguments).fetchAll(db)
                for mark in marks { metadata.reviews[mark.assetID] = mark }
            }
            let proxies = try Row.fetchAll(db, sql: """
                SELECT assetID, path, MIN(id) AS id
                FROM proxy WHERE assetID IN (\(parameters))
                GROUP BY assetID, path HAVING COUNT(*) = 1
                """, arguments: arguments)
            for proxy in proxies {
                let key = ProxyKey(assetID: proxy["assetID"], path: proxy["path"])
                metadata.proxyIDs[key] = proxy["id"]
            }
        }
        return metadata
    }
}

func matchingSource(in db: Database, given args: [String]) throws -> (Asset, ClipReview?) {
    guard args.count == 4, !args[3].isEmpty else {
        throw PanelError("Expected an asset ID and the imported source identity.")
    }
    guard let asset = try Asset.fetchOne(db, key: args[2]), let fingerprint = asset.fingerprint,
          fingerprint == args[3] || asset.editorSourceRevision == args[3] else {
        throw PanelError("The catalog has no matching original for this imported proxy.")
    }
    let review = try db.tableExists(ClipReview.databaseTableName) ? ClipReview.fetchOne(db, key: asset.id) : nil
    return (asset, review)
}

func run(_ args: [String]) throws {
    guard args.count >= 2 else { throw PanelError("Expected list or original, followed by the catalog path.") }
    let path: String
    if args[1].isEmpty {
        var options = IngestClient.Options()
        let defaults = UserDefaults(suiteName: AppNames.bundleIdentifier)
        if let folder = defaults?.string(forKey: "catalogLibraryFolder"), !folder.isEmpty { options.libraryFolder = folder }
        guard let locations = IngestClient.locations(for: options) else { throw PanelError("Choose a Strada catalog.") }
        path = locations.catalogPath
    } else { path = args[1] }
    let catalog = try Catalog(readOnlyAt: path)
    switch args[0] {
    case "list":
        let library = MediaLibrary(catalog: catalog, tools: nil, storageRoot: "", pipelines: [])
        let clips = library.editorClips(for: try catalog.allAssets())
        let manifest = EditorProxyManifest(clips: clips)
        let assets = Dictionary(uniqueKeysWithValues: clips.map { ($0.asset.id, $0.asset) })
        let metadata = try panelMetadata(in: catalog, for: manifest.clips.map(\.assetID))
        let rows = manifest.clips.map { clip in
            let key = ProxyKey(assetID: clip.assetID, path: clip.proxyPath)
            return PanelClip(manifestClip: clip, asset: assets[clip.assetID],
                             review: metadata.reviews[clip.assetID], proxyID: metadata.proxyIDs[key])
        }
        try send(LibrarySnapshot(catalogPath: path, clips: rows))
    case "sequences":
        guard args.count == 2 else { throw PanelError("Expected the catalog path.") }
        try send(PanelSequenceList(catalog: catalog))
    case "sequence":
        guard args.count == 3 else { throw PanelError("Expected a S.A.M. sequence ID.") }
        guard let sequence = try catalog.resolvedSequence(id: args[2]) else { throw SequenceError.noSuchSequence }
        try send(PanelSequence(sequence))
    case "fcpxml":
        // The workflow extension can send the same asset UID again after the original moves.
        let ids = Array(args.dropFirst(2))
        guard !ids.isEmpty else { throw PanelError("Select at least one Strada asset.") }
        let assets = try ids.map { id in
            guard let asset = try catalog.asset(id: id) else { throw PanelError("Unknown asset: " + id) }
            return asset
        }
        let library = MediaLibrary(catalog: catalog, tools: nil, storageRoot: "", pipelines: [])
        let clips = library.editorClips(for: assets)
        guard clips.count == ids.count, clips.allSatisfy({ $0.proxyPath != nil }) else {
            throw PanelError("Each selected video needs a verified editorial proxy.")
        }
        let document = EditorExport.document(for: clips, target: .finalCutPro, media: .sources)
        try FileHandle.standardOutput.write(contentsOf: Data(document.utf8))
    case "revision":
        guard (5...6).contains(args.count), !args[4].isEmpty,
              let asset = try catalog.asset(id: args[2]),
              asset.fingerprint == args[4] || asset.editorSourceRevision == args[4] else {
            throw PanelError("The original changed. Refresh the catalog.")
        }
        let expectedID = args.count == 6 ? args[5] : nil
        let records = try catalog.proxies(forAsset: asset.id)
        let record = records.first { proxy in
            let pathMatches = proxy.path == args[3] || (args[3].isEmpty && expectedID != nil)
            return pathMatches && proxy.status == .ready && proxy.mismatch == nil
                && (expectedID == nil || proxy.id == expectedID)
        }
        guard let record, try !catalog.hasConflictingProxyPath(record.path, assetID: asset.id),
              FileManager.default.isReadableFile(atPath: record.path) else {
            try send(ProxyRevision(available: false))
            return
        }
        // Older catalogs could reuse a path. They can still import it by path, but it cannot prove an exact ID.
        let unambiguous = records.filter { $0.path == record.path }.count == 1
        try send(ProxyRevision(available: expectedID == nil || unambiguous,
                               proxyID: unambiguous ? record.id : nil, proxyPath: record.path))
    case "review":
        let review = try catalog.db.read { db in
            let (asset, review) = try matchingSource(in: db, given: args)
            return try AssetReview(db: db, asset: asset, review: review)
        }
        try send(review)
    case "original":
        let (asset, review) = try catalog.db.read { try matchingSource(in: $0, given: args) }
        guard let fingerprint = asset.fingerprint else { throw PanelError("Missing original fingerprint.") }
        guard SourceFingerprint.compute(path: asset.sourcePath) == fingerprint else {
            throw PanelError("Original offline or changed. Locate the original in Strada MAM and retry.")
        }
        try send(Original(asset: asset, review: review))
    default: throw PanelError("Unknown editor operation.")
    }
}

do { try run(Array(CommandLine.arguments.dropFirst())) }
catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}

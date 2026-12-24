// Apple platforms only: this code is built on CryptoKit, Network and Security.
#if canImport(CryptoKit) && canImport(Network)
import Foundation
import Darwin
import GRDB
import StradaMAMCore

extension RemoteAPI {
    // MARK: Catalogue

    func bins() throws -> HTTPResponse {
        let counts = try catalog.binCounts()
        return json(try catalog.bins().map {
            RemoteBin(id: $0.id, name: $0.name, parentID: $0.parentID, castPeople: $0.castPeople, isSmart: $0.isSmart,
                      count: counts[$0.id] ?? 0, isFolder: $0.isFolder,
                      location: $0.folderPath.map { path in
                          let parents = ((path as NSString).deletingLastPathComponent as NSString).pathComponents.filter { $0 != "/" }
                          return parents.suffix(2).joined(separator: "/")
                      })
        })
    }

    private struct CastChoice: Encodable { var id, name: String }
    private struct CastChoices: Encodable {
        var people: [CastChoice]
        var catalogued, completed: Int
    }

    func castBinRoute(_ path: [String], _ request: HTTPRequest) throws -> HTTPResponse {
        let q = request.query
        switch path {
        case ["options"]:
            return try catalog.db.read { db in
                let people = try Row.fetchAll(db, sql: """
                    SELECT id,name FROM person WHERE LENGTH(TRIM(name))>0 ORDER BY name COLLATE NOCASE,id
                    """).map { CastChoice(id: $0["id"], name: $0["name"]) }
                let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM faceScan WHERE complete=1") ?? 0
                return json(CastChoices(people: people, catalogued: try Asset.fetchCount(db), completed: count))
            }
        case ["poster"]:
            if let id = q["asset"], let jpeg = try browserPoster(for: id) {
                return HTTPResponse(status: 200, headers: [("Content-Type","image/jpeg"),("Cache-Control","private, no-cache")], body: .data(jpeg))
            }
            guard let asset = q["asset"], let row = try catalog.db.read({ db in
                try Row.fetchOne(db, sql: "SELECT proxyID,revision FROM faceScan WHERE assetID=? AND poster IS NOT NULL", arguments: [asset])
            }), let proxy = try catalog.db.read({ try ProxyRecord.fetchOne($0,key: row["proxyID"] as String) }),
            let item = try IndexedProxy.resolve(proxy,in:catalog,roots:proxyRoots), item.revision == (row["revision"] as String),
            let bytes = try catalog.db.read({ try Data.fetchOne($0,sql:"SELECT poster FROM faceScan WHERE assetID=? AND revision=?",arguments:[asset,item.revision]) })
            else { return .error(404,"thumbnail unavailable") }
            return HTTPResponse(status:200,headers:[("Content-Type","image/jpeg"),("Cache-Control","private, no-store")],
                body: request.method == "HEAD" ? .headOnly(length: UInt64(bytes.count)) : .data(bytes))
        case ["speaker"]:
            guard studioCast != nil, request.method == "POST" else { return .error(403, "studio editing required") }
            guard let asset = q["asset"], let segment = q["segment"], let previous = q["previous"], let person = q["person"] else {
                return .error(400,"choose a transcript line and a speaker")
            }
            let saved = try catalog.db.write { db in
                if !person.isEmpty, try Person.filter(Column("id") == person && Column("name") != nil).fetchCount(db) != 1 { return false }
                try db.execute(sql: """
                    UPDATE transcriptSegment SET speakerPersonID=NULLIF(?,''), speaker=NULL WHERE id=? AND assetID=?
                    AND COALESCE(speakerPersonID,'')=? AND (speakerPersonID IS NOT NULL OR COALESCE(speaker,'')=?)
                    """, arguments:[person,segment,asset,previous,q["previousLabel"] ?? ""])
                return db.changesCount == 1
            }
            return saved ? json(["saved":true]) : .error(409, "The transcript or speaker changed. Reopen the clip.")
        case [], ["save"]:
            let ids = (q["people"] ?? "").split(separator:",").map(String.init)
            guard !ids.isEmpty, ids.count <= 32, ids.allSatisfy({ $0.count <= 100 }) else { return .error(400,"choose 1 to 32 people") }
            if path == ["save"] {
                guard studioCast != nil || activeRole == .editor || projectOwner != nil, request.method == "POST" else { return .error(403,"editor access required") }
                let name = (q["name"] ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
                guard !name.isEmpty, name.count <= 160, let bin = try catalog.saveCastBin(people:ids,name:name) else { return .error(400,"choose named cast and enter a bin name") }
                return json(["id":bin.id])
            }
            let spoken = (q["spoken"] ?? "").trimmingCharacters(in:.whitespacesAndNewlines), metadata = q["metadata"] ?? ""
            guard spoken.count <= 256, metadata.count <= 256 else { return .error(400,"use a shorter search") }
            return json(try catalog.castBinPage(people:ids, spoken:spoken, speakerID:q["speaker"].flatMap { $0.isEmpty ? nil : $0 },
                metadata:metadata, offset:max(0,Int(q["offset"] ?? "") ?? 0), limit:min(100,max(1,Int(q["limit"] ?? "") ?? 48)),
                review:q, inProject:activeProject != nil))
        default: return .error(404,"not found")
        }
    }

    func search(_ request: HTTPRequest) throws -> HTTPResponse {
        let limit = min(Int(request.query["limit"] ?? "") ?? 100, 500)
        let hits = try searchDialogue(request.query["q"] ?? "", limit: max(limit, 1)).hits
        return json(hits.prefix(max(limit, 1)).map { RemoteSearchHit(assetID: $0.assetID, kind: $0.kind.rawValue,
                                               timeSeconds: $0.timeSeconds, snippet: $0.snippet) })
    }

    func browserPoster(for id: String) throws -> Data? {
        try catalog.browserPoster(for: id, inProject: activeProject != nil)
    }

    func matchedDaily(for id: String) throws -> Asset? {
        guard activeProject != nil else { return nil }
        return try catalog.db.read { db in
            try Asset.fetchOne(db, sql: "SELECT d.* FROM matchedDaily m JOIN asset d ON d.id=m.dailyID WHERE m.rawID=?", arguments: [id])
        }
    }

    func assetDetail(id: String) throws -> HTTPResponse {
        guard let asset = try catalog.asset(id: id) else { return .error(404, "not found") }
        if let recovery = try catalog.recoveredClip(forPartialID: id),
           let complete = try catalog.asset(id: recovery.recoveredAssetID) {
            let summary = try summaries(for: [asset], catalogOnly: true)[0]
            return json(RemoteAssetDetail(asset: summary, markers: [], transcript: [], tags: [], binIDs: [],
                                          recoveredClip: RemoteRecoveredClip(id: complete.id, fileName: complete.fileName)))
        }
        let summary = try summaries(for: [asset])[0]
        let scan = studioCast?.status(id)
        let recorded = try studioCast.flatMap { _ in try catalog.db.read { db in
            try Row.fetchOne(db, sql: "SELECT complete,nextFrame FROM faceScan WHERE assetID=?", arguments: [id])
        } }
        let progress: String?
        if studioCast == nil { progress = nil }
        else if let recorded, recorded["complete"] as Bool { progress = "Completed the clip at about one sample every two seconds." }
        else if let recorded {
            let cursor: Int = recorded["nextFrame"]
            progress = "Sampled through " + asset.timecode(atFrame: cursor).description + " of " + asset.timecode(atFrame: asset.durationFrames).description + "."
        } else { progress = summary.proxy == nil ? "Waiting for a verified proxy." : (activeProject == nil ? "Waiting for the background scan." : "Ready to scan in Face Detection.") }
        let unavailable = activeProject != nil && summary.proxy == nil
            ? try catalog.proxies(forAsset: id).contains { $0.status == .ready && $0.mismatch == nil } : false
        let daily = summary.proxy == nil && canPreviewOriginal ? try matchedDaily(for: id) : nil
        let sourceOnline = activeProject.map { _ in FileManager.default.isReadableFile(atPath: asset.sourcePath) }
        let dialogue = try dialogue(for: asset)
        return json(RemoteAssetDetail(asset: summary,
                                      markers: try catalog.markers(forAsset: id),
                                      transcript: dialogue.lines,
                                      tags: try catalog.tags(forAsset: id),
                                      binIDs: try catalog.binIDs(containing: id).sorted(),
                                      cast: summary.proxy == nil ? [] : try castSightings(assetID: id, studio: studioCast != nil),
                                      canManageCast: studioCast != nil, scanningFaces: scan?.busy,
                                      sourceOnline: sourceOnline,
                                      lastKnownSourcePath: sourceOnline == false && projectOwner != nil ? asset.sourcePath : nil,
                                      registeredProxyUnavailable: unavailable, faceStatus: progress,
                                      dailyPreviewName: daily.flatMap { FileManager.default.isReadableFile(atPath: $0.sourcePath) ? $0.fileName : nil },
                                      originalPlaybackType: summary.proxy == nil && canPreviewOriginal ? Self.browserVideoType(asset) : nil,
                                      canPrepareBrowserPlayback: projects != nil && asset.mediaKind == .video &&
                                        (summary.proxy != nil || (canPreviewOriginal && (daily != nil || !FormatIdentity.isResolveRenderedRAW(formatName: asset.formatName)))),
                                      transcription: try transcriptionStatus(for: asset, dialogue: dialogue),
                                      masterAudio: summary.proxy == nil ? nil : try masterAudio(for: asset).map {
                                          RemoteMasterAudio(id: $0.audio.id, fileName: $0.audio.fileName, startsAt: max(0, $0.offset), covered: $0.covered)
                                      },
                                      clockCorrection: try catalog.clockCorrection(forAsset: id).map {
                                          RemoteClockCorrection(startTimecode: $0.startTimecode(of: asset).description, setBy: $0.setBy, seconds: $0.seconds)
                                      }, usesClock: MasterAudio.usesClock(asset)))
    }

    private static let readyProxy = "status = 'ready' AND mismatch IS NULL"
    private static let shotDate = "COALESCE(capturedAt, importedAt)"

    /// The clips a listing or manifest asks for: by search (`q`, best match first), by bin,
    /// by shoot day (`day=YYYY-MM-DD`, with `utcOffset` in minutes, default UTC) and
    /// `hasProxy=1` for clips an editor can actually pull.
    func matchingAssets(_ query: [String: String], offset: Int, limit: Int, hits: [SearchHit]? = nil) throws -> (total: Int, assets: [Asset]) {
        var clauses = ["id NOT IN (SELECT partialAssetID FROM activeRecoveredClip)"]
        var arguments: [DatabaseValueConvertible] = []
        if let day = query["day"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: (Int(query["utcOffset"] ?? "") ?? 0) * 60) ?? .gmt
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return (0, []) }
            clauses.append("\(Self.shotDate) >= ? AND \(Self.shotDate) < ?")
            arguments += [start, end]
        }
        if query["hasProxy"] == "1" {
            clauses.append("id IN (SELECT assetID FROM proxy WHERE \(Self.readyProxy))")
        }
        if let kind = query["mediaKind"], !kind.isEmpty {
            clauses.append("mediaKind = ?")
            arguments.append(kind)
        }
        for field in ClipReviewField.allCases {
            if let value = query[field.rawValue], !value.isEmpty {
                let filter = field.predicate(assetID: "id", value: value)
                clauses.append(filter.sql)
                arguments.append(filter.value)
            }
        }
        let condition = clauses.map { "(\($0))" }.joined(separator: " AND ")
        let order = "\(Self.shotDate), fileName, id"

        // Search and bin choose which clips; the SQL conditions then narrow them.
        var chosen: [String]?
        let hasSearch = query["q"].map { !$0.isEmpty } ?? false
        let recoveredIDs: [String: String] = try hasSearch || query["bin"] != nil ? catalog.db.read { db in
            try Row.fetchAll(db, sql: "SELECT partialAssetID,recoveredAssetID FROM activeRecoveredClip")
                .reduce(into: [:]) { $0[$1["partialAssetID"]] = $1["recoveredAssetID"] }
        } : [:]
        if let q = query["q"], !q.isEmpty {
            var seen = Set<String>()
            chosen = try (hits ?? searchDialogue(q, limit: 5000).hits).map { recoveredIDs[$0.assetID] ?? $0.assetID }
                .filter { seen.insert($0).inserted }
        }
        if let bin = query["bin"] {
            let members = try Set(catalog.assetIDs(inBin: bin, includingNested: query["direct"] != "1").map { recoveredIDs[$0] ?? $0 })
            chosen = chosen.map { $0.filter(members.contains) } ?? members.sorted()
        }

        return try catalog.db.read { db in
            guard let chosen else {
                let total = try Asset.filter(sql: condition, arguments: StatementArguments(arguments)).fetchCount(db)
                let page = try Asset.filter(sql: condition, arguments: StatementArguments(arguments))
                    .order(sql: order).limit(limit, offset: offset).fetchAll(db)
                return (total, page)
            }
            var found: [String: Asset] = [:]
            for chunk in stride(from: 0, to: chosen.count, by: 500).map({ Array(chosen[$0..<min($0 + 500, chosen.count)]) }) {
                let marks = chunk.map { _ in "?" }.joined(separator: ",")
                let rows = try Asset.filter(sql: "id IN (\(marks)) AND \(condition)",
                                            arguments: StatementArguments(chunk + arguments)).fetchAll(db)
                for row in rows { found[row.id] = row }
            }
            var ordered = chosen.compactMap { found[$0] }
            // Without a search, show a bin in shooting order; with one, keep best match first.
            if query["q"]?.isEmpty ?? true {
                ordered.sort { ($0.capturedAt ?? $0.importedAt, $0.fileName) < ($1.capturedAt ?? $1.importedAt, $1.fileName) }
            }
            let page = Array(ordered.dropFirst(offset).prefix(limit))
            return (ordered.count, page)
        }
    }

    func listAssets(_ request: HTTPRequest) throws -> HTTPResponse {
        let offset = max(Int(request.query["offset"] ?? "") ?? 0, 0)
        let limit = min(max(Int(request.query["limit"] ?? "") ?? 200, 1), maxPage)
        let search = try request.query["q"].flatMap { $0.isEmpty ? nil : try searchDialogue($0, limit: 5000) }
        let hits = search?.hits
        let (total, assets) = try matchingAssets(request.query, offset: offset, limit: limit, hits: hits)
        let visible = Set(assets.map(\.id))
        var matches: [String: RemoteSearchHit] = [:]
        for hit in hits ?? [] where visible.contains(hit.assetID) && hit.timeSeconds != nil {
            if matches[hit.assetID] == nil || (hit.kind == .person && matches[hit.assetID]?.kind != "person") {
                matches[hit.assetID] = RemoteSearchHit(assetID: hit.assetID, kind: hit.kind.rawValue, timeSeconds: hit.timeSeconds, snippet: hit.snippet)
            }
        }
        let catalogOnly = activeProject != nil && request.query["view"] == "catalog"
        return json(RemotePage(total: total, offset: offset, items: try summaries(for: assets, catalogOnly: catalogOnly), matches: hits == nil ? nil : matches, castName: search?.castName))
    }

    func manifest(_ request: HTTPRequest) throws -> HTTPResponse {
        var query = request.query
        query["hasProxy"] = "1"
        let (_, assets) = try matchingAssets(query, offset: 0, limit: maxManifest)
        let summaries = try summaries(for: assets)
        let items = summaries.compactMap { summary in
            summary.proxy.map { RemoteManifest.Item(assetID: summary.id, fileName: summary.fileName,
                                                    durationSeconds: summary.durationSeconds, proxy: $0) }
        }
        return json(RemoteManifest(totalBytes: items.reduce(0) { $0 + $1.proxy.bytes }, items: items))
    }

    func summaries(for assets: [Asset], catalogOnly: Bool = false) throws -> [RemoteAsset] {
        let ids = assets.map(\.id)
        var byAsset: [String: [ProxyRecord]] = [:]
        var reviews = [String: ClipReview]()
        var posters = [String: String]()
        let posterView = Catalog.browserPosterView(inProject: activeProject != nil)
        for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            try catalog.db.read { db in
                if activeProject != nil {
                    for review in try ClipReview.filter(sql: "assetID IN (\(marks))", arguments: StatementArguments(chunk)).fetchAll(db) {
                        reviews[review.assetID] = review
                    }
                }
                for row in try Row.fetchAll(db, sql: "SELECT assetID,version FROM \(posterView) WHERE assetID IN (\(marks))",
                                            arguments: StatementArguments(chunk)) {
                    posters[row["assetID"]] = row["version"]
                }
            }
            let records = try catalog.db.read {
                try ProxyRecord.filter(sql: "assetID IN (\(marks)) AND \(Self.readyProxy)",
                                       arguments: StatementArguments(chunk)).fetchAll($0)
            }
            for record in records { byAsset[record.assetID, default: []].append(record) }
        }
        let availability: [String: ProjectMediaStatus.Availability]?
        if let activeProject, let projects, let mediaStatusRoots {
            availability = projects.mediaStatus.snapshot(for: activeProject.id, roots: mediaStatusRoots,
                                                         registry: projects, readyProxies: catalogOnly ? byAsset : [:]).assets
        } else {
            availability = nil
        }
        let lockedIDs = try catalog.lockedAssetIDs(ids)
        return assets.map { asset in
            let records = byAsset[asset.id] ?? []
            let best = catalogOnly ? nil : records
                .sorted(by: Self.preferredProxy)
                .lazy.compactMap { record in self.servable(record).map { (record, $0) } }
                .first
            let info = best.map { record, file in
                RemoteProxyInfo(id: record.id, fileName: record.fileName, preset: record.preset.rawValue,
                                bytes: Int64(file.size), etag: etag(record, file),
                                megabitsPerSecond: asset.durationSeconds > 0
                                    ? Double(file.size) * 8 / asset.durationSeconds / 1_000_000 : nil)
            }
            let status = availability?[asset.id].flatMap { $0.matches(asset) ? $0 : nil }
            let proxyOnline: Bool?
            if catalogOnly {
                proxyOnline = records.isEmpty ? false : status?.proxyOnline(for: records)
            } else {
                proxyOnline = activeProject.map { _ in info != nil }
            }
            return RemoteAsset(id: asset.id, hasRegisteredProxy: catalogOnly ? !records.isEmpty : nil,
                               sourceOnline: status?.sourceOnline, proxyOnline: proxyOnline,
                               registeredProxyUnavailable: proxyOnline.map { !records.isEmpty && !$0 },
                               locked: lockedIDs.contains(asset.id) ? true : nil,
                               review: reviews[asset.id], hasPoster: posters[asset.id] != nil, posterRevision: posters[asset.id],
                               isImage: asset.isImage, mediaKind: asset.mediaKind, sourceRevision: asset.editorSourceRevision, fileName: asset.fileName, reelName: asset.reelName,
                               volumeName: asset.volumeName, formatName: asset.formatName,
                               width: asset.width, height: asset.height,
                               frameRateNum: asset.frameRateNum, frameRateDen: asset.frameRateDen,
                               durationFrames: asset.durationFrames, durationSeconds: asset.durationSeconds,
                               startTimecode: asset.startTimecode.description, startTimecodeFrames: asset.startTimecodeFrames,
                               dropFrame: asset.dropFrame,
                               audioChannels: asset.audioChannels, capturedAt: asset.capturedAt,
                               rating: asset.rating, notes: asset.notes, originalBytes: asset.fileSize, proxy: info)
        }
    }
}
#endif

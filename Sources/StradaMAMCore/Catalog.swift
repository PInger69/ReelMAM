import Foundation
import GRDB

/// A full-text search result pointing at a moment in a clip.
public struct SearchHit: Hashable, Sendable {
    public enum Kind: String, Sendable { case asset, transcript, tag, marker, person }
    public var assetID: String
    public var kind: Kind
    /// Seconds from the start of the clip, when the hit is time-based.
    public var timeSeconds: Double?
    public var snippet: String
}

/// The SQLite-backed media catalog. One file holds assets, proxies, markers and all AI metadata.
public final class Catalog: Sendable {
    /// A pool on disk, so reads (opening a folder, listing clips) run while a long write such as a
    /// folder removal or a scan is in progress, instead of waiting behind it. In-memory and
    /// read-only catalogues use a plain queue.
    public let db: any DatabaseWriter

    public init(path: String) throws {
        var configuration = Configuration()
        // A catalogue of a whole feature's footage is large and written to while it is read:
        // write-ahead logging keeps the interface responsive during imports and analysis.
        // The MAM app, the ingest app and the ingest client can all have one library open at
        // once: a writer waits for another to finish rather than failing with "database is locked".
        configuration.busyMode = .timeout(15)
        configuration.maximumReaderCount = 4
        configuration.prepareDatabase { db in
            if db.configuration.readonly {
                // Reader connections of the pool: the writer has set WAL; a smaller page cache each.
                try db.execute(sql: """
                    PRAGMA cache_size = -65536;
                    PRAGMA mmap_size = 1073741824;
                    PRAGMA temp_store = MEMORY;
                    """)
            } else {
                try db.execute(sql: """
                    PRAGMA journal_mode = WAL;
                    PRAGMA synchronous = NORMAL;
                    PRAGMA cache_size = -262144;
                    PRAGMA mmap_size = 1073741824;
                    PRAGMA temp_store = MEMORY;
                    """)
            }
        }
        #if os(Linux)
        db = try DatabaseQueue(path: path, configuration: configuration)
        #else
        db = try DatabasePool(path: path, configuration: configuration)
        #endif
        try Self.migrator.migrate(db)
    }

    /// Editor extensions read an existing library without creating or migrating it.
    public init(readOnlyAt path: String) throws {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        db = try DatabaseQueue(path: path, configuration: configuration)
    }

    /// Catalogued clips with this content fingerprint, wherever they are.
    public func assets(withFingerprint fingerprint: String) throws -> [Asset] {
        try db.read { db in try Asset.filter(Column("fingerprint") == fingerprint).fetchAll(db) }
    }

    private init(queue: DatabaseQueue) throws {
        db = queue
        try Self.migrator.migrate(db)
    }

    public static func inMemory() throws -> Catalog {
        try Catalog(queue: DatabaseQueue())
    }

    // MARK: Assets

    /// Keep one frame with the catalog so it can be browsed while the camera volume is offline.
    public func savePoster(_ jpeg: Data, for asset: Asset) throws {
        try db.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO clipPoster(assetID,revision,jpeg,version)
                SELECT id,COALESCE(fingerprint,'size:' || fileSize),?,lower(hex(randomblob(16))) FROM asset
                WHERE id=? AND fingerprint IS ? AND fileSize=?
                """, arguments: [jpeg, asset.id, asset.fingerprint, asset.fileSize])
        }
    }

    public func poster(for id: String) throws -> Data? {
        try db.read { db in
            try Data.fetchOne(db, sql: """
                SELECT p.jpeg FROM clipPoster p JOIN asset a ON a.id=p.assetID
                WHERE a.id=? AND p.revision=COALESCE(a.fingerprint,'size:' || a.fileSize)
                """, arguments: [id])
        }
    }

    public func hasPoster(for asset: Asset) throws -> Bool {
        try db.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM clipPoster WHERE assetID=? AND revision=?)",
                arguments: [asset.id, asset.fingerprint ?? "size:\(asset.fileSize)"]) == true
        }
    }

    /// Inserts or updates an asset. Re-importing the same path keeps the existing ID.
    @discardableResult
    public func save(_ asset: Asset, preservingReview: Bool = false, requiringID: String? = nil) throws -> Asset {
        try db.write { db in
            var asset = asset
            // The same path, or the same content at a new path, is the same clip: keep its
            // identity so proxies, markers and A.I. metadata stay attached.
            var existing = try Asset.filter(Column("sourcePath") == asset.sourcePath).fetchOne(db)
            if existing == nil, let fingerprint = asset.fingerprint {
                existing = try Asset.filter(Column("fingerprint") == fingerprint).fetchAll(db)
                    .first { !FileManager.default.fileExists(atPath: $0.sourcePath) }
            }
            if let required = requiringID {
                guard asset.id == required, existing == nil || existing?.id == required else { throw CocoaError(.fileWriteFileExists) }
                if existing == nil, try Asset.fetchOne(db,key:required) != nil { throw CocoaError(.fileWriteFileExists) }
            }
            if let existing, existing.id != asset.id || preservingReview {
                asset.id = existing.id
                asset.importedAt = existing.importedAt
                asset.rating = existing.rating
                asset.notes = existing.notes
            }
            if let existing, let oldFingerprint = existing.fingerprint, let fingerprint = asset.fingerprint,
               oldFingerprint != fingerprint {
                try db.execute(sql: "UPDATE proxy SET status = ?, mismatch = ? WHERE assetID = ?",
                               arguments: [ProxyStatus.failed.rawValue, "Original content changed", asset.id])
                try db.execute(sql: """
                    DELETE FROM transcriptSegment WHERE assetID=?
                    AND EXISTS(SELECT 1 FROM projectDialogueReceipt WHERE assetID=?)
                    """, arguments: [asset.id, asset.id])
                try db.execute(sql: "DELETE FROM projectDialogueReceipt WHERE assetID=?", arguments: [asset.id])
            }
            try asset.save(db)
            try Self.reindex(db, assetID: asset.id)
            return asset
        }
    }

    public func asset(id: String) throws -> Asset? {
        try db.read { try Asset.fetchOne($0, key: id) }
    }

    public func allAssets() throws -> [Asset] {
        try db.read { try Asset.order(Column("importedAt").desc, Column("fileName")).fetchAll($0) }
    }

    public func deleteAsset(id: String) throws {
        try db.write { db in
            _ = try Asset.deleteOne(db, key: id)
            try db.execute(sql: "DELETE FROM searchIndex WHERE assetID = ?", arguments: [id])
        }
    }

    // MARK: Proxies

    public func save(_ proxy: ProxyRecord) throws {
        try db.write { try proxy.save($0) }
    }

    /// A proxy render may finish after another process updated the original at the same path.
    public func publish(_ proxy: ProxyRecord, for original: Asset, poster: Data? = nil) throws -> Bool {
        let fileRevision = poster.flatMap { _ in Self.proxyPosterFileRevision(at: proxy.path) }
        return try db.write { db in
            guard let current = try Asset.fetchOne(db, key: original.id),
                  current.fingerprint == original.fingerprint,
                  current.fileSize == original.fileSize,
                  current.fingerprint != nil || current.sourcePath == original.sourcePath else { return false }
            try proxy.save(db)
            if let poster, let fileRevision {
                try Self.storeProxyPoster(db, poster, for: original, proxy: proxy, fileRevision: fileRevision)
            }
            return true
        }
    }

    public func assetIDsWithoutReadyProxy() throws -> Set<String> {
        try db.read {
            try String.fetchSet($0, sql: """
                SELECT id FROM asset WHERE id NOT IN (SELECT assetID FROM proxy WHERE status = ?)
                """, arguments: [ProxyStatus.ready.rawValue])
        }
    }

    public func hasConflictingProxyPath(_ path: String, assetID: String) throws -> Bool {
        try db.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM proxy WHERE path = ? AND assetID != ?)",
                              arguments: [path, assetID]) ?? false
        }
    }

    public func proxies(forAsset assetID: String) throws -> [ProxyRecord] {
        try db.read { try ProxyRecord.filter(Column("assetID") == assetID).order(Column("createdAt").desc).fetchAll($0) }
    }

    // MARK: Markers

    public func save(_ marker: Marker) throws {
        try db.write { db in
            try marker.save(db)
            try Self.reindex(db, assetID: marker.assetID)
        }
    }

    public func deleteMarker(_ marker: Marker) throws {
        try db.write { db in
            _ = try marker.delete(db)
            try Self.reindex(db, assetID: marker.assetID)
        }
    }

    public func markers(forAsset assetID: String) throws -> [Marker] {
        try db.read { try Marker.filter(Column("assetID") == assetID).order(Column("inFrame")).fetchAll($0) }
    }

    // MARK: AI metadata

    public func replaceTranscript(assetID: String, with segments: [TranscriptSegment]) throws {
        try db.write { db in try Self.replaceTranscript(db, assetID: assetID, with: segments) }
    }

    package static func replaceTranscript(_ db: Database, assetID: String, with segments: [TranscriptSegment]) throws {
        let old = try TranscriptSegment.filter(Column("assetID") == assetID && Column("speakerPersonID") != nil).fetchAll(db)
        let byStart = Dictionary(grouping: old, by: \.startSeconds)
        _ = try TranscriptSegment.filter(Column("assetID") == assetID).deleteAll(db)
        for var segment in segments {
            if segment.speakerPersonID == nil && segment.speaker == nil {
                let matches = byStart[segment.startSeconds]?.filter { $0.endSeconds == segment.endSeconds && $0.text == segment.text }
                if matches?.count == 1 { segment.speakerPersonID = matches?.first?.speakerPersonID }
            }
            try segment.insert(db)
        }
        try Self.reindex(db, assetID: assetID)
    }

    public func transcript(forAsset assetID: String) throws -> [TranscriptSegment] {
        try db.read {
            try TranscriptSegment.filter(Column("assetID") == assetID).order(Column("startSeconds")).fetchAll($0)
        }
    }

    public func replaceTags(assetID: String, kinds: [TagKind], with tags: [SceneTag]) throws {
        try db.write { db in
            // Tags a person added or corrected survive re-analysis.
            _ = try SceneTag.filter(Column("assetID") == assetID && kinds.map(\.rawValue).contains(Column("kind"))
                                    && Column("userEdited") == false)
                .deleteAll(db)
            for tag in tags { try tag.insert(db) }
            try Self.reindex(db, assetID: assetID)
        }
    }

    public func tags(forAsset assetID: String) throws -> [SceneTag] {
        try db.read { try SceneTag.filter(Column("assetID") == assetID).order(Column("startSeconds")).fetchAll($0) }
    }

    public func replaceFaces(assetID: String, with sightings: [FaceSighting]) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM faceScan WHERE assetID = ?", arguments: [assetID])
            _ = try FaceSighting.filter(Column("assetID") == assetID).deleteAll(db)
            for sighting in sightings { try sighting.insert(db) }
        }
    }

    public func faces(forAsset assetID: String) throws -> [FaceSighting] {
        try db.read { try FaceSighting.filter(Column("assetID") == assetID).order(Column("timeSeconds")).fetchAll($0) }
    }

    public func allFaces() throws -> [FaceSighting] {
        try db.read { try FaceSighting.fetchAll($0) }
    }

    /// A handful of already-grouped sightings for every person, enough to recognise them in a
    /// new clip without loading every face in the catalogue.
    public func faceReferences(perPerson limit: Int = 24) throws -> [FaceSighting] {
        try db.read { try Self.faceReferences($0, limit: limit) }
    }

    static func faceReferences(_ db: Database, limit: Int) throws -> [FaceSighting] {
        try FaceSighting.fetchAll(db, sql: faceReferenceQuery, arguments: [limit])
    }

    /// The ordering matches the faceReferenceOrder index, so only the chosen faces are read in full.
    static let faceReferenceQuery = """
        SELECT * FROM faceSighting WHERE id IN (
            SELECT id FROM (
                SELECT id, ROW_NUMBER() OVER (PARTITION BY personID ORDER BY takeSample, timeSeconds, id) AS n
                FROM (SELECT id, personID, timeSeconds,
                    ROW_NUMBER() OVER (PARTITION BY personID, assetID ORDER BY width*height DESC, timeSeconds, id) AS takeSample
                    FROM faceSighting WHERE personID IS NOT NULL)
            ) WHERE n <= ?
        )
        """

    public func people() throws -> [Person] {
        try db.read { try Person.order(Column("name")).fetchAll($0) }
    }

    /// Stores cluster assignments: each group of sighting IDs becomes (or joins) one person.
    public func assign(sightingIDs: [String], to person: Person) throws {
        try db.write { db in
            try person.save(db)
            _ = try FaceSighting.filter(sightingIDs.contains(Column("id")))
                .updateAll(db, Column("personID").set(to: person.id))
            let assetIDs = try String.fetchSet(db, FaceSighting.select(Column("assetID"))
                .filter(Column("personID") == person.id))
            for assetID in assetIDs { try Self.reindex(db, assetID: assetID) }
        }
    }

    public func rename(person: Person, to name: String, choice: FaceNameChoice = .ask) throws {
        try db.write { db in
            guard try Self.saveCastName(db, id: person.id, previous: person.name ?? "", name: name, choice: choice) != nil
            else { throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey: "The cast entry changed. Reopen it and try again."]) }
        }
    }

    // MARK: Library facets

    public func assetIDsWithReadyProxy() throws -> Set<String> {
        try db.read {
            try String.fetchSet($0, sql: "SELECT DISTINCT assetID FROM proxy WHERE status = ?",
                                arguments: [ProxyStatus.ready.rawValue])
        }
    }

    public func assetIDsWithTranscript() throws -> Set<String> {
        try db.read { try String.fetchSet($0, sql: "SELECT DISTINCT assetID FROM transcriptSegment") }
    }

    public func assetIDs(forPerson personID: String) throws -> Set<String> {
        try db.read {
            try String.fetchSet($0, sql: "SELECT DISTINCT assetID FROM faceSighting WHERE personID = ?",
                                arguments: [personID])
        }
    }

    // MARK: Search

    public func search(_ query: String, limit: Int = 200) throws -> [SearchHit] {
        try searchResults(query, limit: limit).hits
    }

    /// A saved cast name selects appearances. General text search still completes the final
    /// word in dialogue and metadata, and matches complete words within multi-part cast names.
    public func searchResults(_ query: String, limit: Int = 200) throws -> (castName: String?, hits: [SearchHit]) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, []) }
        return try db.read { db in
            let collation = DatabaseCollation.caseInsensitiveCompare.name
            if let name = try String.fetchOne(db, sql: "SELECT name FROM person WHERE name = ? COLLATE \(collation) ORDER BY id LIMIT 1",
                                              arguments: [trimmed]) {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT f.assetID, MIN(f.timeSeconds) AS time FROM faceSighting f JOIN person p ON p.id=f.personID
                    WHERE p.name = ? COLLATE \(collation) GROUP BY f.assetID ORDER BY f.assetID LIMIT ?
                    """, arguments: [name,limit])
                return (name, rows.map { SearchHit(assetID: $0["assetID"], kind: .person, timeSeconds: $0["time"], snippet: name) })
            }

            let tokens = trimmed.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { "\"" + String($0) + "\"" }
            guard !tokens.isEmpty else { return (nil, []) }
            let words = tokens.joined(separator: " ")
            let rows = try Row.fetchAll(db, sql: """
                SELECT assetID, kind, time, snippet(searchIndex, 3, '', '', '…', 16) AS snippet
                FROM searchIndex WHERE searchIndex MATCH ?
                  AND (kind != 'person' OR rowid IN (SELECT rowid FROM searchIndex WHERE searchIndex MATCH ? AND kind='person'))
                ORDER BY rank LIMIT ?
                """, arguments: [words + "*", words, limit])
            let hits: [SearchHit] = rows.compactMap { row in
                guard let kind = SearchHit.Kind(rawValue: row["kind"]) else { return nil }
                return SearchHit(assetID: row["assetID"], kind: kind, timeSeconds: row["time"], snippet: row["snippet"])
            }
            return (nil, hits)
        }
    }

    static func reindex(_ db: Database, assetID: String) throws {
        try db.execute(sql: "DELETE FROM searchIndex WHERE assetID = ?", arguments: [assetID])
        guard let asset = try Asset.fetchOne(db, key: assetID) else { return }
        func add(_ kind: SearchHit.Kind, _ time: Double?, _ text: String) throws {
            guard !text.isEmpty else { return }
            try db.execute(sql: "INSERT INTO searchIndex (assetID, kind, time, text) VALUES (?, ?, ?, ?)",
                           arguments: [assetID, kind.rawValue, time, text])
        }
        try add(.asset, nil, [asset.fileName, asset.reelName ?? "", asset.notes, asset.formatName,
                              asset.pictureFormatName, asset.resolutionClass, asset.mediaKind.rawValue].joined(separator: " "))
        for segment in try TranscriptSegment.filter(Column("assetID") == assetID).fetchAll(db) {
            try add(.transcript, segment.startSeconds, segment.text)
        }
        // S.A.M.'s own findings repeat through a long clip. One entry each keeps search limits for clips.
        let scanned = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM pictureTagScan WHERE assetID=?)", arguments: [assetID]) ?? false
        var indexed = Set<String>()
        for tag in try SceneTag.filter(Column("assetID") == assetID && Column("kind") != TagKind.shot.rawValue)
            .order(Column("startSeconds")).fetchAll(db) {
            if scanned, !tag.userEdited, !indexed.insert(tag.kind.rawValue + "\n" + tag.label).inserted { continue }
            try add(.tag, tag.startSeconds, tag.label)
        }
        for marker in try Marker.filter(Column("assetID") == assetID).fetchAll(db) {
            try add(.marker, asset.frameRate.seconds(forFrames: marker.inFrame), "\(marker.name) \(marker.note)")
        }
        try indexPeople(db, assetID: assetID)
    }

    static func indexPeople(_ db: Database, assetID: String) throws {
        try db.execute(sql: """
            INSERT INTO searchIndex (assetID, kind, time, text)
            SELECT f.assetID, 'person', MIN(f.timeSeconds), p.name FROM faceSighting f
            JOIN person p ON p.id = f.personID WHERE f.assetID = ? AND LENGTH(TRIM(p.name)) > 0 GROUP BY p.id
            """, arguments: [assetID])
    }
}

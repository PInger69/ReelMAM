#if os(macOS)
import Foundation
import GRDB
import StradaMAMAI
import StradaMAMCore

/// Only the authenticated studio browser gets a scanner. All face calculations stay on this Mac.
final class StudioCast: @unchecked Sendable {
    struct ScanStatus: Codable {
        var busy: Bool
        var message: String
    }

    private let lock = NSLock()
    private var active: String?
    private var last: [String: String] = [:]
    private let verify: VisualSearchService.ProxyCheck

    let identityWorker: StudioFaceIdentityWorker?
    private let projectScope: Bool

    init(verify: @escaping VisualSearchService.ProxyCheck, facePrints: StudioFaceIdentityWorker.Encode? = nil,
         projectScope: Bool = false) {
        self.verify = verify
        self.identityWorker = facePrints.map(StudioFaceIdentityWorker.init)
        self.projectScope = projectScope
    }

    func status(_ id: String) -> ScanStatus {
        lock.withLock {
            active == id ? ScanStatus(busy: true, message: "Finding faces…")
                         : ScanStatus(busy: false, message: last[id] ?? "")
        }
    }

    func projectScanner() -> StudioCast { StudioCast(verify: verify, facePrints: identityWorker?.encode, projectScope: true) }

    var scanning: Bool { lock.withLock { active != nil || projectPassRunning } }
    private var projectPassRunning = false

    /// One user-triggered job per project, shared by every window for that project.
    func startProject(catalog: Catalog, roots: [String]) -> Bool {
        let accepted = lock.withLock {
            guard !passRunning else { return false }
            passRunning = true
            projectPassRunning = true
            return true
        }
        guard accepted else { return false }
        Task.detached(priority: .utility) {
            defer { self.lock.withLock { self.projectPassRunning = false; self.passRunning = false } }
            do {
                while try await self.indexSlice(catalog: catalog, roots: roots) { try Task.checkCancellation() }
            } catch {
                self.lock.withLock { self.failures = max(1, self.failures) }
            }
        }
        return true
    }
    private var passRunning = false
    private var failures = 0
    private var verifiedRevision: String?
    private struct RecentCheck {
        let proxy: ProxyRecord
        let roots: [String]
        let date: Date
    }
    // Avoid repeated SMB stats for completed assets while the worker looks for new ingest.
    private var completedChecks: [String: RecentCheck] = [:]
    var retryCount: Int { lock.withLock { failures } }

    /// Shared by the host worker and earlier studio clients that request an immediate scan.
    @discardableResult func indexPending(catalog: Catalog, roots: [String]) async throws -> Bool {
        guard lock.withLock({ if passRunning { return false }; passRunning = true; return true }) else { return false }
        defer { lock.withLock { passRunning = false } }
        return try await indexSlice(catalog: catalog, roots: roots)
    }

    private func indexSlice(catalog: Catalog, roots: [String]) async throws -> Bool {
        defer { lookForLearnedPeople(catalog: catalog, roots: roots) }
        let records = try await catalog.db.read { db in
            try ProxyRecord.filter(sql: "status = 'ready' AND mismatch IS NULL")
                .order(sql: "createdAt DESC, id").fetchAll(db)
        }
        // Check new deliveries between slices of a long clip. Prefer the editorial proxy within each asset.
        let byAsset = Dictionary(grouping: records, by: \.assetID)
        var visited = Set<String>(), failed = 0
        for newest in records where visited.insert(newest.assetID).inserted {
            try Task.checkCancellation()
            var foundUsableProxy = false
            for proxy in (byAsset[newest.assetID] ?? []).sorted(by: { RemoteAPI.rank($0.preset) < RemoteAPI.rank($1.preset) }) {
                if let check = lock.withLock({ completedChecks[newest.assetID] }), check.proxy == proxy,
                   check.roots == roots, Date().timeIntervalSince(check.date) < 60 { foundUsableProxy = true; break }
                guard let item = try IndexedProxy.resolve(proxy, in: catalog, roots: roots) else { continue }
                foundUsableProxy = true
                do {
                    if try await scan(item, catalog: catalog, roots: roots) {
                        lock.withLock { failures = failed }
                        return true
                    }
                    lock.withLock { completedChecks[newest.assetID] = RecentCheck(proxy: proxy, roots: roots, date: Date()) }
                } catch is CancellationError { throw CancellationError() }
                catch { failed += 1 }
                break
            }
            if !foundUsableProxy { failed += 1 }
        }
        lock.withLock { failures = failed }
        return false
    }

    private func lookForLearnedPeople(catalog: Catalog, roots: [String]) {
        guard projectScope else { return }
        identityWorker?.startAutomatic(catalog: catalog) {
            try self.visibleScans(catalog: catalog, roots: roots).allowed
        }
    }

    func start(asset: Asset, proxy: ProxyRecord, catalog: Catalog, roots: [String]) -> Bool {
        guard lock.withLock({ if passRunning { return false }; passRunning = true; return true }) else { return false }
        Task.detached(priority: .utility) {
            defer { self.lock.withLock { self.passRunning = false } }
            if let item = try? IndexedProxy.resolve(proxy, in: catalog, roots: roots) {
                _ = try? await self.scan(item, catalog: catalog, roots: roots)
            }
            self.lookForLearnedPeople(catalog: catalog, roots: roots)
        }
        return true
    }

    private func scan(_ item: IndexedProxy, catalog: Catalog, roots: [String]) async throws -> Bool {
        let id = item.asset.id, revision = item.revision
        let cursor = try await catalog.db.read { db -> (next: Int, complete: Bool, hasPoster: Bool)? in
            try Row.fetchOne(db, sql: "SELECT nextFrame, complete, poster IS NOT NULL AS hasPoster FROM faceScan WHERE assetID = ? AND revision = ?", arguments: [id, revision]).map { ($0["nextFrame"], $0["complete"], $0["hasPoster"]) }
        }
        if let cursor, cursor.complete, cursor.hasPoster { return false }
        let first = cursor?.next ?? 0
        lock.withLock { active = id }
        defer { lock.withLock { active = nil } }
        do {
            if lock.withLock({ verifiedRevision }) != revision {
                try verify(item.proxy, item.asset)
                lock.withLock { verifiedRevision = revision }
            }
            if cursor == nil {
                try await catalog.db.write { db in
                    try db.execute(sql: """
                        INSERT INTO faceScan(assetID,proxyID,revision) VALUES (?,?,?)
                        ON CONFLICT(assetID) DO UPDATE SET proxyID=excluded.proxyID, revision=excluded.revision,
                        nextFrame=0, complete=0, poster=NULL WHERE faceScan.revision != excluded.revision
                        """, arguments: [id, item.proxy.id, revision])
                }
            }
            let url = URL(fileURLWithPath: item.file.path)
            if cursor?.hasPoster != true {
                let cached = try await catalog.db.read { db in
                    try Data.fetchOne(db, sql: """
                        SELECT thumbnail FROM visualSample s JOIN visualGeneration g USING(proxyID)
                        WHERE g.proxyID=? AND g.revision=? ORDER BY s.frame LIMIT 1
                        """, arguments: [item.proxy.id,revision])
                }
                var poster = cached
                if poster == nil { poster = try? await VisionAnalyzer.clipPoster(mediaURL: url) }
                if let poster {
                    try await catalog.db.write { db in
                        try db.execute(sql: "UPDATE faceScan SET poster=? WHERE assetID=? AND revision=?", arguments: [poster,id,revision])
                    }
                }
            }
            if let cursor, cursor.complete { return false }
            if first == 0 {
                let oldNames = try await catalog.db.read { db in
                    try FaceSighting.fetchAll(db, sql: """
                        SELECT f.* FROM faceSighting f JOIN person p ON p.id=f.personID
                        LEFT JOIN facePicture i ON i.sightingID=f.id
                        WHERE f.assetID=? AND i.sightingID IS NULL AND LENGTH(TRIM(p.name))>0 ORDER BY f.timeSeconds
                        """, arguments: [id])
                }
                try await VisionAnalyzer.restorePortraits(mediaURL: url, sightings: oldNames) { sight, jpeg in
                    try catalog.db.write { db in
                        try db.execute(sql: """
                            INSERT OR IGNORE INTO facePicture SELECT f.id, ?, ? FROM faceSighting f
                            JOIN faceScan g ON g.assetID=f.assetID WHERE f.id=? AND g.revision=?
                            """, arguments: [revision, jpeg, sight.id, revision])
                    }
                }
            }
            var committed = first
            try await VisionAnalyzer.scanPortraits(mediaURL: url, asset: item.asset, from: first, maxSamples: 32) { next, pictures in
                guard let proxy = try catalog.db.read({ try ProxyRecord.fetchOne($0, key: item.proxy.id) }),
                      try IndexedProxy.resolve(proxy, in: catalog, roots: roots)?.revision == revision,
                      try catalog.publishFaces(pictures, assetID: id, revision: revision, from: committed, to: next,
                                               complete: next == item.asset.durationFrames, reserveNamedPeople: self.projectScope) else { throw CocoaError(.fileReadUnknown) }
                committed = next
            }
            lock.withLock { last[id] = committed >= item.asset.durationFrames ? "Face scan complete." : "Finding faces…" }
            return true
        } catch {
            lock.withLock { last[id] = "Face scan will retry." }
            throw error
        }
    }

}

/// Browsers receive time offsets. Only the local review UI also needs the face rectangle.
/// The feature prints used for grouping have no wire representation.
public struct CastSighting: Codable, Sendable {
    public var personID: String
    public var name: String?
    public var seconds: Double
    public var box: [Double]?
}

extension RemoteAPI {
    func castSightings(assetID: String, studio: Bool) throws -> [CastSighting] {
        try catalog.db.read { db in
            let select = """
                SELECT * FROM (
                    SELECT p.id, p.name, f.timeSeconds, f.x, f.y, f.width, f.height,
                           ROW_NUMBER() OVER (PARTITION BY p.id ORDER BY f.timeSeconds, f.id) AS position
                    FROM faceSighting f JOIN person p ON p.id = f.personID
                    WHERE f.assetID = ? AND (? OR LENGTH(TRIM(p.name)) > 0)
                ) WHERE position = 1 ORDER BY timeSeconds, id
                """
            return try Row.fetchAll(db, sql: select, arguments: [assetID, studio]).map { r in
                CastSighting(personID: r["id"], name: r["name"], seconds: r["timeSeconds"],
                             box: studio ? [r["x"], r["y"], r["width"], r["height"]] : nil)
            }
        }
    }
}
#endif

#if os(macOS)
extension StudioCast {
    struct FaceCard: Codable {
        var person: String
        var asset: String
        var portrait: String
        var name: String?
        var clipCount: Int
    }
    struct PeoplePage: Codable {
        var unknownCount: Int
        var namedCount: Int
        var scanning: Bool
        var retryCount: Int
        var completedClips: Int
        var registeredClips: Int
        var automaticIndexing: Bool
        var people: [FaceCard]
    }

    // Scope both the gallery and each image request to the currently verified files on this listener.
    func visibleScans(catalog: Catalog, roots: [String], identityAsset: String? = nil) throws -> (allowed: String, completed: Int) {
        let scans = try catalog.db.read { db in
            let select = "SELECT proxyID, revision, complete FROM faceScan"
            guard let identityAsset else { return try Row.fetchAll(db, sql: select) }
            return try Row.fetchAll(db, sql: select + """
                 WHERE assetID=? OR assetID IN (
                   SELECT f.assetID FROM faceIdentityReference r JOIN faceSighting f ON f.id=r.sightingID AND f.personID=r.personID
                 )
                """, arguments: [identityAsset])
        }
        var revisions: [String] = []
        var completed = 0
        for row in scans {
            let id: String = row["proxyID"], revision: String = row["revision"]
            if let proxy = try catalog.db.read({ try ProxyRecord.fetchOne($0, key: id) }),
               try IndexedProxy.resolve(proxy, in: catalog, roots: roots)?.revision == revision {
                revisions.append(revision)
                if row["complete"] as Bool { completed += 1 }
            }
        }
        return (String(decoding: try JSONEncoder().encode(revisions.sorted()), as: UTF8.self), completed)
    }

    func people(catalog: Catalog, roots: [String], named: Bool, offset: Int, limit: Int,
                automaticIndexing: Bool = false) throws -> PeoplePage {
        let (allowed, completed) = try visibleScans(catalog: catalog, roots: roots)
        return try catalog.db.read { db in
            let from = """
                FROM faceSighting f JOIN person p ON p.id = f.personID
                JOIN faceScan g ON g.assetID = f.assetID JOIN facePicture i ON i.sightingID = f.id AND i.revision = g.revision
                WHERE g.revision IN (SELECT value FROM json_each(?))
                """
            let counts = try Row.fetchOne(db, sql: """
                SELECT COUNT(DISTINCT CASE WHEN COALESCE(p.name,'') = '' THEN p.id END) AS unknownCount,
                       COUNT(DISTINCT CASE WHEN COALESCE(p.name,'') != '' THEN p.id END) AS namedCount
                """ + " " + from, arguments: [allowed])!
            let rows = try Row.fetchAll(db, sql: """
                WITH visible AS (SELECT p.id AS person, p.name, f.assetID, f.id AS portrait,
                    ROW_NUMBER() OVER (PARTITION BY p.id ORDER BY f.width*f.height DESC, f.timeSeconds, f.id) AS n,
                    MIN(f.rowid) OVER (PARTITION BY p.id) AS firstSeen
                """ + " " + from + """
                 AND (COALESCE(p.name,'') != '') = ?),
                 totals AS (SELECT person, COUNT(DISTINCT assetID) AS clips FROM visible GROUP BY person)
                 SELECT visible.*, totals.clips FROM visible JOIN totals USING(person) WHERE n=1
                 ORDER BY name COLLATE NOCASE, firstSeen DESC, person LIMIT ? OFFSET ?
                """, arguments: [allowed, named, limit, offset])
            let registered = try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT assetID) FROM proxy WHERE status='ready' AND mismatch IS NULL") ?? 0
            return PeoplePage(unknownCount: counts["unknownCount"], namedCount: counts["namedCount"],
                              scanning: scanning, retryCount: retryCount, completedClips: completed, registeredClips: registered,
                              automaticIndexing: automaticIndexing,
                              people: rows.map { FaceCard(person: $0["person"], asset: $0["assetID"], portrait: $0["portrait"], name: $0["name"], clipCount: $0["clips"]) })
        }
    }

    func portrait(_ id: String, catalog: Catalog, roots: [String]) throws -> Data? {
        guard let row = try catalog.db.read({ db in
            try Row.fetchOne(db, sql: """
                SELECT g.revision, g.proxyID, i.jpeg FROM faceSighting f JOIN faceScan g USING(assetID)
                JOIN facePicture i ON i.sightingID = f.id AND i.revision = g.revision WHERE f.id = ?
                """, arguments: [id])
        }), let proxy = try catalog.db.read({ try ProxyRecord.fetchOne($0, key: row["proxyID"] as String) }),
        try IndexedProxy.resolve(proxy, in: catalog, roots: roots)?.revision == (row["revision"] as String) else { return nil }
        return row["jpeg"]
    }
}
#endif

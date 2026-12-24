#if os(macOS)
import Foundation
import GRDB
import StradaMAMAI
import StradaMAMCore

final class StudioFaceIdentityWorker: @unchecked Sendable {
    typealias Encode = ([ComfyEmbeddingClient.FaceInput]) throws -> [Data]
    struct Progress: Codable {
        let busy: Bool
        let error: String?
        let ready, skipped, pending: Int
    }
    let encode: Encode
    private static let queue = DispatchQueue(label: "com.stradaxr.face-recognition", qos: .utility)
    private let lock = NSLock()
    private var running = false
    private var failure: String?
    private var checkAfter = Date.distantPast
    private var lastReconciliation: (scope: String, references: String)?
    private var pendingManualScope: String?
    init(encode: @escaping Encode) { self.encode = encode }

    // Encode inherited labels too. Only an operator-confirmed sighting can become a reference.
    private static let eligible = """
        FROM faceSighting f JOIN person p ON p.id=f.personID JOIN faceScan g ON g.assetID=f.assetID
        JOIN facePicture i ON i.sightingID=f.id AND i.revision=g.revision
        LEFT JOIN faceIdentityReference r ON r.sightingID=f.id AND r.personID=f.personID
        LEFT JOIN faceIdentityPrint x ON x.sightingID=f.id AND x.revision=g.revision AND x.model=?
        WHERE g.revision IN (SELECT value FROM json_each(?))
        """

    func progress(catalog: Catalog, allowed: String) throws -> Progress {
        let row = try catalog.db.read { db in
            try Row.fetchOne(db, sql: """
                SELECT count(x.embedding) AS ready,count(x.sightingID)-count(x.embedding) AS skipped,
                       count(*)-count(x.sightingID) AS pending
                """ + " " + Self.eligible, arguments:[FaceIdentityModel.id,allowed])!
        }
        return lock.withLock { Progress(busy:running,error:failure,ready:row["ready"],skipped:row["skipped"],pending:row["pending"]) }
    }

    func start(catalog: Catalog, allowed: String) {
        guard lock.withLock({
            if running { pendingManualScope = allowed; return false }
            running = true
            return true
        }) else { return }
        run(catalog: catalog, automatic: false) { allowed }
    }

    func startAutomatic(catalog: Catalog, allowed: @escaping @Sendable () throws -> String) {
        guard lock.withLock({
            guard !running, Date() >= checkAfter else { return false }
            running = true
            checkAfter = Date().addingTimeInterval(8)
            return true
        }) else { return }
        run(catalog: catalog, automatic: true, allowed: allowed)
    }

    private func run(catalog: Catalog, automatic: Bool, allowed: @escaping @Sendable () throws -> String) {
        Self.queue.async {
            defer {
                let pending = self.lock.withLock {
                    self.running = false
                    let scope = self.pendingManualScope
                    self.pendingManualScope = nil
                    return scope
                }
                if let pending { self.start(catalog: catalog, allowed: pending) }
            }
            do {
                if automatic, try !catalog.db.read({ db in
                    try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM faceIdentityReference)") == true
                }) { return }
                let scope = try allowed()
                try self.reconcile(catalog: catalog, allowed: scope)
                var batches = 0
                while !automatic || batches < 8 {
                    guard let ids = try autoreleasepool(invoking: { try self.batch(catalog: catalog, allowed: scope) })
                    else { break }
                    try self.reconcile(catalog: catalog, allowed: scope, newPrints: ids)
                    batches += 1
                }
                self.lock.withLock { self.failure = nil }
            } catch {
                self.lock.withLock {
                    self.failure = "Recognition paused. Check the private ComfyUI worker and its StradaFaceEmbedding node, then retry."
                    self.checkAfter = Date().addingTimeInterval(60)
                }
            }
        }
    }

    private func reconcile(catalog: Catalog, allowed: String, newPrints: [String] = []) throws {
        let version = try catalog.faceLearningVersion(allowed: allowed)
        guard !version.isEmpty else { lastReconciliation = nil; return }
        if lastReconciliation?.scope != allowed || lastReconciliation?.references != version {
            try catalog.linkRecognizedFaces(allowed: allowed)
            lastReconciliation = (allowed, version)
        } else if !newPrints.isEmpty {
            try catalog.linkRecognizedFaces(allowed: allowed, sightingIDs: newPrints)
        }
    }

    private func batch(catalog: Catalog, allowed: String) throws -> [String]? {
        let rows = try catalog.db.read { db in
            try Row.fetchAll(db, sql: "SELECT f.id,g.revision,i.jpeg " + Self.eligible + """
                     AND x.sightingID IS NULL ORDER BY (r.sightingID IS NOT NULL) DESC, (coalesce(p.name,'')='') DESC,
                     g.rowid DESC, f.width*f.height DESC, f.id LIMIT 8
                """, arguments:[FaceIdentityModel.id,allowed])
        }
        guard !rows.isEmpty else { return nil }
        var ids: [String] = [], inputs: [ComfyEmbeddingClient.FaceInput] = []
        for row in rows {
            let jpeg: Data = row["jpeg"]
            if let points = try VisionAnalyzer.identityLandmarks(jpeg: jpeg) {
                ids.append(row["id"]); inputs.append(.init(jpeg:jpeg,points:points))
            }
        }
        let vectors = inputs.isEmpty ? [] : try encode(inputs)
        guard vectors.count == inputs.count else { throw ComfyEmbeddingClient.Failure.invalidResult }
        let byID = Dictionary(uniqueKeysWithValues:zip(ids,vectors))
        try catalog.db.write { db in
            for row in rows {
                let id: String=row["id"], revision: String=row["revision"]
                try db.execute(sql: """
                    INSERT INTO faceIdentityPrint(sightingID,model,revision,embedding)
                    SELECT f.id,?,?,? FROM faceSighting f JOIN faceScan g ON g.assetID=f.assetID
                    JOIN facePicture i ON i.sightingID=f.id AND i.revision=g.revision
                    WHERE f.id=? AND g.revision=?
                    ON CONFLICT(sightingID,model) DO UPDATE SET revision=excluded.revision,embedding=excluded.embedding
                    """,arguments:[FaceIdentityModel.id,revision,byID[id],id,revision])
            }
        }
        return ids
    }
}
#endif

#if os(macOS)
import Accelerate
import AVFoundation
import Foundation
import GRDB
import ImageIO
import StradaMAMCore
import UniformTypeIdentifiers

public struct VisualMoment: Encodable {
    public let assetID: String
    public let fileName: String
    public let seconds: Double
    public let timecode: String
    public let thumbnail: Data
}

public struct VisualResults: Encodable {
    public var message: String
    public var moments: [VisualMoment] = []
}

struct IndexedProxy {
    let proxy: ProxyRecord
    let asset: Asset
    let file: RemoteAPI.ServablePath
    var revision: String {
        let a = asset
        return [proxy.id, String(proxy.createdAt.timeIntervalSince1970.bitPattern),
                a.editorSourceRevision ?? a.sourcePath, String(a.frameRateNum), String(a.frameRateDen),
                String(a.durationFrames), String(file.size), String(file.modified), String(file.inode)].joined(separator: "|")
    }
    static func resolve(_ proxy: ProxyRecord, in catalog: Catalog, roots: [String]) throws -> IndexedProxy? {
        guard let file = RemoteAPI.servable(proxy, in: catalog, roots: roots),
              let asset = try catalog.asset(id: proxy.assetID), asset.durationFrames > 0,
              asset.frameRateNum > 0, asset.frameRateDen > 0 else { return nil }
        return IndexedProxy(proxy: proxy, asset: asset, file: file)
    }
}

/// Owns the catalog side of S.A.M. Work is resumed from the last committed sample batch.
public final class VisualSearchService: @unchecked Sendable {
    private let catalog: Catalog
    private let worker: Worker
    private let model = ComfyEmbeddingClient.model
    private static let sampleSeconds = 2.0
    /// A finished clip's file is checked for changes again after this long.
    static let recheckSeconds: TimeInterval = 3_600
    private static let proxyOrder = "CASE preset WHEN 'remoteHEVC' THEN 0 ELSE 1 END, createdAt DESC, id"

    public typealias ProxyCheck = @Sendable (ProxyRecord, Asset) throws -> Void

    /// The host and all project catalogs share the same session and request limits.
    private final class Worker {
        let encoder: ComfyEmbeddingClient
        let querySlots = DispatchSemaphore(value: 2)
        let indexSlot = DispatchSemaphore(value: 1)
        let verify: ProxyCheck?
        private let lock = NSLock()
        private var settled: [String: Date] = [:]

        init(endpoint: ComfyWorkerEndpoint, verify: ProxyCheck?) {
            encoder = ComfyEmbeddingClient(endpoint: endpoint)
            self.verify = verify
        }

        deinit { encoder.close() }

        /// Checking a finished proxy reads shared storage. Every pass is short, so a pass that rechecked
        /// all finished clips would spend its time on them instead of on new ones.
        func isSettled(_ proxy: ProxyRecord, now: Date) -> Bool {
            lock.withLock { settled[Self.key(proxy)].map { now.timeIntervalSince($0) < VisualSearchService.recheckSeconds } ?? false }
        }
        func settle(_ proxy: ProxyRecord, now: Date) { lock.withLock { settled[Self.key(proxy)] = now } }
        private static func key(_ proxy: ProxyRecord) -> String {
            [proxy.id, String(proxy.createdAt.timeIntervalSince1970.bitPattern), proxy.path].joined(separator: "|")
        }
    }

    public convenience init(catalog: Catalog, verify: ProxyCheck? = nil, endpoint: ComfyWorkerEndpoint = .local) {
        self.init(catalog: catalog, worker: Worker(endpoint: endpoint, verify: verify))
    }

    private init(catalog: Catalog, worker: Worker) {
        self.catalog = catalog
        self.worker = worker
    }

    func inCatalog(_ catalog: Catalog) -> VisualSearchService {
        VisualSearchService(catalog: catalog, worker: worker)
    }

    func facePrints(_ samples: [ComfyEmbeddingClient.FaceInput]) throws -> [Data] { try worker.encoder.faces(samples) }

    /// In-flight jobs finish at the worker that accepted their prompt. New jobs use this endpoint.
    public func useWorker(_ endpoint: ComfyWorkerEndpoint) { worker.encoder.use(endpoint) }
    public static func testWorker(_ endpoint: ComfyWorkerEndpoint) throws { try ComfyEmbeddingClient.check(endpoint) }

    /// The caller runs this on a utility queue while the owner app is open, including when sharing is off.
    @discardableResult public func indexPass(proxyRoots: [String]) throws -> String {
        try indexPass(proxyRoots: proxyRoots, maxBatches: .max).message
    }

    struct IndexProgress {
        var indexed = 0
        var failed = 0
        var moreWork = false

        var message: String {
            if moreWork { return "Indexing verified proxies…" }
            if failed > 0 { return "\(indexed) indexed · \(failed) could not be sampled and will retry." }
            return indexed == 0 ? "Waiting for verified proxies in the shared proxy folder." : "\(indexed) verified clips indexed."
        }
    }

    func indexPass(proxyRoots: [String], maxBatches: Int, now: Date = Date()) throws -> IndexProgress {
        guard worker.indexSlot.wait(timeout: .now()) == .success else { return IndexProgress(moreWork: true) }
        defer { worker.indexSlot.signal() }
        try HostQuiesce.begin(); defer { HostQuiesce.end() }
        let roots = proxyRoots.map(RemoteAPI.canonical)
        let (proxies, complete) = try catalog.db.read { db in
            (try ProxyRecord.filter(sql: "status = 'ready' AND mismatch IS NULL")
                .order(sql: Self.proxyOrder).fetchAll(db),
             try Set(String.fetchAll(db, sql: "SELECT proxyID FROM visualGeneration WHERE complete = 1 AND model = ?",
                                     arguments: [model])))
        }
        var visited = Set<String>()
        var progress = IndexProgress()
        var remaining = maxBatches
        for proxy in proxies where !visited.contains(proxy.assetID) {
            try Task.checkCancellation(); try HostQuiesce.check()
            if complete.contains(proxy.id), worker.isSettled(proxy, now: now) {
                visited.insert(proxy.assetID)
                progress.indexed += 1
                continue
            }
            guard let item = try IndexedProxy.resolve(proxy, in: catalog, roots: roots) else { continue }
            visited.insert(proxy.assetID)
            do {
                if try index(item, roots: roots, remaining: &remaining) {
                    worker.settle(proxy, now: now)
                    progress.indexed += 1
                } else {
                    progress.moreWork = true
                    if remaining == 0 { break }
                }
            } catch let error as ComfyEmbeddingClient.Failure {
                throw error // One offline worker must not generate a failed request for every clip.
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                progress.failed += 1
            }
        }
        return progress
    }

    /// Returns whether the generation was complete during this pass.
    private func index(_ item: IndexedProxy, roots: [String], remaining: inout Int) throws -> Bool {
        let id = item.proxy.id, revision = item.revision
        let cursor: Int? = try catalog.db.write { db in
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM visualGeneration WHERE proxyID = ?", arguments: [id]),
               row["revision"] == revision, row["model"] == model {
                return (row["complete"] as Bool) ? nil : row["nextFrame"]
            }
            try db.execute(sql: "DELETE FROM visualGeneration WHERE proxyID = ?", arguments: [id])
            try db.execute(sql: "INSERT INTO visualGeneration(proxyID,revision,model,nextFrame) VALUES (?,?,?,0)",
                           arguments: [id, revision, model])
            return 0
        }
        guard var next = cursor else { return true }
        guard remaining > 0 else { return false }
        guard let verify = worker.verify else { throw CocoaError(.featureUnsupported) }
        try verify(item.proxy, item.asset)
        let asset = item.asset
        let step = max(1, Int((asset.frameRate.fps * Self.sampleSeconds).rounded()))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: item.file.path)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 448, height: 448)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        while next < asset.durationFrames, remaining > 0 {
            try Task.checkCancellation(); try HostQuiesce.check()
            let start = next
            var pictures: [Data] = [], frames: [Int] = []
            for _ in 0..<4 where next < asset.durationFrames {
                let time = CMTime(seconds: asset.frameRate.seconds(forFrames: next), preferredTimescale: 600_000)
                var actual = CMTime.zero
                let image = try generator.copyCGImage(at: time, actualTime: &actual)
                let blob = NSMutableData()
                guard let writer = CGImageDestinationCreateWithData(blob, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw CocoaError(.fileWriteUnknown) }
                CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.70] as CFDictionary)
                guard CGImageDestinationFinalize(writer), actual.seconds.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                pictures.append(blob as Data)
                frames.append(max(0, min(asset.durationFrames - 1, Int((actual.seconds * asset.frameRate.fps).rounded()))))
                next += step
            }
            let vectors = try worker.encoder.pictures(pictures)
            try Task.checkCancellation(); try HostQuiesce.check()
            guard let live = try catalog.db.read({ try ProxyRecord.fetchOne($0, key: id) }),
                  try IndexedProxy.resolve(live, in: catalog, roots: roots)?.revision == revision else { return false }
            let advanced = try catalog.db.write { db in
                try db.execute(sql: """
                    UPDATE visualGeneration SET nextFrame = ?, complete = ?
                    WHERE proxyID = ? AND revision = ? AND model = ? AND nextFrame = ?
                    """, arguments: [next, next >= asset.durationFrames, id, revision, model, start])
                guard db.changesCount == 1 else { return false }
                for i in frames.indices {
                    try db.execute(sql: "INSERT OR REPLACE INTO visualSample(proxyID,frame,vector,thumbnail) VALUES (?,?,?,?)",
                                   arguments: [id, frames[i], vectors[i], pictures[i]])
                }
                if next >= asset.durationFrames {
                    try db.execute(sql: """
                        DELETE FROM visualGeneration WHERE proxyID != ? AND proxyID IN
                        (SELECT id FROM proxy WHERE assetID = ?)
                        """, arguments: [id, asset.id])
                }
                return true
            }
            if !advanced { return false }
            remaining -= 1
        }
        return next >= asset.durationFrames
    }

    private struct Match {
        let id: String
        let revision: String
        let frame: Int
        let score: Float
    }

    public func search(_ query: String, proxyRoots: [String], allowed: Set<String>? = nil) throws -> VisualResults {
        guard !query.isEmpty, query.count <= 512 else { return VisualResults(message: "Enter up to 512 characters.") }
        guard allowed?.isEmpty != true else { return VisualResults(message: "No visual matches in this selection.") }
        let count = try catalog.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM visualGeneration WHERE complete = 1 AND model = ?", arguments: [model]) ?? 0 }
        guard count > 0 else { return VisualResults(message: "No visual moments indexed yet.") }
        guard worker.querySlots.wait(timeout: .now()) == .success else { return VisualResults(message: "Visual search is busy. Try again in a moment.") }
        defer { worker.querySlots.signal() }
        let vector: Data
        do { vector = try worker.encoder.text(query) }
        catch { return VisualResults(message: "Visual search worker unavailable. Catalog search is still available.") }
        let roots = proxyRoots.map(RemoteAPI.canonical)
        return try matches(for: vector, roots: roots, allowed: allowed)
    }

    public func similar(assetID: String, seconds: Double, proxyRoots: [String], allowed: Set<String>? = nil) throws -> VisualResults {
        guard seconds.isFinite, seconds >= 0 else { return VisualResults(message: "Choose a frame in this clip.") }
        guard allowed?.isEmpty != true else { return VisualResults(message: "No visual matches in this selection.") }
        guard worker.querySlots.wait(timeout: .now()) == .success else { return VisualResults(message: "Visual search is busy. Try again in a moment.") }
        defer { worker.querySlots.signal() }
        let roots = proxyRoots.map(RemoteAPI.canonical)
        let unavailable = VisualResults(message: "No indexed frame is available for this clip yet.")
        guard let item = try referenceProxy(assetID: assetID, roots: roots) else { return unavailable }
        let asset = item.asset
        let frame = min(Double(asset.durationFrames - 1), seconds * asset.frameRate.fps)
        let vector = try catalog.db.read { db in
            try Data.fetchOne(db, sql: """
                SELECT s.vector FROM visualSample s JOIN visualGeneration g USING(proxyID)
                WHERE s.proxyID = ? AND g.revision = ? AND g.complete = 1 AND g.model = ?
                ORDER BY ABS(s.frame - ?), s.frame
                LIMIT 1
                """, arguments: [item.proxy.id, item.revision, model, frame])
        }
        guard let vector, vector.count == ComfyEmbeddingClient.dimension * MemoryLayout<Float>.size else { return unavailable }
        return try matches(for: vector, roots: roots, allowed: allowed, excluding: assetID)
    }

    private func referenceProxy(assetID: String, roots: [String]) throws -> IndexedProxy? {
        let proxies = try catalog.db.read { db in
            try ProxyRecord.filter(sql: "assetID = ? AND status = 'ready' AND mismatch IS NULL", arguments: [assetID])
                .order(sql: Self.proxyOrder).fetchAll(db)
        }
        for proxy in proxies {
            if let item = try IndexedProxy.resolve(proxy, in: catalog, roots: roots) { return item }
        }
        return nil
    }

    private func matches(for vector: Data, roots: [String], allowed: Set<String>?, excluding referenceID: String? = nil) throws -> VisualResults {
        let ranked = try catalog.db.read { db -> [Match] in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT s.proxyID, s.frame, s.vector, g.revision, p.assetID, a.frameRateNum, a.frameRateDen
                FROM visualSample s JOIN visualGeneration g USING(proxyID)
                JOIN proxy p ON p.id = s.proxyID JOIN asset a ON a.id = p.assetID
                WHERE g.complete = 1 AND g.model = ? AND p.status = 'ready' AND p.mismatch IS NULL
                ORDER BY s.proxyID, s.frame
                """, arguments: [model])
            // Bound memory per proxy, then verify ranked clips before imposing the result limit.
            // An offline volume with high-scoring samples cannot crowd accessible footage out.
            var best: [Match] = [], perProxy: [Match] = [], current: Match?, bucket = -1
            var lastProxy: String?
            func keep(_ match: Match?) {
                guard let match else { return }
                perProxy.append(match)
                perProxy.sort { $0.score == $1.score ? $0.frame < $1.frame : $0.score > $1.score }
                if perProxy.count > 6 { perProxy.removeLast() }
            }
            while let row = try rows.next() {
                let assetID: String = row["assetID"]
                guard assetID != referenceID, allowed?.contains(assetID) != false else { continue }
                let data: Data = row["vector"]
                guard data.count == vector.count else { continue }
                var score: Float = 0
                data.withUnsafeBytes { a in vector.withUnsafeBytes { b in
                    vDSP_dotpr(a.bindMemory(to: Float.self).baseAddress!, 1, b.bindMemory(to: Float.self).baseAddress!, 1,
                               &score, vDSP_Length(ComfyEmbeddingClient.dimension))
                }}
                guard score.isFinite, score >= 0.20 else { continue }
                let frame: Int = row["frame"], id: String = row["proxyID"]
                let region = Int(Double(frame) * (row["frameRateDen"] as Double) / max(1, row["frameRateNum"] as Double) / 8)
                if lastProxy != id {
                    keep(current)
                    best.append(contentsOf: perProxy)
                    perProxy.removeAll(keepingCapacity: true)
                    current = nil
                    lastProxy = id
                    bucket = region
                } else if region != bucket {
                    keep(current)
                    current = nil
                    bucket = region
                }
                if current == nil || score > current!.score {
                    current = Match(id: id, revision: row["revision"], frame: frame, score: score)
                }
            }
            keep(current)
            best.append(contentsOf: perProxy)
            return best.sorted { $0.score == $1.score ? ($0.id, $0.frame) < ($1.id, $1.frame) : $0.score > $1.score }
        }
        var moments: [VisualMoment] = []
        var emitted: [String: [Double]] = [:]
        for match in ranked {
            guard let proxy = try catalog.db.read({ try ProxyRecord.fetchOne($0, key: match.id) }),
                  let item = try IndexedProxy.resolve(proxy, in: catalog, roots: roots), item.revision == match.revision else { continue }
            let a = item.asset, seconds = a.frameRate.seconds(forFrames: match.frame)
            let previous = emitted[a.id] ?? []
            guard previous.count < 3, previous.allSatisfy({ abs($0 - seconds) >= 4 }) else { continue }
            guard let thumb = try catalog.db.read({ try Data.fetchOne($0, sql: """
                SELECT thumbnail FROM visualSample JOIN visualGeneration USING(proxyID)
                WHERE proxyID = ? AND frame = ? AND revision = ? AND complete = 1 AND model = ?
                """, arguments: [match.id, match.frame, match.revision, model]) }) else { continue }
            let tc = Timecode(frames: a.startTimecodeFrames + match.frame, rate: a.frameRate, dropFrame: a.dropFrame)
            moments.append(VisualMoment(assetID: a.id, fileName: a.fileName, seconds: seconds,
                                        timecode: tc.description, thumbnail: thumb))
            emitted[a.id, default: []].append(seconds)
            if moments.count == 24 { break }
        }
        return VisualResults(message: moments.isEmpty ? "No visual matches." : "", moments: moments)
    }
}
#endif

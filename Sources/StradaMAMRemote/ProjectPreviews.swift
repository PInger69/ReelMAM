#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore
import StradaMAMMedia

struct PreviewProgress: Encodable {
    struct Failure: Encodable { let name, detail: String }
    var queued = 0, running = 0, ready = 0, failed = 0, recovered = 0
    var detail: String?
    /// Each clip that needs attention with its own reason, so one message never stands in for all of them.
    var failures: [Failure] = []
}

private struct PreviewJob: FetchableRecord, Decodable {
    let projectID, assetID, revision, root: String
}

/// Ledger lives on the worker SSD; media goes to the configured managed root.
final class ProjectPreviews: @unchecked Sendable {
    struct FailedRetry {
        let projectName: String
        let assetIDs: [String]
        let sourcePaths: [String]

        struct Invalid: LocalizedError {
            let message: String
            var errorDescription: String? { message }
        }
    }

    private let db: DatabaseQueue
    private let runner = PreviewRunner()
    init(database: DatabaseQueue) throws {
        db = database
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS previewJob(
                    projectID TEXT NOT NULL, assetID TEXT NOT NULL, revision TEXT NOT NULL, root TEXT NOT NULL,
                    state TEXT NOT NULL, detail TEXT, PRIMARY KEY(projectID,assetID));
                CREATE INDEX IF NOT EXISTS previewJobState ON previewJob(state);
                UPDATE previewJob SET state='queued', detail=NULL WHERE state='running';
                """)
            // Added after the first release of the ledger: render order and the clip's name for failure reports.
            let columns = Set(try db.columns(in: "previewJob").map(\.name))
            if !columns.contains("priority") {
                try db.execute(sql: "ALTER TABLE previewJob ADD COLUMN priority INTEGER NOT NULL DEFAULT 0")
            }
            if !columns.contains("name") { try db.execute(sql: "ALTER TABLE previewJob ADD COLUMN name TEXT") }
        }
    }

    func hasPending() throws -> Bool {
        try db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM previewJob WHERE state='queued')") == true }
    }

    func resume(registry: StudioProjects) { Task { await runner.drain(self, registry: registry) } }

    func status(_ id: String, excludingRecovered: Set<String> = []) throws -> PreviewProgress {
        try db.read { db in
            var s = PreviewProgress()
            for row in try Row.fetchAll(db, sql: "SELECT state,COUNT(*) AS n FROM previewJob WHERE projectID=? GROUP BY state", arguments: [id]) {
                switch row["state"] as String {
                case "queued": s.queued = row["n"]
                case "running": s.running = row["n"]
                case "ready": s.ready = row["n"]
                case "failed": s.failed = row["n"]
                default: break
                }
            }
            if !excludingRecovered.isEmpty {
                let failed = try String.fetchSet(db, sql: "SELECT assetID FROM previewJob WHERE projectID=? AND state='failed'", arguments: [id])
                s.recovered = failed.intersection(excludingRecovered).count
                s.failed -= s.recovered
            }
            let details = try Row.fetchCursor(db, sql: """
                SELECT assetID,detail FROM previewJob WHERE projectID=? AND detail IS NOT NULL AND state IN ('running','failed')
                ORDER BY (state='running') DESC,(detail LIKE 'Batch paused%') ASC, rowid DESC
                """, arguments: [id])
            while let row = try details.next() {
                if !excludingRecovered.contains(row["assetID"]) { s.detail = row["detail"]; break }
            }
            let failed = try Row.fetchAll(db, sql: """
                SELECT assetID,name,detail FROM previewJob WHERE projectID=? AND state='failed' AND detail IS NOT NULL
                ORDER BY (detail LIKE 'Batch paused%') ASC, name, assetID LIMIT 200
                """, arguments: [id])
            for row in failed {
                let assetID: String = row["assetID"]
                if excludingRecovered.contains(assetID) { continue }
                let name: String? = row["name"]
                let detail: String = row["detail"]
                s.failures.append(PreviewProgress.Failure(name: name ?? assetID, detail: detail))
            }
            return s
        }
    }

    /// SQL that selects the camera RAW only Resolve renders, from the shared list in `FormatIdentity`.
    static let resolveRenderedRAWMatch = FormatIdentity.resolveRenderedRAW
        .map { "a.formatName LIKE '" + $0.replacingOccurrences(of: "'", with: "''") + "%'" }
        .joined(separator: " OR ")

    func enqueue(project id: String, assetID: String?, root: String, registry: StudioProjects,
                 includeMountedMOV: Bool = false, retry: FailedRetry? = nil, projectVideos: [Asset]? = nil,
                 automatic: Bool = false) throws -> Int {
        guard !root.isEmpty, root.hasPrefix("/") else { throw ProjectError.folder }
        // Clips already catalogued can queue while a scan runs: each render checks its original again before
        // it starts. The mounted MOV batch covers a whole finished scan, so it still waits for one.
        if includeMountedMOV, try registry.isScanning(id) { throw ProjectError.busy }
        if let retry {
            guard includeMountedMOV, assetID == nil, !retry.assetIDs.isEmpty,
                  retry.assetIDs.allSatisfy({ UUID(uuidString: $0) != nil }),
                  Set(retry.assetIDs).count == retry.assetIDs.count else {
                throw FailedRetry.Invalid(message: "List the distinct failed clip IDs for the mounted MOV retry.")
            }
        }
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        let prefix = rootURL.path + "/"
        if includeMountedMOV {
            let fm = FileManager.default
            guard prefix.hasPrefix("/Volumes/SAM_CACHE/"),
                  fm.mountedVolumeURLs(includingResourceValuesForKeys: nil)?.contains(where: { $0.path == "/Volumes/SAM_CACHE" }) == true,
                  fm.isWritableFile(atPath: rootURL.path) else { throw ProjectError.folder }
        }
        let catalog = try registry.catalog(id)
        let dailies = try projectVideos == nil ? catalog.db.read { db in
            try Row.fetchAll(db, sql: "SELECT m.rawID,d.sourcePath FROM matchedDaily m JOIN asset d ON d.id=m.dailyID")
                .reduce(into: [String:String]()) { $0[$1["rawID"]] = $1["sourcePath"] }
        } : [:]
        let selection: String
        let selectionArgs: StatementArguments
        if let retry {
            selection = "a.id IN (" + retry.assetIDs.map { _ in "?" }.joined(separator: ",") + ")"
            selectionArgs = StatementArguments(retry.assetIDs)
        } else {
            selection = "(? IS NULL OR a.id=?)"
            selectionArgs = [assetID,assetID]
        }
        let candidates = try projectVideos ?? catalog.db.read { db in
            try Asset.fetchAll(db, sql: """
                SELECT a.* FROM asset a WHERE a.fingerprint IS NOT NULL
                  AND (CASE WHEN ? THEN instr(a.sourcePath,'/Volumes/SAM/')=1 AND lower(a.sourcePath) LIKE '%.mov'
                            ELSE (\(Self.resolveRenderedRAWMatch)) END)
                  AND \(selection)
                ORDER BY a.fileName,a.id
                """, arguments: StatementArguments([includeMountedMOV]) + selectionArgs)
        }
        if assetID != nil && candidates.isEmpty { throw ProjectError.missing }
        let locked = try catalog.lockedAssetIDs(candidates.map(\.id))
        let eligible = try candidates.filter { asset in
            guard asset.mediaKind == .video else { return false }
            // A locked clip keeps the proxy it has; one without a proxy may still get its first.
            if locked.contains(asset.id), try catalog.proxies(forAsset: asset.id).contains(where: {
                $0.status == .ready && $0.mismatch == nil && FileManager.default.isReadableFile(atPath: $0.path)
            }) { return false }
            if projectVideos != nil, asset.fingerprint == nil || asset.durationFrames <= 0 || asset.width <= 0 || asset.height <= 0 { return false }
            if !includeMountedMOV, assetID == nil, let daily = dailies[asset.id], FileManager.default.isReadableFile(atPath: daily) { return false }
            // A camera RAW proxy made before colour management is out of date and is made again in Rec.709.
            let needsManagedColor = ResolvePreviewEncoder.isCameraRAW(asset)
            return try !catalog.proxies(forAsset: asset.id).contains {
                $0.status == .ready && $0.mismatch == nil && $0.path.hasPrefix(prefix) &&
                (!needsManagedColor || ResolvePreviewEncoder.hasEditorialColorProfile(path: $0.path)) &&
                FileManager.default.isReadableFile(atPath: $0.path)
            }
        }
        let count = try db.write { db in
            if let retry { return try Self.queueFailedRetries(db, projectID: id, root: rootURL.path, clips: eligible, retry: retry) }
            let roots = try String.fetchAll(db, sql: "SELECT path FROM source WHERE projectID=? AND status<>'Removing'", arguments: [id])
                .map { $0 == "/" ? "/" : $0 + "/" }
            var count = 0
            for asset in eligible {
                guard roots.contains(where: { asset.sourcePath.hasPrefix($0) }), let revision = asset.editorSourceRevision else { continue }
                try db.execute(sql: """
                    INSERT INTO previewJob(projectID,assetID,revision,root,state,priority,name) VALUES(?,?,?,?,'queued',?,?)
                    ON CONFLICT(projectID,assetID) DO UPDATE SET revision=excluded.revision,root=excluded.root,state='queued',detail=NULL,
                        priority=CASE WHEN previewJob.state='queued' THEN min(previewJob.priority,excluded.priority) ELSE excluded.priority END,
                        name=excluded.name
                    WHERE (previewJob.state NOT IN ('queued','running')
                           OR previewJob.state='queued' AND previewJob.revision<>excluded.revision)
                      AND NOT (? AND previewJob.state='failed' AND previewJob.revision=excluded.revision)
                    """, arguments: [id,asset.id,revision,rootURL.path,Int64(asset.width) * Int64(asset.height),asset.fileName,automatic])
                count += db.changesCount
            }
            return count
        }
        if count > 0 { resume(registry: registry) }
        return count
    }

    /// How many of these clips are already waiting or rendering, so the page can say so instead of "nothing to do".
    func pendingCount(project id: String, assetIDs: [String]) throws -> Int {
        guard !assetIDs.isEmpty else { return 0 }
        let wanted = Set(assetIDs)
        return try db.read { db in
            try String.fetchAll(db, sql: "SELECT assetID FROM previewJob WHERE projectID=? AND state IN ('queued','running')",
                                arguments: [id]).filter { wanted.contains($0) }.count
        }
    }

    /// Puts these waiting clips ahead of everything else in the queue; the newest request goes first.
    func moveToFront(project id: String, assetIDs: [String]) throws {
        guard !assetIDs.isEmpty else { return }
        let wanted = Set(assetIDs), front = -Int64(Date().timeIntervalSince1970)
        try db.write { db in
            for assetID in try String.fetchAll(db, sql: "SELECT assetID FROM previewJob WHERE projectID=? AND state='queued'", arguments: [id])
            where wanted.contains(assetID) {
                try db.execute(sql: "UPDATE previewJob SET priority=? WHERE projectID=? AND assetID=? AND state='queued'",
                               arguments: [front,id,assetID])
            }
        }
    }

    /// Removes this project's clips that are waiting to render. The clip that is rendering now finishes.
    func cancelQueued(project id: String) throws -> Int {
        try db.write { db in
            try db.execute(sql: "DELETE FROM previewJob WHERE projectID=? AND state='queued'", arguments: [id])
            return db.changesCount
        }
    }

    static func queueFailedRetries(_ db: Database, projectID: String, root: String, clips: [Asset], retry: FailedRetry) throws -> Int {
        guard let project = try StudioProject.fetchOne(db, key: projectID),
              project.name == retry.projectName, project.managedPreviewRoot == root else {
            throw FailedRetry.Invalid(message: "The retry must use the project's current name and managed proxy folder.")
        }
        let busy = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM previewJob WHERE state IN ('queued','running'))
                OR EXISTS(SELECT 1 FROM source WHERE projectID=? AND status IN ('Scanning','Removing'))
            """, arguments: [projectID])
        if busy == true { throw FailedRetry.Invalid(message: "Wait for the host's previews and project source operations to finish before retrying.") }
        let registered = try String.fetchSet(db, sql: "SELECT path FROM source WHERE projectID=?",
                                             arguments: [projectID])
        guard Set(retry.sourcePaths).isSubset(of: registered) else {
            throw FailedRetry.Invalid(message: "The retry must use existing project source folders with no scan or removal in progress.")
        }
        let roots = retry.sourcePaths.map { $0 + "/" }
        guard Set(clips.map(\.id)) == Set(retry.assetIDs),
              clips.allSatisfy({ clip in roots.contains { clip.sourcePath.hasPrefix($0) } }) else {
            throw FailedRetry.Invalid(message: "A selected clip is unavailable for retry in the specified project source folders.")
        }
        for clip in clips {
            guard let revision = clip.editorSourceRevision else {
                throw FailedRetry.Invalid(message: "A selected clip has no verified source revision.")
            }
            try db.execute(sql: """
                UPDATE previewJob SET revision=?,root=?,state='queued',detail=NULL
                WHERE projectID=? AND assetID=? AND state='failed'
                """, arguments: [revision,root,projectID,clip.id])
            guard db.changesCount == 1 else {
                throw FailedRetry.Invalid(message: "A selected clip no longer has a failed preview in this project.")
            }
        }
        return clips.count
    }

    /// One line per finished clip in ~/Library/Logs/S.A.M/proxy-queue.log, so the run can be followed
    /// (and its completion noticed) without opening the app.
    fileprivate func logStatus(_ projectID: String, clip: String, error: String?) {
        // Only the installed host writes the log; test runs must not add lines to it.
        guard Bundle.main.bundleIdentifier == "com.stradaxr.mam", let counts = try? status(projectID) else { return }
        let fields = [ISO8601DateFormatter().string(from: Date()), projectID, "queued=\(counts.queued)", "rendering=\(counts.running)",
                      "completed=\(counts.ready)", "attention=\(counts.failed)", clip, error ?? "ok"]
        let line = Data((fields.joined(separator: "\t") + "\n").utf8)
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/S.A.M")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("proxy-queue.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }

    fileprivate func claim() throws -> PreviewJob? {
        try db.write { db in
            guard let job = try PreviewJob.fetchOne(db, sql: "SELECT * FROM previewJob WHERE state='queued' AND NOT EXISTS (SELECT 1 FROM source s WHERE s.projectID=previewJob.projectID AND s.status='Removing') ORDER BY priority, rowid LIMIT 1") else { return nil }
            try db.execute(sql: "UPDATE previewJob SET state='running',detail=? WHERE projectID=? AND assetID=?",
                           arguments: ["Rendering in Resolve",job.projectID,job.assetID])
            return job
        }
    }

    fileprivate func progress(_ job: PreviewJob, _ phase: String) {
        try? db.write { try $0.execute(sql: "UPDATE previewJob SET detail=? WHERE projectID=? AND assetID=? AND state='running'", arguments: [phase,job.projectID,job.assetID]) }
    }

    fileprivate func finish(_ job: PreviewJob, error: String? = nil, pause: Bool = false) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE previewJob SET state=?,detail=? WHERE projectID=? AND assetID=? AND revision=?",
                           arguments: [error == nil ? "ready" : "failed",error,job.projectID,job.assetID,job.revision])
            if pause {
                try db.execute(sql: """
                    UPDATE previewJob SET state='failed',detail='Batch paused. Resolve the reported issue and retry.'
                    WHERE projectID=? AND state='queued'
                    """, arguments: [job.projectID])
            }
        }
    }
}

private actor PreviewRunner {
    private var active = false
    func drain(_ queue: ProjectPreviews, registry: StudioProjects) async {
        if active { return }
        active = true
        let encoder = ResolvePreviewEncoder()
        defer { encoder.finishBatch(); active = false }
        var consecutiveFailures: [String:Int] = [:]
        do {
            while let job = try queue.claim() {
                do {
                    let catalog = try registry.catalog(job.projectID)
                    guard let asset = try catalog.asset(id: job.assetID), asset.editorSourceRevision == job.revision,
                          try registry.sources(job.projectID).contains(where: { asset.sourcePath.hasPrefix($0.path == "/" ? "/" : $0.path + "/") }),
                          URL(fileURLWithPath: asset.sourcePath).resolvingSymlinksInPath().path == asset.sourcePath else {
                        throw ResolvePreviewError("The selected original has changed. Scan the source folder and retry.", isClipSpecific: true)
                    }
                    guard let tools = FFmpegTools.locate() else { throw MediaError.ffmpegNotFound }
                    let inPlace = ResolvePreviewEncoder.readsInPlace(sourcePath: asset.sourcePath, managedRoot: job.root)
                    let conform = try catalog.managedConformMedia(forAssetID: asset.id)
                    let record = try await Task.detached(priority: .utility) {
                        try encoder.make(for: asset, managedRoot: URL(fileURLWithPath: job.root), tools: tools,
                                         readInPlace: inPlace, conform: conform) { queue.progress(job, $0) }
                    }.value
                    let library = MediaLibrary(catalog: catalog, tools: tools, storageRoot: job.root, pipelines: [.software])
                    let input = Asset(sourcePath: record.path, frameRate: asset.frameRate, durationFrames: asset.durationFrames)
                    guard let jpeg = await library.makeCatalogPoster(for: input, allowQuickLook: false) else {
                        throw ResolvePreviewError("The preview was written but could not supply a thumbnail. Check the file and retry.")
                    }
                    guard try catalog.publish(record, for: asset, poster: jpeg) else { throw ResolvePreviewError("The source changed before registration.") }
                    // The link is written beside the proxy the moment it exists, so shared storage never lags the catalogue.
                    ProxyLinks.record(projectID: job.projectID, asset: asset, proxy: record)
                    try queue.finish(job)
                    queue.logStatus(job.projectID, clip: asset.fileName, error: nil)
                    registry.queueTranscriptionForPublishedProxy(projectID: job.projectID, assetID: asset.id, catalog: catalog)
                    consecutiveFailures[job.projectID] = 0
                } catch {
                    if (error as? ResolvePreviewError)?.isClipSpecific != true {
                        consecutiveFailures[job.projectID, default: 0] += 1
                    }
                    try queue.finish(job, error: error.localizedDescription, pause: consecutiveFailures[job.projectID, default: 0] >= 3)
                    queue.logStatus(job.projectID, clip: job.assetID, error: error.localizedDescription)
                }
                let status = try queue.status(job.projectID)
                if status.queued + status.running == 0 || (status.ready > 0 && status.ready.isMultiple(of: 25) && consecutiveFailures[job.projectID] == 0) {
                    registry.backupManagedProject(job.projectID)
                }
            }
        } catch { NSLog("S.A.M. preview queue: %@", error.localizedDescription) }
    }
}
#endif

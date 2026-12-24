#if os(macOS)
import Darwin
import Foundation
import GRDB
import StradaMAMAI
import StradaMAMCore

private struct DialogueJob: Codable, FetchableRecord, Sendable {
    let projectID, assetID, revision, attempt: String
}

/// The studio queues metadata work locally and reads only registered editorial proxies.
/// One utility-priority reader serves all projects so library analysis stays bounded.
final class ProjectTranscription: @unchecked Sendable {
    struct Progress: Codable, Sendable {
        var queued = 0, running = 0, completed = 0, partial = 0, noDialogue = 0, failed = 0, waiting = 0
        var detail: String?
    }

    struct ClipStatus: Codable, FetchableRecord, Sendable, Equatable {
        let state: String
        let detail: String?
    }

    struct Engine: Sendable {
        var prepare: @Sendable (Locale, Bool) async throws -> Void
        var transcribe: @Sendable (URL, String, Locale) async throws -> Transcription

        static let onDevice = Engine(
            prepare: { locale, prompt in try await Transcriber.prepareOnDevice(locale: locale, requestPermission: prompt) },
            transcribe: { url, assetID, locale in
                try await Transcriber.transcribe(mediaURL: url, assetID: assetID, locale: locale, onDeviceOnly: true)
            }
        )
    }

    private let db: DatabaseQueue
    private let runner: DialogueRunner
    private static let retryDelay: TimeInterval = 120

    init(database: DatabaseQueue, engine: Engine = .onDevice) throws {
        db = database
        runner = DialogueRunner(engine: engine)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS dialogueJob(
                    projectID TEXT NOT NULL, assetID TEXT NOT NULL, revision TEXT NOT NULL,
                    attempt TEXT NOT NULL, duration DOUBLE NOT NULL, state TEXT NOT NULL, detail TEXT,
                    nextAttempt DATETIME NOT NULL, PRIMARY KEY(projectID,assetID));
                CREATE INDEX IF NOT EXISTS dialogueJobNext ON dialogueJob(state,nextAttempt);
                UPDATE dialogueJob SET state='queued', detail=NULL, nextAttempt=CURRENT_TIMESTAMP
                    WHERE state='running';
                """)
        }
    }

    func status(projectID: String) throws -> Progress {
        try db.read { db in
            var result = Progress()
            for row in try Row.fetchAll(db, sql: """
                SELECT state,COUNT(*) AS count FROM dialogueJob WHERE projectID=? GROUP BY state
                """, arguments: [projectID]) {
                let count: Int = row["count"]
                switch row["state"] as String {
                case "queued": result.queued = count
                case "running": result.running = count
                case "completed": result.completed = count
                case "partial": result.partial = count
                case "noDialogue": result.noDialogue = count
                case "failed": result.failed = count
                case "waiting": result.waiting = count
                default: break
                }
            }
            result.detail = try String.fetchOne(db, sql: """
                SELECT detail FROM dialogueJob WHERE projectID=? AND detail IS NOT NULL
                ORDER BY CASE state WHEN 'running' THEN 0 WHEN 'waiting' THEN 1 ELSE 2 END, rowid DESC LIMIT 1
                """, arguments: [projectID])
            return result
        }
    }

    func clipStatus(projectID: String, assetID: String) throws -> ClipStatus? {
        try db.read { db in
            try ClipStatus.fetchOne(db, sql: "SELECT state,detail FROM dialogueJob WHERE projectID=? AND assetID=?",
                                    arguments: [projectID, assetID])
        }
    }

    @discardableResult
    func enqueue(projectID: String, catalog: Catalog, sourceRoots: [String] = [], assetID: String? = nil,
                 retryFailures: Bool = false) throws -> Int {
        let assets: [Asset] = try catalog.db.read { db in
            let originalEligibility = sourceRoots.map { _ in "instr(a.sourcePath,?)=1" }
            let matchesRoot = originalEligibility.isEmpty ? "0" : originalEligibility.joined(separator: " OR ")
            return try Asset.fetchAll(db, sql: """
                SELECT a.* FROM asset a
                WHERE (? IS NULL OR a.id=?) AND a.mediaKind IN ('Video','Audio') AND a.audioChannels>0 AND a.durationFrames>0
                    AND a.frameRateNum>0 AND a.frameRateDen>0
                    AND a.fingerprint IS NOT NULL
                    AND NOT EXISTS(SELECT 1 FROM activeRecoveredClip r WHERE r.partialAssetID=a.id)
                    AND (NOT EXISTS(SELECT 1 FROM transcriptSegment t WHERE t.assetID=a.id)
                         OR EXISTS(SELECT 1 FROM projectDialogueReceipt r WHERE r.assetID=a.id))
                    AND (EXISTS(SELECT 1 FROM proxy p WHERE p.assetID=a.id AND p.status='ready' AND p.mismatch IS NULL)
                         OR \(matchesRoot))
                """, arguments: StatementArguments([assetID,assetID] + sourceRoots.map { Self.folderPrefix($0) }))
        }
        let now = Date()
        return try db.write { db in
            var count = 0
            for asset in assets {
                guard let revision = asset.editorSourceRevision else { continue }
                try db.execute(sql: """
                    INSERT INTO dialogueJob(projectID,assetID,revision,attempt,duration,state,nextAttempt)
                    VALUES(?,?,?,?,?,'queued',?)
                    ON CONFLICT(projectID,assetID) DO UPDATE SET
                        revision=excluded.revision,attempt=excluded.attempt,duration=excluded.duration,
                        state='queued',detail=NULL,nextAttempt=excluded.nextAttempt
                    WHERE dialogueJob.revision<>excluded.revision
                       OR (? AND dialogueJob.state IN ('failed','partial','waiting'))
                    """, arguments: [projectID, asset.id, revision, UUID().uuidString, asset.durationSeconds, now, retryFailures])
                count += db.changesCount
            }
            return count
        }
    }

    func resume(registry: StudioProjects) {
        Task(priority: .utility) { await runner.resume(self, registry: registry) }
    }

    fileprivate static func folderPrefix(_ path: String) -> String { path == "/" ? "/" : path + "/" }

    fileprivate func nextAttempt() throws -> Date? {
        try db.read { db in
            try Date.fetchOne(db, sql: "SELECT MIN(nextAttempt) FROM dialogueJob WHERE state IN ('queued','waiting')")
        }
    }

    fileprivate func claim() throws -> DialogueJob? {
        let now = Date()
        return try db.write { db in
            guard let job = try DialogueJob.fetchOne(db, sql: """
                SELECT projectID,assetID,revision,attempt FROM dialogueJob
                WHERE state IN ('queued','waiting') AND nextAttempt<=?
                ORDER BY CASE state WHEN 'queued' THEN 0 ELSE 1 END,duration,nextAttempt,rowid LIMIT 1
                """, arguments: [now]) else { return nil }
            try db.execute(sql: """
                UPDATE dialogueJob SET state='running',detail=NULL
                WHERE projectID=? AND assetID=? AND attempt=?
                """, arguments: [job.projectID, job.assetID, job.attempt])
            return job
        }
    }

    fileprivate func postponePending(_ message: String) throws {
        try db.write { db in
            try db.execute(sql: """
                UPDATE dialogueJob SET state='waiting',detail=?,nextAttempt=?
                WHERE state IN ('queued','waiting') AND nextAttempt<=?
                """, arguments: [message, Date().addingTimeInterval(Self.retryDelay), Date()])
        }
    }

    fileprivate func finish(_ job: DialogueJob, result: ClipStatus?) throws {
        try db.write { db in
            if let result {
                let next = result.state == "waiting" ? Date().addingTimeInterval(Self.retryDelay) : Date()
                try db.execute(sql: """
                    UPDATE dialogueJob SET state=?,detail=?,nextAttempt=?
                    WHERE projectID=? AND assetID=? AND attempt=?
                    """, arguments: [result.state, result.detail, next, job.projectID, job.assetID, job.attempt])
            } else {
                try db.execute(sql: """
                    DELETE FROM dialogueJob WHERE projectID=? AND assetID=? AND attempt=?
                    """, arguments: [job.projectID, job.assetID, job.attempt])
            }
        }
    }
}

private actor DialogueRunner {
    private let engine: ProjectTranscription.Engine
    private var active = false
    private var requestedPermission = false
    private var wakeup: Task<Void, Never>?
    private var dirtyProjects: Set<String> = []
    private var lastBackup: [String: Date] = [:]

    init(engine: ProjectTranscription.Engine) {
        self.engine = engine
    }

    func resume(_ queue: ProjectTranscription, registry: StudioProjects) async {
        guard !active else { return }
        wakeup?.cancel()
        wakeup = nil
        active = true
        defer {
            active = false
            schedule(queue, registry: registry)
        }
        do {
            guard let next = try queue.nextAttempt(), next <= Date() else { return }
            let locale = UserDefaults.standard.string(forKey: "dialogueLanguage").flatMap {
                $0.isEmpty ? nil : Locale(identifier: $0)
            } ?? .current
            let prompt = !requestedPermission
            requestedPermission = true
            do {
                try await engine.prepare(locale, prompt)
            } catch {
                let message = (error as? AnalysisError)?.localizedDescription ?? "Preparing the on-device speech model."
                try queue.postponePending(message)
                return
            }
            while !HostQuiesce.isStopping, let job = try queue.claim() {
                do {
                    let result = try await HostQuiesce.during {
                        try await Self.perform(job, registry: registry, engine: engine, locale: locale)
                    }
                    try queue.finish(job, result: result.status)
                    if result.saved { dirtyProjects.insert(job.projectID) }
                } catch {
                    // Quitting: the clip stays claimed and is transcribed again at the next launch.
                    if HostQuiesce.isStopping { return }
                    try queue.finish(job, result: .init(state: "failed", detail: "Could not read the registered media or recognize its dialogue."))
                }
                // Let interactive media reads run between clips.
                try? await Task.sleep(for: .milliseconds(200))
            }
        } catch {
            NSLog("S.A.M. dialogue queue could not update its catalog: %@", error.localizedDescription)
        }
    }

    private func schedule(_ queue: ProjectTranscription, registry: StudioProjects) {
        let now = Date()
        for id in dirtyProjects where registry.automaticTranscription &&
            now.timeIntervalSince(lastBackup[id] ?? .distantPast) >= 300 {
            dirtyProjects.remove(id)
            lastBackup[id] = now
            Task.detached(priority: .utility) { registry.backupManagedProject(id) }
        }
        let nextJob = try? queue.nextAttempt()
        let nextBackup = registry.automaticTranscription ? dirtyProjects.compactMap {
            lastBackup[$0]?.addingTimeInterval(300)
        }.min() : nil
        guard let due = [nextJob, nextBackup].compactMap({ $0 }).min() else { return }
        wakeup = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(max(due.timeIntervalSinceNow, 1))) } catch { return }
            guard let self else { return }
            await self.resume(queue, registry: registry)
        }
    }

    private struct Outcome {
        let status: ProjectTranscription.ClipStatus?
        let saved: Bool
    }

    /// Only files registered under this project's scan roots can substitute for an editorial proxy.
    /// The descriptor check prevents linking a project into another folder via a symlink.
    private static func scannedOriginal(_ asset: Asset, projectID: String,
                                        registry: StudioProjects) throws -> RemoteAPI.ServablePath? {
        let folders = try registry.sources(projectID)
        guard folders.contains(where: {
            $0.status != "Removing" && asset.sourcePath.hasPrefix(ProjectTranscription.folderPrefix($0.path))
        }) else { return nil }
        let path = asset.sourcePath
        let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        // An original that no longer opens on shared storage would leave this thread, and S.A.M., stuck.
        guard SourceProbe.opens(physical) else { return nil }
        let fd = open(physical, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size == asset.fileSize else { return nil }
        let modified = Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1e9
        guard try registry.scannedFileMatches(asset, modified: modified),
              SourceFingerprint.compute(path: physical) == asset.fingerprint else { return nil }
        return RemoteAPI.ServablePath(path: physical, size: UInt64(metadata.st_size),
                                      modified: modified.bitPattern, inode: metadata.st_ino)
    }

    private static func perform(_ job: DialogueJob, registry: StudioProjects, engine: ProjectTranscription.Engine,
                                locale: Locale) async throws -> Outcome {
        let project = try registry.project(job.projectID)
        let catalog = try registry.catalog(job.projectID)
        let waiting = Outcome(status: .init(state: "waiting", detail: "Waiting for a verified proxy or readable registered source."), saved: false)
        guard let asset = try catalog.asset(id: job.assetID), asset.editorSourceRevision == job.revision else {
            return Outcome(status: nil, saved: false)
        }
        let roots = project.proxyRoots(ingest: ProjectIngestService(), fallback: []).map(RemoteAPI.canonical)
        let proxies = try catalog.proxies(forAsset: asset.id).sorted(by: RemoteAPI.preferredProxy)
        let preferred = proxies.lazy.compactMap { proxy in
            RemoteAPI.servable(proxy, in: catalog, roots: roots).map { (proxy, $0) }
        }.first { $0.1.size > 0 && FileManager.default.isReadableFile(atPath: $0.1.path) }
        guard let file = try preferred?.1 ?? scannedOriginal(asset, projectID: job.projectID, registry: registry) else { return waiting }
        let proxy = preferred?.0

        if let prior = try await catalog.db.read({ db in
            try ProjectTranscription.ClipStatus.fetchOne(db, sql: """
                SELECT state,detail FROM projectDialogueReceipt WHERE assetID=? AND revision=? AND attempt=?
                """, arguments: [asset.id, job.revision, job.attempt])
        }) { return Outcome(status: prior, saved: true) }

        let speech: Transcription
        do {
            speech = try await engine.transcribe(URL(fileURLWithPath: file.path), asset.id, locale)
        } catch AnalysisError.noAudio {
            speech = Transcription.noDialogue
        } catch AnalysisError.speechNotAuthorized {
            return Outcome(status: .init(state: "waiting", detail: "Speech Recognition permission is required on SAM HOST."), saved: false)
        } catch AnalysisError.onDeviceSpeechUnavailable {
            return Outcome(status: .init(state: "waiting", detail: "On-device speech recognition is unavailable for this language."), saved: false)
        }
        let currentFile: RemoteAPI.ServablePath?
        if let proxy { currentFile = RemoteAPI.servable(proxy, in: catalog, roots: roots) }
        else { currentFile = try scannedOriginal(asset, projectID: job.projectID, registry: registry) }
        guard currentFile?.posterRevision == file.posterRevision, currentFile?.path == file.path else { return waiting }

        let segments = speech.segments.filter {
            $0.assetID == asset.id && $0.startSeconds.isFinite && $0.endSeconds.isFinite &&
                $0.startSeconds >= 0 && $0.startSeconds < asset.durationSeconds && $0.endSeconds > $0.startSeconds &&
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.map { row in
            var clipped = row
            clipped.endSeconds = min(asset.durationSeconds, clipped.endSeconds)
            return clipped
        }
        let result: ProjectTranscription.ClipStatus
        if speech.failedStretches > 0 {
            result = segments.isEmpty ? .init(state: "failed", detail: "Speech recognition could not complete this clip.")
                : .init(state: "partial", detail: "Some dialogue could not be recognized.")
        } else {
            result = .init(state: segments.isEmpty ? "noDialogue" : "completed", detail: nil)
        }

        let committed = try await catalog.db.write { db -> ProjectTranscription.ClipStatus? in
            guard let current = try Asset.fetchOne(db, key: asset.id),
                  current.editorSourceRevision == job.revision, current.durationFrames == asset.durationFrames,
                  current.frameRate == asset.frameRate, current.fileSize == asset.fileSize,
                  proxy != nil || current.sourcePath == asset.sourcePath else { return nil }
            if let proxy, try ProxyRecord.fetchOne(db, key: proxy.id) != proxy { return nil }
            if result.state == "failed" {
                // Keep an earlier partial or manually supplied transcript available after a failed retry.
                return result
            }
            let generated = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM projectDialogueReceipt WHERE assetID=?)
                """, arguments: [asset.id]) == true
            let existing = try TranscriptSegment.filter(Column("assetID") == asset.id).fetchCount(db)
            if !generated && existing > 0 { return .init(state: "completed", detail: nil) }
            try Catalog.replaceTranscript(db, assetID: asset.id, with: segments)
            try db.execute(sql: """
                INSERT OR REPLACE INTO projectDialogueReceipt(assetID,revision,attempt,state,detail)
                VALUES(?,?,?,?,?)
                """, arguments: [asset.id, job.revision, job.attempt, result.state, result.detail])
            return result
        }
        guard let committed else { return waiting }
        return Outcome(status: committed, saved: committed.state != "failed")
    }
}
#endif

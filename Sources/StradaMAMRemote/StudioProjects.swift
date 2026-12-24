#if os(macOS)
import Darwin
import Foundation
import GRDB
import StradaMAMCore
import StradaMAMMedia

public enum ProjectRole: String, Codable, Sendable { case viewer, editor }

enum ProjectError: LocalizedError {
    case invalid, missing, busy, folder, duplicate, nameChanged
    var errorDescription: String? {
        switch self {
        case .invalid: return "Enter a valid name or selection."
        case .missing: return "Project or source folder unavailable."
        case .busy: return "Wait for the active project operation to finish."
        case .folder: return "Choose a readable, mounted folder on the studio host."
        case .nameChanged: return "The project was renamed in another window. Reload Project Settings to see its current name."
        case .duplicate: return "A project with this customer and name already exists."
        }
    }
}

struct StudioProject: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "project"
    let id, name, customer: String
    var shareOriginals = false
    var managedPreviewRoot: String?
    var previewBackupNote: String?
    var indexFacesAutomatically = false
}
struct ProjectFolderResult: Codable, Sendable {
    let path: String
    let status: String
    let message: String
}

struct ProjectSource: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "source"
    let id, projectID, path: String
    var status = "Ready to scan"
    var listed = 0
    var skipped = 0
    var elapsed: Double = 0
    var firstClip: Double?
    var discovered: Int?
    var discoveredFolders: Int?
    var discoverySeconds: Double?
    var scanPhase: String?
    var pendingPosters: Int?
}

// The registry holds owner settings. Only the project catalog is handed to a member's API.
final class StudioProjects: @unchecked Sendable {
    let directory: URL
    private let db: DatabaseQueue
    let browserPlayback: BrowserPlayback
    let previews: ProjectPreviews
    let transcription: ProjectTranscription
    let automaticTranscription: Bool
    let mediaStatus = ProjectMediaStatus()
    private let shared: Catalog
    private let studio: Catalog
    private let library: MediaLibrary
    private let lock = NSLock()
    private var faceScanners: [String: StudioCast] = [:]
    private var faceIndexRunning = false
    private var lastFaceIndexProject: String?

    func faceScanner(for projectID: String, using studio: StudioCast) -> StudioCast {
        lock.withLock {
            if let existing = faceScanners[projectID] { return existing }
            let scanner = studio.projectScanner()
            faceScanners[projectID] = scanner
            return scanner
        }
    }

    func enableFaceIndexing(_ projectID: String) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE project SET indexFacesAutomatically=1 WHERE id=?", arguments: [projectID])
            guard db.changesCount == 1 else { throw ProjectError.missing }
        }
    }

    func indexPendingFaces(using studio: StudioCast, fallbackRoot: String) async throws -> Bool {
        guard lock.withLock({
            guard !faceIndexRunning else { return false }
            faceIndexRunning = true
            return true
        }) else { return false }
        defer { lock.withLock { faceIndexRunning = false } }

        let enabled = try await db.read {
            try StudioProject.filter(Column("indexFacesAutomatically") == true).order(Column("id")).fetchAll($0)
        }
        guard !enabled.isEmpty else { return false }
        let after = lock.withLock { lastFaceIndexProject ?? "" }
        let start = enabled.firstIndex { $0.id > after } ?? enabled.startIndex
        let ingest = ProjectIngestService()
        // Round robin, one sampled batch at a time. The scanner checkpoints each proxy revision.
        for project in enabled[start...] + enabled[..<start] {
            try Task.checkCancellation()
            do {
                let scanner = faceScanner(for: project.id, using: studio)
                let roots = project.proxyRoots(ingest: ingest, fallback: [fallbackRoot]).map(RemoteAPI.canonical)
                if try await scanner.indexPending(catalog: catalog(project.id), roots: roots) {
                    lock.withLock { lastFaceIndexProject = project.id }
                    return true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                NSLog("S.A.M. face indexing for %@ will retry: %@", project.id, error.localizedDescription)
            }
        }
        return false
    }

    private var catalogs: [String: Catalog] = [:]
    private var recoveryScheduled = false
    private static let waitingForSource = "Waiting for source · resumes automatically"

    init(directory: URL, studio: Catalog, automaticTranscription: Bool = false,
         transcriptionEngine: ProjectTranscription.Engine = .onDevice) throws {
        self.directory = directory
        self.automaticTranscription = automaticTranscription
        browserPlayback = BrowserPlayback(directory: directory.appendingPathComponent("Browser Playback"))
        self.studio = studio
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var configuration = Configuration()
        configuration.journalMode = .wal
        configuration.busyMode = .timeout(15)
        db = try DatabaseQueue(path: directory.appendingPathComponent("Projects.sqlite").path, configuration: configuration)
        previews = try ProjectPreviews(database: db)
        transcription = try ProjectTranscription(database: db, engine: transcriptionEngine)
        shared = try Catalog(path: directory.appendingPathComponent("Source metadata.sqlite").path)
        library = MediaLibrary(catalog: shared, tools: FFmpegTools.locate(), storageRoot: directory.path, pipelines: [.software])
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS project(id TEXT PRIMARY KEY, name TEXT NOT NULL COLLATE NOCASE,
                    customer TEXT NOT NULL COLLATE NOCASE, UNIQUE(customer, name));
                CREATE TABLE IF NOT EXISTS source(id TEXT PRIMARY KEY, projectID TEXT NOT NULL REFERENCES project(id),
                    path TEXT NOT NULL, status TEXT NOT NULL, listed INTEGER NOT NULL, skipped INTEGER NOT NULL,
                    elapsed DOUBLE NOT NULL, firstClip DOUBLE, UNIQUE(projectID,path));
                CREATE TABLE IF NOT EXISTS scanFile(
                    sourceID TEXT NOT NULL REFERENCES source(id) ON DELETE CASCADE,
                    path TEXT NOT NULL, sharedID TEXT, localID TEXT, PRIMARY KEY(sourceID,path));
                CREATE INDEX IF NOT EXISTS scanFilePhase ON scanFile(sourceID,localID,path);
                UPDATE source SET status='Scanning' WHERE status='Interrupted · click Scan to retry';
                """)
            let columns = try db.columns(in: "source").map(\.name)
            if try !db.columns(in: "project").contains(where: { $0.name == "shareOriginals" }) {
                try db.alter(table: "project") { $0.add(column: "shareOriginals", .boolean).notNull().defaults(to: false) }
            }
            let projectColumns = try db.columns(in: "project").map(\.name)
            if !projectColumns.contains("indexFacesAutomatically") {
                try db.alter(table: "project") { $0.add(column: "indexFacesAutomatically", .boolean).notNull().defaults(to: false) }
            }
            for column in ["managedPreviewRoot","previewBackupNote"] where !projectColumns.contains(column) {
                try db.alter(table: "project") { $0.add(column: column, .text) }
            }
            try db.alter(table: "source") { table in
                if !columns.contains("scanPhase") { table.add(column: "scanPhase", .text) }
                if !columns.contains("pendingPosters") { table.add(column: "pendingPosters", .integer) }
                if !columns.contains("discovered") { table.add(column: "discovered", .integer) }
                if !columns.contains("discoverySeconds") { table.add(column: "discoverySeconds", .double) }
                if !columns.contains("discoveredFolders") { table.add(column: "discoveredFolders", .integer) }
            }
        }
        try shared.db.write { try $0.execute(sql: "CREATE TABLE IF NOT EXISTS fileStamp(path TEXT PRIMARY KEY, size INTEGER, modified DOUBLE)") }
        // Complete interrupted removals before opening the host or resuming previews.
        let pending = try db.read { try ProjectSource.filter(Column("status") == "Removing").fetchAll($0) }
        for source in pending { _ = try finishRemoval(source, catalog: catalog(source.projectID)) }
        if try previews.hasPending() { previews.resume(registry: self) }
        // Projects scanned before folder bins existed get them now, from what is already catalogued.
        // This runs before scans resume and before anything else opens the catalogues, so nothing
        // races it; it only reads clip paths, so it is quick.
        do {
            for project in try projects() {
                let target = try catalog(project.id)
                for source in try sources(project.id) where source.scanPhase == nil && source.status != "Removing" {
                    try target.syncFolderBins(root: source.path)
                }
            }
        } catch {
            NSLog("S.A.M. could not build folder bins: %@", error.localizedDescription)
        }
        try resumeScans()
        // Regularly: catalogue and proxy media copied into the projects' folders since the last look.
        NewFootageWatch.start(self)
        if automaticTranscription {
            Task.detached(priority: .utility) { [self] in
                do {
                    for project in try projects() {
                        do {
                            try transcription.enqueue(projectID: project.id, catalog: catalog(project.id),
                                                      sourceRoots: sources(project.id).map(\.path))
                        }
                        catch { NSLog("S.A.M. dialogue backlog for %@: %@", project.id, error.localizedDescription) }
                    }
                } catch {
                    NSLog("S.A.M. dialogue backlog could not list projects: %@", error.localizedDescription)
                }
                transcription.resume(registry: self)
            }
        }
    }

    @discardableResult
    func queueProjectTranscription(_ id: String, retryFailures: Bool = false) throws -> Int {
        let count = try transcription.enqueue(projectID: id, catalog: catalog(id),
                                              sourceRoots: sources(id).map(\.path), retryFailures: retryFailures)
        transcription.resume(registry: self)
        return count
    }

    func queueTranscriptionForPublishedProxy(projectID: String, assetID: String, catalog: Catalog) {
        guard automaticTranscription else { return }
        do {
            try transcription.enqueue(projectID: projectID, catalog: catalog, assetID: assetID)
            transcription.resume(registry: self)
        } catch {
            NSLog("S.A.M. could not queue dialogue for %@: %@", assetID, error.localizedDescription)
        }
    }

    func projects() throws -> [StudioProject] {
        try db.read { try StudioProject.order(Column("customer"), Column("name")).fetchAll($0) }
    }
    func project(_ id: String) throws -> StudioProject {
        guard let value = try db.read({ try StudioProject.fetchOne($0, key: id) }) else { throw ProjectError.missing }
        return value
    }
    private func projectName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 160, !name.contains("\0") else { throw ProjectError.invalid }
        return name
    }
    func create(name: String, customer: String) throws -> StudioProject {
        let value = StudioProject(id: newID(), name: try projectName(name),
                                  customer: customer.trimmingCharacters(in: .whitespacesAndNewlines))
        guard value.customer.count <= 160 else { throw ProjectError.invalid }
        try db.write { db in
            guard try StudioProject.filter(Column("name") == value.name && Column("customer") == value.customer).fetchCount(db) == 0 else { throw ProjectError.duplicate }
            try value.insert(db)
        }
        return value
    }
    func rename(_ id: String, from previous: String, to value: String) throws -> String {
        let name = try projectName(value)
        return try db.write { db in
            guard let project = try StudioProject.fetchOne(db, key: id) else { throw ProjectError.missing }
            if project.name == name { return project.name }
            guard project.name == previous else { throw ProjectError.nameChanged }
            guard try StudioProject.filter(Column("id") != id && Column("customer") == project.customer && Column("name") == name).fetchCount(db) == 0 else {
                throw ProjectError.duplicate
            }
            try db.execute(sql: "UPDATE project SET name=? WHERE id=?", arguments: [name, id])
            return name
        }
    }
    func sources(_ id: String) throws -> [ProjectSource] {
        try db.read { try ProjectSource.filter(Column("projectID") == id).order(Column("path")).fetchAll($0) }
    }
    @discardableResult
    func removeFolder(_ sourceID: String, from projectID: String) throws -> Int {
        let target = try catalog(projectID)
        let source = try db.write { db -> ProjectSource in
            guard var source = try ProjectSource.filter(Column("id") == sourceID && Column("projectID") == projectID).fetchOne(db)
            else { throw ProjectError.missing }
            guard source.status != "Scanning" else { throw ProjectError.busy }
            let kept = try Self.otherPrefixes(source, in: db)
            let running = try String.fetchAll(db, sql: "SELECT assetID FROM previewJob WHERE projectID=? AND state='running'", arguments: [projectID])
            for id in running {
                if let path = try target.asset(id: id)?.sourcePath, path.hasPrefix(Self.folderPrefix(source.path)),
                   !kept.contains(where: { path.hasPrefix($0) }) { throw ProjectError.busy }
            }
            source.status = "Removing"
            try source.update(db)
            return source
        }
        let count = try finishRemoval(source, catalog: target)
        if try previews.hasPending() { previews.resume(registry: self) }
        return count
    }

    private static func folderPrefix(_ path: String) -> String { path == "/" ? "/" : path + "/" }

    private static func otherPrefixes(_ source: ProjectSource, in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT path FROM source WHERE projectID=? AND id<>?",
                            arguments: [source.projectID, source.id]).map(folderPrefix)
    }

    private func finishRemoval(_ source: ProjectSource, catalog: Catalog) throws -> Int {
        let removed = try pruneRemovedSource(source, catalog: catalog)
        // The folder's bins go with it. A folder that is also inside another of the project's
        // sources keeps its place in that source's bins, so those are rebuilt.
        try catalog.removeFolderBins(root: source.path)
        for other in try sources(source.projectID) where other.id != source.id && other.scanPhase == nil {
            try catalog.syncFolderBins(root: other.path)
        }
        return removed
    }

    private func pruneRemovedSource(_ source: ProjectSource, catalog: Catalog) throws -> Int {
        // Keep source configuration stable until project references and preview jobs are pruned.
        // If the registry commit is interrupted, the Removing marker makes this safe to replay.
        try db.write { registry in
            guard try ProjectSource.fetchOne(registry, key: source.id)?.status == "Removing" else { return 0 }
            let kept = try Self.otherPrefixes(source, in: registry)
            let jobs = try String.fetchAll(registry, sql: """
                SELECT assetID FROM previewJob WHERE projectID=?
                UNION SELECT assetID FROM dialogueJob WHERE projectID=?
                """, arguments: [source.projectID, source.projectID])
            let (removed, missingJobs) = try catalog.db.write { db in
                try db.execute(sql: "CREATE TEMP TABLE detachedSourceAsset(id TEXT PRIMARY KEY, path TEXT NOT NULL)")
                try db.execute(sql: "INSERT INTO detachedSourceAsset SELECT id,sourcePath FROM asset WHERE instr(sourcePath,?)=1",
                               arguments: [Self.folderPrefix(source.path)])
                for prefix in kept {
                    try db.execute(sql: "DELETE FROM detachedSourceAsset WHERE instr(path,?)=1", arguments: [prefix])
                }
                // The virtual full-text index has no foreign key. Other clip metadata cascades.
                try db.execute(sql: "DELETE FROM searchIndex WHERE assetID IN (SELECT id FROM detachedSourceAsset)")
                try db.execute(sql: "DELETE FROM asset WHERE id IN (SELECT id FROM detachedSourceAsset)")
                let count = db.changesCount
                if count > 0 {
                    try db.execute(sql: "INSERT OR REPLACE INTO catalogSetting(key,value) VALUES('sourceRemovalRevision',?)", arguments: [newID()])
                }
                try db.execute(sql: "DROP TABLE detachedSourceAsset")
                let missing = try jobs.filter { try !Asset.exists(db, key: $0) }
                return (count, missing)
            }
            for id in missingJobs {
                try registry.execute(sql: "DELETE FROM previewJob WHERE projectID=? AND assetID=?", arguments: [source.projectID, id])
                try registry.execute(sql: "DELETE FROM dialogueJob WHERE projectID=? AND assetID=?", arguments: [source.projectID, id])
            }
            try source.delete(registry)
            return removed
        }
    }

    func setOriginalSharing(_ enabled: Bool, project id: String) throws {
        try db.write { try $0.execute(sql: "UPDATE project SET shareOriginals=? WHERE id=?", arguments: [enabled,id]) }
    }

    func setPreviewRoot(_ url: URL, project id: String) throws {
        let jobs = try previews.status(id)
        guard jobs.running == 0 && jobs.queued == 0 else { throw ProjectError.busy }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard path != "/", (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
              FileManager.default.isWritableFile(atPath: path) else { throw ProjectError.folder }
        for source in try sources(id) {
            guard path != source.path, !path.hasPrefix(source.path + "/"), !source.path.hasPrefix(path + "/") else { throw ProjectError.folder }
        }
        try db.write { try $0.execute(sql: "UPDATE project SET managedPreviewRoot=? WHERE id=?", arguments: [path,id]) }
    }

    /// A project with no proxy folder gets its own on SAM_CACHE, so every project can have proxies made.
    /// Returns nil when SAM_CACHE is not mounted or the folder cannot be made; nothing existing is changed.
    func ensurePreviewRoot(_ project: StudioProject) throws -> String? {
        if let root = project.managedPreviewRoot { return root }
        let fm = FileManager.default, base = URL(fileURLWithPath: "/Volumes/SAM_CACHE/Projects")
        guard fm.mountedVolumeURLs(includingResourceValuesForKeys: nil)?.contains(where: { $0.path == "/Volumes/SAM_CACHE" }) == true else { return nil }
        let cleaned = String(project.name.map { "/:\\".contains($0) || $0.isNewline ? "-" : $0 }).trimmingCharacters(in: .whitespaces)
        let taken = Set(try projects().compactMap(\.managedPreviewRoot))
        var name = cleaned.isEmpty || cleaned.hasPrefix(".") ? "Project" : cleaned
        // Another project may already keep its proxies under this name; never share a folder.
        if taken.contains(base.appendingPathComponent(name).appendingPathComponent("Proxies").path) { name += " " + String(project.id.prefix(8)) }
        let folder = base.appendingPathComponent(name).appendingPathComponent("Proxies")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try setPreviewRoot(folder, project: project.id)
        } catch {
            NSLog("S.A.M. could not create a proxy folder for %@: %@", project.name, error.localizedDescription)
            return nil
        }
        return try self.project(project.id).managedPreviewRoot
    }

    func backupManagedProject(_ id: String) {
        do {
            guard let root = try project(id).managedPreviewRoot else { return }
            let url = URL(fileURLWithPath: root)
            guard (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else { throw ProjectError.folder }
            let backups = url.appendingPathComponent("Catalog Backups")
            if !FileManager.default.fileExists(atPath: backups.path) { try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: false) }
            let saved = try backup(id, to: backups)
            pruneBackups(of: id, in: backups, keeping: Self.keptAutomaticBackups)
            try db.write { try $0.execute(sql: "UPDATE project SET previewBackupNote=? WHERE id=?", arguments: [saved.path,id]) }
        } catch {
            try? db.write { try $0.execute(sql: "UPDATE project SET previewBackupNote=? WHERE id=?", arguments: ["Backup needs attention: " + error.localizedDescription,id]) }
        }
    }

    /// Automatic backups beside a project's proxies: the newest few are kept, so they never fill the volume.
    static let keptAutomaticBackups = 3

    /// Removes this project's older automatic backups. Only folders whose Project.json names this project are touched.
    func pruneBackups(of id: String, in folder: URL, keeping kept: Int) {
        struct Description: Decodable { struct Project: Decodable { let id: String }; let project: Project }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                                        options: [.skipsHiddenFiles]) else { return }
        let ours = entries.filter { url in
            guard url.lastPathComponent.hasPrefix("SAM-Project-"),
                  let data = try? Data(contentsOf: url.appendingPathComponent("Project.json")),
                  let description = try? JSONDecoder().decode(Description.self, from: data) else { return false }
            return description.project.id == id
        }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for old in ours.dropFirst(kept) {
            try? fm.removeItem(at: old)
            try? fm.removeItem(at: folder.appendingPathComponent("._" + old.lastPathComponent))
        }
    }

    func scannedFileMatches(_ asset: Asset, modified: Double) throws -> Bool {
        try shared.db.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM fileStamp s JOIN asset a ON a.sourcePath=s.path
                    WHERE s.path=? AND s.size=? AND ABS(s.modified-?) < 0.00001 AND a.fingerprint IS ?)
                """, arguments: [asset.sourcePath,asset.fileSize,modified,asset.fingerprint]) == true
        }
    }
    func isScanning(_ projectID: String) throws -> Bool {
        try db.read { db in
            try ProjectSource.filter(Column("projectID") == projectID && Column("status") == "Scanning").fetchCount(db) > 0
        }
    }
    /// Each selection is reported independently. Existing sources are never replaced or removed.
    func addFolders(_ urls: [URL], to id: String) throws -> [ProjectFolderResult] {
        _ = try project(id)
        var known = Set(try sources(id).map(\.path))
        var results: [ProjectFolderResult] = []
        for url in urls {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            if known.contains(path) {
                results.append(ProjectFolderResult(path: path, status: "existing", message: "Already in this project"))
                continue
            }
            do {
                try addFolder(url, to: id)
                known.insert(path)
                results.append(ProjectFolderResult(path: path, status: "added", message: "Added; ready to scan"))
            } catch let error as ProjectError {
                results.append(ProjectFolderResult(path: path, status: "failed", message: error.localizedDescription))
            }
        }
        return results
    }

    func addFolder(_ url: URL, to id: String) throws {
        _ = try project(id)
        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        guard url.isFileURL, (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              FileManager.default.isReadableFile(atPath: root.path) else { throw ProjectError.folder }
        let source = ProjectSource(id: newID(), projectID: id, path: root.path)
        try db.write { try source.insert($0, onConflict: .ignore) }
    }
    func catalog(_ id: String) throws -> Catalog {
        _ = try project(id)
        lock.lock(); defer { lock.unlock() }
        if let existing = catalogs[id] { return existing }
        let catalog = try Catalog(path: directory.appendingPathComponent(id + ".sqlite").path)
        catalogs[id] = catalog
        return catalog
    }
    private static let backupScratch = "sam-project-backup-"

    /// Quitting mid-backup leaves its local copy behind. The name carries the process that made it, so a copy
    /// is removed only once that process is gone.
    static func clearBackupLeftovers(in folder: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(backupScratch) {
            guard let owner = name.dropFirst(backupScratch.count).split(separator: "-").first.flatMap({ pid_t($0) }), owner > 0,
                  kill(owner, 0) != 0, errno == ESRCH else { continue }
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // Create and verify a SQLite online snapshot locally, then publish the completed bundle on the chosen storage.
    func backup(_ id: String, to destination: URL) throws -> URL {
        struct Description: Codable { let project: StudioProject; let sources: [ProjectSource] }
        let fm = FileManager.default
        let unique = newID()
        Self.clearBackupLeftovers(in: fm.temporaryDirectory)
        let local = fm.temporaryDirectory
            .appendingPathComponent("\(Self.backupScratch)\(ProcessInfo.processInfo.processIdentifier)-" + unique, isDirectory: true)
        let staging = destination.appendingPathComponent(".sam-backup-" + unique, isDirectory: true)
        let output = destination.appendingPathComponent("SAM-Project-" + unique, isDirectory: true)
        try fm.createDirectory(at: local, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: local); try? fm.removeItem(at: staging) }
        let dbPath = local.appendingPathComponent("Catalog.sqlite").path
        let snapshot = try DatabaseQueue(path: dbPath)
        try catalog(id).db.backup(to: snapshot)
        guard try snapshot.read({ try String.fetchOne($0, sql: "PRAGMA quick_check") }) == "ok" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try snapshot.close()
        // A full volume hangs writers on network storage: leave room rather than start a copy that cannot finish.
        let needed = Int64((try? fm.attributesOfItem(atPath: dbPath)[.size] as? Int64) ?? 0) * 2 + 1_000_000_000
        if let free = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) < needed {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let description = try Description(project: project(id), sources: sources(id))
        try JSONEncoder().encode(description).write(to: local.appendingPathComponent("Project.json"))
        try fm.copyItem(at: local, to: staging)
        try fm.moveItem(at: staging, to: output)
        return output
    }
    // An OS lock releases on process exit, including a crash. A second host opening the same
    // registry must never advance the same checkpoint or reset an active source.
    private func scanLease() throws -> FileHandle {
        let fd = open(directory.appendingPathComponent("scan.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ProjectError.busy }
        return handle
    }

    /// Scans a whole source folder, or only `newFiles` when the folder was scanned before and these have arrived since.
    func startScan(project id: String, sourceID: String, newFiles: [String]? = nil) throws {
        let lease = try scanLease()
        try db.write { db in
            guard var source = try ProjectSource.fetchOne(db, key: sourceID), source.projectID == id else { throw ProjectError.missing }
            guard source.status != "Removing" else { throw ProjectError.busy }
            let idle = source.status != Self.waitingForSource && source.status != "Scanning"
            if idle, let newFiles, source.scanPhase == nil, let known = source.discovered {
                source.scanPhase = "metadata"
                source.discovered = known + newFiles.count
                try db.execute(sql: "DELETE FROM scanFile WHERE sourceID=?", arguments: [sourceID])
                for path in newFiles {
                    try db.execute(sql: "INSERT OR IGNORE INTO scanFile(sourceID,path) VALUES(?,?)", arguments: [sourceID, path])
                }
            } else if idle {
                source = ProjectSource(id: source.id, projectID: id, path: source.path)
                source.scanPhase = "discovery"
                try db.execute(sql: "DELETE FROM scanFile WHERE sourceID=?", arguments: [sourceID])
            }
            source.status = "Scanning"
            try source.update(db)
        }
        runScans([sourceID], lease: lease)
    }

    private func resumeScans() throws {
        let pending = try db.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM source WHERE status IN ('Scanning',?) ORDER BY rowid",
                                arguments: [Self.waitingForSource])
        }
        guard !pending.isEmpty else { return }
        do { runScans(pending, lease: try scanLease()) }
        catch ProjectError.busy { scheduleScanRecovery() }
    }

    private func scheduleScanRecovery() {
        let scheduled = lock.withLock {
            guard !recoveryScheduled else { return false }
            recoveryScheduled = true
            return true
        }
        guard scheduled else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.recoveryScheduled = false }
            try? self.resumeScans()
        }
    }

    private func runScans(_ ids: [String], lease: FileHandle) {
        Task.detached(priority: .utility) {
            defer {
                try? lease.close()
                self.scheduleScanRecovery()
            }
            for id in ids {
                do {
                    guard let source = try await self.db.write({ db -> ProjectSource? in
                        guard var source = try ProjectSource.fetchOne(db, key: id),
                              ["Scanning", Self.waitingForSource].contains(source.status) else { return nil }
                        source.status = "Scanning"
                        try source.update(db)
                        return source
                    }) else { continue }
                    let target = try self.catalog(source.projectID)
                    try await HostQuiesce.during { try await self.scan(source, into: target) }
                } catch is HostQuiesce.Stopping {
                    // S.A.M. is quitting. The source stays "Scanning" and resumes at the next launch.
                    return
                } catch let error as DatabaseError where [.SQLITE_BUSY, .SQLITE_LOCKED].contains(error.resultCode) {
                    // The uncommitted file is still pending. Retry after other readers/writers finish.
                    continue
                } catch {
                    try? await self.db.write { db in
                        try db.execute(sql: "UPDATE source SET status=? WHERE id=? AND status='Scanning'",
                                       arguments: ["Stopped · " + error.localizedDescription, id])
                    }
                }
            }
        }
    }

    private struct ScanFile: FetchableRecord, Decodable {
        let path: String
        let sharedID, localID: String?
    }

    private static func isGeneratedDirectory(_ name: String) -> Bool {
        ["proxies", "thumbnails"].contains(name.lowercased())
    }

    private static func isGeneratedMedia(_ path: String, within prefix: String) -> Bool {
        path.dropFirst(prefix.count).split(separator: "/").dropLast().contains { isGeneratedDirectory(String($0)) }
    }

    private func scan(_ selected: ProjectSource, into target: Catalog) async throws {
        var source = selected
        let prefix = Self.folderPrefix(source.path)
        let start = ProcessInfo.processInfo.systemUptime
        func elapsed() -> Double { selected.elapsed + ProcessInfo.processInfo.systemUptime - start }
        let root = URL(fileURLWithPath: source.path, isDirectory: true)
        let fm = FileManager.default
        func available() -> Bool {
            root.resolvingSymlinksInPath().path == source.path &&
                (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && fm.isReadableFile(atPath: root.path)
        }
        func saveProgress() throws {
            source.elapsed = elapsed()
            try db.write { try source.update($0) }
        }
        do {
            guard available() else { throw ProjectError.folder }
            if source.scanPhase == nil || source.scanPhase == "discovery" {
                // Discovery has no media side effects. Commit its whole manifest and the phase
                // together. On a restart during discovery, walk names again before probing.
                let walkKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
                let ignored: Set<String> = [".Trashes", ".Trash", ".Spotlight-V100", ".fseventsd", ".TemporaryItems"]
                var errors = 0, folders = 1
                var files: [String] = []
                source.scanPhase = "discovery"
                let discoveryStart = elapsed()
                guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: Array(walkKeys),
                                                 errorHandler: { _, _ in errors += 1; return true }) else { throw ProjectError.folder }
                while let url = walker.nextObject() as? URL {
                    try HostQuiesce.check()
                    do {
                        let info = try url.resourceValues(forKeys: walkKeys)
                        let name = url.lastPathComponent
                        if info.isSymbolicLink == true || ignored.contains(name) || name.hasPrefix("._") ||
                            (info.isDirectory == true && Self.isGeneratedDirectory(name)) {
                            // Skip generated ingest folders alongside system and sidecar entries.
                            if info.isDirectory == true { walker.skipDescendants() }
                        } else if info.isDirectory == true {
                            folders += 1
                        } else if info.isRegularFile == true,
                                  FormatIdentity.importableExtensions.contains(url.pathExtension.lowercased()) || FormatIdentity.isImage(url.path) {
                            files.append(url.path)
                        }
                    } catch { errors += 1 }
                    if elapsed() - source.elapsed >= 1 {
                        source.discovered = files.count
                        source.discoveredFolders = folders
                        try saveProgress()
                    }
                }
                guard available() else { throw ProjectError.folder }
                source.discovered = files.count
                source.discoveredFolders = folders
                source.discoverySeconds = elapsed() - discoveryStart
                source.elapsed = elapsed()
                source.listed = 0
                source.skipped = errors
                source.scanPhase = "metadata"
                try await db.write { [source, files] db in
                    let insert = try db.makeStatement(sql: "INSERT INTO scanFile(sourceID,path) VALUES(?,?)")
                    for path in files { try insert.execute(arguments: [source.id, path]) }
                    try source.update(db)
                }
            }

            while source.scanPhase == "metadata" {
                let files = try await db.read { [source] db in
                    try String.fetchAll(db, sql: "SELECT path FROM scanFile WHERE sourceID=? AND localID IS NULL ORDER BY path LIMIT 64",
                                        arguments: [source.id])
                }
                if files.isEmpty {
                    source.scanPhase = "posters"
                    source.pendingPosters = try await db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM scanFile WHERE sourceID=?", arguments: [selected.id]) }
                    try saveProgress()
                    break
                }
                guard available() else { throw ProjectError.folder }
                let removed = try target.removedSourcePaths()
                for path in files {
                    try HostQuiesce.check()
                    var poster: (shared: String, local: String)?
                    if Catalog.isRemoved(path, in: removed) {
                        // Removed from S.A.M. by someone: the file stays on disk and out of the catalogue.
                        source.discovered = source.discovered.map { max(0, $0 - 1) }
                    } else if Self.isGeneratedMedia(path, within: prefix) {
                        // A scan checkpoint created by an older build may still contain this path.
                        source.discovered = source.discovered.map { max(0, $0 - 1) }
                    } else {
                        do {
                            let url = URL(fileURLWithPath: path)
                            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                            let canonical = url.resolvingSymlinksInPath()
                            guard canonical.path.hasPrefix(prefix),
                                  info.isRegularFile == true, info.isSymbolicLink != true else { throw ProjectError.invalid }
                            let asset = try await metadata(canonical, info: info)
                            let isNew = try await target.db.read { db in
                                try Asset.filter(Column("sourcePath") == asset.sourcePath).isEmpty(db)
                            }
                            let local = try record(asset, in: target)
                            if isNew, let modified = info.contentModificationDate,
                               Date().timeIntervalSince(modified) >= NewFootageWatch.settleTime {
                                queueProxy(local, projectID: source.projectID)
                            }
                            if local.mediaKind != .audio, try !target.hasPoster(for: local) { poster = (asset.id, local.id) }
                            source.listed += 1
                            if source.firstClip == nil { source.firstClip = elapsed() }
                        } catch MediaError.isOwnProxy { /* An editorial proxy is not a source clip. */ }
                        catch {
                            guard available() else { throw ProjectError.folder }
                            if error is DatabaseError { throw error }
                            source.skipped += 1
                        }
                    }
                    // A crash between catalog upsert and checkpoint replays this path with the same asset ID.
                    source.elapsed = elapsed()
                    try await db.write { [source, poster] db in
                        if let poster {
                            try db.execute(sql: "UPDATE scanFile SET sharedID=?,localID=? WHERE sourceID=? AND path=?",
                                           arguments: [poster.shared, poster.local, source.id, path])
                        } else {
                            try db.execute(sql: "DELETE FROM scanFile WHERE sourceID=? AND path=?", arguments: [source.id, path])
                        }
                        try source.update(db)
                    }
                }
            }

            while source.scanPhase == "posters" {
                let files = try await db.read { [source] db in
                    try ScanFile.fetchAll(db, sql: "SELECT path,sharedID,localID FROM scanFile WHERE sourceID=? ORDER BY path LIMIT 64",
                                          arguments: [source.id])
                }
                if files.isEmpty { break }
                guard available() else { throw ProjectError.folder }
                for file in files {
                    if !Self.isGeneratedMedia(file.path, within: prefix),
                       let sharedID = file.sharedID, let localID = file.localID,
                       let asset = try shared.asset(id: sharedID), let local = try target.asset(id: localID),
                       try !target.hasPoster(for: local) {
                        await capturePoster(asset, local: local, target: target)
                        if try !target.hasPoster(for: local), !available() { throw ProjectError.folder }
                    }
                    source.elapsed = elapsed()
                    source.pendingPosters = max(0, (source.pendingPosters ?? 1) - 1)
                    try await db.write { [source] db in
                        try db.execute(sql: "DELETE FROM scanFile WHERE sourceID=? AND path=?", arguments: [source.id, file.path])
                        try source.update(db)
                    }
                }
            }
            source.scanPhase = nil
            source.pendingPosters = nil
            if source.skipped > 0 { source.status = "Partial · check folder access and retry" }
            else { source.status = source.discovered == 0 ? "No supported media found" : "Complete" }
        } catch ProjectError.folder {
            source.status = Self.waitingForSource
        }
        if source.scanPhase == nil {
            // The folders on disk become the project's folder bins, before the scan is reported
            // finished, so anyone who sees "Complete" also sees the folders.
            do { try target.syncFolderBins(root: source.path) }
            catch { NSLog("S.A.M. could not update folder bins for %@: %@", source.path, error.localizedDescription) }
        }
        try saveProgress()
        if automaticTranscription, source.scanPhase == nil {
            do {
                try transcription.enqueue(projectID: source.projectID, catalog: target, sourceRoots: [source.path])
                transcription.resume(registry: self)
            } catch {
                NSLog("S.A.M. could not queue dialogue after a project scan: %@", error.localizedDescription)
            }
        }
    }

    /// Starts a new clip's proxy as soon as it is catalogued. Anything missed here is picked up by the footage watch,
    /// which also creates the proxy folder of a project that has none yet.
    private func queueProxy(_ clip: Asset, projectID: String) {
        guard clip.mediaKind == .video else { return }
        do {
            guard let root = try project(projectID).managedPreviewRoot else { return }
            _ = try previews.enqueue(project: projectID, assetID: nil, root: root, registry: self,
                                     projectVideos: [clip], automatic: true)
        } catch {
            NSLog("S.A.M. could not queue a proxy for a new clip: %@", error.localizedDescription)
        }
    }

    func makeIngestPoster(for asset: Asset, roots: [String], catalog: Catalog) {
        Task(priority:.utility) {
            _ = try? await ProjectPosterBackfill.capture(for: asset, roots: roots, catalog: catalog, library: library)
        }
    }

    private func capturePoster(_ asset: Asset, local: Asset, target: Catalog) async {
        if let cached = try? shared.poster(for: asset.id) {
            try? target.savePoster(cached, for: local)
            return
        }
        let source = URL(fileURLWithPath: asset.sourcePath)
        guard source.resolvingSymlinksInPath().path == source.path else { return }
        if let jpeg = await library.makeCatalogPoster(for: asset) {
            try? shared.savePoster(jpeg, for: asset)
            try? target.savePoster(jpeg, for: local)
        }
    }

    private func metadata(_ url: URL, info: URLResourceValues) async throws -> Asset {
        let size = info.fileSize ?? -1
        let modified = info.contentModificationDate?.timeIntervalSince1970
        if let modified, let cached = try await shared.db.read({ db in
            try Asset.fetchOne(db, sql: "SELECT a.* FROM asset a JOIN fileStamp s ON a.sourcePath=s.path WHERE s.path=? AND s.size=? AND s.modified=?",
                               arguments: [url.path, size, modified])
        }), !MediaLibrary.needsContainerTimingProbe(cached),
            cached.detectedMediaKind != nil || cached.isImage
                || (cached.width > 0 && !["mjpeg","png","jpeg"].contains(cached.videoCodec?.lowercased() ?? "")) {
            let refreshed = MXFPictureDescriptor.enriched(SonyMXFMetadata.enriched(cached))
            return refreshed == cached ? cached : try shared.save(refreshed)
        }
        let asset = try await library.importFile(at: url.path)
        try await shared.db.write { try $0.execute(sql: "INSERT OR REPLACE INTO fileStamp(path,size,modified) VALUES(?,?,?)", arguments: [url.path, size, modified]) }
        return asset
    }

    private func record(_ asset: Asset, in target: Catalog) throws -> Asset {
        // Preserve this project's annotations across rescans. Reuse an ingest proxy only when the source fingerprint agrees.
        var local = asset
        let original = try studio.db.read { db in try Asset.filter(Column("sourcePath") == asset.sourcePath).fetchOne(db) }
        let matching = original.flatMap { $0.fingerprint != nil && $0.fingerprint == asset.fingerprint ? $0 : nil }
        if let matching { local.id = matching.id }
        if let prior = try target.db.read({ db in try Asset.filter(Column("sourcePath") == asset.sourcePath).fetchOne(db) }) {
            local.id = prior.id
            local.notes = prior.notes
            local.rating = prior.rating
            local.importedAt = prior.importedAt
        }
        local = try target.save(local)
        if let matching, matching.id == local.id {
            for proxy in try studio.proxies(forAsset: matching.id) where proxy.status == .ready && proxy.mismatch == nil {
                try target.save(proxy)
            }
        }
        return local
    }
}

// MARK: Removing and locking clips
extension StudioProjects {
    /// Removes clips from a project's catalogue (never from disk) and drops their queued work.
    /// A clip whose proxy is rendering right now waits for the render to finish.
    func removeClips(_ ids: [String], from projectID: String, by person: String) throws -> Catalog.ClipRemoval {
        _ = try project(projectID)
        let target = try catalog(projectID)
        let running = Set(try db.read { db in
            try String.fetchAll(db, sql: "SELECT assetID FROM previewJob WHERE projectID=? AND state='running'", arguments: [projectID])
        })
        guard running.isDisjoint(with: ids) else { throw ProjectError.busy }
        let result = try target.removeClips(ids, by: person)
        if !result.removed.isEmpty {
            try db.write { db in
                for id in result.removed {
                    try db.execute(sql: "DELETE FROM previewJob WHERE projectID=? AND assetID=?", arguments: [projectID, id])
                    try db.execute(sql: "DELETE FROM dialogueJob WHERE projectID=? AND assetID=?", arguments: [projectID, id])
                }
            }
        }
        return result
    }

    /// Removes a sidebar entry from S.A.M. A folder takes its clips with it (locked clips stay) and is
    /// skipped by later scans until it is added again; a bin someone made goes, and its clips stay.
    /// Sources whose folder was removed from S.A.M. and holds no clip any more stop being sources.
    @discardableResult
    func detachRemovedSources(_ projectID: String) throws -> Int {
        let target = try catalog(projectID)
        let removed = try target.removedSourcePaths()
        guard !removed.isEmpty else { return 0 }
        var detached = 0
        for source in try sources(projectID) where source.status != "Scanning" && source.status != "Removing" {
            let prefix = source.path == "/" ? "/" : source.path + "/"
            guard Catalog.isRemoved(prefix + ".", in: removed) else { continue }
            let left = try target.db.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM asset WHERE instr(sourcePath,?)=1", arguments: [prefix]) ?? 0
            }
            guard left == 0 else { continue }
            try target.removeFolderBins(root: source.path)
            detached += try db.write { try ProjectSource.deleteOne($0, key: source.id) ? 1 : 0 }
        }
        return detached
    }

    func removeBin(_ binID: String, from projectID: String, by person: String) throws -> (removed: Int, locked: Int, folder: Bool) {
        let target = try catalog(projectID)
        guard let bin = try target.bins().first(where: { $0.id == binID }) else { throw ProjectError.missing }
        guard let folder = bin.folderPath else {
            try target.deleteBin(id: binID)
            return (0, 0, false)
        }
        let prefix = folder == "/" ? "/" : folder + "/"
        let ids = try target.db.read {
            try String.fetchAll($0, sql: "SELECT id FROM asset WHERE instr(sourcePath,?)=1", arguments: [prefix])
        }
        let result = try removeClips(ids, from: projectID, by: person)
        try target.rememberRemovedFolder(folder, by: person)
        // The folder's entries go now, even while a scan of the source around it is running.
        // A removed folder that was added to the project, or holds folders that were, stops being one of
        // its sources, so later scans and the new-footage watch no longer visit it. Locked clips keep
        // their folder and its source.
        if result.locked.isEmpty {
            try target.removeFolderBins(root: folder)
            try db.write { db in
                _ = try ProjectSource.filter(Column("projectID") == projectID && Column("status") != "Scanning")
                    .filter(sql: "path = ? OR instr(path, ?) = 1", arguments: [folder, prefix]).deleteAll(db)
            }
        }
        // Only the sources around the removed folder change; re-filing every source made removal slow.
        for source in try sources(projectID) where source.scanPhase == nil
            && (folder == source.path || folder.hasPrefix(source.path == "/" ? "/" : source.path + "/")) {
            try target.syncFolderBins(root: source.path)
        }
        return (result.removed.count, result.locked.count, true)
    }
}
#endif

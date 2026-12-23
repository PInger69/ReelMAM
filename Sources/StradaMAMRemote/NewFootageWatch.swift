#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore

struct NewFootageEntry: Codable, Equatable {
    var path: String
    var bytes: Int64
    var firstSeen: Date
}

/// What the watch found for one project, for Project Settings: today's new files and the day before's.
struct NewFootageReport: Encodable {
    var watching: String?
    /// ISO 8601, so the browser reads it the same way whatever the server's date encoding.
    var checked: String?
    var today: [NewFootageEntry] = []
    var yesterday: [NewFootageEntry] = []
}

/// Looks every quarter of an hour for media that was copied into a project's folders since the last look, catalogues it and
/// queues its proxies. Shared storage does not report file events reliably, so the watch compares what is on
/// disk with the catalogue. A file is left alone until it has been unchanged for a while, so a copy in progress
/// is never catalogued half-written. Nothing on the source volume is written, moved or removed.
final class NewFootageWatch: @unchecked Sendable {
    static let interval: TimeInterval = 15 * 60
    static let firstCheck: TimeInterval = 300
    static let settleTime: TimeInterval = 15 * 60
    static let memory: TimeInterval = 90 * 86400
    /// Marks files that were already on disk, uncatalogued, when the watch first looked at a project.
    static let baseline = Date(timeIntervalSince1970: 0)

    private struct State: Codable {
        var checked: [String: Date] = [:]
        var seen: [String: [NewFootageEntry]] = [:]
        var awaitingProxies: Set<String> = []
    }

    private static let lock = NSLock()
    private static var watches: [String: NewFootageWatch] = [:]

    private let file: URL
    private let lock = NSLock()
    private var running = false

    private init(directory: URL) { file = directory.appendingPathComponent("New Footage.json") }

    /// One watch per registry folder, started when the host opens its projects.
    @discardableResult
    static func start(_ registry: StudioProjects) -> NewFootageWatch {
        let key = registry.directory.path
        let (watch, isNew) = lock.withLock { () -> (NewFootageWatch, Bool) in
            if let existing = watches[key] { return (existing, false) }
            let created = NewFootageWatch(directory: registry.directory)
            watches[key] = created
            return (created, true)
        }
        if isNew { watch.schedule(registry, after: firstCheck) }
        return watch
    }

    private func schedule(_ registry: StudioProjects, after delay: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak registry, self] in
            guard let registry else { return }
            self.check(registry)
            self.schedule(registry, after: Self.interval)
        }
    }

    /// The folder that holds all of a project's source folders. A whole volume is never watched.
    static func watchRoot(for sources: [String]) -> String? {
        let parts = sources.map { URL(fileURLWithPath: $0).standardizedFileURL.pathComponents }
        guard var common = parts.first else { return nil }
        for other in parts.dropFirst() {
            var shared = 0
            while shared < min(common.count, other.count), common[shared] == other[shared] { shared += 1 }
            common = Array(common.prefix(shared))
        }
        // "/", "Volumes", the volume, and at least one folder inside it.
        guard common.count >= 4, common[1] == "Volumes" else { return nil }
        return NSString.path(withComponents: common)
    }

    func report(projectID: String, sources: [String]) -> NewFootageReport {
        let state = lock.withLock { load() }
        var report = NewFootageReport(watching: Self.watchRoot(for: sources),
                                      checked: state.checked[projectID].map { ISO8601DateFormatter().string(from: $0) })
        let calendar = Calendar.current
        for entry in (state.seen[projectID] ?? []).sorted(by: { $0.path < $1.path }) {
            if calendar.isDateInToday(entry.firstSeen) { report.today.append(entry) }
            else if calendar.isDateInYesterday(entry.firstSeen) { report.yesterday.append(entry) }
        }
        return report
    }

    func check(_ registry: StudioProjects) {
        let begin = lock.withLock { () -> Bool in
            if running { return false }
            running = true
            return true
        }
        guard begin else { return }
        defer { lock.withLock { running = false } }
        var state = lock.withLock { load() }
        let now = Date()
        for project in (try? registry.projects()) ?? [] {
            if HostQuiesce.isStopping { return }
            do { try HostQuiesce.during { try check(project, registry, &state, now) } }
            catch { NSLog("S.A.M. new footage check for %@: %@", project.id, error.localizedDescription) }
        }
        for (id, entries) in state.seen {
            state.seen[id] = entries.filter { $0.firstSeen == Self.baseline || now.timeIntervalSince($0.firstSeen) < Self.memory }
        }
        lock.withLock { save(state) }
    }

    private func check(_ project: StudioProject, _ registry: StudioProjects, _ state: inout State, _ now: Date) throws {
        try registry.detachRemovedSources(project.id)
        let sources = try registry.sources(project.id).filter { $0.status != "Removing" }
        guard let root = Self.watchRoot(for: sources.map(\.path)) else { return }
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: root, isDirectory: &isFolder), isFolder.boolValue else { return }
        guard try !registry.isScanning(project.id) else { return }
        let catalog = try registry.catalog(project.id)
        // Every pass inventories the whole project and queues each clip that still needs a proxy.
        // A clip that already failed waits for its original to change or for someone to retry it.
        if let managed = try registry.ensurePreviewRoot(project) {
            let videos = try catalog.db.read { try Asset.fetchAll($0) }.filter { $0.mediaKind == .video }
            _ = try registry.previews.enqueue(project: project.id, assetID: nil, root: managed, registry: registry,
                                              projectVideos: videos, automatic: true)
            state.awaitingProxies.remove(project.id)
        }
        // A file someone removed from S.A.M. is not new footage.
        let catalogued = try catalog.db.read { try String.fetchSet($0, sql: "SELECT sourcePath FROM asset") }
        let removed = try catalog.removedSourcePaths()
        let alreadySeen = Set((state.seen[project.id] ?? []).map(\.path))
        var fresh: [NewFootageEntry] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return }
        for case let url as URL in walker where FormatIdentity.importableExtensions.contains(url.pathExtension.lowercased()) {
            try HostQuiesce.check()
            let path = url.path
            if catalogued.contains(path) || alreadySeen.contains(path) || Catalog.isRemoved(path, in: removed) { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let modified = values.contentModificationDate, now.timeIntervalSince(modified) >= Self.settleTime else { continue }
            fresh.append(NewFootageEntry(path: path, bytes: Int64(values.fileSize ?? 0), firstSeen: now))
        }
        let firstLook = state.checked[project.id] == nil
        state.checked[project.id] = now
        guard !fresh.isEmpty else { return }
        if firstLook {
            // The first look only notes what is already there, for example folders the owner chose not to scan.
            // Only files that arrive after it are treated as new.
            state.seen[project.id, default: []].append(contentsOf: fresh.map {
                NewFootageEntry(path: $0.path, bytes: $0.bytes, firstSeen: Self.baseline)
            })
            return
        }
        // Catalogue the new files: scan the source folder that covers them, or add their folder to the project.
        var scan: [String: [String]] = [:]
        var add = Set<String>()
        for entry in fresh {
            let folder = (entry.path as NSString).deletingLastPathComponent
            if let source = sources.first(where: { folder == $0.path || folder.hasPrefix($0.path + "/") }) { scan[source.id, default: []].append(entry.path) }
            else { add.insert(folder) }
        }
        let outermost = add.filter { folder in !add.contains { $0 != folder && folder.hasPrefix($0 + "/") } }
        if !outermost.isEmpty {
            _ = try registry.addFolders(outermost.sorted().map { URL(fileURLWithPath: $0) }, to: project.id)
            for source in try registry.sources(project.id) where outermost.contains(source.path) { scan[source.id] = [] }
        }
        // Only the new files are read; a folder that was just added is scanned whole.
        for (id, files) in scan.sorted(by: { $0.key < $1.key }) {
            try registry.startScan(project: project.id, sourceID: id, newFiles: files.isEmpty ? nil : files)
        }
        // Remembered only once their scan has started, so a busy host tries again on the next pass.
        state.seen[project.id, default: []].append(contentsOf: fresh)
        state.awaitingProxies.insert(project.id)
    }

    private func load() -> State {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(State.self, from: Data(contentsOf: file))) ?? State()
    }

    private func save(_ state: State) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do { try encoder.encode(state).write(to: file, options: .atomic) }
        catch { NSLog("S.A.M. new footage record: %@", error.localizedDescription) }
    }
}
#endif

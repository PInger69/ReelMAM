#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore

/// Local catalog reads are batched. Source and proxy checks run on a separate serial queue
/// so a slow shared volume cannot block project navigation or a page of clips.
final class ProjectMediaStatus: @unchecked Sendable {
    struct ProxyRevision: Hashable {
        let id: String
        let path: String
        let createdAt: Date

        init(_ proxy: ProxyRecord) {
            id = proxy.id
            path = proxy.path
            createdAt = proxy.createdAt
        }
    }

    struct Availability {
        let path: String
        let sourcePath: String
        let fingerprint: String?
        let fileSize: Int64
        let video: Bool
        let sourceOnline: Bool
        let proxyRevisions: Set<ProxyRevision>
        let proxyOnline: Bool

        func matches(_ asset: Asset) -> Bool {
            asset.sourcePath == sourcePath && asset.fingerprint == fingerprint && asset.fileSize == fileSize
        }

        func proxyOnline(for proxies: [ProxyRecord]) -> Bool? {
            proxyRevisions == Set(proxies.map(ProxyRevision.init)) ? proxyOnline : nil
        }
    }

    struct Counts: Codable {
        let videos, proxyReady, needsProxy, sourceOffline: Int

        init(_ assets: [[String: Availability]]) {
            var videos = Set<String>(), proxies = Set<String>(), originals = Set<String>()
            for catalog in assets {
                for asset in catalog.values where asset.video {
                    videos.insert(asset.path)
                    if asset.sourceOnline { originals.insert(asset.path) }
                    if asset.proxyOnline { proxies.insert(asset.path) }
                }
            }
            self.videos = videos.count
            proxyReady = proxies.count
            needsProxy = originals.subtracting(proxies).count
            sourceOffline = videos.subtracting(originals).count
        }
    }

    struct Report: Codable {
        struct Project: Codable {
            let id, name: String
            let checking: Bool
            let counts: Counts?
            let unavailable: Bool
        }
        let checking: Bool
        let checkedAt: Date?
        let totals: Counts?
        let projects: [Project]
    }

    struct Snapshot {
        var assets: [String: Availability]?
        var counts: Counts?
        var checkedAt: Date?
        var checking = false
        var unavailable = false
    }

    private struct Entry {
        let roots: [String]
        var snapshot = Snapshot()
    }

    private let lock = NSLock()
    private let worker = DispatchQueue(label: "com.stradaxr.sam.media-status", qos: .utility)
    private var cache: [String: Entry] = [:]
    private let freshness: TimeInterval

    init(freshness: TimeInterval = 20) {
        self.freshness = freshness
    }

    /// An initial or expired result is refreshed in the background. A previous completed
    /// result stays visible while this happens, so opening the tab never hangs on storage.
    func snapshot(for projectID: String, roots: [String], registry: StudioProjects,
                  readyProxies: [String: [ProxyRecord]] = [:]) -> Snapshot {
        lock.withLock {
            var entry = cache[projectID].flatMap { $0.roots == roots ? $0 : nil } ?? Entry(roots: roots)
            if !entry.snapshot.checking {
                let expired = entry.snapshot.checkedAt.map { Date().timeIntervalSince($0) >= freshness } ?? true
                let changed = entry.snapshot.assets.map { assets in
                    readyProxies.contains { id, proxies in assets[id]?.proxyOnline(for: proxies) == nil }
                } ?? false
                if !expired && !changed { return entry.snapshot }
                entry.snapshot.checking = true
                worker.async { [self] in
                    let assets = try? HostQuiesce.during { try Self.read(catalog: registry.catalog(projectID), roots: roots) }
                    let counts = assets.map { Counts([$0]) }
                    lock.withLock {
                        guard cache[projectID]?.roots == roots else { return }
                        cache[projectID]?.snapshot = Snapshot(assets: assets, counts: counts, checkedAt: Date(),
                                                              checking: false, unavailable: assets == nil)
                    }
                }
            }
            cache[projectID] = entry
            return entry.snapshot
        }
    }

    func report(for projects: [StudioProject], registry: StudioProjects,
                roots: (StudioProject) -> [String]) -> Report {
        let snapshots = projects.map { snapshot(for: $0.id, roots: roots($0), registry: registry) }
        let available = snapshots.compactMap(\.assets)
        return Report(checking: snapshots.contains(where: \.checking),
                      checkedAt: snapshots.compactMap { $0.assets == nil ? nil : $0.checkedAt }.min(),
                      totals: available.count == snapshots.count ? Counts(available) : nil,
                      projects: zip(projects, snapshots).map { project, snapshot in
                          Report.Project(id: project.id, name: project.name, checking: snapshot.checking,
                                         counts: snapshot.counts, unavailable: snapshot.unavailable)
                      })
    }

    static func read(catalog: Catalog, roots: [String]) throws -> [String: Availability] {
        let roots = roots.map(RemoteAPI.canonical)
        let (assets, proxyRecords, recovered) = try catalog.db.read { db in
            (try Asset.fetchAll(db), try ProxyRecord.fetchAll(db),
             try String.fetchSet(db, sql: "SELECT partialAssetID FROM activeRecoveredClip"))
        }
        let confirmed = Dictionary(grouping: proxyRecords.filter { $0.status == .ready && $0.mismatch == nil },
                                   by: \.assetID)
        let proxyPaths = Dictionary(grouping: proxyRecords, by: \.path)
        let originals = Set(assets.map(\.sourcePath))
        return Dictionary(uniqueKeysWithValues: try assets.filter { !recovered.contains($0.id) }.map { asset in
            try HostQuiesce.check()
            let path = URL(fileURLWithPath: asset.sourcePath).resolvingSymlinksInPath().path
            let fm = FileManager.default
            let attributes = try? fm.attributesOfItem(atPath: path)
            let bytes = (attributes?[.size] as? NSNumber)?.int64Value
            let sourceOnline = attributes?[.type] as? FileAttributeType == .typeRegular &&
                (asset.fileSize <= 0 || asset.fileSize == bytes) && fm.isReadableFile(atPath: path)
            let proxies = confirmed[asset.id] ?? []
            let proxyOnline = proxies.contains { proxy in
                let resolved = URL(fileURLWithPath: proxy.path).resolvingSymlinksInPath().path
                guard roots.contains(where: { resolved.hasPrefix($0) }),
                      !originals.contains(proxy.path), !originals.contains(resolved),
                      proxyPaths[proxy.path]?.contains(where: { $0.assetID != asset.id }) != true,
                      let attributes = try? fm.attributesOfItem(atPath: resolved),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let bytes = attributes[.size] as? NSNumber, bytes.uint64Value > 0 else { return false }
                return fm.isReadableFile(atPath: resolved)
            }
            return (asset.id, Availability(path: path, sourcePath: asset.sourcePath,
                                           fingerprint: asset.fingerprint, fileSize: asset.fileSize,
                                           video: asset.mediaKind == .video, sourceOnline: sourceOnline,
                                           proxyRevisions: Set(proxies.map(ProxyRevision.init)), proxyOnline: proxyOnline))
        })
    }
}
#endif

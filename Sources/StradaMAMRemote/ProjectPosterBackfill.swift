#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore
import StradaMAMMedia

/// Derive preview JPEGs from registered media at utility priority. Browsing the catalog
/// only reads the saved JPEG, and neither source folders nor proxy files are changed.
actor ProjectPosterBackfill {
    private struct Progress {
        var after = ""
        var nextSweep = Date.distantPast
        var changed = false
    }

    private var progress = [String: Progress]()
    private var lastCatalog: String?
    private var running = false
    private let batchSize: Int

    typealias Step = @Sendable (Asset, [String], Catalog, String?) async throws -> Void

    init(batchSize: Int = 8) { self.batchSize = batchSize }

    /// Walks every catalog's videos that have a proxy. With `step`, does that to each clip
    /// instead of making its thumbnail and scrub strip.
    func run(studio: Catalog, projects: StudioProjects, proxyRoot: String,
             verify: VisualSearchService.ProxyCheck?, step: Step? = nil) async throws -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        var sources: [StudioProject?] = [nil] + (try projects.projects()).map(Optional.some)
        let ingest = ProjectIngestService()
        let live = Set(sources.map { $0?.id ?? "" })
        progress = progress.filter { live.contains($0.key) }
        if let lastCatalog, let index = sources.firstIndex(where: { ($0?.id ?? "") == lastCatalog }) {
            let next = index + 1
            sources = Array(sources[next...] + sources[..<next])
        }
        for project in sources {
            try Task.checkCancellation()
            let key = project?.id ?? ""
            var state = progress[key] ?? Progress()
            guard state.nextSweep <= Date() else { continue }
            do {
                let catalog = try project.map { try projects.catalog($0.id) } ?? studio
                let roots = (project?.proxyRoots(ingest: ingest, fallback: [proxyRoot]) ?? [proxyRoot]).map(RemoteAPI.canonical)
                let after = state.after, limit = batchSize + 1
                let assets = try await catalog.db.read { db in
                    try Asset.fetchAll(db, sql: """
                        SELECT a.* FROM asset a WHERE a.id>? AND a.mediaKind='Video'
                        AND EXISTS(SELECT 1 FROM proxy p WHERE p.assetID=a.id AND p.status='ready' AND p.mismatch IS NULL)
                        ORDER BY a.id LIMIT ?
                        """, arguments: [after, limit])
                }
                let library = MediaLibrary(catalog: catalog, tools: FFmpegTools.locate(), storageRoot: proxyRoot, pipelines: [.software])
                for asset in assets.prefix(batchSize) {
                    try Task.checkCancellation()
                    if let step {
                        do { try await step(asset, roots, catalog, project?.id) }
                        catch is CancellationError { throw CancellationError() }
                        catch { NSLog("S.A.M. background media %@: %@", asset.id, error.localizedDescription) }
                    } else {
                        do {
                            if try await Self.capture(for: asset, roots: roots, catalog: catalog, library: library, verify: verify) {
                                state.changed = true
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            NSLog("S.A.M. proxy thumbnail %@: %@", asset.id, error.localizedDescription)
                        }
                        if let file = try? catalog.proxies(forAsset: asset.id).sorted(by: RemoteAPI.preferredProxy)
                            .lazy.compactMap({ RemoteAPI.servable($0, in: catalog, roots: roots) }).first {
                            await ThumbnailScrub.shared.prewarm(for: asset, path: file.path, revision: file.posterRevision)
                        }
                    }
                    state.after = asset.id
                    progress[key] = state
                }
                if assets.count <= batchSize {
                    if let project, state.changed { projects.backupManagedProject(project.id) }
                    progress[key] = Progress(nextSweep: Date().addingTimeInterval(600))
                }
                if !assets.isEmpty {
                    lastCatalog = key
                    return true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                NSLog("S.A.M. proxy thumbnail catalog %@: %@", project?.id ?? "Studio", error.localizedDescription)
                state.nextSweep = Date().addingTimeInterval(60)
                progress[key] = state
            }
        }
        return false
    }

    static func capture(for asset: Asset, roots: [String], catalog: Catalog, library: MediaLibrary,
                        verify: VisualSearchService.ProxyCheck? = nil) async throws -> Bool {
        guard asset.mediaKind == .video else { return false }
        let cached = try catalog.cachedProxyPoster(for: asset.id)
        let proxies = try catalog.proxies(forAsset: asset.id).sorted(by: RemoteAPI.preferredProxy)
        guard let (proxy, file) = proxies.lazy.compactMap({ proxy in
            RemoteAPI.servable(proxy, in: catalog, roots: roots).map { (proxy, $0) }
        }).first else { return false }
        if let cached {
            if cached.proxy.id == proxy.id && cached.fileRevision == file.posterRevision { return false }
            if RemoteAPI.preferredProxy(cached.proxy, proxy) { return false }
        }
        let input = Asset(sourcePath: file.path, frameRate: asset.frameRate, durationFrames: asset.durationFrames)
        let jpeg: Data?
        do {
            try verify?(proxy, asset)
            jpeg = await library.makeCatalogPoster(for: input, allowQuickLook: false)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            jpeg = nil
        }
        try Task.checkCancellation()
        guard let current = RemoteAPI.servable(proxy, in: catalog, roots: roots),
              current.path == file.path, current.posterRevision == file.posterRevision else { return false }
        if let jpeg {
            return try catalog.saveProxyPoster(jpeg, for: asset, proxy: proxy,
                                               fileRevision: file.posterRevision, replacingVersion: cached?.version)
        }
        if let cached, cached.proxy.id == proxy.id { return try catalog.discardProxyPoster(for: proxy, version: cached.version) }
        return false
    }
}
#endif

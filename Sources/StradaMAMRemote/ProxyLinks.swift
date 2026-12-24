#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore
import StradaMAMMedia

/// The link between one original and one managed proxy, written beside the proxy on shared storage.
/// The live catalogue stays on the host SSD; this record makes the proxy storage a complete, always-current
/// account of which original each proxy belongs to, so the links can be rebuilt from that storage alone.
struct ProxyLink: Codable, Equatable {
    static let suffix = ".sam-link.json"

    var version = 1
    var projectID: String
    var assetID: String
    var sourcePath: String
    var sourceFileName: String
    var sourceBytes: Int64
    var sourceFingerprint: String
    var sourceRevision: String
    var proxyFileName: String
    var preset: String
    var colorManaged: Bool
    var width: Int
    var height: Int
    var durationFrames: Int
    var startTimecode: String
    var recorded: Date

    static func url(forProxy path: String) -> URL { URL(fileURLWithPath: path + suffix) }

    /// Nil when the proxy was not made for the original's current revision, so a link is never guessed.
    static func describing(projectID: String, asset: Asset, proxy: ProxyRecord, recorded: Date = Date()) -> ProxyLink? {
        guard let fingerprint = asset.fingerprint, let revision = asset.editorSourceRevision,
              URL(fileURLWithPath: proxy.path).pathComponents.contains(where: { $0 == revision || $0.hasPrefix(revision + "-") }) else {
            return nil
        }
        return ProxyLink(projectID: projectID, assetID: asset.id, sourcePath: asset.sourcePath, sourceFileName: asset.fileName,
                         sourceBytes: Int64(asset.fileSize), sourceFingerprint: fingerprint, sourceRevision: revision,
                         proxyFileName: proxy.fileName, preset: proxy.preset.rawValue,
                         colorManaged: ResolvePreviewEncoder.hasEditorialColorProfile(path: proxy.path),
                         width: asset.width, height: asset.height, durationFrames: asset.durationFrames,
                         startTimecode: asset.startTimecode.description, recorded: recorded)
    }

    func write(besideProxy path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: Self.url(forProxy: path), options: .atomic)
    }

    static func read(_ url: URL) throws -> ProxyLink {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ProxyLink.self, from: Data(contentsOf: url))
    }
}

struct ProxyLinkSync: Encodable {
    /// Link records written for proxies that had none, proxies registered from their link record,
    /// proxies whose record was already in place, and items left alone because they could not be verified.
    var written = 0, registered = 0, current = 0, skipped = 0
}

enum ProxyLinks {
    /// Called when a proxy is published. A failure here never fails the proxy; `sync` writes the record later.
    static func record(projectID: String, asset: Asset, proxy: ProxyRecord) {
        guard let link = ProxyLink.describing(projectID: projectID, asset: asset, proxy: proxy) else { return }
        do { try link.write(besideProxy: proxy.path) }
        catch { NSLog("S.A.M. proxy link: %@", error.localizedDescription) }
    }

    /// Brings the proxy storage and the catalogue into agreement without removing anything:
    /// every registered proxy gets a link record, and every proxy that has a verified link record is registered.
    static func sync(projectID: String, root: String, catalog: Catalog, tools: FFmpegTools? = FFmpegTools.locate()) throws -> ProxyLinkSync {
        var result = ProxyLinkSync()
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        let prefix = rootURL.path + "/"
        let assets = try catalog.db.read { try Asset.fetchAll($0) }
        var registered = Set<String>()
        for asset in assets {
            for proxy in try catalog.proxies(forAsset: asset.id) where proxy.status == .ready && proxy.path.hasPrefix(prefix) {
                registered.insert(proxy.path)
                guard fm.isReadableFile(atPath: proxy.path) else { result.skipped += 1; continue }
                if fm.fileExists(atPath: ProxyLink.url(forProxy: proxy.path).path) { result.current += 1; continue }
                guard let link = ProxyLink.describing(projectID: projectID, asset: asset, proxy: proxy) else { result.skipped += 1; continue }
                try link.write(besideProxy: proxy.path)
                result.written += 1
            }
        }
        var byID: [String: Asset] = [:]
        for asset in assets { byID[asset.id] = asset }
        guard let walker = fm.enumerator(at: rootURL, includingPropertiesForKeys: nil) else { return result }
        for case let url as URL in walker where url.lastPathComponent.hasSuffix(ProxyLink.suffix) {
            let proxyPath = String(url.path.dropLast(ProxyLink.suffix.count))
            if registered.contains(proxyPath) { continue }
            // Register only what can be proved: the same original, the same revision, and a proxy file that carries both.
            guard proxyPath.hasPrefix(prefix), fm.isReadableFile(atPath: proxyPath),
                  let link = try? ProxyLink.read(url), link.projectID == projectID,
                  let asset = byID[link.assetID], asset.fingerprint == link.sourceFingerprint,
                  asset.editorSourceRevision == link.sourceRevision,
                  let preset = ProxyPreset(rawValue: link.preset),
                  let tools, let probe = try? tools.probe(path: proxyPath),
                  probe.embeddedAssetID == asset.id, probe.embeddedSourceRevision == link.sourceRevision else {
                result.skipped += 1
                continue
            }
            let record = ProxyRecord(assetID: asset.id, path: proxyPath, preset: preset, status: .ready)
            if try catalog.publish(record, for: asset) { result.registered += 1 } else { result.skipped += 1 }
        }
        return result
    }
}
#endif

import Foundation
#if canImport(CryptoKit)
import CryptoKit

/// The native worker sends a proxy it has compared with the original. Only the host owns the project catalogue.
public struct ProjectIngestClip: Codable, Sendable {
    public let asset: Asset
    public let workstation: UUID
    public let proxyBytes: Int64
    public let proxySHA256: String?
    public init(asset: Asset, workstation: UUID, proxyBytes: Int64, proxySHA256: String?) {
        self.asset = asset
        self.workstation = workstation
        self.proxyBytes = proxyBytes
        self.proxySHA256 = proxySHA256
    }

    public var proxyFilename: String {
        var stem = (asset.fileName as NSString).deletingPathExtension
        while stem.utf8.count > 245 { stem.removeLast() }
        return (stem.isEmpty ? "Clip" : stem) + ".mov"
    }

    public static func checksum(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { digest.update(data: chunk) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
#endif

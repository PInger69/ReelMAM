import Foundation
import GRDB

/// A post-production copy whose picture samples have been verified against one camera revision.
/// The camera path and fingerprint remain on the asset, and all proxies retain that asset identity.
public struct ManagedConformMedia: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "managedConformMedia"

    public let assetID: String
    public let sourceRevision: String
    public let path: String
    public let fingerprint: String
    public let sha256: String

    public init(assetID: String, sourceRevision: String, path: String, fingerprint: String, sha256: String) {
        self.assetID = assetID
        self.sourceRevision = sourceRevision
        self.path = path
        self.fingerprint = fingerprint
        self.sha256 = sha256
    }

    public func verifiedURL(for asset: Asset) throws -> URL {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard asset.id == assetID, asset.editorSourceRevision == sourceRevision,
              asset.sourcePath != path, url.path == path, url.resolvingSymlinksInPath().path == path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              SourceFingerprint.compute(path: path) == fingerprint else {
            throw ManagedConformError.unavailable
        }
        return url
    }
}

public enum ManagedConformError: LocalizedError {
    case invalid, unavailable

    public var errorDescription: String? {
        switch self {
        case .invalid: return "The full-resolution conform proof does not match this clip."
        case .unavailable: return "The verified full-resolution conform copy is offline or has changed."
        }
    }
}

extension Catalog {
    static func installManagedConformMedia(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE managedConformMedia (
                assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                sourceRevision TEXT NOT NULL,
                path TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                sha256 TEXT NOT NULL
            )
            """)
    }

    /// The host verifies the full file digest before registering a conform proof.
    public func recordManagedConformMedia(_ proofs: [ManagedConformMedia]) throws {
        guard Set(proofs.map(\.assetID)).count == proofs.count else { throw ManagedConformError.invalid }
        try db.write { db in
            for proof in proofs {
                let hex = CharacterSet(charactersIn: "0123456789abcdef")
                guard let asset = try Asset.fetchOne(db, key: proof.assetID),
                      asset.editorSourceRevision == proof.sourceRevision, asset.mediaKind == .video,
                      asset.durationFrames > 0, asset.sourcePath != proof.path, proof.path.hasPrefix("/"),
                      (SourceFingerprint.size(of: proof.fingerprint) ?? 0) > 0,
                      proof.sha256.count == 64, proof.sha256.unicodeScalars.allSatisfy(hex.contains) else {
                    throw ManagedConformError.invalid
                }
                if try ManagedConformMedia.fetchOne(db, key: proof.assetID) == proof { continue }
                // Failed previews may need a corrected finishing copy. Once a proxy is ready,
                // published edits depend on the existing copy's frame identity.
                guard try ProxyRecord.filter(Column("assetID") == asset.id && Column("status") == ProxyStatus.ready.rawValue)
                    .fetchCount(db) == 0 else { throw ManagedConformError.invalid }
                try proof.save(db)
            }
        }
    }

    public func managedConformMedia(forAssetID id: String) throws -> ManagedConformMedia? {
        try db.read { try ManagedConformMedia.fetchOne($0, key: id) }
    }

    public func finishingAsset(_ camera: Asset) throws -> Asset {
        guard let proof = try managedConformMedia(forAssetID: camera.id) else { return camera }
        var finishing = camera
        finishing.sourcePath = try proof.verifiedURL(for: camera).path
        return finishing
    }
}

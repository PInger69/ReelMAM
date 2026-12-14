import Foundation
import GRDB

/// A trusted operator has compared every byte of a partial file with the prefix of a complete copy.
public struct RecoveredClipProof: Codable, Equatable, Sendable, FetchableRecord {
    public let partialAssetID, recoveredAssetID: String
    public let partialFingerprint, recoveredFingerprint: String
    public let matchedBytes: Int64
    public let prefixSHA256: String

    public init(partialAssetID: String, recoveredAssetID: String, partialFingerprint: String,
                recoveredFingerprint: String, matchedBytes: Int64, prefixSHA256: String) {
        self.partialAssetID = partialAssetID
        self.recoveredAssetID = recoveredAssetID
        self.partialFingerprint = partialFingerprint
        self.recoveredFingerprint = recoveredFingerprint
        self.matchedBytes = matchedBytes
        self.prefixSHA256 = prefixSHA256.lowercased()
    }
}

public enum RecoveredClipError: LocalizedError, Equatable {
    case invalidProof, ineligible, conflictingRecovery

    public var errorDescription: String? {
        switch self {
        case .invalidProof: "The recovery proof must identify different clips and match the full partial file."
        case .ineligible: "The partial clip has project references, the source changed, or the complete clip has no verified proxy."
        case .conflictingRecovery: "The partial clip already has a different verified recovery in this project."
        }
    }
}

extension Catalog {
    static func installRecoveredClips(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE recoveredClip (
                partialAssetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                recoveredAssetID TEXT NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                partialFingerprint TEXT NOT NULL,
                recoveredFingerprint TEXT NOT NULL,
                matchedBytes INTEGER NOT NULL CHECK(matchedBytes > 0),
                prefixSHA256 TEXT NOT NULL,
                verifiedAt DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                CHECK(partialAssetID <> recoveredAssetID)
            );
            CREATE INDEX recoveredClipTarget ON recoveredClip(recoveredAssetID);
            CREATE VIEW activeRecoveredClip AS
                SELECT link.* FROM recoveredClip link
                JOIN asset partial ON partial.id=link.partialAssetID AND partial.fingerprint=link.partialFingerprint
                JOIN asset complete ON complete.id=link.recoveredAssetID AND complete.fingerprint=link.recoveredFingerprint
                WHERE partial.mediaKind='Video' AND complete.mediaKind='Video'
                    AND partial.fileSize=link.matchedBytes AND complete.fileSize>link.matchedBytes
                    AND partial.width=0 AND partial.height=0 AND partial.durationFrames=0
                    AND complete.width>0 AND complete.height>0 AND complete.durationFrames>0
                    AND complete.frameRateNum>0 AND complete.frameRateDen>0
                    AND partial.rating=0 AND length(trim(partial.notes))=0
                    AND EXISTS(SELECT 1 FROM proxy WHERE assetID=complete.id AND status='ready' AND mismatch IS NULL)
                    AND NOT EXISTS(SELECT 1 FROM proxy WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM marker WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM transcriptSegment WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM sceneTag WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM faceSighting WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM binItem WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM sequenceCut WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM clipLook WHERE assetID=partial.id)
                    AND NOT EXISTS(SELECT 1 FROM clipReview WHERE assetID=partial.id);
            """)
    }

    /// Records externally verified evidence. This does not rename, replace, or open media files.
    public func recordRecoveredClip(_ proof: RecoveredClipProof) throws {
        guard UUID(uuidString: proof.partialAssetID) != nil, UUID(uuidString: proof.recoveredAssetID) != nil,
              proof.partialAssetID != proof.recoveredAssetID,
              proof.matchedBytes > 0, SourceFingerprint.size(of: proof.partialFingerprint) == proof.matchedBytes,
              let recoveredSize = SourceFingerprint.size(of: proof.recoveredFingerprint), recoveredSize > proof.matchedBytes,
              proof.prefixSHA256.utf8.count == 64,
              proof.prefixSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw RecoveredClipError.invalidProof
        }
        try db.write { db in
            if let active = try Self.recoveredClip(in: db, partialID: proof.partialAssetID) {
                guard active == proof else { throw RecoveredClipError.conflictingRecovery }
                return
            }
            guard try Asset.exists(db, key: proof.partialAssetID), try Asset.exists(db, key: proof.recoveredAssetID) else {
                throw RecoveredClipError.ineligible
            }
            try db.execute(sql: """
                INSERT INTO recoveredClip(partialAssetID,recoveredAssetID,partialFingerprint,recoveredFingerprint,matchedBytes,prefixSHA256)
                VALUES(?,?,?,?,?,?) ON CONFLICT(partialAssetID) DO UPDATE SET
                    recoveredAssetID=excluded.recoveredAssetID, partialFingerprint=excluded.partialFingerprint,
                    recoveredFingerprint=excluded.recoveredFingerprint, matchedBytes=excluded.matchedBytes,
                    prefixSHA256=excluded.prefixSHA256, verifiedAt=CURRENT_TIMESTAMP
                """, arguments: [proof.partialAssetID,proof.recoveredAssetID,proof.partialFingerprint,proof.recoveredFingerprint,
                                 proof.matchedBytes,proof.prefixSHA256])
            guard try Self.recoveredClip(in: db, partialID: proof.partialAssetID) != nil else { throw RecoveredClipError.ineligible }
        }
    }

    public func recoveredClip(forPartialID id: String) throws -> RecoveredClipProof? {
        try db.read { try Self.recoveredClip(in: $0, partialID: id) }
    }

    public func activeRecoveredClipIDs() throws -> Set<String> {
        try db.read { try String.fetchSet($0, sql: "SELECT partialAssetID FROM activeRecoveredClip") }
    }

    public func browseableAssetCount() throws -> Int {
        try db.read { try Asset.filter(sql: "id NOT IN (SELECT partialAssetID FROM activeRecoveredClip)").fetchCount($0) }
    }

    private static func recoveredClip(in db: Database, partialID: String) throws -> RecoveredClipProof? {
        try RecoveredClipProof.fetchOne(db, sql: "SELECT * FROM activeRecoveredClip WHERE partialAssetID=?", arguments: [partialID])
    }
}

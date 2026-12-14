import Foundation
import GRDB

extension Catalog {
    private static let posterSourceRevision = """
        COALESCE(a.fingerprint, '') || ':' || a.fileSize || ':' || a.frameRateNum || ':' ||
        a.frameRateDen || ':' || a.durationFrames || ':' || a.startTimecodeFrames || ':' || a.dropFrame
        """

    static func installProxyPosters(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE clipPoster ADD COLUMN version TEXT NOT NULL DEFAULT '';
            CREATE TABLE proxyPoster (
                assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                proxyID TEXT NOT NULL REFERENCES proxy(id) ON DELETE CASCADE,
                sourceRevision TEXT NOT NULL,
                proxyPath TEXT NOT NULL,
                proxyCreatedAt DATETIME NOT NULL,
                fileRevision TEXT NOT NULL,
                version TEXT NOT NULL,
                jpeg BLOB NOT NULL
            );
            CREATE INDEX proxyPoster_record ON proxyPoster(proxyID);
            CREATE VIEW currentProxyPoster AS
                SELECT c.assetID, c.version, c.jpeg
                FROM proxyPoster c JOIN proxy p ON p.id=c.proxyID JOIN asset a ON a.id=c.assetID
                WHERE p.assetID=a.id AND p.status='ready' AND p.mismatch IS NULL AND
                    p.path=c.proxyPath AND p.createdAt=c.proxyCreatedAt AND
                    a.mediaKind='Video' AND c.sourceRevision=(\(posterSourceRevision));
            CREATE VIEW browserPoster AS
                SELECT assetID,version,jpeg FROM currentProxyPoster
                UNION ALL
                SELECT a.id, 'source-' || p.assetID || '-' || p.version,p.jpeg
                FROM clipPoster p JOIN asset a ON a.id=p.assetID
                WHERE p.revision=COALESCE(a.fingerprint,'size:' || a.fileSize)
                  AND NOT EXISTS(SELECT 1 FROM currentProxyPoster c WHERE c.assetID=a.id);
            CREATE VIEW projectBrowserPoster AS
                SELECT assetID,version,jpeg FROM currentProxyPoster
                UNION ALL
                SELECT s.assetID, 'source-' || p.assetID || '-' || p.version,p.jpeg
                FROM projectPosterSource s JOIN clipPoster p ON p.assetID=s.posterID
                WHERE NOT EXISTS(SELECT 1 FROM currentProxyPoster c WHERE c.assetID=s.assetID);
            INSERT INTO catalogSetting(key,value) VALUES ('posterRevision','0');
            """)
        let advance = "UPDATE catalogSetting SET value=CAST(value AS INTEGER)+1 WHERE key='posterRevision';"
        for table in ["clipPoster", "proxyPoster"] {
            for operation in ["INSERT", "UPDATE", "DELETE"] {
                try db.execute(sql: """
                    CREATE TRIGGER \(table)_\(operation)_revision AFTER \(operation) ON \(table)
                    BEGIN \(advance) END
                    """)
            }
        }
        try db.execute(sql: """
            CREATE TRIGGER proxy_poster_eligibility AFTER UPDATE OF status,mismatch,path,createdAt,assetID ON proxy
                WHEN (NEW.status IS NOT OLD.status OR NEW.mismatch IS NOT OLD.mismatch OR
                      NEW.path IS NOT OLD.path OR NEW.createdAt IS NOT OLD.createdAt OR NEW.assetID IS NOT OLD.assetID)
                    AND EXISTS(SELECT 1 FROM proxyPoster WHERE proxyID=OLD.id)
                BEGIN \(advance) END;
            CREATE TRIGGER asset_poster_eligibility AFTER UPDATE OF fingerprint,fileSize,mediaKind,
                detectedMediaKind,frameRateNum,frameRateDen,durationFrames,startTimecodeFrames,dropFrame,fileName,formatName,videoCodec ON asset
                WHEN (NEW.fingerprint IS NOT OLD.fingerprint OR NEW.fileSize IS NOT OLD.fileSize OR
                    NEW.mediaKind IS NOT OLD.mediaKind OR NEW.frameRateNum IS NOT OLD.frameRateNum OR
                    NEW.frameRateDen IS NOT OLD.frameRateDen OR NEW.durationFrames IS NOT OLD.durationFrames OR
                    NEW.startTimecodeFrames IS NOT OLD.startTimecodeFrames OR NEW.dropFrame IS NOT OLD.dropFrame OR
                    NEW.fileName IS NOT OLD.fileName OR NEW.formatName IS NOT OLD.formatName OR NEW.videoCodec IS NOT OLD.videoCodec)
                    AND (EXISTS(SELECT 1 FROM clipPoster WHERE assetID=OLD.id) OR EXISTS(SELECT 1 FROM proxyPoster WHERE assetID=OLD.id))
                BEGIN \(advance) END;
            """)
    }

    public func browserPoster(for assetID: String, inProject: Bool) throws -> Data? {
        try db.read { db in
            try Data.fetchOne(db, sql: "SELECT jpeg FROM \(Self.browserPosterView(inProject: inProject)) WHERE assetID=?",
                              arguments: [assetID])
        }
    }

    public static func browserPosterView(inProject: Bool) -> String {
        inProject ? "projectBrowserPoster" : "browserPoster"
    }

    /// These are managed files. Use their on-disk identity to detect replacements at the same URL.
    public static func proxyPosterFileRevision(at path: String) -> String? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? UInt64 else { return nil }
        let modified = ((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).bitPattern
        let inode = attributes[.systemFileNumber] as? UInt64 ?? 0
        return "\(size)-\(modified)-\(inode)"
    }

    public func cachedProxyPoster(for assetID: String) throws -> (proxy: ProxyRecord, fileRevision: String, version: String)? {
        try db.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT p.*,c.fileRevision AS posterFileRevision,c.version AS posterVersion
                FROM proxyPoster c JOIN currentProxyPoster v ON v.assetID=c.assetID
                JOIN proxy p ON p.id=c.proxyID WHERE c.assetID=?
                """, arguments: [assetID]) else { return nil }
            return (try ProxyRecord(row: row),row["posterFileRevision"],row["posterVersion"])
        }
    }

    public func discardProxyPoster(for proxy: ProxyRecord, version: String) throws -> Bool {
        try db.write { db in
            guard try ProxyRecord.fetchOne(db, key: proxy.id) == proxy else { return false }
            try db.execute(sql: "DELETE FROM proxyPoster WHERE proxyID=? AND version=?",
                           arguments: [proxy.id, version])
            return db.changesCount == 1
        }
    }

    @discardableResult
    public func saveProxyPoster(_ jpeg: Data, for source: Asset, proxy: ProxyRecord,
                                fileRevision: String, replacingVersion: String?) throws -> Bool {
        try db.write { db in
            guard try ProxyRecord.fetchOne(db, key: proxy.id) == proxy,
                  try String.fetchOne(db, sql: "SELECT version FROM currentProxyPoster WHERE assetID=?",
                                      arguments: [source.id]) == replacingVersion else { return false }
            return try Self.storeProxyPoster(db, jpeg, for: source, proxy: proxy, fileRevision: fileRevision)
        }
    }

    @discardableResult
    static func storeProxyPoster(_ db: Database, _ jpeg: Data, for source: Asset, proxy: ProxyRecord, fileRevision: String) throws -> Bool {
        guard !jpeg.isEmpty, proxy.assetID == source.id else { return false }
        try db.execute(sql: """
            INSERT OR REPLACE INTO proxyPoster(assetID,proxyID,sourceRevision,proxyPath,proxyCreatedAt,fileRevision,version,jpeg)
            SELECT a.id,p.id,\(posterSourceRevision),p.path,p.createdAt,?,lower(hex(randomblob(16))),?
            FROM asset a JOIN proxy p ON p.assetID=a.id
            WHERE a.id=? AND a.mediaKind='Video' AND a.fingerprint IS ? AND a.fileSize=? AND
              a.frameRateNum=? AND a.frameRateDen=? AND a.durationFrames=? AND a.startTimecodeFrames=? AND a.dropFrame=? AND
              p.id=? AND p.status='ready' AND p.mismatch IS NULL AND NOT EXISTS(
                  SELECT 1 FROM proxyPoster c WHERE c.assetID=a.id AND c.proxyID=p.id AND
                   c.sourceRevision=(\(posterSourceRevision)) AND c.proxyPath=p.path AND
                   c.proxyCreatedAt=p.createdAt AND c.fileRevision=?
              )
            """, arguments: [fileRevision,jpeg,source.id,source.fingerprint,source.fileSize,source.frameRateNum,
                             source.frameRateDen,source.durationFrames,source.startTimecodeFrames,source.dropFrame,proxy.id,fileRevision])
        return db.changesCount == 1
    }
}

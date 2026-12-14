#if canImport(CryptoKit)
import Foundation
import CryptoKit
import GRDB

/// An administrator creates this receipt after copying and checking a studio proxy on shared storage.
public struct SharedProxyStorage: Codable {
    public struct Move: Codable {
        public let id, source, destination, sourceSignature, destinationSignature, sha256: String
    }
    public let root: String
    public let moves: [Move]

    public static func signature(of url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let bytes = attributes[.size] as? UInt64, let date = attributes[.modificationDate] as? Date,
              let inode = attributes[.systemFileNumber] as? UInt64 else { throw CocoaError(.fileReadCorruptFile) }
        return "|\(bytes)|\(date.timeIntervalSince1970.bitPattern)|\(inode)"
    }

    private static func digest(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 4 * 1024 * 1024), !bytes.isEmpty { hash.update(data: bytes) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func apply(to catalog: Catalog) throws {
        try catalog.db.write { db in
            for move in moves {
                guard let proxy = try ProxyRecord.fetchOne(db, key: move.id), proxy.path == move.source else { continue }
                let target = URL(fileURLWithPath: move.destination).standardizedFileURL.resolvingSymlinksInPath()
                guard target.path.hasPrefix(URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path + "/"),

                      try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM asset WHERE sourcePath=?)", arguments: [target.path]) == false
                else { throw CocoaError(.fileReadCorruptFile) }
                let verifiedSignature = try Self.signature(of: target)
                if verifiedSignature != move.destinationSignature {
                    guard try Self.digest(of: target) == move.sha256, try Self.signature(of: target) == verifiedSignature
                    else { throw CocoaError(.fileReadCorruptFile) }
                }
                if FileManager.default.fileExists(atPath: move.source),
                   try Self.signature(of: URL(fileURLWithPath: move.source)) != move.sourceSignature {
                    throw CocoaError(.fileReadCorruptFile)
                }
                // Preserve only indexes that described the exact verified source revision.
                for table in ["faceScan", "visualGeneration"] {
                    guard let old = try String.fetchOne(db, sql: "SELECT revision FROM \(table) WHERE proxyID=?", arguments: [move.id]),
                          old.hasSuffix(move.sourceSignature) else { continue }
                    let revised = String(old.dropLast(move.sourceSignature.count)) + verifiedSignature
                    try db.execute(sql: "UPDATE \(table) SET revision=? WHERE proxyID=? AND revision=?", arguments:[revised,move.id,old])
                    if table == "faceScan" {
                        for child in ["facePicture", "faceIdentityPrint"] {
                            try db.execute(sql: "UPDATE \(child) SET revision=? WHERE revision=? AND sightingID IN (SELECT id FROM faceSighting WHERE assetID=?)",
                                           arguments:[revised,old,proxy.assetID])
                        }
                    }
                }
                try db.execute(sql:"UPDATE proxy SET path=? WHERE id=?",arguments:[target.path,move.id])
            }
        }
    }
}
#endif

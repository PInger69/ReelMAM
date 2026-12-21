import Foundation
import GRDB

/// Locking clips and removing them from the catalogue. Removal never touches the file on disk.
extension Catalog {
    public struct ClipRemoval: Codable, Equatable, Sendable {
        public var removed: [String]
        /// Selected clips that stayed because they are locked.
        public var locked: [String]
    }

    public func lockedAssetIDs(_ ids: [String]) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return try db.read { db in
            var found = Set<String>()
            for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
                let marks = chunk.map { _ in "?" }.joined(separator: ",")
                found.formUnion(try String.fetchAll(db, sql: "SELECT assetID FROM clipLock WHERE assetID IN (\(marks))",
                                                    arguments: StatementArguments(chunk)))
            }
            return found
        }
    }

    /// Locks or unlocks the clips that exist. Returns how many changed.
    @discardableResult
    public func setLocked(_ ids: [String], locked: Bool, by person: String, at date: Date = Date()) throws -> Int {
        try db.write { db in
            var changed = 0
            for id in ids {
                if locked {
                    guard try Asset.exists(db, key: id) else { continue }
                    try db.execute(sql: "INSERT OR IGNORE INTO clipLock(assetID,lockedBy,lockedAt) VALUES(?,?,?)",
                                   arguments: [id, person, date])
                } else {
                    try db.execute(sql: "DELETE FROM clipLock WHERE assetID=?", arguments: [id])
                }
                changed += db.changesCount
            }
            return changed
        }
    }

    /// Removes unlocked clips from the catalogue and remembers their paths so scans skip them.
    /// Clip metadata cascades; the full-text index has no foreign key and is cleared here.
    public func removeClips(_ ids: [String], by person: String, at date: Date = Date()) throws -> ClipRemoval {
        try db.write { db in
            var result = ClipRemoval(removed: [], locked: [])
            for id in ids {
                guard let asset = try Asset.fetchOne(db, key: id) else { continue }
                if try Bool.fetchOne(db, sql: "SELECT 1 FROM clipLock WHERE assetID=?", arguments: [id]) == true {
                    result.locked.append(id)
                    continue
                }
                try db.execute(sql: "INSERT OR REPLACE INTO removedSource(path,fileName,removedBy,removedAt) VALUES(?,?,?,?)",
                               arguments: [asset.sourcePath, asset.fileName, person, date])
                try db.execute(sql: "DELETE FROM searchIndex WHERE assetID=?", arguments: [id])
                _ = try Asset.deleteOne(db, key: id)
                result.removed.append(id)
            }
            if !result.removed.isEmpty {
                try db.execute(sql: "INSERT OR REPLACE INTO catalogSetting(key,value) VALUES('sourceRemovalRevision',?)",
                               arguments: [UUID().uuidString])
            }
            return result
        }
    }

    /// Remembers a whole folder as removed, so scans skip anything found under it later.
    /// The entry ends in "/" to tell it from a file.
    public func rememberRemovedFolder(_ folder: String, by person: String, at date: Date = Date()) throws {
        let name = (folder as NSString).lastPathComponent
        try db.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO removedSource(path,fileName,removedBy,removedAt) VALUES(?,?,?,?)",
                           arguments: [Self.removedFolderKey(folder), name.isEmpty ? folder : name, person, date])
        }
    }

    public static func removedFolderKey(_ folder: String) -> String { folder.hasSuffix("/") ? folder : folder + "/" }

    /// True when the file, or a folder holding it, was removed from S.A.M.
    public static func isRemoved(_ path: String, in removed: Set<String>) -> Bool {
        guard !removed.isEmpty else { return false }
        for candidate in Set([path, URL(fileURLWithPath: path).resolvingSymlinksInPath().path]) {
            if removed.contains(candidate) { return true }
            var folder = (candidate as NSString).deletingLastPathComponent
            while folder.count > 1 {
                if removed.contains(folder + "/") { return true }
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
        return false
    }

    public func removedSourcePaths() throws -> Set<String> {
        try db.read { try String.fetchSet($0, sql: "SELECT path FROM removedSource") }
    }

    /// Lets a removed file be catalogued again by the next scan.
    @discardableResult
    public func restoreRemovedSources(under folder: String) throws -> Int {
        let prefix = folder == "/" ? "/" : folder + "/"
        return try db.write { db in
            try db.execute(sql: "DELETE FROM removedSource WHERE path=? OR instr(path,?)=1", arguments: [folder, prefix])
            return db.changesCount
        }
    }
}

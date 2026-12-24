import Foundation
import GRDB

/// Tags S.A.M. finds by itself in pictures the catalogue already holds: the sampled frames of an
/// indexed proxy, or the poster of a still or a clip without one. Source media is never opened.
/// Tags people wrote are left alone, and a finding an editor removes from a clip stays removed.
public struct PictureTagWork: Hashable, Sendable {
    public var assetID: String
    /// What the tags were made from. A new proxy index, poster or model makes the clip due again.
    public var revision: String
    /// The indexed proxy whose frames are used; nil means the poster.
    public var proxyID: String?
}

extension Catalog {
    static func installPictureTags(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE pictureTagScan(
                assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                revision TEXT NOT NULL, problem TEXT, scannedAt DATETIME NOT NULL
            );
            CREATE TABLE pictureTagRejection(
                assetID TEXT NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                kind TEXT NOT NULL, label TEXT NOT NULL,
                rejectedBy TEXT NOT NULL, rejectedAt DATETIME NOT NULL,
                PRIMARY KEY(assetID,kind,label)
            ) WITHOUT ROWID;
            """)
    }

    /// Partial clips (video with no length) are left out: a tag would undo their link to the recovered copy.
    /// Everything whose pictures have not been looked at in their present form.
    public func pendingPictureTags(model: String) throws -> [PictureTagWork] {
        try db.read { db in
            var work: [String: PictureTagWork] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT v.assetID,v.version FROM \(Self.browserPosterView(inProject: true)) v JOIN asset a ON a.id=v.assetID
                WHERE NOT (a.mediaKind='Video' AND a.durationFrames=0)
                """) {
                let id: String = row["assetID"], version: String = row["version"]
                work[id] = PictureTagWork(assetID: id, revision: "\(model)|poster|\(version)")
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT p.assetID,g.proxyID,g.revision FROM visualGeneration g JOIN proxy p ON p.id=g.proxyID
                WHERE g.complete=1 AND p.status='ready' AND p.mismatch IS NULL ORDER BY g.proxyID
                """) {
                let id: String = row["assetID"], proxy: String = row["proxyID"], revision: String = row["revision"]
                work[id] = PictureTagWork(assetID: id, revision: "\(model)|frames|\(proxy)|\(revision)", proxyID: proxy)
            }
            for row in try Row.fetchAll(db, sql: "SELECT assetID,revision FROM pictureTagScan") {
                let id: String = row["assetID"], revision: String = row["revision"]
                if work[id]?.revision == revision { work[id] = nil }
            }
            return work.values.sorted { $0.assetID < $1.assetID }
        }
    }

    /// The frames to look at: about one every ten seconds, and no more than `limit` in a long clip.
    public func pictureTagFrames(proxyID: String, asset: Asset, limit: Int = 240) throws -> (frames: [Int], interval: Double) {
        let all = try db.read { try Int.fetchAll($0, sql: "SELECT frame FROM visualSample WHERE proxyID=? ORDER BY frame", arguments: [proxyID]) }
        guard all.count > 1, let first = all.first, let last = all.last else { return (all, max(asset.durationSeconds, 0)) }
        let spacing = asset.frameRate.seconds(forFrames: last - first) / Double(all.count - 1)
        let step = max(1, Int((10 / max(spacing, 0.001)).rounded()), Int((Double(all.count) / Double(limit)).rounded(.up)))
        return (stride(from: 0, to: all.count, by: step).map { all[$0] }, spacing * Double(step))
    }

    public func pictureTagImage(_ work: PictureTagWork, frame: Int?) throws -> Data? {
        guard let proxy = work.proxyID, let frame else { return try browserPoster(for: work.assetID, inProject: true) }
        return try db.read { try Data.fetchOne($0, sql: "SELECT thumbnail FROM visualSample WHERE proxyID=? AND frame=?", arguments: [proxy, frame]) }
    }

    /// Replaces what S.A.M. found in this clip before. `problem` records pictures that could not be read,
    /// so one damaged picture is not tried again until it changes.
    public func savePictureTags(_ tags: [SceneTag], for work: PictureTagWork, problem: String? = nil) throws {
        try db.write { db in
            guard try Asset.exists(db, key: work.assetID) else { return }
            try db.execute(sql: "DELETE FROM sceneTag WHERE assetID=? AND userEdited=0 AND kind IN ('label','text')", arguments: [work.assetID])
            let rejected = try Set(Row.fetchAll(db, sql: "SELECT kind,label FROM pictureTagRejection WHERE assetID=?", arguments: [work.assetID])
                .map { ($0["kind"] as String) + "\n" + ($0["label"] as String) })
            for tag in tags where tag.assetID == work.assetID && !rejected.contains(tag.kind.rawValue + "\n" + tag.label) { try tag.insert(db) }
            try db.execute(sql: "INSERT OR REPLACE INTO pictureTagScan(assetID,revision,problem,scannedAt) VALUES (?,?,?,?)",
                           arguments: [work.assetID, work.revision, problem, Date()])
            try Self.reindex(db, assetID: work.assetID)
        }
    }

    /// An editor says S.A.M. got this wrong: it goes from this clip, and later scans leave it out.
    public func rejectPictureTag(assetID: String, kind: TagKind, label: String, by reviewer: String) throws {
        guard kind == .label || kind == .text, !label.isEmpty else { throw ClipReviewError.invalid }
        try db.write { db in
            guard try Asset.exists(db, key: assetID) else { throw ClipReviewError.missing }
            try db.execute(sql: "DELETE FROM sceneTag WHERE assetID=? AND kind=? AND label=? AND userEdited=0",
                           arguments: [assetID, kind.rawValue, label])
            guard db.changesCount > 0 else { return }
            try db.execute(sql: "INSERT OR REPLACE INTO pictureTagRejection(assetID,kind,label,rejectedBy,rejectedAt) VALUES (?,?,?,?,?)",
                           arguments: [assetID, kind.rawValue, label, reviewer, Date()])
            try Self.reindex(db, assetID: assetID)
        }
    }
}

/// Wording for what Apple's picture classifier reports.
public enum PictureVocabulary {
    /// Categories too broad to search for, and guesses about a person's age.
    static let left: Set<String> = [
        "structure", "material", "machine", "container", "conveyance", "portal", "land", "liquid", "textile", "cord",
        "wood processed", "consumer electronics", "optical equipment", "blue sky", "water body", "interior room",
        "art", "decoration", "frame", "raw metal", "adult", "teen", "child", "baby",
    ]
    static let wording = ["speakers music": "speakers", "sunset sunrise": "sunset or sunrise", "interior shop": "shop"]

    public static func label(_ identifier: String) -> String? {
        let name = identifier.replacingOccurrences(of: "_", with: " ").lowercased()
        return left.contains(name) ? nil : wording[name] ?? name
    }

    /// Text worth keeping: three or more letters or digits, not a smear of symbols.
    public static func text(_ raw: String) -> String? {
        let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let useful = text.filter { $0.isLetter || $0.isNumber }.count
        return useful >= 3 && useful * 2 >= text.count && text.count <= 120 ? text : nil
    }
}

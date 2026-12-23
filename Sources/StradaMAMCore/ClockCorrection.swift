import Foundation
import GRDB

/// What to add to a clip's timecode to reach the true time of day, when its camera's clock was wrong.
/// The clip keeps its recorded timecode everywhere it identifies the file: exports, proxies and Resolve.
public struct ClockCorrection: Codable, FetchableRecord, Equatable, Sendable {
    public let assetID: String
    public let seconds: Double
    public let setBy: String
    public let setAt: Date

    /// The clip's start as the synced cameras would have stamped it, to the nearest frame.
    public func startTimecode(of asset: Asset) -> Timecode {
        let day = max(Timecode(asset.dropFrame ? "24:00:00;00" : "24:00:00:00", rate: asset.frameRate)?.frames ?? 1, 1)
        let frames = asset.startTimecodeFrames + Int((seconds * Self.framesPerSecond(asset)).rounded())
        return Timecode(frames: ((frames % day) + day) % day, rate: asset.frameRate, dropFrame: asset.dropFrame)
    }

    /// Timecode frames that pass in one second of the clock the timecode counts.
    public static func framesPerSecond(_ asset: Asset) -> Double {
        asset.dropFrame ? asset.frameRate.fps : Double(max(asset.frameRate.nominal, 1))
    }
}

extension Catalog {
    public func clockCorrection(forAsset id: String) throws -> ClockCorrection? {
        try db.read { try ClockCorrection.fetchOne($0, sql: "SELECT * FROM clockCorrection WHERE assetID=?", arguments: [id]) }
    }

    /// Corrected clips under one folder, which ends in a slash, and the seconds each carries.
    public func clockCorrections(under folder: String) throws -> [String: Double] {
        try db.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.assetID, c.seconds FROM clockCorrection c JOIN asset a ON a.id=c.assetID WHERE substr(a.sourcePath,1,?)=?
                """, arguments: [folder.unicodeScalars.count, folder])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["assetID"], $0["seconds"]) })
        }
    }

    /// Nil when the clip is not in the catalogue. Zero or no seconds removes the correction.
    @discardableResult
    public func setClockCorrection(assetID: String, seconds: Double?, by person: String, at date: Date = Date()) throws -> Asset? {
        try db.write { db in
            guard let asset = try Asset.fetchOne(db, key: assetID) else { return nil }
            if let seconds, seconds.isFinite, seconds != 0, abs(seconds) < 86_400 {
                try db.execute(sql: "INSERT OR REPLACE INTO clockCorrection(assetID,seconds,setBy,setAt) VALUES(?,?,?,?)",
                               arguments: [assetID, seconds, person, date])
            } else {
                try db.execute(sql: "DELETE FROM clockCorrection WHERE assetID=?", arguments: [assetID])
            }
            return asset
        }
    }
}

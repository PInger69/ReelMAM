import Foundation
import GRDB

/// A project's editorial decisions follow its catalog asset when media goes offline.
public struct ClipReview: Codable, Equatable, Sendable, FetchableRecord, TableRecord {
    public static let databaseTableName = "clipReview"
    public var assetID: String
    public var take: String
    public var usage: String
    public var priority: String? = nil
    public var footage: String
    public var reviewedBy: String
    public var reviewedAt: Date
}

public enum ClipReviewField: String, CaseIterable, Sendable {
    case take, usage, footage, priority

    public func accepts(_ value: String) -> Bool {
        if value.isEmpty { return true }
        switch self {
        case .priority: return ["high","normal","low"].contains(value)
        case .take: return ["good", "bad"].contains(value)
        case .usage: return ["use", "hold", "avoid"].contains(value)
        case .footage: return ["principal", "broll", "bts", "interview", "reference", "vertical"].contains(value)
        }
    }

    /// Unmarked includes clips which have never had a review row. Apply before paging.
    public func predicate(assetID: String, value: String) -> (sql: String, value: String) {
        let column = rawValue
        if value == "unmarked" {
            return ("\(assetID) NOT IN (SELECT assetID FROM clipReview WHERE \(column) != ?)", "")
        }
        return ("\(assetID) IN (SELECT assetID FROM clipReview WHERE \(column) = ?)", value)
    }
}

public enum ClipReviewError: Error { case missing, conflict, invalid }

extension Catalog {
    public func updateReview(assetID: String, field: ClipReviewField, from previous: String, to value: String,
                             reviewer: String) throws -> ClipReview {
        guard field.accepts(value), field.accepts(previous) else { throw ClipReviewError.invalid }
        return try db.write { db in
            guard try Asset.fetchOne(db, key: assetID) != nil else { throw ClipReviewError.missing }
            let column = field.rawValue
            let current = try String.fetchOne(db, sql: "SELECT \(column) FROM clipReview WHERE assetID=?", arguments: [assetID]) ?? ""
            guard current == previous || current == value else { throw ClipReviewError.conflict }
            if current != value {
                try db.execute(sql: """
                    INSERT INTO clipReview(assetID,\(column),reviewedBy,reviewedAt) VALUES(?,?,?,?)
                    ON CONFLICT(assetID) DO UPDATE SET \(column)=excluded.\(column),
                        reviewedBy=excluded.reviewedBy,reviewedAt=excluded.reviewedAt
                    """, arguments: [assetID, value, reviewer, Date()])
            }
            return try ClipReview.fetchOne(db, key: assetID) ?? ClipReview(assetID: assetID, take: "", usage: "", footage: "",
                                                                          reviewedBy: reviewer, reviewedAt: Date())
        }
    }
}

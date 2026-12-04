import Foundation
import GRDB

public struct CastBinClip: Codable, Sendable {
    public let id, fileName, formatName, startTimecode: String
    public let reelName: String?
    public let durationSeconds, seconds: Double
    public let matchTimecode: String
    public let snippet: String?
    public let posterRevision: String?
}

public struct CastBinPage: Codable, Sendable {
    public let total, offset, castTotal, transcribed: Int
    public let items: [CastBinClip]
}

extension Catalog {
    // A membership entry survives as long as any sample links the person and clip.
    static func installCastBins(_ db: Database) throws {
        try db.execute(sql: """
            CREATE INDEX face_membership_time ON faceSighting(personID, assetID, timeSeconds);
            CREATE TABLE clipCast (
                personID TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
                assetID TEXT NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                firstSeconds REAL NOT NULL, PRIMARY KEY(personID, assetID)
            ) WITHOUT ROWID;
            CREATE INDEX cast_by_clip ON clipCast(assetID,personID);
            INSERT INTO clipCast SELECT personID,assetID,MIN(timeSeconds) FROM faceSighting
                WHERE personID IS NOT NULL GROUP BY personID,assetID;
            ALTER TABLE bin ADD COLUMN castMemberIDs TEXT;
            ALTER TABLE transcriptSegment ADD COLUMN speakerPersonID TEXT REFERENCES person(id) ON DELETE SET NULL;
            CREATE VIRTUAL TABLE spokenWords USING fts5(text, content='transcriptSegment', content_rowid='rowid',
                tokenize='unicode61 remove_diacritics 2');
            INSERT INTO spokenWords(spokenWords) VALUES('rebuild');
            CREATE TRIGGER words_insert AFTER INSERT ON transcriptSegment BEGIN
                INSERT INTO spokenWords(rowid,text) VALUES(NEW.rowid, NEW.text);
            END;
            CREATE TRIGGER words_delete AFTER DELETE ON transcriptSegment BEGIN
                INSERT INTO spokenWords(spokenWords,rowid,text) VALUES('delete',OLD.rowid, OLD.text);
            END;
            CREATE TRIGGER words_update AFTER UPDATE OF text ON transcriptSegment BEGIN
                INSERT INTO spokenWords(spokenWords,rowid,text) VALUES('delete',OLD.rowid, OLD.text);
                INSERT INTO spokenWords(rowid,text) VALUES(NEW.rowid, NEW.text);
            END;
            ALTER TABLE faceScan ADD COLUMN poster BLOB;
            """)
        let add = """
            INSERT INTO clipCast SELECT NEW.personID,NEW.assetID,NEW.timeSeconds WHERE NEW.personID IS NOT NULL
            ON CONFLICT(personID,assetID) DO UPDATE SET firstSeconds=excluded.firstSeconds WHERE excluded.firstSeconds<firstSeconds;
            """
        let remove = """
            DELETE FROM clipCast WHERE personID=OLD.personID AND assetID=OLD.assetID AND firstSeconds=OLD.timeSeconds;
            INSERT OR IGNORE INTO clipCast SELECT personID,assetID,timeSeconds FROM faceSighting
                WHERE personID=OLD.personID AND assetID=OLD.assetID ORDER BY timeSeconds LIMIT 1;
            """
        try db.execute(sql: """
            CREATE TRIGGER cast_insert AFTER INSERT ON faceSighting BEGIN \(add) END;
            CREATE TRIGGER cast_delete AFTER DELETE ON faceSighting BEGIN \(remove) END;
            CREATE TRIGGER cast_update AFTER UPDATE OF personID,assetID,timeSeconds ON faceSighting
            WHEN OLD.personID IS NOT NEW.personID OR OLD.assetID!=NEW.assetID OR OLD.timeSeconds!=NEW.timeSeconds
            BEGIN \(remove) \(add) END;
            """)
    }

    static func castPredicate(_ count: Int) -> String {
        let marks = Array(repeating: "?", count: count).joined(separator: ",")
        return """
            SELECT c.assetID,MIN(c.firstSeconds) AS firstSeconds FROM clipCast c
            JOIN person p ON p.id=c.personID WHERE c.personID IN (\(marks)) AND LENGTH(TRIM(p.name))>0
            GROUP BY c.assetID HAVING COUNT(*)=\(count)
            """
    }

    public func castBinPage(people: [String], spoken: String, speakerID: String?, metadata: String,
                            offset: Int, limit: Int, review: [String:String] = [:], inProject: Bool = false) throws -> CastBinPage {
        let ids = Array(Set(people)).sorted()
        guard !ids.isEmpty else { return CastBinPage(total: 0, offset: 0, castTotal: 0, transcribed: 0, items: []) }
        let words = spoken.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        if !spoken.isEmpty && words.isEmpty { return CastBinPage(total: 0, offset: 0, castTotal: 0, transcribed: 0, items: []) }
        let useDialogue = !words.isEmpty || speakerID != nil
        var args = StatementArguments(ids)
        var sql = "WITH members AS (" + Self.castPredicate(ids.count) + ")"
        if useDialogue {
            var filter = [String]()
            let joinFTS = words.isEmpty ? "" : "JOIN spokenWords ON spokenWords.rowid=s.rowid"
            if !words.isEmpty { filter.append("spokenWords MATCH ?"); args += ["\"" + words + "\""] }
            if let speakerID {
                filter.append("""
                    (s.speakerPersonID=? OR (s.speakerPersonID IS NULL AND s.speaker IS NOT NULL AND
                    (SELECT COUNT(*) FROM person p WHERE p.name=s.speaker COLLATE NOCASE)=1 AND
                    EXISTS(SELECT 1 FROM person p WHERE p.id=? AND p.name=s.speaker COLLATE NOCASE)))
                    """)
                args += [speakerID, speakerID]
            }
            sql += """
                , lines AS (SELECT s.assetID,s.startSeconds,s.text,
                    ROW_NUMBER() OVER (PARTITION BY s.assetID ORDER BY s.startSeconds,s.id) AS pos
                    FROM members m JOIN transcriptSegment s ON s.assetID=m.assetID \(joinFTS)
                    WHERE \(filter.joined(separator: " AND ")))
                """
        }
        let join = useDialogue ? " JOIN lines l ON l.assetID=a.id AND l.pos=1" : ""
        let times = useDialogue ? "l.startSeconds AS seconds,l.text AS snippet" : "m.firstSeconds AS seconds,NULL AS snippet"
        sql += ", results AS (SELECT a.*,\(times) FROM members m JOIN asset a ON a.id=m.assetID\(join)"
        var metadataFilters: [String] = []
        for part in metadata.split(whereSeparator: { $0.isWhitespace }) {
            metadataFilters.append("instr(lower(a.fileName||' '||coalesce(a.reelName,'')||' '||a.formatName||' '||coalesce(a.volumeName,'')||' '||coalesce(a.notes,'')),lower(?))>0")
            args += [String(part)]
        }
        if let kind = review["mediaKind"], !kind.isEmpty {
            metadataFilters.append("a.mediaKind = ?")
            args += [kind]
        }
        for field in ClipReviewField.allCases {
            if let value = review[field.rawValue], !value.isEmpty {
                let filter = field.predicate(assetID: "a.id", value: value)
                metadataFilters.append(filter.sql)
                args += [filter.value]
            }
        }
        if !metadataFilters.isEmpty { sql += " WHERE " + metadataFilters.joined(separator: " AND ") }
        sql += ") "
        return try db.read { db in
            let coverage = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS clips,COUNT(CASE WHEN EXISTS(SELECT 1 FROM transcriptSegment t
                    WHERE t.assetID=m.assetID AND LENGTH(TRIM(t.text))>0) THEN 1 END) AS transcribed
                    FROM (\(Self.castPredicate(ids.count))) m
                """, arguments: StatementArguments(ids))!
            let total = try Int.fetchOne(db, sql: sql + "SELECT COUNT(*) FROM results", arguments: args) ?? 0
            let start = max(0, offset)
            let posterView = Self.browserPosterView(inProject: inProject)
            let rows = try Row.fetchAll(db, sql: sql + """
                SELECT r.*, (SELECT version FROM \(posterView) WHERE assetID=r.id) AS posterRevision
                FROM results r ORDER BY COALESCE(capturedAt,importedAt),fileName,id LIMIT ? OFFSET ?
                """, arguments: args + [limit,start])
            return CastBinPage(total: total, offset: start, castTotal: coverage["clips"], transcribed: coverage["transcribed"], items: try rows.map { row in
                let a = try Asset(row: row), seconds: Double = row["seconds"]
                return CastBinClip(id: a.id, fileName: a.fileName, formatName: a.pictureFormatName,
                    startTimecode: a.startTimecode.description, reelName: a.reelName, durationSeconds: a.durationSeconds,
                    seconds: seconds, matchTimecode: a.timecode(atFrame: a.frameRate.frames(forSeconds: seconds)).description,
                    snippet: row["snippet"], posterRevision: row["posterRevision"])
            })
        }
    }

    public func saveCastBin(people: [String], name: String) throws -> Bin? {
        let ids = Set(people).sorted()
        return try db.write { db in
            guard !ids.isEmpty, try Person.filter(ids.contains(Column("id")) && Column("name") != nil).fetchCount(db) == ids.count else { return nil }
            let key = ids.joined(separator: ",")
            if let existing = try Bin.filter(Column("castMemberIDs") == key && Column("name") == name).fetchOne(db) { return existing }
            var bin = Bin(name: name)
            bin.castMemberIDs = key
            try bin.insert(db)
            return bin
        }
    }
}

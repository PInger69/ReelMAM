import Foundation
import GRDB

public enum FaceIdentityModel {
    public static let id = "sface:0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79:vision5-v1"
    // Trial cutoffs for cosine similarity and the lead over a competing identity.
    static let minimum: Float = 0.45
    static let margin: Float = 0.06
    static let automaticMinimum: Float = 0.58
    static let automaticMargin: Float = 0.12
}

public struct FaceAppearance: Codable, Sendable {
    public let candidate, portrait, clip, asset: String
    public let currentName: String?
    public let seconds: Double
    public let confirmed: Bool
    init(_ row: Row) {
        candidate = row["personID"]; portrait = row["id"]; clip = row["fileName"]; asset = row["assetID"]
        seconds = row["timeSeconds"]; confirmed = row["confirmed"]; currentName = row["name"]
    }
}

public struct FaceMatchPage: Codable, Sendable {
    public let name: String
    public let references: Int
    public let matches: [FaceAppearance]
}
public struct CastLabelSuggestion: Codable, Sendable {
    public let appearance: FaceAppearance
    public let target: Person
}
public struct CastLabelReview: Codable, Sendable {
    public let suggestions: [CastLabelSuggestion]
    public let appearances, clips: Int
    public let missingReferences: [String]
}

public struct FaceAppearancePage: Codable, Sendable {
    public let people: [Person]
    public let items: [FaceAppearance]
    public let more: Bool
    public let referenceCount, referenceClips: Int
}
public struct FaceTrialPerson: Codable {
    public let person: Person
    public let clips: Int
    public var correct = 0, wrong = 0, missed = 0, insufficient = 0
}
public struct FaceTrialResult: Codable {
    public var people: [FaceTrialPerson] = []
    public var correct = 0, wrong = 0, missed = 0, insufficient = 0
}
extension Catalog {
    private static let visibleFaces = """
        WITH visible AS (
          SELECT f.id,f.personID,f.assetID,f.timeSeconds,f.width*f.height AS area,a.fileName,p.name,g.revision,
                 r.sightingID IS NOT NULL AS confirmed
          FROM faceSighting f JOIN person p ON p.id=f.personID JOIN asset a ON a.id=f.assetID
          JOIN faceScan g ON g.assetID=f.assetID JOIN facePicture i ON i.sightingID=f.id AND i.revision=g.revision
          LEFT JOIN faceIdentityReference r ON r.sightingID=f.id AND r.personID=f.personID
          WHERE g.revision IN (SELECT value FROM json_each(?))
        )
        """
    static func recordFaceReference(_ db: Database, sighting: String, person: String) throws {
        try db.execute(sql: """
            INSERT INTO faceIdentityReference(sightingID,personID) VALUES (?,?)
            ON CONFLICT(sightingID) DO UPDATE SET personID=excluded.personID
            """, arguments: [sighting,person])
    }

    public func faceAppearances(person: String, clip: String, offset: Int, allowed: String,
                                newClips: Bool = false, assetID: String? = nil, samples: Bool = false) throws -> FaceAppearancePage {
        try db.read { db in
            let indexed = Self.visibleFaces + """
                 , indexed AS (
                   SELECT v.* FROM visible v JOIN faceIdentityPrint x ON x.sightingID=v.id
                   WHERE v.personID=? AND x.revision=v.revision AND x.model=? AND x.embedding IS NOT NULL
                 )
                """
            let arguments: StatementArguments = [allowed,person,FaceIdentityModel.id]
            let coverage = try Row.fetchOne(db, sql: indexed + " SELECT COUNT(*) AS n, COUNT(DISTINCT assetID) AS clips FROM indexed WHERE confirmed",
                                           arguments: arguments)!
            let rows: [Row]
            if newClips {
                // Give the operator one usable crop per clip that has no usable reference for this person.
                rows = try Row.fetchAll(db, sql: indexed + """
                     , candidates AS (
                       SELECT i.*,ROW_NUMBER() OVER (PARTITION BY assetID ORDER BY area DESC,timeSeconds,id) AS position
                       FROM indexed i WHERE NOT confirmed AND instr(lower(fileName),lower(?))>0
                         AND (? IS NULL OR assetID=?)
                         AND NOT EXISTS (SELECT 1 FROM indexed ref WHERE ref.confirmed AND ref.assetID=i.assetID)
                     )
                     SELECT * FROM candidates WHERE position=1 ORDER BY fileName,assetID LIMIT 25 OFFSET ?
                    """, arguments: arguments + [clip,assetID,assetID,offset])
            } else {
                rows = try Row.fetchAll(db, sql: Self.visibleFaces + """
                    , perClip AS (
                      SELECT v.*, ROW_NUMBER() OVER (PARTITION BY assetID ORDER BY confirmed DESC,area DESC,timeSeconds,id) AS position
                      FROM visible v WHERE personID=? AND instr(lower(fileName),lower(?))>0 AND (? IS NULL OR assetID=?)
                    )
                    SELECT * FROM perClip WHERE (? OR position=1) ORDER BY fileName,assetID,timeSeconds,id LIMIT 25 OFFSET ?
                    """, arguments: [allowed,person,clip,assetID,assetID,samples,offset])
            }
            let people = try Person.fetchAll(db, sql: Self.visibleFaces + """
                 SELECT DISTINCT personID AS id,name FROM visible WHERE length(trim(name))>0 ORDER BY name COLLATE NOCASE,id
                """, arguments: [allowed])
            return FaceAppearancePage(people: people, items: rows.prefix(24).map(FaceAppearance.init), more: rows.count>24,
                                      referenceCount:coverage["n"],referenceClips:coverage["clips"])
        }
    }

    /// Correct or confirm one sampled appearance without changing any other sighting or the clip's transcript.
    public func labelAppearance(id: String, previous: String, previousName: String, target: String?, name: String,
                                allowed: String, expectedConfirmed: Bool? = nil) throws -> Person? {
        try db.write { db in
            guard let row = try Row.fetchOne(db, sql: Self.visibleFaces + " SELECT * FROM visible WHERE id=? AND personID=?",
                                            arguments: [allowed,id,previous]), (row["name"] as String? ?? "") == previousName else { return nil }
            if let expectedConfirmed, expectedConfirmed != (row["confirmed"] as Bool) { return nil }
            let person: Person
            if let target {
                guard let existing = try Person.fetchOne(db, sql: Self.visibleFaces + " SELECT personID AS id,name FROM visible WHERE personID=? AND name=? LIMIT 1",
                                                        arguments: [allowed,target,name]) else { return nil }
                person = existing
            } else {
                guard !name.isEmpty else { return nil }
                let matches = try Person.filter(sql: "name=? COLLATE NOCASE",arguments:[name]).fetchAll(db)
                if matches.count == 1, let existing = matches.first { person = existing }
                else if matches.isEmpty {
                    person = Person(name: name)
                    try person.insert(db)
                } else { return nil }
            }
            try Self.assignAppearance(db, id: id, previous: previous, target: person.id, asset: row["assetID"])
            return person
        }
    }

    private static func assignAppearance(_ db: Database, id: String, previous: String, target: String, asset: String) throws {
        try db.execute(sql: "UPDATE faceSighting SET personID=? WHERE id=?", arguments: [target,id])
        try recordFaceReference(db, sighting: id, person: target)
        try db.execute(sql: "DELETE FROM declinedFaceMatch WHERE candidate=?", arguments: [id])
        if previous != target {
            try db.execute(sql: """
                DELETE FROM person WHERE id=? AND coalesce(name,'')='' AND NOT EXISTS(SELECT 1 FROM faceSighting WHERE personID=?)
                """, arguments: [previous,previous])
            try reindex(db, assetID: asset)
        }
    }

    private struct Reference: Equatable {
        let person, asset, sighting, revision: String
        let vector: [Float]
    }
    private static func references(_ db: Database, allowed: String) throws -> [Reference] {
        let rows = try Row.fetchAll(db, sql: visibleFaces + """
            , perClip AS (
              SELECT v.*,row_number() OVER (PARTITION BY personID,assetID ORDER BY timeSeconds,id) AS k
              FROM visible v JOIN faceIdentityPrint x ON x.sightingID=v.id AND x.revision=v.revision AND x.model=?
              WHERE v.confirmed AND length(v.name)>0 AND x.embedding IS NOT NULL
            ), samples AS (SELECT *,row_number() OVER (PARTITION BY personID ORDER BY k,assetID,timeSeconds,id) AS n FROM perClip)
            SELECT v.personID,v.assetID,v.id,v.revision,x.embedding FROM samples v JOIN faceIdentityPrint x ON x.sightingID=v.id AND x.model=?
            WHERE n<=24 ORDER BY v.personID,n
            """, arguments:[allowed,FaceIdentityModel.id,FaceIdentityModel.id])
        return rows.map {
            Reference(person:$0["personID"],asset:$0["assetID"],sighting:$0["id"],revision:$0["revision"],
                      vector:FaceSighting.vector(from:$0["embedding"]))
        }
    }

    private static func winner(_ vector: [Float], references: [Reference], minimum: Float = FaceIdentityModel.minimum,
                               margin: Float = FaceIdentityModel.margin) -> (person: String, score: Float)? {
        var scores: [String:Float] = [:]
        for ref in references {
            let score = FaceClusterer.cosineSimilarity(vector, ref.vector)
            scores[ref.person] = max(scores[ref.person] ?? -1,score)
        }
        let ranked = scores.sorted { $0.value > $1.value }
        guard let first = ranked.first, first.value >= minimum,
              first.value - (ranked.dropFirst().first?.value ?? -1) >= margin else { return nil }
        return (first.key, first.value)
    }

    /// The worker reconsiders older unknown faces whenever a usable human reference changes.
    public func faceLearningVersion(allowed: String) throws -> String {
        try db.read { db in
            try Self.references(db, allowed: allowed).map { "\($0.person):\($0.sighting):\($0.revision)" }.joined(separator: "|")
        }
    }

    /// Reuse the verified prints already in the project. Predictions contribute to clip search but
    /// never become reference examples unless an operator explicitly confirms an appearance.
    @discardableResult public func linkRecognizedFaces(allowed: String, sightingIDs: [String]? = nil) throws -> Int {
        struct Match {
            let id, candidate, person, asset, revision: String
            let time: Double
        }
        let (references, matches) = try db.read { db -> ([Reference], [Match]) in
            let refs = try Self.references(db, allowed: allowed)
            guard !refs.isEmpty else { return ([], []) }
            let ids = try sightingIDs.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
            let rows = try Row.fetchCursor(db, sql: Self.visibleFaces + """
                SELECT v.*,x.embedding FROM visible v JOIN faceIdentityPrint x
                  ON x.sightingID=v.id AND x.revision=v.revision AND x.model=?
                WHERE NOT v.confirmed AND coalesce(v.name,'')='' AND x.embedding IS NOT NULL
                  AND (? IS NULL OR v.id IN (SELECT value FROM json_each(?)))
                """, arguments: [allowed,FaceIdentityModel.id,ids,ids])
            var matches: [Match] = []
            while let row = try rows.next() {
                guard let result = Self.winner(FaceSighting.vector(from:row["embedding"]), references:refs,
                                               minimum:FaceIdentityModel.automaticMinimum, margin:FaceIdentityModel.automaticMargin)
                else { continue }
                matches.append(Match(id:row["id"],candidate:row["personID"],person:result.person,asset:row["assetID"],
                                     revision:row["revision"],time:row["timeSeconds"]))
            }
            return (refs,matches)
        }
        guard !matches.isEmpty else { return 0 }
        return try db.write { db in
            guard try Self.references(db, allowed: allowed) == references else { return 0 }
            var assets = Set<String>(), linked = 0
            // If two detections in one frame both point to the same person, leave both for review.
            let byAsset = Dictionary(grouping: matches, by: \.asset)
            for candidates in byAsset.values {
                let byTime = Dictionary(grouping: candidates, by: \.time)
                for frame in byTime.values {
                    let people = Dictionary(grouping: frame, by: \.person)
                    for matches in people.values where matches.count == 1 {
                        let match = matches[0]
                        try db.execute(sql: """
                            UPDATE faceSighting SET personID=?
                            WHERE id=? AND personID=? AND EXISTS (
                                SELECT 1 FROM faceScan WHERE assetID=? AND revision=?
                            ) AND EXISTS (
                                SELECT 1 FROM person WHERE id=? AND coalesce(name,'')=''
                            ) AND NOT EXISTS (
                                SELECT 1 FROM declinedFaceMatch WHERE candidate=? AND target=?
                            ) AND NOT EXISTS (
                                SELECT 1 FROM faceIdentityReference WHERE sightingID=?
                            ) AND NOT EXISTS (
                                SELECT 1 FROM faceSighting WHERE assetID=? AND timeSeconds=? AND personID=?
                            )
                            """, arguments: [match.person,match.id,match.candidate,match.asset,match.revision,match.candidate,
                                             match.id,match.person,match.id,match.asset,match.time,match.person])
                        if db.changesCount == 1 { assets.insert(match.asset); linked += 1 }
                    }
                }
            }
            for asset in assets {
                try db.execute(sql: "DELETE FROM searchIndex WHERE assetID=? AND kind='person'", arguments: [asset])
                try Self.indexPeople(db, assetID: asset)
            }
            if linked > 0 {
                try db.execute(sql: """
                    DELETE FROM person WHERE coalesce(name,'')=''
                    AND id NOT IN (SELECT personID FROM faceSighting WHERE personID IS NOT NULL)
                    """)
            }
            return linked
        }
    }

    /// Evaluate only operator-confirmed appearances, withholding every sample from the query clip.
    public func faceTrial(allowed: String) throws -> FaceTrialResult {
        try db.read { db in
            let refs = try Self.references(db, allowed: allowed)
            let visiblePeople = try Self.visiblePeople(db, allowed: allowed)
            let byPerson = Dictionary(grouping:refs, by: \.person)
            var counts = FaceTrialResult()
            for person in visiblePeople.values.sorted(by: { ($0.name ?? "", $0.id) < ($1.name ?? "", $1.id) }) {
                let samples = byPerson[person.id] ?? []
                var row = FaceTrialPerson(person:person, clips:Set(samples.map(\.asset)).count)
                for ref in samples {
                    let heldOut = refs.filter { $0.asset != ref.asset }
                    guard heldOut.contains(where: { $0.person == ref.person }), heldOut.contains(where: { $0.person != ref.person }) else {
                        row.insufficient += 1; continue
                    }
                    guard let result = Self.winner(ref.vector, references: heldOut) else { row.missed += 1; continue }
                    if result.person == ref.person { row.correct += 1 } else { row.wrong += 1 }
                }
                counts.people.append(row)
                counts.correct += row.correct
                counts.wrong += row.wrong
                counts.missed += row.missed
                counts.insufficient += row.insufficient
            }
            return counts
        }
    }

    public func faceMatches(target: String, allowedRevisions: String) throws -> FaceMatchPage? {
        try db.read { db in
            let people = try Self.visiblePeople(db, allowed: allowedRevisions)
            guard let name = people[target]?.name else { return nil }
            let refs = try Self.references(db, allowed: allowedRevisions)
            let page = try Self.suggestions(db, allowed: allowedRevisions, people: people, references: refs, target: target)
            return FaceMatchPage(name: name, references: refs.filter { $0.person == target }.count,
                                 matches: page.suggestions.map(\.appearance))
        }
    }

    public func castLabelConflicts(asset: String? = nil, allowed: String) throws -> CastLabelReview {
        try db.read { db in
            try Self.suggestions(db, allowed: allowed, people: Self.visiblePeople(db, allowed: allowed),
                                 references: Self.references(db, allowed: allowed), asset: asset)
        }
    }

    public func reviewFaceMatch(target: String, name: String, candidate: String, portrait: String,
                                previousName: String = "", confirm: Bool, allowedRevisions: String) throws -> Bool {
        try db.write { db in
            let people = try Self.visiblePeople(db, allowed: allowedRevisions)
            guard people[target]?.name == name else { return false }
            let page = try Self.suggestions(db, allowed: allowedRevisions, people: people,
                                            references: Self.references(db, allowed: allowedRevisions), target: target, only: portrait)
            guard let item = page.suggestions.first?.appearance, item.candidate == candidate,
                  (item.currentName ?? "") == previousName else { return false }
            if confirm {
                guard let sighting = try FaceSighting.fetchOne(db, key: portrait) else { return false }
                try Self.assignAppearance(db, id: portrait, previous: candidate, target: target, asset: sighting.assetID)
            } else {
                try db.execute(sql: "INSERT INTO declinedFaceMatch(target,candidate) VALUES (?,?)", arguments: [target,portrait])
            }
            return true
        }
    }

    private static func visiblePeople(_ db: Database, allowed: String) throws -> [String:Person] {
        let people = try Person.fetchAll(db, sql: visibleFaces + " SELECT DISTINCT personID AS id,name FROM visible WHERE length(trim(name))>0",
                                         arguments: [allowed])
        return Dictionary(uniqueKeysWithValues: people.map { ($0.id,$0) })
    }

    /// With a target, review Unknowns and inherited labels for that actor. Without one,
    /// audit named appearances across the cast. A correction must beat the current actor's
    /// real references, and an explicit human decision always wins over a prediction.
    private static func suggestions(_ db: Database, allowed: String, people: [String:Person], references: [Reference],
                                    target: String? = nil, asset: String? = nil, only: String? = nil) throws -> CastLabelReview {
        let represented = Set(references.map(\.person))
        let missing = people.values.filter { !represented.contains($0.id) }.compactMap(\.name).sorted()
        if references.isEmpty || target.map({ !represented.contains($0) }) == true {
            return CastLabelReview(suggestions: [], appearances: 0, clips: 0, missingReferences: missing)
        }
        let exclusions = try Row.fetchAll(db, sql: visibleFaces + """
             SELECT v.id,t.personID FROM visible t JOIN visible v USING(assetID,timeSeconds)
             WHERE t.confirmed AND NOT v.confirmed
             UNION ALL SELECT candidate,target FROM declinedFaceMatch
            """, arguments: [allowed])
        var excluded: [String:Set<String>] = [:]
        for row in exclusions { excluded[row["id"],default: []].insert(row["personID"]) }

        let rows = try Row.fetchCursor(db, sql: visibleFaces + """
             SELECT v.*,x.embedding FROM visible v JOIN faceIdentityPrint x ON x.sightingID=v.id AND x.revision=v.revision AND x.model=?
             WHERE NOT v.confirmed AND x.embedding IS NOT NULL AND (? IS NOT NULL OR length(v.name)>0)
               AND (? IS NULL OR v.assetID=?) AND (? IS NULL OR v.id=?)
            """, arguments: [allowed,FaceIdentityModel.id,target,asset,asset,only,only])
        typealias Ranked = (score: Float, suggestion: CastLabelSuggestion)
        func precedes(_ a: Ranked, _ b: Ranked) -> Bool {
            a.score == b.score ? a.suggestion.appearance.portrait < b.suggestion.appearance.portrait : a.score > b.score
        }
        var ranked: [Ranked] = [], byClip: [String:Ranked] = [:], count = 0
        while let row = try rows.next() {
            let item = FaceAppearance(row)
            guard item.currentName == nil || item.currentName == "" || represented.contains(item.candidate),
                  let result = winner(FaceSighting.vector(from:row["embedding"]), references: references),
                  result.person != item.candidate, target == nil || result.person == target,
                  excluded[item.portrait]?.contains(result.person) != true, let predicted = people[result.person] else { continue }
            count += 1
            let hit = (result.score,CastLabelSuggestion(appearance:item,target:predicted))
            let clip: String = row["assetID"]
            if byClip[clip].map({ precedes(hit,$0) }) ?? true { byClip[clip] = hit }
            if asset != nil && target == nil {
                ranked.append(hit)
                ranked.sort(by:precedes)
                if ranked.count>12 { ranked.removeLast() }
            }
        }
        // In the project overview, show different shots before repetitions from one take.
        if target != nil || asset == nil { ranked = Array(byClip.values.sorted(by:precedes).prefix(12)) }
        return CastLabelReview(suggestions:ranked.map(\.suggestion), appearances:count, clips:byClip.count, missingReferences:missing)
    }
}

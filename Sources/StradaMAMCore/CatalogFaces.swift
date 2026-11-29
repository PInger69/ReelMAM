import Foundation
import GRDB

public enum FaceNameChoice {
    case ask, samePerson(String), differentPerson
}

public struct ExistingCastName: LocalizedError {
    public let personID: String
    public let name: String
    public var errorDescription: String? { "Is this the same person as the existing “\(name)”?" }
}

extension Catalog {
    /// Re-analysis of a clip: swaps in its new faces and groups them into people.
    /// The clip's previous, already-grouped sightings stay in the matching pool as references, so
    /// people (and their names) whose only footage is this clip are re-attached rather than recreated.
    /// Finishes by removing people who are left with no name and no sightings.
    public func replaceAndGroupFaces(assetID: String, with sightings: [FaceSighting]) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM faceScan WHERE assetID = ?", arguments: [assetID])
            let old = FaceSighting.filter(Column("assetID") == assetID)
            let previous = try old.filter(Column("personID") != nil).fetchAll(db)
            _ = try old.deleteAll(db)
            for sighting in sightings { try sighting.insert(db) }
            let references = try Self.faceReferences(db, limit: 24)
            let unassigned = try old.filter(Column("personID") == nil).fetchAll(db)
            for (id, members) in FaceClusterer.cluster(references + previous + unassigned) {
                if try !Person.exists(db, key: id) { try Person(id: id).insert(db) }
                _ = try FaceSighting.filter(members.contains(Column("id"))).updateAll(db, Column("personID").set(to: id))
            }
            try Self.reindex(db, assetID: assetID)
            try Self.deleteEmptyPeople(db)
        }
    }

    /// Advances the scan and publishes the portraits in one transaction. A changed proxy or a
    /// second host cannot commit a batch against an older cursor.
    public func publishFaces(_ pictures: [(FaceSighting, Data)], assetID: String, revision: String,
                             from: Int, to: Int, complete: Bool, reserveNamedPeople: Bool = false) throws -> Bool {
        try db.write { db in
            try db.execute(sql: """
                UPDATE faceScan SET nextFrame = ?, complete = ?
                WHERE assetID = ? AND revision = ? AND nextFrame = ? AND complete = 0
                """, arguments: [to, complete, assetID, revision, from])
            guard db.changesCount == 1 else { return false }
            if !pictures.isEmpty {
                let sightings = pictures.map { $0.0 }
                let references = try Self.faceReferences(db, limit: 24)
                let named = reserveNamedPeople ? try String.fetchSet(db, sql: "SELECT id FROM person WHERE length(trim(name))>0") : []
                let available = references.filter { !named.contains($0.personID ?? "") }
                let assignments = FaceClusterer.cluster(available + sightings, differentFacesPerFrame: true)
                var peopleBySighting: [String: String] = [:]
                for (person, ids) in assignments {
                    for id in ids { peopleBySighting[id] = person }
                }
                for (var sight, jpeg) in pictures {
                    // A face without a usable print still appears as Unknown.
                    let personID = peopleBySighting[sight.id] ?? newID()
                    if try !Person.exists(db, key: personID) { try Person(id: personID).insert(db) }
                    sight.personID = personID
                    try sight.insert(db)
                    try db.execute(sql: "INSERT INTO facePicture VALUES (?, ?, ?)", arguments: [sight.id, revision, jpeg])
                }
            }
            if complete {
                // Keep earlier sightings as naming references until their replacements are committed.
                try db.execute(sql: """
                    DELETE FROM faceSighting WHERE assetID = ? AND NOT EXISTS (
                        SELECT 1 FROM facePicture WHERE sightingID = faceSighting.id AND revision = ?)
                    """, arguments: [assetID, revision])
                try Self.deleteEmptyPeople(db)
            }
            if !pictures.isEmpty || complete {
                try db.execute(sql: "DELETE FROM searchIndex WHERE assetID = ? AND kind = 'person'", arguments: [assetID])
                try Self.indexPeople(db, assetID: assetID)
            }
            return true
        }
    }

    /// Rename only the group the operator actually reviewed. A stale tab cannot overwrite another name.
    public func nameFaceGroup(assetID: String, personID: String, previous: String, name: String,
                              choice: FaceNameChoice = .ask) throws -> Bool {
        try savedFacePerson(assetID: assetID, personID: personID, previous: previous, name: name, choice: choice) != nil
    }

    /// Return the surviving identity after a rename or merge, including its stored spelling.
    public func savedFacePerson(assetID: String, personID: String, previous: String, name: String,
                                choice: FaceNameChoice = .ask, confirmedPortrait: String? = nil) throws -> Person? {
        try db.write { db in
            guard try FaceSighting.filter(Column("assetID") == assetID && Column("personID") == personID).fetchCount(db) > 0
            else { return nil }
            if let confirmedPortrait {
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM faceSighting WHERE id=? AND personID=? AND assetID=?)",
                                        arguments: [confirmedPortrait,personID,assetID]) == true else { return nil }
            }
            let person = try Self.saveCastName(db, id: personID, previous: previous, name: name, choice: choice)
            if let confirmedPortrait, let person, person.name != nil {
                try Self.recordFaceReference(db, sighting: confirmedPortrait, person: person.id)
            }
            return person
        }
    }

    static func saveCastName(_ db: Database, id: String, previous: String, name: String, choice: FaceNameChoice) throws -> Person? {
        guard let current = try Person.fetchOne(db, key: id), (current.name ?? "") == previous else { return nil }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = label.isEmpty ? [] : try String.fetchAll(db, sql: """
            SELECT id FROM person WHERE id != ? AND TRIM(name) = ? COLLATE NOCASE LIMIT 2
            """, arguments: [id, label])
        var target: String?
        switch choice {
        case .samePerson(let expected):
            guard matches == [expected] else { return nil }
            target = expected
        case .ask where matches.count == 1:
            if previous.isEmpty { target = matches[0] }
            else if previous.caseInsensitiveCompare(label) != .orderedSame {
                throw ExistingCastName(personID: matches[0], name: label)
            }
        default: break
        }
        if let target {
            try mergeFaceGroup(db, id: id, into: target)
        } else {
            if label.isEmpty {
                try db.execute(sql: "DELETE FROM faceIdentityReference WHERE personID=?", arguments: [id])
                try db.execute(sql: "DELETE FROM declinedFaceMatch WHERE target=?", arguments: [id])
            }
            try db.execute(sql: "UPDATE person SET name=NULLIF(?, '') WHERE id=?", arguments: [label, id])
            for asset in try faceGroupAssets(db, id: id) { try reindex(db, assetID: asset) }
        }
        return try Person.fetchOne(db, key: target ?? id)
    }

    private static func faceGroupAssets(_ db: Database, id: String) throws -> Set<String> {
        try String.fetchSet(db, FaceSighting.filter(Column("personID") == id).select(Column("assetID")))
    }

    static func mergeFaceGroup(_ db: Database, id: String, into target: String) throws {
        let assets = try faceGroupAssets(db, id: id)
        _ = try FaceSighting.filter(Column("personID") == id).updateAll(db, Column("personID").set(to: target))
        try db.execute(sql: "UPDATE transcriptSegment SET speakerPersonID=? WHERE speakerPersonID=?", arguments: [target,id])
        for var bin in try Bin.filter(Column("castMemberIDs") != nil).fetchAll(db) {
            guard let ids = bin.castPeople, ids.contains(id) else { continue }
            bin.castMemberIDs = Set(ids.map { $0 == id ? target : $0 }).sorted().joined(separator: ",")
            try bin.update(db)
        }
        try db.execute(sql: "UPDATE faceIdentityReference SET personID=? WHERE personID=?", arguments: [target,id])
        _ = try Person.deleteOne(db, key: id)
        for asset in assets { try reindex(db, assetID: asset) }
    }

    /// Deletes people who have no name and no sightings. Named people are never removed.
    /// Returns how many were deleted.
    @discardableResult
    public func deleteEmptyPeople() throws -> Int {
        try db.write { db in
            try Self.deleteEmptyPeople(db)
            return db.changesCount
        }
    }

    private static func deleteEmptyPeople(_ db: Database) throws {
        try db.execute(sql: """
                DELETE FROM person
                WHERE (name IS NULL OR TRIM(name) = '')
                  AND id NOT IN (SELECT DISTINCT personID FROM faceSighting WHERE personID IS NOT NULL)
                """)
    }
}

extension Catalog {
    /// The sighting that shows a person best, for their picture in the People list: the largest face.
    public func portraitSighting(forPerson personID: String) throws -> FaceSighting? {
        try db.read {
            try FaceSighting.filter(Column("personID") == personID).order(sql: "width * height DESC, timeSeconds").fetchOne($0)
        }
    }
}

extension FaceSighting {
    /// The square to cut out of a frame of `imageWidth` × `imageHeight` pixels to show this face
    /// with some room around it, in pixels from the top-left corner. The stored box is
    /// normalised with its origin at the bottom-left.
    public func portraitRect(imageWidth: Int, imageHeight: Int, margin: Double = 0.45) -> (x: Int, y: Int, side: Int) {
        let w = Double(imageWidth), h = Double(imageHeight)
        let centreX = (x + width / 2) * w
        let centreY = (1 - (y + height / 2)) * h
        let side = min(max(width * w, height * h) * (1 + 2 * margin), w, h)
        let left = min(max(centreX - side / 2, 0), w - side)
        let top = min(max(centreY - side / 2, 0), h - side)
        return (Int(left.rounded()), Int(top.rounded()), max(Int(side.rounded(.down)), 1))
    }
}

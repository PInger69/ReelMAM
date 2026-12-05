import GRDB
import StradaMAMCore

struct PanelSequenceList: Encodable {
    struct Entry: Codable, FetchableRecord {
        let id: String
        let name: String
        let cutCount: Int
    }

    let sequences: [Entry]

    init(catalog: Catalog) throws {
        sequences = try catalog.db.read { db in
            guard try db.tableExists(CutSequence.databaseTableName) else { return [] }
            return try Entry.fetchAll(db, sql: """
                SELECT s.id, s.name, COUNT(c.id) AS cutCount
                FROM sequence s LEFT JOIN sequenceCut c ON c.sequenceID = s.id
                GROUP BY s.id, s.name
                ORDER BY s.createdAt, s.name
                """)
        }
    }
}

struct PanelSequence: Encodable {
    struct Cut: Encodable {
        let id: String
        let assetID: String
        let sourceRevision: String?
        let originalFingerprint: String?
        let inFrame: Int
        let outFrame: Int
        let recordStart: Int
        let recordFrames: Int
        let sourceRateNumerator: Int
        let sourceRateDenominator: Int
        let note: String

        init(_ placed: PlacedCut) {
            id = placed.cut.id
            assetID = placed.asset.id
            sourceRevision = placed.asset.editorSourceRevision
            originalFingerprint = placed.asset.fingerprint
            inFrame = placed.cut.inFrame
            outFrame = placed.cut.outFrame
            recordStart = placed.recordStart
            recordFrames = placed.recordFrames
            sourceRateNumerator = placed.asset.frameRateNum
            sourceRateDenominator = placed.asset.frameRateDen
            note = placed.cut.note
        }
    }

    let id: String
    let name: String
    let rateNumerator: Int
    let rateDenominator: Int
    let dropFrame: Bool
    let startTimecode: String
    let startTimecodeFrames: Int
    let cuts: [Cut]

    init(_ resolved: ResolvedSequence) {
        id = resolved.sequence.id
        name = resolved.sequence.name
        rateNumerator = resolved.frameRate.numerator
        rateDenominator = resolved.frameRate.denominator
        dropFrame = resolved.dropFrame
        startTimecode = resolved.startTimecode.description
        startTimecodeFrames = resolved.startTimecode.frames
        cuts = resolved.cuts.map(Cut.init)
    }
}

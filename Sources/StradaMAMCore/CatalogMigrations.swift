import Foundation
import GRDB

extension Catalog {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "asset") { t in
                t.column("id", .text).primaryKey()
                t.column("sourcePath", .text).notNull().unique()
                t.column("fileName", .text).notNull().indexed()
                t.column("volumeName", .text)
                t.column("fileSize", .integer).notNull()
                t.column("bookmark", .blob)
                t.column("decodePath", .text).notNull()
                t.column("container", .text)
                t.column("videoCodec", .text)
                t.column("width", .integer).notNull()
                t.column("height", .integer).notNull()
                t.column("frameRateNum", .integer).notNull()
                t.column("frameRateDen", .integer).notNull()
                t.column("durationFrames", .integer).notNull()
                t.column("startTimecodeFrames", .integer).notNull()
                t.column("dropFrame", .boolean).notNull()
                t.column("reelName", .text)
                t.column("audioChannels", .integer).notNull()
                t.column("colorSpace", .text)
                t.column("capturedAt", .datetime)
                t.column("importedAt", .datetime).notNull()
                t.column("rating", .integer).notNull()
                t.column("notes", .text).notNull()
            }
            try db.create(table: "proxy") { t in
                t.column("id", .text).primaryKey()
                t.column("assetID", .text).notNull().indexed().references("asset", onDelete: .cascade)
                t.column("path", .text).notNull().unique()
                t.column("fileName", .text).notNull().indexed()
                t.column("preset", .text).notNull()
                t.column("status", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "marker") { t in
                t.column("id", .text).primaryKey()
                t.column("assetID", .text).notNull().indexed().references("asset", onDelete: .cascade)
                t.column("inFrame", .integer).notNull()
                t.column("outFrame", .integer)
                t.column("name", .text).notNull()
                t.column("note", .text).notNull()
                t.column("color", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "transcriptSegment") { t in
                t.column("id", .text).primaryKey()
                t.column("assetID", .text).notNull().indexed().references("asset", onDelete: .cascade)
                t.column("startSeconds", .double).notNull()
                t.column("endSeconds", .double).notNull()
                t.column("text", .text).notNull()
                t.column("speaker", .text)
            }
            try db.create(table: "sceneTag") { t in
                t.column("id", .text).primaryKey()
                t.column("assetID", .text).notNull().indexed().references("asset", onDelete: .cascade)
                t.column("kind", .text).notNull()
                t.column("label", .text).notNull().indexed()
                t.column("confidence", .double).notNull()
                t.column("startSeconds", .double).notNull()
                t.column("endSeconds", .double).notNull()
            }
            try db.create(table: "person") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text)
            }
            try db.create(table: "faceSighting") { t in
                t.column("id", .text).primaryKey()
                t.column("assetID", .text).notNull().indexed().references("asset", onDelete: .cascade)
                t.column("personID", .text).indexed().references("person", onDelete: .setNull)
                t.column("timeSeconds", .double).notNull()
                t.column("x", .double).notNull()
                t.column("y", .double).notNull()
                t.column("width", .double).notNull()
                t.column("height", .double).notNull()
                t.column("embedding", .blob).notNull()
            }
            // One FTS5 index over everything searchable. Rebuilt per asset on write.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE searchIndex USING fts5(
                    assetID UNINDEXED, kind UNINDEXED, time UNINDEXED, text,
                    tokenize = 'unicode61 remove_diacritics 2'
                )
                """)
        }
        migrator.registerMigration("v2-picture-format") { db in
            try db.alter(table: "asset") { t in
                t.add(column: "formatName", .text).notNull().defaults(to: "")
                t.add(column: "scan", .text).notNull().defaults(to: ScanType.unknown.rawValue)
                t.add(column: "pixelAspectNum", .integer).notNull().defaults(to: 1)
                t.add(column: "pixelAspectDen", .integer).notNull().defaults(to: 1)
            }
        }
        migrator.registerMigration("v3-proxy-render-stats") { db in
            try db.alter(table: "proxy") { t in
                t.add(column: "pipeline", .text)
                t.add(column: "speed", .double)
            }
        }
        migrator.registerMigration("v4-proxy-verification") { db in
            try db.alter(table: "proxy") { t in
                t.add(column: "mismatch", .text)
            }
        }
        migrator.registerMigration("v5-source-fingerprint") { db in
            try db.alter(table: "asset") { t in
                t.add(column: "fingerprint", .text)
            }
            try db.create(index: "asset_fingerprint", on: "asset", columns: ["fingerprint"])
        }
        migrator.registerMigration("v6-bins") { db in
            try db.create(table: "bin") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("parentID", .text).indexed().references("bin", onDelete: .cascade)
                t.column("smartQuery", .text)
                t.column("sortIndex", .integer).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "binItem") { t in
                t.column("binID", .text).notNull().references("bin", onDelete: .cascade)
                t.column("assetID", .text).notNull().indexed().references("asset", onDelete: .cascade)
                t.column("addedAt", .datetime).notNull()
                t.primaryKey(["binID", "assetID"])
            }
        }
        migrator.registerMigration("v7-editable-tags-and-scale") { db in
            try db.alter(table: "sceneTag") { t in
                t.add(column: "userEdited", .boolean).notNull().defaults(to: false)
            }
            try db.create(table: "labelRule") { t in
                t.column("id", .text).primaryKey()
                t.column("match", .text).notNull().unique()
                t.column("action", .text).notNull()
                t.column("replacement", .text).notNull().defaults(to: "")
                t.column("isDefault", .boolean).notNull().defaults(to: false)
            }
            try db.create(table: "catalogSetting") { t in
                t.column("key", .text).primaryKey()
                t.column("value", .text).notNull()
            }
            // Indexes for a library of hundreds of thousands of clips.
            try db.create(index: "asset_importedAt", on: "asset", columns: ["importedAt"])
            try db.create(index: "asset_volumeName", on: "asset", columns: ["volumeName"])
            try db.create(index: "asset_reelName", on: "asset", columns: ["reelName"])
            try db.create(index: "proxy_status", on: "proxy", columns: ["status", "assetID"])
            try db.create(index: "sceneTag_asset_kind", on: "sceneTag", columns: ["assetID", "kind"])
        }
        migrator.registerMigration("v8-sequences-and-looks") { db in
            try db.create(table: "sequence") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("frameRateNum", .integer)
                t.column("frameRateDen", .integer)
                t.column("dropFrame", .boolean).notNull()
                t.column("startTimecode", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("modifiedAt", .datetime).notNull()
            }
            try db.create(table: "sequenceCut") { t in
                t.column("id", .text).primaryKey()
                t.column("sequenceID", .text).notNull().references("sequence", onDelete: .cascade)
                t.column("assetID", .text).notNull().indexed().references("asset", onDelete: .cascade)
                t.column("position", .integer).notNull()
                t.column("inFrame", .integer).notNull()
                t.column("outFrame", .integer).notNull()
                t.column("note", .text).notNull()
            }
            try db.create(index: "sequenceCut_order", on: "sequenceCut", columns: ["sequenceID", "position"])
            // The viewing look chosen for a clip. No row means "choose from the clip's metadata".
            try db.create(table: "clipLook") { t in
                t.column("assetID", .text).primaryKey().references("asset", onDelete: .cascade)
                t.column("mode", .text).notNull()
                t.column("conversion", .text)
                t.column("lutPath", .text)
            }
        }
        migrator.registerMigration("v9-visual-moments") { db in
            try db.execute(sql: """
                CREATE TABLE visualGeneration (
                    proxyID TEXT PRIMARY KEY NOT NULL REFERENCES proxy(id) ON DELETE CASCADE,
                    revision TEXT NOT NULL, model TEXT NOT NULL, nextFrame INTEGER NOT NULL,
                    complete INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE visualSample (
                    proxyID TEXT NOT NULL REFERENCES visualGeneration(proxyID) ON DELETE CASCADE,
                    frame INTEGER NOT NULL, vector BLOB NOT NULL, thumbnail BLOB NOT NULL,
                    PRIMARY KEY(proxyID, frame)
                ) WITHOUT ROWID;
                """)
        }
        migrator.registerMigration("v10-face-thumbnails") { db in
            try db.execute(sql: """
                CREATE TABLE faceScan (
                    assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                    proxyID TEXT NOT NULL REFERENCES proxy(id) ON DELETE CASCADE,
                    revision TEXT NOT NULL, nextFrame INTEGER NOT NULL DEFAULT 0, complete INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE facePicture (
                    sightingID TEXT PRIMARY KEY NOT NULL REFERENCES faceSighting(id) ON DELETE CASCADE,
                    revision TEXT NOT NULL, jpeg BLOB NOT NULL
                );
                """)
        }
        migrator.registerMigration("v11-cast-bins", migrate: Self.installCastBins)
        migrator.registerMigration("v12-clip-posters") { db in
            try db.execute(sql: """
                CREATE TABLE clipPoster (
                    assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                    revision TEXT NOT NULL, jpeg BLOB NOT NULL
                )
                """)
        }
        migrator.registerMigration("v13-project-dailies") { db in
            // Compute preview associations from the current catalog. A second candidate, or
            // corrected timing on a rescan, must immediately invalidate a previous match.
            try db.execute(sql: """
                CREATE INDEX asset_daily_stem ON asset(lower(substr(fileName,1,length(fileName)-4)),startTimecodeFrames,durationFrames);
                CREATE VIEW dailyCandidate AS
                SELECT r.id AS rawID, d.id AS dailyID FROM asset r JOIN asset d
                  ON lower(substr(d.fileName,1,length(d.fileName)-4)) = lower(substr(r.fileName,1,length(r.fileName)-4))
                 AND d.startTimecodeFrames=r.startTimecodeFrames AND d.durationFrames=r.durationFrames
                 AND d.dropFrame=r.dropFrame AND d.frameRateNum*r.frameRateDen=r.frameRateNum*d.frameRateDen
                WHERE r.formatName LIKE 'Sony X-OCN%' AND lower(substr(r.fileName,-4))='.mxf'
                  AND lower(substr(d.fileName,-4)) IN ('.mov','.mp4') AND lower(d.videoCodec) IN ('h264','avc1')
                  AND r.startTimecodeFrames>0 AND r.durationFrames>0 AND r.frameRateNum>0 AND r.frameRateDen>0
                  AND d.frameRateNum>0 AND d.frameRateDen>0;
                CREATE VIEW matchedDaily AS SELECT c.rawID,c.dailyID FROM dailyCandidate c
                WHERE NOT EXISTS(SELECT 1 FROM dailyCandidate x WHERE x.rawID=c.rawID AND x.dailyID!=c.dailyID)
                  AND NOT EXISTS(SELECT 1 FROM dailyCandidate x WHERE x.dailyID=c.dailyID AND x.rawID!=c.rawID);
                CREATE VIEW projectPosterSource AS
                SELECT a.id AS assetID,a.id AS posterID FROM asset a JOIN clipPoster p ON p.assetID=a.id
                  AND p.revision=COALESCE(a.fingerprint,'size:' || a.fileSize)
                UNION ALL
                SELECT m.rawID,m.dailyID FROM matchedDaily m JOIN asset d ON d.id=m.dailyID
                  JOIN clipPoster p ON p.assetID=d.id AND p.revision=COALESCE(d.fingerprint,'size:' || d.fileSize)
                  WHERE NOT EXISTS(SELECT 1 FROM clipPoster own JOIN asset r ON r.id=own.assetID
                    WHERE r.id=m.rawID AND own.revision=COALESCE(r.fingerprint,'size:' || r.fileSize));
                """)
        }
        migrator.registerMigration("v14-clip-review") { db in
            try db.execute(sql: """
                CREATE TABLE clipReview(
                    assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                    take TEXT NOT NULL DEFAULT '', usage TEXT NOT NULL DEFAULT '', footage TEXT NOT NULL DEFAULT '',
                    reviewedBy TEXT NOT NULL, reviewedAt DATETIME NOT NULL
                );
                CREATE INDEX clipReviewTake ON clipReview(take,assetID);
                CREATE INDEX clipReviewUsage ON clipReview(usage,assetID);
                CREATE INDEX clipReviewFootage ON clipReview(footage,assetID);
                """)
        }
        migrator.registerMigration("v15-face-match-review") { db in
            try db.execute(sql: """
                CREATE TABLE declinedFaceMatch (
                    target TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
                    candidate TEXT NOT NULL REFERENCES faceSighting(id) ON DELETE CASCADE,
                    PRIMARY KEY(target, candidate)
                ) WITHOUT ROWID;
                CREATE TABLE faceIdentityPrint (
                    sightingID TEXT NOT NULL REFERENCES faceSighting(id) ON DELETE CASCADE,
                    model TEXT NOT NULL, revision TEXT NOT NULL, embedding BLOB,
                    PRIMARY KEY(sightingID, model)
                ) WITHOUT ROWID;
                CREATE TABLE faceIdentityReference (
                    sightingID TEXT PRIMARY KEY REFERENCES faceSighting(id) ON DELETE CASCADE,
                    personID TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE
                );
                CREATE INDEX faceIdentityReferencePerson ON faceIdentityReference(personID);
                CREATE INDEX faceSightingFrame ON faceSighting(assetID, timeSeconds, personID);
                """)
        }
        migrator.registerMigration("v16-media-kind") { db in
            func extensions(_ values: Set<String>) -> String {
                values.sorted().map { "lower(fileName) GLOB '*." + $0 + "'" }.joined(separator: " OR ")
            }
            // Generated fallback also covers writes from older ingest clients and offline media.
            try db.execute(sql: """
                ALTER TABLE asset ADD COLUMN detectedMediaKind TEXT;
                ALTER TABLE asset ADD COLUMN mediaKind TEXT GENERATED ALWAYS AS (
                    COALESCE(detectedMediaKind, CASE
                        WHEN \(extensions(FormatIdentity.imageExtensions)) THEN 'Image'
                        WHEN \(extensions(FormatIdentity.audioExtensions)) THEN 'Audio'
                        WHEN width>0 OR height>0 OR coalesce(videoCodec,'')<>'' OR formatName GLOB 'Sony X-OCN*'
                            OR \(extensions(FormatIdentity.rawMovieExtensions)) THEN 'Video'
                        WHEN audioChannels>0 THEN 'Audio'
                        ELSE 'Video' END)
                ) VIRTUAL;
                CREATE INDEX assetMediaKind ON asset(mediaKind);
                UPDATE searchIndex SET text=text || ' ' || (SELECT mediaKind FROM asset WHERE id=searchIndex.assetID)
                    WHERE kind='asset' AND EXISTS(SELECT 1 FROM asset WHERE id=searchIndex.assetID);
                """)
        }
        migrator.registerMigration("v17-review-priority") { db in
            try db.execute(sql: """
                ALTER TABLE clipReview ADD COLUMN priority TEXT NOT NULL DEFAULT '';
                CREATE INDEX clipReviewPriority ON clipReview(priority,assetID);
                """)
        }
        migrator.registerMigration("v18-proxy-posters") { db in
            try Self.installProxyPosters(db)
        }
        migrator.registerMigration("v19-recovered-clips") { db in
            try Self.installRecoveredClips(db)
        }
        migrator.registerMigration("v20-managed-conform-media") { db in
            try Self.installManagedConformMedia(db)
        }
        migrator.registerMigration("v21-project-dialogue") { db in
            try db.execute(sql: """
                CREATE TABLE projectDialogueReceipt(
                    assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                    revision TEXT NOT NULL, attempt TEXT NOT NULL, state TEXT NOT NULL, detail TEXT
                );
                """)
        }
        migrator.registerMigration("v22-folder-bins") { db in
            // A folder bin mirrors one folder of a source on disk; it is rebuilt by each scan.
            try db.alter(table: "bin") { t in t.add(column: "folderPath", .text) }
            try db.create(index: "bin_folderPath", on: "bin", columns: ["folderPath"])
        }
        migrator.registerMigration("v23-clip-lock-and-removal") { db in
            // A locked clip cannot be removed from the catalogue or have its proxy replaced.
            // A removed clip's file stays on disk; its path is remembered so scans leave it out.
            try db.execute(sql: """
                CREATE TABLE clipLock(
                    assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                    lockedBy TEXT NOT NULL, lockedAt DATETIME NOT NULL
                );
                CREATE TABLE removedSource(
                    path TEXT PRIMARY KEY NOT NULL, fileName TEXT NOT NULL,
                    removedBy TEXT NOT NULL, removedAt DATETIME NOT NULL
                );
                """)
        }
        migrator.registerMigration("v24-picture-tags") { db in
            try Self.installPictureTags(db)
        }
        migrator.registerMigration("v25-clock-correction") { db in
            // Seconds to add to a clip's own timecode, for a camera that was not synced with the others.
            try db.execute(sql: """
                CREATE TABLE clockCorrection(
                    assetID TEXT PRIMARY KEY NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
                    seconds DOUBLE NOT NULL, setBy TEXT NOT NULL, setAt DATETIME NOT NULL
                );
                """)
        }
        migrator.registerMigration("v26-face-reference-order") { db in
            // Choosing reference faces runs inside every face save. Without this it read each stored face, print
            // included, which held up every other save to a large project for many seconds.
            try db.execute(sql: """
                CREATE INDEX faceReferenceOrder
                ON faceSighting(personID, assetID, width*height DESC, timeSeconds, id) WHERE personID IS NOT NULL
                """)
        }
        return migrator
    }
}

import Foundation
import GRDB
import Testing
@testable import StradaMAMCore

@Suite struct MediaKindTests {
    @Test func audioArtworkAndSoundtracksHaveDifferentKinds() throws {
        let json = #"{"streams":[{"codec_type":"video","codec_name":"mjpeg","width":300,"height":300,"disposition":{"attached_pic":1}},{"codec_type":"audio","codec_name":"aac","channels":2}],"format":{"duration":"5.0"}}"#
        let audio = try FFProbeResult(json: Data(json.utf8))
        #expect(audio.videoStream == nil)
        let recording = try #require(audio.mediaAsset(path: "/card/sound.mov"))
        #expect(recording.mediaKind == .audio && recording.width == 0 && recording.audioChannels == 2)
        #expect(recording.durationSeconds == 5)
        let video = try FFProbeResult(json: Data(json.replacingOccurrences(of: #""attached_pic":1"#, with: #""attached_pic":0"#).utf8))
        #expect(video.mediaAsset(path: "/card/picture.mov")?.mediaKind == .video)
    }

    @Test func legacyRawAudioChannelsAndAlbumCoverDoNotChangeTheMediaType() {
        #expect(Asset(sourcePath:"/card/camera.mxf", audioChannels:8, formatName:"Sony X-OCN ST").mediaKind == .video)
        #expect(Asset(sourcePath:"/card/camera.braw", audioChannels:2).mediaKind == .video)
        #expect(Asset(sourcePath:"/sound/song.mp3", videoCodec:"mjpeg", width:300, height:300, audioChannels:2).mediaKind == .audio)
    }

    @Test func olderCatalogueGainsIndexedTypesWithoutOpeningOriginals() throws {
        let queue = try DatabaseQueue()
        try Catalog.migrator.migrate(queue, upTo: "v15-face-match-review")
        try queue.write { db in
            for (id, name, channels, width) in [("i","STILL.JPEG",0,1920),("a","sound.MOV",2,0),("v","rush.MXF",2,4096)] {
                try db.execute(sql: """
                    INSERT INTO asset(id,sourcePath,fileName,fileSize,decodePath,width,height,frameRateNum,frameRateDen,
                    durationFrames,startTimecodeFrames,dropFrame,audioChannels,importedAt,rating,notes)
                    VALUES(?,?,?,1,'unsupported',?,0,24,1,10,0,0,?,CURRENT_TIMESTAMP,4,'keep')
                    """, arguments:[id,"/offline/"+name,name,width,channels])
                try db.execute(sql:"INSERT INTO searchIndex(assetID,kind,text) VALUES(?,'asset',?)",arguments:[id,name])
            }
        }
        try Catalog.migrator.migrate(queue)
        try queue.read { db in
            for (id, kind) in [("i",MediaKind.image),("a",.audio),("v",.video)] {
                let asset = try #require(try Asset.fetchOne(db,key:id))
                #expect(asset.mediaKind == kind && asset.notes == "keep" && asset.rating == 4)
                #expect(try String.fetchOne(db,sql:"SELECT id FROM asset WHERE mediaKind=?",arguments:[kind.rawValue]) == id)
                #expect(try String.fetchOne(db,sql:"SELECT assetID FROM searchIndex WHERE searchIndex MATCH ?",arguments:[kind.rawValue]) == id)
            }
        }
    }
}

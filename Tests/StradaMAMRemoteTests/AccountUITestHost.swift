#if os(macOS)
import CryptoKit
import Foundation
import GRDB
import Testing
import StradaMAMCore
@testable import StradaMAMRemote

@Suite struct AccountUITestHost {
    /// Opt-in loopback-only fixture. Never sends mail or opens production catalogues.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_ACCOUNT_UI_FIXTURE"] != nil))
    func serveIsolatedAccountPortal() async throws {
        let status=URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["SAM_ACCOUNT_UI_FIXTURE"]))
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("sam-account-ui-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer{try? FileManager.default.removeItem(at:root)}
        let key=SymmetricKey(size:.bits256),catalog=try Catalog.inMemory()
        let users=try HostAccountStore(path:root.appendingPathComponent("accounts.sqlite").path,key:key)
        let grants=try GrantStore(),audit=try AuditLog(path:root.appendingPathComponent("audit.sqlite").path,key:key)
        // A folder with `Media/<day>/CAM A…, AUDIO`, `Proxies` and `clips.json`, for sound recorded apart from the cameras.
        let masters=[ProcessInfo.processInfo.environment["SAM_MASTER_UI"]].compactMap { $0 }
        let api=RemoteAPI(catalog:catalog,grants:grants,proxyRoots:[root.path] + masters.map { [RemoteAPI.canonical($0 + "/Proxies")] }.joined(),delivery:.off,audit:audit)
        api.projects=try StudioProjects(directory:root.appendingPathComponent("Projects"),studio:catalog)
        let pkg=root.appendingPathComponent("client.pkg");try Data("QA installer fixture".utf8).write(to:pkg)
        let outbox=root.appendingPathComponent("TEST-ONLY-OUTBOX.json")
        api.accountService=HostAccountService(users:users,grants:grants,sender:{_,email,code in
            try JSONEncoder().encode(["email":email,"code":code]).write(to:outbox,options:.atomic)
        },installer:pkg,ownerEmail:"owner@example.test",publicURL:URL(string:"https://sam.example.test"),studioWideAccess:ProcessInfo.processInfo.environment["SAM_STUDIO_ACCOUNT_UI"] == "1")
        api.requireAccountSignIn=true
        let server=RemoteServer(api:api,port:0,loopbackOnly:true)
        let port=try await server.start();defer{server.stop()}
        var data:[String:String]=["url":"http://localhost:\(port)/","outbox":outbox.path,"stop":root.appendingPathComponent("STOP").path]
        if ProcessInfo.processInfo.environment["SAM_PROJECT_INGEST_UI"] == "1", let registry = api.projects {
            var code = ""
            let setupTime = Date().addingTimeInterval(-120)
            let challenge = try users.requestCode(name:"Test Owner",email:"owner@example.test",peer:"fixture",now:setupTime) { _,_,value in code=value }
            let owner = try users.verify(challenge:challenge,code:code,now:setupTime)
            try users.approve(owner.id)
            if ProcessInfo.processInfo.environment["SAM_STUDIO_ACCOUNT_UI"] == "1" { try users.setPassword("fixture owner password",userID:owner.id) }
            let project = try registry.create(name:"Ingest QA",customer:"")
            try users.assignOwner(userID:owner.id,projectID:project.id)
            let projectCatalog = try registry.catalog(project.id)
            let clip = try projectCatalog.save(Asset(sourcePath:"/offline/review-fixture.mov", width:640, height:360, frameRate:.fps24, durationFrames:240))
            if let movie = ProcessInfo.processInfo.environment["SAM_REVIEW_UI_PROXY"] {
                let proxy = root.appendingPathComponent("review-fixture.mp4")
                try FileManager.default.copyItem(at: URL(fileURLWithPath: movie), to: proxy)
                try projectCatalog.save(ProxyRecord(assetID:clip.id,path:proxy.path,preset:.h264_720,status:.ready))
            }
            if ProcessInfo.processInfo.environment["SAM_FOLDER_UI"] == "1" {
                // Nested folders, some holding only folders, for the sidebar tree and the bins in the clip area.
                for (folder, count) in [("", 2), ("/Day 01", 3), ("/Day 01/A Cam", 14), ("/Day 01/B Cam/Card 1", 4), ("/Day 02 with a long folder name to shorten", 5)] {
                    for number in 1...count {
                        try projectCatalog.save(Asset(sourcePath:"/offline/Shoot\(folder)/A0\(count)_C00\(number).mov", width:1920, height:1080, frameRate:.fps24, durationFrames:240))
                    }
                }
                try projectCatalog.save(Asset(sourcePath:"/offline/Sound/Day01.wav", durationFrames:240))
                try projectCatalog.syncFolderBins(root:"/offline/Shoot")
                try projectCatalog.syncFolderBins(root:"/offline/Sound")
            }
            for folder in masters {
                struct Clip: Decodable { let source, proxy: String; let start, frames: Int; var words: [Line]? }
                struct Line: Decodable { let from, to: Double; let text: String }
                let media = URL(fileURLWithPath:folder + "/Media")
                for clip in try JSONDecoder().decode([Clip].self, from:Data(contentsOf:URL(fileURLWithPath:folder + "/clips.json"))) {
                    let size = try FileManager.default.attributesOfItem(atPath:clip.source.hasSuffix(".wav") ? clip.source : folder)[.size] as? Int64
                    let saved = try projectCatalog.save(Asset(sourcePath:clip.source, fileSize:size ?? 0, width:clip.source.hasSuffix(".wav") ? 0 : 1920,
                        height:clip.source.hasSuffix(".wav") ? 0 : 1080, frameRate:.fps24, durationFrames:clip.frames, startTimecodeFrames:clip.start, audioChannels:2))
                    if let words = clip.words {
                        try projectCatalog.replaceTranscript(assetID:saved.id, with:words.map { TranscriptSegment(assetID:saved.id,startSeconds:$0.from,endSeconds:$0.to,text:$0.text) })
                    }
                    if !clip.proxy.isEmpty { try projectCatalog.save(ProxyRecord(assetID:saved.id,path:clip.proxy,preset:.remoteHEVC,status:.ready)) }
                }
                _ = try registry.addFolders([media], to:project.id)
                try projectCatalog.syncFolderBins(root:media.path)
            }
            if let folder = ProcessInfo.processInfo.environment["SAM_PICTURE_UI"] {
                // Stills from a folder of pictures, plus one clip with sampled frames, tagged as the host does it.
                let pictures = try FileManager.default.contentsOfDirectory(at:URL(fileURLWithPath:folder), includingPropertiesForKeys:nil)
                    .filter { $0.pathExtension == "jpg" }.sorted { $0.path < $1.path }
                for picture in pictures {
                    let bytes = try Data(contentsOf:picture)
                    let still = try projectCatalog.save(Asset(sourcePath:"/offline/Pictures/" + picture.lastPathComponent, width:1920, height:1080))
                    try await projectCatalog.db.write { try $0.execute(sql:"INSERT INTO clipPoster(assetID,revision,jpeg,version) VALUES (?,?,?,'1')",
                        arguments:[still.id,"size:\(still.fileSize)",bytes]) }
                }
                let reel = try projectCatalog.save(Asset(sourcePath:"/offline/Pictures/Reel.mov", width:1920, height:1080, durationFrames:240*pictures.count))
                let record = ProxyRecord(assetID:reel.id,path:"/offline/Reel-proxy.mov",preset:.remoteHEVC,status:.ready)
                try projectCatalog.save(record)
                try await projectCatalog.db.write { db in
                    try db.execute(sql:"INSERT INTO visualGeneration(proxyID,revision,model,nextFrame,complete) VALUES (?,'1','fixture',1,1)", arguments:[record.id])
                    for (index,picture) in pictures.enumerated() {
                        try db.execute(sql:"INSERT INTO visualSample(proxyID,frame,vector,thumbnail) VALUES (?,?,X'00',?)",
                                       arguments:[record.id,index*240,try Data(contentsOf:picture)])
                    }
                }
                try projectCatalog.syncFolderBins(root:"/offline/Pictures")
                let tagger = PictureTagBackfill()
                while try await tagger.run(projects:#require(api.projects)) {}
            }
            data["clip"] = clip.id
            data["project"] = project.id
            for surface in ["browser","desktop"] {
                let login = try grants.invite(name:owner.name,accountID:owner.id)
                data[surface] = "http://localhost:\(port)/?view=ingest&project=\(project.id)#" + login.token
            }
        }
        try JSONEncoder().encode(data).write(to:status,options:.atomic)
        let deadline=Date().addingTimeInterval(1800)
        while Date()<deadline && !FileManager.default.fileExists(atPath:data["stop"]!) {
            try await Task.sleep(nanoseconds:200_000_000)
        }
    }
}
#endif

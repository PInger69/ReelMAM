#if os(macOS)
import CryptoKit
import Foundation
import Testing
import StradaMAMCore
import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct BrowserPlaybackTests {
    @Test func reviewOfProResIsSeekableRevisionBoundAndProjectScoped() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at:root) }
        let media = root.appendingPathComponent("Source")
        try FileManager.default.createDirectory(at:media,withIntermediateDirectories:true)
        let tools = try #require(FFmpegTools.locate())
        let file = media.appendingPathComponent("Camera.mov")
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath:tools.ffmpeg)
        gen.arguments = ["-v","error","-f","lavfi","-i","color=c=red:s=160x90:r=24","-t","1","-c:v","prores_ks",file.path]
        try gen.run(); gen.waitUntilExit()
        let check1 = gen.terminationStatus == 0  // a local keeps #require compiling with older Xcode
        try #require(check1)
        let original = try Data(contentsOf:file)
        let catalog = try Catalog.inMemory()
        let registry = try StudioProjects(directory:root.appendingPathComponent("Registry"),studio:catalog)
        let p = try registry.create(name:"A",customer:""), other = try registry.create(name:"B",customer:"")
        try registry.addFolder(media,to:p.id)
        let sources = try registry.sources(p.id)
        try registry.startScan(project:p.id,sourceID:try #require(sources.first).id)
        for _ in 0..<500 where try registry.isScanning(p.id) { try await Task.sleep(for:.milliseconds(20)) }
        let projectCatalog = try registry.catalog(p.id), assets = try projectCatalog.allAssets()
        let asset = try #require(assets.first)
        let grants = try GrantStore(), owner = try grants.invite(name:"Owner")
        let outsider = try grants.invite(name:"Guest",projectID:other.id,projectRole:.viewer)
        let member = try grants.invite(name:"Viewer",projectID:p.id,projectRole:.viewer)
        let api = RemoteAPI(catalog:catalog,grants:grants,proxyRoots:[],delivery:.off,
                            audit:try AuditLog(path:root.appendingPathComponent("audit.sqlite").path,key:SymmetricKey(size:.bits256)))
        api.projects=registry
        api.projectOwner=ProjectAdministration(grants:grants,choose:nil,inviteHost:nil)
        let path="/v1/p/"+p.id+"/assets/"+asset.id+"/playback"
        func request(_ token:String,_ method:String="POST",range:Bool=false,header:Bool=true) -> HTTPResponse {
            var headers=["authorization":"Bearer "+token]
            if header { headers["x-stradaxr"]="1" }
            if range { headers["range"]="bytes=0-31" }
            return api.handle(HTTPRequest(method:method,path:path,query:["input":"original"],headers:headers),peer:"test")
        }
        #expect(request(owner.token,header:false).status == 400)
        for _ in 0..<250 {
            let r=request(owner.token)
            if r.status != 202 { try #require(r.status == 200); break }
            try await Task.sleep(for:.milliseconds(30))
        }
        let response=request(owner.token,"GET",range:true)
        #expect(response.status == 206 && response.header("Content-Type") == "video/mp4")
        guard case .openedFile(let handle,_,let size) = response.body else { Issue.record("Expected a seekable review file");return }
        #expect(size == 32)
        let prefix=try handle.read(upToCount:32)
        #expect(prefix?.subdata(in:4..<8) == Data("ftyp".utf8))
        #expect(try projectCatalog.proxies(forAsset:asset.id).isEmpty)
        #expect(try Data(contentsOf:file) == original)
        api.projectOwner=nil
        #expect(request(outsider.token,"GET").status == 403)
        #expect(request(member.token,"GET").status == 404)
        try registry.setOriginalSharing(true,project:p.id)
        #expect(request(member.token,"GET").status == 428)
        _ = try grants.lockInitials(id:member.grant.id,"QA")
        #expect(request(member.token,"GET",range:true).status == 206)
        let prepared = request(member.token,"GET")
        guard case .openedFile(let preparedHandle,_,_) = prepared.body else {
            Issue.record("Expected a prepared H.264 file")
            return
        }
        let preparedBytes = try preparedHandle.readToEnd()
        let proxyBytes = try #require(preparedBytes)
        let previews = root.appendingPathComponent("Managed Proxies")
        try FileManager.default.createDirectory(at:previews,withIntermediateDirectories:false)
        try registry.setPreviewRoot(previews,project:p.id)
        let proxyFile = previews.appendingPathComponent("Camera.mp4")
        try proxyBytes.write(to:proxyFile)
        var proxy = ProxyRecord(assetID:asset.id,path:proxyFile.path,preset:.h264_720,status:.ready)
        let base = "/v1/p/"+p.id
        func mediaRequest(_ path:String) -> HTTPResponse {
            api.handle(HTTPRequest(method:"GET",path:base+path,
                                   headers:["authorization":"Bearer "+member.token,"range":"bytes=0-31"]),peer:"test")
        }
        let originalPath = "/assets/"+asset.id+"/original"
        let scrubPath = "/assets/"+asset.id+"/scrub"
        #expect(mediaRequest(originalPath).status == 206)
        #expect(mediaRequest(scrubPath).status == 404)
        try projectCatalog.save(proxy)
        #expect(mediaRequest(originalPath).status == 404)
        #expect(request(member.token,"GET",range:true).status == 404)
        let proxyResponse = mediaRequest("/proxies/"+proxy.id)
        #expect(proxyResponse.status == 206 && proxyResponse.body.length == 32)
        #expect(proxyResponse.header("X-Strada-Asset") == asset.id)
        #expect(proxyResponse.header("ETag")?.contains(proxy.id) == true)
        let unauthorized = HTTPRequest(method: "GET", path: base + scrubPath, headers: ["authorization": "Bearer " + outsider.token])
        #expect(api.handle(unauthorized, peer: "test").status == 403)
        var stripResponse = mediaRequest(scrubPath)
        for _ in 0..<250 where stripResponse.status == 202 {
            try await Task.sleep(for: .milliseconds(20))
            stripResponse = mediaRequest(scrubPath)
        }
        #expect(stripResponse.status == 200)
        guard case .data(let data) = stripResponse.body else { Issue.record("Expected a scrub strip"); return }
        let frames = try JSONDecoder().decode(ThumbnailScrub.Strip.self, from: data).frames
        #expect(frames.count > 1 && frames.count <= 12)
        #expect(frames.first?.seconds == 0)
        #expect(frames.map(\.seconds) == frames.map(\.seconds).sorted())
        #expect(frames.allSatisfy { $0.seconds < asset.durationSeconds && $0.jpeg.starts(with: [0xFF, 0xD8]) })
        proxy.status = .offline
        try projectCatalog.save(proxy)
        #expect(mediaRequest(scrubPath).status == 404)
        try Data([1,2]).write(to:file)
        #expect(request(member.token,"GET").status == 409)
    }
}
#endif

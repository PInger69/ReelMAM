#if os(macOS)
import CryptoKit
import Foundation
import GRDB
import Testing
import StradaMAMCore
import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct ProjectTests {
    @Test func projectOwnerGeneratesProxiesForFilteredSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        let registry = try StudioProjects(directory: root.appendingPathComponent("Registry"), studio: Catalog.inMemory())
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try registry.create(name: "Selected footage", customer: "")
        let originals = root.appendingPathComponent("Originals"), previews = root.appendingPathComponent("Proxies")
        for folder in [originals, previews] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try registry.addFolder(originals, to: project.id)
        let catalog = try registry.catalog(project.id)
        func clip(_ name: String) throws -> Asset {
            var asset = Asset(sourcePath: originals.appendingPathComponent(name).path, width: 1920, height: 1080, durationFrames: 48)
            asset.fingerprint = "1-isolated-fixture-" + name
            return try catalog.save(asset)
        }
        let selected = try clip("Selected.mov"), excluded = try clip("Excluded.mov")
        _ = try clip("Still.jpg")
        let grants = try GrantStore(), owner = try grants.invite(name: "Owner")
        let viewer = try grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: try Catalog.inMemory(), grants: grants, proxyRoots: [], delivery: .off, audit: audit)
        api.projects = registry
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil)
        func generate(_ token: String, _ query: [String:String]) -> HTTPResponse {
            api.handle(HTTPRequest(method: "POST", path: "/v1/projects/" + project.id + "/generate-proxies",
                                  query: query, headers: ["authorization":"Bearer " + token,"x-stradaxr":"1"]), peer: "qa")
        }
        let all = ["all":"1", "exclude":excluded.id, "mediaKind":"Video"]
        // With the studio's proxy volume mounted, asking would create a real folder there.
        if !FileManager.default.fileExists(atPath: "/Volumes/SAM_CACHE") {
            #expect(generate(owner.token, all).status == 409)
        }
        try registry.setPreviewRoot(previews, project: project.id)
        #expect(generate(viewer.token, all).status == 403)
        #expect(generate(owner.token, ["ids":newID()]).status == 404)
        let response = generate(owner.token, all)
        #expect(response.status == 200)
        guard case .data(let data) = response.body else { Issue.record("Expected a queue count"); return }
        #expect(try JSONDecoder().decode([String:Int].self, from: data)["queued"] == 1)
        for _ in 0..<200 {
            let progress = try registry.previews.status(project.id)
            if progress.running + progress.queued == 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        var readOnly = Configuration()
        readOnly.readonly = true
        let registryDatabase = try DatabaseQueue(path: root.appendingPathComponent("Registry/Projects.sqlite").path, configuration: readOnly)
        let jobs = try await registryDatabase.read { db in
            try String.fetchAll(db, sql: "SELECT assetID FROM previewJob WHERE projectID=?", arguments: [project.id])
        }
        #expect(jobs == [selected.id])
    }

    /// A scan of a large project can take hours; clips already catalogued must not wait for it.
    @Test func proxiesQueueWhileTheProjectIsStillScanning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = root.appendingPathComponent("Originals"), managed = root.appendingPathComponent("Managed")
        for folder in [originals, managed] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let registry = try StudioProjects(directory: root.appendingPathComponent("Registry"), studio: try Catalog.inMemory())
        let project = try registry.create(name: "Scanning", customer: "")
        try registry.addFolder(originals, to: project.id)
        let store = try DatabaseQueue(path: registry.directory.appendingPathComponent("Projects.sqlite").path)
        try await store.write { try $0.execute(sql: "UPDATE source SET status='Scanning' WHERE projectID=?", arguments: [project.id]) }
        var clip = Asset(sourcePath: originals.appendingPathComponent("A.mov").path, width: 1920, height: 1080, durationFrames: 48)
        clip.fingerprint = "1-scanning"
        clip = try registry.catalog(project.id).save(clip)
        #expect(try registry.isScanning(project.id))
        #expect(try registry.previews.enqueue(project: project.id, assetID: nil, root: managed.path, registry: registry, projectVideos: [clip]) == 1)
        // The whole-project MOV batch still needs a finished scan.
        #expect(throws: ProjectError.busy) {
            try registry.previews.enqueue(project: project.id, assetID: nil, root: managed.path, registry: registry, includeMountedMOV: true)
        }
        for _ in 0..<200 {
            let progress = try registry.previews.status(project.id)
            if progress.running + progress.queued == 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        // The scan can rewrite a clip that is already waiting: asking again queues the current original.
        // A source being removed holds the queue, so the job stays waiting here.
        let held = root.appendingPathComponent("Held")
        try FileManager.default.createDirectory(at: held, withIntermediateDirectories: true)
        try registry.addFolder(held, to: project.id)
        try await store.write { try $0.execute(sql: "UPDATE source SET status='Removing' WHERE path=?", arguments: [held.path]) }
        func ask() throws -> Int {
            try registry.previews.enqueue(project: project.id, assetID: nil, root: managed.path, registry: registry, projectVideos: [clip])
        }
        #expect(try ask() == 1)
        #expect(try ask() == 0)
        clip.fingerprint = "1-rewritten"
        clip = try registry.catalog(project.id).save(clip)
        #expect(try ask() == 1)
        let waiting = clip.id
        let revision = try await store.read { try String.fetchOne($0, sql: "SELECT revision FROM previewJob WHERE assetID=?", arguments: [waiting]) }
        #expect(revision == clip.editorSourceRevision)
    }

    @Test func editorialMarksAreProjectScopedFilterableAndSurviveReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = try Catalog.inMemory(), projects = try StudioProjects(directory: root, studio: studio)
        let project = try projects.create(name: "Review", customer: ""), other = try projects.create(name: "Other", customer: "")
        let catalog = try projects.catalog(project.id), second = try projects.catalog(other.id)
        let clip = try catalog.save(Asset(sourcePath: "/offline/first.mxf"))
        _ = try second.save(clip)
        let unmarked = try catalog.save(Asset(sourcePath: "/offline/second.mxf"))
        let grants = try GrantStore()
        let editor = try grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        let viewer = try grants.invite(name: "Viewer", projectID: project.id, projectRole: .viewer)
        let otherEditor = try grants.invite(name: "Other", projectID: other.id, projectRole: .editor)
        let owner = try grants.invite(name: "Studio")
        _ = try grants.lockInitials(id: editor.grant.id, "ED")
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [], delivery: .off, audit: audit)
        api.projects = projects
        func request(_ path: String, _ token: String, _ method: String, _ query: [String:String], header: Bool = true) -> HTTPResponse {
            var headers = ["authorization": "Bearer " + token]
            if header { headers["x-stradaxr"] = "1" }
            return api.handle(HTTPRequest(method: method, path: path, query: query, headers: headers), peer: "test")
        }
        let endpoint = "/v1/assets/" + clip.id + "/review"
        let good = ["field":"take","value":"good","previous":""]
        #expect(request(endpoint, viewer.token, "POST", good).status == 403)
        #expect(request(endpoint, editor.token, "POST", good, header: false).status == 400)
        #expect(request("/v1/p/"+project.id+"/assets/"+clip.id+"/review", otherEditor.token, "POST", good).status == 403)
        #expect(request(endpoint, editor.token, "POST", good).status == 200)
        #expect(request(endpoint, editor.token, "POST", ["field":"take","value":"bad","previous":""]).status == 409)
        #expect(request(endpoint, editor.token, "POST", ["field":"take","value":"typo","previous":"good"]).status == 400)
        #expect(request(endpoint, editor.token, "POST", ["field":"usage","value":"avoid","previous":""]).status == 200)
        #expect(request(endpoint, editor.token, "POST", ["field":"footage","value":"bts","previous":""]).status == 200)
        _ = try catalog.save(Asset(sourcePath: clip.sourcePath))
        func page(_ query: [String:String], _ token: String) throws -> RemotePage {
            guard case let .data(data) = request("/v1/assets", token, "GET", query.merging(["view":"catalog"]){$1}).body else { throw URLError(.badServerResponse) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(RemotePage.self, from: data)
        }
        let match = try page(["take":"good","usage":"avoid","footage":"bts","limit":"1"], viewer.token)
        #expect(match.total == 1 && match.items.first?.review?.reviewedBy == "ED")
        #expect(try page(["take":"good","usage":"use"], viewer.token).total == 0)
        #expect(try page(["take":"unmarked"], viewer.token).items.map(\.id) == [unmarked.id])
        #expect(try page(["footage":"bts"], otherEditor.token).total == 0)
        #expect(try page(["take":"good","offset":"1"], viewer.token).items.isEmpty)
        #expect(request(endpoint, editor.token, "POST", ["field":"footage","value":"vertical","previous":"bts"]).status == 200)
        #expect(try page(["footage":"vertical"], viewer.token).items.map(\.id) == [clip.id])
        #expect(try page(["footage":"bts"], viewer.token).total == 0)
        #expect(request(endpoint,editor.token,"POST",["field":"priority","value":"high","previous":""]).status == 200)
        #expect(try page(["priority":"high"],viewer.token).items.map(\.id) == [clip.id])
        let tagPath = "/v1/assets/" + clip.id + "/tags"
        let mark = ["label":"Interview select","seconds":"0"]
        #expect(request(tagPath,viewer.token,"POST",mark).status == 403)
        #expect(request(tagPath,editor.token,"POST",mark).status == 200)
        #expect(request(tagPath,editor.token,"POST",mark).status == 200)
        #expect(try catalog.db.read { try SceneTag.filter(Column("assetID") == clip.id && Column("label") == "Interview select").fetchCount($0) } == 1)
        let snapshot = try projects.backup(project.id, to: root)
        let saved = try Catalog(readOnlyAt: snapshot.appendingPathComponent("Catalog.sqlite").path)
        #expect(try saved.db.read { try ClipReview.fetchOne($0, key: clip.id)?.footage } == "vertical")
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil)
        #expect(request("/v1/p/"+project.id+"/assets/"+clip.id+"/review", owner.token, "POST", ["field":"take","value":"","previous":"good"]).status == 200)
        #expect(try page(["take":"unmarked","usage":"avoid"], viewer.token).items.map(\.id) == [clip.id])
    }

    @Test func projectClipListWorksWithTheProxyVolumeOffline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: root, studio: studio)
        let project = try registry.create(name: "Offline media", customer: "")
        let catalog = try registry.catalog(project.id)
        let clip = try catalog.save(Asset(sourcePath: "/offline/clip.mxf"))
        let proxy = ProxyRecord(assetID: clip.id, path: root.appendingPathComponent("missing.mov").path,
                                preset: .remoteHEVC, status: .ready)
        try catalog.save(proxy)
        let grants = try GrantStore()
        let editor = try grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [root.path], delivery: .off, audit: audit)
        api.projects = registry
        func get(_ path: String, query: [String:String] = [:]) -> HTTPResponse {
            api.handle(HTTPRequest(method: "GET", path: path, query: query,
                                   headers: ["authorization":"Bearer " + editor.token]), peer: "test")
        }
        func first(_ query: [String:String]) throws -> RemoteAsset {
            guard case let .data(data) = get("/v1/assets", query: query).body else { throw URLError(.badServerResponse) }
            return try #require(JSONDecoder().decode(RemotePage.self, from: data).items.first)
        }
        let item = try first(["view":"catalog"])
        #expect(item.id == clip.id && item.hasRegisteredProxy == true && item.proxy == nil)
        #expect(try first([:]).proxy == nil)
        #expect(get("/v1/proxies/" + proxy.id).status == 404)
    }

    @Test func verifiedProxyChangesThePosterRevisionWithoutChangingTheOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: root, studio: studio)
        let project = try registry.create(name: "Poster updates", customer: "")
        let catalog = try registry.catalog(project.id)
        var source = Asset(sourcePath: "/offline/Shot.mov", width: 1920, height: 1080, durationFrames: 48)
        source.fingerprint = "same-camera-source"
        let clip = try catalog.save(source)
        let originalPoster = Data([1, 2, 3]), proxyPoster = Data([4, 5, 6])
        try catalog.savePoster(originalPoster, for: clip)
        let proxyFile = root.appendingPathComponent("graded.mp4")
        try Data("verified proxy fixture".utf8).write(to: proxyFile)
        var proxy = ProxyRecord(assetID: clip.id, path: proxyFile.path, preset: .remoteHEVC, status: .ready)
        let grants = try GrantStore()
        let editor = try grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [root.path], delivery: .off, audit: audit)
        api.projects = registry
        func data(_ path: String, query: [String: String] = [:]) throws -> Data {
            let response = api.handle(HTTPRequest(method: "GET", path: path, query: query,
                headers: ["authorization": "Bearer " + editor.token]), peer: "qa")
            guard response.status == 200, case .data(let bytes) = response.body else { throw URLError(.badServerResponse) }
            return bytes
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func listed() throws -> RemoteAsset {
            let page = try decoder.decode(RemotePage.self, from: data("/v1/assets", query: ["view":"catalog"]))
            return try #require(page.items.first)
        }
        func info() throws -> RemoteInfo {
            try decoder.decode(RemoteInfo.self, from: data("/v1/info"))
        }
        let route = "/v1/assets/" + clip.id
        let original = try listed(), before = try info()
        let oldRevision = try #require(original.posterRevision)
        let sourceRevision = try #require(original.sourceRevision)
        #expect(try data(route + "/poster", query: ["revision": sourceRevision, "poster": oldRevision]) == originalPoster)

        #expect(try catalog.publish(proxy, for: clip, poster: proxyPoster))
        let updated = try listed(), after = try info()
        let newRevision = try #require(updated.posterRevision)
        let detail = try decoder.decode(RemoteAssetDetail.self, from: data(route))
        #expect(updated.sourceRevision == sourceRevision && oldRevision != newRevision)
        #expect(detail.asset.posterRevision == newRevision)
        #expect(before.posterCount == after.posterCount)
        #expect(before.posterRevision != nil && after.posterRevision != nil && before.posterRevision != after.posterRevision)
        #expect(try data(route + "/poster", query: ["revision": sourceRevision, "poster": newRevision]) == proxyPoster)
        #expect(try catalog.poster(for: clip.id) == originalPoster)

        proxy.status = .failed
        try catalog.save(proxy)
        #expect(try listed().posterRevision == oldRevision)
        #expect(try data(route + "/poster") == originalPoster)
    }

    @Test func scanStoresAnOfflinePosterAndOriginalAccessFollowsTheProjectSetting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let clip = folder.appendingPathComponent("Original.mp4")
        let tools = try #require(FFmpegTools.locate())
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        generator.arguments = ["-v","error","-f","lavfi","-i","color=c=red:s=80x64:r=24","-t","1","-c:v","libx264",clip.path]
        try generator.run(); generator.waitUntilExit()
        let check1 = generator.terminationStatus == 0  // a local keeps #require compiling with older Xcode
        try #require(check1)
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: root.appendingPathComponent("Catalogs"), studio: studio)
        let project = try registry.create(name: "Originals", customer: "")
        let other = try registry.create(name: "Other", customer: "")
        try registry.addFolder(folder, to: project.id)
        let source = try #require(registry.sources(project.id).first)
        try registry.startScan(project: project.id, sourceID: source.id)
        for _ in 0..<600 where try registry.isScanning(project.id) { try await Task.sleep(nanoseconds: 25_000_000) }
        let catalog = try registry.catalog(project.id)
        let asset = try #require(catalog.allAssets().first)
        let path = "/v1/assets/" + asset.id
        let grants = try GrantStore()
        let member = try grants.invite(name: "Member", projectID: project.id, projectRole: .viewer)
        let outsider = try grants.invite(name: "Another project", projectID: other.id, projectRole: .editor)
        let owner = try grants.invite(name: "Studio browser")
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [root.path], delivery: .off, audit: audit)
        api.projects = registry
        func read(_ route: String, _ token: String, method: String = "GET") -> HTTPResponse {
            api.handle(HTTPRequest(method: method, path: route, headers: ["authorization":"Bearer " + token,"range":"bytes=0-31"]),peer:"qa")
        }
        #expect(read(path+"/original",member.token).status == 404)
        #expect(read(path+"/poster",outsider.token).status == 404)
        #expect(read(path+"/poster",member.token).header("Content-Type") == "image/jpeg")
        try registry.setOriginalSharing(true, project: project.id)
        #expect(read(path+"/original",member.token).status == 428)
        _ = try grants.lockInitials(id: member.grant.id, "QA")
        #expect(read(path+"/original",outsider.token).status == 404)
        let response = read(path+"/original",member.token)
        #expect(response.status == 206 && response.body.length == 32)
        guard case let .openedFile(handle,offset,length) = response.body else {
            if case .data(let error) = response.body { Issue.record("Original request returned \(response.status) · \(String(decoding:error,as:UTF8.self))") }
            else { Issue.record("Expected original media") }
            return
        }
        try handle.seek(toOffset: offset)
        let sourceData = try Data(contentsOf: clip)
        #expect(try handle.read(upToCount: Int(length)) == sourceData.prefix(32))
        #expect(read(path+"/original",member.token,method:"HEAD").body.length == 32)
        try registry.setOriginalSharing(false, project: project.id)
        #expect(read(path+"/original",member.token).status == 404)
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil)
        let ownerPath = "/v1/p/"+project.id+"/assets/"+asset.id
        #expect(read(ownerPath+"/original",owner.token).status == 206)
        let offline = root.appendingPathComponent("Offline.mp4")
        try FileManager.default.moveItem(at: clip, to: offline)
        #expect(read(ownerPath+"/original",owner.token).status == 404)
        #expect(read(ownerPath+"/poster",owner.token).body.length > 100)
        try FileManager.default.createSymbolicLink(at: clip, withDestinationURL: offline)
        #expect(read(ownerPath+"/original",owner.token).status == 404)
    }

    @Test func matchedDailyIsAnUnambiguousProjectPreview() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: root.appendingPathComponent("Projects"), studio: studio)
        let project = try registry.create(name: "Dailies", customer: "")
        let other = try registry.create(name: "Other", customer: "")
        try registry.addFolder(root, to: project.id)
        let catalog = try registry.catalog(project.id)
        let raw = try catalog.save(Asset(sourcePath: root.appendingPathComponent("Test.MXF").path,
            durationFrames: 72, startTimecodeFrames: 200, formatName: "Sony X-OCN ST"))
        let url = root.appendingPathComponent("test.mov")
        let media = Data(repeating: 24, count: 128)
        try media.write(to: url)
        let daily = try catalog.save(Asset(sourcePath: url.path, fileSize: Int64(media.count), videoCodec: "h264",
                                           durationFrames: 72, startTimecodeFrames: 200))
        let stamp = try #require(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let shared = try Catalog(path: registry.directory.appendingPathComponent("Source metadata.sqlite").path)
        _ = try shared.save(daily)
        try shared.db.write { db in
            try db.execute(sql: "INSERT INTO fileStamp VALUES(?,?,?)", arguments: [url.path, daily.fileSize, stamp.timeIntervalSince1970])
        }
        let jpeg = Data([1,2,3])
        try catalog.savePoster(jpeg, for: daily)
        let grants = try GrantStore()
        let member = try grants.invite(name: "Member", projectID: project.id, projectRole: .editor)
        let outsider = try grants.invite(name: "Other", projectID: other.id, projectRole: .viewer)
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [], delivery: .off, audit: audit)
        api.projects = registry
        func read(_ suffix: String, _ token: String) -> HTTPResponse {
            api.handle(HTTPRequest(method: "GET", path: "/v1/assets/" + raw.id + suffix,
                headers: ["authorization":"Bearer " + token,"range":"bytes=0-31"]), peer: "test")
        }
        func detail() throws -> RemoteAssetDetail {
            guard case let .data(data) = read("",member.token).body else { throw URLError(.badServerResponse) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(RemoteAssetDetail.self, from: data)
        }
        #expect(try detail().dailyPreviewName == nil)
        #expect(read("/daily",member.token).status == 404)
        #expect(read("/poster",member.token).body.length == jpeg.count)
        try registry.setOriginalSharing(true, project: project.id)
        #expect(read("/daily",member.token).status == 428)
        _ = try grants.lockInitials(id: member.grant.id,"QA")
        #expect(read("/daily",outsider.token).status == 404)
        #expect(read("/daily",member.token).status == 206)
        #expect(try detail().dailyPreviewName == daily.fileName)
        #expect(try detail().asset.proxy == nil)
        #expect(read("/original",member.token).status == 404)
        var duplicate = try catalog.save(Asset(sourcePath: root.appendingPathComponent("Other/TEST.mp4").path,
            videoCodec: "h264", durationFrames: 72, startTimecodeFrames: 200))
        #expect(read("/daily",member.token).status == 404)
        #expect(try detail().asset.hasPoster == false)
        duplicate.durationFrames += 1
        try catalog.save(duplicate)
        #expect(read("/daily",member.token).status == 206)
        var secondRaw = try catalog.save(Asset(sourcePath: root.appendingPathComponent("Other/TEST.mxf").path,
            durationFrames: 72, startTimecodeFrames: 200, formatName: "Sony X-OCN ST"))
        #expect(read("/daily",member.token).status == 404)
        secondRaw.startTimecodeFrames += 1
        try catalog.save(secondRaw)
        try FileManager.default.removeItem(at: url)
        #expect(read("/daily",member.token).status == 404)
        #expect(try detail().dailyPreviewName == nil)
        #expect(try detail().asset.hasPoster == true)
    }

    @Test func reopeningExistingProjectRetainsItsCompletedScan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try DatabaseQueue(path: root.appendingPathComponent("Projects.sqlite").path)
        try database.write { db in
            try db.execute(sql: """
                CREATE TABLE project(id TEXT PRIMARY KEY, name TEXT NOT NULL, customer TEXT NOT NULL);
                CREATE TABLE source(id TEXT PRIMARY KEY, projectID TEXT NOT NULL REFERENCES project(id),
                    path TEXT NOT NULL, status TEXT NOT NULL, listed INTEGER NOT NULL, skipped INTEGER NOT NULL,
                    elapsed DOUBLE NOT NULL, firstClip DOUBLE, UNIQUE(projectID,path));
                INSERT INTO project VALUES ('p','Existing project','');
                INSERT INTO source VALUES ('s','p','/Volumes/Archive','Complete',12,0,25,1.5);
                """)
        }
        try database.close()
        let studio = try Catalog.inMemory()
        for _ in 0..<2 {
            let registry = try StudioProjects(directory: root, studio: studio)
            let source = try #require(registry.sources("p").first)
            #expect(source.status == "Complete" && source.listed == 12 && source.firstClip == 1.5)
            #expect(source.discovered == nil && source.discoveredFolders == nil && source.discoverySeconds == nil)
            #expect(try !registry.isScanning("p"))
        }
    }

    @Test func invitationIsBoundToOneCatalog() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: root, studio: studio)
        let a = try registry.create(name: "Cut", customer: "Alpha")
        let b = try registry.create(name: "Cut", customer: "Beta")
        let secret = try registry.catalog(b.id).save(Asset(sourcePath: "/test/Beta-clip.mov"))
        _ = try studio.save(Asset(sourcePath: "/test/legacy.mov"))
        let grants = try GrantStore()
        let viewer = try grants.invite(name: "A", projectID: a.id, projectRole: .viewer)
        let old = try grants.invite(name: "Legacy")
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [root.path], delivery: .off, audit: audit)
        api.projects = registry
        func get(_ path: String, token: String) -> HTTPResponse {
            api.handle(HTTPRequest(method: "GET", path: path, headers: ["authorization":"Bearer " + token]), peer:"test")
        }
        let info = get("/v1/info", token: viewer.token)
        guard case let .data(data) = info.body else { Issue.record("Missing info"); return }
        #expect(try JSONDecoder().decode(RemoteInfo.self, from: data).assetCount == 0)
        #expect(get("/v1/assets/" + secret.id, token: viewer.token).status == 404)
        #expect(get("/v1/p/" + b.id + "/info", token: viewer.token).status == 403)
        #expect(get("/v1/projects", token: viewer.token).status == 403)
        #expect(get("/v1/p/" + a.id + "/manifest", token: old.token).status == 403)
        #expect(get("/v1/manifest", token: viewer.token).status == 403)
        let editor = try grants.invite(name: "B", projectID: b.id, projectRole: .editor)
        #expect(get("/v1/assets/" + secret.id, token: editor.token).status == 200)
        #expect(get("/v1/manifest", token: editor.token).status == 200)
        try grants.revoke(id: viewer.grant.id)
        #expect(get("/v1/info", token: viewer.token).status == 401)
    }

    @Test func scansNestedFoldersAndPackagesWithoutFollowingLinksOutsideTheSource() async throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("Card")
        let nested = root.appendingPathComponent("Day 1/Camera/.takes/Media.bundle/Original Media")
        let external = temp.appendingPathComponent("Other customer")
        let proxies = nested.appendingPathComponent("PrOxIeS/Export")
        let thumbnails = root.appendingPathComponent("Thumbnails")
        let originalStills = root.appendingPathComponent("Thumbnails reference")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        for subfolder in [proxies, thumbnails, originalStills] {
            try fm.createDirectory(at: subfolder, withIntermediateDirectories: true)
        }
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aKaQAAAAASUVORK5CYII="))
        try png.write(to: root.appendingPathComponent("Cover.png"))
        try png.write(to: nested.appendingPathComponent("Nested.PNG"))
        try png.write(to: nested.appendingPathComponent("._Nested.PNG"))
        try png.write(to: external.appendingPathComponent("Outside.png"))
        try png.write(to: proxies.appendingPathComponent("GeneratedProxy.png"))
        try png.write(to: thumbnails.appendingPathComponent("GeneratedThumbnail.png"))
        try png.write(to: originalStills.appendingPathComponent("OriginalStill.png"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("LinkedFolder"), withDestinationURL: external)
        try fm.createSymbolicLink(at: nested.appendingPathComponent("Loop"), withDestinationURL: root)

        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: temp.appendingPathComponent("Registry"), studio: studio)
        let project = try registry.create(name: "Recursion", customer: "")
        try registry.addFolder(root, to: project.id)
        let source = try #require(registry.sources(project.id).first)
        #expect(source.discovered == nil && source.status == "Ready to scan")
        try registry.startScan(project: project.id, sourceID: source.id)
        for _ in 0..<200 where try registry.isScanning(project.id) {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let scanned = try #require(registry.sources(project.id).first)
        #expect(scanned.status == "Complete" && scanned.discovered == 3 && scanned.listed == 3)
        #expect(scanned.discoveredFolders == 7 && scanned.discoverySeconds != nil && scanned.skipped == 0)
        let names = try registry.catalog(project.id).allAssets().map(\.fileName)
        #expect(Set(names) == ["Cover.png","Nested.PNG","OriginalStill.png"])
    }

    @Test func sonySidecarCompletesCachedMXFWithoutChangingItsProjectIdentity() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: temp) }
        let card = temp.appendingPathComponent("Card")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let clip = card.appendingPathComponent("Take01.MXF")
        try Data("opaque camera essence".utf8).write(to: clip)
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: temp.appendingPathComponent("Registry"), studio: studio)
        let project = try registry.create(name: "Camera test", customer: "")
        try registry.addFolder(card, to: project.id)
        let source = try #require(registry.sources(project.id).first)
        let catalog = try registry.catalog(project.id)
        func scan() async throws -> Asset {
            try registry.startScan(project: project.id, sourceID: source.id)
            for _ in 0..<200 where try registry.isScanning(project.id) {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            return try #require(catalog.allAssets().first)
        }
        let before = try await scan()
        #expect(before.width == 0)
        let xml = """
            <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.10">
              <Duration value="1708"/><VideoFormat><VideoFrame videoCodec="F55_X-OCN_ST_4K_6:5_2x" formatFps="24p"/>
              <VideoLayout pixel="4096" numOfVerticalLine="3432" pixelAspect="2:1"/></VideoFormat>
            </NonRealTimeMeta>
            """
        let sidecar = card.appendingPathComponent("Take01M01.XML")
        try xml.write(to: sidecar, atomically: true, encoding: .utf8)
        let after = try await scan()
        #expect(before.id == after.id && before.fingerprint == after.fingerprint && after.decodePath == .unsupported)
        #expect(after.formatName == "Sony X-OCN ST" && after.width == 4096 && after.height == 3432)
        #expect(after.pixelAspectNum == 2 && after.pixelAspectDen == 1 && after.durationFrames == 1708)
        var timed = before
        timed.durationFrames = 1300
        timed.startTimecodeFrames = 1013916
        #expect(SonyMXFMetadata.enriched(timed).durationFrames == 1300)
        #expect(SonyMXFMetadata.enriched(timed).startTimecodeFrames == 1013916)
        timed.videoCodec = "h264"
        #expect(SonyMXFMetadata.enriched(timed) == timed)
        try "broken sidecar".write(to: sidecar, atomically: true, encoding: .utf8)
        #expect(SonyMXFMetadata.enriched(before) == before)
    }

    @Test func explicitScanOfflineProxyAndBackup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let managed = root.appendingPathComponent("Studio")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let tools = try #require(FFmpegTools.locate())
        let clip = source.appendingPathComponent("Original.mov")
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        generator.arguments = ["-v","error","-f","lavfi","-i","color=c=blue:s=320x180:r=24","-t","1","-c:v","mpeg4","-timecode","00:00:00:00",clip.path]
        try generator.run(); generator.waitUntilExit()
        #expect(generator.terminationStatus == 0)
        let studio = try Catalog.inMemory()
        let library = MediaLibrary(catalog: studio, tools: tools, storageRoot: managed.path, pipelines: [.software])
        let asset = try await library.importFile(at: clip.path)
        let proxy = try await library.makeProxy(for: asset, preset: .remoteHEVC)
        #expect(proxy.mismatch == nil)
        let registry = try StudioProjects(directory: root.appendingPathComponent("Registry"), studio: studio)
        let project = try registry.create(name: "Test", customer: "")
        let other = try registry.create(name: "Second", customer: "")
        try registry.addFolder(source, to: project.id)
        try registry.addFolder(source, to: project.id)
        try registry.addFolder(source, to: other.id)
        #expect(try registry.sources(project.id).count == 1)
        let selected = try #require(registry.sources(project.id).first)
        #expect(selected.status == "Ready to scan")
        let catalog = try registry.catalog(project.id)
        #expect(try catalog.allAssets().isEmpty)
        func scan() async throws -> ProjectSource {
            try registry.startScan(project: project.id, sourceID: selected.id)
            for _ in 0..<600 {
                let status = try #require(registry.sources(project.id).first)
                if status.status != "Scanning" { return status }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw URLError(.timedOut)
        }
        let first = try await scan()
        #expect(first.discovered == 1 && first.listed == 1 && first.status == "Complete" && first.firstClip != nil)
        #expect(try await scan().listed == 1)
        #expect(try catalog.allAssets().count == 1)
        #expect(try registry.catalog(other.id).allAssets().isEmpty)
        try fm.moveItem(at: source, to: root.appendingPathComponent("Unplugged"))
        #expect(try await scan().status.hasPrefix("Waiting for source"))
        #expect(try catalog.asset(id: asset.id) != nil)
        let grants = try GrantStore()
        let invite = try grants.invite(name: "Viewer", projectID: project.id, projectRole: .viewer)
        _ = try grants.lockInitials(id: invite.grant.id, "QA")
        let renderer = RemoteProxyRenderer(tools: tools, cacheRoot: managed.appendingPathComponent("Delivery").path, mode: .editorial)
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [library.proxyRoot], delivery: .required(renderer), audit: audit)
        api.projects = registry
        func get(_ path: String) -> HTTPResponse {
            api.handle(HTTPRequest(method:"GET",path:path,headers:["authorization":"Bearer " + invite.token,"range":"bytes=0-31"]),peer:"test")
        }
        func detail() throws -> [String: Any] {
            let response = get("/v1/assets/" + asset.id)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return try #require(JSONSerialization.jsonObject(with: data) as? [String:Any])
        }
        #expect(try detail()["sourceOnline"] as? Bool == false)
        var playback = get("/v1/proxies/" + proxy.id)
        for _ in 0..<80 where playback.status == 202 {
            try await Task.sleep(nanoseconds: 100_000_000)
            playback = get("/v1/proxies/" + proxy.id)
        }
        #expect(playback.status == 206 && playback.body.length == 32)
        let backup = try registry.backup(project.id, to: root)
        let restored = try Catalog(readOnlyAt: backup.appendingPathComponent("Catalog.sqlite").path)
        #expect(try restored.asset(id: asset.id)?.sourcePath == clip.path)
        #expect(try restored.proxies(forAsset: asset.id).first?.id == proxy.id)
        try fm.moveItem(at: URL(fileURLWithPath: proxy.path), to: root.appendingPathComponent("Proxy-offline.mov"))
        #expect(try detail()["registeredProxyUnavailable"] as? Bool == true)
        #expect(try catalog.allAssets().count == 1)
    }
}
#endif

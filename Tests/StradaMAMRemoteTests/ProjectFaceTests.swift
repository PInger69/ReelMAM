#if os(macOS)
import CryptoKit
import Foundation
import GRDB
import Testing
import StradaMAMCore
import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct ProjectFaceTests {
    @Test func faceScanRunsAgainstOnlyTheSelectedProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: root, studio: studio)
        let project = try registry.create(name: "Face review", customer: "")
        let other = try registry.create(name: "Other project", customer: "")
        let catalog = try registry.catalog(project.id)
        let asset = try catalog.save(Asset(sourcePath: "/original.mov", durationFrames: 24))
        let url = root.appendingPathComponent("proxy.mp4")
        let tools = try #require(FFmpegTools.locate())
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        // A known face clip can exercise the same route and gallery with a positive sample.
        let faceMovie = ProcessInfo.processInfo.environment["SAM_TEST_PROJECT_FACE_MOVIE"]
        let input = faceMovie.map { ["-i", $0] } ?? ["-f","lavfi","-i","color=c=blue:s=160x90:r=24"]
        ffmpeg.arguments = ["-v","error"] + input + ["-an","-t","1","-r","24","-c:v","libx264",url.path]
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        let check1 = ffmpeg.terminationStatus == 0  // a local keeps #require compiling with older Xcode
        try #require(check1)
        try catalog.save(ProxyRecord(assetID: asset.id, path: url.path, preset: .h264_720, status: .ready))

        let grants = try GrantStore()
        let owner = try grants.invite(name: "Studio")
        let viewer = try grants.invite(name: "Viewer", projectID: project.id, projectRole: .viewer)
        _ = try grants.lockInitials(id: owner.grant.id, "QA")
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [root.path], delivery: .off, audit: audit)
        api.projects = registry
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil)
        api.studioCast = StudioCast(verify: { _, _ in })
        func request(_ resource: String, projectID: String, token: String, method: String = "GET") -> HTTPResponse {
            api.handle(HTTPRequest(method: method, path: "/v1/p/" + projectID + "/" + resource, query: [:],
                        headers: ["x-stradaxr":"1","authorization":"Bearer " + token]), peer: "test")
        }
        func page(_ id: String) throws -> StudioCast.PeoplePage {
            let reply = request("cast/people", projectID: id, token: owner.token)
            guard case let .data(data) = reply.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(StudioCast.PeoplePage.self, from: data)
        }
        #expect(try page(project.id).registeredClips == 1)
        #expect(try page(other.id).registeredClips == 0)
        #expect(request("cast/scan-project", projectID: project.id, token: viewer.token, method: "POST").status == 403)
        #expect(request("cast/people", projectID: project.id, token: viewer.token).status == 403)
        #expect(try !registry.project(project.id).indexFacesAutomatically)
        try #require(request("cast/scan-project", projectID: project.id, token: owner.token, method: "POST").status == 200)
        for _ in 0..<300 where try page(project.id).scanning {
            try await Task.sleep(for: .milliseconds(50))
        }
        let scanned = try page(project.id)
        #expect(scanned.completedClips == 1)
        if faceMovie == nil {
            #expect(scanned.unknownCount == 0)
        } else {
            #expect(scanned.unknownCount > 0)
            let portrait = try #require(scanned.people.first?.portrait)
            func portraitResponse(_ projectID: String) -> HTTPResponse {
                api.handle(HTTPRequest(method: "GET", path: "/v1/p/" + projectID + "/cast/portrait",
                                       query: ["id":portrait], headers: ["authorization":"Bearer " + owner.token]), peer: "test")
            }
            #expect(portraitResponse(project.id).status == 200)
            #expect(portraitResponse(other.id).status == 404)
        }
        #expect(try page(other.id).completedClips == 0)
        #expect(try await studio.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM faceScan") } == 0)

        // Restart the host registry and publish a new proxy without making another scan request.
        let reopened = try StudioProjects(directory: root, studio: studio)
        #expect(try reopened.project(project.id).indexFacesAutomatically)
        let restartedCatalog = try reopened.catalog(project.id)
        let otherCatalog = try reopened.catalog(other.id)
        let originals = Data("source file".utf8)
        let source = root.appendingPathComponent("source.mov")
        try originals.write(to: source)
        let newProxy = root.appendingPathComponent("new-proxy.mp4")
        try FileManager.default.copyItem(at: url, to: newProxy)
        let incoming = try restartedCatalog.save(Asset(sourcePath: source.path, durationFrames: 24))
        let untouched = try otherCatalog.save(Asset(sourcePath: source.path, durationFrames: 24))
        try restartedCatalog.save(ProxyRecord(assetID: incoming.id, path: newProxy.path, preset: .h264_720, status: .ready))
        try otherCatalog.save(ProxyRecord(assetID: untouched.id, path: newProxy.path, preset: .h264_720, status: .ready))
        let scanner = StudioCast(verify: { _, _ in })
        try #require(await reopened.indexPendingFaces(using: scanner, fallbackRoot: root.path))
        let processed = try await restartedCatalog.db.read { db in
            try Bool.fetchOne(db, sql: "SELECT complete FROM faceScan WHERE assetID=?", arguments: [incoming.id])
        }
        #expect(processed == true)
        let otherScanCount = try await otherCatalog.db.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM faceScan")
        }
        #expect(otherScanCount == 0)
        #expect(try Data(contentsOf: source) == originals)
    }
}
#endif

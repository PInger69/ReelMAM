#if os(macOS)
import Foundation
import Testing
import StradaMAMCore
@testable import StradaMAMRemote

@Suite struct RecoveredClipRoutesTests {
    @Test func projectShowsOnlyTheCompleteClipAndStillResolvesTheOldDetail() throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let owner = try fixture.user("owner-recovery@example.test")
        let token = try fixture.token(owner)
        let project = try fixture.projects.create(name: "Recovered", customer: "")
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        let catalog = try fixture.projects.catalog(project.id)
        let proxies = fixture.root.appendingPathComponent("Proxies")
        try FileManager.default.createDirectory(at: proxies, withIntermediateDirectories: true)
        let partialPath = fixture.root.appendingPathComponent("Interrupted.mov")
        let cameraPath = fixture.root.appendingPathComponent("Camera.mov")
        let proxyPath = proxies.appendingPathComponent("Camera.mov")
        try Data([1, 2]).write(to: partialPath)
        try Data([1, 2, 3]).write(to: cameraPath)
        try Data([4, 5]).write(to: proxyPath)
        var interrupted = Asset(sourcePath: partialPath.path, fileSize: 2)
        interrupted.fingerprint = "2-partial"
        let partial = try catalog.save(interrupted)
        var camera = Asset(sourcePath: cameraPath.path, fileSize: 3, width: 320, height: 180, durationFrames: 24)
        camera.fingerprint = "3-complete"
        let complete = try catalog.save(camera)
        let proxy = ProxyRecord(assetID: complete.id, path: proxyPath.path, preset: .remoteHEVC, status: .ready)
        try catalog.save(proxy)
        let prefix = "/v1/p/\(project.id)"
        func get<T: Decodable>(_ route: String, as type: T.Type, query: [String: String] = [:]) throws -> T {
            let response = fixture.request(prefix + route, token: token, query: query)
            let check1 = response.status == 200  // a local keeps #require compiling with older Xcode
            try #require(check1)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(type, from: data)
        }
        #expect(try get("/assets", as: RemotePage.self).total == 2)
        let proof = RecoveredClipProof(partialAssetID: partial.id, recoveredAssetID: complete.id,
                                       partialFingerprint: "2-partial", recoveredFingerprint: "3-complete",
                                       matchedBytes: 2, prefixSHA256: String(repeating: "b", count: 64))
        try catalog.recordRecoveredClip(proof)

        let listing = try get("/assets", as: RemotePage.self)
        #expect(listing.total == 1)
        #expect(listing.items.map(\.id) == [complete.id])
        #expect(listing.items.first?.proxy?.id == proxy.id)
        #expect(try get("/assets", as: RemotePage.self, query: ["q": "Interrupted"]).items.map(\.id) == [complete.id])
        #expect(try get("/info", as: RemoteInfo.self).assetCount == 1)
        let old = try get("/assets/" + partial.id, as: RemoteAssetDetail.self)
        #expect(old.asset.id == partial.id)
        #expect(old.asset.proxy == nil)
        #expect(old.recoveredClip?.id == complete.id && old.recoveredClip?.fileName == "Camera.mov")
        let availability = try ProjectMediaStatus.read(catalog: catalog, roots: [proxies.path])
        let counts = ProjectMediaStatus.Counts([availability])
        #expect(counts.videos == 1 && counts.needsProxy == 0 && counts.proxyReady == 1)
        #expect(try Data(contentsOf: partialPath) == Data([1, 2]))
        #expect(try Data(contentsOf: cameraPath) == Data([1, 2, 3]))
    }
}
#endif

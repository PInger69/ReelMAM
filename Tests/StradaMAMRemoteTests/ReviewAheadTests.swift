#if os(macOS)
import Foundation
import StradaMAMCore
import StradaMAMMedia
import Testing
@testable import StradaMAMRemote

@Suite struct ReviewAheadTests {
    private struct Direct: ProxyDeliveryProvider {
        // Delivery would hand out a converted copy; reviews are made from the registered proxy.
        func state(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState { .ready(path: proxy.path + ".converted") }
        func reviewSource(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState { .ready(path: proxy.path) }
    }

    @Test(.enabled(if: FFmpegTools.locate() != nil))
    func aReviewMadeAheadIsTheOneThePlayerFinds() async throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let user = try fixture.user("owner@example.test")
        let token = try fixture.token(user)
        let project = try fixture.projects.create(name: "Ahead", customer: "")
        try fixture.users.assignOwner(userID: user.id, projectID: project.id)
        // Not under the temporary folder: the player refuses to open a proxy through its /var alias.
        let proxies = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/review-ahead-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: proxies) }
        try FileManager.default.createDirectory(at: proxies, withIntermediateDirectories: true)
        let clip = proxies.appendingPathComponent("clip.mp4")
        let job = Process()
        job.executableURL = URL(fileURLWithPath: try #require(FFmpegTools.locate()).ffmpeg)
        job.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=24:duration=2",
                         "-c:v", "libx264", "-pix_fmt", "yuv420p", clip.path]
        try job.run()
        job.waitUntilExit()
        try #require(job.terminationStatus == 0)
        let catalog = try fixture.projects.catalog(project.id)
        let asset = try catalog.save(Asset(sourcePath: fixture.root.appendingPathComponent("original.mov").path,
                                           frameRate: FrameRate(24, 1), durationFrames: 48))
        try catalog.save(ProxyRecord(assetID: asset.id, path: clip.path, preset: .remoteHEVC, status: .ready))
        let cache = fixture.projects.browserPlayback
        let api = RemoteAPI(catalog: catalog, grants: fixture.grants, proxyRoots: [proxies.path], delivery: .required(Direct()),
                            audit: fixture.api.audit)
        api.projects = fixture.projects
        api.accountService = fixture.api.accountService
        func playback() -> HTTPResponse {
            api.handle(HTTPRequest(method: "HEAD", path: "/v1/p/\(project.id)/assets/\(asset.id)/playback",
                                   query: ["input": "proxy", "profile": "compact-v1"],
                                   headers: ["x-stradaxr": "1", "authorization": "Bearer " + token]), peer: "test")
        }
        #expect(playback().status != 200)
        // A host short of disk space makes nothing ahead.
        let refused = try await RemoteAPI.prepareReviewAhead(for: asset, project: project.id, catalog: catalog,
                                                             roots: [RemoteAPI.canonical(proxies.path)],
                                                             delivery: Direct(), cache: cache, freeSpaceFloor: .max)
        #expect(!refused)
        let made = try await RemoteAPI.prepareReviewAhead(for: asset, project: project.id, catalog: catalog,
                                                          roots: [RemoteAPI.canonical(proxies.path)],
                                                          delivery: Direct(), cache: cache, freeSpaceFloor: 0)
        #expect(made)
        let found = playback()
        #expect(found.status == 200, "status \(found.status)")
        let again = try await RemoteAPI.prepareReviewAhead(for: asset, project: project.id, catalog: catalog,
                                                           roots: [RemoteAPI.canonical(proxies.path)],
                                                           delivery: Direct(), cache: cache, freeSpaceFloor: 0)
        #expect(!again)
    }
}
#endif

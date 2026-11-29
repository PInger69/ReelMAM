#if os(macOS)
import Foundation
import StradaMAMCore
import StradaMAMMedia
import Testing
@testable import StradaMAMRemote

@Suite struct AudioPeakMeterTests {
    @Test func samplesTheAuthorizedProxyAtTheRequestedTime() async throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let tools = try #require(FFmpegTools.locate())
        let proxyDirectory = fixture.root.appendingPathComponent("Proxies")
        try FileManager.default.createDirectory(at: proxyDirectory, withIntermediateDirectories: true)
        let proxyFile = proxyDirectory.appendingPathComponent("stereo.mov")
        let encoder = Process()
        encoder.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        encoder.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=s=32x32:r=24",
                             "-itsoffset", "1.25", "-f", "lavfi", "-i",
                             #"aevalsrc=if(lt(t\,4)\,0.5\,0.25)*sin(2*PI*220*t)|0.125*sin(2*PI*440*t):s=48000"#,
                             "-t", "6", "-c:v", "libx264", "-c:a", "pcm_f32le", proxyFile.path]
        try encoder.run()
        encoder.waitUntilExit()
        let check1 = encoder.terminationStatus == 0  // a local keeps #require compiling with older Xcode
        try #require(check1)
        let before = try Data(contentsOf: proxyFile)
        let owner = try fixture.user("owner@peaks.test")
        let viewer = try fixture.user("viewer@peaks.test")
        let outsider = try fixture.user("outsider@peaks.test")
        let viewerToken = try fixture.token(viewer)
        let outsiderToken = try fixture.token(outsider)
        let project = try fixture.projects.create(name: "Peak fixture", customer: "")
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        let invite = try fixture.users.invite(projectID: project.id, by: owner.id, email: viewer.email, role: "viewer")
        _ = try fixture.users.accept(invite: invite, userID: viewer.id)
        let catalog = try fixture.projects.catalog(project.id)
        let asset = try catalog.save(Asset(sourcePath: fixture.root.appendingPathComponent("Offline original.mov").path,
                                           frameRate: .fps24, durationFrames: 144, audioChannels: 2))
        let proxy = ProxyRecord(assetID: asset.id, path: proxyFile.path, preset: .h264_720, status: .ready)
        try catalog.save(proxy)
        let route = "/v1/p/\(project.id)/assets/\(asset.id)/audio-peaks"

        #expect(fixture.request(route).status == 401)
        #expect(fixture.request(route, token: outsiderToken).status == 403)
        #expect(fixture.request(route, token: viewerToken, query: ["input": "original"]).status == 404)
        #expect(fixture.request(route, token: viewerToken, query: ["at": "-1"]).status == 400)
        #expect(fixture.request(route, token: viewerToken, query: ["at": "nan"]).status == 400)
        #expect(fixture.request(route, token: viewerToken, query: ["at": "20"]).status == 404)
        #expect(fixture.request(route, token: viewerToken, query: ["input": "other"]).status == 400)

        func read(at seconds: Double) async throws -> AudioPeakMeter.Segment {
            // Up to a minute: on a busy machine the first read of the proxy can take a while.
            for _ in 0..<1500 {
                let response = fixture.request(route, token: viewerToken, query: ["at": String(seconds), "input": "proxy"])
                if response.status != 202 {
                    let check2 = response.status == 200  // a local keeps #require compiling with older Xcode
                    try #require(check2)
                    guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
                    return try JSONDecoder().decode(AudioPeakMeter.Segment.self, from: data)
                }
                #expect(response.header("Retry-After") == "1")
                try await Task.sleep(for: .milliseconds(40))
            }
            throw URLError(.timedOut)
        }
        let beginning = try await read(at: 0.7)
        let later = try await read(at: 5.2)
        #expect(beginning.startSeconds == 0 && beginning.intervalSeconds == 0.05)
        #expect(later.startSeconds == 4 && later.intervalSeconds == 0.05)
        #expect(beginning.channels == 2 && beginning.peaks.count == 80)
        #expect(later.channels == 2 && later.peaks.count == 40)
        #expect(beginning.peaks.prefix(25).allSatisfy { $0 == [0, 0] })
        let first = try #require(beginning.peaks.dropFirst(30).first)
        let second = try #require(later.peaks.dropFirst(30).first)
        #expect(abs(first[0] - 0.5) < 0.005 && abs(first[1] - 0.125) < 0.005)
        #expect(abs(second[0] - 0.25) < 0.005 && abs(second[1] - 0.125) < 0.005)
        #expect(try Data(contentsOf: proxyFile) == before)
        try fixture.users.revoke(projectID: project.id, by: owner.id, memberID: viewer.id)
        #expect(fixture.request(route, token: viewerToken, query: ["at": "5.2"]).status == 403)
    }
}
#endif

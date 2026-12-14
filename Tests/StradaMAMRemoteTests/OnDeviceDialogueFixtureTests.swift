#if os(macOS)
import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMRemote

@Suite struct OnDeviceDialogueFixtureTests {
    /// Exercises the production worker and caption endpoints with the synthesized lighthouse clip.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_SPOKEN_LIGHTHOUSE_FIXTURE"] != nil))
    func verifiedProxyBecomesSearchableDialogueAndCaptionDownloads() async throws {
        guard #available(macOS 26.0, *) else { return }
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["SAM_SPOKEN_LIGHTHOUSE_FIXTURE"])
        UserDefaults.standard.register(defaults: ["dialogueLanguage": "en-US"])

        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let project = try fixture.projects.create(name: "Speech Fixture", customer: "")
        let owner = try fixture.user("owner@speech-fixture.test")
        let viewer = try fixture.user("viewer@speech-fixture.test")
        let stranger = try fixture.user("stranger@speech-fixture.test")
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        let invite = try fixture.users.invite(projectID: project.id, by: owner.id, email: viewer.email, role: "viewer")
        _ = try fixture.users.accept(invite: invite, userID: viewer.id)
        let viewerToken = try fixture.token(viewer)
        let strangerToken = try fixture.token(stranger)

        let directory = fixture.root.appendingPathComponent("Proxies", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try fixture.projects.setPreviewRoot(directory, project: project.id)
        let proxy = directory.appendingPathComponent("LighthouseProxy.mp4")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: proxy)
        let source = fixture.root.appendingPathComponent("OfflineOriginal.mov")
        var clip = Asset(sourcePath: source.path, width: 320, height: 180, frameRate: .fps24,
                         durationFrames: 137, audioChannels: 1)
        clip.fingerprint = SourceFingerprint.compute(path: proxy.path)
        let catalog = try fixture.projects.catalog(project.id)
        let asset = try catalog.save(clip)
        try catalog.save(ProxyRecord(assetID: asset.id, path: proxy.path, preset: .h264_720, status: .ready))
        let projectPath = "/v1/p/\(project.id)"
        let clipPath = projectPath + "/assets/\(asset.id)"
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(fixture.request(clipPath + "/captions.vtt", token: viewerToken).status == 404)
        try #require(try fixture.projects.queueProjectTranscription(project.id) == 1)

        let deadline = ContinuousClock.now + .seconds(90)
        var result = try fixture.projects.transcription.clipStatus(projectID: project.id, assetID: asset.id)
        while let state = result?.state, ["queued", "running"].contains(state), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
            result = try fixture.projects.transcription.clipStatus(projectID: project.id, assetID: asset.id)
        }
        try #require(result?.state == "completed", "Worker state \(result?.state ?? "missing"): \(result?.detail ?? "")")
        #expect(try fixture.projects.queueProjectTranscription(project.id) == 0)

        func data(_ response: HTTPResponse) throws -> Data {
            let check1 = response.status == 200  // a local keeps #require compiling with older Xcode
            try #require(check1)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return data
        }
        let vtt = try String(decoding: data(fixture.request(clipPath + "/captions.vtt", token: viewerToken)), as: UTF8.self)
        let srt = try String(decoding: data(fixture.request(clipPath + "/captions.srt", token: viewerToken)), as: UTF8.self)
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
        #expect(vtt.localizedCaseInsensitiveContains("yellow lighthouse"))
        #expect(srt.hasPrefix("1\n00:"))
        #expect(srt.localizedCaseInsensitiveContains("opening scene"))
        let search = fixture.request(projectPath + "/search", token: viewerToken, query: ["q": "ocean"])
        let hits = try JSONDecoder().decode([RemoteSearchHit].self, from: data(search))
        #expect(hits.contains { $0.assetID == asset.id && $0.kind == "transcript" && ($0.timeSeconds ?? 0) > 1 })
        #expect(fixture.request(clipPath + "/transcription", token: strangerToken).status == 403)
        #expect(fixture.request(clipPath + "/captions.srt").status == 401)
        if let output = environment["SAM_SPEECH_FIXTURE_EXPORT"] {
            let url = URL(fileURLWithPath: output, isDirectory: true)
            try vtt.write(to: url.appendingPathComponent("HostedSpeech.vtt"), atomically: true, encoding: .utf8)
            try srt.write(to: url.appendingPathComponent("HostedSpeech.srt"), atomically: true, encoding: .utf8)
        }
    }
}
#endif

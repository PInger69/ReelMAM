#if os(macOS)
import AVFoundation
import Foundation
import StradaMAMAI
import StradaMAMCore
import Testing
@testable import StradaMAMRemote

@Suite struct ProjectTranscriptionTests {
    private actor Calls {
        var paths: [String] = []
        func add(_ url: URL) { paths.append(url.resolvingSymlinksInPath().path) }
    }

    private func engine(_ calls: Calls) -> ProjectTranscription.Engine {
        .init(prepare: { _, _ in }, transcribe: { url, id, _ in
            await calls.add(url)
            var speech = Transcription.noDialogue
            speech.segments = [TranscriptSegment(assetID: id, startSeconds: 0.2, endSeconds: 0.8,
                                                 text: "Harbour is open.")]
            return speech
        })
    }

    private func wait(for wanted: String, registry: StudioProjects, project: String, asset: String) async throws {
        for _ in 0..<250 {
            if try registry.transcription.clipStatus(projectID: project, assetID: asset)?.state == wanted { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try registry.transcription.clipStatus(projectID: project, assetID: asset)?.state == wanted)
    }

    @Test func existingProxiesAreIndexedOnceAndAChangedSourceRetiresOldDialogue() async throws {
        let fixture = try ProjectSourceFolderTests.Fixture()
        defer { fixture.cleanup() }
        let calls = Calls()
        let registry = try StudioProjects(directory: fixture.registry.directory, studio: fixture.studio,
                                          transcriptionEngine: engine(calls))
        let cache = try fixture.folder("Proxies")
        try registry.setPreviewRoot(cache, project: fixture.project.id)
        let media = cache.appendingPathComponent("proxy.mov")
        try Data([1, 2, 3]).write(to: media)
        let catalog = try registry.catalog(fixture.project.id)
        var original = Asset(sourcePath: fixture.root.appendingPathComponent("Offline.mov").path,
                             fileSize: 3, width: 1920, height: 1080, frameRate: .fps24,
                             durationFrames: 24, audioChannels: 2)
        original.fingerprint = "3-a"
        let clip = try catalog.save(original)
        try catalog.save(ProxyRecord(assetID: clip.id, path: media.path, preset: .remoteHEVC, status: .ready))

        #expect(try registry.queueProjectTranscription(fixture.project.id) == 1)
        try await wait(for: "completed", registry: registry, project: fixture.project.id, asset: clip.id)
        #expect(try catalog.search("harbour").first?.timeSeconds == 0.2)
        let reopened = try StudioProjects(directory: fixture.registry.directory, studio: fixture.studio,
                                          transcriptionEngine: engine(calls))
        #expect(try reopened.queueProjectTranscription(fixture.project.id) == 0)
        #expect(await calls.paths == [media.resolvingSymlinksInPath().path])

        var changed = clip
        changed.fingerprint = "3-b"
        _ = try catalog.save(changed, preservingReview: true)
        #expect(try catalog.transcript(forAsset: clip.id).isEmpty)
        #expect(try catalog.search("harbour").isEmpty)
    }

    @Test func scanningQueuesReadOnlyOriginalAudioWithNoProxy() async throws {
        let fixture = try ProjectSourceFolderTests.Fixture()
        defer { fixture.cleanup() }
        let calls = Calls()
        let registry = try StudioProjects(directory: fixture.registry.directory, studio: fixture.studio,
                                          automaticTranscription: true, transcriptionEngine: engine(calls))
        let folder = try fixture.folder("Production audio")
        let original = folder.appendingPathComponent("Dialogue.wav")
        do {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
            buffer.frameLength = 48_000
            try AVAudioFile(forWriting: original, settings: format.settings).write(from: buffer)
        }
        let unchanged = try Data(contentsOf: original)
        try registry.addFolder(folder, to: fixture.project.id)
        let source = try #require(registry.sources(fixture.project.id).first)
        try registry.startScan(project: fixture.project.id, sourceID: source.id)
        for _ in 0..<500 where try registry.isScanning(fixture.project.id) { try await Task.sleep(for: .milliseconds(20)) }
        let catalog = try registry.catalog(fixture.project.id)
        let clip = try #require(catalog.allAssets().first)
        #expect(clip.mediaKind == .audio)
        #expect(try catalog.proxies(forAsset: clip.id).isEmpty)
        try await wait(for: "completed", registry: registry, project: fixture.project.id, asset: clip.id)
        #expect(try catalog.search("harbour").first?.assetID == clip.id)
        #expect(await calls.paths == [original.resolvingSymlinksInPath().path])
        #expect(try Data(contentsOf: original) == unchanged)
    }
}
#endif

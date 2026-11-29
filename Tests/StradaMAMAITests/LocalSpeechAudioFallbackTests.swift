#if os(macOS)
import AVFoundation
import Foundation
import StradaMAMMedia
import Testing
@testable import StradaMAMAI

@Suite struct LocalSpeechAudioFallbackTests {
    @Test func extractsAllMXFAudioTracksWithoutChangingTheSource() async throws {
        guard let tools = FFmpegTools.locate() else { return }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let original = folder.appendingPathComponent("Camera.mxf")
        try await tools.runOffPool(tools.ffmpeg, ["-v","error","-nostdin","-n",
            "-f","lavfi","-i","testsrc2=size=320x240:rate=25",
            "-f","lavfi","-i","sine=frequency=220:sample_rate=48000",
            "-f","lavfi","-i","sine=frequency=440:sample_rate=48000",
            "-map","0:v","-map","1:a","-map","2:a","-t","2","-c:v","mpeg2video",
            "-c:a","pcm_s16le","-f","mxf",original.path])
        let source = try Data(contentsOf: original)
        let tempAudio = try await LocalSpeechAudioFallback.withMediaURL(for: original) { media in
            let asset = AVURLAsset(url: media)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            let video = try await asset.loadTracks(withMediaType: .video)
            let duration = try await asset.load(.duration).seconds
            #expect(audio.count == 2)
            #expect(video.isEmpty)
            #expect(abs(duration - 2) < 0.05)
            return media
        }
        #expect(!fm.fileExists(atPath: tempAudio.path))
        #expect(try Data(contentsOf: original) == source)
    }
}
#endif

#if os(macOS)
import Foundation
import StradaMAMCore
import StradaMAMMedia
import Testing
@testable import StradaMAMRemote

struct ThumbnailScrubStoreTests {
    @Test(.enabled(if: FFmpegTools.locate() != nil))
    func aPrewarmedStripIsReadyAtOnceEvenAfterARestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = root.appendingPathComponent("clip.mp4")
        let job = Process()
        job.executableURL = URL(fileURLWithPath: try #require(FFmpegTools.locate()).ffmpeg)
        job.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=2",
                         "-c:v", "libx264", "-pix_fmt", "yuv420p", clip.path]
        try job.run()
        job.waitUntilExit()
        #expect(job.terminationStatus == 0)
        let asset = Asset(sourcePath: clip.path, frameRate: FrameRate(24, 1), durationFrames: 48)
        let revision = try #require(Catalog.proxyPosterFileRevision(at: clip.path))
        let store = root.appendingPathComponent("strips")
        await ThumbnailScrub(directory: store).prewarm(for: asset, path: clip.path, revision: revision)
        guard case .ready(let strip) = ThumbnailScrub(directory: store).strip(for: asset, path: clip.path, revision: revision) else {
            Issue.record("The kept strip should be ready on first request")
            return
        }
        #expect(!strip.frames.isEmpty)
    }
}
#endif

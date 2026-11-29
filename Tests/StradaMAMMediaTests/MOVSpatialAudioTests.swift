#if os(macOS)
import AVFoundation
import Foundation
import Testing
@testable import StradaMAMMedia

@Suite struct MOVSpatialAudioTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_APAC_ORIGINAL"] != nil &&
                         ProcessInfo.processInfo.environment["SAM_TEST_APAC_STAGED"] != nil))
    func originalSpatialAudioDecodesAfterRestoringItsHeader() async throws {
        let env = ProcessInfo.processInfo.environment
        let original = URL(fileURLWithPath: try #require(env["SAM_TEST_APAC_ORIGINAL"]))
        let seed = URL(fileURLWithPath: try #require(env["SAM_TEST_APAC_STAGED"]))
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let staged = directory.appendingPathComponent("staged.mov")
        try fm.copyItem(at: seed, to: staged)
        let sourceBefore = try fm.attributesOfItem(atPath: original.path)
        let proxyBefore = try fm.attributesOfItem(atPath: staged.path)[.size] as? NSNumber
        let preservation = try MOVSpatialAudio.read(from: original, pictureFrames: 34_080)
        #expect(try !MOVSpatialAudio.matchesDescription(original: original, output: staged))
        #expect(throws: MOVTimingError.invalid) { try preservation.restore(in: original) }
        try preservation.restore(in: staged)
        #expect(try MOVSpatialAudio.matchesDescription(original: original, output: staged))
        #expect(try fm.attributesOfItem(atPath: staged.path)[.size] as? NSNumber == proxyBefore)
        let sourceAfter = try fm.attributesOfItem(atPath: original.path)
        for key in [FileAttributeKey.size, .systemFileNumber, .modificationDate] {
            #expect((sourceBefore[key] as? NSObject) == (sourceAfter[key] as? NSObject))
        }
        for track in 0..<2 {
            let source = try await pcm(original, track: track)
            let proxy = try await pcm(staged, track: track)
            #expect(!source.isEmpty)
            #expect(proxy == source)
        }
    }

    private func pcm(_ url: URL, track index: Int) async throws -> Data {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let check1 = tracks.count == 2  // a local keeps #require compiling with older Xcode
        try #require(check1)
        let track = tracks[index]
        let decodable = try await track.load(.isDecodable)
        try #require(decodable)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 8))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        try #require(reader.canAdd(output))
        reader.add(output)
        let started = reader.startReading()
        try #require(started)
        var pcm = Data()
        while let sample = output.copyNextSampleBuffer() {
            let buffer = try #require(CMSampleBufferGetDataBuffer(sample))
            var data = Data(count: CMBlockBufferGetDataLength(buffer))
            let status = data.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
            }
            try #require(status == noErr)
            pcm.append(data)
        }
        if let error = reader.error { throw error }
        return pcm
    }
}
#endif

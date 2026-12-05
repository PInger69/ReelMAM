#if os(macOS)
import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMMedia

@Suite struct FragmentedMOVTimingTests {
    @Test func checksWholeIndexedPictureInsteadOfTheFirstSampleTable() throws {
        let tools = try #require(FFmpegTools.locate())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clip = directory.appendingPathComponent("fragmented.mov")
        try tools.run(tools.ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "color=c=yellow:s=64x32:r=24",
                                     "-frames:v", "480", "-c:v", "prores_ks", "-threads", "1",
                                     "-frag_duration", "9000000", "-timecode", "11:53:13:00", clip.path])
        let probe = try tools.probe(path: clip.path)
        #expect(probe.videoStream?.nb_frames == "216")
        #expect(probe.timecodeString == "11:53:13:00")
        #expect(FragmentedMOVTiming.verifies(at: clip, frameRate: .fps24, frameCount: 480, initialFrameCount: 216))
        #expect(!FragmentedMOVTiming.verifies(at: clip, frameRate: .fps23_976, frameCount: 480, initialFrameCount: 216))
        #expect(!FragmentedMOVTiming.verifies(at: clip, frameRate: .fps24, frameCount: 481, initialFrameCount: 216))
        #expect(!FragmentedMOVTiming.verifies(at: clip, frameRate: .fps24, frameCount: 479, initialFrameCount: 216))
        #expect(!FragmentedMOVTiming.verifies(at: clip, frameRate: .fps24, frameCount: 480, initialFrameCount: 215))

        let file = try MOVAtomFile(clip)
        var offset: UInt64 = 0
        var fragment: MOVFileAtom?
        while offset < file.size && fragment == nil {
            let atom = try file.nextAtom(at: &offset)
            if atom.type == "moof" { fragment = atom }
        }
        let firstFragment = try #require(fragment)
        let buffer = try file.payload(firstFragment)
        let children = try buffer.children()
        let fragmentHeader = try #require(children.first { $0.type == "mfhd" })
        let sequenceNumber = Int(firstFragment.payload.lowerBound) + fragmentHeader.payload.lowerBound + 4
        let raw = try Data(contentsOf: clip)
        var badSequence = raw
        badSequence[sequenceNumber + 3] = 2
        let broken = directory.appendingPathComponent("broken.mov")
        try badSequence.write(to: broken)
        #expect(!FragmentedMOVTiming.verifies(at: broken, frameRate: .fps24, frameCount: 480, initialFrameCount: 216))

        let trackFragment = try #require(children.first { $0.type == "traf" })
        let trackBoxes = try buffer.children(trackFragment.payload)
        let decodeTime = try #require(trackBoxes.first { $0.type == "tfdt" })
        var badTiming = raw
        badTiming[Int(firstFragment.payload.lowerBound) + decodeTime.payload.upperBound - 1] ^= 1
        try badTiming.write(to: broken)
        #expect(!FragmentedMOVTiming.verifies(at: broken, frameRate: .fps24, frameCount: 480, initialFrameCount: 216))

        let trailingMedia = directory.appendingPathComponent("trailing.mov")
        try (raw + Data([0, 0, 0, 12, 0x6d, 0x64, 0x61, 0x74, 1, 2, 3, 4])).write(to: trailingMedia)
        #expect(FragmentedMOVTiming.verifies(at: trailingMedia, frameRate: .fps24, frameCount: 480, initialFrameCount: 216))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_FRAGMENTED_MOV"] != nil))
    func verifiesTheCameraRecoveryFixtureWithSparseReads() throws {
        let path = try #require(ProcessInfo.processInfo.environment["SAM_TEST_FRAGMENTED_MOV"])
        #expect(FragmentedMOVTiming.verifies(at: URL(fileURLWithPath: path), frameRate: .fps24,
                                              frameCount: 201_744, initialFrameCount: 216))
    }
}
#endif

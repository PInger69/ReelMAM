#if os(macOS)
import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMMedia

@Suite struct MOVTailEditTimingTests {
    @Test func provesOnlyTheExactZeroOriginTailEdit() throws {
        let tools = try #require(FFmpegTools.locate())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clip = directory.appendingPathComponent("tail-edit.mov")
        let input = ["-v", "error", "-f", "lavfi", "-i", "color=c=yellow:s=64x32:r=24"]
        let output = ["-t", "2", "-c:v", "prores_ks", "-threads", "1", "-use_editlist", "1", "-movie_timescale", "600"]
        try tools.run(tools.ffmpeg, input + output + [clip.path])
        func verifies(_ file: URL) -> Bool {
            MOVTailEditTiming.verifies(at: file, frameRate: .fps24, frameCount: 47, storedFrameCount: 48)
        }
        #expect(!verifies(clip))

        func shortenEdit(_ url: URL) throws -> (data: Data, fields: Int) {
            let file = try MOVAtomFile(url)
            var offset: UInt64 = 0
            while offset < file.size {
                let atom = try file.nextAtom(at: &offset)
                guard atom.type == "moov" else { continue }
                let buffer = try file.payload(atom)
                let atoms = try buffer.children()
                let track = try #require(atoms.first { $0.type == "trak" })
                let edits = try buffer.children(track.payload).only("edts")
                let edit = try buffer.children(edits.payload).only("elst")
                let start = Int(atom.payload.lowerBound) + edit.payload.lowerBound
                var data = try Data(contentsOf: url)
                data.replaceSubrange((start + 8)..<(start + 12), with: [0x00, 0x00, 0x04, 0x97]) // 47 frames at 600 Hz
                return (data, start)
            }
            throw MOVTimingError.invalid
        }
        let edited = try shortenEdit(clip)
        try edited.data.write(to: clip)
        let probe = try tools.probe(path: clip.path)
        #expect(probe.videoStream?.nb_frames == "48")
        #expect(verifies(clip))
        #expect(!MOVTailEditTiming.verifies(at: clip, frameRate: .fps23_976, frameCount: 47, storedFrameCount: 48))
        #expect(!MOVTailEditTiming.verifies(at: clip, frameRate: .fps24, frameCount: 46, storedFrameCount: 48))

        for (editByte, value) in [(7, UInt8(2)), (15, 1), (17, 2)] { // second edit, shifted start, non-unit rate
            var broken = edited.data
            broken[edited.fields + editByte] = value
            try broken.write(to: clip)
            #expect(!verifies(clip))
        }

        let twoTracks = directory.appendingPathComponent("two-pictures.mov")
        try tools.run(tools.ffmpeg, input + ["-map", "0:v", "-map", "0:v"] + output + [twoTracks.path])
        try shortenEdit(twoTracks).data.write(to: twoTracks)
        #expect(!verifies(twoTracks))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_TAIL_EDIT_MOV"] != nil))
    func verifiesTheCameraTailEditFixture() throws {
        let path = try #require(ProcessInfo.processInfo.environment["SAM_TEST_TAIL_EDIT_MOV"])
        #expect(MOVTailEditTiming.verifies(at: URL(fileURLWithPath: path), frameRate: .fps24,
                                           frameCount: 16_053, storedFrameCount: 16_054))
    }
}
#endif

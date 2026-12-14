#if os(macOS)
import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMMedia

@Suite struct MOVPresentationHoldsTests {
    @Test func heldPreviewGuardRejectsChangedAudioTimingOrDecodedSamples() throws {
        let tools = try #require(FFmpegTools.locate())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mov")
        let copy = directory.appendingPathComponent("same-audio.mov")
        let changed = directory.appendingPathComponent("different-audio.mov")
        let delayed = directory.appendingPathComponent("delayed-audio.mov")
        func tone(_ frequency: Int, to url: URL) throws {
            try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-f","lavfi","-i",
                "sine=frequency=\(frequency):sample_rate=48000:duration=1","-c:a","aac","-ac","2",url.path])
        }
        try tone(440, to: source)
        try tone(660, to: changed)
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-i",source.path,"-c","copy",copy.path])
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-itsoffset","0.316667","-i",source.path,
            "-c","copy","-avoid_negative_ts","disabled",delayed.path])
        #expect(try ResolvePreviewEncoder.audioPresentationMatches(original: source, output: copy, tools: tools))
        #expect(try !ResolvePreviewEncoder.audioPresentationMatches(original: source, output: changed, tools: tools))
        #expect(try !ResolvePreviewEncoder.audioPresentationMatches(original: source, output: delayed, tools: tools))
    }

    @Test func verifiesWholeFrameHoldsOnlyInAnIntactIndexedPicture() throws {
        let tools = try #require(FFmpegTools.locate())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("four-samples.mov")
        let held = directory.appendingPathComponent("seven-frames.mov")
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-f","lavfi","-i","testsrc2=size=96x64:rate=24",
            "-frames:v","4","-c:v","prores_ks","-threads","1","-video_track_timescale","480",source.path])
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-i",source.path,"-c","copy",
            "-bsf:v",#"setts=pts=(N+2*gte(N\,2))*20:dts=(N+2*gte(N\,2))*20:duration=(1+2*eq(N\,1)+eq(N\,3))*20"#,
            "-use_editlist","1","-movie_timescale","480","-video_track_timescale","480",held.path])

        func verifies(_ url: URL, rate: FrameRate = .fps24, frames: Int = 7, samples: Int = 4) -> Bool {
            MOVPresentationHolds.verifies(at: url, frameRate: rate, frameCount: frames, storedFrameCount: samples)
        }
        #expect(try tools.probe(path: held.path).videoStream?.nb_frames == "4")
        #expect(verifies(held))
        #expect(!verifies(source))
        #expect(!verifies(held, rate: .fps23_976))
        #expect(!verifies(held, frames: 8))
        #expect(!verifies(held, samples: 3))

        let file = try MOVAtomFile(held)
        var offset: UInt64 = 0
        var movie: MOVFileAtom?
        while offset < file.size {
            let atom = try file.nextAtom(at: &offset)
            if atom.type == "moov" { movie = atom }
        }
        let moov = try #require(movie)
        let buffer = try file.payload(moov)
        let (track, media) = try buffer.pictureTrack(in: buffer.children())
        let info = try buffer.children(media.only("minf").payload)
        let sampleTable = try buffer.children(info.only("stbl").payload)
        let timeTable = try sampleTable.only("stts")
        let chunkOffsets = try sampleTable.only("stco")
        let edit = try buffer.children(track.only("edts").payload).only("elst")
        let actual = try Data(contentsOf: held)
        let broken = directory.appendingPathComponent("broken.mov")
        let base = Int(moov.payload.lowerBound)
        let badDuration = base + timeTable.payload.lowerBound + 12
        let badChunk = base + chunkOffsets.payload.lowerBound + 8
        let badOrigin = base + edit.payload.lowerBound + 12
        let corruptions: [(Int,[UInt8])] = [(badDuration,[0,0,0,21]), (badChunk,[0,0,0,0]), (badOrigin,[0,0,0,1])]
        for (index, bytes) in corruptions {
            var changed = actual
            changed.replaceSubrange(index..<(index + 4), with: bytes)
            try changed.write(to: broken)
            #expect(!verifies(broken))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_MOV_HOLDS_FILE"] != nil))
    func verifiesReadOnlyCameraFixture() throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["SAM_TEST_MOV_HOLDS_FILE"])
        let frames = try #require(environment["SAM_TEST_MOV_HOLDS_FRAMES"].flatMap(Int.init))
        let samples = try #require(environment["SAM_TEST_MOV_HOLDS_SAMPLES"].flatMap(Int.init))
        #expect(MOVPresentationHolds.verifies(at: URL(fileURLWithPath: path), frameRate: .fps24, frameCount: frames, storedFrameCount: samples))
    }
}
#endif

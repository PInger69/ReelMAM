#if os(macOS)
import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMMedia

@Suite struct MOVAudioPresentationEditsTests {
    @Test func restoresTheExactEmptyEditAndAACPrimingDuringPackaging() throws {
        let tools = try #require(FFmpegTools.locate())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = directory.appendingPathComponent("raw.mov")
        let source = directory.appendingPathComponent("camera.mov")
        let normal = directory.appendingPathComponent("normal-remux.mov")
        let repaired = directory.appendingPathComponent("preserved-audio.mov")
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-f","lavfi","-i","testsrc2=size=96x64:rate=24:duration=5.75",
            "-f","lavfi","-i","sine=frequency=672:sample_rate=48000:duration=5.44","-map","0:v:0","-map","1:a:0",
            "-c:v","libx265","-x265-params","bframes=0:pools=1:log-level=error","-tag:v","hvc1","-c:a","aac","-ac","2",
            "-movie_timescale","480","-video_track_timescale","480","-moov_size","65536",raw.path])
        let cameraBytes = try cameraFixture(from: raw)
        try cameraBytes.write(to: source)
        var asset = Asset(sourcePath: source.path, frameRate: .fps24, durationFrames: 138, audioChannels: 2)
        asset.fingerprint = "held-aac-with-camera-edits"
        let revision = try #require(asset.editorSourceRevision)
        let color = ResolvePreviewEncoder.editorialColorProfile

        try ResolvePreviewEncoder.packageEditorialPicture(raw, original: source, output: normal, asset: asset,
                                                           revision: revision, colorProfile: color, tools: tools)
        #expect(try !ResolvePreviewEncoder.audioPresentationMatches(original: source, output: normal, tools: tools))
        try ResolvePreviewEncoder.packageEditorialPicture(raw, original: source, output: repaired, asset: asset,
                                                           revision: revision, colorProfile: color, tools: tools,
                                                           preserveHeldAudio: true)
        #expect(try ResolvePreviewEncoder.audioPresentationMatches(original: source, output: repaired, tools: tools))
        #expect(try Data(contentsOf: source) == cameraBytes)
        let probe = try tools.probe(path: repaired.path)
        #expect(probe.videoStream?.nb_frames == "138")
        #expect(probe.videoStream?.r_frame_rate == "24/1")
        #expect(probe.timecodeString == "00:00:00:00")
        #expect(probe.embeddedAssetID == asset.id && probe.embeddedSourceRevision == revision)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_EMPTY_AAC_MOV"] != nil))
    func checksTheReadOnlyCameraAudioAgainstASyntheticPicture() throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["SAM_TEST_EMPTY_AAC_MOV"])
        let tools = try #require(environment["SAM_TEST_EMPTY_AAC_TOOLS"].map {
            FFmpegTools(ffmpeg: $0 + "/ffmpeg", ffprobe: $0 + "/ffprobe")
        } ?? FFmpegTools.locate())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: path)
        let picture = root.appendingPathComponent("synthetic-picture.mov")
        let output = root.appendingPathComponent("staged-only.mov")
        var asset = try #require(tools.probe(path: path).asset(path: path))
        asset.durationFrames = 138
        asset.fingerprint = "read-only-camera-audio-check"
        let revision = try #require(asset.editorSourceRevision)
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-f","lavfi","-i","color=size=96x64:rate=24",
            "-frames:v","138","-c:v","libx265","-x265-params","bframes=0:pools=1:log-level=error","-tag:v","hvc1",picture.path])
        try ResolvePreviewEncoder.packageEditorialPicture(picture, original: source, output: output, asset: asset,
            revision: revision, colorProfile: ResolvePreviewEncoder.editorialColorProfile, tools: tools, preserveHeldAudio: true)
        #expect(try ResolvePreviewEncoder.audioPresentationMatches(original: source, output: output, tools: tools))
        let packaged = try tools.probe(path: output.path)
        #expect(packaged.videoStream?.nb_frames == "138")
        #expect(packaged.timecodeString == asset.startTimecode.description)
    }

    private func cameraFixture(from url: URL) throws -> Data {
        let file = try MOVAtomFile(url)
        var offset: UInt64 = 0
        var atoms = [MOVFileAtom]()
        while offset < file.size { atoms.append(try file.nextAtom(at: &offset)) }
        let movieIndex = try #require(atoms.firstIndex { $0.type == "moov" })
        let moov = atoms[movieIndex], free = atoms[movieIndex + 1]
        #expect(free.type == "free")
        let buffer = try file.payload(moov)
        let sound = try #require(buffer.children().filter { $0.type == "trak" }.last)
        let track = try buffer.children(sound.payload)
        let header = try track.only("tkhd")
        let edits = try track.only("edts")
        let edit = try buffer.children(edits.payload).only("elst")
        let origin = Int(moov.payload.lowerBound)
        var bytes = try Data(contentsOf: url)
        func write(_ value: UInt32, at start: Int) {
            bytes.replaceSubrange(start..<(start + 4), with: bigEndian(value))
        }
        let growth = 12
        write(UInt32(moov.payload.count + 8 + growth), at: Int(moov.start))
        for atom in [sound, edits] {
            write(UInt32(atom.payload.count + 8 + growth), at: origin + atom.payload.lowerBound - 8)
        }
        write(2742, at: origin + header.payload.lowerBound + 20)
        let editBytes = Data(bigEndian(40)) + Data("elst".utf8) +
            Data([0, 2, 152, UInt32.max, 0x00010000, 2590, 960, 0x00010000].flatMap(bigEndian))
        let freeSize = free.payload.count + 8 - growth
        let freeBytes = Data(bigEndian(UInt32(freeSize))) + Data("free".utf8) + Data(count: freeSize - 8)
        bytes.replaceSubrange(Int(free.start)..<Int(free.payload.upperBound), with: freeBytes)
        bytes.replaceSubrange((origin + edit.payload.lowerBound - 8)..<(origin + edit.payload.upperBound), with: editBytes)
        return bytes
    }

    private func bigEndian(_ n: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16),
         UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)]
    }
}
#endif

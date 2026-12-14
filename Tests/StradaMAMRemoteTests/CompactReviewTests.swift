#if os(macOS)
import Foundation
import Testing
import StradaMAMCore
import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct CompactReviewTests {
    @Test func compactReviewDownscalesPreservesDurationAndReusesItsOwnRevision() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let tools=try #require(FFmpegTools.locate()),source=root.appendingPathComponent("editorial.mov")
        let process=Process();process.executableURL=URL(fileURLWithPath:tools.ffmpeg)
        process.arguments=["-v","error","-f","lavfi","-i","testsrc2=size=1920x1080:rate=24:duration=3","-f","lavfi","-i","sine=frequency=440:duration=3","-c:v","prores_ks","-profile:v","0","-c:a","pcm_s16le","-shortest",source.path]
        try process.run();process.waitUntilExit();try #require(process.terminationStatus == 0)
        let original=try Data(contentsOf:source),cache=BrowserPlayback(directory:root.appendingPathComponent("Reviews"))
        func prepared(_ key:String) async throws -> (FileHandle,UInt64) {
            for _ in 0..<500 {
                switch try cache.file(key:key,input:FileHandle(forReadingFrom:source),prepare:true,profile:.compactV1) {
                case .ready(let file,let bytes): return(file,bytes)
                case .preparing:try await Task.sleep(for:.milliseconds(30))
                case .failed(let error):Issue.record(Comment(rawValue:error));throw CocoaError(.fileReadUnknown)
                }
            }
            throw CocoaError(.fileReadUnknown)
        }
        let (handle,bytes)=try await prepared("source-v1")
        #expect(bytes < UInt64(original.count/2))
        let copy=root.appendingPathComponent("compact.mp4");try handle.readToEnd()?.write(to:copy)
        let probe=try tools.probe(path:copy.path)
        #expect(probe.videoStream?.codec_name == "h264")
        #expect(probe.videoStream?.width == 1280 && probe.videoStream?.height == 720)
        #expect(abs((Double(probe.format.duration ?? "") ?? 0)-3)<0.1)
        #expect(try Data(contentsOf:source) == original)
        if case .ready = try cache.file(key:"source-v1",input:FileHandle(forReadingFrom:source),prepare:false,profile:.standard) {
            Issue.record("Compact copies must not alias standard browser previews")
        }
        if case .ready = try cache.file(key:"source-v2",input:FileHandle(forReadingFrom:source),prepare:false,profile:.compactV1) {
            Issue.record("Changed source revisions must not reuse an older copy")
        }
        let (_,again)=try await prepared("source-v1");#expect(again == bytes)
    }
}
#endif

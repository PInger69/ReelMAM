#if os(macOS)
import Darwin
import Foundation
import StradaMAMMedia

/// Extracts audio from media that AVFoundation can't open, such as some camera MXFs.
/// Reads the original descriptor and leaves all temporary files on the host.
enum LocalSpeechAudioFallback {
    static func withMediaURL<T>(for source: URL, _ receive: (URL) async throws -> T) async throws -> T {
        guard let tools = FFmpegTools.locate() else { throw AnalysisError.audioExportFailed }
        try Task.checkCancellation()
        let path = source.standardizedFileURL.path
        let physicalPath = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = open(physicalPath, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw AnalysisError.audioExportFailed }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_size > 0 else {
            throw AnalysisError.audioExportFailed
        }
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath()
        let scratch = temp.appendingPathComponent("sam-speech-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let media = scratch.appendingPathComponent("Audio.mov")
        let available = (try fm.attributesOfFileSystem(forPath: temp.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        let limit = min(available - 512 * 1024 * 1024, 4 * Int64(1024 * 1024 * 1024))
        guard limit > 8 * 1024 * 1024 else { throw AnalysisError.audioExportFailed }
        do {
            try await tools.runOffPool(tools.ffmpeg, ["-nostdin","-v","error","-xerror","-n",
                "-protocol_whitelist","fd",
                "-format_whitelist","mov,mxf,matroska,webm,avi,mpeg,mpegts,dv,asf,flv,ogg,wav,mp3,aac,flac,aiff,caf",
                "-threads","1","-fd","0","-copyts","-start_at_zero","-i","fd:", "-map","0:a","-vn","-sn","-dn",
                "-map_metadata","-1","-map_chapters","-1","-ar","16000","-c:a","pcm_s16le",
                "-use_editlist","1","-fs",String(limit),"-f","mov",media.path], standardInput: input, qos: .utility)
        } catch {
            throw AnalysisError.audioExportFailed
        }
        let bytes = try media.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, Int64(bytes) < limit - 1_048_576 else { throw AnalysisError.audioExportFailed }
        try Task.checkCancellation()
        return try await receive(media)
    }
}
#endif

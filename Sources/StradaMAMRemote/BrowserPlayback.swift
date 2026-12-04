#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import StradaMAMCore
import StradaMAMMedia

/// Shared by both listeners. Only the review player sees these expendable files.
final class BrowserPlayback: @unchecked Sendable {
    enum Profile: String { case standard; case compactV1 = "compact-v1" }
    enum State { case ready(FileHandle, UInt64), preparing, failed(String) }
    private let directory: URL
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var pending = Set<String>()
    private var failures = [String: Date]()
    private let fm = FileManager.default

    init(directory: URL) {
        self.directory = directory
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
    }

    func file(key: String, input: FileHandle, prepare: Bool, profile: Profile = .standard) throws -> State {
        let name = SHA256.hash(data: Data((profile.rawValue + "|" + key).utf8)).map { String(format: "%02x", $0) }.joined()
        let result = directory.appendingPathComponent(name + ".mp4")
        return try lock.withLock {
            if let handle = try? FileHandle(forReadingFrom: result) {
                var info = stat()
                if fstat(handle.fileDescriptor, &info) == 0, info.st_size > 0 {
                    // Update LRU on preparation, rather than on every byte-range request.
                    if prepare { try? fm.setAttributes([.modificationDate:Date()], ofItemAtPath: result.path) }
                    return .ready(handle, UInt64(info.st_size))
                }
            }
            failures = failures.filter { $0.value > Date() }
            if failures[name] != nil { return .failed("The host could not decode this media into a browser preview. Check the source and available disk space, or register a supported proxy.") }
            if pending.contains(name) { return .preparing }
            guard prepare else { return .failed("Prepare playback again.") }
            guard pending.count < 8 else { return .preparing }
            guard let tools = FFmpegTools.locate() else { return .failed("Install FFmpeg on the S.A.M. host to prepare browser playback.") }
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            pending.insert(name)
            queue.addOperation { [self] in
                let success = encode(input, to: result, tools: tools, profile: profile)
                lock.withLock {
                    pending.remove(name)
                    if !success { failures[name] = Date().addingTimeInterval(60) }
                }
            }
            return .preparing
        }
    }

    private func encode(_ input: FileHandle, to output: URL, tools: FFmpegTools, profile: Profile) -> Bool {
        let partial = directory.appendingPathComponent(UUID().uuidString + ".partial")
        defer { try? fm.removeItem(at: partial) }
        do {
            // The same read-only descriptor that passed the delivery checks becomes FFmpeg's seekable input.
            // Restrict demuxers/protocols to self-contained media. External track references cannot be followed.
            var before = stat(), after = stat()
            guard fstat(input.fileDescriptor, &before) == 0 else { return false }
            let job = Process()
            job.executableURL = URL(fileURLWithPath: tools.ffmpeg)
            job.standardInput = input
            job.standardOutput = FileHandle.nullDevice
            job.standardError = FileHandle.nullDevice
            let videoQuality = profile == .compactV1
                ? ["-crf","26","-maxrate","1500k","-bufsize","3000k"] : ["-crf","22"]
            job.arguments = ["-nostdin","-v","error","-xerror","-n","-protocol_whitelist","fd",
                             "-format_whitelist","mov,mxf,matroska,webm,avi,mpeg,mpegts,dnxhd,dv,asf,flv,ogg,h264,hevc,mpegvideo,yuv4mpegpipe",
                             "-fd","0","-i","fd:","-map","0:V:0","-map","0:a:0?","-sn","-dn",
                             "-vf","scale=w='min(1280,iw)':h='min(720,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2:reset_sar=1",
                             "-c:v","libx264","-preset","veryfast"] + videoQuality + ["-pix_fmt","yuv420p","-fps_mode","passthrough",
                             "-c:a","aac","-ac","2","-b:a",profile == .compactV1 ? "96k" : "160k","-map_metadata","-1","-map_chapters","-1",
                             "-movflags","+faststart","-f","mp4",partial.path]
            try job.run()
            job.waitUntilExit()
            guard job.terminationStatus == 0, fstat(input.fileDescriptor, &after) == 0,
                  before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  try tools.probe(path: partial.path).videoStream?.codec_name == "h264" else { return false }
            if !fm.fileExists(atPath: output.path) { try fm.moveItem(at: partial, to: output) }
            prune(keeping: output)
            return true
        } catch { return false }
    }

    private func prune(keeping output: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var complete: [(URL, Date, Int)] = []
        for file in files {
            guard let info = try? file.resourceValues(forKeys: keys) else { continue }
            let date = info.contentModificationDate ?? .distantPast
            if file.pathExtension == "mp4" { complete.append((file, date, info.fileSize ?? 0)) }
            if file.pathExtension == "partial", date < Date().addingTimeInterval(-86400) { try? fm.removeItem(at: file) }
        }
        var bytes = complete.reduce(0) { $0 + $1.2 }
        for (file, _, size) in complete.sorted(by: { $0.1 < $1.1 }) where bytes > 8 * 1024 * 1024 * 1024 && file != output {
            if (try? fm.removeItem(at: file)) != nil { bytes -= size }
        }
    }
}
#endif

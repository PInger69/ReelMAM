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
    /// Preparing ahead has its own queue, so it never makes someone who is waiting to watch wait longer.
    private let aheadQueue = OperationQueue()
    /// Clips that could not be made ahead are left until the host restarts or someone asks for them.
    private var failedAhead = Set<String>()
    private let fm = FileManager.default
    /// Compact reviews are kept apart and far longer: they are made for the whole library.
    private let compactDirectory: URL
    static let compactLimit = 200 * 1024 * 1024 * 1024
    private static let standardLimit = 8 * 1024 * 1024 * 1024
    /// Preparing ahead stops while the host's disk has less than this free.
    private static let freeSpaceFloor: Int64 = 50 * 1024 * 1024 * 1024

    init(directory: URL) {
        self.directory = directory
        compactDirectory = directory.appendingPathComponent("Compact")
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        aheadQueue.maxConcurrentOperationCount = 1
        aheadQueue.qualityOfService = .background
    }

    func isPending(key: String) -> Bool {
        let name = output(key: key, profile: .compactV1).name
        return lock.withLock { pending.contains(name) }
    }

    func finishedAhead(key: String) -> Bool { fm.fileExists(atPath: output(key: key, profile: .compactV1).file.path) }

    private func output(key: String, profile: Profile) -> (name: String, file: URL) {
        // The compact settings are part of the name, so copies made at another data rate are made again.
        let kind = profile == .compactV1 ? "compact-v1/600k" : profile.rawValue
        let name = SHA256.hash(data: Data((kind + "|" + key).utf8)).map { String(format: "%02x", $0) }.joined()
        return (name, (profile == .compactV1 ? compactDirectory : directory).appendingPathComponent(name + ".mp4"))
    }

    /// Whether a compact review still has to be made ahead of anyone asking, and there is room for it.
    func wantsAhead(key: String, limit: Int = BrowserPlayback.compactLimit, floor: Int64? = nil) -> Bool {
        let (name, result) = output(key: key, profile: .compactV1)
        guard !fm.fileExists(atPath: result.path) else { return false }
        guard lock.withLock({ !pending.contains(name) && !failedAhead.contains(name) }) else { return false }
        // Stopping short of the limit keeps new copies from pushing out the ones just made.
        let used = (try? fm.contentsOfDirectory(at: compactDirectory, includingPropertiesForKeys: [.fileSizeKey]))?
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } ?? 0
        // Space that is free now; what the system might purge does not count.
        let volume = try? directory.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey])
        let free = Int64(volume?.volumeAvailableCapacity ?? 0)
        return used < limit / 10 * 9 && free > (floor ?? Self.freeSpaceFloor)
    }

    /// Nothing is encoding or waiting to.
    var isIdle: Bool { lock.withLock { pending.isEmpty } }

    /// With `master`, the copy carries that recording instead of the clip's own sound. `pictureKey` names the
    /// ordinary copy, whose picture is reused as it is when it has already been made.
    func file(key: String, input: FileHandle, prepare: Bool, profile: Profile = .standard, ahead: Bool = false,
              master: MasterAudio.Track? = nil, pictureKey: String? = nil) throws -> State {
        let (name, result) = output(key: key, profile: profile)
        return try lock.withLock {
            // A recording that could not be timed is tried again a day later, when more cameras may have proxies.
            let untimed = Self.untimedMark(result)
            if prepare, master != nil, !pending.contains(name),
               let marked = (try? fm.attributesOfItem(atPath: untimed.path))?[.modificationDate] as? Date, marked < Date().addingTimeInterval(-86_400) {
                try? fm.removeItem(at: result)
                try? fm.removeItem(at: untimed)
            }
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
            try fm.createDirectory(at: result.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            pending.insert(name)
            (ahead ? aheadQueue : queue).addOperation { [self] in
                let picture = pictureKey.map { self.output(key: $0, profile: profile).file }
                let success = encode(input, to: result, tools: tools, profile: profile, master: master, picture: picture, ahead: ahead)
                lock.withLock {
                    pending.remove(name)
                    if success { failedAhead.remove(name) }
                    else {
                        failures[name] = Date().addingTimeInterval(60)
                        if ahead { failedAhead.insert(name) }
                    }
                }
            }
            return .preparing
        }
    }

    private func encode(_ input: FileHandle, to output: URL, tools: FFmpegTools, profile: Profile,
                        master: MasterAudio.Track?, picture: URL?, ahead: Bool) -> Bool {
        let partial = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".partial")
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
                // A review copy, not an editing one: about 0.28 GB an hour, a key frame every two seconds.
                ? ["-crf","30","-maxrate","600k","-bufsize","1200k","-force_key_frames","expr:gte(t,n_forced*2)"] : ["-crf","22"]
            let made = master == nil ? nil : picture.flatMap { try? FileHandle(forReadingFrom: $0) }
            if let made { job.standardInput = made }
            let sync = master.flatMap { MasterAudio.sync($0, tools: tools) }
            // Nobody asked for this one yet, so it can wait until it can be put in sync.
            if master != nil, sync == nil, ahead { return false }
            let mix = master.map { MasterAudio.mix($0, sync: sync ?? .init()) }
            var arguments = ["-nostdin","-v","error","-xerror","-n","-protocol_whitelist","fd",
                             "-format_whitelist","mov,mxf,matroska,webm,avi,mpeg,mpegts,dnxhd,dv,asf,flv,ogg,h264,hevc,mpegvideo,yuv4mpegpipe",
                             "-fd","0","-i","fd:"]
            if let mix { arguments += mix.input + ["-filter_complex",mix.filter,"-map","0:V:0","-map","[master]"] }
            else { arguments += ["-map","0:V:0","-map","0:a:0?"] }
            arguments += ["-sn","-dn"]
            if made != nil { arguments += ["-c:v","copy"] }
            else {
                arguments += ["-vf","scale=w='min(1280,iw)':h='min(720,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2:reset_sar=1",
                             "-c:v","libx264","-preset","veryfast"] + videoQuality + ["-pix_fmt","yuv420p","-fps_mode","passthrough"]
            }
            arguments += ["-c:a","aac","-ac","2","-b:a",profile == .compactV1 ? "64k" : "160k","-map_metadata","-1","-map_chapters","-1",
                             "-movflags","+faststart","-f","mp4",partial.path]
            job.arguments = arguments
            try job.run()
            job.waitUntilExit()
            guard job.terminationStatus == 0, fstat(input.fileDescriptor, &after) == 0,
                  before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  try tools.probe(path: partial.path).videoStream?.codec_name == "h264" else { return false }
            if !fm.fileExists(atPath: output.path) { try fm.moveItem(at: partial, to: output) }
            if master != nil, sync == nil { fm.createFile(atPath: Self.untimedMark(output).path, contents: nil) }
            prune(keeping: output, limit: profile == .compactV1 ? Self.compactLimit : Self.standardLimit)
            return true
        } catch { return false }
    }

    private static func untimedMark(_ file: URL) -> URL { file.appendingPathExtension("untimed") }

    private func prune(keeping output: URL, limit: Int) {
        let directory = output.deletingLastPathComponent()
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
        for (file, _, size) in complete.sorted(by: { $0.1 < $1.1 }) where bytes > limit && file != output {
            if (try? fm.removeItem(at: file)) != nil { bytes -= size; try? fm.removeItem(at: Self.untimedMark(file)) }
        }
    }
}
#endif

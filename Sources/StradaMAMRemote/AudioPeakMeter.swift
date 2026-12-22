#if os(macOS)
import Darwin
import Foundation
import StradaMAMCore
import StradaMAMMedia

/// Short segments let scrubbing and playback meter only the part of the soundtrack being reviewed.
final class AudioPeakMeter: @unchecked Sendable {
    static let shared = AudioPeakMeter()
    static let secondsPerSegment = 4.0
    private static let sampleRate = 48_000
    private static let samplesPerWindow = 2_400
    private static let maxInputChannels = 16
    private static let maxMeterChannels = 8

    struct Segment: Codable, Sendable {
        let startSeconds: Double
        let intervalSeconds: Double
        let channels: Int
        let peaks: [[Float]]
    }

    enum State {
        case ready(Segment), preparing, unavailable
    }

    /// The identity of the already authorized descriptor. Keeping this in the cache key
    /// prevents replacing the underlying media from reusing its old levels.
    struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds, modifiedNanos: Int

        init?(_ file: FileHandle) {
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
        }
    }

    private struct Key: Hashable {
        let file: FileIdentity
        let start: Double
    }

    private struct Cached {
        var usedAt: Date
        let segment: Segment?
    }

    private let work = OperationQueue()
    private let lock = NSLock()
    private var pending = Set<Key>()
    private var cache: [Key: Cached] = [:]

    init() {
        work.maxConcurrentOperationCount = 3
        work.qualityOfService = .utility
    }

    func segment(input: FileHandle, startSeconds: Double) -> State {
        guard let identity = FileIdentity(input) else { return .unavailable }
        let key = Key(file: identity, start: startSeconds)
        return lock.withLock {
            let now = Date()
            if let prior = cache[key], now.timeIntervalSince(prior.usedAt) < (prior.segment == nil ? 30 : 300) {
                if let segment = prior.segment {
                    cache[key]?.usedAt = now
                    return .ready(segment)
                }
                return .unavailable
            }
            if pending.contains(key) { return .preparing }
            guard pending.count < 6 else { return .preparing }
            pending.insert(key)
            work.addOperation { [self] in
                let result = try? HostQuiesce.during { try Self.read(input, key: key) }
                lock.withLock {
                    pending.remove(key)
                    cache[key] = Cached(usedAt: Date(), segment: result)
                    if cache.count > 160, let oldest = cache.min(by: { $0.value.usedAt < $1.value.usedAt })?.key {
                        cache.removeValue(forKey: oldest)
                    }
                }
            }
            return .preparing
        }
    }

    private static func read(_ input: FileHandle, key: Key) throws -> Segment? {
        guard let tools = FFmpegTools.locate() else { return nil }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sam-meter-XXXXXX").path
        var temporary = Array(path.utf8CString)
        let fd = mkstemp(&temporary)
        guard fd >= 0 else { return nil }
        // This file is reachable only through the descriptor until the short PCM request finishes.
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard unlink(&temporary) == 0 else { return nil }
        let maximum = Int(secondsPerSegment) * sampleRate * maxInputChannels * MemoryLayout<Float>.size + 65_536

        let decoder = Process()
        decoder.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        decoder.standardInput = input
        decoder.standardOutput = output
        decoder.standardError = FileHandle.nullDevice
        decoder.arguments = [
            "-nostdin", "-v", "error", "-xerror",
            "-protocol_whitelist", "fd",
            "-format_whitelist", "mov,mxf,matroska,webm,avi,mpeg,mpegts,dv,asf,flv,ogg,wav,mp3,aac,flac,aiff",
            "-fd", "0", "-ss", String(key.start), "-i", "fd:",
            "-map", "0:a:0", "-vn", "-sn", "-dn", "-t", String(secondsPerSegment),
            "-af", "aresample=48000:async=1:first_pts=0",
            "-c:a", "pcm_f32le", "-map_metadata", "-1", "-map_chapters", "-1",
            "-fs", String(maximum), "-f", "wav", "pipe:1",
        ]
        try decoder.run()
        let timeout = DispatchWorkItem {
            if decoder.isRunning { decoder.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8, execute: timeout)
        decoder.waitUntilExit()
        timeout.cancel()

        guard decoder.terminationStatus == 0, FileIdentity(input) == key.file else { return nil }
        try output.seek(toOffset: 0)
        guard let bytes = try output.read(upToCount: maximum + 1), bytes.count <= maximum else { return nil }
        return parsePCM(bytes, startSeconds: key.start)
    }

    static func parsePCM(_ wav: Data, startSeconds: Double) -> Segment? {
        guard wav.count >= 20, wav.prefix(4) == Data("RIFF".utf8), wav[8..<12] == Data("WAVE".utf8) else { return nil }
        var offset = 12
        var channels: Int?
        while offset <= wav.count - 8 {
            let type = wav[offset..<(offset + 4)]
            let size: UInt32 = word(in: wav, at: offset + 4)
            let start = offset + 8
            if type == Data("data".utf8) {
                // Pipe output uses an unknown RIFF data length. Only consume the bytes actually decoded.
                guard let channels else { return nil }
                return levels(in: wav, from: start, byteCount: min(Int(size), wav.count - start),
                              channels: channels, startSeconds: startSeconds)
            }
            guard size <= wav.count - start else { return nil }
            if type == Data("fmt ".utf8) {
                guard size >= 16 else { return nil }
                let encoding: UInt16 = word(in: wav, at: start)
                let floatingPoint = encoding == 3 || (encoding == 0xfffe && size >= 40 &&
                    wav[(start + 24)..<(start + 40)] == Data([3, 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113]))
                let count: UInt16 = word(in: wav, at: start + 2)
                let rate: UInt32 = word(in: wav, at: start + 4)
                let alignment: UInt16 = word(in: wav, at: start + 12)
                let bits: UInt16 = word(in: wav, at: start + 14)
                guard floatingPoint, 1...maxInputChannels ~= Int(count), rate == sampleRate,
                      alignment == count * 4, bits == 32 else { return nil }
                channels = Int(count)
            }
            offset = start + Int(size) + Int(size & 1)
        }
        return nil
    }

    private static func levels(in data: Data, from offset: Int, byteCount: Int,
                               channels: Int, startSeconds: Double) -> Segment? {
        let frameSize = channels * MemoryLayout<Float>.size
        let count = min(byteCount / frameSize, Int(secondsPerSegment) * sampleRate)
        let windowCount = Int(secondsPerSegment) * sampleRate / samplesPerWindow
        let visibleChannels = min(channels, maxMeterChannels)
        var peaks = Array(repeating: Array(repeating: Float.zero, count: visibleChannels), count: windowCount)
        data.withUnsafeBytes { bytes in
            for sample in 0..<count {
                let window = sample / samplesPerWindow
                let index = offset + sample * frameSize
                for channel in 0..<visibleChannels {
                    let bits = bytes.loadUnaligned(fromByteOffset: index + channel * 4, as: UInt32.self)
                    let value = abs(Float(bitPattern: UInt32(littleEndian: bits)))
                    if value.isFinite { peaks[window][channel] = max(peaks[window][channel], min(value, 1)) }
                }
            }
        }
        return Segment(startSeconds: startSeconds, intervalSeconds: Double(samplesPerWindow) / Double(sampleRate),
                       channels: visibleChannels, peaks: peaks)
    }

    private static func word<T: FixedWidthInteger>(in data: Data, at offset: Int) -> T {
        data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

extension RemoteAPI {
    func audioPeaks(id: String, request: HTTPRequest, grant: EditorGrant) throws -> HTTPResponse {
        guard let seconds = Double(request.query["at"] ?? "0"), seconds.isFinite, seconds >= 0 else {
            return .error(400, "Choose a valid clip time")
        }
        guard projectOwner != nil || grant.initials != nil else { return .error(428, "Set initials first") }
        guard let asset = try catalog.asset(id: id), asset.mediaKind != .image, asset.durationSeconds > 0,
              seconds <= asset.durationSeconds else { return .error(404, "Audio unavailable") }
        let mediaRequest = HTTPRequest(method: "GET", path: request.path)
        let source: HTTPResponse
        switch request.query["input"] ?? "proxy" {
        case "proxy":
            guard let proxy = try summaries(for: [asset]).first?.proxy else { return .error(404, "Audio unavailable") }
            source = try serveProxy(id: proxy.id, request: mediaRequest, grant: grant)
        case "original", "daily":
            source = try serveOriginal(id: id, daily: request.query["input"] == "daily", request: mediaRequest)
        case "review-proxy", "review-original", "review-daily":
            guard let mode = request.query["input"] else { return .error(400, "Unknown audio source") }
            source = try browserPlayback(id: id, request: HTTPRequest(method: "GET", path: request.path,
                                                                      query: ["input": String(mode.dropFirst(7))]), grant: grant)
        case let master where master.hasPrefix("master:"):
            source = try browserPlayback(id: id, request: HTTPRequest(method: "GET", path: request.path, query: [
                "input": "proxy", "profile": "compact-v1", "master": String(master.dropFirst(7))]), grant: grant)
        default:
            return .error(400, "Unknown audio source")
        }
        guard source.status == 200 else { return source }
        let input: FileHandle
        switch source.body {
        case let .openedFile(file, offset, _):
            guard offset == 0 else { return .error(404, "Audio unavailable") }
            input = file
        case let .file(path, offset, size):
            guard offset == 0 else { return .error(404, "Audio unavailable") }
            let physicalPath = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
            let fd = open(physicalPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { return .error(404, "Audio unavailable") }
            input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard let identity = AudioPeakMeter.FileIdentity(input), identity.size == size else { return .error(409, "Audio changed") }
        default:
            return .error(404, "Audio unavailable")
        }
        let window = AudioPeakMeter.secondsPerSegment
        let start = floor(min(seconds, asset.durationSeconds.nextDown) / window) * window
        switch AudioPeakMeter.shared.segment(input: input, startSeconds: start) {
        case let .ready(data):
            let remaining = min(window, asset.durationSeconds - start)
            let windows = Int(ceil(remaining / data.intervalSeconds))
            return json(AudioPeakMeter.Segment(startSeconds: data.startSeconds, intervalSeconds: data.intervalSeconds,
                                               channels: data.channels, peaks: Array(data.peaks.prefix(windows))))
        case .preparing:
            return HTTPResponse(status: 202, headers: [("Retry-After", "1"), ("Cache-Control", "private, no-store")])
        case .unavailable:
            return .error(404, "Audio peaks unavailable")
        }
    }
}
#endif

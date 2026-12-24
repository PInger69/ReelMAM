#if os(macOS)
import Accelerate
import CryptoKit
import Darwin
import Foundation
import GRDB
import StradaMAMCore
import StradaMAMMedia

/// Sound recorders run apart from the cameras. A shoot day's folder holds `CAM A`, `CAM B`, `CAM C` and `AUDIO`;
/// a recording belongs to every take of those three cameras that it overlaps by time of day.
/// Nothing here writes to an original or a proxy: the result is only heard in review copies.
enum MasterAudio {
    struct Match: Sendable {
        let audio: Asset
        /// Where the recording begins in the clip by timecode; negative when it was already running.
        let offset: Double
        let covered: Double
    }

    /// Everything needed to lay one recording under one clip.
    struct Track: Sendable {
        struct Reference: Sendable { let path: String; let offset: Double; let duration: Double }
        let path: String
        let duration: Double
        let clip: Reference
        /// Other takes under the same recording. Their sound times it when this camera recorded none.
        let siblings: [Reference]
        /// Changes whenever the recording or a clock correction that day does, so an old mix is never reused.
        let revision: String
    }

    /// How far the recording runs behind the camera clock: `start` seconds at its beginning, growing by `drift` a second.
    struct Sync: Equatable, Sendable {
        var start = 0.0, drift = 0.0
    }

    // MARK: Matching

    /// The shoot-day folder, with its closing slash, of a take from camera A, B or C.
    static func dayFolder(ofCameraClip path: String) -> String? {
        let parts = path.components(separatedBy: "/")
        guard let camera = parts.dropLast().lastIndex(where: { ["CAM A", "CAM B", "CAM C"].contains($0.uppercased()) }), camera > 1
        else { return nil }
        return parts[..<camera].joined(separator: "/") + "/"
    }

    /// The shoot-day folder, with its closing slash, of a recording in that day's `AUDIO` folder.
    static func dayFolder(ofRecording path: String) -> String? {
        let parts = path.components(separatedBy: "/")
        guard let audio = parts.dropLast().lastIndex(where: { $0.uppercased() == "AUDIO" }), audio > 1 else { return nil }
        return parts[..<audio].joined(separator: "/") + "/"
    }

    /// Timecode as seconds of the day, the way a recorder stamps it.
    /// A camera that was not synced with the others carries a correction.
    static func clockSeconds(_ asset: Asset, corrected by: Double = 0) -> Double {
        Double(asset.startTimecodeFrames) / ClockCorrection.framesPerSecond(asset) + by
    }

    /// Timecode at 23.976 or 29.97 without dropped numbers falls behind the clock, by 3.6 seconds an hour. Recorders
    /// differ in how they stamp that, so those takes are left with their own sound and not guessed at.
    private static func keepsClockTime(_ clip: Asset) -> Bool {
        clip.dropFrame || abs(clip.frameRate.fps - Double(clip.frameRate.nominal)) < 0.0001
    }

    /// Only these takes are matched by time of day, so only they gain from a clock correction.
    static func usesClock(_ clip: Asset) -> Bool {
        clip.mediaKind == .video && keepsClockTime(clip) && dayFolder(ofCameraClip: clip.sourcePath) != nil
    }

    /// The shorter way round the clock from one time of day to another, for days that run past midnight.
    static func difference(_ later: Double, _ earlier: Double) -> Double {
        (later - earlier).remainder(dividingBy: 86_400)
    }

    /// The recordings that overlap a clip, the one covering most of it first.
    static func matches(for clip: Asset, in catalog: Catalog) throws -> [Match] {
        guard usesClock(clip), clip.durationSeconds > 0, let day = dayFolder(ofCameraClip: clip.sourcePath) else { return [] }
        let correction = try catalog.clockCorrection(forAsset: clip.id)?.seconds
        guard clip.startTimecodeFrames > 0 || correction != nil else { return [] }
        return matches(for: clip, correction: correction, among: try recordings(ofDay: day, in: catalog))
    }

    /// A day's recordings whose start is known, each with its time of day.
    static func recordings(ofDay day: String, in catalog: Catalog) throws -> [(audio: Asset, clock: Double)] {
        let folder = day + "AUDIO/"
        return try catalog.db.read { db in
            try Asset.fetchAll(db, sql: "SELECT * FROM asset WHERE mediaKind='Audio' AND upper(substr(sourcePath,1,?))=upper(?)",
                               arguments: [folder.unicodeScalars.count, folder])
        }.compactMap { audio in startClock(of: audio).map { (audio, $0) } }
    }

    static func matches(for clip: Asset, correction: Double?, among recordings: [(audio: Asset, clock: Double)]) -> [Match] {
        guard usesClock(clip), clip.durationSeconds > 0, clip.startTimecodeFrames > 0 || correction != nil else { return [] }
        let start = clockSeconds(clip, corrected: correction ?? 0), length = clip.durationSeconds
        return recordings.compactMap { audio, clock -> Match? in
            let offset = difference(clock, start)
            let covered = min(length, offset + audio.durationSeconds) - max(0, offset)
            guard covered >= min(10, length / 2) else { return nil }
            return Match(audio: audio, offset: offset, covered: min(1, covered / length))
        }.sorted {
            let left = ($0.covered * 100).rounded(), right = ($1.covered * 100).rounded()
            return left != right ? left > right : $0.audio.fileName < $1.audio.fileName
        }
    }

    static func track(_ match: Match, clip: Asset, proxyPath: String, catalog: Catalog, roots: [String],
                      forMaking: Bool = true) throws -> Track? {
        guard let file = open(match.audio) else { return nil }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, let day = dayFolder(ofCameraClip: clip.sourcePath) else { return nil }
        let corrections = try catalog.clockCorrections(under: day)
        let audioClock = clockSeconds(clip, corrected: corrections[clip.id] ?? 0) + match.offset
        // Only making a mix needs the other cameras; every request for a part of one passes here too.
        let others = !forMaking ? [] : try catalog.db.read { db in
            try Asset.fetchAll(db, sql: """
                SELECT * FROM asset WHERE mediaKind='Video' AND substr(sourcePath,1,?)=? AND id<>? AND audioChannels>0
                    AND (startTimecodeFrames>0 OR id IN (SELECT assetID FROM clockCorrection)) ORDER BY sourcePath
                """, arguments: [day.unicodeScalars.count, day, clip.id])
        }
        // The other cameras come first: a camera that recorded no sound rarely did so for one take only.
        let camera = cameraFolder(clip.sourcePath, day)
        let siblings = try (others.filter { cameraFolder($0.sourcePath, day) != camera } + others.filter { cameraFolder($0.sourcePath, day) == camera }).compactMap { other -> Track.Reference? in
            guard dayFolder(ofCameraClip: other.sourcePath) == day, keepsClockTime(other) else { return nil }
            let offset = difference(audioClock, clockSeconds(other, corrected: corrections[other.id] ?? 0))
            guard min(other.durationSeconds, offset + match.audio.durationSeconds) - max(0, offset) >= 10,
                  let proxy = try catalog.proxies(forAsset: other.id).sorted(by: RemoteAPI.preferredProxy)
                    .lazy.compactMap({ RemoteAPI.servable($0, in: catalog, roots: roots) }).first else { return nil }
            return .init(path: proxy.path, offset: offset, duration: other.durationSeconds)
        }
        return Track(path: match.audio.sourcePath, duration: match.audio.durationSeconds,
                     clip: .init(path: proxyPath, offset: match.offset, duration: clip.durationSeconds), siblings: siblings,
                     revision: [match.audio.id, String(info.st_size), String(info.st_mtimespec.tv_sec), String(info.st_mtimespec.tv_nsec)]
                        .joined(separator: "-") + clockRevision(corrections))
    }

    /// The whole day counts: a camera that recorded no sound is timed from the others.
    private static func clockRevision(_ corrections: [String: Double]) -> String {
        guard !corrections.isEmpty else { return "" }
        let list = corrections.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "|")
        return "-clock" + SHA256.hash(data: Data(list.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func cameraFolder(_ path: String, _ day: String) -> String {
        String(path.dropFirst(day.count).prefix { $0 != "/" }).uppercased()
    }

    // MARK: Recorder clock

    private static let clocks = LockedValue<[String: Double?]>([:])

    /// Time of day the recording started, from its Broadcast Wave header. Read once for each version of a file.
    static func startClock(of audio: Asset) -> Double? {
        let key = [audio.id, String(audio.fileSize), audio.fingerprint ?? ""].joined(separator: "|")
        if let known = clocks.withLock({ $0[key] }) { return known }
        guard let file = open(audio) else { return nil }   // Offline now; look again next time.
        let clock = startClock(file)
        clocks.withLock { $0[key] = .some(clock) }
        return clock
    }

    private static func open(_ audio: Asset) -> FileHandle? {
        let path = audio.sourcePath
        let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = Darwin.open(physical, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == audio.fileSize else { return nil }
        return file
    }

    static func startClock(_ file: FileHandle) -> Double? {
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard (try? file.seek(toOffset: offset)) != nil, let data = try? file.read(upToCount: count), data.count == count else { return nil }
            return data
        }
        func number(_ data: Data, _ at: Int, _ bytes: Int) -> UInt64 {
            (0..<bytes).reduce(0) { $0 | UInt64(data[data.startIndex + at + $1]) << (8 * UInt64($1)) }
        }
        guard let head = read(0, 12), ["RIFF", "RF64"].contains(String(decoding: head.prefix(4), as: UTF8.self)),
              String(decoding: head.suffix(4), as: UTF8.self) == "WAVE" else { return nil }
        var offset: UInt64 = 12, rate: UInt64?, samples: UInt64?
        for _ in 0..<64 where rate == nil || samples == nil {
            guard let chunk = read(offset, 8) else { break }
            let size = number(chunk, 4, 4)
            switch String(decoding: chunk.prefix(4), as: UTF8.self) {
            case "fmt ": rate = read(offset + 8, 16).map { number($0, 4, 4) }
            case "bext": samples = size >= 346 ? read(offset + 8 + 338, 8).map { number($0, 0, 8) } : nil
            case "data" where size == 0xFFFF_FFFF: return nil   // The real size is elsewhere; nothing useful follows.
            default: break
            }
            offset += 8 + size + size % 2
        }
        // No stamp, or one at exactly midnight, says nothing about when it was recorded.
        guard let rate, rate > 0, let samples, samples > 0 else { return nil }
        let seconds = Double(samples) / Double(rate)
        return seconds < 86_400 ? seconds : nil
    }

    // MARK: Sync

    struct Point: Equatable { let at, lag: Double }

    /// Times the recording against the camera's own sound near the start, middle and end.
    /// Nil when no camera heard anything to time it by.
    static func sync(_ track: Track, tools: FFmpegTools) -> Sync? {
        if let own = line(points(track, track.clip, tools)) { return own }
        // A camera with nothing to hear follows what the day's other cameras showed for this recording.
        var heard = 0, all = [Point]()
        for sibling in track.siblings where heard < 3 {
            let found = points(track, sibling, tools)
            if !found.isEmpty { heard += 1; all += found }
        }
        return line(all)
    }

    private static func points(_ track: Track, _ clip: Track.Reference, _ tools: FFmpegTools) -> [Point] {
        let pad = 2.0
        let from = max(0, clip.offset) + pad, to = min(clip.duration, clip.offset + track.duration) - pad
        let length = min(60, to - from)
        guard length >= 10 else { return [] }
        let spots = to - from > 300 ? [0.02, 0.5, 0.98] : [0.5]
        return spots.compactMap { spot in
            let at = from + (to - from - length) * spot
            guard let camera = samples(clip.path, at, length, 2, tools), let master = samples(track.path, at - clip.offset - pad, length + 2 * pad, 1, tools),
                  let lag = lag(of: camera, in: master, pad: pad) else { return nil }
            return Point(at: at - clip.offset + length / 2, lag: lag)
        }
    }

    /// A straight line through the measurements, without any that stand apart from the rest.
    static func line(_ all: [Point]) -> Sync? {
        guard !all.isEmpty else { return nil }
        let middle = all.map(\.lag).sorted()[all.count / 2]
        let points = all.filter { abs($0.lag - middle) < 0.3 }
        let count = Double(points.count)
        let at = points.reduce(0) { $0 + $1.at } / count, lag = points.reduce(0) { $0 + $1.lag } / count
        let spread = points.reduce(0) { $0 + ($1.at - at) * ($1.at - at) }
        let first = points.map(\.at).min()!, last = points.map(\.at).max()!
        guard last - first > 240 else { return Sync(start: lag) }
        let drift = points.reduce(0) { $0 + ($1.at - at) * ($1.lag - lag) } / spread
        // Real clocks part by a few seconds a day. Anything steeper is a wrong measurement.
        guard abs(drift) < 0.0002 else { return Sync(start: middle) }
        return Sync(start: lag - drift * at, drift: drift)
    }

    static let sampleRate = 8000

    private static func samples(_ path: String, _ start: Double, _ length: Double, _ channels: Int, _ tools: FFmpegTools) -> [[Double]]? {
        let job = Process(), pipe = Pipe()
        job.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        job.standardInput = FileHandle.nullDevice
        job.standardOutput = pipe
        job.standardError = FileHandle.nullDevice
        job.arguments = ["-nostdin", "-v", "error", "-protocol_whitelist", "file", "-ss", String(max(0, start)), "-t", String(length),
                         "-i", "file:" + path, "-map", "0:a:0", "-vn", "-ac", String(channels), "-ar", String(sampleRate), "-f", "f32le", "pipe:1"]
        guard (try? job.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        job.waitUntilExit()
        let frames = data.count / (4 * channels)
        guard job.terminationStatus == 0, Double(frames) > length * Double(sampleRate) * 0.95 else { return nil }
        return data.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Float.self)
            return (0..<channels).map { channel in (0..<frames).map { Double(values[$0 * channels + channel]) } }
        }
    }

    private static func lag(of camera: [[Double]], in master: [[Double]], pad: Double) -> Double? {
        let best = camera.flatMap { one in master.compactMap { correlate(one, in: $0) } }.max { $0.strength < $1.strength }
        // Unrelated sound scores about 5; the same room heard twice scores 15 and up.
        guard let best, best.strength >= 12 else { return nil }
        return Double(best.index) / Double(sampleRate) - pad
    }

    /// Where `a` sits inside the longer `b`, comparing only the timing of speech frequencies, not their loudness.
    static func correlate(_ a: [Double], in b: [Double]) -> (index: Int, strength: Double)? {
        guard b.count > a.count, a.contains(where: { $0 != 0 }), b.contains(where: { $0 != 0 }) else { return nil }
        let log = vDSP_Length(ceil(log2(Double(a.count + b.count)))), size = 1 << Int(log)
        guard let setup = vDSP_create_fftsetupD(log, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetupD(setup) }
        func transform(_ real: inout [Double], _ imaginary: inout [Double], _ direction: Int) {
            real.withUnsafeMutableBufferPointer { r in imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zipD(setup, &split, 1, log, FFTDirection(direction))
            } }
        }
        var ar = a + [Double](repeating: 0, count: size - a.count), ai = [Double](repeating: 0, count: size)
        var br = b + [Double](repeating: 0, count: size - b.count), bi = [Double](repeating: 0, count: size)
        transform(&ar, &ai, kFFTDirection_Forward)
        transform(&br, &bi, kFFTDirection_Forward)
        let low = 150 * size / sampleRate, high = 3500 * size / sampleRate
        for k in 0..<size {
            let bin = min(k, size - k)
            let real = ar[k] * br[k] + ai[k] * bi[k], imaginary = ar[k] * bi[k] - ai[k] * br[k]
            let magnitude = (real * real + imaginary * imaginary).squareRoot()
            let keep = bin > low && bin < high && magnitude > 0
            ar[k] = keep ? real / magnitude : 0
            ai[k] = keep ? imaginary / magnitude : 0
        }
        transform(&ar, &ai, kFFTDirection_Inverse)
        let range = 0...(b.count - a.count)
        let power = range.reduce(0) { $0 + ar[$1] * ar[$1] } / Double(range.count)
        guard power > 0, let index = range.max(by: { abs(ar[$0]) < abs(ar[$1]) }) else { return nil }
        return (index, abs(ar[index]) / power.squareRoot())
    }

    // MARK: Mixing

    /// FFmpeg's input and filter that place the recording under the clip, at the camera's speed, silent outside it.
    static func mix(_ track: Track, sync: Sync) -> (input: [String], filter: String) {
        let speed = 1 + sync.drift
        // Where the clip's first frame falls in the recording; negative when the recorder started later.
        let entry = sync.start - track.clip.offset * speed
        var filter = "[1:a:0]aresample=192000,asetrate=\(Int((192_000 * speed).rounded())),aresample=48000"
        if entry < 0 { filter += ",adelay=\(Int((-entry / speed * 48_000).rounded()))S:all=1" }
        filter += ",apad,atrim=end=\(track.clip.duration)[master]"
        return (["-protocol_whitelist", "file", "-f", "wav", "-ss", String(max(0, entry)), "-i", "file:" + track.path], filter)
    }
}

/// A lock around one value, usable from any thread.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&value) } }
}
#endif

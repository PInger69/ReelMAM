#if os(macOS)
import AppKit
import CryptoKit
import Darwin
import Foundation
import StradaMAMCore

public struct ResolvePreviewError: LocalizedError {
    public let errorDescription: String?
    public let isClipSpecific: Bool

    public init(_ message: String, isClipSpecific: Bool = false) {
        errorDescription = message
        self.isClipSpecific = isClipSpecific
    }
}

/// One local Resolve instance processes camera originals serially. Picture is encoded once.
/// The final MOV copies that bitstream and the original, separately addressable audio tracks.
public final class ResolvePreviewEncoder {
    public static let editorialColorProfile = "rec709-gamma24-rcmv2-v1"
    package static let unmanagedColorProfile = "source-as-decoded-v1"
    private var launched: Process?
    private let fm = FileManager.default
    private let appID = "com.blackmagic-design.DaVinciResolve"

    public init() {}

    package static func editorialProxyURL(for asset: Asset, root: URL, revision: String,
                                          colorProfile: String = editorialColorProfile) -> URL {
        URL(fileURLWithPath: ProxyNaming.sameName.catalogPath(for: asset, root: root.path, preset: .remoteHEVC,
                                                             revision: revision + "-" + colorProfile))
    }

    /// Camera RAW that Resolve decodes with its own RAW decoder, by catalogued format or by extension.
    /// The same list decides the colour route and whether an existing proxy is current.
    public static func isCameraRAW(_ asset: Asset) -> Bool {
        FormatIdentity.isResolveRenderedRAW(formatName: asset.formatName) || asset.formatName.hasPrefix("Blackmagic RAW") ||
            URL(fileURLWithPath: asset.sourcePath).pathExtension.lowercased() == "braw"
    }

    /// Whether a managed proxy at this path was rendered through colour management to Rec.709.
    public static func hasEditorialColorProfile(path: String) -> Bool {
        URL(fileURLWithPath: path).pathComponents.contains { $0.hasSuffix("-" + editorialColorProfile) }
    }

    /// Removes working folders that an earlier run left behind when it quit before its own clean-up.
    /// Only names this encoder generates (prefix plus a UUID) are touched, and only when older than `minimumAge`.
    static func removeAbandonedWork(in parent: URL, prefix: String, minimumAge: TimeInterval) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix(prefix) {
            guard UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let url = parent.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            guard let modified, Date().timeIntervalSince(modified) >= minimumAge else { continue }
            try? fm.removeItem(at: url)
        }
    }

    package static func inputColorSetting(for asset: Asset, probe: FFProbeResult) throws -> String {
        // Every camera RAW format takes the same route: Resolve's own RAW decoder under colour management, out to Rec.709.
        if isCameraRAW(asset) || probe.videoStream?.codec_name == "prores_raw"
            || ["aprn", "aprh"].contains(probe.videoStream?.codec_tag_string ?? "") {
            return "camera-raw"
        }
        // The catalogue captured this camera-specific CoreMedia tag while it scanned this revision.
        if let conversion = LookConversion.detect(colorSpace: asset.colorSpace) {
            return conversion == .appleLog2 ? "apple-log-2" : "apple-log"
        }
        switch (probe.videoStream?.color_primaries, probe.videoStream?.color_transfer) {
        case ("bt709", "bt709"): return "Rec.709 (Scene)"
        case ("bt2020", "arib-std-b67"): return "Rec.2100 HLG"
        case ("bt2020", "smpte2084"): return "Rec.2100 ST2084"
        case ("bt2020", _), (_, "arib-std-b67"), (_, "smpte2084"):
            throw ResolvePreviewError("The original reports HDR or wide-gamut color without a supported, identified input transform.",
                                      isClipSpecific: true)
        default: return "unmanaged"
        }
    }

    /// Each audio track as channels, layout, sample rate and codec, for comparing an original with its packaged preview.
    /// Some recorders write PCM with no layout label (MXF mono, Blackmagic RAW stereo). Copying that audio
    /// unchanged into a MOV makes FFprobe report the default label for the channel count, so an unlabelled
    /// 1- or 2-channel track counts as mono or stereo. Other channel counts must match their label exactly.
    static func audioTrackLayouts(_ result: FFProbeResult) -> [[String]] {
        result.streams.filter { $0.codec_type == "audio" }.map {
            let declared = $0.channel_layout ?? "unknown"
            let layout: String
            switch ($0.channels, declared) {
            case (1, "unknown"): layout = "mono"
            case (2, "unknown"): layout = "stereo"
            default: layout = declared
            }
            return [String($0.channels ?? 0), layout, $0.sample_rate ?? "", $0.codec_name ?? ""]
        }
    }

    /// Whether a packaged preview kept the original's audio: the same tracks in the same order, each with the same
    /// channel count, sample rate and codec. A track the camera recorded with no layout label (Blackmagic RAW writes
    /// 2, 4 or more unlabelled PCM channels) is matched on those alone, because copying it into a MOV makes FFprobe
    /// report whatever default label fits the channel count. A labelled original must keep its label.
    static func audioTracksMatch(original: FFProbeResult, preview: FFProbeResult) -> Bool {
        let before = audioTrackLayouts(original), after = audioTrackLayouts(preview)
        guard before.count == after.count else { return false }
        return zip(before, after).allSatisfy { source, copy in
            source[0] == copy[0] && source[2] == copy[2] && source[3] == copy[3] &&
                (source[1] == "unknown" || source[1] == copy[1])
        }
    }

    private static func pictureTiming(_ probe: FFProbeResult) -> String {
        guard let stream = probe.videoStream else { return "FFprobe did not find a picture track." }
        return "FFprobe found \(stream.codec_name ?? "an unknown codec"), \(stream.nb_frames ?? "unknown") frames, " +
            "r_frame_rate \(stream.r_frame_rate ?? "unknown"), avg_frame_rate \(stream.avg_frame_rate ?? "unknown"), " +
            "picture duration \(stream.duration ?? "unknown") seconds, and start timecode \(probe.timecodeString ?? "missing")."
    }

    private struct PicturePackets: Decodable {
        struct Clock: Decodable { let time_base: String }
        struct Packet: Decodable, Equatable {
            let pts, dts, duration: Int64
            let data_hash: String
        }
        let streams: [Clock]
        let packets: [Packet]

        static func read(_ url: URL, tools: FFmpegTools) throws -> PicturePackets {
            let data = try tools.run(tools.ffprobe, ["-v","error","-select_streams","v:0","-show_packets","-show_streams",
                "-show_entries","stream=time_base:packet=pts,dts,duration,data_hash","-show_data_hash","SHA256","-of","json",url.path])
            return try JSONDecoder().decode(Self.self, from: data)
        }

        // Resolve can write four valid presentation timestamps with a late decode timestamp.
        // FFmpeg's normal MOV copy guesses a replacement and changes which frame plays at that time.
        func short24DecodeLead() throws -> (ticks: Int64, timescale: Int64)? {
            guard packets.contains(where: { $0.dts > $0.pts }) else { return nil }
            guard streams.count == 1, let clock = streams.first?.time_base, clock.hasPrefix("1/"),
                  let timescale = Int64(clock.dropFirst(2)), timescale > 0, timescale <= Int32.max,
                  timescale.isMultiple(of: 24) else { throw ResolvePreviewError("The short Resolve picture has an unsupported packet clock.") }
            let step = timescale / 24
            let cadence = (0..<4).map { Int64($0) * step }
            guard packets.map(\.pts).sorted() == cadence, packets.map(\.dts) == cadence,
                  packets.allSatisfy({ $0.duration == step }) else {
                throw ResolvePreviewError("The short Resolve picture does not contain four exact 24 fps presentation samples.", isClipSpecific: true)
            }
            guard let ticks = packets.map({ $0.dts - $0.pts }).max() else { return nil }
            return (ticks,timescale)
        }

        func preservesPresentation(of original: PicturePackets) -> Bool {
            streams.map(\.time_base) == original.streams.map(\.time_base) && packets.count == original.packets.count &&
                zip(packets,original.packets).allSatisfy { packet, source in
                    packet.pts == source.pts && packet.duration == source.duration && packet.data_hash == source.data_hash
                }
        }
    }

    private static func stageConformPicture(from input: URL, to picture: URL, tools: FFmpegTools) throws {
        let source = try PicturePackets.read(input, tools: tools)
        guard source.streams.count == 1, let clock = source.streams.first?.time_base, clock.hasPrefix("1/"),
              let timescale = Int32(clock.dropFirst(2)), timescale > 0, !source.packets.isEmpty else {
            throw ResolvePreviewError("The conform picture has no verified packet clock.", isClipSpecific: true)
        }
        // Resolve only encodes the picture. Loading the conform copy's APAC audio into Fairlight
        // can hang Resolve before rendering. Keep the original tracks for the final MOV.
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-i",input.path,"-map","0:v:0",
            "-c","copy","-video_track_timescale",String(timescale),"-avoid_negative_ts","disabled","-f","mov",picture.path])
        let staged = try PicturePackets.read(picture, tools: tools)
        guard staged.streams.map(\.time_base) == source.streams.map(\.time_base), staged.packets == source.packets else {
            throw ResolvePreviewError("Staging the conform picture changed its samples or timing.", isClipSpecific: true)
        }
    }

    private struct AudioTiming: Decodable, Equatable {
        struct Track: Decodable, Equatable {
            let time_base: String
            let start_pts, duration_ts: Int64
        }
        let streams: [Track]

        static func read(_ url: URL, tools: FFmpegTools) throws -> AudioTiming {
            let data = try tools.run(tools.ffprobe, ["-v","error","-select_streams","a","-show_streams",
                "-show_entries","stream=time_base,start_pts,duration_ts","-of","json",url.path])
            return try JSONDecoder().decode(Self.self, from: data)
        }
    }

    package static func audioPresentationMatches(original: URL, output: URL, tools: FFmpegTools) throws -> Bool {
        let source = try AudioTiming.read(original, tools: tools)
        let candidate = try AudioTiming.read(output, tools: tools)
        guard source == candidate else { return false }
        for track in source.streams.indices {
            func checksum(_ url: URL) throws -> Data {
                try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-i",url.path,"-map","0:a:\(track)",
                    "-c:a","pcm_s32le","-f","hash","-hash","sha256","-"])
            }
            if try checksum(original) != checksum(output) { return false }
        }
        return true
    }

    package static func packageEditorialPicture(_ picture: URL, original: URL, output: URL, asset: Asset,
                                                  revision: String, colorProfile: String, tools: FFmpegTools,
                                                  preserveHeldAudio: Bool = false, preserveSpatialAudio: Bool = false) throws {
        let audioEdits: MOVAudioPresentationEdits?
        let spatialAudio: MOVSpatialAudio?
        do {
            spatialAudio = preserveSpatialAudio ? try MOVSpatialAudio.read(from: original, pictureFrames: asset.durationFrames) : nil
            audioEdits = preserveHeldAudio && spatialAudio == nil ?
                try MOVAudioPresentationEdits.read(from: original, pictureFrames: asset.durationFrames) : nil
        } catch {
            throw ResolvePreviewError("The original audio timing or decoder metadata could not be verified for this preview.", isClipSpecific: true)
        }
        var arguments = ["-hide_banner","-loglevel","error","-nostdin","-n","-i",picture.path]
        if audioEdits != nil || spatialAudio != nil { arguments += ["-ignore_editlist","1"] }
        arguments += ["-i",original.path,
            "-map","0:v:0","-map","1:a?","-map_metadata","-1","-map_metadata:s","-1","-c","copy","-tag:v","hvc1",
            "-timecode",asset.startTimecode.description,"-metadata","\(ProxyMetadataKey.assetID)=\(asset.id)",
            "-metadata",ProxyMetadataKey.sourceRevision + "=" + revision,
            "-metadata",ProxyMetadataKey.editorialColorProfile + "=" + colorProfile]
        let shortPicture = asset.durationFrames == 4 && asset.frameRate == .fps24 ? try PicturePackets.read(picture, tools: tools) : nil
        let lead = try shortPicture?.short24DecodeLead()
        if let lead {
            // Move only decode timestamps and use a MOV edit list to keep picture and audio at their original presentation times.
            arguments += ["-bsf:v","setts=pts=PTS:dts=DTS-\(lead.ticks):duration=DURATION",
                          "-video_track_timescale",String(lead.timescale),"-avoid_negative_ts","disabled","-use_editlist","1"]
        }
        if let clock = spatialAudio?.movieClock ?? audioEdits?.movieClock,
           let reserve = spatialAudio?.reservedBytes ?? audioEdits?.reservedBytes {
            arguments += ["-use_editlist","1","-movie_timescale",String(clock),
                          "-moov_size",String(reserve),"-movflags","+use_metadata_tags"]
        } else {
            arguments += ["-movflags","+faststart+use_metadata_tags"]
        }
        arguments += ["-f","mov",output.path]
        try tools.run(tools.ffmpeg, arguments)
        if let audioEdits {
            do { try audioEdits.restore(in: output) }
            catch { throw ResolvePreviewError("The staged AAC could not retain its original empty edit and priming trim.", isClipSpecific: true) }
        }
        if let spatialAudio {
            do { try spatialAudio.restore(in: output) }
            catch { throw ResolvePreviewError("The staged preview could not retain its original spatial audio and timing.", isClipSpecific: true) }
        }
        if let shortPicture, lead != nil {
            let packaged = try PicturePackets.read(output, tools: tools)
            guard packaged.preservesPresentation(of: shortPicture),
                  try AudioTiming.read(output, tools: tools) == AudioTiming.read(original, tools: tools) else {
                throw ResolvePreviewError("The packaged preview changed picture presentation or original audio timing.", isClipSpecific: true)
            }
        }
    }

    public func finishBatch() {
        if let launched, launched.isRunning { launched.terminate(); launched.waitUntilExit() }
        launched = nil
    }

    private func interpreter() throws -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appID) else {
            throw ResolvePreviewError("Install DaVinci Resolve on the studio worker.")
        }
        let tool = url.appendingPathComponent("Contents/Libraries/Fusion/fuscript").path
        guard fm.isExecutableFile(atPath: tool) else { throw ResolvePreviewError("Resolve’s script interpreter is unavailable.") }
        if launched?.isRunning != true && NSRunningApplication.runningApplications(withBundleIdentifier: appID).isEmpty {
            let process = Process()
            process.executableURL = url.appendingPathComponent("Contents/MacOS/Resolve")
            process.arguments = ["-nogui"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            launched = process
        }
        return tool
    }

    private func openCameraFile(_ url: URL) throws -> FileHandle {
        let path = url.path.hasPrefix("/var/") ? "/private" + url.path : url.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw ResolvePreviewError("The camera file could not be opened read-only.") }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func fileStatus(_ input: FileHandle, expectedBytes: Int64) throws -> stat {
        var info = stat()
        guard fstat(input.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == expectedBytes else {
            throw ResolvePreviewError("The camera file is no longer a regular file of the catalogued size.", isClipSpecific: true)
        }
        return info
    }

    private func fileStatus(_ url: URL, expectedBytes: Int64) throws -> stat {
        let input = try openCameraFile(url)
        defer { try? input.close() }
        return try fileStatus(input, expectedBytes: expectedBytes)
    }

    private func sameFile(_ before: stat, _ after: stat) -> Bool {
        before.st_dev == after.st_dev && before.st_ino == after.st_ino && before.st_size == after.st_size &&
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
            before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    /// Whether an original is rendered from where it sits instead of from an SSD working copy.
    /// The answer depends only on location: an original on the NEXIS SAM or XR workspace whose proxy goes to SAM_CACHE or XR
    /// is read in place, whatever its format (MOV, Blackmagic RAW, Sony X-OCN, ARRIRAW). Anything else, such as a card or a
    /// drive that can be unplugged mid-render, is staged on the worker SSD.
    /// `make` still confirms both paths are the real ATMOS mounts before it reads.
    public static func readsInPlace(sourcePath: String, managedRoot: String) -> Bool {
        ["SAM", "XR"].contains(volume(of: sourcePath)) && ["SAM_CACHE", "XR"].contains(volume(of: managedRoot))
    }

    private static func volume(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count > 2 && parts[0].isEmpty && parts[1] == "Volumes" ? String(parts[2]) : nil
    }

    private func matchesNEXISMounts(_ paths: String...) -> Bool {
        paths.allSatisfy { Self.volume(of: $0).map(matchesNEXISMount) == true }
    }

    private func matchesNEXISMount(_ name: String) -> Bool {
        let path = "/Volumes/" + name
        var mount = statfs()
        func value(_ bytes: UnsafeRawBufferPointer) -> String {
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return statfs(path, &mount) == 0 && withUnsafeBytes(of: mount.f_mntonname, value) == path &&
            withUnsafeBytes(of: mount.f_mntfromname, value) == "ATMOS:" + name
    }

    // An original that is not on a NEXIS workspace is rendered from a private, independently verified SSD copy.
    private func stageSource(_ url: URL, to copy: URL, expectedBytes: Int64) throws {
        let input = try openCameraFile(url)
        defer { try? input.close() }
        let before = try fileStatus(input, expectedBytes: expectedBytes)
        guard fm.createFile(atPath: copy.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ResolvePreviewError("Could not create a local working copy.")
        }
        let output = try FileHandle(forWritingTo: copy)
        defer { try? output.close() }
        func hashContents(of file: FileHandle, copyingTo destination: FileHandle? = nil) throws -> (digest: SHA256.Digest, count: Int64) {
            var hash = SHA256()
            var count: Int64 = 0
            while true {
                // FileHandle returns autoreleased buffers on macOS. Drain each buffer before reading the next.
                let bytesRead = try autoreleasepool {
                    guard let bytes = try file.read(upToCount: 4 << 20), !bytes.isEmpty else { return 0 }
                    hash.update(data: bytes)
                    try destination?.write(contentsOf: bytes)
                    return bytes.count
                }
                if bytesRead == 0 { return (hash.finalize(), count) }
                count += Int64(bytesRead)
            }
        }
        let original = try hashContents(of: input, copyingTo: output)
        try output.synchronize()
        guard original.count == expectedBytes, sameFile(before, try fileStatus(input, expectedBytes: expectedBytes)) else {
            throw ResolvePreviewError("The original changed during staging. Scan and retry.")
        }
        let local = try FileHandle(forReadingFrom: copy)
        defer { try? local.close() }
        let verified = try hashContents(of: local)
        guard verified.count == original.count, verified.digest == original.digest else {
            throw ResolvePreviewError("The SSD working copy failed its SHA-256 check.")
        }
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: copy.path)
    }

    public func make(for asset: Asset, managedRoot: URL, tools: FFmpegTools, readInPlace: Bool = false,
                     conform: ManagedConformMedia? = nil,
                     progress: (String) -> Void = { _ in }) throws -> ProxyRecord {
        guard let revision = asset.editorSourceRevision, let fingerprint = asset.fingerprint,
              UUID(uuidString: asset.id) != nil, asset.width > 0, asset.height > 0,
              asset.displayWidth > 0, asset.durationFrames > 0 else {
            throw ResolvePreviewError("The original is offline, changed, or missing verified picture metadata. Check the mount and scan again.",
                                      isClipSpecific: true)
        }
        let originalURL = URL(fileURLWithPath: asset.sourcePath).standardizedFileURL
        guard originalURL.path == asset.sourcePath, originalURL.resolvingSymlinksInPath().path == originalURL.path else {
            throw ResolvePreviewError("The catalogued source path is not canonical.")
        }
        let root = managedRoot.standardizedFileURL
        let mounts = fm.mountedVolumeURLs(includingResourceValuesForKeys: nil)?.map { $0.standardizedFileURL.path } ?? []
        if root.path.hasPrefix("/Volumes/"), !mounts.contains("/Volumes/" + root.pathComponents[2]) {
            throw ResolvePreviewError("The managed proxy volume is offline.")
        }
        let raw = asset.formatName.hasPrefix("Sony X-OCN")
        // One rule for every format: where the original lives decides how it is read, never its codec or extension.
        if readInPlace {
            guard Self.readsInPlace(sourcePath: originalURL.path, managedRoot: root.path),
                  matchesNEXISMounts(originalURL.path, root.path) else {
                throw ResolvePreviewError("Reading an original in place requires its NEXIS source and proxy volumes.")
            }
        }
        let conformURL = try conform?.verifiedURL(for: asset)
        let conformStatus: stat?
        if let conform, let conformURL {
            let conformRoot = root.deletingLastPathComponent().appendingPathComponent("Conform Media").path
            guard readInPlace, conformURL.deletingLastPathComponent().path == conformRoot + "/" + conform.sha256,
                  let conformBytes = SourceFingerprint.size(of: conform.fingerprint) else {
                throw ManagedConformError.invalid
            }
            conformStatus = try fileStatus(conformURL, expectedBytes: conformBytes)
        } else {
            conformStatus = nil
        }
        let before = try fileStatus(originalURL, expectedBytes: asset.fileSize)
        func verifyOriginal() throws {
            guard !readInPlace || matchesNEXISMounts(originalURL.path, root.path) else {
                throw ResolvePreviewError("The NEXIS source or proxy workspace changed during this job.")
            }
            guard SourceFingerprint.compute(path: originalURL.path) == fingerprint,
                  sameFile(before, try fileStatus(originalURL, expectedBytes: asset.fileSize)) else {
                throw ResolvePreviewError("The original changed while its proxy was prepared. Scan it again.", isClipSpecific: true)
            }
            if let conform, let conformURL, let conformStatus {
                guard try conform.verifiedURL(for: asset) == conformURL,
                      sameFile(conformStatus, try fileStatus(conformURL, expectedBytes: Int64(conformStatus.st_size))) else {
                    throw ManagedConformError.unavailable
                }
            }
        }
        try verifyOriginal()
        let scratch = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("sam-original-" + UUID().uuidString)
        // Six hours keeps this clear of any render another process on this Mac may still be running.
        Self.removeAbandonedWork(in: scratch.deletingLastPathComponent(), prefix: "sam-original-", minimumAge: 6 * 3600)
        if !readInPlace || conformURL != nil {
            let capacity = try fm.attributesOfFileSystem(forPath: scratch.deletingLastPathComponent().path)[.systemFreeSize] as? NSNumber
            let stagedBytes = conformStatus.map { Int64($0.st_size) } ?? asset.fileSize
            guard (capacity?.int64Value ?? 0) - stagedBytes > 256 * 1024 * 1024 else {
                throw ResolvePreviewError("The worker SSD needs space for one temporary camera clip.")
            }
        }
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let input = conformURL ?? (readInPlace ? originalURL : scratch.appendingPathComponent(originalURL.lastPathComponent))
        if conformURL != nil {
            progress("Reading the verified full-resolution conform copy in place")
        } else if readInPlace {
            progress("Reading the verified NEXIS original in place")
        } else {
            progress("Copying and verifying the original on the worker SSD")
            try stageSource(originalURL, to: input, expectedBytes: asset.fileSize)
            guard SourceFingerprint.compute(path: input.path) == fingerprint else { throw ResolvePreviewError("The staged file does not match the catalogued source.") }
            for suffix in ["M01.xml","M01.XML","m01.xml","m01.XML"] where raw {
                let sidecar = originalURL.deletingLastPathComponent().appendingPathComponent(originalURL.deletingPathExtension().lastPathComponent + suffix)
                if let size = try? sidecar.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size <= 2 << 20 {
                    try stageSource(sidecar, to: scratch.appendingPathComponent(sidecar.lastPathComponent), expectedBytes: Int64(size))
                    break
                }
            }
        }
        let source = try tools.probe(path: input.path)
        let cameraProbe = conformURL == nil ? source : try tools.probe(path: originalURL.path)
        let hasSpatialAudio = cameraProbe.streams.contains { $0.codec_type == "audio" && $0.codec_tag_string == "apac" }
        if hasSpatialAudio, let conformURL,
           try !MOVSpatialAudio.matchesDescription(original: originalURL, output: conformURL) {
            throw ResolvePreviewError("The conform copy is missing verified original spatial audio. Register a complete conform copy and retry.",
                                      isClipSpecific: true)
        }
        let hasSourceTC = source.timecodeString != nil
        let validTimecode = source.timecodeString.map { Timecode($0, rate: asset.frameRate) == asset.startTimecode }
            ?? (!raw && asset.startTimecodeFrames == 0 && !asset.dropFrame)
        // Say what differs, so a failure can be diagnosed from the queue without opening the file.
        guard var original = source.asset(path: asset.sourcePath) else {
            throw ResolvePreviewError("The original’s current timing or audio differs from its project record. The file could not be read as a video clip.", isClipSpecific: true)
        }
        guard validTimecode else {
            throw ResolvePreviewError("The original’s current timing or audio differs from its project record. Start timecode is now \(source.timecodeString ?? "absent"); the record has \(asset.startTimecode).", isClipSpecific: true)
        }
        var hasSourceHolds = false
        if input.pathExtension.lowercased() == "mov", original.frameRate == asset.frameRate,
           original.durationFrames != asset.durationFrames {
            let indexedFragments = FragmentedMOVTiming.verifies(at: input, frameRate: asset.frameRate,
                frameCount: asset.durationFrames, initialFrameCount: original.durationFrames)
            let editedProRes = source.videoStream?.codec_name == "prores" &&
                MOVTailEditTiming.verifies(at: input, frameRate: asset.frameRate, frameCount: asset.durationFrames,
                                          storedFrameCount: original.durationFrames)
            hasSourceHolds = source.videoStream?.codec_name == "prores" &&
                MOVPresentationHolds.verifies(at: input, frameRate: asset.frameRate, frameCount: asset.durationFrames,
                                             storedFrameCount: original.durationFrames)
            if indexedFragments || editedProRes || hasSourceHolds { original.durationFrames = asset.durationFrames }
        }
        if let difference = ProxyVerifier.mismatch(source: asset, proxy: original) {
            throw ResolvePreviewError("The original’s current timing or audio differs from its project record. Found \(difference).", isClipSpecific: true)
        }
        let inputColor = try Self.inputColorSetting(for: asset, probe: source)
        let colorProfile = inputColor == "unmanaged" ? Self.unmanagedColorProfile : Self.editorialColorProfile
        let outputRevision = conform.map { revision + "-conform-" + $0.sha256 } ?? revision
        let output = Self.editorialProxyURL(for: asset, root: root, revision: outputRevision, colorProfile: colorProfile)
        let folder = output.deletingLastPathComponent()
        guard output.path != originalURL.path, folder.standardizedFileURL.resolvingSymlinksInPath().path == folder.path else {
            throw ResolvePreviewError("Choose a separate canonical managed proxy folder.")
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        func verifyRec709(_ probe: FFProbeResult) throws {
            guard colorProfile == Self.editorialColorProfile else { return }
            guard let picture = probe.videoStream, picture.color_primaries == "bt709",
                  picture.color_transfer == "bt709", picture.color_space == "bt709" else {
                throw ResolvePreviewError("The Resolve render is missing its expected Rec.709 picture tags.")
            }
        }
        func verify(_ url: URL) throws {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey])).isRegularFile == true,
                  url.resolvingSymlinksInPath().path == url.path else { throw ResolvePreviewError("Invalid managed file.") }
            let probe = try tools.probe(path: url.path)
            guard let proxy = probe.asset(path: url.path), probe.videoStream?.codec_name == "hevc",
                  probe.timecodeString != nil, probe.embeddedAssetID == asset.id, probe.embeddedSourceRevision == revision,
                  probe.embeddedEditorialColorProfile == colorProfile,
                  Int(probe.videoStream?.nb_frames ?? "") == asset.durationFrames else {
                throw ResolvePreviewError("The preview has incomplete timing, picture, Rec.709 profile or asset identity. " + Self.pictureTiming(probe))
            }
            try verifyRec709(probe)
            if let mismatch = ProxyVerifier.mismatch(source: asset, proxy: proxy) {
                throw ResolvePreviewError(mismatch + ". Packaged preview. " + Self.pictureTiming(probe))
            }
            let aspect = Double(asset.displayWidth) / Double(asset.height)
            guard proxy.height > 0, abs(Double(proxy.displayWidth) / Double(proxy.height) / aspect - 1) < 0.01 else {
                throw ResolvePreviewError("The preview has different framing from the catalogued original.")
            }
            guard Self.audioTracksMatch(original: source, preview: probe) else {
                throw ResolvePreviewError("The source audio track layout was not preserved.")
            }
            if hasSourceHolds && !hasSpatialAudio, try !Self.audioPresentationMatches(original: input, output: url, tools: tools) {
                throw ResolvePreviewError("The packaged preview changed the original audio timing or samples.", isClipSpecific: true)
            }
            if hasSpatialAudio, try !MOVSpatialAudio.matchesDescription(original: originalURL, output: url) {
                throw ResolvePreviewError("The packaged preview changed the source spatial audio or its timing.", isClipSpecific: true)
            }
        }
        if !fm.fileExists(atPath: output.path) {
            // This folder belongs to one clip revision and one host renders it at a time, so older staging is abandoned.
            Self.removeAbandonedWork(in: folder, prefix: ".sam-", minimumAge: 600)
            let staging = folder.appendingPathComponent(".sam-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: staging) }
            guard let script = Bundle.module.url(forResource: "ResolvePreview", withExtension: "lua") else {
                throw ResolvePreviewError("The Resolve worker script is missing from the studio build.")
            }
            let scale = min(1, min(1280 / Double(asset.displayWidth), 720 / Double(asset.height)))
            func pixels(_ value: Int) -> Int { max(2, 2 * Int((Double(value) * scale / 2).rounded())) }
            let rate = asset.frameRate
            let rateText = rate.denominator == 1 ? String(rate.numerator) : String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), rate.fps)
            let renderInput: URL
            if conformURL != nil {
                progress("Verifying the picture for Resolve separately from the original audio")
                renderInput = scratch.appendingPathComponent(input.lastPathComponent)
                try Self.stageConformPicture(from: input, to: renderInput, tools: tools)
            } else {
                renderInput = input
            }
            progress(colorProfile == Self.editorialColorProfile ? "Encoding the camera picture to Rec.709 in Resolve" : "Encoding the original picture in Resolve")
            let log: Data
            do {
                log = try tools.run(interpreter(), ["-l","lua",script.path,renderInput.path,staging.path,
                    "S.A.M. Preview " + UUID().uuidString,rateText,String(pixels(asset.displayWidth)),String(pixels(asset.height)),
                    asset.startTimecode.description,String(Int(ceil(asset.durationSeconds))),hasSourceTC ? "1" : "0",inputColor,
                    scratch.path,hasSourceHolds ? "1" : "0"])
            } catch MediaError.ffmpegFailed(let message) {
                let reason = message.components(separatedBy: "SAM_ERROR ").last ?? message
                throw ResolvePreviewError(reason.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let message = String(decoding: log, as: UTF8.self)
            let lines = message.split(whereSeparator: \.isNewline)
            if let failure = lines.first(where: { $0.hasPrefix("SAM_ERROR ") }) {
                throw ResolvePreviewError(String(failure.dropFirst("SAM_ERROR ".count)))
            }
            guard lines.contains("SAM_RENDER_COMPLETE") else {
                throw ResolvePreviewError("Resolve did not complete the render. Check local scripting access and the Resolve worker.")
            }
            let movies = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).filter { $0.pathExtension.lowercased() == "mov" }
            guard movies.count == 1 else { throw ResolvePreviewError("Resolve did not return exactly one picture file.") }
            let picture = try tools.probe(path: movies[0].path)
            try verifyRec709(picture)
            guard let seen = picture.asset(path: movies[0].path), picture.videoStream?.codec_name == "hevc",
                  !hasSourceTC || (picture.timecodeString != nil && seen.startTimecode == asset.startTimecode),
                  seen.frameRate == asset.frameRate,
                  Int(picture.videoStream?.nb_frames ?? "") == asset.durationFrames else {
                let expected = "Expected \(asset.durationFrames) frames at \(rate.numerator)/\(rate.denominator) fps " +
                    "starting at \(asset.startTimecode). "
                throw ResolvePreviewError("Resolve’s rendered picture does not match the original’s frame count, rate or timecode. " +
                                          expected + Self.pictureTiming(picture),
                                          isClipSpecific: true)
            }
            let final = staging.appendingPathComponent("managed.partial")
            progress("Packaging and verifying the original audio and encoded picture")
            try Self.packageEditorialPicture(movies[0], original: input, output: final, asset: asset, revision: revision,
                                             colorProfile: colorProfile, tools: tools,
                                             preserveHeldAudio: hasSourceHolds, preserveSpatialAudio: hasSpatialAudio)
            try verify(final)
            try verifyOriginal()
            try fm.moveItem(at: final, to: output)
        } else {
            // A previous run may have published the file immediately before the host quit.
            try verify(output)
            try verifyOriginal()
        }
        return ProxyRecord(assetID: asset.id, path: output.path, preset: .remoteHEVC, status: .ready)
    }
}
#endif

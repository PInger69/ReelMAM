import Foundation

public enum ProxyPreset: String, Codable, CaseIterable, Sendable {
    case proResProxyHalf
    case proResProxy1080
    case h264_1080
    case h264_720
    /// For viewing over a network and keeping little on disk: HEVC 720p at about 0.6 Mbps.
    /// Same name, timecode, reel, frame rate and channel count as every other proxy.
    case remoteHEVC

    public var displayName: String {
        switch self {
        case .proResProxyHalf: return "ProRes Proxy – half resolution"
        case .proResProxy1080: return "ProRes Proxy – 1080p"
        case .h264_1080: return "H.264 – 1080p"
        case .h264_720: return "H.264 – 720p"
        case .remoteHEVC: return "Remote – HEVC 720p (≈0.6 Mbps)"
        }
    }

    public var isHEVC: Bool { self == .remoteHEVC }

    /// Proxies that stay small enough to send over the internet: compressed audio, capped bitrate.
    public var isForRemoteViewing: Bool { self == .remoteHEVC }

    /// Average video bitrate in bits per second for an output raster. The remote preset lands
    /// at 0.5 Mbps of video for 720p and scales down with pixel count for smaller pictures; never below 200 kbps.
    public func videoBitrate(width: Int, height: Int) -> Int {
        switch self {
        case .remoteHEVC:
            let full = 1280.0 * 720.0
            return max(200_000, min(Self.remoteMaxBitrate, Int(Double(Self.remoteMaxBitrate) * Double(width * height) / full)))
        default:
            return height > 720 ? 8_000_000 : 4_000_000
        }
    }

    public static let remoteMaxBitrate = 500_000
    /// Hard ceiling for encoders that take one (0.8 Mbps leaves room for scene changes).
    public static let remotePeakBitrate = 800_000
    /// Audio bitrate per AAC track: 64 kbps for mono, 96 kbps for stereo.
    public static func remoteAudioBitrate(channels: Int) -> Int { channels <= 1 ? 64_000 : 96_000 }
    /// Tracks of up to two channels are compressed; wider single tracks stay uncompressed.
    public static func remoteCompressesAudio(channelsInTrack: Int) -> Bool { (1...2).contains(channelsInTrack) }

    public var isProRes: Bool { self == .proResProxyHalf || self == .proResProxy1080 }

    /// Output height for a given source height (always even).
    public func height(forSourceHeight source: Int) -> Int {
        let target: Int
        switch self {
        case .proResProxyHalf: target = source / 2
        case .proResProxy1080, .h264_1080: target = min(source, 1080)
        case .h264_720: target = min(source, 720)
        case .remoteHEVC: target = min(source, 720)
        }
        return max(2, target - target % 2)
    }
}

/// Where proxies go and what they are called.
///
/// Both NLEs relink on file name + timecode + duration, so the proxy always keeps the
/// source's base name:
/// - `.sameName` — `<root>/<volume>/<source folders>/A001_C003.mov`. DaVinci Resolve's
///   "Link Proxy Media" and Premiere's "Attach Proxies" both accept this.
/// - `.premiereSuffix` — same, but `A001_C003_Proxy.mov`, the Premiere ingest convention.
/// - `.besideSource` — `<source folder>/Proxy/A001_C003.mov`, the folder DaVinci Resolve
///   looks in to link proxies by itself. Needs write access to the source volume.
public enum ProxyNaming: String, Codable, CaseIterable, Sendable {
    case sameName
    case premiereSuffix
    case besideSource

    public var displayName: String {
        switch self {
        case .sameName: return "Proxy library, same file name"
        case .premiereSuffix: return "Proxy library, “_Proxy” suffix (Premiere convention)"
        case .besideSource: return "“Proxy” folder beside each source"
        }
    }

    public static let suffix = "_Proxy"

    /// Where a proxy of `preset` goes. The remote preset always lives in its own `Remote` folder
    /// inside the proxy library, so it never replaces the proxy the editors here use and is
    /// inside the folder the remote server serves whatever the naming.
    public func proxyPath(for asset: Asset, root: String, preset: ProxyPreset) -> String {
        guard preset.isForRemoteViewing else { return proxyPath(for: asset, root: root) }
        return ProxyNaming.sameName.proxyPath(for: asset, root: (root as NSString).appendingPathComponent(Self.remoteFolderName))
    }

    /// Catalog storage keeps each asset and preset independent of filenames and source moves.
    public func catalogPath(for asset: Asset, root: String, preset: ProxyPreset, revision: String) -> String {
        let source = asset.sourcePath as NSString
        let parent: String
        if preset.isForRemoteViewing {
            parent = (root as NSString).appendingPathComponent(Self.remoteFolderName)
        } else if self == .besideSource {
            parent = source.deletingLastPathComponent + "/Proxy"
        } else {
            parent = root
        }
        let base = (asset.fileName as NSString).deletingPathExtension
        let suffix = self == .premiereSuffix && !preset.isForRemoteViewing ? Self.suffix : ""
        return parent + "/" + preset.rawValue + "/" + asset.id + "/" + revision + "/" + base + suffix + ".mov"
    }

    public static let remoteFolderName = "Remote"

    public func proxyPath(for asset: Asset, root: String) -> String {
        let source = asset.sourcePath as NSString
        if self == .besideSource {
            let name = (asset.fileName as NSString).deletingPathExtension + ".mov"
            return (source.deletingLastPathComponent as String) + "/Proxy/" + name
        }
        var folders = (source.deletingLastPathComponent as String).split(separator: "/").map(String.init)
        if folders.first == "Volumes" { folders.removeFirst() }
        let base = (asset.fileName as NSString).deletingPathExtension + (self == .premiereSuffix ? Self.suffix : "")
        return ([root] + folders + [base + ".mov"]).joined(separator: "/")
            .replacingOccurrences(of: "//", with: "/")
    }

    /// Reduces any proxy or source file name to the key they share: lowercased base name
    /// with the extension and common proxy suffixes removed.
    public static func matchKey(forFileName fileName: String) -> String {
        var base = ((fileName as NSString).deletingPathExtension).lowercased()
        for suffix in ["_proxy", "-proxy", " proxy", "_prx", "_low", "_lowres"] where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
            break
        }
        return base
    }
}

/// Metadata keys written into every proxy so it can always be traced back to its source,
/// even after it has been renamed, moved, or passed through an NLE.
public enum ProxyMetadataKey {
    public static let sourceRevision = "com.stradaxr.mam.source-revision"
    public static let assetID = "com.stradaxr.mam.asset-id"
    public static let sourcePath = "com.stradaxr.mam.source-path"
    public static let editorialColorProfile = "com.stradaxr.mam.editorial-color-profile"
    /// The keys written before a spelling correction. Proxies made then are still recognised.
    public static let legacyAssetID = "com.stadaxr.mam.asset-id"
    public static let legacySourcePath = "com.stadaxr.mam.source-path"
}

/// Where the work of rendering a proxy happens. Listed fastest first.
public enum RenderPipeline: String, Codable, CaseIterable, Sendable {
    /// Apple's own frameworks inside the app: AVFoundation reads, VideoToolbox decodes, scales
    /// and encodes on the Apple Silicon media engine. No external tools involved.
    case native
    /// Apple Silicon media engine end to end: hardware decode, scaling on the GPU and hardware
    /// encode, with frames never leaving video memory.
    case videoToolboxGPU
    /// Hardware decode and hardware encode, with scaling (and deinterlacing) on the CPU.
    case videoToolbox
    /// Everything on the CPU. Works everywhere and for every decodable format.
    case software

    public var displayName: String {
        switch self {
        case .native: return "Apple VideoToolbox (native)"
        case .videoToolboxGPU: return "FFmpeg on the media engine (GPU)"
        case .videoToolbox: return "FFmpeg on the media engine"
        case .software: return "FFmpeg software"
        }
    }

    /// Preference order on a Mac: try the fastest path, fall back when a format needs it.
    /// The native pipeline handles everything Apple's frameworks can open; the FFmpeg ones
    /// are only reached for other formats, and only when FFmpeg is installed.
    public static let appleSilicon: [RenderPipeline] = [.native, .videoToolboxGPU, .videoToolbox, .software]

    public var usesFFmpeg: Bool { self != .native }
}

/// Builds the FFmpeg invocation that renders a proxy.
public struct ProxyRenderPlan: Sendable {
    public var asset: Asset
    public var preset: ProxyPreset
    public var outputPath: String
    public var pipeline: RenderPipeline

    public init(asset: Asset, preset: ProxyPreset, outputPath: String, pipeline: RenderPipeline) {
        self.asset = asset
        self.preset = preset
        self.outputPath = outputPath
        self.pipeline = pipeline
    }

    /// The native pipeline needs a format Apple's frameworks decode; it and the GPU pipeline
    /// cannot deinterlace, so interlaced sources skip both.
    public var isApplicable: Bool {
        switch pipeline {
        case .native: return asset.decodePath == .avFoundation && !asset.scan.isInterlaced
        case .videoToolboxGPU: return !asset.scan.isInterlaced
        case .videoToolbox, .software: return true
        }
    }

    public var outputHeight: Int { preset.height(forSourceHeight: asset.height) }

    /// Output width that keeps the stored raster's shape (pixel aspect ratio is carried, not baked in).
    public var outputWidth: Int {
        guard asset.height > 0 else { return 2 }
        let width = Int((Double(asset.width) * Double(outputHeight) / Double(asset.height)).rounded())
        return max(2, width - width % 2)
    }

    public var ffmpegArguments: [String] {
        let height = outputHeight
        var args = ["-hide_banner", "-nostdin", "-y"]
        switch pipeline {
        case .videoToolboxGPU:
            // Decoded frames stay in VideoToolbox surfaces all the way to the encoder.
            args += ["-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld"]
        case .videoToolbox:
            args += ["-hwaccel", "videotoolbox"]
        case .software, .native:
            break
        }
        args += ["-i", asset.sourcePath, "-map", "0:v:0", "-map", "0:a?", "-map_metadata", preset.isForRemoteViewing ? "-1" : "0"]

        if pipeline == .videoToolboxGPU {
            args += ["-vf", "scale_vt=w=\(outputWidth):h=\(height)"]
        } else {
            // Interlaced sources are deinterlaced one frame per frame, so the proxy keeps the
            // source's frame count and timecode.
            args += ["-vf", (asset.scan.isInterlaced ? "bwdif=mode=send_frame," : "") + "scale=-2:\(height)"]
        }

        let hardware = pipeline == .videoToolboxGPU || pipeline == .videoToolbox
        // Software pixel formats only apply when frames are in system memory.
        let cpuFrames = pipeline != .videoToolboxGPU
        if preset.isProRes {
            args += hardware
                ? ["-c:v", "prores_videotoolbox", "-profile:v", "proxy"]
                : ["-c:v", "prores_ks", "-profile:v", "0"]
            if !hardware { args += ["-pix_fmt", "yuv422p10le"] }
            args += ["-c:a", "pcm_s16le"]
        } else if preset.isHEVC {
            let rate = preset.videoBitrate(width: outputWidth, height: height)
            let peak = ProxyPreset.remotePeakBitrate
            let gop = "\(max(asset.frameRate.nominal / 2, 1))"
            args += hardware
                ? ["-c:v", "hevc_videotoolbox", "-b:v", "\(rate)", "-maxrate", "\(peak)", "-allow_sw", "1"]
                : ["-c:v", "libx265", "-preset", "veryfast", "-b:v", "\(rate)", "-maxrate", "\(peak)",
                   "-bufsize", "\(peak * 2)", "-x265-params", "bframes=0:keyint=\(gop):min-keyint=\(gop):log-level=error"]
            if cpuFrames { args += ["-pix_fmt", "yuv420p"] }
            // hvc1 is the tag QuickTime, Premiere and Resolve read.
            args += ["-tag:v", "hvc1", "-g", gop]
            // Every track keeps its channel count, but compressed: PCM would put 16 channels of
            // location sound at 12 Mbps on its own.
            args += asset.audioChannels <= 8 ? ["-c:a", "aac", "-b:a", "64k"] : ["-c:a", "pcm_s16le"]
        } else {
            args += hardware
                ? ["-c:v", "h264_videotoolbox", "-b:v", height > 720 ? "8M" : "4M", "-allow_sw", "1"]
                : ["-c:v", "libx264", "-preset", "veryfast", "-crf", "23"]
            if cpuFrames { args += ["-pix_fmt", "yuv420p"] }
            // A short GOP keeps scrubbing responsive in the NLE.
            // Audio stays uncompressed with the source's tracks and channels intact: editing apps
            // refuse to attach a proxy whose audio layout differs from its source.
            args += ["-g", "\(max(asset.frameRate.nominal / 2, 1))", "-c:a", "pcm_s16le"]
        }
        // Matching start timecode and reel name are what Premiere / Resolve / Final Cut relink on.
        args += ["-timecode", asset.startTimecode.description]
        // The reel name lives on the video stream; the MOV muxer copies it into the timecode track.
        if let reel = asset.reelName, !reel.isEmpty { args += ["-metadata:s:v:0", "reel_name=\(reel)"] }
        args += ["-metadata", "\(ProxyMetadataKey.assetID)=\(asset.id)"]
        if !preset.isForRemoteViewing {
            args += ["-metadata", "\(ProxyMetadataKey.sourcePath)=\(asset.sourcePath)"]
        }
        args += ["-movflags", "+use_metadata_tags", "-f", "mov", outputPath]
        return args
    }
}

/// Checks that a rendered proxy is frame-for-frame interchangeable with its source —
/// the condition for an editing app to attach it and for an edit to conform back.
public enum ProxyVerifier {
    /// Returns nil when the proxy matches, otherwise a description of every difference.
    public static func mismatch(source: Asset, proxy: Asset) -> String? {
        var problems: [String] = []
        if proxy.frameRate != source.frameRate {
            problems.append("frame rate \(PictureFormat.rateLabel(proxy.frameRate.fps)) instead of \(PictureFormat.rateLabel(source.frameRate.fps))")
        }
        if proxy.durationFrames != source.durationFrames {
            problems.append("\(proxy.durationFrames) frames instead of \(source.durationFrames)")
        }
        if proxy.startTimecodeFrames != source.startTimecodeFrames || proxy.dropFrame != source.dropFrame {
            problems.append("start timecode \(proxy.startTimecode) instead of \(source.startTimecode)")
        }
        if proxy.audioChannels != source.audioChannels {
            problems.append("\(proxy.audioChannels) audio channels instead of \(source.audioChannels)")
        }
        return problems.isEmpty ? nil : problems.joined(separator: "; ")
    }
}

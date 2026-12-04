import Foundation
import StradaMAMCore
#if os(macOS)
import CryptoKit
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Draws the transparent overlay that carries the production's mark in the lower-left quarter
/// of the picture: inside that quarter, anchored to its bottom-left corner with a margin.
public enum WatermarkImage {
    /// Fraction of the frame left empty at the left and bottom edges.
    public static let marginX = 0.04, marginY = 0.05

    public static func write(text: String, width: Int, height: Int, to path: String) throws {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw MediaError.ffmpegFailed("could not create the watermark image")
        }
        func line(size: CGFloat, alpha: CGFloat, gray: CGFloat) -> CTLine {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
            let attributes: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(gray: gray, alpha: alpha),
            ]
            return CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary))
        }
        // Big enough to read, small enough to sit well inside the quarter.
        var size = max(CGFloat(height) / 12, 12)
        let quarterWidth = CGFloat(width) / 2
        let probe = CTLineGetBoundsWithOptions(line(size: size, alpha: 1, gray: 1), [])
        let available = quarterWidth - CGFloat(width) * marginX
        if probe.width > available * 0.9 { size *= available * 0.9 / probe.width }
        let light = line(size: size, alpha: 0.55, gray: 1), dark = line(size: size, alpha: 0.35, gray: 0)
        let x = CGFloat(width) * marginX, y = CGFloat(height) * marginY   // origin is bottom-left
        context.textPosition = CGPoint(x: x + 1.5, y: y - 1.5); CTLineDraw(dark, context)
        context.textPosition = CGPoint(x: x, y: y); CTLineDraw(light, context)
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                                UTType.png.identifier as CFString, 1, nil) else {
            throw MediaError.ffmpegFailed("could not save the watermark image")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw MediaError.ffmpegFailed("could not save the watermark image") }
    }
}

/// Checks a registered proxy on first access. Clean HEVC is served directly. Compatibility copies
/// are prepared once, checked against the source and published atomically.
public final class RemoteProxyRenderer: ProxyDeliveryProvider, @unchecked Sendable {
    public enum Mode { case editorial, watermarked }
    private let mode: Mode
    private let tools: FFmpegTools
    private let cacheRoot: String
    private let queue = OperationQueue()
    private let lock = NSLock()
    private struct CheckedFile: Equatable {
        let path: String
        let bytes: Int64
        let modified: Date
        let fileID: UInt64
        let fingerprint: String?
    }
    private var directFiles: [String: CheckedFile] = [:]
    private var reviewable: [String: CheckedFile] = [:]
    private var running = Set<String>()
    private var failures: [String: (message: String, at: Date)] = [:]
    /// Try the media engine first; software when the hardware encoder refuses.
    public var useHardware = true
    public var retryFailedAfter: TimeInterval = 60

    public init(tools: FFmpegTools, cacheRoot: String, mode: Mode, concurrentRenders: Int = 2) {
        self.mode = mode
        self.tools = tools
        self.cacheRoot = cacheRoot
        queue.maxConcurrentOperationCount = max(concurrentRenders, 1)
        queue.qualityOfService = .utility
    }

    public func outputPath(for proxy: ProxyRecord) -> String { "\(cacheRoot)/\(proxy.id).mov" }

    public func state(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: proxy.path),
              let proxyDate = attributes[.modificationDate] as? Date,
              let bytes = attributes[.size] as? NSNumber else { return .failed("Proxy is offline") }
        let version = CheckedFile(path: proxy.path, bytes: bytes.int64Value, modified: proxyDate,
                                  fileID: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                                  fingerprint: asset.fingerprint)
        let output: String
        if mode == .watermarked {
            output = outputPath(for: proxy)
        } else {
            let key = [proxy.id, proxy.path, String(version.bytes), String(proxyDate.timeIntervalSince1970.bitPattern),
                       String(version.fileID), asset.fingerprint ?? ""].joined(separator: "\n")
            let revision = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            output = URL(fileURLWithPath: cacheRoot).appendingPathComponent(revision + ".mov").path
        }
        lock.lock(); defer { lock.unlock() }
        if mode == .editorial, directFiles[proxy.id] == version { return .ready(path: proxy.path) }
        if running.contains(output) { return .preparing }
        // A copy older than its proxy is stale (the proxy was re-rendered).
        if let made = (try? fm.attributesOfItem(atPath: output)[.modificationDate] as? Date) ?? nil,
           made >= proxyDate {
            return .ready(path: output)
        }
        if let failure = failures[output], Date().timeIntervalSince(failure.at) < retryFailedAfter {
            return .failed(failure.message)
        }
        failures[output] = nil
        running.insert(output)
        queue.addOperation { [self] in
            let result = Result { try prepare(proxy: proxy, asset: asset, output: output) }
            lock.lock()
            running.remove(output)
            if case .success(true) = result { directFiles[proxy.id] = version }
            if case .failure(let error) = result { failures[output] = (error.localizedDescription, Date()) }
            lock.unlock()
        }
        return .preparing
    }

    /// A review is re-encoded without metadata, so without a mark to burn in it can be made from the
    /// verified registered proxy: no editorial copy has to be converted first.
    public func reviewSource(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState {
        guard mode == .editorial else { return state(for: proxy, asset: asset) }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: proxy.path),
              let proxyDate = attributes[.modificationDate] as? Date,
              let bytes = attributes[.size] as? NSNumber else { return .failed("Proxy is offline") }
        let version = CheckedFile(path: proxy.path, bytes: bytes.int64Value, modified: proxyDate,
                                  fileID: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                                  fingerprint: asset.fingerprint)
        let job = "review\n" + proxy.id
        lock.lock(); defer { lock.unlock() }
        if reviewable[proxy.id] == version { return .ready(path: proxy.path) }
        if running.contains(job) { return .preparing }
        if let failure = failures[job], Date().timeIntervalSince(failure.at) < retryFailedAfter {
            return .failed(failure.message)
        }
        failures[job] = nil
        running.insert(job)
        queue.addOperation { [self] in
            let result = Result { _ = try verifiedProbe(proxy: proxy, asset: asset) }
            lock.lock()
            running.remove(job)
            switch result {
            case .success: reviewable[proxy.id] = version
            case .failure(let error): failures[job] = (error.localizedDescription, Date())
            }
            lock.unlock()
        }
        return .preparing
    }

    public func verifyForVisualSearch(_ proxy: ProxyRecord, _ asset: Asset) throws {
        _ = try verifiedProbe(proxy: proxy, asset: asset)
    }

    private func verifiedProbe(proxy: ProxyRecord, asset: Asset) throws -> (FFProbeResult, Asset) {
        let probe = try tools.probe(path: proxy.path)
        guard let seen = probe.asset(path: proxy.path) else { throw MediaError.ffmpegFailed("could not read the proxy") }
        if let problem = ProxyVerifier.mismatch(source: asset, proxy: seen) { throw MediaError.ffmpegFailed(problem) }
        if let embedded = probe.embeddedAssetID, embedded != asset.id { throw MediaError.ffmpegFailed("Proxy belongs to another clip") }
        return (probe, seen)
    }

    // True means the registered file is already the editorial deliverable.
    private func prepare(proxy: ProxyRecord, asset: Asset, output: String) throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(atPath: (output as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let (probe, seen) = try verifiedProbe(proxy: proxy, asset: asset)
        let isHEVC = probe.videoStream?.codec_name == "hevc"
        let tags = [probe.format.tags] + probe.streams.map(\.tags)
        let privatePath = probe.embeddedSourcePath != nil || tags.compactMap { $0 }.contains { group in
            group.values.contains { $0.hasPrefix("/") || $0.contains("file:///") || $0.contains("/Volumes/") }
        }
        if mode == .editorial && isHEVC && !privatePath { return true }
        let overlay = NSTemporaryDirectory() + "wm-\(UUID().uuidString).png"
        let partial = output + ".partial"
        defer { try? fm.removeItem(atPath: overlay); try? fm.removeItem(atPath: partial) }
        if mode == .watermarked {
            try WatermarkImage.write(text: Watermark.text, width: seen.width, height: seen.height, to: overlay)
        }

        func attempt(hardware: Bool) throws {
            try? fm.removeItem(atPath: partial)
            if mode == .editorial {
                if isHEVC {
                    // Legacy HEVC includes the studio path. Copy compressed packets, rebuild the timecode track.
                    var args = ["-hide_banner", "-nostdin", "-y", "-i", proxy.path, "-map", "0:v:0", "-map", "0:a?",
                                "-map_metadata", "-1", "-map_metadata:s", "-1", "-c", "copy", "-timecode", asset.startTimecode.description]
                    if let reel = asset.reelName { args += ["-metadata:s:v:0", "reel_name=\(reel)"] }
                    args += ["-metadata", "\(ProxyMetadataKey.assetID)=\(asset.id)", "-movflags", "+faststart+use_metadata_tags", "-f", "mov", partial]
                    try tools.run(tools.ffmpeg, args)
                } else {
                    // Existing catalogs can contain only H.264 or ProRes proxies.
                    var input = seen
                    input.id = asset.id
                    input.reelName = asset.reelName
                    let plan = ProxyRenderPlan(asset: input, preset: .remoteHEVC, outputPath: partial,
                                               pipeline: hardware ? .videoToolbox : .software)
                    try tools.run(tools.ffmpeg, plan.ffmpegArguments)
                }
                return
            }
            let plan = WatermarkRenderPlan(asset: asset, proxyPath: proxy.path, overlayPath: overlay, outputPath: partial,
                                           width: seen.width, height: seen.height, hardware: hardware)
            try tools.run(tools.ffmpeg, plan.ffmpegArguments)
        }
        do {
            if useHardware { try attempt(hardware: true) } else { try attempt(hardware: false) }
        } catch where useHardware && !(mode == .editorial && isHEVC) {
            try attempt(hardware: false)
        }
        // Same check every proxy gets: it must still match the source frame for frame.
        let made = try tools.probe(path: partial)
        guard let result = made.asset(path: partial) else { throw MediaError.ffmpegFailed("could not read the marked copy") }
        if let problem = ProxyVerifier.mismatch(source: asset, proxy: result) { throw MediaError.ffmpegFailed(problem) }
        guard mode == .watermarked || made.embeddedSourcePath == nil else { throw MediaError.ffmpegFailed("Studio path in delivery copy") }
        if fm.fileExists(atPath: output) {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: output), withItemAt: URL(fileURLWithPath: partial))
        } else {
            try fm.moveItem(atPath: partial, toPath: output)
        }
        return false
    }
}
#endif

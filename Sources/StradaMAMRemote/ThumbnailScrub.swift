#if os(macOS)
import AVFoundation
import Foundation
import ImageIO
import StradaMAMCore
import UniformTypeIdentifiers

/// A small, bounded cache of stills from the same verified proxy the player opens.
/// Requests can browse the catalog immediately while a first scrub strip is prepared.
final class ThumbnailScrub: @unchecked Sendable {
    static let shared = ThumbnailScrub()

    struct Frame: Codable, Sendable {
        let seconds: Double
        let jpeg: Data
    }

    struct Strip: Codable, Sendable {
        let frames: [Frame]
    }

    enum State {
        case ready(Strip), preparing, unavailable
    }

    private struct Key: Hashable, Sendable {
        let path, revision: String
        let frames: Int
        let rate: FrameRate
    }

    private struct Cached {
        var lastUsed: Date
        let strip: Strip?
    }

    private let lock = NSLock()
    private var pending = Set<Key>()
    private var cached: [Key: Cached] = [:]

    func strip(for asset: Asset, path: String, revision: String) -> State {
        guard asset.durationFrames > 0, asset.durationSeconds.isFinite, asset.durationSeconds > 0 else { return .unavailable }
        let key = Key(path: path, revision: revision, frames: asset.durationFrames, rate: asset.frameRate)
        return lock.withLock {
            let now = Date()
            if var entry = cached[key] {
                if let strip = entry.strip {
                    entry.lastUsed = now
                    cached[key] = entry
                    return .ready(strip)
                }
                if now.timeIntervalSince(entry.lastUsed) < 60 { return .unavailable }
            }
            guard pending.count < 2, pending.insert(key).inserted else { return .preparing }
            Task.detached(priority: .utility) { [self] in
                let strip = await Self.prepare(key)
                lock.withLock {
                    pending.remove(key)
                    cached[key] = Cached(lastUsed: Date(), strip: strip)
                    if cached.count > 24, let oldest = cached.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
                        cached.removeValue(forKey: oldest.key)
                    }
                }
            }
            return .preparing
        }
    }

    private static func prepare(_ key: Key) async -> Strip? {
        guard Catalog.proxyPosterFileRevision(at: key.path) == key.revision else { return nil }
        let asset = AVURLAsset(url: URL(fileURLWithPath: key.path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let thumbnail = AVAssetImageGenerator(asset: asset)
        thumbnail.appliesPreferredTrackTransform = true
        thumbnail.maximumSize = CGSize(width: 256, height: 144)
        let tolerance = CMTime(value: 1, timescale: 10)
        thumbnail.requestedTimeToleranceBefore = tolerance
        thumbnail.requestedTimeToleranceAfter = tolerance

        var frames: [Frame] = []
        let count = min(12, key.frames)
        let duration = key.rate.seconds(forFrames: key.frames)
        let last = key.rate.seconds(forFrames: key.frames - 1)
        let times = (0..<count).map { index in
            let seconds = count == 1 ? 0 : last * Double(index) / Double(count - 1)
            return CMTime(seconds: seconds, preferredTimescale: 60_000)
        }
        var seen = Set<Double>()
        for await result in thumbnail.images(for: times) {
            guard case let .success(_, image, time) = result,
                  time.seconds.isFinite, time.seconds >= 0, time.seconds < duration,
                  let jpeg = jpeg(image), seen.insert(time.seconds).inserted else { continue }
            frames.append(Frame(seconds: time.seconds, jpeg: jpeg))
        }
        guard !frames.isEmpty, Catalog.proxyPosterFileRevision(at: key.path) == key.revision else { return nil }
        return Strip(frames: frames.sorted { $0.seconds < $1.seconds })
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let bytes = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(output) ? bytes as Data : nil
    }
}

extension RemoteAPI {
    func thumbnailScrub(id: String) throws -> HTTPResponse {
        guard let asset = try catalog.asset(id: id), asset.mediaKind == .video,
              let file = try catalog.proxies(forAsset: id).sorted(by: Self.preferredProxy)
                  .lazy.compactMap({ self.servable($0) }).first else {
            return .error(404, "No verified proxy for scrub preview")
        }
        switch ThumbnailScrub.shared.strip(for: asset, path: file.path, revision: file.posterRevision) {
        case let .ready(strip): return json(strip)
        case .preparing: return HTTPResponse(status: 202, headers: [("Retry-After", "1"), ("Cache-Control", "private, no-store")])
        case .unavailable: return .error(404, "Scrub preview unavailable")
        }
    }
}
#endif

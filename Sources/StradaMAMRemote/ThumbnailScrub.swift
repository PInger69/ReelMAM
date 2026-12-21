#if os(macOS)
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import StradaMAMCore
import UniformTypeIdentifiers

/// Stills from the same verified proxy the player opens. The host prepares them ahead of time
/// and keeps them on disk, so hovering a clip rarely has to wait.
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
    private let directory: URL

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.stradaxr.mam/ScrubStrips")) {
        self.directory = directory
    }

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
            if let strip = stored(key) {
                remember(key, strip)
                return .ready(strip)
            }
            // Three, so the one the background sweep may hold still leaves two for hovering.
            guard pending.count < 3, pending.insert(key).inserted else { return .preparing }
            Task.detached(priority: .utility) { [self] in await make(key) }
            return .preparing
        }
    }

    /// Prepares and keeps a clip's strip before anyone asks for it. One already kept is left alone.
    func prewarm(for asset: Asset, path: String, revision: String) async {
        guard asset.durationFrames > 0 else { return }
        let key = Key(path: path, revision: revision, frames: asset.durationFrames, rate: asset.frameRate)
        let wanted: Bool = lock.withLock {
            // A proxy that just failed is not decoded again on every sweep.
            if let entry = cached[key], entry.strip == nil, Date().timeIntervalSince(entry.lastUsed) < 3600 { return false }
            return !FileManager.default.fileExists(atPath: file(key).path) && pending.insert(key).inserted
        }
        if wanted { await make(key) }
    }

    private func make(_ key: Key) async {
        let strip = await Self.prepare(key)
        if let strip, let data = try? JSONEncoder().encode(strip) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try? data.write(to: file(key), options: .atomic)
        }
        lock.withLock {
            pending.remove(key)
            remember(key, strip)
        }
    }

    /// Call with the lock held.
    private func remember(_ key: Key, _ strip: Strip?) {
        cached[key] = Cached(lastUsed: Date(), strip: strip)
        if cached.count > 200, let oldest = cached.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            cached.removeValue(forKey: oldest.key)
        }
    }

    private func file(_ key: Key) -> URL {
        let identity = "\(key.path)|\(key.revision)|\(key.frames)|\(key.rate)"
        let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }

    private func stored(_ key: Key) -> Strip? {
        guard Catalog.proxyPosterFileRevision(at: key.path) == key.revision,
              let data = try? Data(contentsOf: file(key)) else { return nil }
        return try? JSONDecoder().decode(Strip.self, from: data)
    }

    private static func prepare(_ key: Key) async -> Strip? {
        guard (try? HostQuiesce.begin()) != nil else { return nil }
        defer { HostQuiesce.end() }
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
            if HostQuiesce.isStopping { break }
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

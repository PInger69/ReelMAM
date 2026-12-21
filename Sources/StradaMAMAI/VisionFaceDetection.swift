#if canImport(Vision) && canImport(AVFoundation)
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import StradaMAMCore
import Vision

extension VisionAnalyzer {
    /// Publish detections from the exact decoded frame. Empty batches also advance the durable cursor.
    public static func scanPortraits(mediaURL: URL, asset: Asset, from first: Int, maxSamples: Int? = nil,
                                     publish: (Int, [(FaceSighting, Data)]) throws -> Void) async throws {
        try HostQuiesce.begin(); defer { HostQuiesce.end() }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: mediaURL))
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let step = max(1, Int((asset.frameRate.fps * 2).rounded()))
        let stop = maxSamples.map { min(asset.durationFrames, first + step * $0) } ?? asset.durationFrames
        var lastCommit = first
        var recent: [FaceSighting] = []
        for frame in stride(from: first, to: stop, by: step) {
            try Task.checkCancellation(); try HostQuiesce.check()
            let time = CMTime(seconds: asset.frameRate.seconds(forFrames: frame), preferredTimescale: 600_000)
            let sample = try await generator.image(at: time)
            let image = sample.image
            let seconds = sample.actualTime.seconds
            recent.removeAll { seconds - $0.timeSeconds >= 20 }
            let request = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: image).perform([request])
            var fresh: [(FaceSighting, Data)] = []
            for observation in request.results ?? [] {
                let b = observation.boundingBox
                let vector = faceEmbedding(in: image, box: b) ?? Data()
                let sight = FaceSighting(assetID: asset.id, timeSeconds: seconds, x: b.minX, y: b.minY,
                                         width: b.width, height: b.height, embedding: vector)
                // In multi-person frames keep everyone together so one identity cannot be assigned twice.
                if request.results?.count == 1, recent.contains(where: {
                    CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height).intersects(b) &&
                        FaceClusterer.cosineSimilarity($0.vector, sight.vector) >= 0.96
                }) { continue }
                fresh.append((sight, try portrait(image, sight)))
            }
            recent.append(contentsOf: fresh.map { $0.0 })
            let next = min(asset.durationFrames, frame + step)
            if !fresh.isEmpty || next == stop || next - lastCommit >= 8 * step {
                try publish(next, fresh)
                lastCommit = next
            }
        }
    }

    private static func portrait(_ image: CGImage, _ sight: FaceSighting) throws -> Data {
        let rect = sight.portraitRect(imageWidth: image.width, imageHeight: image.height)
        guard let crop = image.cropping(to: CGRect(x: rect.x, y: rect.y, width: rect.side, height: rect.side)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let bytes = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, crop, [kCGImageDestinationImageMaxPixelSize: 540,
                                                kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        return bytes as Data
    }

    /// Give already named, pre-gallery sightings thumbnails while keeping their original times and IDs.
    public static func restorePortraits(mediaURL: URL, sightings: [FaceSighting],
                                        save: (FaceSighting, Data) throws -> Void) async throws {
        try HostQuiesce.begin(); defer { HostQuiesce.end() }
        guard !sightings.isEmpty else { return }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: mediaURL))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        for sight in sightings {
            try Task.checkCancellation(); try HostQuiesce.check()
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let sample = try await generator.image(at: CMTime(seconds: sight.timeSeconds, preferredTimescale: 600_000))
            try save(sight, portrait(sample.image, sight))
        }
    }

    public static func scanFaces(mediaURL: URL, asset: Asset) async throws -> [FaceSighting] {
        var faces: [FaceSighting] = []
        try await scanPortraits(mediaURL: mediaURL, asset: asset, from: 0) { _, pictures in
            faces.append(contentsOf: pictures.map { $0.0 })
        }
        return faces
    }

    static func collectFaces(_ observed: [VNFaceObservation], in image: CGImage, assetID: String,
                                     time: Double, into faces: inout [FaceSighting]) {
        for face in observed.sorted(by: { $0.boundingBox.width > $1.boundingBox.width }).prefix(4)
        where face.boundingBox.width >= 0.04 && faces.count < 240 {
            guard let embedding = faceEmbedding(in: image, box: face.boundingBox) else { continue }
            // The same face in neighbouring samples adds nothing to the catalogue but weight.
            let vector = FaceSighting.vector(from: embedding)
            if faces.suffix(6).contains(where: {
                time - $0.timeSeconds < 20 && FaceClusterer.cosineSimilarity($0.vector, vector) >= 0.96
            }) { continue }
            faces.append(FaceSighting(
                assetID: assetID, timeSeconds: time,
                x: face.boundingBox.minX, y: face.boundingBox.minY,
                width: face.boundingBox.width, height: face.boundingBox.height, embedding: embedding))
        }
    }

    /// Crops the face (with a little margin) and returns its feature print as Float32 data.
    private static func faceEmbedding(in image: CGImage, box: CGRect) -> Data? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        // Vision boxes are normalised with a bottom-left origin; CGImage cropping is top-left.
        let rect = CGRect(x: box.minX * width, y: (1 - box.maxY) * height,
                          width: box.width * width, height: box.height * height)
            .insetBy(dx: -box.width * width * 0.15, dy: -box.height * height * 0.15)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        guard (try? VNImageRequestHandler(cgImage: crop).perform([request])) != nil,
              let observation = request.results?.first, observation.elementType == .float else { return nil }
        return observation.data
    }
}
#endif

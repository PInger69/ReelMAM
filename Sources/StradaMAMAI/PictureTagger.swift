#if canImport(Vision)
import Foundation
import ImageIO
import StradaMAMCore
import Vision

/// Names what is in one stored picture with Apple's on-device models. Nothing leaves this Mac.
public enum PictureTagger {
    /// Change when the models, thresholds or vocabulary change, so every picture is looked at again.
    public static let model = "apple-vision-1"

    /// The stored picture itself cannot be opened. Any other error is the models' trouble and worth another try.
    public struct DamagedPicture: Error { public init() {} }

    public struct Findings: Sendable {
        public var labels: [(name: String, confidence: Double)] = []
        public var texts: [(name: String, confidence: Double)] = []
        public init() {}
    }

    public static func look(at jpeg: Data) throws -> Findings {
        try autoreleasepool {
            guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw DamagedPicture() }
            let classify = VNClassifyImageRequest(), read = VNRecognizeTextRequest()
            read.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: image).perform([classify, read])
            var found = Findings()
            for item in classify.results ?? [] where item.confidence >= 0.5 && found.labels.count < 12 {
                if let name = PictureVocabulary.label(item.identifier) { found.labels.append((name, Double(item.confidence))) }
            }
            for line in read.results ?? [] where found.texts.count < 12 {
                if let best = line.topCandidates(1).first, best.confidence >= 0.5, let text = PictureVocabulary.text(best.string) {
                    found.texts.append((text, Double(best.confidence)))
                }
            }
            return found
        }
    }
}
#endif

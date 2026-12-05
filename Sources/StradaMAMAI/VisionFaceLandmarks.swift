#if canImport(Vision)
import Foundation
import ImageIO
import Vision

extension VisionAnalyzer {
    /// SFace's five landmarks in image coordinates, normalized from the top-left of the portrait.
    public static func identityLandmarks(jpeg: Data) throws -> [Float]? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), min(image.width,image.height) >= 16 else { return nil }
        let request = VNDetectFaceLandmarksRequest()
        try VNImageRequestHandler(cgImage:image).perform([request])
        guard let faces = request.results, faces.count == 1, let observation = faces.first, let marks = observation.landmarks else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            region?.pointsInImage(imageSize: CGSize(width:image.width,height:image.height)) ?? []
        }
        func center(_ points: [CGPoint]) -> CGPoint? {
            guard !points.isEmpty else { return nil }
            return CGPoint(x:points.reduce(0) { $0+$1.x } / CGFloat(points.count),
                           y:points.reduce(0) { $0+$1.y } / CGFloat(points.count))
        }
        let mouth = points(marks.outerLips)
        guard let left = center(points(marks.leftEye)), let right = center(points(marks.rightEye)),
              let nose = points(marks.noseCrest).min(by: { $0.y < $1.y }),
              let mouthLeft = mouth.min(by: { $0.x < $1.x }), let mouthRight = mouth.max(by: { $0.x < $1.x }) else { return nil }
        let eyes = [left,right].sorted { $0.x < $1.x }
        let result = (eyes + [nose,mouthLeft,mouthRight]).flatMap {
            [Float($0.x/CGFloat(image.width)),Float(1-$0.y/CGFloat(image.height))]
        }
        return result.allSatisfy { $0.isFinite && (0...1).contains($0) } ? result : nil
    }
}
#endif

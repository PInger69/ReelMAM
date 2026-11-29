import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import StradaMAMCore

/// Sony RAW cards store the recorded raster and anamorphic squeeze alongside the MXF.
public enum SonyMXFMetadata {
    public static func enriched(_ asset: Asset) -> Asset {
        let source = URL(fileURLWithPath: asset.sourcePath)
        guard source.pathExtension.lowercased() == "mxf",
              asset.videoCodec == nil || asset.videoCodec?.uppercased().contains("X-OCN") == true else { return asset }
        let stem = source.deletingPathExtension().lastPathComponent
        let directory = source.deletingLastPathComponent()
        let limit = 2 * 1024 * 1024
        let candidates = ["M01.xml", "M01.XML", "m01.xml", "m01.XML"].map { directory.appendingPathComponent(stem + $0) }
        guard let sidecar = candidates.first(where: { url in
                  guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                        let size = info.fileSize else { return false }
                  return info.isRegularFile == true && info.isSymbolicLink == false && size <= limit
              }),
              let handle = try? FileHandle(forReadingFrom: sidecar) else { return asset }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let xml = String(data: data, encoding: .utf8), !xml.contains("\0"), !xml.contains("<!DOCTYPE"),
              let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let root = doc.rootElement(), root.localName == "NonRealTimeMeta", let ns = root.uri,
              ns.hasPrefix("urn:schemas-professionalDisc:nonRealTimeMeta:"),
              let video = root.elements(forLocalName: "VideoFormat", uri: ns).first,
              let frame = video.elements(forLocalName: "VideoFrame", uri: ns).first,
              let codec = frame.attribute(forName: "videoCodec")?.stringValue,
              codec.uppercased().split(separator: "_").contains("X-OCN"),
              let layout = video.elements(forLocalName: "VideoLayout", uri: ns).first,
              let width = positive(layout, "pixel"), let height = positive(layout, "numOfVerticalLine"),
              width <= 65536, height <= 65536 else { return asset }
        var result = asset
        result.detectedMediaKind = .video
        result.width = width
        result.height = height
        let parts = codec.uppercased().split(separator: "_")
        result.formatName = parts.first(where: { ["XT","ST","LT"].contains($0) }).map { "Sony X-OCN " + $0 } ?? "Sony X-OCN"
        if result.videoCodec == nil { result.videoCodec = codec }
        if let ratio = layout.attribute(forName: "pixelAspect")?.stringValue?.split(separator: ":"), ratio.count == 2,
           let n = Int(ratio[0]), let d = Int(ratio[1]), (1...10000).contains(n), (1...10000).contains(d) {
            result.pixelAspectNum = n
            result.pixelAspectDen = d
        }
        // Keep probed timeline timing, including drop-frame and off-speed recordings.
        if result.durationFrames == 0, let fps = frame.attribute(forName: "formatFps")?.stringValue,
           fps.hasSuffix("p"), let value = Double(fps.dropLast()), value.isFinite, (1...1000).contains(value),
           let duration = root.elements(forLocalName: "Duration", uri: ns).first, let frames = positive(duration, "value") {
            let rate = FrameRate(fps: value)
            result.frameRateNum = rate.numerator
            result.frameRateDen = rate.denominator
            result.durationFrames = frames
        }
        return result
    }

    private static func positive(_ element: XMLElement, _ name: String) -> Int? {
        guard let raw = element.attribute(forName: name)?.stringValue, let value = Int(raw), value > 0 else { return nil }
        return value
    }
}

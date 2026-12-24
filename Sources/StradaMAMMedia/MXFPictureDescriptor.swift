import Foundation
import StradaMAMCore

/// Reads the picture size an MXF stores in its header metadata (SMPTE 377-1 picture essence descriptor).
///
/// FFmpeg cannot link the descriptor of some camera RAW MXF files to their picture track: ARRI ALEXA 35
/// ARRIRAW, for one, opens with a video stream of 0×0. The size is still written in the header partition,
/// so it is read from there directly. Only the first few megabytes are read, and nothing is decoded.
public enum MXFPictureDescriptor {
    public struct Picture: Equatable, Sendable {
        public var width: Int
        public var height: Int
        /// Pixel aspect ratio worked out from the descriptor's display aspect ratio, if it carries one.
        public var pixelAspect: (num: Int, den: Int)?

        public static func == (lhs: Picture, rhs: Picture) -> Bool {
            lhs.width == rhs.width && lhs.height == rhs.height &&
                lhs.pixelAspect?.num == rhs.pixelAspect?.num && lhs.pixelAspect?.den == rhs.pixelAspect?.den
        }
    }

    /// How much of the file is read. Header metadata sits at the start and is far smaller than this.
    static let headerLimit = 8 << 20

    /// Fills in the raster of an MXF whose probe could not report one. Anything else is returned unchanged.
    public static func enriched(_ asset: Asset) -> Asset {
        guard URL(fileURLWithPath: asset.sourcePath).pathExtension.lowercased() == "mxf",
              asset.width <= 0 || asset.height <= 0,
              let picture = read(url: URL(fileURLWithPath: asset.sourcePath)) else { return asset }
        var result = asset
        result.width = picture.width
        result.height = picture.height
        if let aspect = picture.pixelAspect {
            result.pixelAspectNum = aspect.num
            result.pixelAspectDen = aspect.den
        }
        return result
    }

    public static func read(url: URL) -> Picture? {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: headerLimit) else { return nil }
        return parse([UInt8](data))
    }

    /// SMPTE universal label prefix shared by every KLV key.
    private static let ulPrefix: [UInt8] = [0x06, 0x0e, 0x2b, 0x34]
    /// Local-set structural metadata (header metadata sets) begin with this registry designator.
    private static let localSet: [UInt8] = [0x02, 0x53, 0x01, 0x01, 0x0d, 0x01, 0x01, 0x01, 0x01, 0x01]

    static func parse(_ bytes: [UInt8]) -> Picture? {
        var position = 0
        while position + 17 <= bytes.count {
            guard Array(bytes[position..<position + 4]) == ulPrefix,
                  let (length, valueStart) = berLength(bytes, at: position + 16),
                  length <= bytes.count - valueStart else { return nil }
            let key = bytes[position..<position + 16]
            // Essence (a body partition or essence element) follows header metadata: stop there.
            if key[key.startIndex + 4] == 0x01, Array(key[key.startIndex + 8..<key.startIndex + 12]) == [0x0d, 0x01, 0x03, 0x01] {
                return nil
            }
            if Array(key[key.startIndex + 4..<key.startIndex + 14]) == localSet,
               let picture = picture(in: bytes[valueStart..<valueStart + length]) {
                return picture
            }
            position = valueStart + length
        }
        return nil
    }

    /// Stored width (3203) and height (3202) are only defined for picture essence descriptors.
    private static func picture(in set: ArraySlice<UInt8>) -> Picture? {
        var tags: [UInt16: ArraySlice<UInt8>] = [:]
        var position = set.startIndex
        while position + 4 <= set.endIndex {
            let tag = UInt16(set[position]) << 8 | UInt16(set[position + 1])
            let length = Int(set[position + 2]) << 8 | Int(set[position + 3])
            guard position + 4 + length <= set.endIndex else { return nil }
            tags[tag] = set[position + 4..<position + 4 + length]
            position += 4 + length
        }
        guard let width = tags[0x3203].flatMap(uint32), let height = tags[0x3202].flatMap(uint32),
              (1...65536).contains(width), (1...65536).contains(height) else { return nil }
        var aspect: (Int, Int)?
        if let ratio = tags[0x320E], ratio.count == 8,
           let n = uint32(ratio.prefix(4)), let d = uint32(ratio.suffix(4)), n > 0, d > 0 {
            // Display aspect = (width × pixel aspect) / height, so pixel aspect = (n × height) / (d × width).
            let num = n * height, den = d * width
            let divisor = gcd(num, den)
            let value = Double(num) / Double(den)
            if value >= 0.5 && value <= 2.5 && num / divisor <= 10000 && den / divisor <= 10000 {
                aspect = (num / divisor, den / divisor)
            }
        }
        return Picture(width: width, height: height, pixelAspect: aspect)
    }

    private static func uint32(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard bytes.count == 4 else { return nil }
        return bytes.reduce(0) { $0 << 8 | Int($1) }
    }

    private static func berLength(_ bytes: [UInt8], at position: Int) -> (Int, Int)? {
        guard position < bytes.count else { return nil }
        let first = bytes[position]
        if first < 0x80 { return (Int(first), position + 1) }
        let count = Int(first & 0x7f)
        guard (1...8).contains(count), position + 1 + count <= bytes.count else { return nil }
        let length = bytes[position + 1...position + count].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard length <= UInt64(Int.max) else { return nil }
        return (Int(length), position + 1 + count)
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
}

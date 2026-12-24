import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMMedia

/// ARRI ALEXA 35 ARRIRAW opens in FFmpeg as a 0×0 picture; its size comes from the MXF header instead.
@Suite struct MXFPictureDescriptorTests {
    private static func klv(_ key: [UInt8], _ value: [UInt8]) -> [UInt8] {
        let length = value.count
        let ber: [UInt8] = length < 0x80 ? [UInt8(length)] : [0x83, UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)]
        return key + ber + value
    }

    private static func tag(_ tag: UInt16, _ value: [UInt8]) -> [UInt8] {
        [UInt8(tag >> 8), UInt8(tag & 0xff), UInt8(value.count >> 8), UInt8(value.count & 0xff)] + value
    }

    private static func u32(_ value: Int) -> [UInt8] { (0..<4).reversed().map { UInt8(value >> ($0 * 8) & 0xff) } }

    /// A header partition, an unrelated set, the ALEXA 35 picture descriptor and then essence, as the camera writes them.
    static func header(width: Int, height: Int, aspect: (Int, Int)?) -> [UInt8] {
        let partition: [UInt8] = [0x06,0x0e,0x2b,0x34,0x02,0x05,0x01,0x01,0x0d,0x01,0x02,0x01,0x01,0x02,0x04,0x00]
        let set: (UInt8) -> [UInt8] = { [0x06,0x0e,0x2b,0x34,0x02,0x53,0x01,0x01,0x0d,0x01,0x01,0x01,0x01,0x01,$0,0x00] }
        let essence: [UInt8] = [0x06,0x0e,0x2b,0x34,0x01,0x02,0x01,0x01,0x0d,0x01,0x03,0x01,0x15,0x01,0x08,0x01]
        var descriptor = tag(0x3001, u32(24) + u32(1)) + tag(0x3203, u32(width)) + tag(0x3202, u32(height))
        if let aspect { descriptor += tag(0x320E, u32(aspect.0) + u32(aspect.1)) }
        return klv(partition, [UInt8](repeating: 0, count: 88))
            + klv(set(0x44), tag(0x3001, u32(24) + u32(1)))
            + klv(set(0x27), descriptor)
            + klv(essence, [UInt8](repeating: 0xaa, count: 300))
    }

    @Test func readsTheStoredRasterOfAnALEXA35Header() {
        let picture = MXFPictureDescriptor.parse(Self.header(width: 3840, height: 2160, aspect: (16, 9)))
        #expect(picture?.width == 3840 && picture?.height == 2160)
        #expect(picture?.pixelAspect?.num == 1 && picture?.pixelAspect?.den == 1)
    }

    @Test func anamorphicDisplayAspectGivesThePixelAspect() {
        // 4:3 sensor area shown at 8:3 is a 2× squeeze.
        let picture = MXFPictureDescriptor.parse(Self.header(width: 2880, height: 2160, aspect: (8, 3)))
        #expect(picture?.pixelAspect?.num == 2 && picture?.pixelAspect?.den == 1)
        #expect(MXFPictureDescriptor.parse(Self.header(width: 2880, height: 2160, aspect: nil))?.pixelAspect == nil)
    }

    @Test func rejectsHeadersWithoutAPictureOrWithNonsense() {
        #expect(MXFPictureDescriptor.parse(Self.header(width: 0, height: 2160, aspect: nil)) == nil)
        #expect(MXFPictureDescriptor.parse(Self.header(width: 70000, height: 2160, aspect: nil)) == nil)
        #expect(MXFPictureDescriptor.parse(Array("not an mxf at all".utf8)) == nil)
        var truncated = Self.header(width: 3840, height: 2160, aspect: nil)
        truncated.removeLast(truncated.count - 120)
        #expect(MXFPictureDescriptor.parse(truncated) == nil)
    }

    @Test func enrichesOnlyAnUnsizedMXF() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sam-mxf-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("A_0001C003_240322_112958_a1BYH.mxf")
        try Data(Self.header(width: 3840, height: 2160, aspect: (16, 9))).write(to: file)
        var asset = Asset(sourcePath: file.path)
        asset.formatName = "ARRIRAW (MXF)"
        let sized = MXFPictureDescriptor.enriched(asset)
        #expect(sized.width == 3840 && sized.height == 2160 && sized.displayWidth == 3840)
        // A size the probe already found is kept.
        asset.width = 1920
        asset.height = 1080
        #expect(MXFPictureDescriptor.enriched(asset) == asset)
        let mov = folder.appendingPathComponent("clip.mov")
        try FileManager.default.copyItem(at: file, to: mov)
        #expect(MXFPictureDescriptor.enriched(Asset(sourcePath: mov.path)).width == 0)
    }
}

#if os(macOS)
import Foundation
import StradaMAMCore

enum MOVPresentationHolds {
    private static let proRes: Set<String> = ["apco", "apcs", "apcn", "apch", "ap4h", "ap4x"]

    /// A stored intra frame can cover several presentation frames. Use the catalogued
    /// clock only when the intact sample tables and picture edit prove every slot.
    static func verifies(at url: URL, frameRate: FrameRate, frameCount: Int, storedFrameCount: Int) -> Bool {
        guard url.pathExtension.lowercased() == "mov", frameRate == .fps24,
              (1...2_000_000).contains(frameCount), (1..<frameCount).contains(storedFrameCount) else { return false }
        do {
            let file = try MOVAtomFile(url)
            var offset: UInt64 = 0
            var movie: MOVAtomBuffer?
            var mediaRanges = [Range<UInt64>]()
            for _ in 0..<256 where offset < file.size {
                let atom = try file.nextAtom(at: &offset)
                switch atom.type {
                case "moov":
                    guard movie == nil else { return false }
                    movie = try file.payload(atom)
                case "mdat": mediaRanges.append(atom.payload)
                case "moof": return false
                default: break
                }
            }
            guard offset == file.size, let movie, !mediaRanges.isEmpty else { return false }
            try verifyPicture(movie, mediaRanges: mediaRanges, frames: frameCount, samples: storedFrameCount)
            return file.isUnchanged()
        } catch { return false }
    }

    private static func verifyPicture(_ buffer: MOVAtomBuffer, mediaRanges: [Range<UInt64>], frames: Int, samples: Int) throws {
        let movie = try buffer.children()
        guard !movie.contains(where: { $0.type == "mvex" }) else { throw MOVTimingError.invalid }
        let movieClock = try buffer.timeScale(of: movie.only("mvhd"))
        let (track, media) = try buffer.pictureTrack(in: movie)
        var header = buffer.cursor(in: try media.only("mdhd").payload)
        let version = try header.u32() >> 24
        guard version <= 1 else { throw MOVTimingError.invalid }
        try header.skip(version == 0 ? 8 : 16)
        let mediaClock = try header.u32()
        let mediaDuration = version == 0 ? UInt64(try header.u32()) : try header.u64()
        guard mediaClock >= 24, mediaClock.isMultiple(of: 24),
              mediaDuration == UInt64(frames) * UInt64(mediaClock / 24) else { throw MOVTimingError.invalid }
        let step = mediaClock / 24

        let info = try buffer.children(media.only("minf").payload)
        let table = try buffer.children(info.only("stbl").payload)
        guard !table.contains(where: { $0.type == "ctts" }) else { throw MOVTimingError.invalid }
        let description = try table.only("stsd")
        var entries = buffer.cursor(in: description.payload)
        guard try entries.u32() == 0, try entries.u32() == 1 else { throw MOVTimingError.invalid }
        let formats = try buffer.children(entries.position..<description.payload.upperBound)
        guard formats.count == 1, proRes.contains(formats[0].type) else { throw MOVTimingError.invalid }
        var sampleEntry = buffer.cursor(in: formats[0].payload)
        try sampleEntry.skip(4)
        guard try sampleEntry.u32() & 0xFFFF == 1 else { throw MOVTimingError.invalid }
        let references = try buffer.children(info.only("dinf").payload).only("dref")
        var refs = buffer.cursor(in: references.payload)
        guard try refs.u32() == 0, try refs.u32() == 1 else { throw MOVTimingError.invalid }
        let reference = try buffer.children(refs.position..<references.payload.upperBound)
        guard reference.count == 1, ["alis", "url "].contains(reference[0].type) else { throw MOVTimingError.invalid }
        var ref = buffer.cursor(in: reference[0].payload)
        guard try ref.u32() == 1 else { throw MOVTimingError.invalid }

        var timing = buffer.cursor(in: try table.only("stts").payload)
        guard try timing.u32() == 0 else { throw MOVTimingError.invalid }
        let runCount = Int(try timing.u32())
        guard timing.remaining == runCount * 8 else { throw MOVTimingError.invalid }
        var stored = 0, presented = 0
        for _ in 0..<runCount {
            let count = Int(try timing.u32()), ticks = try timing.u32()
            guard count > 0, count <= samples - stored, ticks >= step, ticks.isMultiple(of: step) else {
                throw MOVTimingError.invalid
            }
            let hold = Int(ticks / step)
            guard count <= (frames - presented) / hold else { throw MOVTimingError.invalid }
            stored += count
            presented += count * hold
        }
        guard stored == samples, presented == frames else { throw MOVTimingError.invalid }

        let edit = try buffer.children(track.only("edts").payload).only("elst")
        var presentation = buffer.cursor(in: edit.payload)
        let editVersion = try presentation.u32()
        guard editVersion == 0 || editVersion == 0x01000000, try presentation.u32() == 1 else { throw MOVTimingError.invalid }
        let duration = editVersion == 0 ? UInt64(try presentation.u32()) : try presentation.u64()
        let start = editVersion == 0 ? UInt64(try presentation.u32()) : try presentation.u64()
        let (scaled, overflow) = duration.multipliedReportingOverflow(by: 24)
        guard !overflow, scaled == UInt64(frames) * UInt64(movieClock), start == 0,
              try presentation.u32() == 0x00010000, presentation.remaining == 0 else { throw MOVTimingError.invalid }
        try verifyExtent(buffer, table: table, mediaRanges: mediaRanges, samples: samples)
    }

    private static func verifyExtent(_ buffer: MOVAtomBuffer, table: [MOVAtom], mediaRanges: [Range<UInt64>], samples: Int) throws {
        var sizes = buffer.cursor(in: try table.only("stsz").payload)
        guard try sizes.u32() == 0 else { throw MOVTimingError.invalid }
        let fixed = try sizes.u32()
        guard try sizes.u32() == samples, sizes.remaining == (fixed == 0 ? samples * 4 : 0) else { throw MOVTimingError.invalid }

        let offsetTable = table.filter { $0.type == "stco" || $0.type == "co64" }
        guard offsetTable.count == 1 else { throw MOVTimingError.invalid }
        let largeOffsets = offsetTable[0].type == "co64"
        var offsets = buffer.cursor(in: offsetTable[0].payload)
        guard try offsets.u32() == 0 else { throw MOVTimingError.invalid }
        let chunks = Int(try offsets.u32())
        guard chunks > 0, chunks <= samples, offsets.remaining == chunks * (largeOffsets ? 8 : 4) else {
            throw MOVTimingError.invalid
        }

        var layout = buffer.cursor(in: try table.only("stsc").payload)
        guard try layout.u32() == 0 else { throw MOVTimingError.invalid }
        let entryCount = Int(try layout.u32())
        guard entryCount > 0, entryCount <= chunks, layout.remaining == entryCount * 12 else { throw MOVTimingError.invalid }
        var runs = [(first: Int, samples: Int)]()
        for _ in 0..<entryCount {
            let first = Int(try layout.u32()), count = Int(try layout.u32())
            guard first > (runs.last?.first ?? 0), first <= chunks, (1...samples).contains(count),
                  try layout.u32() == 1 else { throw MOVTimingError.invalid }
            runs.append((first,count))
        }
        guard runs[0].first == 1 else { throw MOVTimingError.invalid }

        var run = 0, media = 0, stored = 0
        var previousEnd: UInt64 = 0
        for chunk in 1...chunks {
            if run + 1 < runs.count, chunk == runs[run + 1].first { run += 1 }
            let count = runs[run].samples
            guard count <= samples - stored else { throw MOVTimingError.invalid }
            var bytes = UInt64(fixed) * UInt64(count)
            if fixed == 0 {
                for _ in 0..<count {
                    let size = try sizes.u32()
                    guard size > 0 else { throw MOVTimingError.invalid }
                    bytes += UInt64(size)
                }
            }
            let offset = largeOffsets ? try offsets.u64() : UInt64(try offsets.u32())
            let (end, overflow) = offset.addingReportingOverflow(bytes)
            while media < mediaRanges.count, mediaRanges[media].upperBound <= offset { media += 1 }
            guard !overflow, offset >= previousEnd, media < mediaRanges.count, offset >= mediaRanges[media].lowerBound,
                  end <= mediaRanges[media].upperBound else { throw MOVTimingError.invalid }
            previousEnd = end
            stored += count
        }
        guard stored == samples else { throw MOVTimingError.invalid }
    }
}
#endif

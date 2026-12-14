#if os(macOS)
import Foundation
import StradaMAMCore

enum MOVTailEditTiming {
    private static let proResTypes: Set<String> = ["apco", "apcs", "apcn", "apch", "ap4h", "ap4x"]

    /// Proves that an unfragmented ProRes MOV displays its constant-rate picture from the first sample through
    /// the penultimate sample. FFprobe's sample count can still include the edited-out tail.
    static func verifies(at url: URL, frameRate: FrameRate, frameCount: Int, storedFrameCount: Int) -> Bool {
        guard url.pathExtension.lowercased() == "mov", frameRate.numerator > 0, frameRate.denominator > 0,
              (1...2_000_000).contains(frameCount), storedFrameCount == frameCount + 1 else { return false }
        do {
            let file = try MOVAtomFile(url)
            var offset: UInt64 = 0
            var hasMovie = false, hasMedia = false
            for _ in 0..<256 where offset < file.size {
                let atom = try file.nextAtom(at: &offset)
                switch atom.type {
                case "moov":
                    guard !hasMovie else { return false }
                    try verifyPicture(file.payload(atom), rate: frameRate, frames: frameCount, samples: storedFrameCount)
                    hasMovie = true
                case "mdat": hasMedia = hasMedia || !atom.payload.isEmpty
                case "moof": return false
                default: break
                }
            }
            return offset == file.size && hasMovie && hasMedia && file.isUnchanged()
        } catch { return false }
    }

    private static func verifyPicture(_ buffer: MOVAtomBuffer, rate: FrameRate, frames: Int, samples: Int) throws {
        let movie = try buffer.children()
        guard !movie.contains(where: { $0.type == "mvex" }) else { throw MOVTimingError.invalid }
        let movieScale = try buffer.timeScale(of: movie.only("mvhd"))
        let (track, media) = try buffer.pictureTrack(in: movie)
        let mediaScale = try buffer.timeScale(of: media.only("mdhd"))
        let picture = try buffer.children(media.only("minf").payload)
        let table = try buffer.children(picture.only("stbl").payload)
        guard !table.contains(where: { $0.type == "ctts" }) else { throw MOVTimingError.invalid }

        let description = try table.only("stsd")
        var entries = buffer.cursor(in: description.payload)
        guard try entries.u32() == 0, try entries.u32() == 1 else { throw MOVTimingError.invalid }
        let formats = try buffer.children(entries.position..<description.payload.upperBound)
        guard formats.count == 1, proResTypes.contains(formats[0].type) else { throw MOVTimingError.invalid }

        let (mediaTicks, mediaOverflow) = UInt64(mediaScale).multipliedReportingOverflow(by: UInt64(rate.denominator))
        let numerator = UInt64(rate.numerator)
        guard !mediaOverflow, mediaTicks % numerator == 0,
              let sampleDuration = UInt32(exactly: mediaTicks / numerator), sampleDuration > 0 else {
            throw MOVTimingError.invalid
        }
        var timing = buffer.cursor(in: try table.only("stts").payload)
        guard try timing.u32() == 0, try timing.u32() == 1,
              try timing.u32() == samples, try timing.u32() == sampleDuration, timing.remaining == 0 else {
            throw MOVTimingError.invalid
        }
        var sizes = buffer.cursor(in: try table.only("stsz").payload)
        guard try sizes.u32() == 0 else { throw MOVTimingError.invalid }
        let fixedSize = try sizes.u32()
        guard try sizes.u32() == samples, sizes.remaining == (fixedSize == 0 ? samples * 4 : 0) else {
            throw MOVTimingError.invalid
        }
        if fixedSize == 0 {
            while sizes.remaining > 0 {
                guard try sizes.u32() > 0 else { throw MOVTimingError.invalid }
            }
        }
        let edit = try buffer.children(track.only("edts").payload)
        var entry = buffer.cursor(in: try edit.only("elst").payload)
        let version = try entry.u32()
        guard version == 0 || version == 0x01000000, try entry.u32() == 1 else { throw MOVTimingError.invalid }
        let duration = version == 0 ? UInt64(try entry.u32()) : try entry.u64()
        let mediaTime = version == 0 ? UInt64(try entry.u32()) : try entry.u64()
        let (editTicks, editOverflow) = duration.multipliedReportingOverflow(by: numerator)
        let (frameTicks, frameOverflow) = UInt64(movieScale).multipliedReportingOverflow(by: UInt64(rate.denominator))
        guard mediaTime == 0, try entry.u32() == 0x00010000, entry.remaining == 0, !editOverflow, !frameOverflow,
              editTicks % frameTicks == 0, editTicks / frameTicks == UInt64(frames) else { throw MOVTimingError.invalid }
    }

}
#endif

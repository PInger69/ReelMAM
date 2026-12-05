#if os(macOS)
import Darwin
import Foundation
import StradaMAMCore

enum MOVTimingError: Error { case invalid }

struct MOVFileAtom {
    let type: String
    let start: UInt64
    let payload: Range<UInt64>
}

struct MOVAtom {
    let type: String
    let payload: Range<Int>
}

/// Sparse, bounded reads of a regular file. The scanner seeks past media payloads.
final class MOVAtomFile {
    private let handle: FileHandle
    private let initial: stat
    private var readBudget = 24 * 1024 * 1024
    let size: UInt64

    init(_ url: URL) throws {
        let path = url.path.hasPrefix("/var/") ? "/private" + url.path : url.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw MOVTimingError.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size >= 8 else {
            throw MOVTimingError.invalid
        }
        self.handle = handle
        initial = status
        size = UInt64(status.st_size)
    }

    func isUnchanged() -> Bool {
        var status = stat()
        return fstat(handle.fileDescriptor, &status) == 0 && status.st_size == initial.st_size
            && status.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec && status.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec
    }

    private func read(_ range: Range<UInt64>) throws -> Data {
        guard range.upperBound <= size, let length = Int(exactly: range.upperBound - range.lowerBound), length <= readBudget else {
            throw MOVTimingError.invalid
        }
        readBudget -= length
        try handle.seek(toOffset: range.lowerBound)
        guard let bytes = try handle.read(upToCount: length), bytes.count == length else { throw MOVTimingError.invalid }
        return bytes
    }

    func nextAtom(at offset: inout UInt64) throws -> MOVFileAtom {
        let start = offset
        guard start <= size, size - start >= 8 else { throw MOVTimingError.invalid }
        let bytes = try read(start..<(start + 8))
        var header = MOVCursor(bytes, in: 0..<8)
        let length = try header.u32()
        let type = String(decoding: bytes[4..<8], as: UTF8.self)
        var end = start + 8
        let atomSize: UInt64
        switch length {
        case 0: atomSize = size - start
        case 1:
            let extra = try read(end..<(end + 8))
            var extended = MOVCursor(extra, in: 0..<8)
            atomSize = try extended.u64()
            end += 8
        default: atomSize = UInt64(length)
        }
        guard atomSize >= end - start, atomSize <= size - start else { throw MOVTimingError.invalid }
        offset += atomSize
        return MOVFileAtom(type: type, start: start, payload: end..<offset)
    }

    func payload(_ atom: MOVFileAtom) throws -> MOVAtomBuffer {
        MOVAtomBuffer(data: try read(atom.payload))
    }
}

struct MOVCursor {
    private let data: Data
    private let end: Int
    private(set) var position: Int
    var remaining: Int { end - position }

    init(_ data: Data, in range: Range<Int>) {
        self.data = data
        position = range.lowerBound
        end = range.upperBound
    }

    mutating func skip(_ length: Int) throws {
        guard position >= 0, end <= data.count, length >= 0, length <= remaining else { throw MOVTimingError.invalid }
        position += length
    }

    mutating func u32() throws -> UInt32 {
        let start = position
        try skip(4)
        return data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: start, as: UInt32.self)) }
    }

    mutating func u64() throws -> UInt64 {
        let start = position
        try skip(8)
        return data.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: start, as: UInt64.self)) }
    }
}

struct MOVAtomBuffer {
    let data: Data

    func cursor(in range: Range<Int>) -> MOVCursor { MOVCursor(data, in: range) }

    func timeScale(of atom: MOVAtom) throws -> UInt32 {
        var header = cursor(in: atom.payload)
        let version = try header.u32() >> 24
        guard version <= 1 else { throw MOVTimingError.invalid }
        try header.skip(version == 0 ? 8 : 16)
        let scale = try header.u32()
        guard scale > 0 else { throw MOVTimingError.invalid }
        return scale
    }

    func pictureTrack(in moov: [MOVAtom]) throws -> (track: [MOVAtom], media: [MOVAtom]) {
        let pictures = try moov.filter { $0.type == "trak" }.compactMap { atom -> ([MOVAtom], [MOVAtom])? in
            let track = try children(atom.payload)
            let media = try children(track.only("mdia").payload)
            var handler = cursor(in: try media.only("hdlr").payload)
            try handler.skip(8)
            return try handler.u32() == 0x76696465 ? (track, media) : nil // vide
        }
        guard pictures.count == 1 else { throw MOVTimingError.invalid }
        return pictures[0]
    }

    func children(_ range: Range<Int>? = nil) throws -> [MOVAtom] {
        var c = cursor(in: range ?? 0..<data.count)
        var atoms: [MOVAtom] = []
        while c.remaining > 0 {
            let start = c.position
            let length = try c.u32()
            try c.skip(4)
            let type = String(decoding: data[(start + 4)..<(start + 8)], as: UTF8.self)
            let size = length == 1 ? try c.u64() : length == 0 ? UInt64(c.remaining + 8) : UInt64(length)
            let header = c.position - start
            guard size >= header, size - UInt64(header) <= c.remaining else { throw MOVTimingError.invalid }
            let body = c.position
            try c.skip(Int(size) - header)
            atoms.append(MOVAtom(type: type, payload: body..<c.position))
        }
        return atoms
    }
}

enum FragmentedMOVTiming {
    /// FFprobe's `nb_frames` can describe only `moov` for a fragmented recording. Verify the
    /// complete indexed picture with the exact camera cadence before relying on its catalog count.
    static func verifies(at url: URL, frameRate: FrameRate, frameCount: Int, initialFrameCount: Int) -> Bool {
        guard url.pathExtension.lowercased() == "mov", frameRate.numerator > 0, frameRate.denominator > 0,
              (1...2_000_000).contains(frameCount),
              (1..<frameCount).contains(initialFrameCount) else { return false }
        do {
            let file = try MOVAtomFile(url)
            var offset: UInt64 = 0
            var picture: FragmentedPicture?
            var media: [Range<UInt64>] = []
            var atomCount = 0
            while offset < file.size {
                atomCount += 1
                guard atomCount <= 15_000 else { return false }
                let atom = try file.nextAtom(at: &offset)
                switch atom.type {
                case "moov":
                    guard picture == nil else { return false }
                    picture = try FragmentedPicture(buffer: file.payload(atom), rate: frameRate,
                                                    initialCount: initialFrameCount, expectedCount: frameCount)
                case "moof":
                    guard picture != nil else { return false }
                    try picture?.append(file.payload(atom), start: atom.start)
                case "mdat": media.append(atom.payload)
                default: break
                }
            }
            return file.isUnchanged() && picture?.verifies(in: media) == true
        } catch { return false }
    }
}

private struct FragmentedPicture {
    let id: UInt32
    let ticksPerFrame: UInt64
    let expectedCount: Int
    let defaultDuration: UInt32
    let defaultSize: UInt32
    var count: Int
    var sequence: UInt32 = 0
    var ranges: [Range<UInt64>] = []

    init(buffer: MOVAtomBuffer, rate: FrameRate, initialCount: Int, expectedCount: Int) throws {
        let moov = try buffer.children()
        let (trak, mdia) = try buffer.pictureTrack(in: moov)
        var trackHeader = buffer.cursor(in: try trak.only("tkhd").payload)
        let trackVersion = try trackHeader.u32() >> 24
        guard trackVersion <= 1 else { throw MOVTimingError.invalid }
        try trackHeader.skip(trackVersion == 0 ? 8 : 16)
        id = try trackHeader.u32()

        let movieClock = try buffer.timeScale(of: moov.only("mvhd"))
        let mediaClock = try buffer.timeScale(of: mdia.only("mdhd"))
        let (scaled, overflow) = UInt64(mediaClock).multipliedReportingOverflow(by: UInt64(rate.denominator))
        guard !overflow, scaled % UInt64(rate.numerator) == 0, scaled / UInt64(rate.numerator) > 0 else {
            throw MOVTimingError.invalid
        }
        ticksPerFrame = scaled / UInt64(rate.numerator)
        guard ticksPerFrame <= UInt32.max else { throw MOVTimingError.invalid }

        let minf = try buffer.children(mdia.only("minf").payload)
        let stbl = try buffer.children(minf.only("stbl").payload)
        guard stbl.allSatisfy({ $0.type != "ctts" }) else { throw MOVTimingError.invalid }
        var timing = buffer.cursor(in: try stbl.only("stts").payload)
        guard try timing.u32() == 0 else { throw MOVTimingError.invalid }
        let entries = Int(try timing.u32())
        guard timing.remaining == entries * 8 else { throw MOVTimingError.invalid }
        var tabulated = 0
        for _ in 0..<entries {
            let samples = Int(try timing.u32())
            guard try timing.u32() == ticksPerFrame, samples > 0, samples <= initialCount - tabulated else {
                throw MOVTimingError.invalid
            }
            tabulated += samples
        }
        var sizes = buffer.cursor(in: try stbl.only("stsz").payload)
        guard try sizes.u32() == 0 else { throw MOVTimingError.invalid }
        let fixedSize = try sizes.u32()
        guard try sizes.u32() == initialCount, initialCount == tabulated,
              sizes.remaining == (fixedSize == 0 ? initialCount * 4 : 0) else { throw MOVTimingError.invalid }

        if trak.contains(where: { $0.type == "edts" }) {
            let edits = try buffer.children(trak.only("edts").payload)
            var edit = buffer.cursor(in: try edits.only("elst").payload)
            let version = try edit.u32()
            guard version == 0 || version == 0x01000000, try edit.u32() == 1 else { throw MOVTimingError.invalid }
            let duration = version == 0 ? UInt64(try edit.u32()) : try edit.u64()
            let mediaTime = version == 0 ? UInt64(try edit.u32()) : try edit.u64()
            let (durationInMediaUnits, durationOverflow) = duration.multipliedReportingOverflow(by: UInt64(mediaClock))
            let frameInMovieUnits = ticksPerFrame * UInt64(movieClock)
            guard mediaTime == 0, try edit.u32() == 0x00010000, edit.remaining == 0,
                  !durationOverflow, durationInMediaUnits % frameInMovieUnits == 0,
                  [UInt64(initialCount), UInt64(expectedCount)].contains(durationInMediaUnits / frameInMovieUnits) else {
                throw MOVTimingError.invalid
            }
        }

        let mvex = try buffer.children(moov.only("mvex").payload)
        let trackID = id
        let defaults = try mvex.filter { $0.type == "trex" }.compactMap { atom -> (UInt32, UInt32)? in
            var trex = buffer.cursor(in: atom.payload)
            guard try trex.u32() == 0, try trex.u32() == trackID else { return nil }
            try trex.skip(4)
            return (try trex.u32(), try trex.u32())
        }
        guard defaults.count == 1 else { throw MOVTimingError.invalid }
        (defaultDuration, defaultSize) = defaults[0]
        self.expectedCount = expectedCount
        count = initialCount
    }

    mutating func append(_ buffer: MOVAtomBuffer, start: UInt64) throws {
        let moof = try buffer.children()
        var header = buffer.cursor(in: try moof.only("mfhd").payload)
        guard try header.u32() == 0, try header.u32() == sequence + 1 else { throw MOVTimingError.invalid }
        sequence += 1
        let tracks = moof.filter { $0.type == "traf" }
        var found = false
        for (index, track) in tracks.enumerated() {
            let traf = try buffer.children(track.payload)
            var tfhd = buffer.cursor(in: try traf.only("tfhd").payload)
            let flags = try tfhd.u32()
            guard try tfhd.u32() == id else { continue }
            guard !found, flags & ~0x02003b == 0, flags & 1 != 0 || flags & 0x020000 != 0 || index == 0 else {
                throw MOVTimingError.invalid
            }
            found = true
            let base = flags & 1 != 0 ? try tfhd.u64() : start
            if flags & 2 != 0 { try tfhd.skip(4) }
            let duration = flags & 8 != 0 ? try tfhd.u32() : defaultDuration
            let size = flags & 16 != 0 ? try tfhd.u32() : defaultSize
            if flags & 32 != 0 { try tfhd.skip(4) }
            guard tfhd.remaining == 0 else { throw MOVTimingError.invalid }
            if traf.contains(where: { $0.type == "tfdt" }) {
                var tfdt = buffer.cursor(in: try traf.only("tfdt").payload)
                let version = try tfdt.u32()
                guard version == 0 || version == 0x01000000 else { throw MOVTimingError.invalid }
                let decodeTime = version == 0 ? UInt64(try tfdt.u32()) : try tfdt.u64()
                guard decodeTime == UInt64(count) * ticksPerFrame, tfdt.remaining == 0 else { throw MOVTimingError.invalid }
            }
            let previousCount = count
            var next = base
            for run in traf where run.type == "trun" {
                try appendRun(buffer.cursor(in: run.payload), duration: duration, size: size, base: base, next: &next)
            }
            guard count > previousCount else { throw MOVTimingError.invalid }
        }
        guard found else { throw MOVTimingError.invalid }
    }

    private mutating func appendRun(_ cursor: MOVCursor, duration: UInt32, size: UInt32, base: UInt64, next: inout UInt64) throws {
        var run = cursor
        let flags = try run.u32()
        let samples = Int(try run.u32())
        guard flags & ~0x01000f05 == 0, samples > 0, samples <= expectedCount - count else { throw MOVTimingError.invalid }
        if flags & 1 != 0 {
            let delta = Int64(Int32(bitPattern: try run.u32()))
            let (offset, overflow) = Int64(clamping: base).addingReportingOverflow(delta)
            guard base <= Int64.max, !overflow, offset >= 0 else { throw MOVTimingError.invalid }
            next = UInt64(offset)
        }
        if flags & 4 != 0 { try run.skip(4) }
        var length: UInt64 = 0
        for _ in 0..<samples {
            let sampleDuration = flags & 0x100 != 0 ? try run.u32() : duration
            let sampleSize = flags & 0x200 != 0 ? try run.u32() : size
            if flags & 0x400 != 0 { try run.skip(4) }
            if flags & 0x800 != 0, try run.u32() != 0 { throw MOVTimingError.invalid }
            guard sampleDuration == ticksPerFrame, sampleSize > 0 else { throw MOVTimingError.invalid }
            length += UInt64(sampleSize)
        }
        let (end, overflow) = next.addingReportingOverflow(length)
        guard !overflow, run.remaining == 0, (ranges.last?.upperBound ?? 0) <= next else { throw MOVTimingError.invalid }
        ranges.append(next..<end)
        next = end
        count += samples
    }

    func verifies(in media: [Range<UInt64>]) -> Bool {
        guard sequence > 0, count == expectedCount else { return false }
        var current = 0
        for range in ranges {
            while current < media.count, media[current].upperBound <= range.lowerBound { current += 1 }
            guard current < media.count, media[current].lowerBound <= range.lowerBound,
                  media[current].upperBound >= range.upperBound else { return false }
        }
        return true
    }
}

extension [MOVAtom] {
    func only(_ type: String) throws -> MOVAtom {
        let matches = filter { $0.type == type }
        guard matches.count == 1 else { throw MOVTimingError.invalid }
        return matches[0]
    }
}
#endif

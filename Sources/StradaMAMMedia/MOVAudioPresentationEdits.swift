#if os(macOS)
import Darwin
import Foundation

/// FFmpeg's normal MOV mux can combine a leading empty edit with AAC priming
/// and expose samples early. Restore the original edit only on a derived file
/// whose AAC sample table still starts at the original packet origin.
struct MOVAudioPresentationEdits {
    let movieClock: UInt32
    let reservedBytes: Int
    private let delay, active, trim: UInt32
    private let mediaDuration: UInt32
    private let sampleSizes: Data

    private struct Movie {
        let file: MOVAtomFile
        let header: MOVFileAtom
        let buffer: MOVAtomBuffer
        let padding: MOVFileAtom?
        let clock: UInt32
        let movieHeader: MOVAtom
        let tracks: [MOVAtom]

        init(_ url: URL) throws {
            file = try MOVAtomFile(url)
            var offset: UInt64 = 0
            var atoms = [MOVFileAtom]()
            for _ in 0..<256 where offset < file.size { atoms.append(try file.nextAtom(at: &offset)) }
            let movies = atoms.indices.filter { atoms[$0].type == "moov" }
            guard offset == file.size, movies.count == 1, let index = movies.first,
                  atoms.contains(where: { $0.type == "mdat" }), !atoms.contains(where: { $0.type == "moof" }) else {
                throw MOVTimingError.invalid
            }
            header = atoms[index]
            padding = index + 1 < atoms.count && atoms[index + 1].type == "free" &&
                atoms[(index + 1)...].contains(where: { $0.type == "mdat" }) ? atoms[index + 1] : nil
            buffer = try file.payload(header)
            let parts = try buffer.children()
            movieHeader = try parts.only("mvhd")
            clock = try buffer.timeScale(of: movieHeader)
            tracks = parts.filter { $0.type == "trak" }
            guard file.isUnchanged() else { throw MOVTimingError.invalid }
        }

        func audioTrack() throws -> MOVAtom? {
            let audio = try tracks.filter { track in
                let children = try buffer.children(track.payload)
                let media = try buffer.children(children.only("mdia").payload)
                var handler = buffer.cursor(in: try media.only("hdlr").payload)
                try handler.skip(8)
                return try handler.u32() == 0x736f756e // soun
            }
            guard audio.count <= 1 else { throw MOVTimingError.invalid }
            return audio.first
        }
    }

    private struct AAC {
        let mediaDuration: UInt32
        let sizes: Data

        init(_ buffer: MOVAtomBuffer, track: [MOVAtom]) throws {
            let media = try buffer.children(track.only("mdia").payload)
            var mediaHeader = buffer.cursor(in: try media.only("mdhd").payload)
            guard try mediaHeader.u32() == 0 else { throw MOVTimingError.invalid }
            try mediaHeader.skip(8)
            guard try mediaHeader.u32() == 48_000 else { throw MOVTimingError.invalid }
            mediaDuration = try mediaHeader.u32()
            let info = try buffer.children(media.only("minf").payload)
            let table = try buffer.children(info.only("stbl").payload)
            let description = try table.only("stsd")
            var formats = buffer.cursor(in: description.payload)
            guard try formats.u32() == 0, try formats.u32() == 1,
                  try buffer.children(formats.position..<description.payload.upperBound).only("mp4a").type == "mp4a" else {
                throw MOVTimingError.invalid
            }
            let sizeAtom = try table.only("stsz")
            var samples = buffer.cursor(in: sizeAtom.payload)
            guard try samples.u32() == 0 else { throw MOVTimingError.invalid }
            let fixed = try samples.u32(), count = try samples.u32()
            guard count > 0, samples.remaining == (fixed == 0 ? Int(count) * 4 : 0) else { throw MOVTimingError.invalid }
            var timing = buffer.cursor(in: try table.only("stts").payload)
            guard try timing.u32() == 0, try timing.u32() == 1, try timing.u32() == count,
                  try timing.u32() == 1024, timing.remaining == 0, UInt64(mediaDuration) == UInt64(count) * 1024 else {
                throw MOVTimingError.invalid
            }
            sizes = buffer.data.subdata(in: sizeAtom.payload)
        }
    }

    static func read(from url: URL, pictureFrames: Int) throws -> MOVAudioPresentationEdits? {
        let movie = try Movie(url)
        guard let audio = try movie.audioTrack() else { return nil }
        let track = try movie.buffer.children(audio.payload)
        guard track.contains(where: { $0.type == "edts" }) else { return nil }
        let edits = try movie.buffer.children(track.only("edts").payload)
        var edit = movie.buffer.cursor(in: try edits.only("elst").payload)
        guard try edit.u32() == 0 else { throw MOVTimingError.invalid }
        let count = try edit.u32()
        if count == 1 { return nil }
        guard count == 2, movie.clock.isMultiple(of: 24) else { throw MOVTimingError.invalid }
        let delay = try edit.u32()
        guard delay > 0, try edit.u32() == UInt32.max, try edit.u32() == 0x00010000 else { throw MOVTimingError.invalid }
        let active = try edit.u32(), trim = try edit.u32()
        guard active > 0, trim <= Int32.max, try edit.u32() == 0x00010000, edit.remaining == 0,
              UInt64(delay) + UInt64(active) <= UInt32.max else { throw MOVTimingError.invalid }
        let aac = try AAC(movie.buffer, track: track)
        let audioTicks = UInt64(active) * 48_000
        guard audioTicks.isMultiple(of: UInt64(movie.clock)), UInt64(trim) + audioTicks / UInt64(movie.clock) <= aac.mediaDuration else {
            throw MOVTimingError.invalid
        }
        let reserve = max(65_536, movie.buffer.data.count + 32 * pictureFrames + 8192)
        return MOVAudioPresentationEdits(movieClock: movie.clock, reservedBytes: reserve, delay: delay,
                                         active: active, trim: trim, mediaDuration: aac.mediaDuration, sampleSizes: aac.sizes)
    }

    func restore(in staged: URL) throws {
        let movie = try Movie(staged)
        guard movie.clock == movieClock, movie.header.payload.lowerBound == movie.header.start + 8,
              let free = movie.padding, free.payload.lowerBound == free.start + 8,
              let audio = try movie.audioTrack() else { throw MOVTimingError.invalid }
        let b = movie.buffer
        let track = try b.children(audio.payload)
        let aac = try AAC(b, track: track)
        guard aac.mediaDuration == mediaDuration, aac.sizes == sampleSizes else { throw MOVTimingError.invalid }
        let edits = try track.only("edts")
        let edit = try b.children(edits.payload).only("elst")
        var old = b.cursor(in: edit.payload)
        guard try old.u32() == 0, try old.u32() == 1 else { throw MOVTimingError.invalid }
        try old.skip(4)
        guard try old.u32() == 0, try old.u32() == 0x00010000, old.remaining == 0 else { throw MOVTimingError.invalid }

        var data = b.data
        let audioHeader = try track.only("tkhd")
        try Self.setDuration(delay + active, of: audioHeader, offset: 20, in: &data, buffer: b)
        var longest = delay + active
        for trackAtom in movie.tracks where trackAtom.payload != audio.payload {
            let track = try b.children(trackAtom.payload)
            var timing = b.cursor(in: try track.only("tkhd").payload)
            guard try timing.u32() >> 24 == 0 else { throw MOVTimingError.invalid }
            try timing.skip(16)
            longest = max(longest, try timing.u32())
        }
        try Self.setDuration(longest, of: movie.movieHeader, offset: 16, in: &data, buffer: b)

        let extra = 12
        guard free.payload.count >= extra else { throw MOVTimingError.invalid }
        func atomStart(_ atom: MOVAtom) throws -> Int {
            let start = atom.payload.lowerBound - 8
            guard start >= 0 else { throw MOVTimingError.invalid }
            var header = b.cursor(in: start..<(start + 4))
            guard try header.u32() == atom.payload.count + 8 else { throw MOVTimingError.invalid }
            return start
        }
        for atom in [audio, edits] {
            let index = try atomStart(atom)
            data.replaceSubrange(index..<(index + 4), with: Self.word(UInt32(atom.payload.count + 8 + extra)))
        }
        var corrected = Data(Self.word(40)) + Data("elst".utf8)
        [0, 2, delay, UInt32.max, 0x00010000, active, trim, 0x00010000].forEach { corrected.append(contentsOf: Self.word($0)) }
        data.replaceSubrange(try atomStart(edit)..<edit.payload.upperBound, with: corrected)
        let head = Data(Self.word(UInt32(data.count + 8))) + Data("moov".utf8) + data
            + Data(Self.word(UInt32(free.payload.count + 8 - extra))) + Data("free".utf8)

        // Only an unpublished managed derivative is writable. Leave mdat and every
        // recorded chunk offset where the muxer placed them.
        let path = staged.path.hasPrefix("/var/") ? "/private" + staged.path : staged.path
        let fd = open(path, O_RDWR | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw MOVTimingError.invalid }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_size >= 0, UInt64(status.st_size) == movie.file.size, movie.file.isUnchanged() else { throw MOVTimingError.invalid }
        try writer.seek(toOffset: movie.header.payload.lowerBound)
        guard try writer.read(upToCount: b.data.count) == b.data else { throw MOVTimingError.invalid }
        try writer.seek(toOffset: movie.header.start)
        try writer.write(contentsOf: head)
    }

    private static func setDuration(_ duration: UInt32, of atom: MOVAtom, offset: Int, in bytes: inout Data,
                                    buffer: MOVAtomBuffer) throws {
        var header = buffer.cursor(in: atom.payload)
        guard try header.u32() >> 24 == 0, atom.payload.count >= offset + 4 else { throw MOVTimingError.invalid }
        let start = atom.payload.lowerBound + offset
        bytes.replaceSubrange(start..<(start + 4), with: word(duration))
    }

    private static func word(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
         UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }
}
#endif

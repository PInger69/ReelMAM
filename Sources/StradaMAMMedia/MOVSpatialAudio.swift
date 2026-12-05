#if os(macOS)
import CryptoKit
import Darwin
import Foundation

/// Preserves an iPhone's stereo AAC and APAC alternate audio in a staged editorial MOV.
/// FFmpeg copies the raw packets first with input edit lists disabled and space reserved
/// before mdat. Only the staged movie header is rebuilt; all sample offsets stay put.
struct MOVSpatialAudio {
    let movieClock: UInt32
    let reservedBytes: Int
    private let source: Movie
    private let audio: [AudioTrack]
    private let hashes: [SHA256.Digest]

    static func read(from url: URL, pictureFrames: Int) throws -> Self {
        let movie = try Movie(url)
        let tracks = try movie.audioTracks()
        try validateOriginal(tracks, in: movie)
        guard (1...1_000_000).contains(pictureFrames) else { throw MOVTimingError.invalid }
        let reserve = max(65_536, movie.buffer.data.count * 2 + 32 * pictureFrames + 8192)
        return try Self(movieClock: movie.clock, reservedBytes: reserve, source: movie,
                        audio: tracks, hashes: movie.hashes(for: tracks))
    }

    static func matchesDescription(original: URL, output: URL) throws -> Bool {
        let source = try Movie(original)
        let reference = try source.audioTracks()
        try validateOriginal(reference, in: source)
        let target = try Movie(output)
        let candidate = try target.audioTracks()
        return source.clock == target.clock && zip(reference, candidate).allSatisfy {
            $0.id == $1.id && $0.sizes == $1.sizes && $0.metadata == $1.metadata
        }
    }

    func restore(in staged: URL) throws {
        guard staged.standardizedFileURL.path != source.url.standardizedFileURL.path else { throw MOVTimingError.invalid }
        let movie = try Movie(staged)
        let target = try movie.audioTracks()
        guard movie.clock == movieClock, !movie.sameInode(as: source), source.file.isUnchanged(),
              let padding = movie.padding, padding.payload.lowerBound == padding.start + 8,
              movie.header.payload.lowerBound == movie.header.start + 8,
              zip(audio, target).allSatisfy({ $0.id == $1.id && $0.sizes == $1.sizes }),
              try movie.hashes(for: target) == hashes else { throw MOVTimingError.invalid }

        var rewritten = Data()
        var duration: UInt32 = 0
        for part in movie.parts where part.type == "trak" {
            if let index = target.firstIndex(where: { $0.track.payload == part.payload }) {
                duration = max(duration, audio[index].presentationDuration)
            } else {
                duration = max(duration, try movie.trackHeader(part).duration)
            }
        }
        for part in movie.parts {
            if let index = target.firstIndex(where: { $0.track.payload == part.payload }) {
                rewritten.append(try movie.rebuiltTrack(target[index], restoring: audio[index]))
            } else if part.type == "mvhd" {
                var header = try movie.bytes(part)
                guard header.count >= 28, header[8] == 0 else { throw MOVTimingError.invalid }
                header.replaceSubrange(24..<28, with: Self.word(duration))
                rewritten.append(header)
            } else {
                rewritten.append(try movie.bytes(part))
            }
        }
        let freeBytes = Int64(padding.payload.count) + Int64(movie.buffer.data.count) - Int64(rewritten.count)
        guard freeBytes >= 0, let freeBoxSize = UInt32(exactly: freeBytes + 8) else { throw MOVTimingError.invalid }
        let header = try Self.box("moov", rewritten) + Data(Self.word(freeBoxSize)) + Data("free".utf8)
        try movie.writeHeader(header, disallowing: source)
        guard try Self.matchesDescription(original: source.url, output: staged) else { throw MOVTimingError.invalid }
    }

    private static func validateOriginal(_ tracks: [AudioTrack], in movie: Movie) throws {
        let stereo = tracks[0], spatial = tracks[1]
        guard movie.clock == 600, stereo.mediaStart > 0, spatial.mediaStart == 0,
              stereo.presentationDuration == spatial.presentationDuration,
              stereo.metadata["sgpd"] != nil, stereo.metadata["sbgp"] != nil, stereo.metadata["tref"] == nil,
              spatial.metadata["sgpd"] != nil, spatial.metadata["sbgp"] != nil, spatial.metadata["stss"] != nil,
              spatial.hasDecoderConfig,
              spatial.metadata["tref"] == (try box("tref", box("fall", Data(word(stereo.id))))) else {
            throw MOVTimingError.invalid
        }
    }

    private struct AudioTrack {
        let id, presentationDuration, mediaStart: UInt32
        let track, media, info, table: MOVAtom
        let sizes: [UInt32]
        let chunks: [Range<UInt64>]
        let metadata: [String: Data]
        let hasDecoderConfig: Bool
    }

    private struct Movie {
        let url: URL
        let file: MOVAtomFile
        let header, mdat: MOVFileAtom
        let padding: MOVFileAtom?
        let buffer: MOVAtomBuffer
        let clock: UInt32
        let parts: [MOVAtom]
        let identity: stat

        init(_ url: URL) throws {
            self.url = url
            var info = stat()
            guard lstat(Self.path(url), &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw MOVTimingError.invalid }
            identity = info
            file = try MOVAtomFile(url)
            var offset: UInt64 = 0
            var atoms: [MOVFileAtom] = []
            for _ in 0..<256 where offset < file.size { atoms.append(try file.nextAtom(at: &offset)) }
            let movies = atoms.indices.filter { atoms[$0].type == "moov" }
            let media = atoms.filter { $0.type == "mdat" }
            guard offset == file.size, movies.count == 1, let index = movies.first, media.count == 1,
                  !atoms.contains(where: { $0.type == "moof" }), UInt64(info.st_size) == file.size else { throw MOVTimingError.invalid }
            header = atoms[index]
            mdat = media[0]
            padding = index + 1 < atoms.count && atoms[index + 1].type == "free" &&
                atoms[index + 1].payload.upperBound <= media[0].start ? atoms[index + 1] : nil
            buffer = try file.payload(header)
            parts = try buffer.children()
            guard !parts.contains(where: { $0.type == "mvex" }) else { throw MOVTimingError.invalid }
            clock = try buffer.timeScale(of: parts.only("mvhd"))
        }

        func sameInode(as other: Movie) -> Bool {
            identity.st_dev == other.identity.st_dev && identity.st_ino == other.identity.st_ino
        }

        func trackHeader(_ track: MOVAtom) throws -> (id: UInt32, duration: UInt32) {
            var header = buffer.cursor(in: try buffer.children(track.payload).only("tkhd").payload)
            guard try header.u32() >> 24 == 0 else { throw MOVTimingError.invalid }
            try header.skip(8)
            let id = try header.u32()
            try header.skip(4)
            return (id, try header.u32())
        }

        func audioTracks() throws -> [AudioTrack] {
            var result: [AudioTrack] = []
            for track in parts where track.type == "trak" {
                let children = try buffer.children(track.payload)
                let media = try children.only("mdia")
                let mediaParts = try buffer.children(media.payload)
                var handler = buffer.cursor(in: try mediaParts.only("hdlr").payload)
                try handler.skip(8)
                guard try handler.u32() == 0x736f756e else { continue } // soun
                guard result.count < 2 else { throw MOVTimingError.invalid }
                let info = try mediaParts.only("minf")
                let minf = try buffer.children(info.payload)
                let table = try minf.only("stbl")
                let samples = try buffer.children(table.payload)
                let description = try samples.only("stsd")
                var format = buffer.cursor(in: description.payload)
                guard try format.u32() == 0, try format.u32() == 1 else { throw MOVTimingError.invalid }
                let entry = try buffer.children(format.position..<description.payload.upperBound).only(result.isEmpty ? "mp4a" : "apac")
                var audio = buffer.cursor(in: entry.payload)
                guard try audio.u32() == 0, try audio.u32() == 1 else { throw MOVTimingError.invalid }
                let references = try buffer.children(minf.only("dinf").payload).only("dref")
                var reference = buffer.cursor(in: references.payload)
                guard try reference.u32() == 0, try reference.u32() == 1 else { throw MOVTimingError.invalid }
                let links = try buffer.children(reference.position..<references.payload.upperBound)
                guard links.count == 1, ["alis", "url "].contains(links[0].type) else { throw MOVTimingError.invalid }
                var local = buffer.cursor(in: links[0].payload)
                guard try local.u32() == 1, local.remaining == 0 else { throw MOVTimingError.invalid }

                var configured = false
                if entry.type == "apac" {
                    guard try audio.u32() == 0x00020000, entry.payload.count >= 64 else { throw MOVTimingError.invalid }
                    let children = try buffer.children((entry.payload.lowerBound + 64)..<entry.payload.upperBound)
                    configured = children.filter({ $0.type == "dapa" && !$0.payload.isEmpty }).count == 1 &&
                        children.filter({ $0.type == "ngst" && !$0.payload.isEmpty }).count == 1
                }
                var mdhd = buffer.cursor(in: try mediaParts.only("mdhd").payload)
                guard try mdhd.u32() == 0 else { throw MOVTimingError.invalid }
                try mdhd.skip(8)
                guard try mdhd.u32() == 48_000 else { throw MOVTimingError.invalid }
                let mediaDuration = try mdhd.u32()
                let (sizes, chunks) = try sampleLayout(samples, mediaDuration: mediaDuration)
                let edits = try children.only("edts")
                var edit = buffer.cursor(in: try buffer.children(edits.payload).only("elst").payload)
                guard try edit.u32() == 0, try edit.u32() == 1 else { throw MOVTimingError.invalid }
                let presentation = try edit.u32(), trim = try edit.u32()
                let timing = try trackHeader(track)
                guard presentation == timing.duration, presentation > 0, trim <= Int32.max,
                      try edit.u32() == 0x00010000, edit.remaining == 0 else { throw MOVTimingError.invalid }
                var metadata: [String: Data] = [:]
                for atom in (children + samples) where ["tkhd","edts","tref","stsd","sgpd","sbgp","stss"].contains(atom.type) {
                    guard metadata[atom.type] == nil else { throw MOVTimingError.invalid }
                    metadata[atom.type] = try bytes(atom)
                }
                result.append(AudioTrack(id: timing.id, presentationDuration: presentation, mediaStart: trim,
                                         track: track, media: media, info: info, table: table, sizes: sizes,
                                         chunks: chunks, metadata: metadata, hasDecoderConfig: configured))
            }
            guard result.count == 2, result[0].id != result[1].id, file.isUnchanged() else { throw MOVTimingError.invalid }
            return result
        }

        private func sampleLayout(_ table: [MOVAtom], mediaDuration: UInt32) throws -> ([UInt32], [Range<UInt64>]) {
            guard !table.contains(where: { $0.type == "ctts" || $0.type == "stz2" }) else { throw MOVTimingError.invalid }
            var size = buffer.cursor(in: try table.only("stsz").payload)
            guard try size.u32() == 0 else { throw MOVTimingError.invalid }
            let fixed = try size.u32(), count = Int(try size.u32())
            guard (1...1_000_000).contains(count), size.remaining == (fixed == 0 ? count * 4 : 0) else { throw MOVTimingError.invalid }
            let sizes = try (0..<count).map { _ in fixed == 0 ? try size.u32() : fixed }
            guard sizes.allSatisfy({ $0 > 0 }) else { throw MOVTimingError.invalid }
            var duration = buffer.cursor(in: try table.only("stts").payload)
            guard try duration.u32() == 0, try duration.u32() == 1, try duration.u32() == count,
                  try duration.u32() == 1024, duration.remaining == 0, UInt64(count) * 1024 == mediaDuration else { throw MOVTimingError.invalid }
            let offsets = table.filter { ["stco","co64"].contains($0.type) }
            guard offsets.count == 1 else { throw MOVTimingError.invalid }
            var positions = buffer.cursor(in: offsets[0].payload)
            guard try positions.u32() == 0 else { throw MOVTimingError.invalid }
            let chunks = Int(try positions.u32()), wide = offsets[0].type == "co64"
            guard (1...count).contains(chunks), positions.remaining == chunks * (wide ? 8 : 4) else { throw MOVTimingError.invalid }
            var index = buffer.cursor(in: try table.only("stsc").payload)
            guard try index.u32() == 0 else { throw MOVTimingError.invalid }
            let entries = Int(try index.u32())
            guard (1...chunks).contains(entries), index.remaining == entries * 12 else { throw MOVTimingError.invalid }
            var runs: [(first: Int, samples: Int)] = []
            for _ in 0..<entries {
                let first = Int(try index.u32()), samples = Int(try index.u32())
                guard first > (runs.last?.first ?? 0), first <= chunks, (1...count).contains(samples),
                      try index.u32() == 1 else { throw MOVTimingError.invalid }
                runs.append((first, samples))
            }
            guard runs[0].first == 1 else { throw MOVTimingError.invalid }
            var ranges: [Range<UInt64>] = []
            var run = 0, sample = 0
            for chunk in 1...chunks {
                if run + 1 < runs.count, runs[run + 1].first == chunk { run += 1 }
                let n = runs[run].samples
                guard n <= count - sample else { throw MOVTimingError.invalid }
                let bytes = sizes[sample..<(sample + n)].reduce(UInt64(0)) { $0 + UInt64($1) }
                let start = wide ? try positions.u64() : UInt64(try positions.u32())
                let (end, overflow) = start.addingReportingOverflow(bytes)
                guard !overflow, start >= mdat.payload.lowerBound, end <= mdat.payload.upperBound,
                      start >= (ranges.last?.upperBound ?? 0) else { throw MOVTimingError.invalid }
                ranges.append(start..<end)
                sample += n
            }
            guard sample == count else { throw MOVTimingError.invalid }
            return (sizes, ranges)
        }

        func bytes(_ atom: MOVAtom) throws -> Data {
            let start = atom.payload.lowerBound - 8
            guard start >= 0 else { throw MOVTimingError.invalid }
            var size = buffer.cursor(in: start..<(start + 4))
            guard try size.u32() == atom.payload.count + 8 else { throw MOVTimingError.invalid }
            return buffer.data.subdata(in: start..<atom.payload.upperBound)
        }

        func rebuiltTrack(_ track: AudioTrack, restoring original: AudioTrack) throws -> Data {
            let replacement: (String) -> [String: Data] = { level in
                var result: [String: Data] = [:]
                for key in level == "trak" ? ["tkhd","edts","tref"] : ["stsd","sgpd","sbgp","stss"] {
                    result[key] = original.metadata[key] ?? Data()
                }
                return result
            }
            let samples = try replace(track.table, atoms: replacement("stbl"))
            let info = try replace(track.info, atoms: ["stbl": samples])
            let media = try replace(track.media, atoms: ["minf": info])
            return try replace(track.track, atoms: replacement("trak").merging(["mdia": media]) { _, new in new })
        }

        private func replace(_ parent: MOVAtom, atoms: [String: Data]) throws -> Data {
            var replacements = atoms
            var payload = Data()
            for atom in try buffer.children(parent.payload) {
                payload.append(try replacements.removeValue(forKey: atom.type) ?? bytes(atom))
            }
            for key in replacements.keys.sorted() { payload.append(replacements[key]!) }
            return try box(parent.type, payload)
        }

        func hashes(for tracks: [AudioTrack]) throws -> [SHA256.Digest] {
            let input = try openFile(O_RDONLY)
            defer { try? input.close() }
            let hashes = try tracks.map { track in
                var digest = SHA256()
                for range in track.chunks {
                    try input.seek(toOffset: range.lowerBound)
                    var remaining = range.count
                    while remaining > 0 {
                        let length = min(remaining, 1 << 20)
                        try autoreleasepool {
                            guard let data = try input.read(upToCount: length), data.count == length else { throw MOVTimingError.invalid }
                            digest.update(data: data)
                        }
                        remaining -= length
                    }
                }
                return digest.finalize()
            }
            guard file.isUnchanged() else { throw MOVTimingError.invalid }
            return hashes
        }

        func writeHeader(_ data: Data, disallowing original: Movie) throws {
            guard !sameInode(as: original), identity.st_nlink == 1, let padding,
                  data.count <= padding.payload.upperBound - header.start, file.isUnchanged() else { throw MOVTimingError.invalid }
            let output = try openFile(O_RDWR)
            defer { try? output.close() }
            try output.seek(toOffset: header.payload.lowerBound)
            guard try output.read(upToCount: buffer.data.count) == buffer.data else { throw MOVTimingError.invalid }
            try output.seek(toOffset: header.start)
            try output.write(contentsOf: data)
            try output.synchronize()
        }

        private func openFile(_ mode: Int32) throws -> FileHandle {
            let fd = open(Self.path(url), mode | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw MOVTimingError.invalid }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var current = stat()
            guard fstat(fd, &current) == 0, current.st_mode & S_IFMT == S_IFREG,
                  current.st_dev == identity.st_dev, current.st_ino == identity.st_ino,
                  current.st_size == identity.st_size, current.st_nlink == identity.st_nlink,
                  current.st_mtimespec.tv_sec == identity.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == identity.st_mtimespec.tv_nsec else { throw MOVTimingError.invalid }
            return handle
        }

        private static func path(_ url: URL) -> String {
            url.path.hasPrefix("/var/") ? "/private" + url.path : url.path
        }
    }

    private static func box(_ type: String, _ payload: Data) throws -> Data {
        guard type.utf8.count == 4, let size = UInt32(exactly: payload.count + 8) else { throw MOVTimingError.invalid }
        return Data(word(size)) + Data(type.utf8) + payload
    }

    private static func word(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
         UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }
}
#endif

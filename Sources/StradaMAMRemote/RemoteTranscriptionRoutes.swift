#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore

extension RemoteAPI {
    func transcriptSegments(for id: String) throws -> [TranscriptSegment] {
        try catalog.db.read { db in
            try TranscriptSegment.fetchAll(db, sql: """
                SELECT s.id,s.assetID,s.startSeconds,s.endSeconds,s.text,s.speakerPersonID,
                       COALESCE(p.name,s.speaker) AS speaker FROM transcriptSegment s
                LEFT JOIN person p ON p.id=s.speakerPersonID WHERE s.assetID=? ORDER BY s.startSeconds,s.id
                """, arguments: [id])
        }
    }

    /// What is said in a clip. A camera A, B or C clip with no words of its own has those of the recording made beside it,
    /// at the clip's times. Each line still belongs to the recording, so naming its speaker names it everywhere.
    func dialogue(for asset: Asset) throws -> (lines: [TranscriptSegment], recording: Asset?) {
        let own = try transcriptSegments(for: asset.id)
        guard own.isEmpty, let match = try spokenMaster(for: asset) else { return (own, nil) }
        let length = asset.durationSeconds
        let lines = try transcriptSegments(for: match.audio.id).compactMap { line -> TranscriptSegment? in
            var line = line
            line.startSeconds += match.offset
            line.endSeconds += match.offset
            guard line.endSeconds > 0, line.startSeconds < length else { return nil }
            line.startSeconds = max(0, line.startSeconds)
            line.endSeconds = min(length, line.endSeconds)
            return line
        }
        return (lines, match.audio)
    }

    /// The first of a clip's recordings, in the player's order, in which someone speaks during the clip.
    private func spokenMaster(for asset: Asset) throws -> MasterAudio.Match? {
        try firstSpoken(try masterAudio(for: asset), during: asset)
    }

    private func firstSpoken(_ matches: [MasterAudio.Match], during asset: Asset) throws -> MasterAudio.Match? {
        try matches.first { match in
            try catalog.db.read { db in
                try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM transcriptSegment WHERE assetID=? AND endSeconds>? AND startSeconds<?)
                    """, arguments: [match.audio.id, -match.offset, asset.durationSeconds - match.offset]) ?? false
            }
        }
    }

    /// Search results, with every line found in a recording also given for the camera clips that take their words from it.
    func searchDialogue(_ query: String, limit: Int) throws -> (castName: String?, hits: [SearchHit]) {
        let found = try catalog.searchResults(query, limit: limit)
        let heard = Set(found.hits.filter { $0.kind == .transcript }.map(\.assetID))
        guard let activeProject, let projects, !heard.isEmpty else { return found }
        let folders = try projects.sources(activeProject.id).map { $0.path == "/" ? "/" : $0.path + "/" }
        let days = try catalog.db.read { db in
            Set(try String.fetchAll(db, sql: "SELECT sourcePath FROM asset WHERE mediaKind='Audio' AND id IN (\(heard.map { _ in "?" }.joined(separator: ",")))",
                                    arguments: StatementArguments(heard)).compactMap(MasterAudio.dayFolder(ofRecording:)))
        }
        var clips: [String: [(id: String, offset: Double, length: Double)]] = [:]
        // Read once for the day, however many cameras rolled.
        for day in days {
            let recordings = try MasterAudio.recordings(ofDay: day, in: catalog)
                .filter { recording in folders.contains { recording.audio.sourcePath.hasPrefix($0) } }
            let corrections = try catalog.clockCorrections(under: day)
            let silent = try catalog.db.read { db in
                try Asset.fetchAll(db, sql: """
                    SELECT * FROM asset a WHERE sourcePath>=? AND sourcePath<? AND mediaKind='Video'
                        AND NOT EXISTS(SELECT 1 FROM transcriptSegment t WHERE t.assetID=a.id) ORDER BY sourcePath
                    """, arguments: [day, day.dropLast() + "0"])   // "0" follows "/", so this is everything in the folder.
            }
            for clip in silent {
                let matches = MasterAudio.matches(for: clip, correction: corrections[clip.id], among: recordings)
                guard let match = try firstSpoken(matches, during: clip) else { continue }
                clips[match.audio.id, default: []].append((clip.id, match.offset, clip.durationSeconds))
            }
        }
        guard !clips.isEmpty else { return found }
        let hits = found.hits.flatMap { hit -> [SearchHit] in
            guard hit.kind == .transcript, let time = hit.timeSeconds, let under = clips[hit.assetID] else { return [hit] }
            return [hit] + under.compactMap { clip in
                var there = hit
                there.assetID = clip.id
                there.timeSeconds = time + clip.offset
                return (0..<clip.length).contains(time + clip.offset) ? there : nil
            }
        }
        return (found.castName, hits)
    }

    /// The clip's own progress, or where its words came from once it has none of its own to wait for.
    func transcriptionStatus(for asset: Asset, dialogue: (lines: [TranscriptSegment], recording: Asset?)) throws -> RemoteTranscriptionStatus? {
        let own = try transcriptionStatus(for: asset, hasTranscript: dialogue.recording == nil && !dialogue.lines.isEmpty)
        guard let recording = dialogue.recording, own?.state != "queued", own?.state != "running" else { return own }
        return RemoteTranscriptionStatus(state: "completed", detail: "From master audio " + recording.fileName + ".")
    }

    private func transcriptionStatus(for asset: Asset, hasTranscript: Bool) throws -> RemoteTranscriptionStatus? {
        guard let activeProject, let projects, asset.mediaKind == .video || asset.mediaKind == .audio else { return nil }
        if let status = try projects.transcription.clipStatus(projectID: activeProject.id, assetID: asset.id) {
            return RemoteTranscriptionStatus(state: status.state, detail: status.detail)
        }
        if hasTranscript { return RemoteTranscriptionStatus(state: "completed", detail: nil) }
        guard asset.mediaKind == .video else { return nil }
        if asset.audioChannels <= 0 { return RemoteTranscriptionStatus(state: "noAudio", detail: nil) }
        let registered = try catalog.proxies(forAsset: asset.id).contains { $0.status == .ready && $0.mismatch == nil }
        return RemoteTranscriptionStatus(state: "waiting", detail: registered
            ? "Waiting for the transcription worker." : "Waiting for a verified proxy.")
    }

    func transcriptionRoute(id: String, resource: String, request: HTTPRequest) throws -> HTTPResponse {
        guard request.method == "GET" || request.method == "HEAD" else {
            return .error(405, "use GET", extra: [("Allow", "GET, HEAD")])
        }
        guard activeProject != nil, let asset = try catalog.asset(id: id),
              asset.mediaKind == .video || asset.mediaKind == .audio,
              try catalog.recoveredClip(forPartialID: id) == nil else {
            return .error(404, "Clip unavailable")
        }
        let dialogue = try dialogue(for: asset), segments = dialogue.lines
        if resource == "transcription" {
            struct Reply: Encodable {
                let state: String
                let detail: String?
                let transcript: [TranscriptSegment]
            }
            guard let status = try transcriptionStatus(for: asset, dialogue: dialogue) else {
                return .error(404, "Transcript unavailable")
            }
            var response = json(Reply(state: status.state, detail: status.detail, transcript: segments))
            if request.method == "HEAD" { response.body = .headOnly(length: response.body.length) }
            return response
        }

        if resource.hasPrefix("transcript.") {
            let word = resource == "transcript.docx"
            guard !segments.isEmpty else { return .error(404, "Transcript unavailable") }
            let document = TranscriptDocument(asset: asset, project: activeProject?.name ?? "", recording: dialogue.recording?.fileName, lines: segments)
            guard let data = word ? document.word() : document.pdf() else { return .error(500, "The transcript could not be laid out.") }
            let name = Self.safeName((asset.fileName as NSString).deletingPathExtension) + " Transcript." + (word ? "docx" : "pdf")
            return HTTPResponse(status: 200, headers: [
                ("Content-Type", word ? "application/vnd.openxmlformats-officedocument.wordprocessingml.document" : "application/pdf"),
                ("Cache-Control", "private, no-store"),
                ("X-Content-Type-Options", "nosniff"),
                ("Content-Disposition", "attachment; filename=\"\(name)\""),
            ], body: request.method == "HEAD" ? .headOnly(length: UInt64(data.count)) : .data(data))
        }

        let vtt = resource == "captions.vtt"
        let cues = captionCues(for: asset, from: segments, escapingVTT: vtt)
        guard !cues.isEmpty else { return .error(404, "Captions unavailable") }
        let text = vtt ? CaptionBuilder.webVTT(cues) : CaptionBuilder.srt(cues)
        let data = Data(text.utf8)
        var headers = [
            ("Content-Type", vtt ? "text/vtt; charset=utf-8" : "application/x-subrip; charset=utf-8"),
            ("Cache-Control", "private, no-store"),
            ("X-Content-Type-Options", "nosniff"),
        ]
        if !vtt {
            let base = (asset.fileName as NSString).deletingPathExtension
            headers.append(("Content-Disposition", "attachment; filename=\"\(Self.safeName(base)).srt\""))
        }
        let body: HTTPBody = request.method == "HEAD" ? .headOnly(length: UInt64(data.count)) : .data(data)
        return HTTPResponse(status: 200, headers: headers, body: body)
    }

    private func captionCues(for asset: Asset, from segments: [TranscriptSegment], escapingVTT: Bool) -> [TranscriptSegment] {
        let endLimit = min(asset.durationSeconds, Double(Int.max / 2000))
        guard endLimit.isFinite, endLimit > 0 else { return [] }
        return segments.compactMap { original in
            guard original.startSeconds.isFinite, original.endSeconds.isFinite,
                  original.startSeconds >= 0, original.startSeconds < endLimit else { return nil }
            var cue = original
            cue.endSeconds = min(cue.endSeconds, endLimit)
            guard (cue.endSeconds * 1000).rounded() > (cue.startSeconds * 1000).rounded() else { return nil }
            // Dialogue stays cue text even if it includes newlines or a fragment that looks like VTT markup.
            let singleLine = cue.text.components(separatedBy: .controlCharacters).joined(separator: " ")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !singleLine.isEmpty else { return nil }
            cue.text = escapingVTT ? singleLine.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") : singleLine
            return cue
        }
    }
}
#endif

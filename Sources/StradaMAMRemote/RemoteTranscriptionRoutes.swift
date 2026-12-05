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

    func transcriptionStatus(for asset: Asset, hasTranscript: Bool) throws -> RemoteTranscriptionStatus? {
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
        let segments = try transcriptSegments(for: id)
        if resource == "transcription" {
            struct Reply: Encodable {
                let state: String
                let detail: String?
                let transcript: [TranscriptSegment]
            }
            guard let status = try transcriptionStatus(for: asset, hasTranscript: !segments.isEmpty) else {
                return .error(404, "Transcript unavailable")
            }
            var response = json(Reply(state: status.state, detail: status.detail, transcript: segments))
            if request.method == "HEAD" { response.body = .headOnly(length: response.body.length) }
            return response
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

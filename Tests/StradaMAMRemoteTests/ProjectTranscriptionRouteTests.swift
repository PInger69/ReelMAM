#if os(macOS)
import AppKit
import Foundation
import PDFKit
import StradaMAMCore
import Testing
@testable import StradaMAMRemote

@Suite struct ProjectTranscriptionRouteTests {
    @Test func transcriptPagesRunLinesTogetherAndKeepSourceTimecode() throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let owner = try fixture.user("producer@pages.test"), token = try fixture.token(owner)
        let project = try fixture.projects.create(name: "Pages", customer: ""), catalog = try fixture.projects.catalog(project.id)
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        let asset = try catalog.save(Asset(sourcePath: "/offline/Interview.mov", width: 320, height: 180, frameRate: .fps24, durationFrames: 24 * 7200,
                                           startTimecodeFrames: 24 * 3600, audioChannels: 2))
        let path = "/v1/p/\(project.id)/assets/\(asset.id)/transcript."
        #expect(fixture.request(path + "pdf", token: token).status == 404)
        func line(_ from: Double, _ to: Double, _ text: String, _ speaker: String? = nil) -> TranscriptSegment {
            TranscriptSegment(assetID: asset.id, startSeconds: from, endSeconds: to, text: text, speaker: speaker)
        }
        let start = [line(0, 2, "The harbour"), line(2.5, 4, "was quiet."), line(9, 10, "Then a bell."), line(10, 12, "Who rang it?", "Ana")]
        let paragraphs = TranscriptDocument.paragraphs(start)
        #expect(paragraphs == [.init(start: 0, speaker: nil, text: "The harbour was quiet."), .init(start: 9, speaker: nil, text: "Then a bell."),
                               .init(start: 10, speaker: "Ana", text: "Who rang it?")])
        // Unbroken talk still becomes paragraphs of a readable length.
        let talk = (0..<900).map { line(20 + Double($0) * 4, 24 + Double($0) * 4, "Sentence number \($0) of a long interview.") }
        #expect(TranscriptDocument.paragraphs(talk).allSatisfy { $0.text.count < 300 && $0.text.hasSuffix(".") })
        try catalog.replaceTranscript(assetID: asset.id, with: start + talk)

        func data(_ kind: String) throws -> Data {
            let reply = fixture.request(path + kind, token: token)
            #expect(reply.status == 200)
            #expect(reply.header("Content-Disposition") == "attachment; filename=\"Interview Transcript.\(kind)\"")
            guard case let .data(data) = reply.body else { return Data() }
            return data
        }
        let pdf = try #require(PDFDocument(data: data("pdf")))
        #expect(pdf.pageCount > 5)
        // Words read back from a page break wherever its lines do.
        func words(_ page: Int) throws -> String {
            try #require(pdf.page(at: page)?.string).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let first = try words(0), last = try words(pdf.pageCount - 1)
        for part in ["Interview.mov", "01:00:09:00", "Ana: Who rang it?"] { #expect(first.contains(part), "\(first.prefix(500))") }
        #expect(last.contains("Sentence number 899 of a long") && last.contains("Page \(pdf.pageCount) of \(pdf.pageCount)"))
        let word = try NSAttributedString(data: data("docx"), options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
        #expect(word.contains("The harbour was quiet.") && word.contains("Sentence number 899 of a long interview."))
        #expect(fixture.request(path + "pdf").status == 401)
    }

    @Test func projectCaptionsExposeTimedTextAndSearchHitsOnlyToMembers() throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let owner = try fixture.user("producer@captions.test")
        let viewer = try fixture.user("reviewer@captions.test")
        let stranger = try fixture.user("elsewhere@captions.test")
        let ownerToken = try fixture.token(owner)
        let viewerToken = try fixture.token(viewer)
        let strangerToken = try fixture.token(stranger)
        let project = try fixture.projects.create(name: "Dialogue", customer: "")
        let other = try fixture.projects.create(name: "Other", customer: "")
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        try fixture.users.assignOwner(userID: stranger.id, projectID: other.id)
        let invite = try fixture.users.invite(projectID: project.id, by: owner.id, email: viewer.email, role: "viewer")
        _ = try fixture.users.accept(invite: invite, userID: viewer.id)

        let catalog = try fixture.projects.catalog(project.id)
        let asset = try catalog.save(Asset(sourcePath: fixture.root.appendingPathComponent("Interview.mov").path,
                                           width: 320, height: 180, frameRate: .fps24, durationFrames: 120, audioChannels: 2))
        let segments = [
            TranscriptSegment(assetID: asset.id, startSeconds: 1.25, endSeconds: 2.75, text: "Hello & <camera>\nsecond line"),
            TranscriptSegment(assetID: asset.id, startSeconds: 4, endSeconds: 6, text: "End of clip"),
        ]
        let clip = "/v1/p/\(project.id)/assets/\(asset.id)"
        let original = fixture.request(clip + "/transcription", token: viewerToken)
        #expect(original.status == 200)
        #expect(fixture.request(clip + "/captions.vtt", token: viewerToken).status == 404)
        try catalog.replaceTranscript(assetID: asset.id, with: segments)

        func data(_ response: HTTPResponse) throws -> Data {
            let check1 = response.status == 200  // a local keeps #require compiling with older Xcode
            try #require(check1)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return data
        }
        let detail = try JSONDecoder().decode(RemoteAssetDetail.self, from: data(fixture.request(clip, token: viewerToken)))
        #expect(detail.transcript.map(\.text) == segments.map(\.text))
        #expect(detail.transcription?.state == "completed")
        let vtt = fixture.request(clip + "/captions.vtt", token: viewerToken)
        #expect(vtt.header("Content-Type") == "text/vtt; charset=utf-8")
        let captions = try String(decoding: data(vtt), as: UTF8.self)
        #expect(captions.hasPrefix("WEBVTT\n\n00:00:01.250 --> 00:00:02.750"))
        #expect(captions.contains("Hello &amp; &lt;camera&gt; second line"))
        #expect(captions.contains("00:00:04.000 --> 00:00:05.000"))
        let head = fixture.request(clip + "/captions.vtt", token: viewerToken, method: "HEAD")
        guard case let .headOnly(length) = head.body else { Issue.record("Expected HEAD with the cue file length"); return }
        #expect(length == vtt.body.length)
        let srt = fixture.request(clip + "/captions.srt", token: viewerToken)
        #expect(srt.header("Content-Disposition") == "attachment; filename=\"Interview.srt\"")
        #expect(try String(decoding: data(srt), as: UTF8.self).contains("00:00:01,250 --> 00:00:02,750"))

        let search = fixture.request("/v1/p/\(project.id)/search", token: viewerToken, query: ["q": "camera"])
        let hits = try JSONDecoder().decode([RemoteSearchHit].self, from: data(search))
        #expect(hits.contains { $0.assetID == asset.id && $0.kind == "transcript" && $0.timeSeconds == 1.25 })
        #expect(fixture.request(clip + "/captions.vtt", token: strangerToken).status == 403)
        #expect(fixture.request(clip + "/transcription").status == 401)
        #expect(fixture.request("/v1/p/\(other.id)/assets/\(asset.id)/captions.vtt", token: strangerToken).status == 404)
        #expect(fixture.request(clip + "/transcription", token: ownerToken, method: "POST").status == 405)
    }
}
#endif

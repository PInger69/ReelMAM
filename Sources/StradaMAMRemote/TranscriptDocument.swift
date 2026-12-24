#if os(macOS)
import AppKit
import CoreText
import Foundation
import StradaMAMCore

/// A clip's dialogue laid out for reading and marking up away from the player: a paged PDF, or Word for editing.
struct TranscriptDocument {
    struct Paragraph: Equatable {
        var start: Double
        var speaker: String?
        var text: String
    }

    let asset: Asset
    let project: String
    let recording: String?
    let paragraphs: [Paragraph]

    init(asset: Asset, project: String, recording: String?, lines: [TranscriptSegment]) {
        self.asset = asset
        self.project = project
        self.recording = recording
        paragraphs = Self.paragraphs(lines)
    }

    /// Caption-sized lines read badly on a page. They run on until the speaker changes, someone pauses,
    /// or a sentence ends in an already full paragraph.
    static func paragraphs(_ lines: [TranscriptSegment]) -> [Paragraph] {
        var result: [Paragraph] = [], end = 0.0
        for line in lines {
            let text = line.text.components(separatedBy: .controlCharacters).joined(separator: " ")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty else { continue }
            if let last = result.last, last.speaker == line.speaker, line.startSeconds - end < 2, last.text.count < 600,
               !(last.text.count >= 200 && ".?!".contains(last.text.last ?? " ")) {
                result[result.count - 1].text += " " + text
            } else {
                result.append(.init(start: line.startSeconds, speaker: line.speaker, text: text))
            }
            end = max(end, line.endSeconds)
        }
        return result
    }

    /// Source timecode for a picture; time from the start for sound, which has none.
    func time(_ seconds: Double) -> String {
        if asset.mediaKind == .video { return asset.timecode(atFrame: asset.frameRate.frames(forSeconds: seconds)).description }
        let whole = Int(max(0, seconds))
        return String(format: "%02d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
    }

    private var body: NSAttributedString {
        func style(_ change: (NSMutableParagraphStyle) -> Void) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            change(style)
            return style
        }
        let plain = NSFont(name: "Helvetica", size: 11) ?? .systemFont(ofSize: 11)
        let bold = NSFont(name: "Helvetica-Bold", size: 11) ?? .boldSystemFont(ofSize: 11)
        let title = NSFont(name: "Helvetica-Bold", size: 17) ?? .boldSystemFont(ofSize: 17)
        let code = NSFont(name: "Menlo-Regular", size: 9) ?? .monospacedSystemFont(ofSize: 9, weight: .regular)
        let result = NSMutableAttributedString()
        func add(_ text: String, _ font: NSFont, _ paragraph: NSParagraphStyle) {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: paragraph]))
        }
        add(asset.fileName + "\n", title, style { $0.paragraphSpacing = 6 })
        var facts = [project, asset.mediaKind == .video ? "Starts at " + time(0) : nil, "Length " + Self.length(asset.durationSeconds)]
        if let recording { facts.append("Dialogue from master audio " + recording) }
        add(facts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  ") + "\n", plain, style { $0.paragraphSpacing = 3 })
        add("Machine transcript. Check names and wording against the clip.\n", plain, style { $0.paragraphSpacing = 18 })
        let entry = style {
            $0.tabStops = [NSTextTab(textAlignment: .left, location: 84)]
            $0.headIndent = 84
            $0.lineSpacing = 3
            $0.paragraphSpacing = 9
        }
        for (index, paragraph) in paragraphs.enumerated() {
            add(time(paragraph.start) + "\t", code, entry)
            if let speaker = paragraph.speaker, !speaker.isEmpty { add(speaker + ": ", bold, entry) }
            add(paragraph.text + (index == paragraphs.count - 1 ? "" : "\n"), plain, entry)
        }
        return result
    }

    private static func length(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        return String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
    }

    func word() -> Data? {
        let text = body
        return try? text.data(from: NSRange(location: 0, length: text.length),
                              documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML,
                                                   .paperSize: NSSize(width: 612, height: 792),
                                                   .leftMargin: 72, .rightMargin: 72, .topMargin: 72, .bottomMargin: 72])
    }

    /// US Letter with a wide right margin for notes, and the clip's name and page number at the foot.
    func pdf() -> Data? {
        let data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &page, nil) else { return nil }
        let setter = CTFramesetterCreateWithAttributedString(body), length = body.length
        let area = CGPath(rect: CGRect(x: 60, y: 66, width: 432, height: 666), transform: nil)
        var frames: [CTFrame] = [], from = 0
        while from < length {
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: from, length: 0), area, nil)
            let shown = CTFrameGetVisibleStringRange(frame).length
            guard shown > 0 else { return nil }
            frames.append(frame)
            from += shown
        }
        for (index, frame) in frames.enumerated() {
            context.beginPDFPage(nil)
            CTFrameDraw(frame, context)
            let foot = NSAttributedString(string: "\(asset.fileName)  ·  Page \(index + 1) of \(frames.count)",
                                          attributes: [.font: NSFont(name: "Helvetica", size: 8.5) ?? .systemFont(ofSize: 8.5)])
            context.textPosition = CGPoint(x: 60, y: 40)
            CTLineDraw(CTLineCreateWithAttributedString(foot), context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }
}
#endif

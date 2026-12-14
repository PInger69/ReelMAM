#if os(macOS) && canImport(Speech)
import Foundation
import Speech
import StradaMAMCore
import Testing
@testable import StradaMAMAI

@Suite
struct OnDeviceSpeechFixtureTests {
    /// Opt-in speech test for the synthesized lighthouse dialogue fixture.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_SPOKEN_LIGHTHOUSE_FIXTURE"] != nil))
    func transcribesSyntheticClipIntoTimedCaptionFormats() async throws {
        guard #available(macOS 26.0, *) else { return }
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["SAM_SPOKEN_LIGHTHOUSE_FIXTURE"])
        let before = SFSpeechRecognizer.authorizationStatus()
        let locale = Locale(identifier: "en-US")
        try await Transcriber.prepareOnDevice(locale: locale, requestPermission: false)
        let transcription = try await Transcriber.transcribe(mediaURL: URL(fileURLWithPath: path), assetID: newID(),
                                                             locale: locale, onDeviceOnly: true)
        #expect(transcription.failedStretches == 0)
        #expect(transcription.segments.count == 3)
        let text = transcription.segments.map(\.text).joined(separator: " ").lowercased()
        #expect(text.contains("yellow lighthouse"))
        #expect(text.contains("opening scene"))
        #expect(text.contains("hear the ocean"))
        #expect(transcription.segments.allSatisfy { $0.startSeconds >= 0 && $0.endSeconds > $0.startSeconds })
        #expect(zip(transcription.segments, transcription.segments.dropFirst()).allSatisfy {
            $0.endSeconds <= $1.startSeconds + 0.001
        })
        #expect(SFSpeechRecognizer.authorizationStatus() == before)
        let vtt = CaptionBuilder.webVTT(transcription.segments)
        let srt = CaptionBuilder.srt(transcription.segments)
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
        #expect(srt.hasPrefix("1\n00:"))
        if let output = environment["SAM_SPEECH_FIXTURE_EXPORT"] {
            let directory = URL(fileURLWithPath: output, isDirectory: true)
            try vtt.write(to: directory.appendingPathComponent("FixtureSpeech.vtt"), atomically: true, encoding: .utf8)
            try srt.write(to: directory.appendingPathComponent("FixtureSpeech.srt"), atomically: true, encoding: .utf8)
        }
    }
}
#endif

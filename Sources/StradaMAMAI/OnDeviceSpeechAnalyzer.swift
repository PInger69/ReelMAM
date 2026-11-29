// SpeechAnalyzer comes with the macOS 26 SDK (Xcode 26, Swift 6.2). Built with an older SDK, the
// stand-in at the end of this file is used and transcription falls back to SFSpeechRecognizer.
#if os(macOS) && canImport(Speech) && canImport(AVFoundation) && compiler(>=6.2)
import AVFoundation
import CoreMedia
import Foundation
import Speech
import StradaMAMCore

/// Uses Apple's local speech model without the legacy server recognition authorization.
@available(macOS 26.0, *)
enum OnDeviceSpeechAnalyzer {
    /// True when this build includes Apple's on-device speech model.
    static let isBuilt = true

    static func prepare(locale: Locale) async throws {
        let transcriber = try await makeTranscriber(locale: locale)
        if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await installation.downloadAndInstall()
        }
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw AnalysisError.speechUnavailable
        }
    }

    static func transcribe(samplesFile: URL, locale: Locale, vocabulary: [String] = []) async throws -> [TimedWord] {
        try Task.checkCancellation()
        let transcriber = try await makeTranscriber(locale: locale)
        let input = try AVAudioFile(forReading: samplesFile)
        let analyzer = SpeechAnalyzer(modules: [transcriber],
                                      options: .init(priority: .utility, modelRetention: .whileInUse))
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings = [.general: vocabulary]
            try await analyzer.setContext(context)
        }

        let results = Task {
            var words: [TimedWord] = []
            for try await result in transcriber.results where result.isFinal {
                words.append(contentsOf: timedWords(from: result))
            }
            return words
        }

        do {
            return try await withTaskCancellationHandler {
                if let end = try await analyzer.analyzeSequence(from: input) {
                    try await analyzer.finalizeAndFinish(through: end)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                try Task.checkCancellation()
                return try await results.value
            } onCancel: {
                results.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static func makeTranscriber(locale: Locale) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable,
              let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AnalysisError.speechUnavailable
        }
        return SpeechTranscriber(locale: supportedLocale, transcriptionOptions: [], reportingOptions: [],
                                 attributeOptions: [.audioTimeRange])
    }

    private static func timedWords(from result: SpeechTranscriber.Result) -> [TimedWord] {
        var words: [TimedWord] = []
        var prefix = ""
        let text = result.text
        for run in text.runs {
            let fragment = String(text[run.range].characters)
            guard !fragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let range = run.audioTimeRange, let word = timedWord(prefix + fragment, in: range) {
                words.append(word)
                prefix = ""
            } else if let last = words.indices.last {
                words[last].text += fragment
            } else {
                prefix += fragment
            }
        }
        if words.isEmpty, let word = timedWord(String(text.characters), in: result.range) { return [word] }
        return words
    }

    private static func timedWord(_ text: String, in range: CMTimeRange) -> TimedWord? {
        let start = range.start.seconds
        let duration = range.duration.seconds
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard start.isFinite, start >= 0, duration.isFinite, duration > 0, !content.isEmpty else { return nil }
        return TimedWord(text: content, startSeconds: start, durationSeconds: duration)
    }
}
#endif

#if os(macOS) && canImport(Speech) && canImport(AVFoundation) && !compiler(>=6.2)
import Foundation
import StradaMAMCore

/// Stand-in for builds made with an SDK older than macOS 26: never used, since `isBuilt` is false.
@available(macOS 26.0, *)
enum OnDeviceSpeechAnalyzer {
    static let isBuilt = false

    static func prepare(locale: Locale) async throws {
        throw AnalysisError.speechUnavailable
    }

    static func transcribe(samplesFile: URL, locale: Locale, vocabulary: [String] = []) async throws -> [TimedWord] {
        throw AnalysisError.speechUnavailable
    }
}
#endif

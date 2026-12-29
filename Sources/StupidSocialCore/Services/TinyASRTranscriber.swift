@preconcurrency import AVFoundation
import Foundation
import StupidChatKit
import TinyASR

/// Transcribes voice messages with tinyasr (https://github.com/dkaraush/tinyasr), on the device, in the languages the
/// user added in Settings. It hears which language a message is in; one that isn't among them is left to the system's
/// transcriber.
@MainActor
public final class TinyASRTranscriber: ChatVoiceTranscribing {
    private let store: VoiceLanguageStore

    /// Below this the language is a guess, and the transcript would be fluent nonsense in the wrong one: a FLEURS clip
    /// of Afrikaans taken for English scored 0.05, clips heard right 0.14 and up (measured 2026-12-29, 18 clips).
    nonisolated static let heardEnough: Float = 0.1

    public init(store: VoiceLanguageStore = .shared) {
        self.store = store
    }

    public var languages: [Locale] {
        store.installed.map(\.locale)
    }

    public func transcribe(fileURL: URL, language: Locale?) async throws -> ChatTranscript? {
        let installed = store.installed
        let chosen: VoiceLanguage
        if let language {
            guard let match = installed.first(where: { $0.locale.identifier == language.identifier }) else { return nil }
            chosen = match
        } else {
            // The languages the system would try are candidates too, so a message in one of those is left to it rather
            // than taken for the nearest installed language.
            var candidates = installed.map(\.spokenCode)
            if #available(iOS 26, *) {
                candidates += ChatKit.transcriptionLanguages().compactMap(Self.spokenCode)
            }
            let models = TinyASREngine.Shared(voiceActivity: store.url(of: VoiceLanguageModel.voiceActivity), languageDetection: store.url(of: VoiceLanguageModel.languageDetection))
            guard let heard = try await TinyASREngine.perform({ [candidates] in try TinyASREngine.detect(fileURL, among: candidates, models: models) }) else {
                throw ChatTranscriptionError.noSpeech
            }
            guard heard.probability >= Self.heardEnough, let match = installed.first(where: { $0.spokenCode == heard.code }) else { return nil }
            chosen = match
        }
        let model = store.modelURL(for: chosen)
        let voiceActivity = store.url(of: VoiceLanguageModel.voiceActivity)
        let paragraphs = store.url(of: VoiceLanguageModel.paragraphs)
        let text = try await TinyASREngine.perform {
            try TinyASREngine.transcribe(fileURL, code: chosen.code, model: model, voiceActivity: voiceActivity, paragraphs: paragraphs)
        }
        guard !text.isEmpty else { throw ChatTranscriptionError.noSpeech }
        return ChatTranscript(text: text, locale: chosen.locale.identifier)
    }

    /// What tinylid calls a locale's language.
    nonisolated static func spokenCode(_ locale: Locale) -> String? {
        guard let code = locale.language.languageCode?.identifier else { return nil }
        return switch code {
        case "nb", "nn": "no"
        case "ckb": "ku-Sorani"
        case "ku": "ku-Kurmanji"
        case "fil": "tl"
        default: code
        }
    }
}

enum TinyASRError: Error {
    /// A model file didn't load.
    case model
    /// The model lacks the language.
    case language
}

/// tinyasr's C API over an audio file. Models are loaded for each message and freed after it: loading takes a fraction
/// of a second, and one holds about 45 MB.
enum TinyASREngine {
    struct Shared {
        let voiceActivity: URL
        let languageDetection: URL
    }

    private static let queue = DispatchQueue(label: "tech.stupid.StupidSocial.tinyasr", qos: .userInitiated)
    private static let sampleRate = 16000.0

    /// Off the main thread, one at a time: a pass keeps every fast core busy.
    static func perform<Result: Sendable>(_ work: @escaping @Sendable () throws -> Result) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Swift.Result { try work() })
            }
        }
    }

    /// The candidate spoken in the file's first minute, or `nil` when nothing is said.
    static func detect(_ fileURL: URL, among candidates: [String], models: Shared) throws -> (code: String, probability: Float)? {
        let model = try Data(contentsOf: models.languageDetection, options: .mappedIfSafe)
        let voiceActivity = try Data(contentsOf: models.voiceActivity, options: .mappedIfSafe)
        guard let detector = model.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) else { throw TinyASRError.model }
        defer { tinylid_free(detector) }
        guard voiceActivity.withUnsafeBytes({ tinylid_set_vad(detector, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) == 0 else { throw TinyASRError.model }
        tinylid_set_threads(detector, fastCores)

        var samples: [Float] = []
        try decode(fileURL) { chunk in
            samples.append(contentsOf: chunk)
            return Double(samples.count) < 60 * sampleRate
        }
        guard !samples.isEmpty else { return nil }
        var code = [CChar](repeating: 0, count: 32)
        var probability: Float = 0
        guard tinylid_detect(detector, samples, samples.count, candidates.joined(separator: ","), &code, code.count, &probability) == 1 else { return nil }
        return (String(cString: code), probability)
    }

    static func transcribe(_ fileURL: URL, code: String, model: URL, voiceActivity: URL, paragraphs: URL) throws -> String {
        guard let models = tinyasr_load_file(model.path, voiceActivity.path, nil, 0) else { throw TinyASRError.model }
        defer { tinyasr_free(models) }
        // Without it a long message is one paragraph.
        _ = tinyasr_set_para_file(models, paragraphs.path, nil, 0)
        tinyasr_set_threads(models, fastCores)
        guard let file = tinyasr_file_new(models, code, 0, nil, 0) else { throw TinyASRError.language }
        defer { tinyasr_file_free(file) }

        var words: [Word] = []
        func drain() throws {
            while let json = tinyasr_file_next(file) {
                words += try JSONDecoder().decode([Word].self, from: Data(String(cString: json).utf8))
            }
        }
        try decode(fileURL) { chunk in
            tinyasr_file_push(file, Array(chunk), chunk.count)
            try drain()
            return true
        }
        tinyasr_file_finish(file)
        try drain()
        return text(of: words)
    }

    struct Word: Decodable, Equatable {
        let text: String
        /// Written without a space before it, as in Chinese, and line breaks.
        var join: Bool?
    }

    static func text(of words: [Word]) -> String {
        var text = ""
        for word in words {
            if !text.isEmpty, word.join != true, text.last?.isNewline != true {
                text += " "
            }
            text += word.text
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The performance cores, as tinyasr asks: steps wait for their slowest thread, so slower cores hold it back.
    private static let fastCores: UInt32 = {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 else { return 1 }
        return UInt32(count)
    }()

    /// Hands `body` the file as 16 kHz mono, about ten seconds at a time, until it returns `false`.
    static func decode(_ fileURL: URL, _ body: (UnsafeBufferPointer<Float>) throws -> Bool) throws {
        let file = try AVAudioFile(forReading: fileURL)
        let source = file.processingFormat
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(source.sampleRate)),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(sampleRate * 10))
        else { throw ChatTranscriptionError.audioUnavailable }
        converter.downmix = true
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                // Reading at the end throws, or gives no frames.
                guard file.framePosition < file.length, (try? file.read(into: input)) != nil, input.frameLength > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            if status == .error {
                throw error ?? ChatTranscriptionError.audioUnavailable
            }
            if output.frameLength > 0, let samples = output.floatChannelData?[0],
               try !body(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            {
                return
            }
            if status == .endOfStream { return }
        }
    }
}

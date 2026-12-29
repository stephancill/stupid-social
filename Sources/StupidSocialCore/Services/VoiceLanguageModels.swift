import Compression
import CryptoKit
import Foundation

/// A language tinyasr transcribes voice messages in, and the model files that have it. One model often covers several
/// related languages.
public struct VoiceLanguage: Identifiable, Hashable, Sendable {
    /// Its locale identifier.
    public let id: String
    /// What the models call it (`tinyasr_lang`).
    let code: String
    /// The models that have it, the one to download first.
    let models: [String]

    init(_ id: String, code: String? = nil, _ models: String...) {
        self.id = id
        self.code = code ?? id
        self.models = models
    }

    public var locale: Locale {
        Locale(identifier: id)
    }

    public var name: String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    /// What tinylid, which hears languages but not scripts, calls it: Kurdish's two are languages of their own.
    var spokenCode: String {
        code.hasPrefix("ku-") ? code : String(code.prefix { $0 != "-" && $0 != "_" })
    }

    public static let all: [VoiceLanguage] = [
        VoiceLanguage("af", "nl-sv-no-da-is-af"),
        VoiceLanguage("sq", "ro-sq"),
        VoiceLanguage("am", "am"),
        VoiceLanguage("ar", "ar"),
        VoiceLanguage("hy", "ka-hy"),
        VoiceLanguage("as", "gu-bn-pa-si-or-as"),
        VoiceLanguage("az", "tr-az"),
        VoiceLanguage("ba", "tt-ba"),
        VoiceLanguage("be", "be"),
        VoiceLanguage("bn", "bn", "gu-bn-pa-si-or-as"),
        VoiceLanguage("bs", "bg-sr-hr-bs-sl-mk"),
        VoiceLanguage("bg", "bg-sr-hr-bs-sl-mk"),
        VoiceLanguage("my", "my"),
        VoiceLanguage("yue", "yue"),
        VoiceLanguage("ckb", code: "ku-Sorani", "ku"),
        VoiceLanguage("zh-Hans", "zh"),
        VoiceLanguage("zh-Hant", "zh"),
        VoiceLanguage("hr", "bg-sr-hr-bs-sl-mk"),
        VoiceLanguage("cs", "pl-cs-sk"),
        VoiceLanguage("da", "nl-sv-no-da-is-af"),
        VoiceLanguage("nl", "nl-sv-no-da-is-af"),
        VoiceLanguage("en", "en-es-it-pt", "en-ru-uk"),
        VoiceLanguage("et", "hu-fi-et"),
        VoiceLanguage("fi", "hu-fi-et"),
        VoiceLanguage("fr", "fr-de"),
        VoiceLanguage("ka", "ka-hy"),
        VoiceLanguage("de", "fr-de"),
        VoiceLanguage("el", "el"),
        VoiceLanguage("gu", "gu-bn-pa-si-or-as"),
        VoiceLanguage("he", "he"),
        VoiceLanguage("hi", "hi-mr-ur"),
        VoiceLanguage("hu", "hu-fi-et"),
        VoiceLanguage("is", "nl-sv-no-da-is-af"),
        VoiceLanguage("id", "id-ms"),
        VoiceLanguage("it", "en-es-it-pt"),
        VoiceLanguage("ja", "ja"),
        VoiceLanguage("kn", "ta-te-kn-ml"),
        VoiceLanguage("kk", "kk-ky"),
        VoiceLanguage("km", "en-km"),
        VoiceLanguage("ko", "ko"),
        VoiceLanguage("ku", code: "ku-Kurmanji", "ku"),
        VoiceLanguage("ky", "kk-ky"),
        VoiceLanguage("lo", "th-lo"),
        VoiceLanguage("lv", "lt-lv"),
        VoiceLanguage("lt", "lt-lv"),
        VoiceLanguage("mk", "bg-sr-hr-bs-sl-mk"),
        VoiceLanguage("ms", "id-ms"),
        VoiceLanguage("ml", "ta-te-kn-ml"),
        VoiceLanguage("mr", "hi-mr-ur"),
        VoiceLanguage("mn", "mn"),
        VoiceLanguage("nb", code: "no-Bokmål", "nl-sv-no-da-is-af"),
        VoiceLanguage("nn", code: "no-Nynorsk", "nl-sv-no-da-is-af"),
        VoiceLanguage("or", "gu-bn-pa-si-or-as"),
        VoiceLanguage("fa", "fa", "en-fa"),
        VoiceLanguage("pl", "pl-cs-sk"),
        VoiceLanguage("pt", "en-es-it-pt"),
        VoiceLanguage("pa", "gu-bn-pa-si-or-as"),
        VoiceLanguage("ro", "ro-sq"),
        VoiceLanguage("ru", "en-ru-uk"),
        VoiceLanguage("sr", "bg-sr-hr-bs-sl-mk"),
        VoiceLanguage("sr-Latn", code: "sr_latn", "bg-sr-hr-bs-sl-mk"),
        VoiceLanguage("si", "gu-bn-pa-si-or-as"),
        VoiceLanguage("sk", "pl-cs-sk"),
        VoiceLanguage("sl", "bg-sr-hr-bs-sl-mk"),
        VoiceLanguage("es", "en-es-it-pt"),
        VoiceLanguage("sv", "nl-sv-no-da-is-af"),
        VoiceLanguage("tg", "tg"),
        VoiceLanguage("ta", "ta-te-kn-ml"),
        VoiceLanguage("tt", "tt-ba"),
        VoiceLanguage("te", "ta-te-kn-ml"),
        VoiceLanguage("th", "th-lo"),
        VoiceLanguage("tr", "tr-az"),
        VoiceLanguage("tk", "tk"),
        VoiceLanguage("uk", "en-ru-uk"),
        VoiceLanguage("ur", "hi-mr-ur"),
        VoiceLanguage("uz", code: "uz-Latn", "uz"),
        VoiceLanguage("uz-Cyrl", "uz"),
        VoiceLanguage("vi", "vi"),
    ]
}

/// tinyasr's model files, downloaded gzipped from Hugging Face at a fixed revision and checked against their hashes.
enum VoiceLanguageModel {
    struct File {
        /// The download's size in bytes.
        let size: Int64
        /// Of the download.
        let sha256: String
    }

    /// Voice activity detection, language detection and paragraphs, which every language needs.
    static let voiceActivity = "silero_vad.onnx"
    static let languageDetection = "tinylid.bin"
    static let paragraphs = "tinypar.tpar"
    static let shared = [voiceActivity, languageDetection, paragraphs]

    static func file(ofModel model: String) -> String {
        "\(model).tzf"
    }

    static func url(of name: String) -> URL {
        URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(revision)/models/\(name).gz")!
    }

    private static let revision = "fd84d0d9d53869464859e521b7e783ddae89f056"

    /// Written by scripts/tinyasr-models.py.
    static let files: [String: File] = [
        "am.tzf": File(size: 36_730_123, sha256: "51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827"),
        "ar.tzf": File(size: 31_288_180, sha256: "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3"),
        "be.tzf": File(size: 36_771_925, sha256: "550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744"),
        "bg-sr-hr-bs-sl-mk.tzf": File(size: 36_792_910, sha256: "5a0818f88129b4ca15a6e5684901329a056661d9b8b8025d69ac8bb242d9d189"),
        "bn.tzf": File(size: 35_834_382, sha256: "acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791"),
        "el.tzf": File(size: 35_845_004, sha256: "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361"),
        "en-es-it-pt.tzf": File(size: 32_201_841, sha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
        "en-fa.tzf": File(size: 30_111_631, sha256: "026ec5da9f9eede7619f2c18e1fe2766a389dd6368f998572d2edc7cb9e36411"),
        "en-km.tzf": File(size: 30_127_841, sha256: "3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590"),
        "en-ru-uk.tzf": File(size: 33_400_935, sha256: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
        "fa.tzf": File(size: 35_815_690, sha256: "88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f"),
        "fr-de.tzf": File(size: 32_274_593, sha256: "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226"),
        "gu-bn-pa-si-or-as.tzf": File(size: 38_290_793, sha256: "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d"),
        "he.tzf": File(size: 37_799_563, sha256: "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365"),
        "hi-mr-ur.tzf": File(size: 31_845_582, sha256: "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed"),
        "hu-fi-et.tzf": File(size: 37_774_766, sha256: "1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353"),
        "id-ms.tzf": File(size: 31_307_736, sha256: "5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac"),
        "ja.tzf": File(size: 38_764_152, sha256: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7"),
        "ka-hy.tzf": File(size: 36_813_389, sha256: "28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b"),
        "kk-ky.tzf": File(size: 37_766_858, sha256: "9af0bc3bb49824d7c5e02a9f81118b19d5d8984af75479a8ab18e8e0ccc7bd12"),
        "ko.tzf": File(size: 37_771_646, sha256: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"),
        "ku.tzf": File(size: 36_787_158, sha256: "142e1985f19571e75761fecd7d40d27d67f6c21090e4245cdebbb28205b08ae8"),
        "lt-lv.tzf": File(size: 36_807_639, sha256: "908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991"),
        "mn.tzf": File(size: 36_715_471, sha256: "4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295"),
        "my.tzf": File(size: 35_838_550, sha256: "d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce"),
        "nl-sv-no-da-is-af.tzf": File(size: 38_278_216, sha256: "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234"),
        "pl-cs-sk.tzf": File(size: 31_813_763, sha256: "66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd"),
        "ro-sq.tzf": File(size: 36_809_390, sha256: "3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91"),
        "silero_vad.onnx": File(size: 1_936_861, sha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"),
        "ta-te-kn-ml.tzf": File(size: 38_749_394, sha256: "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853"),
        "tg.tzf": File(size: 36_742_394, sha256: "362f72d70df36b7c7dfeb78b440165d2c3035468dcb39eed0997aa371ebe2f69"),
        "th-lo.tzf": File(size: 36_804_870, sha256: "0293cfe94a3a344c308365e348570427d6436f7bcc737da961d69eedc4c2b7d8"),
        "tinylid.bin": File(size: 3_877_996, sha256: "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876"),
        "tinypar.tpar": File(size: 714_826, sha256: "cc84c450dd4e4fd84932e09f1e4154cced22ce2026a2e949d26ceeca072a4d50"),
        "tk.tzf": File(size: 36_778_359, sha256: "17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967"),
        "tr-az.tzf": File(size: 31_313_496, sha256: "8c24de3262e4615cb0734a32be7ebf9e48eaddf60d9a9bfd4f95d16bb0691a78"),
        "tt-ba.tzf": File(size: 37_754_681, sha256: "3417ec872ce7cd9fff0935534a01d788d05b66d5c3e1b6c84f2b46d020442052"),
        "uz.tzf": File(size: 34_192_838, sha256: "28593eb4d94907077162a508c3953913e25ee1ae7e1c49888812e86e4a955546"),
        "vi.tzf": File(size: 36_794_068, sha256: "57435cb0ccc03aabd571b15fe550dcb5474f7abc75d4e7f541aaa7d5cf6d25fe"),
        "yue.tzf": File(size: 39_728_127, sha256: "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e"),
        "zh.tzf": File(size: 37_248_428, sha256: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59"),
    ]

    enum DownloadError: Error {
        case http(Int)
        /// The file isn't the one the app expects, or doesn't unpack.
        case corrupted
    }

    /// Downloads a file, checks it and unpacks it to `destination`.
    static func download(_ name: String, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        guard let file = files[name] else { throw DownloadError.corrupted }
        let progress = DownloadProgress(onProgress)
        let (download, response) = try await URLSession.shared.download(from: url(of: name), delegate: progress)
        defer { try? FileManager.default.removeItem(at: download) }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            throw DownloadError.http(status)
        }
        let packed = try Data(contentsOf: download, options: .mappedIfSafe)
        guard SHA256.hash(data: packed).map({ String(format: "%02x", $0) }).joined() == file.sha256 else { throw DownloadError.corrupted }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Under another name until it is whole: a file that exists counts as installed.
        let partial = destination.appendingPathExtension("partial")
        try gunzip(packed, to: partial)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    /// Unpacks a piece at a time: models are around 40 MB.
    static func gunzip(_ data: Data, to url: URL) throws {
        // The header, then a null-terminated name when flagged (0x08), raw deflate, the CRC and the size.
        guard data.count > 18, data.starts(with: [0x1F, 0x8B, 8]) else { throw DownloadError.corrupted }
        let flags = data[data.startIndex + 3]
        guard flags & ~0x08 == 0 else { throw DownloadError.corrupted }
        var start = data.startIndex + 10
        if flags & 0x08 != 0 {
            guard let end = data[start...].firstIndex(of: 0) else { throw DownloadError.corrupted }
            start = end + 1
        }
        let end = data.endIndex - 8
        guard start < end else { throw DownloadError.corrupted }
        let size = data.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }

        try Data().write(to: url)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var written = 0
        let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
            guard let chunk else { return }
            try output.write(contentsOf: chunk)
            written += chunk.count
        }
        while start < end {
            let next = min(start + 1 << 18, end)
            try filter.write(data[start ..< next])
            start = next
        }
        try filter.finalize()
        guard written == size else { throw DownloadError.corrupted }
    }

    /// An async download reports no bytes to its delegate, but its task's `progress` moves.
    private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let onProgress: @Sendable (Double) -> Void
        private var observation: NSKeyValueObservation?

        init(_ onProgress: @escaping @Sendable (Double) -> Void) {
            self.onProgress = onProgress
        }

        func urlSession(_: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.progress.observe(\.fractionCompleted) { [onProgress] progress, _ in
                onProgress(progress.fractionCompleted)
            }
        }
    }
}

/// The languages the user has added for transcribing voice messages (Settings → Voice Messages) and their models on
/// this device, in Application Support and kept out of backups.
@MainActor
public final class VoiceLanguageStore: ObservableObject {
    public static let shared = VoiceLanguageStore()

    public enum State: Equatable {
        case notInstalled
        case waiting
        /// How much has downloaded, 0–1.
        case downloading(Double)
        case installed
    }

    /// Ready to use, in the order they were added.
    @Published public private(set) var installed: [VoiceLanguage] = []
    /// Being added, one at a time.
    @Published private var queue: [VoiceLanguage] = []
    @Published private var progress = 0.0
    /// Why the last language couldn't be added.
    @Published public var errorMessage: String?

    let directory: URL
    private let defaults: UserDefaults
    private var worker: Task<Void, Never>?
    private static let key = "voiceTranscriptionLanguages"

    init(
        directory: URL = .applicationSupportDirectory.appending(path: "VoiceModels", directoryHint: .isDirectory),
        defaults: UserDefaults = .standard,
    ) {
        self.directory = directory
        self.defaults = defaults
        // A restored backup has the choice but not the files.
        let ids = defaults.stringArray(forKey: Self.key) ?? []
        installed = ids.compactMap { id in VoiceLanguage.all.first { $0.id == id } }.filter { missingFiles(for: $0).isEmpty }
    }

    public func state(of language: VoiceLanguage) -> State {
        if installed.contains(language) {
            .installed
        } else if queue.first == language {
            .downloading(progress)
        } else if queue.contains(language) {
            .waiting
        } else {
            .notInstalled
        }
    }

    /// What adding the language would download, in bytes: nothing when another language brought its model.
    public func downloadSize(of language: VoiceLanguage) -> Int64 {
        missingFiles(for: language).compactMap { VoiceLanguageModel.files[$0]?.size }.reduce(0, +)
    }

    public func add(_ language: VoiceLanguage) {
        guard state(of: language) == .notInstalled else { return }
        errorMessage = nil
        queue.append(language)
        startNext()
    }

    /// Removes a language, or stops adding it, with the files no other language needs.
    public func remove(_ language: VoiceLanguage) {
        if queue.first == language {
            // The worker takes it off the queue.
            worker?.cancel()
            return
        }
        queue.removeAll { $0 == language }
        installed.removeAll { $0 == language }
        save()
        removeUnusedFiles()
    }

    func modelURL(for language: VoiceLanguage) -> URL {
        url(of: VoiceLanguageModel.file(ofModel: model(for: language)))
    }

    func url(of file: String) -> URL {
        directory.appending(path: file)
    }

    private func startNext() {
        guard worker == nil, let language = queue.first else { return }
        progress = 0
        worker = Task {
            do {
                try await download(missingFiles(for: language))
                try Task.checkCancellation()
                installed.append(language)
                save()
                AppMetrics.voiceLanguageAdded(error: nil)
            } catch {
                if !Task.isCancelled {
                    errorMessage = "\(language.name) couldn't be downloaded. Check your connection and try again."
                    AppMetrics.voiceLanguageAdded(error: error)
                }
            }
            queue.removeAll { $0 == language }
            worker = nil
            removeUnusedFiles()
            startNext()
        }
    }

    private func download(_ files: [String]) async throws {
        let total = Double(files.compactMap { VoiceLanguageModel.files[$0]?.size }.reduce(0, +))
        var done = 0.0
        for file in files {
            let share = Double(VoiceLanguageModel.files[file]?.size ?? 0) / total
            let start = done
            try await VoiceLanguageModel.download(file, to: url(of: file)) { [weak self] fraction in
                Task { @MainActor in
                    guard let self else { return }
                    self.progress = max(self.progress, start + share * fraction)
                }
            }
            done += share
        }
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    private func missingFiles(for language: VoiceLanguage) -> [String] {
        files(for: language).filter { !FileManager.default.fileExists(atPath: url(of: $0).path) }
    }

    private func files(for language: VoiceLanguage) -> [String] {
        VoiceLanguageModel.shared + [VoiceLanguageModel.file(ofModel: model(for: language))]
    }

    /// The model already here that has the language, or the first choice.
    private func model(for language: VoiceLanguage) -> String {
        language.models.first { FileManager.default.fileExists(atPath: url(of: VoiceLanguageModel.file(ofModel: $0)).path) } ?? language.models[0]
    }

    private func save() {
        defaults.set(installed.map(\.id), forKey: Self.key)
    }

    private func removeUnusedFiles() {
        let used = Set((installed + queue).flatMap(files))
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where !used.contains(file) {
            // The one being unpacked for the language that is downloading.
            if file.hasSuffix(".partial"), used.contains(String(file.dropLast(".partial".count))) { continue }
            try? FileManager.default.removeItem(at: url(of: file))
        }
    }
}

import Foundation
@testable import StupidSocialCore
import XCTest

final class VoiceLanguageTests: XCTestCase {
    func testEveryLanguageHasAModelTheAppCanDownload() {
        XCTAssertEqual(Set(VoiceLanguage.all.map(\.id)).count, VoiceLanguage.all.count)
        for language in VoiceLanguage.all {
            XCTAssertFalse(language.models.isEmpty, language.id)
            for model in language.models {
                XCTAssertNotNil(VoiceLanguageModel.files[VoiceLanguageModel.file(ofModel: model)], model)
            }
        }
        for file in VoiceLanguageModel.shared {
            XCTAssertNotNil(VoiceLanguageModel.files[file], file)
        }
    }

    func testSpokenCodesAreWhatTheLanguageDetectorCallsThem() {
        let codes = Dictionary(uniqueKeysWithValues: VoiceLanguage.all.map { ($0.id, $0.spokenCode) })
        XCTAssertEqual(codes["af"], "af")
        XCTAssertEqual(codes["nb"], "no")
        XCTAssertEqual(codes["sr-Latn"], "sr")
        XCTAssertEqual(codes["zh-Hant"], "zh")
        XCTAssertEqual(codes["ckb"], "ku-Sorani")
        XCTAssertEqual(TinyASRTranscriber.spokenCode(Locale(identifier: "en-ZA")), "en")
        XCTAssertEqual(TinyASRTranscriber.spokenCode(Locale(identifier: "nb-NO")), "no")
    }

    func testWordsJoinWithSpacesExceptWhereTheModelSaysNot() {
        let words: [TinyASREngine.Word] = [
            .init(text: "Hallo"), .init(text: "daar."), .init(text: "\n\n", join: true), .init(text: "Totsiens."),
            .init(text: "你", join: false), .init(text: "好", join: true),
        ]
        XCTAssertEqual(TinyASREngine.text(of: words), "Hallo daar.\n\nTotsiens. 你好")
        XCTAssertEqual(TinyASREngine.text(of: []), "")
    }

    func testGunzipUnpacksWithAndWithoutAFileNameAndRefusesACutOffFile() throws {
        // "tinyasr tinyasr tinyasr", from gzip with and without its -n.
        let plain = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/yvJzKtMLC5SKEGlAcwKC5sXAAAA"))
        let named = try XCTUnwrap(Data(base64Encoded: "H4sICAAAAAAC/21vZGVsLnR6ZgArycyrTCwuUihBpQHMCgubFwAAAA=="))
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for packed in [plain, named] {
            try VoiceLanguageModel.gunzip(packed, to: url)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "tinyasr tinyasr tinyasr")
        }
        XCTAssertThrowsError(try VoiceLanguageModel.gunzip(plain.dropLast(6), to: url))
    }

    /// A restored backup brings the choice of languages but not their models.
    @MainActor
    func testALanguageWithoutItsFilesIsNotInstalled() throws {
        let suite = "VoiceLanguageTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["af", "nl", "de"], forKey: "voiceTranscriptionLanguages")
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(VoiceLanguageStore(directory: directory, defaults: defaults).installed, [])

        let model = VoiceLanguageModel.file(ofModel: "nl-sv-no-da-is-af")
        for file in VoiceLanguageModel.shared + [model] {
            try Data([1]).write(to: directory.appending(path: file))
        }
        let store = VoiceLanguageStore(directory: directory, defaults: defaults)
        XCTAssertEqual(store.installed.map(\.id), ["af", "nl"])

        // The model stays while a language still needs it.
        store.remove(store.installed[0])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appending(path: model).path))
        store.remove(store.installed[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: model).path))
    }
}

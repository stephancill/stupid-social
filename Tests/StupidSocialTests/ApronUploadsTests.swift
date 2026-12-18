import Foundation
import StupidChatKit
@testable import StupidSocialCore
import XCTest

/// Uploads (§4.8.4): several in one message, and finished videos and audio playing, from a message the local Go
/// server finished (probe `apron-web-client.py upload --file … --file …`); and the `ext:media` types a server takes.
@MainActor
final class ApronUploadsTests: XCTestCase {
    private let serverURL = URL(string: "ws://127.0.0.1:8097/ws")!

    func testFinishedUploadsRenderAsImagesVideoAndVoice() async throws {
        let chat = try StoredChat(makeAdapter())
        let message = try JSONDecoder().decode(ApronMessage.self, from: Data(Self.finishedAlbum.utf8))
        try chat.apply(ChatPage(records: [XCTUnwrap(ApronChatAdapter.record(message))], earlier: nil))
        let embeds = try XCTUnwrap(chat.messages.first).embeds
        XCTAssertEqual(embeds.count, 4)
        guard case let .image(red, redRatio, _, _, true) = embeds[0] else { return XCTFail("\(embeds[0])") }
        XCTAssertEqual(red.lastPathComponent, "TTJMWCNN52XGYHHRO36JN5XGN2")
        XCTAssertEqual(try XCTUnwrap(redRatio), 64.0 / 48, accuracy: 0.001)
        guard case .image = embeds[1] else { return XCTFail("\(embeds[1])") }
        guard case let .video(video, poster, ratio, _, false) = embeds[2] else { return XCTFail("\(embeds[2])") }
        XCTAssertEqual(video.absoluteString, "http://127.0.0.1:8097/files/embed_3/YJR3VIRWH3HWGLAEQUT3GIMIJW")
        XCTAssertNil(poster)
        XCTAssertNil(ratio)
        guard case let .voice(previewId, nil, waveform) = embeds[3] else { return XCTFail("\(embeds[3])") }
        XCTAssertTrue(waveform.isEmpty)
        let audioURL = await chat.adapter.audioPreviewURL(for: previewId)
        XCTAssertEqual(audioURL?.absoluteString, "http://127.0.0.1:8097/files/embed_4/ORPGSTETPBHHA5QFJXJOJMS5BF")
    }

    func testMediaFromOtherOriginsStaysACard() async throws {
        let chat = try StoredChat(makeAdapter())
        let json = Self.finishedAlbum.replacingOccurrences(of: "http://127.0.0.1:8097", with: "https://elsewhere.example")
        let message = try JSONDecoder().decode(ApronMessage.self, from: Data(json.utf8))
        try chat.apply(ChatPage(records: [XCTUnwrap(ApronChatAdapter.record(message))], earlier: nil))
        let embeds = try XCTUnwrap(chat.messages.first).embeds
        XCTAssertTrue(embeds.allSatisfy { if case .card = $0 { true } else { false } }, "\(embeds)")
        let audioURL = await chat.adapter.audioPreviewURL(for: "https://elsewhere.example/files/embed_4/x")
        XCTAssertNil(audioURL)
    }

    func testUploadTypesFollowTheMostSpecificPattern() throws {
        let ext = try decodeExt(#"{"media":{"upload":{"image/png":{"max_bytes":100},"image/*":{"max_bytes":1000},"audio/*":{}}}}"#)
        XCTAssertNil(ext.uploadRefusal(mimeType: "image/png", size: 100, filename: "a.png"))
        XCTAssertNotNil(ext.uploadRefusal(mimeType: "image/png", size: 101, filename: "a.png"))
        XCTAssertNil(ext.uploadRefusal(mimeType: "image/jpeg", size: 1000, filename: "a.jpg"))
        XCTAssertNil(ext.uploadRefusal(mimeType: "audio/mp4", size: 1 << 30, filename: "Voice Message.m4a"))
        XCTAssertEqual(ext.uploadRefusal(mimeType: "video/quicktime", size: 1, filename: "a.mov"), "This server doesn’t take videos.")
    }

    func testServersWithoutUploadTypesTakeAnything() throws {
        let ext = try decodeExt(#"{"media":{"origins":["https://media.example"]}}"#)
        XCTAssertNil(ext.uploadRefusal(mimeType: "video/mp4", size: 1 << 30, filename: "a.mp4"))
        let any = try decodeExt(#"{"media":{"upload":{"*/*":{"max_bytes":10}}}}"#)
        XCTAssertNil(any.uploadRefusal(mimeType: "VIDEO/MP4", size: 10, filename: "a.mp4"))
        XCTAssertNotNil(any.uploadRefusal(mimeType: "video/mp4", size: 11, filename: "a.mp4"))
    }

    private func decodeExt(_ json: String) throws -> ApronServerExt {
        try JSONDecoder().decode(ApronServerExt.self, from: Data(json.utf8))
    }

    private func makeAdapter() throws -> ApronChatAdapter {
        let suite = "ApronUploadsTests-\(UUID().uuidString)"
        let accounts = makeTestAccountStore(suite: suite)
        let readStore = try ApronReadStore(defaults: XCTUnwrap(UserDefaults(suiteName: suite + ".read")), kvStore: NSUbiquitousKeyValueStore())
        let service = ApronService(accountStore: accounts.store, keychainStore: accounts.keychain, readStore: readStore)
        return ApronChatAdapter(service: service, serverURL: serverURL, roomId: "general", title: "General")
    }

    /// The last snapshot of a message with four uploads, as `aprond` finished them (observed 2026-12-18).
    private static let finishedAlbum = #"""
    {"message_id":"1797573574943","log_id":"1797573575100","prev_log_id":"1797573575050","room_id":"general",
     "from":{"user_id":"probea","name":"Probe A"},
     "body":{"text":"album probe","format":"markdown","embeds":[
      {"embed_id":"embed_1","kind":"upload","title":"red.png","url":"http://127.0.0.1:8097/files/embed_1/TTJMWCNN52XGYHHRO36JN5XGN2",
       "og":{"title":"red.png","image":{"url":"http://127.0.0.1:8097/files/embed_1/TTJMWCNN52XGYHHRO36JN5XGN2","type":"image/png","width":64,"height":48}}},
      {"embed_id":"embed_2","kind":"upload","title":"blue.jpg","url":"http://127.0.0.1:8097/files/embed_2/TY3YG2KOJ5UQKPJKF4RBNJOFZH",
       "og":{"title":"blue.jpg","image":{"url":"http://127.0.0.1:8097/files/embed_2/TY3YG2KOJ5UQKPJKF4RBNJOFZH","type":"image/jpeg","width":48,"height":64}}},
      {"embed_id":"embed_3","kind":"upload","title":"clip.mp4","url":"http://127.0.0.1:8097/files/embed_3/YJR3VIRWH3HWGLAEQUT3GIMIJW",
       "og":{"title":"clip.mp4","video":{"url":"http://127.0.0.1:8097/files/embed_3/YJR3VIRWH3HWGLAEQUT3GIMIJW","type":"video/mp4"}}},
      {"embed_id":"embed_4","kind":"upload","title":"voice-message.m4a","url":"http://127.0.0.1:8097/files/embed_4/ORPGSTETPBHHA5QFJXJOJMS5BF",
       "og":{"title":"voice-message.m4a","audio":{"url":"http://127.0.0.1:8097/files/embed_4/ORPGSTETPBHHA5QFJXJOJMS5BF","type":"audio/mp4a-latm"}}}
     ]}}
    """#
}

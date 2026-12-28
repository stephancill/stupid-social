import Foundation
@testable import StupidSocialCore
import XCTest

/// `#room_id`s and links to rooms the user hasn't joined, such as another room's thread.
@MainActor
final class ApronMentionedRoomsTests: XCTestCase {
    private let serverURL = URL(string: "wss://server.apron.chat/")!

    func testRoomsATextNames() {
        func ids(_ text: String) -> [String] {
            ApronChatAdapter.mentionedRoomIds(in: text, serverURL: serverURL)
        }
        XCTAssertEqual(ids("in the context of #1797295772876 discussion -- i'd love"), ["1797295772876"])
        XCTAssertEqual(ids("see #1234, #ios and a#1797295772876"), [], "issues, hashtags and fragments")
        XCTAssertEqual(ids("https://link.apron.chat/#server=wss://server.apron.chat/&room=chefs"), ["chefs"])
        XCTAssertEqual(ids("https://link.apron.chat/#server=wss://server.apron.chat/&room=general&message=1798486083688."), ["general"])
        XCTAssertEqual(ids("https://link.apron.chat/#server=wss://other.example/&room=general"), [])
        XCTAssertEqual(ids("https://link.apron.chat/#room=general&user=ada"), [])
    }

    func testAnUnknownRoomStaysAsWrittenAndASavedNameShowsBeforeConnecting() throws {
        let adapter = try makeAdapter()
        XCTAssertNil(adapter.placeLabel(forReference: "1797295772876"))
        adapter.restore(state: Data(#"{"users":[],"mediaOrigins":[],"placeNames":{"1797295772876":"Declarative UIs in #Apron Chefs"}}"#.utf8))
        let label = try XCTUnwrap(adapter.placeLabel(forReference: "1797295772876"))
        XCTAssertEqual(label.text, "#Declarative UIs in #Apron Chefs")
        XCTAssertEqual(label.url, ApronLink(serverURL: serverURL, room: "1797295772876").webURL)
        XCTAssertEqual(adapter.placeNames, ["1797295772876": "Declarative UIs in #Apron Chefs"])
    }

    private func makeAdapter() throws -> ApronChatAdapter {
        let suite = "ApronMentionedRoomsTests-\(UUID().uuidString)"
        let accounts = makeTestAccountStore(suite: suite)
        let readStore = try ApronReadStore(defaults: XCTUnwrap(UserDefaults(suiteName: suite + ".read")), kvStore: NSUbiquitousKeyValueStore())
        let service = ApronService(accountStore: accounts.store, keychainStore: accounts.keychain, readStore: readStore)
        return ApronChatAdapter(service: service, serverURL: serverURL, roomId: "general", title: "General")
    }
}

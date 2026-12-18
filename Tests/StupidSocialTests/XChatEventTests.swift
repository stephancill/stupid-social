import Foundation
@testable import StupidSocialCore
import XCTest

/// X Chat event and message shapes as `scripts/xchat-client.py` recorded them (observed 2026-12-18): mention
/// entities, typing events relayed by the socket, and deletes for everyone or only the sender. Ids are synthetic.
final class XChatEventTests: XCTestCase {
    /// Every @handle, in UTF-16 offsets, as X's web client marks them; emails and over-long names aren't mentions.
    func testMentionEntitiesUseUTF16Offsets() {
        let text = "Hi 😀 @alice, mail bob@example.com or @b_ob! @waytoolongforahandle"
        let entities = XChatMentions.entities(in: text)
        XCTAssertEqual(entities.count, 2)
        XCTAssertEqual(entities.map { $0.int(1) }, [6, 38])
        XCTAssertEqual(entities.map { $0.int(2) }, [12, 43])
        XCTAssertNotNil(entities.first?.structure(3)?.structure(3))
        XCTAssertEqual((text as NSString).substring(with: NSRange(location: 6, length: 6)), "@alice")
    }

    /// A received message's mention entities read back as ranges; other entities (URLs, content 4) don't.
    func testMessageReadsMentionEntities() throws {
        let text = "@alice see https://x.com"
        var message = ThriftStruct()
        message[1] = .string(text)
        message[2] = .structs(XChatMentions.entities(in: text) + [
            ThriftStruct([1: .i32(11), 2: .i32(24), 3: .structure(ThriftStruct([4: .structure(ThriftStruct())]))]),
        ])
        let decoded = try ThriftCoder.decode(ThriftCoder.encode(message))
        XCTAssertEqual(XChatMessageContents(decoded).mentions, [NSRange(location: 0, length: 6)])
    }

    /// The socket relays typing as an event without a sequence id: a typing event, not a stored event.
    func testTypingEventIsNotAStoredEvent() throws {
        let typing = ThriftStruct([1: .string("g1"), 2: .i32(1), 4: .string("1766000000000")])
        let event = ThriftStruct([
            2: .string("m1"), 3: .string("42"), 4: .string("g1"), 6: .string("1766000000000"),
            7: .structure(ThriftStruct([6: .structure(typing)])),
        ])
        let frame = try ThriftCoder.decode(ThriftCoder.encode(ThriftStruct([1: .structure(event)])))
        let parsed = try XCTUnwrap(frame.structure(1).flatMap(XChatTyping.init))
        XCTAssertEqual(parsed.senderId, "42")
        XCTAssertEqual(parsed.conversationId, "g1")
        XCTAssertThrowsError(try XChatEvent(event))
        XCTAssertNil(XChatTyping(ThriftStruct([1: .string("7"), 3: .string("42"), 4: .string("g1"), 7: .structure(ThriftStruct([1: .structure(ThriftStruct())]))])))
    }

    /// `MessageDeleteEvent {1 sequence ids, 2 action}`: 1 deletes for the sender only, 2 for everyone.
    func testDeleteEventActions() throws {
        func deleteEvent(action: Int32) throws -> XChatEvent {
            let delete = ThriftStruct([1: .list(elementType: 11, [.string("100")]), 2: .i32(action)])
            return try XChatEvent(ThriftStruct([1: .string("101"), 3: .string("42"), 4: .string("42:43"), 7: .structure(ThriftStruct([7: .structure(delete)]))]))
        }
        let forSelf = try deleteEvent(action: 1)
        let forAll = try deleteEvent(action: 2)
        XCTAssertEqual(forSelf.deletedSequenceIds, ["100"])
        XCTAssertTrue(forSelf.deletesForSelf)
        XCTAssertEqual(forAll.deletedSequenceIds, ["100"])
        XCTAssertFalse(forAll.deletesForSelf)
    }
}

import Foundation
@testable import StupidSocialCore
import XCTest

final class InstagramDirectTests: XCTestCase {
    private let viewerFbid = "900"
    private let friendFbid = "100"

    private func thread(messages: [String], viewerReadAt: String, isGroup: Bool = false, markedAsUnread: Bool = false) throws -> InstagramDirectThread {
        let json = """
        {
          "thread_fbid": "555",
          "thread_id": "340282366841710300000000000000000001",
          "thread_title": "Friend",
          "is_group": \(isGroup),
          "marked_as_unread": \(markedAsUnread),
          "thread_image_url": null,
          "users": [{"id": "1", "interop_messaging_user_fbid": "\(friendFbid)", "username": "friend", "full_name": "Friend Name", "profile_pic_url": "https://example.com/friend.jpg"}],
          "viewer": {"id": "9", "interop_messaging_user_fbid": "\(viewerFbid)", "profile_pic_url": "https://example.com/me.jpg"},
          "slide_read_receipts": [
            {"participant_fbid": "\(friendFbid)", "watermark_timestamp_ms": "1800000000000"},
            {"participant_fbid": "\(viewerFbid)", "watermark_timestamp_ms": "\(viewerReadAt)"}
          ],
          "slide_messages": {
            "edges": [\(messages.map { "{\"node\": \($0), \"cursor\": \"c\"}" }.joined(separator: ","))],
            "page_info": {"end_cursor": "older", "has_next_page": true}
          }
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(InstagramDirectThread.self, from: Data(json.utf8))
    }

    private func text(id: String, sender: String, ms: String, body: String) -> String {
        """
        {"id": "\(id)", "message_id": "\(id)", "sender_fbid": "\(sender)", "timestamp_ms": "\(ms)", "content_type": "TEXT", "text_body": "\(body)",
         "content": {"__typename": "SlideMessageText", "text_body": "\(body)"}, "reactions": [{"reaction": "❤️", "sender_fbid": "\(viewerFbid)"}]}
        """
    }

    private func reelShare(id: String, sender: String, ms: String) -> String {
        """
        {"id": "\(id)", "sender_fbid": "\(sender)", "timestamp_ms": "\(ms)", "content_type": "MESSAGE_INLINE_SHARE", "text_body": "",
         "igd_snippet": "Friend sent an attachment.",
         "content": {"__typename": "SlideMessageXMAContent", "xma_text_body": "",
           "xma": {"__typename": "SlideMessagePortraitXMA", "header_title_text": "creator", "target_url": "https://www.instagram.com/reel/abc/",
             "preview_image": {"url": "https://example.com/reel.jpg", "width": 150, "height": 266, "preview_image_decoration_type": "REEL"}}}}
        """
    }

    func testDecodesThreadAndReadState() throws {
        let thread = try thread(
            messages: [text(id: "m2", sender: friendFbid, ms: "1800000002000", body: "New"), text(id: "m1", sender: friendFbid, ms: "1800000001000", body: "Old")],
            viewerReadAt: "1800000001500",
        )

        XCTAssertEqual(thread.threadFbid, "555")
        XCTAssertEqual(thread.viewerFbid, viewerFbid)
        XCTAssertEqual(thread.messages.map(\.id), ["m2", "m1"])
        XCTAssertEqual(thread.unreadMessages.map(\.id), ["m2"])
        XCTAssertEqual(thread.others.map(\.username), ["friend"])
        XCTAssertEqual(thread.slideMessages?.pageInfo?.endCursor, "older")
        XCTAssertEqual(thread.messages.first?.reactions?.first?.reaction, "❤️")
    }

    func testDescribesReelShares() throws {
        let message = try XCTUnwrap(thread(messages: [reelShare(id: "m4", sender: friendFbid, ms: "1800000004000")], viewerReadAt: "0").messages.first)

        XCTAssertEqual(InstagramDirectMessageParser.preview(of: message), "Sent a reel")
        XCTAssertEqual(InstagramDirectMessageParser.shareKind(of: message), .reel)
    }

    func testSavedDirectMessagesCategoryIsIgnored() throws {
        let saved = Data(#"{"instagramCategories": ["likes", "directMessages"], "instagramStoriesEnabled": false, "instagramDirectMediaSharesEnabled": false}"#.utf8)
        let preferences = try JSONDecoder().decode(AccountPreferences.self, from: saved)

        XCTAssertEqual(preferences.instagramCategories, [.likes])
        XCTAssertEqual(preferences.instagramStoriesEnabled, false)
        XCTAssertEqual(try JSONDecoder().decode(AccountPreferences.self, from: JSONEncoder().encode(preferences)), preferences)
    }

    @MainActor
    func testChatSummary() throws {
        let summary = try InstagramClient.chatSummary(thread(
            messages: [text(id: "m3", sender: viewerFbid, ms: "1800000003000", body: "Yo"), text(id: "m2", sender: friendFbid, ms: "1800000002000", body: "Hi")],
            viewerReadAt: "1800000001000",
        ))

        XCTAssertEqual(summary.id, "instagram:direct:555")
        XCTAssertEqual(summary.destination, .instagram(threadFbid: "555"))
        XCTAssertEqual(summary.title, "Friend")
        XCTAssertEqual(summary.preview, "You: Yo")
        XCTAssertEqual(summary.unreadCount, 1)
        XCTAssertEqual(summary.avatarURL?.absoluteString, "https://example.com/friend.jpg")
        XCTAssertFalse(summary.namesSenderInPreview)
    }

    @MainActor
    func testChatSummaryIsMutedFromTheInbox() throws {
        var thread = try thread(messages: [text(id: "m1", sender: friendFbid, ms: "1800000001000", body: "Hi")], viewerReadAt: "0")
        XCTAssertFalse(InstagramClient.chatSummary(thread).isMuted)
        thread.isMuted = true
        XCTAssertTrue(InstagramClient.chatSummary(thread).isMuted)
    }

    func testDecodesMutedInboxThread() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let thread = try decoder.decode(InstagramDirectThread.self, from: Data(#"{"thread_fbid": "555", "is_muted": true}"#.utf8))
        XCTAssertEqual(thread.isMuted, true)
    }

    /// Edits, mentions and quoted messages as the thread query returns them (fields from the web client's
    /// IGDThreadDetailQuery, observed 2026-12-18), and pushed edits and unsends applied to stored messages.
    @MainActor
    func testEditsUnsendsMentionsAndQuotedMessages() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let own = """
        {"id": "m1", "sender_fbid": "\(viewerFbid)", "timestamp_ms": "\(now - 60000)", "content_type": "TEXT", "text_body": "typo",
         "content": {"__typename": "SlideMessageText", "text_body": "typo"}, "slide_edit_history": []}
        """
        let edited = """
        {"id": "m2", "sender_fbid": "\(friendFbid)", "timestamp_ms": "\(now - 50000)", "content_type": "TEXT", "text_body": "hey @me look",
         "content": {"__typename": "SlideMessageText", "text_body": "hey @me look"},
         "slide_edit_history": [{"body": "hey", "timestamp_ms": "\(now - 40000)"}],
         "mentions": [{"user_fbid": "\(viewerFbid)", "offset": 4, "length": 3, "profile_range_type": "USER"}],
         "replied_to_message_id": "m0",
         "replied_to_message": {"id": "m0", "message_id": "m0", "sender_fbid": "\(viewerFbid)", "timestamp_ms": "1700000000000", "content_type": "TEXT",
           "text_body": "older question", "content": {"__typename": "SlideMessageText", "text_body": "older question"},
           "sender": {"id": "9", "name": "Me"}}}
        """
        let replyToUnsent = """
        {"id": "m3", "sender_fbid": "\(friendFbid)", "timestamp_ms": "\(now - 30000)", "content_type": "TEXT", "text_body": "what?",
         "content": {"__typename": "SlideMessageText", "text_body": "what?"}, "replied_to_message_id": "gone", "replied_to_message": null}
        """
        let messages = try thread(messages: [replyToUnsent, edited, own], viewerReadAt: "0").messages
        XCTAssertEqual(messages.first { $0.id == "m2" }?.repliedToMessage?.textBody, "older question")

        let adapter = InstagramChatAdapter(client: InstagramClient(credentialStore: KeychainCredentialStore(service: "instagram-chat-tests", prefersSynchronizable: false, allowsInsecureFallback: true)), threadFbid: "555", title: "Friend")
        adapter.restore(state: Data(#"{"people": {}, "viewerFbid": "\#(viewerFbid)", "legacyThreadId": "340282366841710300000000000000000001", "title": "Friend", "subtitle": "", "showsSenderNames": false}"#.utf8))
        let chat = try StoredChat(adapter)
        try chat.apply(ChatPage(records: messages.map(InstagramChatAdapter.record), earlier: nil))

        XCTAssertEqual(chat.messages.map(\.id), ["m1", "m2", "m3"])
        XCTAssertFalse(chat.messages[0].isEdited)
        XCTAssertTrue(chat.messages[1].isEdited)
        XCTAssertEqual(chat.messages[1].mentions, [ChatMessageMention(range: NSRange(location: 4, length: 3), userId: viewerFbid)])
        XCTAssertEqual(adapter.referencedMessages["m0"]?.text, "older question")
        XCTAssertEqual(adapter.referencedMessages["m0"]?.isOwn, true)
        XCTAssertEqual(adapter.unavailableReferences, ["gone"])
        XCTAssertEqual(adapter.editableText(of: chat.messages[0]), "typo")
        XCTAssertNil(adapter.editableText(of: chat.messages[1]), "Only the user's own messages")
        XCTAssertTrue(adapter.canDelete(chat.messages[0]))
        XCTAssertFalse(adapter.canDelete(chat.messages[1]))

        // An edit names no thread; it applies because the message is stored here.
        adapter.handle([InstagramDirectDelta(typename: InstagramDirectDelta.editMessage, threadFbid: nil, message: nil, messageId: "m1", textBody: "fixed")])
        XCTAssertEqual(chat.messages[0].text, "fixed")
        XCTAssertTrue(chat.messages[0].isEdited)
        adapter.handle([InstagramDirectDelta(typename: InstagramDirectDelta.editMessage, threadFbid: nil, message: nil, messageId: "elsewhere", textBody: "x")])

        adapter.handle([InstagramDirectDelta(typename: InstagramDirectDelta.deleteMessage, threadFbid: "556", message: nil, messageId: "m1")])
        XCTAssertEqual(chat.messages.map(\.id), ["m1", "m2", "m3"], "Another thread's unsend")
        adapter.handle([InstagramDirectDelta(typename: InstagramDirectDelta.deleteMessage, threadFbid: "555", message: nil, messageId: "m1")])
        XCTAssertEqual(chat.messages.map(\.id), ["m2", "m3"])
    }

    func testDecodesUnsendEditAndMuteDeltas() {
        let deltas = [
            #"{"__typename": "SlideUQPPDeleteMessage", "uq_seq_id": "1", "thread_fbid": "555", "message_id": "mid.$a"}"#,
            #"{"__typename": "SlideUQPPEditMessage", "uq_seq_id": "2", "message_id": "mid.$b", "text_body": "new", "igd_snippet": "new", "slide_edit_history_entry": {"timestamp_ms": "1"}}"#,
            #"{"__typename": "SlideUQPPChangeMuteSettings", "uq_seq_id": "3", "thread_fbid": "555", "is_muted_now": true}"#,
        ].compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }.compactMap(InstagramDirectDelta.init)
        XCTAssertEqual(deltas.map(\.typename), [InstagramDirectDelta.deleteMessage, InstagramDirectDelta.editMessage, InstagramDirectDelta.changeMuteSettings])
        XCTAssertEqual(deltas[0].messageId, "mid.$a")
        XCTAssertEqual(deltas[0].threadFbid, "555")
        XCTAssertEqual(deltas[1].textBody, "new")
        XCTAssertNil(deltas[1].threadFbid)
        XCTAssertEqual(deltas[2].isMutedNow, true)
    }

    @MainActor
    func testOfflineThreadingIDEncodesMilliseconds() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = try XCTUnwrap(UInt64(InstagramClient.offlineThreadingID(now: now)))
        XCTAssertEqual(id >> 22, 1_800_000_000_000)
    }

    @MainActor
    func testStoredEmojiMatchesQuickReaction() {
        XCTAssertEqual(InstagramChatAdapter.displayEmoji("❤"), "❤️")
        XCTAssertEqual(InstagramChatAdapter.displayEmoji("❤️"), "❤️")
        XCTAssertEqual(InstagramChatAdapter.displayEmoji("👍"), "👍")
        XCTAssertEqual(InstagramChatAdapter.displayEmoji("🥲"), "🥲")
    }
}

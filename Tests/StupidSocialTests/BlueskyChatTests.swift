import Foundation
@testable import StupidSocialCore
import XCTest

/// Bluesky chat pages shaped like `chat.bsky.convo.*` responses, mapped without the network or the UI.
@MainActor
final class BlueskyChatTests: XCTestCase {
    private let viewer = "did:plc:viewer"
    private let friend = "did:plc:friend"
    private let client = BlueskyClient(credentialStore: KeychainCredentialStore(service: "bluesky-chat-tests", prefersSynchronizable: false, allowsInsecureFallback: true))

    private func message(id: String, sender: String, at seconds: Int, text: String = "Hi", reactions: String = "[]", embed: String? = nil) -> String {
        """
        {"$type": "chat.bsky.convo.defs#messageView", "id": "\(id)", "rev": "r\(id)", "text": "\(text)",
         "sender": {"did": "\(sender)"}, "sentAt": "2026-10-29T10:00:\(String(format: "%02d", seconds)).000Z",
         "reactions": \(reactions)\(embed.map { ", \"embed\": \($0)" } ?? "")}
        """
    }

    private func deleted(id: String, sender: String, at seconds: Int) -> String {
        """
        {"$type": "chat.bsky.convo.defs#deletedMessageView", "id": "\(id)", "rev": "r\(id)",
         "sender": {"did": "\(sender)"}, "sentAt": "2026-10-29T10:00:\(String(format: "%02d", seconds)).000Z"}
        """
    }

    private func convo(lastMessage: String, unreadCount: Int, muted: Bool = false) -> String {
        """
        {"id": "c1", "rev": "r", "status": "accepted", "muted": \(muted), "unreadCount": \(unreadCount),
         "members": [
           {"did": "\(viewer)", "handle": "me.bsky.social", "displayName": "Me"},
           {"did": "\(friend)", "handle": "friend.bsky.social", "displayName": "", "avatar": "https://cdn.bsky.app/friend.jpg"}
         ],
         "lastMessage": \(lastMessage)}
        """
    }

    private func decode<T: Decodable>(_: T.Type, _ json: String) throws -> T {
        try client.decoder.decode(T.self, from: Data(json.utf8))
    }

    func testChatSummaryFromConvo() throws {
        let page = try decode(BlueskyConvosPage.self, """
        {"cursor": "next", "convos": [
          \(convo(lastMessage: message(id: "m2", sender: viewer, at: 2, text: "Line one\\nline two"), unreadCount: 0, muted: true)),
          {"id": "future", "unknownShape": true}
        ]}
        """)

        XCTAssertEqual(page.convos.elements.count, 1, "entries that don't decode are skipped")
        let summary = BlueskyClient.chatSummary(page.convos.elements[0], viewerDid: viewer)
        XCTAssertEqual(summary.id, "bluesky:convo:c1")
        XCTAssertEqual(summary.title, "friend.bsky.social", "an empty display name falls back to the handle")
        XCTAssertEqual(summary.avatarURL, URL(string: "https://cdn.bsky.app/friend.jpg"))
        XCTAssertEqual(summary.preview, "You: Line one line two")
        XCTAssertEqual(summary.destination, .bluesky(convoId: "c1"))
        XCTAssertTrue(summary.isMuted)
        XCTAssertFalse(summary.namesSenderInPreview)
    }

    func testDeletedLastMessagePreview() throws {
        let convo = try decode(BlueskyConvo.self, convo(lastMessage: deleted(id: "m1", sender: friend, at: 1), unreadCount: 1))
        XCTAssertEqual(BlueskyClient.chatSummary(convo, viewerDid: viewer).preview, "Message deleted")
        XCTAssertEqual(BlueskyClient.chatSummary(convo, viewerDid: viewer).unreadCount, 1)
    }

    func testReadPositionFromUnreadCount() throws {
        let page = try decode(BlueskyMessagesPage.self, """
        {"messages": [
          \(message(id: "m4", sender: friend, at: 4)),
          \(message(id: "m3", sender: viewer, at: 3)),
          \(message(id: "m2", sender: friend, at: 2)),
          \(message(id: "m1", sender: friend, at: 1))
        ]}
        """)
        let messages = page.messages.elements
        let base = try decode(BlueskyConvo.self, convo(lastMessage: message(id: "m4", sender: friend, at: 4), unreadCount: 2))

        let position = try XCTUnwrap(base.readPosition(messages: messages, viewerDid: viewer))
        XCTAssertLessThan(position, messages[2].sentAt, "the second-newest message from the friend is unread")
        XCTAssertGreaterThan(position, messages[3].sentAt)

        let read = try decode(BlueskyConvo.self, convo(lastMessage: message(id: "m4", sender: friend, at: 4), unreadCount: 0))
        XCTAssertEqual(read.readPosition(messages: messages, viewerDid: viewer), messages[0].sentAt)

        let beyondPage = try decode(BlueskyConvo.self, convo(lastMessage: message(id: "m4", sender: friend, at: 4), unreadCount: 9))
        XCTAssertNil(beyondPage.readPosition(messages: messages, viewerDid: viewer))
    }

    func testAdapterMapsMessagesReactionsAndPosts() throws {
        let post = """
        {"$type": "app.bsky.embed.record#view", "record": {"$type": "app.bsky.embed.record#viewRecord",
          "uri": "at://did:plc:author/app.bsky.feed.post/3abc", "cid": "x",
          "author": {"did": "did:plc:author", "handle": "author.bsky.social", "displayName": "Author"},
          "value": {"$type": "app.bsky.feed.post", "text": "A post"}}}
        """
        let reactions = """
        [{"value": "👍", "sender": {"did": "\(viewer)"}, "createdAt": "2026-10-29T10:00:05.000Z"},
         {"value": "👍", "sender": {"did": "\(friend)"}, "createdAt": "2026-10-29T10:00:06.000Z"},
         {"value": "😂", "sender": {"did": "\(friend)"}, "createdAt": "2026-10-29T10:00:07.000Z"}]
        """
        let page = try decode(BlueskyMessagesPage.self, """
        {"messages": [
          \(message(id: "m3", sender: viewer, at: 3, text: "", embed: post)),
          \(deleted(id: "m2", sender: friend, at: 2)),
          \(message(id: "m1", sender: friend, at: 1, reactions: reactions))
        ]}
        """)
        let state: [String: Any] = [
            "members": [
                viewer: ["id": viewer, "name": "You", "isSystem": false],
                friend: ["id": friend, "name": "Friend", "isSystem": false],
            ],
            "viewerDid": viewer,
            "title": "Friend",
            "subtitle": "@friend.bsky.social",
            "showsSenderNames": false,
        ]
        let adapter = BlueskyChatAdapter(client: client, convoId: "c1", title: "Friend")
        try adapter.restore(state: JSONSerialization.data(withJSONObject: state))
        let chat = try StoredChat(adapter)
        try chat.apply(ChatPage(records: page.messages.elements.map(BlueskyChatAdapter.record), earlier: nil))

        XCTAssertEqual(adapter.key, "bluesky:c1")
        let messages = chat.messages
        XCTAssertEqual(messages.map(\.id), ["m1", "m2", "m3"])
        XCTAssertEqual(messages[0].sender.name, "Friend")
        XCTAssertFalse(messages[0].isOwn)
        XCTAssertEqual(chat.reactions["m1"], [
            ChatReaction(emoji: "👍", count: 2, includesYou: true),
            ChatReaction(emoji: "😂", count: 1, includesYou: false),
        ])
        XCTAssertEqual(adapter.yourEmojis(on: "m1"), ["👍"])
        XCTAssertEqual(adapter.reactors(of: "😂", on: "m1").map(\.user.name), ["Friend"])
        XCTAssertTrue(messages[1].isDeleted)
        XCTAssertTrue(messages[2].isOwn)
        XCTAssertNil(messages[2].text)
        XCTAssertEqual(messages[2].embeds, [
            .card(title: "A post", subtitle: "Author", systemImage: "text.bubble", imageURL: nil, link: URL(string: "https://bsky.app/profile/did:plc:author/post/3abc")),
        ])
        XCTAssertEqual(adapter.info.subtitle, "@friend.bsky.social")

        let reopened = BlueskyChatAdapter(client: client, convoId: "c1", title: "Friend")
        try reopened.restore(state: XCTUnwrap(adapter.state()))
        XCTAssertEqual(try reopened.render(chat.store.window(chatKey: chat.chatKey, at: .newest(count: 10)).records).messages, messages)
    }

    private func adapter(group: Bool = false) throws -> (BlueskyChatAdapter, StoredChat<BlueskyChatAdapter>) {
        let state: [String: Any] = [
            "members": [
                viewer: ["id": viewer, "name": "You", "isSystem": false],
                friend: ["id": friend, "name": "Friend", "isSystem": false],
            ],
            "viewerDid": viewer,
            "title": group ? "Group" : "Friend",
            "subtitle": "",
            "showsSenderNames": group,
        ]
        let adapter = BlueskyChatAdapter(client: client, convoId: "c1", title: "Friend")
        try adapter.restore(state: JSONSerialization.data(withJSONObject: state))
        return try (adapter, StoredChat(adapter))
    }

    func testRepliesQuoteLoadedOlderAndUnavailableMessages() throws {
        let olderParent = """
        {"$type": "chat.bsky.convo.defs#messageView", "id": "m0", "rev": "r0", "text": "Earlier",
         "sender": {"did": "\(friend)"}, "sentAt": "2026-10-29T09:00:00.000Z"}
        """
        let loadedParent = """
        {"$type": "chat.bsky.convo.defs#messageView", "id": "m1", "rev": "r1", "text": "Hi",
         "sender": {"did": "\(friend)"}, "sentAt": "2026-10-29T10:00:01.000Z"}
        """
        let beforeJoining = #"{"$type": "chat.bsky.convo.defs#messageBeforeUserJoinedGroupView"}"#
        let page = try decode(BlueskyMessagesPage.self, """
        {"messages": [
          {"$type": "chat.bsky.convo.defs#messageView", "id": "m4", "rev": "r4", "text": "Before",
           "sender": {"did": "\(viewer)"}, "sentAt": "2026-10-29T10:00:04.000Z", "replyTo": \(beforeJoining)},
          {"$type": "chat.bsky.convo.defs#messageView", "id": "m3", "rev": "r3", "text": "Older",
           "sender": {"did": "\(viewer)"}, "sentAt": "2026-10-29T10:00:03.000Z", "replyTo": \(olderParent)},
          {"$type": "chat.bsky.convo.defs#messageView", "id": "m2", "rev": "r2", "text": "Yes",
           "sender": {"did": "\(viewer)"}, "sentAt": "2026-10-29T10:00:02.000Z", "replyTo": \(loadedParent)},
          \(message(id: "m1", sender: friend, at: 1))
        ]}
        """)
        let (adapter, chat) = try adapter()
        try chat.apply(ChatPage(records: page.messages.elements.map(BlueskyChatAdapter.record), earlier: nil))

        let messages = chat.messages
        XCTAssertTrue(adapter.canReply)
        XCTAssertEqual(messages.map(\.replyToId), [nil, "m1", "m0", "before-joining:m4"])
        XCTAssertEqual(adapter.referencedMessages.keys.sorted(), ["m0"], "only quoted messages that aren't loaded")
        XCTAssertEqual(adapter.referencedMessages["m0"]?.text, "Earlier")
        XCTAssertEqual(adapter.referencedMessages["m0"]?.sender.name, "Friend")
        XCTAssertEqual(adapter.unavailableReferences, ["before-joining:m4"])
    }

    func testGroupSystemMessagesMembersAndLock() throws {
        let stranger = "did:plc:stranger"
        let page = try decode(BlueskyMessagesPage.self, """
        {"messages": [
          {"$type": "chat.bsky.convo.defs#messageView", "id": "m3", "rev": "r3", "text": "hey",
           "sender": {"did": "\(stranger)"}, "sentAt": "2026-10-29T10:00:03.000Z"},
          {"$type": "chat.bsky.convo.defs#systemMessageView", "id": "m2", "rev": "r2", "sentAt": "2026-10-29T10:00:02.000Z",
           "data": {"$type": "chat.bsky.convo.defs#systemMessageDataAddMember", "member": {"did": "\(stranger)"},
                    "role": "standard", "addedBy": {"did": "\(viewer)"}}},
          {"$type": "chat.bsky.convo.defs#systemMessageView", "id": "m1", "rev": "r1", "sentAt": "2026-10-29T10:00:01.000Z",
           "data": {"$type": "chat.bsky.convo.defs#systemMessageDataEditGroup", "oldName": "Old", "newName": "New"}}
        ],
        "relatedProfiles": [{"did": "\(stranger)", "handle": "stranger.bsky.social", "displayName": "Stranger"}]}
        """)
        XCTAssertEqual(page.messages.elements.count, 3, "system messages decode without a sender")
        XCTAssertNil(page.messages.elements[1].sender)
        XCTAssertFalse(page.messages.elements[1].isFromOthers(viewerDid: viewer))

        let (adapter, chat) = try adapter(group: true)
        // The page's related profiles name senders beyond the chat's few members, as a fetch applies them.
        let state: [String: Any] = [
            "members": [
                viewer: ["id": viewer, "name": "You", "isSystem": false],
                stranger: ["id": stranger, "name": "Stranger", "isSystem": false],
            ],
            "viewerDid": viewer, "title": "New", "subtitle": "3 members", "showsSenderNames": true, "isReadOnly": true,
        ]
        try adapter.restore(state: JSONSerialization.data(withJSONObject: state))
        try chat.apply(ChatPage(records: page.messages.elements.map(BlueskyChatAdapter.record), earlier: nil))

        let messages = chat.messages
        XCTAssertEqual(messages.map(\.text), ["The group was renamed \"New\"", "You added Stranger", "hey"])
        XCTAssertTrue(messages[0].sender.isSystem)
        XCTAssertEqual(messages[2].sender.name, "Stranger")
        XCTAssertTrue(adapter.isReadOnly)
    }

    func testGroupConvoSummary() throws {
        let convo = try decode(BlueskyConvo.self, """
        {"id": "g1", "rev": "r", "status": "accepted", "unreadCount": 0,
         "kind": {"$type": "chat.bsky.convo.defs#groupConvo", "name": "Weekend", "memberCount": 5, "lockStatus": "unlocked"},
         "members": [{"did": "\(viewer)", "handle": "me.bsky.social"}, {"did": "\(friend)", "handle": "friend.bsky.social", "displayName": "Friend"}],
         "lastMessage": {"$type": "chat.bsky.convo.defs#systemMessageView", "id": "s1", "rev": "r1", "sentAt": "2026-10-29T10:00:01.000Z",
           "data": {"$type": "chat.bsky.convo.defs#systemMessageDataMemberLeave", "member": {"did": "\(friend)"}}}}
        """)
        XCTAssertTrue(convo.isGroup(viewerDid: viewer), "a group of two is still a group")
        XCTAssertFalse(convo.isLocked)
        let summary = BlueskyClient.chatSummary(convo, viewerDid: viewer)
        XCTAssertEqual(summary.title, "Weekend")
        XCTAssertNil(summary.avatarURL)
        XCTAssertEqual(summary.preview, "Friend left")
    }

    func testMentionFacetsAsUTF16Ranges() throws {
        // "👋 @friend.bsky.social hi": the emoji is 4 UTF-8 bytes but 2 UTF-16 units.
        let page = try decode(BlueskyMessagesPage.self, """
        {"messages": [{"$type": "chat.bsky.convo.defs#messageView", "id": "m1", "rev": "r1",
          "text": "👋 @friend.bsky.social hi", "sender": {"did": "\(friend)"}, "sentAt": "2026-10-29T10:00:01.000Z",
          "facets": [{"index": {"byteStart": 5, "byteEnd": 24}, "features": [{"$type": "app.bsky.richtext.facet#mention", "did": "\(viewer)"}]},
                     {"index": {"byteStart": 25, "byteEnd": 99}, "features": [{"$type": "app.bsky.richtext.facet#mention", "did": "\(viewer)"}]}]}]}
        """)
        let (_, chat) = try adapter()
        try chat.apply(ChatPage(records: page.messages.elements.map(BlueskyChatAdapter.record), earlier: nil))
        let message = try XCTUnwrap(chat.messages.first)
        XCTAssertEqual(message.mentions, [ChatMessageMention(range: NSRange(location: 3, length: 19), userId: viewer)], "a facet past the text is dropped")
        XCTAssertEqual(try (XCTUnwrap(message.text) as NSString).substring(with: message.mentions[0].range), "@friend.bsky.social")
    }

    func testRichTextFindsLinksAndMentionsByBytes() {
        let text = "é see https://bsky.app/profile/a.b and (@alice.bsky.social) not me@mail.com or @nodot"
        let links = BlueskyRichText.links(in: text)
        XCTAssertEqual(links.map(\.url), ["https://bsky.app/profile/a.b"])
        XCTAssertEqual(links.first?.bytes, 7 ..< 35, "é takes two bytes")
        let mentions = BlueskyRichText.mentions(in: text)
        XCTAssertEqual(mentions.map(\.handle), ["alice.bsky.social"])
        let bytes = Array(text.utf8)
        XCTAssertEqual(mentions.first.map { String(decoding: bytes[$0.bytes], as: UTF8.self) }, "@alice.bsky.social")
    }

    func testOnlySharedPostsForwardNatively() throws {
        let post = """
        {"$type": "app.bsky.embed.record#view", "record": {"$type": "app.bsky.embed.record#viewRecord",
          "uri": "at://did:plc:author/app.bsky.feed.post/3abc", "cid": "bafycid",
          "author": {"did": "did:plc:author", "handle": "author.bsky.social"}, "value": {"text": "A post"}}}
        """
        let page = try decode(BlueskyMessagesPage.self, """
        {"messages": [\(message(id: "m2", sender: friend, at: 2, text: "look", embed: post)), \(message(id: "m1", sender: friend, at: 1))]}
        """)
        let (adapter, chat) = try adapter()
        try chat.apply(ChatPage(records: page.messages.elements.map(BlueskyChatAdapter.record), earlier: nil))
        let messages = chat.messages
        XCTAssertNil(adapter.forwardReference(for: messages[0]), "text goes as a copy")
        let reference = try XCTUnwrap(adapter.forwardReference(for: messages[1]))
        let decoded = try JSONSerialization.jsonObject(with: Data(reference.utf8)) as? [String: String]
        XCTAssertEqual(decoded, ["text": "look", "uri": "at://did:plc:author/app.bsky.feed.post/3abc", "cid": "bafycid"])
    }
}

import Foundation
@testable import StupidSocialCore
import XCTest

/// LinkedIn Voyager and messenger GraphQL payloads shaped like those `scripts/linkedin-web-client.py` recorded
/// (synthetic names, ids and text), mapped without the network or the UI.
@MainActor
final class LinkedInTests: XCTestCase {
    private let me = "urn:li:fsd_profile:ME000"
    private let friend = "urn:li:fsd_profile:FRIEND1"
    private let conversation = "urn:li:msg_conversation:(urn:li:fsd_profile:ME000,2-THREAD==)"

    private func messageUrn(_ n: Int) -> String {
        "urn:li:msg_message:(urn:li:fsd_profile:ME000,2-M\(n)==)"
    }

    private func participant(_ urn: String, first: String, last: String) -> String {
        """
        {"hostIdentityUrn": "\(urn)", "entityUrn": "urn:li:msg_messagingParticipant:\(urn)",
         "participantType": {"member": {"firstName": {"text": "\(first)", "attributes": []}, "lastName": {"text": "\(last)", "attributes": []},
           "profileUrl": "https://www.linkedin.com/in/\(first.lowercased())",
           "profilePicture": {"rootUrl": "https://media.licdn.com/dms/image/\(first)/", "artifacts": [
             {"width": 100, "height": 100, "fileIdentifyingUrlPathSegment": "100.jpg"},
             {"width": 400, "height": 400, "fileIdentifyingUrlPathSegment": "400.jpg"}]}},
           "organization": null, "custom": null, "agent": null}}
        """
    }

    private func message(_ n: Int, from sender: String, text: String, at ms: Int64, format: String = "DEFAULT", reactions: String = "[]", render: String = "[]") -> String {
        """
        {"entityUrn": "\(messageUrn(n))", "deliveredAt": \(ms),
         "sender": {"hostIdentityUrn": "\(sender)", "entityUrn": "urn:li:msg_messagingParticipant:\(sender)"},
         "actor": \(sender == me ? participant(me, first: "Me", last: "Self") : participant(friend, first: "Pat", last: "Friend")),
         "body": {"text": "\(text)", "attributes": []}, "subject": null, "messageBodyRenderFormat": "\(format)",
         "reactionSummaries": \(reactions), "renderContent": \(render), "renderContentFallbackText": null}
        """
    }

    private func conversationJSON(unread: Int, lastReadAt: Int64, lastActivityAt: Int64, last: String, muted: Bool = false) -> String {
        """
        {"entityUrn": "\(conversation)", "conversationParticipants": [\(participant(me, first: "Me", last: "Self")), \(participant(friend, first: "Pat", last: "Friend"))],
         "unreadCount": \(unread), "lastActivityAt": \(lastActivityAt), "lastReadAt": \(lastReadAt), "read": \(unread == 0), "groupChat": false,
         "title": null, "notificationStatus": "\(muted ? "MUTE" : "ACTIVE")", "conversationUrl": "https://www.linkedin.com/messaging/thread/2-THREAD==/",
         "messages": {"elements": [\(last)]}}
        """
    }

    private let meJSON = """
    {"data": {"*miniProfile": "urn:li:fs_miniProfile:ME000"},
     "included": [{"dashEntityUrn": "urn:li:fsd_profile:ME000", "firstName": "Me", "lastName": "Self", "publicIdentifier": "me-self",
       "picture": {"rootUrl": "https://media.licdn.com/dms/image/me/", "artifacts": [{"width": 200, "height": 200, "fileIdentifyingUrlPathSegment": "200.jpg"}]}}]}
    """

    // MARK: Notifications

    func testNotificationCards() throws {
        let json = """
        {"data": {"*elements": ["urn:li:fsd_notificationCard:(JOB_CHANGE_PROP,urn:li:none)", "urn:li:fsd_notificationCard:(REACTION_TO_POST,urn:li:activity:1)"]},
         "included": [
          {"$type": "com.linkedin.voyager.dash.identity.profile.Profile", "entityUrn": "urn:li:fsd_profile:FRIEND1",
           "profilePicture": {"displayImageReference": {"vectorImage": {"rootUrl": "https://media.licdn.com/p/", "artifacts": [
             {"width": 100, "height": 100, "fileIdentifyingUrlPathSegment": "100.jpg"}, {"width": 200, "height": 200, "fileIdentifyingUrlPathSegment": "200.jpg"}]}}}},
          {"$type": "com.linkedin.voyager.dash.identity.notifications.Card", "entityUrn": "urn:li:fsd_notificationCard:(JOB_CHANGE_PROP,urn:li:none)",
           "headline": {"text": "Congratulate Pat Friend on a new position at Acme. View more network updates."},
           "read": false, "publishedAt": 1794170298472,
           "cardAction": {"actionTarget": "/mynetwork/catch-up/all?highlightedUrns=List(x)"},
           "headerImage": {"actionTarget": "/in/pat%2Dfriend", "accessibilityText": "View Pat Friend’s profile",
             "attributes": [{"detailData": {"*profilePicture": "urn:li:fsd_profile:FRIEND1"}}]}},
          {"$type": "com.linkedin.voyager.dash.identity.notifications.Card", "entityUrn": "urn:li:fsd_notificationCard:(REACTION_TO_POST,urn:li:activity:1)",
           "headline": {"text": "Pat Friend reacted to your post."}, "read": true, "publishedAt": 1794000000000,
           "contentPrimaryText": {"text": "My post"}, "cardAction": {"actionTarget": "https://www.linkedin.com/feed/update/urn:li:activity:1/"}}
         ]}
        """
        let cards = try LinkedInParser.notificationCards(from: Data(json.utf8))
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(cards[0].kind, "JOB_CHANGE_PROP")
        XCTAssertEqual(cards[0].actorName, "Pat Friend")
        XCTAssertEqual(cards[0].imageURL?.absoluteString, "https://media.licdn.com/p/200.jpg")
        XCTAssertEqual(cards[0].url?.absoluteString, "https://www.linkedin.com/mynetwork/catch-up/all?highlightedUrns=List(x)")
        XCTAssertFalse(cards[0].read)

        let item = LinkedInNotificationSource.item(from: cards[0], accountId: "linkedin-1")
        XCTAssertEqual(item.text, "Congratulate Pat Friend on a new position at Acme.")
        XCTAssertEqual(item.actors.first?.username, "pat-friend")
        XCTAssertEqual(item.type, .unknown)
        XCTAssertEqual(item.timestamp, Date(timeIntervalSince1970: 1_794_170_298.472))

        let reaction = LinkedInNotificationSource.item(from: cards[1], accountId: "linkedin-1")
        XCTAssertEqual(reaction.type, .reaction)
        XCTAssertEqual(reaction.target?.text, "My post")
        XCTAssertEqual(reaction.target?.url?.absoluteString, "https://www.linkedin.com/feed/update/urn:li:activity:1/")
        XCTAssertNil(reaction.actors.first?.displayName)
    }

    func testNotificationTypesAndNames() {
        XCTAssertEqual(LinkedInNotificationSource.type(of: "MENTION_IN_COMMENT"), .mention)
        XCTAssertEqual(LinkedInNotificationSource.type(of: "COMMENT_ON_POST"), .reply)
        XCTAssertEqual(LinkedInNotificationSource.type(of: "INVITATION_ACCEPTED"), .follow)
        XCTAssertEqual(LinkedInParser.actorName(fromAccessibilityText: "View Sam Jones’ profile"), "Sam Jones")
        XCTAssertEqual(LinkedInParser.actorName(fromAccessibilityText: "View Ann's profile"), "Ann")
        XCTAssertNil(LinkedInParser.actorName(fromAccessibilityText: "Company logo"))
        XCTAssertEqual(LinkedInParser.kind(of: "urn:li:fsd_notificationCard:(EDUCATION_PROP,urn:li:uniqueSuffix:(urn:li:none,x))"), "EDUCATION_PROP")
        XCTAssertEqual(LinkedInClient.restli("urn:li:msg_conversation:(a,2-b==)"), "urn%3Ali%3Amsg_conversation%3A%28a%2C2-b%3D%3D%29")
    }

    func testMe() throws {
        let me = try LinkedInParser.me(from: Data(meJSON.utf8))
        XCTAssertEqual(me.profileUrn, self.me)
        XCTAssertEqual(me.name, "Me Self")
        XCTAssertEqual(me.publicIdentifier, "me-self")
        XCTAssertEqual(me.avatarURL?.absoluteString, "https://media.licdn.com/dms/image/me/200.jpg")
    }

    // MARK: Chats list

    func testChatSummary() throws {
        let json = conversationJSON(unread: 2, lastReadAt: 1000, lastActivityAt: 3000, last: message(3, from: me, text: "see you", at: 3000), muted: true)
        let parsed = try JSONDecoder().decode(LinkedInConversation.self, from: Data(json.utf8))
        let summary = LinkedInClient.chatSummary(parsed, viewerUrn: me)
        XCTAssertEqual(summary.title, "Pat Friend")
        XCTAssertEqual(summary.preview, "You: see you")
        XCTAssertEqual(summary.unreadCount, 2)
        XCTAssertTrue(summary.isMuted)
        XCTAssertTrue(summary.titleNamesPeople)
        XCTAssertEqual(summary.avatarURL?.absoluteString, "https://media.licdn.com/dms/image/Pat/400.jpg")
        XCTAssertEqual(summary.destination, .linkedin(conversationUrn: conversation))
    }

    // MARK: Adapter

    private func stubbedClient() -> LinkedInClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkedInURLProtocol.self]
        let store = KeychainCredentialStore(service: "linkedin-tests", prefersSynchronizable: false, allowsInsecureFallback: true).scoped(to: "linkedin-test-account")
        _ = try? store.saveLinkedInCredentials(LinkedInCredentials(liAt: "test-li-at", jsessionId: "\"ajax:123\""))
        return LinkedInClient(credentialStore: store, session: URLSession(configuration: configuration))
    }

    private func routes(conversation conversationBody: String, messages: [String]) -> (URLRequest, Data) -> (Int, String) {
        let meJSON = meJSON
        return { request, _ in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/voyager/api/me") { return (200, meJSON) }
            if url.contains("messengerConversations.fb3eab") {
                return (200, #"{"data": {"messengerConversationsById": "# + conversationBody + "}}")
            }
            if url.contains("messengerMessages.5846ee") {
                return (200, #"{"data": {"messengerMessagesBySyncToken": {"elements": ["# + messages.joined(separator: ",") + "]}}}")
            }
            if request.httpMethod == "POST" {
                if url.contains("action=createMessage") {
                    return (200, #"{"value": {"entityUrn": "urn:li:msg_message:(urn:li:fsd_profile:ME000,2-NEW==)", "deliveredAt": 9000}}"#)
                }
                return (204, "")
            }
            return (404, "{}")
        }
    }

    func testAdapterMapsMessagesAndMarksReadOnlyAtTheNewest() async throws {
        let quoted = message(1, from: me, text: "lunch?", at: 1000)
        let reply = message(4, from: friend, text: "sure", at: 4000, render: """
        [{"repliedMessageContent": {"messageBody": {"text": "older question", "attributes": []}, "originalMessage": {"entityUrn": "\(messageUrn(0))"},
          "originalSender": \(participant(me, first: "Me", last: "Self")), "originalSendAt": 500}}]
        """)
        let messages = [
            message(5, from: friend, text: "", at: 5000, render: #"[{"externalMedia": {"title": "wave", "media": {"url": "https://media.tenor.com/a.gif", "originalWidth": 200, "originalHeight": 100}}}]"#),
            reply,
            message(3, from: friend, text: "edited text", at: 3000, format: "EDITED", reactions: #"[{"emoji": "👍", "count": 2, "viewerReacted": true}]"#),
            message(2, from: me, text: "", at: 2000, format: "RECALLED"),
            quoted,
        ]
        LinkedInURLProtocol.reset()
        LinkedInURLProtocol.handler = routes(
            conversation: conversationJSON(unread: 2, lastReadAt: 3500, lastActivityAt: 5000, last: messages[0]),
            messages: messages,
        )
        let adapter = LinkedInChatAdapter(client: stubbedClient(), accountId: "linkedin-test-account", conversationUrn: conversation, title: "Pat Friend")
        let chat = try StoredChat(adapter)
        try await chat.loadNewest()

        XCTAssertEqual(chat.messages.map(\.id), [1, 2, 3, 4, 5].map(messageUrn))
        XCTAssertTrue(chat.messages[1].isDeleted)
        XCTAssertTrue(chat.messages[2].isEdited)
        XCTAssertEqual(chat.reactions[messageUrn(3)], [ChatReaction(emoji: "👍", count: 2, includesYou: true)])
        XCTAssertEqual(adapter.yourEmojis(on: messageUrn(3)), ["👍"])
        XCTAssertEqual(chat.messages[3].replyToId, messageUrn(0))
        XCTAssertEqual(adapter.referencedMessages[messageUrn(0)]?.text, "older question")
        XCTAssertEqual(adapter.referencedMessages[messageUrn(0)]?.isOwn, true)
        guard case let .image(url, ratio, _, _, _) = chat.messages[4].embeds.first else { return XCTFail("GIF") }
        XCTAssertEqual(url.absoluteString, "https://media.tenor.com/a.gif")
        XCTAssertEqual(ratio, 2)
        XCTAssertEqual(adapter.info.avatarUserId, friend)
        XCTAssertFalse(adapter.info.showsSenderNames)
        XCTAssertTrue(adapter.canDelete(chat.messages[0]))
        XCTAssertFalse(adapter.canDelete(chat.messages[2]))
        XCTAssertEqual(adapter.editableText(of: chat.messages[0]), "lunch?")

        XCTAssertFalse(adapter.isAfterReadPosition(chat.messages[2]))
        XCTAssertTrue(adapter.isAfterReadPosition(chat.messages[3]))
        // Read state is per conversation: seeing the reply alone leaves the newer GIF unread on LinkedIn.
        XCTAssertNil(adapter.markRead(upTo: chat.messages[3]))
        let send = try XCTUnwrap(adapter.markRead(upTo: chat.messages[4]))
        LinkedInURLProtocol.requests = []
        try await send()
        let request = try XCTUnwrap(LinkedInURLProtocol.requests.first)
        XCTAssertEqual(request.url, "https://www.linkedin.com/voyager/api/voyagerMessagingDashMessengerConversations?ids=List(\(LinkedInClient.restli(conversation)))")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: [String: [String: [String: [String: Bool]]]]])
        XCTAssertEqual(body["entities"]?[conversation]?["patch"]?["$set"]?["read"], true)
        XCTAssertEqual(request.headers["csrf-token"], "ajax:123")
        XCTAssertEqual(request.headers["Cookie"], #"li_at=test-li-at; JSESSIONID="ajax:123""#)
        XCTAssertNil(adapter.markRead(upTo: chat.messages[4]))
    }

    func testSendQuotesTheRepliedMessage() async throws {
        let messages = [message(1, from: friend, text: "question", at: 1000)]
        LinkedInURLProtocol.reset()
        LinkedInURLProtocol.handler = routes(conversation: conversationJSON(unread: 0, lastReadAt: 1000, lastActivityAt: 1000, last: messages[0]), messages: messages)
        let adapter = LinkedInChatAdapter(client: stubbedClient(), accountId: "linkedin-test-account", conversationUrn: conversation, title: "Pat Friend")
        let chat = try StoredChat(adapter)
        try await chat.loadNewest()
        LinkedInURLProtocol.requests = []

        let id = try await adapter.send(ChatOutgoing(text: "answer", attachment: nil, replyToId: messageUrn(1)))
        XCTAssertEqual(id, "urn:li:msg_message:(urn:li:fsd_profile:ME000,2-NEW==)")
        let create = try XCTUnwrap(LinkedInURLProtocol.requests.first { $0.url.contains("action=createMessage") })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: create.body) as? [String: Any])
        XCTAssertEqual(body["mailboxUrn"] as? String, me)
        let sent = try XCTUnwrap(body["message"] as? [String: Any])
        XCTAssertEqual(sent["conversationUrn"] as? String, conversation)
        XCTAssertEqual((sent["body"] as? [String: Any])?["text"] as? String, "answer")
        let quote = try XCTUnwrap(((sent["renderContentUnions"] as? [[String: Any]])?.first?["repliedMessageContent"]) as? [String: Any])
        XCTAssertEqual(quote["originalMessageUrn"] as? String, messageUrn(1))
        XCTAssertEqual(quote["originalSenderUrn"] as? String, "urn:li:msg_messagingParticipant:\(friend)")
        XCTAssertEqual(quote["originalSendAt"] as? Int, 1000)
    }

    // MARK: Realtime

    /// A `DecoratedEvent` as the stream sends it: the topic and the decorated query's `result`.
    private func decorated(_ topic: String, field: String, result: String) -> Data {
        Data("""
        {"com.linkedin.realtimefrontend.DecoratedEvent": {"topic": "urn:li-realtime:\(topic):urn:li-realtime:myself",
          "payload": {"data": {"_type": "x", "\(field)": {"result": \(result)}}}}}
        """.utf8)
    }

    private func liveMessage(_ n: Int, from sender: String, text: String, at ms: Int64, format: String = "DEFAULT") -> String {
        let plain = message(n, from: sender, text: text, at: ms, format: format)
        return String(plain.dropLast()) + #", "conversation": {"entityUrn": "\#(conversation)"}}"#
    }

    func testRealtimeEventsParse() {
        XCTAssertNotNil(LinkedInLiveFeed.parse(Data(#"{"com.linkedin.realtimefrontend.ClientConnection": {"id": "c", "personalTopics": []}}"#.utf8)).flatMap {
            if case .opened = $0 { true } else { nil }
        })
        XCTAssertNil(LinkedInLiveFeed.parse(Data(#"{"com.linkedin.realtimefrontend.Heartbeat": {}}"#.utf8)))
        XCTAssertNil(LinkedInLiveFeed.parse(decorated("tabBadgeUpdateTopic", field: "value", result: "{}")))

        guard case let .event(.message(conversationUrn, parsedMessage)) = LinkedInLiveFeed.parse(decorated(
            "messagesTopic", field: "doDecorateMessageMessengerRealtimeDecoration", result: liveMessage(7, from: friend, text: "hi", at: 7000),
        )) else { return XCTFail("message") }
        XCTAssertEqual(conversationUrn, conversation)
        XCTAssertEqual(parsedMessage.entityUrn, messageUrn(7))

        guard case let .event(.reaction(reacted, summary)) = LinkedInLiveFeed.parse(decorated(
            "messageReactionSummariesTopic", field: "doDecorateRealtimeReactionSummaryMessengerRealtimeDecoration",
            result: #"{"reactionAdded": true, "actor": \#(participant(friend, first: "Pat", last: "Friend")), "message": {"entityUrn": "\#(messageUrn(7))"}, "reactionSummary": {"count": 2, "firstReactedAt": 1, "emoji": "👍", "viewerReacted": false}}"#,
        )) else { return XCTFail("reaction") }
        XCTAssertEqual(reacted, messageUrn(7))
        XCTAssertEqual(summary.count, 2)

        guard case let .event(.typing(typingIn, person)) = LinkedInLiveFeed.parse(decorated(
            "typingIndicatorsTopic", field: "doDecorateTypingIndicatorMessengerRealtimeDecoration",
            result: #"{"conversation": {"entityUrn": "\#(conversation)"}, "typingParticipant": \#(participant(friend, first: "Pat", last: "Friend"))}"#,
        )) else { return XCTFail("typing") }
        XCTAssertEqual(typingIn, conversation)
        XCTAssertEqual(person.name, "Pat Friend")

        guard case let .event(.conversation(updated)) = LinkedInLiveFeed.parse(decorated(
            "conversationsTopic", field: "doDecorateConversationMessengerRealtimeDecoration",
            result: conversationJSON(unread: 0, lastReadAt: 9000, lastActivityAt: 9000, last: message(1, from: me, text: "x", at: 1000)),
        )) else { return XCTFail("conversation") }
        XCTAssertEqual(updated.unreadCount, 0)
    }

    func testAdapterAppliesLiveEvents() async throws {
        let messages = [message(1, from: friend, text: "question", at: 1000)]
        LinkedInURLProtocol.reset()
        LinkedInURLProtocol.handler = routes(conversation: conversationJSON(unread: 0, lastReadAt: 1000, lastActivityAt: 1000, last: messages[0]), messages: messages)
        let adapter = LinkedInChatAdapter(client: stubbedClient(), accountId: "linkedin-test-account", conversationUrn: conversation, title: "Pat Friend")
        let chat = try StoredChat(adapter)
        try await chat.loadNewest()
        XCTAssertEqual(adapter.pollInterval, .seconds(10), "without a live feed it polls quickly")

        let participant = try JSONDecoder().decode(LinkedInParticipant.self, from: Data(participant(friend, first: "Pat", last: "Friend").utf8))
        adapter.handle(.typing(conversationUrn: conversation, participant))
        XCTAssertEqual(adapter.typingNames, ["Pat Friend"])
        adapter.handle(.typing(conversationUrn: "urn:li:msg_conversation:(other)", participant))
        XCTAssertEqual(adapter.typingNames, ["Pat Friend"])

        let live = try JSONDecoder().decode(LinkedInMessage.self, from: Data(message(2, from: friend, text: "answer", at: 2000).utf8))
        adapter.handle(.message(conversationUrn: conversation, live))
        XCTAssertEqual(chat.messages.map(\.id), [messageUrn(1), messageUrn(2)])
        XCTAssertEqual(adapter.typingNames, [], "a message ends its sender's typing")
        XCTAssertTrue(adapter.isAfterReadPosition(chat.messages[1]))

        adapter.handle(.reaction(messageUrn: messageUrn(2), LinkedInMessage.ReactionSummary(emoji: "🎉", count: 1, viewerReacted: false)))
        XCTAssertEqual(chat.reactions[messageUrn(2)], [ChatReaction(emoji: "🎉", count: 1, includesYou: false)])
        adapter.handle(.reaction(messageUrn: messageUrn(2), LinkedInMessage.ReactionSummary(emoji: "🎉", count: 0, viewerReacted: false)))
        XCTAssertNil(chat.reactions[messageUrn(2)])

        let recalled = try JSONDecoder().decode(LinkedInMessage.self, from: Data(message(2, from: friend, text: "", at: 2000, format: "RECALLED").utf8))
        adapter.handle(.message(conversationUrn: conversation, recalled))
        XCTAssertTrue(chat.messages[1].isDeleted)
    }

    // MARK: Media, mentions, receipts, mute and archive

    /// Routes for an upload: the metadata answer, then the `PUT`, then the rest as `routes` answers them.
    private func uploadRoutes(conversation conversationBody: String, messages: [String], receipts: String = "[]") -> (URLRequest, Data) -> (Int, String) {
        let base = routes(conversation: conversationBody, messages: messages)
        return { request, body in
            let url = request.url?.absoluteString ?? ""
            if url.contains("voyagerVideoDashMediaUploadMetadata") {
                return (200, #"{"value": {"urn": "urn:li:digitalmediaAsset:ASSET1", "type": "SINGLE", "singleUploadUrl": "https://www.linkedin.com/dms-uploads/sp/ASSET1/0?ut=x", "singleUploadHeaders": {"media-type-family": "STILLIMAGE"}}}"#)
            }
            if url.contains("/dms-uploads/") { return (201, "") }
            if url.contains("messengerSeenReceipts.") {
                return (200, #"{"data": {"messengerSeenReceiptsByConversation": {"elements": "# + receipts + "}}}")
            }
            return base(request, body)
        }
    }

    private func sentMessage() throws -> [String: Any] {
        let create = try XCTUnwrap(LinkedInURLProtocol.requests.first { $0.url.contains("action=createMessage") })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: create.body) as? [String: Any])
        return try XCTUnwrap(body["message"] as? [String: Any])
    }

    func testSendsPhotosFilesAndVoiceMessages() async throws {
        let messages = [message(1, from: friend, text: "question", at: 1000)]
        LinkedInURLProtocol.reset()
        LinkedInURLProtocol.handler = uploadRoutes(conversation: conversationJSON(unread: 0, lastReadAt: 1000, lastActivityAt: 1000, last: messages[0]), messages: messages)
        let adapter = LinkedInChatAdapter(client: stubbedClient(), accountId: "linkedin-test-account", conversationUrn: conversation, title: "Pat Friend")
        let chat = try StoredChat(adapter)
        try await chat.loadNewest()
        XCTAssertTrue(adapter.acceptsAttachments)

        LinkedInURLProtocol.requests = []
        let photo = ChatAttachment(data: Data([1, 2, 3]), mimeType: "image/png", filename: "photo.png", isImage: true)
        _ = try await adapter.send(ChatOutgoing(text: "look", attachment: photo, replyToId: nil))
        let metadata = try XCTUnwrap(LinkedInURLProtocol.requests.first { $0.url.contains("voyagerVideoDashMediaUploadMetadata?action=upload") })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: metadata.body) as? [String: AnyHashable], ["mediaUploadType": "MESSAGING_PHOTO_ATTACHMENT", "fileSize": 3, "filename": "photo.png"])
        let put = try XCTUnwrap(LinkedInURLProtocol.requests.first { $0.method == "PUT" })
        XCTAssertEqual(put.url, "https://www.linkedin.com/dms-uploads/sp/ASSET1/0?ut=x")
        XCTAssertEqual(put.body, Data([1, 2, 3]))
        XCTAssertEqual(put.headers["media-type-family"], "STILLIMAGE")
        XCTAssertEqual(put.headers["Content-Type"], "image/png")
        var sent = try sentMessage()
        XCTAssertEqual((sent["body"] as? [String: Any])?["text"] as? String, "look")
        let file = try XCTUnwrap((sent["renderContentUnions"] as? [[String: Any]])?.first?["file"] as? [String: AnyHashable])
        XCTAssertEqual(file, ["assetUrn": "urn:li:digitalmediaAsset:ASSET1", "byteSize": 3, "mediaType": "image/png", "name": "photo.png"])

        LinkedInURLProtocol.requests = []
        let pdf = ChatAttachment(data: Data([4]), mimeType: "application/pdf", filename: "cv.pdf", isImage: false)
        _ = try await adapter.send(ChatOutgoing(text: "", attachment: pdf, replyToId: nil))
        let fileMetadata = try XCTUnwrap(LinkedInURLProtocol.requests.first { $0.url.contains("voyagerVideoDashMediaUploadMetadata") })
        XCTAssertEqual(try (JSONSerialization.jsonObject(with: fileMetadata.body) as? [String: Any])?["mediaUploadType"] as? String, "MESSAGING_FILE_ATTACHMENT")

        LinkedInURLProtocol.requests = []
        let recording = FileManager.default.temporaryDirectory.appending(path: "linkedin-voice-\(UUID().uuidString).m4a")
        try Data([9, 9]).write(to: recording)
        _ = try await adapter.send(voice: ChatVoiceNote(fileURL: recording, duration: 1.25, waveform: []), replyToId: nil)
        let voiceMetadata = try XCTUnwrap(LinkedInURLProtocol.requests.first { $0.url.contains("voyagerVideoDashMediaUploadMetadata") })
        XCTAssertEqual(try (JSONSerialization.jsonObject(with: voiceMetadata.body) as? [String: Any])?["mediaUploadType"] as? String, "VOICE_MESSAGE")
        sent = try sentMessage()
        let audio = try XCTUnwrap((sent["renderContentUnions"] as? [[String: Any]])?.first?["audio"] as? [String: AnyHashable])
        XCTAssertEqual(audio, ["assetUrn": "urn:li:digitalmediaAsset:ASSET1", "duration": 1250])

        LinkedInURLProtocol.requests = []
        let large = ChatAttachment(data: Data(count: LinkedInClient.maxUploadBytes + 1), mimeType: "video/mp4", filename: "long.mp4", isImage: false)
        do {
            _ = try await adapter.send(ChatOutgoing(text: "", attachment: large, replyToId: nil))
            XCTFail("over the limit")
        } catch {}
        XCTAssertTrue(LinkedInURLProtocol.requests.isEmpty, "nothing is uploaded over 20 MB")
    }

    func testMediaLoadsWithTheSessionAndMentionsAndReceiptsMap() async throws {
        let media = "https://www.linkedin.com/dms/prv/image/v2/ASSET/messaging-image-720/B/0/1?m=x&t=y"
        let voice = "https://www.linkedin.com/dms/prv/vid/v2/VOICE/messaging-audio-analyzed/B/0/1?m=x&t=y"
        let mentioning = """
        {"entityUrn": "\(messageUrn(2))", "deliveredAt": 2000,
         "sender": {"hostIdentityUrn": "\(friend)", "entityUrn": "urn:li:msg_messagingParticipant:\(friend)"},
         "body": {"text": "hey Me Self look", "attributes": [{"start": 4, "length": 7, "attributeKind": {"bold": null, "entity": {"urn": "\(me)"}}}]},
         "messageBodyRenderFormat": "DEFAULT", "reactionSummaries": [], "renderContent": [{"vectorImage": {"rootUrl": "\(media)", "artifacts": []}}]}
        """
        let messages = [
            message(4, from: me, text: "later", at: 4000),
            message(3, from: me, text: "", at: 3000, render: #"[{"audio": {"duration": 1500, "url": "\#(voice)"}}]"#),
            mentioning,
        ]
        LinkedInURLProtocol.reset()
        LinkedInURLProtocol.handler = uploadRoutes(
            conversation: conversationJSON(unread: 0, lastReadAt: 4000, lastActivityAt: 4000, last: messages[0]),
            messages: messages,
            receipts: #"[{"seenAt": 3500, "message": {"entityUrn": "\#(messageUrn(3))"}, "seenByParticipant": {"hostIdentityUrn": "\#(friend)"}}]"#,
        )
        let adapter = LinkedInChatAdapter(client: stubbedClient(), accountId: "acct", conversationUrn: conversation, title: "Pat Friend")
        let chat = try StoredChat(adapter)
        try await chat.loadNewest()
        let shown = chat.messages
        XCTAssertEqual(shown.map(\.id), [2, 3, 4].map(messageUrn))

        guard case let .image(url, _, _, _, _) = shown[0].embeds.first else { return XCTFail("photo") }
        XCTAssertEqual(url.scheme, "limedia")
        XCTAssertEqual(LinkedInMediaURL.parse(url)?.accountId, "acct")
        XCTAssertEqual(LinkedInMediaURL.parse(url)?.url.absoluteString, media)
        XCTAssertEqual(try LinkedInMediaURL.make(XCTUnwrap(URL(string: "https://media.licdn.com/dms/image/a.jpg")), accountId: "acct").scheme, "https", "public media loads as it is")
        XCTAssertEqual(shown[0].mentions, [ChatMessageMention(range: NSRange(location: 4, length: 7), userId: me)])
        guard case let .voice(previewId, duration, _) = shown[1].embeds.first else { return XCTFail("voice") }
        XCTAssertEqual(URL(string: previewId).flatMap(LinkedInMediaURL.parse)?.url.absoluteString, voice)
        XCTAssertEqual(duration, 1.5)

        XCTAssertNil(adapter.receipt(for: shown[0]), "only the user's own messages have receipts")
        XCTAssertEqual(adapter.receipt(for: shown[1]), .seen)
        XCTAssertEqual(adapter.receipt(for: shown[2]), .sent)
        adapter.handle(.seen(LinkedInSeenReceipt(seenAt: 4500, message: .init(entityUrn: messageUrn(4)), seenByParticipant: .init(hostIdentityUrn: friend))))
        XCTAssertEqual(adapter.receipt(for: shown[2]), .seen)
        adapter.handle(.seen(LinkedInSeenReceipt(seenAt: 9000, message: .init(entityUrn: "urn:li:msg_message:(other)"), seenByParticipant: .init(hostIdentityUrn: friend))))
        XCTAssertNotNil(adapter.state().flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["seenAt"])

        // Mentions are written as `@<urn>` in the composer and sent by position.
        XCTAssertEqual(adapter.mentionNames, [friend: "Pat Friend"])
        XCTAssertEqual(adapter.mentionSuggestions(for: "pa"), [], "one-to-one chats offer no mentions")
        let resolved = LinkedInChatAdapter.resolvingMentions(in: "hi @\(friend) and @urn:li:fsd_profile:NOBODY", names: adapter.mentionNames)
        XCTAssertEqual(resolved.text, "hi Pat Friend and @urn:li:fsd_profile:NOBODY")
        XCTAssertEqual(resolved.mentions, [LinkedInMention(start: 3, length: 10, urn: friend)])
        XCTAssertEqual(LinkedInChatAdapter.writingMentions(of: LinkedInText(text: "hi Pat Friend", mentions: resolved.mentions)), "hi @\(friend)")

        LinkedInURLProtocol.requests = []
        _ = try await adapter.send(ChatOutgoing(text: "hi @\(friend)", attachment: nil, replyToId: nil))
        let body = try XCTUnwrap(sentMessage()["body"] as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "hi Pat Friend")
        let attribute = try XCTUnwrap((body["attributes"] as? [[String: Any]])?.first)
        XCTAssertEqual(attribute["start"] as? Int, 3)
        XCTAssertEqual(attribute["length"] as? Int, 10)
        XCTAssertEqual(((attribute["attributeKindUnion"] as? [String: Any])?["entity"] as? [String: String])?["urn"], friend)
    }

    func testMuteArchiveAndArchivedChats() async throws {
        let messages = [message(1, from: friend, text: "question", at: 1000)]
        LinkedInURLProtocol.reset()
        LinkedInURLProtocol.handler = routes(conversation: conversationJSON(unread: 0, lastReadAt: 1000, lastActivityAt: 1000, last: messages[0]), messages: messages)
        let adapter = LinkedInChatAdapter(client: stubbedClient(), accountId: "acct", conversationUrn: conversation, title: "Pat Friend")

        try await adapter.setMuted(true)
        var request = try XCTUnwrap(LinkedInURLProtocol.requests.last)
        XCTAssertEqual(request.url, "https://www.linkedin.com/voyager/api/voyagerMessagingDashMessengerConversations/\(LinkedInClient.restli(conversation))")
        XCTAssertEqual(String(data: request.body, encoding: .utf8), #"{"patch":{"$set":{"notificationStatus":"MUTE"}}}"#)
        try await adapter.setMuted(false)
        request = try XCTUnwrap(LinkedInURLProtocol.requests.last)
        XCTAssertTrue(String(decoding: request.body, as: UTF8.self).contains("ACTIVE"))

        try await adapter.setArchived(true)
        request = try XCTUnwrap(LinkedInURLProtocol.requests.last)
        XCTAssertEqual(request.url, "https://www.linkedin.com/voyager/api/voyagerMessagingDashMessengerConversations?action=addCategory")
        let archiveBody = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: AnyHashable])
        XCTAssertEqual(archiveBody, ["conversationUrns": [conversation], "category": "ARCHIVE"])
        try await adapter.setArchived(false)
        XCTAssertEqual(LinkedInURLProtocol.requests.last?.url, "https://www.linkedin.com/voyager/api/voyagerMessagingDashMessengerConversations?action=removeCategory")

        // The list files a chat LinkedIn archived under the archive, even while it keeps the primary inbox's category.
        let archivedUrn = "urn:li:msg_conversation:(urn:li:fsd_profile:ME000,2-ARCHIVED==)"
        let inbox = conversationJSON(unread: 0, lastReadAt: 1000, lastActivityAt: 1000, last: messages[0])
        let archived = inbox.replacingOccurrences(of: conversation, with: archivedUrn).replacingOccurrences(of: #""notificationStatus""#, with: #""categories": ["ARCHIVE", "PRIMARY_INBOX"], "notificationStatus""#)
        let meJSON = meJSON
        LinkedInURLProtocol.handler = { request, _ in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/voyager/api/me") { return (200, meJSON) }
            guard url.contains("messengerConversations.9501") else { return (404, "{}") }
            let elements = url.contains("ARCHIVE") ? archived : [inbox, archived].joined(separator: ",")
            return (200, #"{"data": {"messengerConversationsByCategoryQuery": {"elements": ["# + elements + #"], "metadata": {}}}}"#)
        }
        let page = try await stubbedClient().chatList()
        XCTAssertEqual(page.chats.map(\.destination), [.linkedin(conversationUrn: conversation)])
        XCTAssertEqual(page.archived?.map(\.destination), [.linkedin(conversationUrn: archivedUrn)])
    }

    func testSeenReceiptEventsParse() {
        guard case let .event(.seen(receipt)) = LinkedInLiveFeed.parse(decorated(
            "messageSeenReceiptsTopic", field: "doDecorateSeenReceiptMessengerRealtimeDecoration",
            result: #"{"seenAt": 7000, "message": {"entityUrn": "\#(messageUrn(7))"}, "seenByParticipant": \#(participant(friend, first: "Pat", last: "Friend"))}"#,
        )) else { return XCTFail("seen") }
        XCTAssertEqual(receipt.seenByParticipant.hostIdentityUrn, friend)
        XCTAssertEqual(receipt.message.entityUrn, messageUrn(7))
        XCTAssertEqual(receipt.seenAt, 7000)
    }

    func testRedirectToLoginReadsAsSignedOut() async throws {
        LinkedInURLProtocol.reset()
        LinkedInURLProtocol.handler = { _, _ in (302, "") }
        do {
            _ = try await stubbedClient().me()
            XCTFail("expected notConfigured")
        } catch SourceError.notConfigured {}
    }

    func testLoginCookies() {
        let cookie = { (name: String, value: String) in
            HTTPCookie(properties: [.domain: ".www.linkedin.com", .path: "/", .name: name, .value: value])!
        }
        XCTAssertNil(LinkedInCredentials(cookies: [cookie("JSESSIONID", "\"ajax:1\"")]))
        let credentials = LinkedInCredentials(cookies: [cookie("JSESSIONID", "\"ajax:1\""), cookie("li_at", "AQ")])
        XCTAssertEqual(credentials, LinkedInCredentials(liAt: "AQ", jsessionId: "ajax:1"))
    }
}

private final class LinkedInURLProtocol: URLProtocol, @unchecked Sendable {
    struct Recorded {
        let method: String
        let url: String
        let body: Data
        let headers: [String: String]
    }

    nonisolated(unsafe) static var handler: ((URLRequest, Data) -> (Int, String))?
    nonisolated(unsafe) static var requests: [Recorded] = []

    static func reset() {
        handler = nil
        requests = []
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    override func startLoading() {
        let body = Self.body(of: request)
        Self.requests.append(Recorded(method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "", body: body, headers: request.allHTTPHeaderFields ?? [:]))
        let (status, response) = Self.handler?(request, body) ?? (500, "")
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: status == 302 ? ["Location": "https://www.linkedin.com/login"] : nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

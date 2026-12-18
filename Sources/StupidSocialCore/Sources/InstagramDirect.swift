import Foundation
import OSLog

private let directLogger = Logger(subsystem: "tech.stupid.StupidSocial", category: "InstagramDirect")

// Instagram Direct through the web inbox's GraphQL operations ("IGD Off-Msys"). The `direct_v2` REST inbox
// answers 404 with a logged-out page for accounts on the new web inbox. Users and messages carry two ids: the
// Instagram user id (`igid`) and the messaging id (`interop_messaging_user_fbid` / `sender_fbid`).

struct InstagramDirectMailbox: Decodable {
    let id: String
    /// Where the realtime subscription starts: changes after this seq id are pushed.
    let irisInactiveSubscriptionUqSeqId: String?
    let threadsByFolder: InstagramDirectThreadConnection
}

struct InstagramDirectThreadConnection: Decodable {
    struct Edge: Decodable {
        struct Node: Decodable {
            let asIgDirectThread: InstagramDirectThread?
        }

        let node: Node
    }

    let edges: [Edge]
    let pageInfo: InstagramDirectPageInfo

    var threads: [InstagramDirectThread] {
        edges.compactMap(\.node.asIgDirectThread)
    }
}

struct InstagramDirectPageInfo: Decodable {
    let endCursor: String?
    let hasNextPage: Bool?
}

struct InstagramDirectThread: Decodable {
    struct Viewer: Decodable {
        let id: String?
        let interopMessagingUserFbid: String?
        let profilePicUrl: String?
    }

    struct ReadReceipt: Decodable {
        let participantFbid: String
        let watermarkTimestampMs: String?
    }

    /// The id the web uses in `/direct/t/<thread_fbid>/` and for sending.
    let threadFbid: String
    /// The legacy `340282366841710…` thread id, which the read mutation takes.
    let threadId: String?
    let threadTitle: String?
    let isGroup: Bool?
    let markedAsUnread: Bool?
    let threadImageUrl: String?
    /// In the inbox; the thread query leaves it out.
    var isMuted: Bool? = nil
    let users: [InstagramDirectUser]?
    let viewer: Viewer?
    let slideReadReceipts: [ReadReceipt]?
    /// Newest first.
    let slideMessages: InstagramDirectMessageConnection?

    var messages: [InstagramDirectMessage] {
        slideMessages?.edges.map(\.node) ?? []
    }

    var viewerFbid: String? {
        viewer?.interopMessagingUserFbid
    }

    /// When the viewer last read the thread.
    var viewerReadAt: Date? {
        guard let viewerFbid,
              let receipt = slideReadReceipts?.first(where: { $0.participantFbid == viewerFbid })
        else { return nil }
        return instagramDirectDate(receipt.watermarkTimestampMs)
    }

    /// The furthest anyone else has read the thread.
    var othersReadAt: Date? {
        (slideReadReceipts ?? [])
            .filter { $0.participantFbid != viewerFbid }
            .compactMap { instagramDirectDate($0.watermarkTimestampMs) }
            .max()
    }

    /// Others' messages newer than the viewer's read receipt, among the loaded ones.
    var unreadMessages: [InstagramDirectMessage] {
        let readAt = viewerReadAt ?? .distantPast
        return messages.filter { $0.senderFbid != viewerFbid && ($0.sentAt ?? .distantPast) > readAt }
    }

    /// The other people in the thread; `users` leaves out the viewer.
    var others: [InstagramDirectUser] {
        (users ?? []).filter { $0.interopMessagingUserFbid != viewerFbid }
    }
}

struct InstagramDirectUser: Decodable {
    /// The Instagram user id.
    let id: String
    let interopMessagingUserFbid: String?
    let username: String?
    let fullName: String?
    let profilePicUrl: String?
}

struct InstagramDirectMessageConnection: Decodable {
    struct Edge: Decodable {
        let node: InstagramDirectMessage
    }

    let edges: [Edge]
    let pageInfo: InstagramDirectPageInfo?
}

struct InstagramDirectMessage: Codable {
    struct Reaction: Codable {
        let reaction: String
        let senderFbid: String
    }

    struct Sender: Codable {
        struct UserDict: Codable {
            let username: String?
            let profilePicUrl: String?
        }

        let id: String?
        let name: String?
        let userDict: UserDict?
    }

    /// `mid.$…`, the same as `message_id`, which inbox messages leave out.
    let id: String
    let senderFbid: String?
    let timestampMs: String?
    /// Such as `TEXT`, `IMAGES`, `MESSAGE_INLINE_SHARE`, `MONTAGE_SHARE_XMA` or `REACTION_LOG_XMAT`.
    let contentType: String?
    /// The text, or empty for most attachments; an edit's text once edited.
    var textBody: String?
    /// A one-line description, such as "Dylan sent an attachment." (inbox only).
    let igdSnippet: String?
    let content: InstagramDirectContent?
    let repliedToMessageId: String?
    var reactions: [Reaction]?
    let sender: Sender?
    /// Set on forwards; Instagram doesn't say where from (observed 2026-11-07).
    var igdIsForwarded: Bool? = nil
    /// One entry per edit; empty when never edited.
    var slideEditHistory: [Edit]? = nil
    /// `@` mentions in `text_body`, by UTF-16 position.
    var mentions: [Mention]? = nil
    /// The message this one replies to, as Instagram sends it with the reply; `nil` when it was unsent.
    var repliedToMessage: RepliedMessage? = nil

    /// An entry of `slide_edit_history`; only how many there are matters.
    struct Edit: Codable {}

    /// `MessagingMentionedUsers`: the mentioned person's messaging id and where the mention is in the text.
    struct Mention: Codable {
        let userFbid: String?
        let offset: Int?
        let length: Int?

        init(userFbid: String?, offset: Int?, length: Int?) {
            self.userFbid = userFbid
            self.offset = offset
            self.length = length
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            userFbid = try? container.decodeIfPresent(String.self, forKey: .userFbid)
            offset = try? container.decodeIfPresent(Int.self, forKey: .offset)
            length = try? container.decodeIfPresent(Int.self, forKey: .length)
        }
    }

    /// A quoted message: the replied-to message's fields the reply carries. Decoded field by field, so a shape
    /// that differs from a thread's messages (its query aliases some fields) never fails the reply itself.
    struct RepliedMessage: Codable {
        let messageId: String?
        let senderFbid: String?
        let timestampMs: String?
        let contentType: String?
        let textBody: String?
        let content: InstagramDirectContent?
        let sender: Sender?

        init(messageId: String?, senderFbid: String?, timestampMs: String?, contentType: String?, textBody: String?, content: InstagramDirectContent?, sender: Sender?) {
            self.messageId = messageId
            self.senderFbid = senderFbid
            self.timestampMs = timestampMs
            self.contentType = contentType
            self.textBody = textBody
            self.content = content
            self.sender = sender
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            messageId = try? container.decodeIfPresent(String.self, forKey: .messageId)
            senderFbid = try? container.decodeIfPresent(String.self, forKey: .senderFbid)
            timestampMs = try? container.decodeIfPresent(String.self, forKey: .timestampMs)
            contentType = try? container.decodeIfPresent(String.self, forKey: .contentType)
            textBody = try? container.decodeIfPresent(String.self, forKey: .textBody)
            content = try? container.decodeIfPresent(InstagramDirectContent.self, forKey: .content)
            sender = try? container.decodeIfPresent(Sender.self, forKey: .sender)
        }

        /// The quoted message as a message of the thread, for rendering.
        func message(id: String) -> InstagramDirectMessage {
            InstagramDirectMessage(
                id: id, senderFbid: senderFbid, timestampMs: timestampMs, contentType: contentType, textBody: textBody,
                igdSnippet: nil, content: content, repliedToMessageId: nil, reactions: nil, sender: sender,
            )
        }
    }

    var isEdited: Bool {
        !(slideEditHistory ?? []).isEmpty
    }

    var sentAt: Date? {
        instagramDirectDate(timestampMs)
    }

    var isMediaShare: Bool {
        contentType == "MESSAGE_INLINE_SHARE"
    }
}

struct InstagramDirectContent: Codable {
    struct TextFragment: Codable {
        let plaintext: String?
    }

    /// Images (`attachments`), videos (`videos`) and mixed albums (`ordered_photo_video_attachments`).
    struct Attachment: Codable {
        let typename: String?
        let attachmentCdnUrl: String?
        let previewCdnUrl: String?
        let previewWidth: Double?
        let previewHeight: Double?
        /// What a forward names (`IGDMediaForwardPublisherMutation`).
        var attachmentFbid: String? = nil

        var isVideo: Bool {
            typename?.contains("Video") == true
        }

        enum CodingKeys: String, CodingKey {
            case typename = "__typename"
            case attachmentCdnUrl
            case previewCdnUrl
            case previewWidth
            case previewHeight
            case attachmentFbid
        }
    }

    /// A voice clip (`SlideMessageAudiosContent.audio_attachments`, observed 2026-11-07): a signed, expiring Ogg
    /// Opus URL, the length Instagram measured, and the levels the sender gave (0 to 1).
    struct Audio: Codable {
        let attachmentCdnUrl: String?
        let attachmentFbid: String?
        let playableDurationMs: Double?
        let waveformData: [Double]?
    }

    /// A shared post, reel or story, or a placeholder for one that expired.
    struct XMA: Codable {
        struct PreviewImage: Codable {
            let url: String?
            let width: Double?
            let height: Double?
            let previewImageDecorationType: String?
        }

        let typename: String?
        let headerTitleText: String?
        let titleText: String?
        let captionBodyText: String?
        let eyebrowText: String?
        let targetUrl: String?
        let previewImage: PreviewImage?

        enum CodingKeys: String, CodingKey {
            case typename = "__typename"
            case headerTitleText
            case titleText
            case captionBodyText
            case eyebrowText
            case targetUrl
            case previewImage
        }
    }

    let typename: String?
    let textBody: String?
    /// Text sent with a share, such as a story reply.
    let xmaTextBody: String?
    let xma: XMA?
    let attachments: [Attachment]?
    let videos: [Attachment]?
    let orderedPhotoVideoAttachments: [Attachment]?
    /// Admin messages, such as "Reacted 😂 to your message".
    let textFragments: [TextFragment]?
    var audioAttachments: [Audio]? = nil

    var media: [Attachment] {
        (orderedPhotoVideoAttachments ?? []) + (attachments ?? []) + (videos ?? [])
    }

    enum CodingKeys: String, CodingKey {
        case typename = "__typename"
        case textBody
        case xmaTextBody
        case xma
        case attachments
        case videos
        case orderedPhotoVideoAttachments
        case textFragments
        case audioAttachments
    }
}

/// What forwarding a Direct message needs: where it is, whose it is, and its text or its one file.
struct InstagramDirectForward: Codable {
    let threadFbid: String
    let messageId: String
    let isOwn: Bool
    let text: String?
    let attachmentFbid: String?
}

struct InstagramDirectSentMessage: Decodable {
    let id: String
    let timestampMs: String?
}

func instagramDirectDate(_ milliseconds: String?) -> Date? {
    guard let milliseconds, let value = Double(milliseconds) else { return nil }
    return Date(timeIntervalSince1970: value / 1000)
}

@MainActor
extension InstagramClient {
    private static let inboxPage = "/direct/inbox/"

    /// The relay provider values the web inbox computes from gatekeepers at runtime.
    private static let directProvidedVariables: [String: Any] = [
        "__relay_internal__pv__IGDIsProfessionalAccountGKrelayprovider": false,
        "__relay_internal__pv__IGDPinnedThreadsRenderEnabledGKrelayprovider": true,
        "__relay_internal__pv__IGDMaxUnreadMessagesCountrelayprovider": 5,
        "__relay_internal__pv__IGDThreadListActionsEnabledGKrelayprovider": true,
        "__relay_internal__pv__IGDEnableOffMsysChatThemesQErelayprovider": false,
        "__relay_internal__pv__IGDInitialMessagePageCountrelayprovider": 20,
        // Without it IGDThreadDetailQuery fails with missing_required_variable_value (observed 2026-11-20).
        "__relay_internal__pv__IGDSafetyNoticesWebEnabledrelayprovider": false,
        // Same for the thread detail query since 2026-11-20; it comes from a fragment, so the query's own module
        // doesn't list it. Compare against the web client's request when a Direct query starts failing.
        "__relay_internal__pv__IGDHideSeenWhenReadReceiptsOffGKrelayprovider": false,
        // Same for the thread detail and older messages queries since 2026-12-15.
        "__relay_internal__pv__IGDStoryReplyGroupingEnabledrelayprovider": false,
    ]

    /// `IGDirectTextSendMutation`'s variables as the web client sends them (observed 2026-11-20); its older
    /// shape, without `replied_to_client_context`, `sampled` and `send_attribution`, fails with field_exception.
    private static func textSendVariables(
        threadFbid: String,
        text: String,
        replyToMessageId: String? = nil,
        forward: InstagramDirectForward? = nil,
    ) -> [String: Any] {
        [
            "ig_thread_igid": threadFbid,
            "offline_threading_id": offlineThreadingID(),
            "recipient_igids": NSNull(),
            "replied_to_client_context": NSNull(),
            "replied_to_item_id": NSNull(),
            "reply_to_message_id": replyToMessageId ?? NSNull(),
            "sampled": NSNull(),
            "text": ["sensitive_string_value": text],
            "mentions": [String](),
            "mentioned_user_ids": [String](),
            "commands": NSNull(),
            "forwarded_from_thread_id": forward?.threadFbid ?? NSNull(),
            "is_forwarded_from_own_message": forward?.isOwn ?? NSNull(),
            "send_attribution": "igd_web_chat_tab:in_thread",
        ]
    }

    private static func threadPage(_ threadFbid: String) -> String {
        "/direct/t/\(threadFbid)/"
    }

    /// The primary inbox's newest threads: 15, then 20 more per extra page.
    func directInbox(pages: Int = 1) async throws -> [InstagramDirectThread] {
        let credentials = try directCredentials()
        let deviceID = try await resolveDirectDeviceID(credentials: credentials)
        var variables = Self.directProvidedVariables
        variables["device_id_for_iris_subscription"] = deviceID
        guard let mailbox = try await directGraphQL(
            InstagramDirectMailbox.self,
            credentials: credentials,
            operation: "PolarisDirectInboxMobileQuery",
            pagePath: Self.inboxPage,
            rootField: "get_slide_mailbox_for_iris_subscription",
            variables: variables,
        ) else {
            throw SourceError.serviceError("Instagram Direct returned no inbox.")
        }
        directIrisSeqId = mailbox.irisInactiveSubscriptionUqSeqId.flatMap(Int.init)
        var threads = mailbox.threadsByFolder.threads
        var pageInfo = mailbox.threadsByFolder.pageInfo
        for _ in 1 ..< max(pages, 1) {
            guard pageInfo.hasNextPage == true, let cursor = pageInfo.endCursor else { break }
            var pageVariables = Self.directProvidedVariables
            pageVariables["id"] = mailbox.id
            pageVariables["count"] = 20
            pageVariables["cursor"] = cursor
            pageVariables["folder"] = "INBOX"
            pageVariables["newer_than_timestamp_ms"] = NSNull()
            guard let page = try await directGraphQL(
                InstagramDirectMailbox.self,
                credentials: credentials,
                operation: "IGDThreadListOffMsysPaginationQuery",
                pagePath: Self.inboxPage,
                rootField: "fetch__SlideMailbox",
                variables: pageVariables,
            ) else { break }
            threads += page.threadsByFolder.threads
            pageInfo = page.threadsByFolder.pageInfo
        }
        for thread in threads {
            if let isMuted = thread.isMuted {
                directMutedThreads[thread.threadFbid] = isMuted
            }
        }
        return threads
    }

    /// One thread with its newest 20 messages.
    func directThread(threadFbid: String) async throws -> InstagramDirectThread {
        let credentials = try directCredentials()
        var variables = Self.directProvidedVariables
        variables["thread_fbid"] = threadFbid
        variables["min_uq_seq_id"] = NSNull()
        struct SlideThread: Decodable {
            let asIgDirectThread: InstagramDirectThread?
        }
        guard var thread = try await directGraphQL(
            SlideThread.self,
            credentials: credentials,
            operation: "IGDThreadDetailQuery",
            pagePath: Self.threadPage(threadFbid),
            rootField: "get_slide_thread_nullable",
            variables: variables,
        )?.asIgDirectThread else {
            throw SourceError.serviceError("Instagram Direct thread not found.")
        }
        thread.isMuted = thread.isMuted ?? directMutedThreads[threadFbid]
        return thread
    }

    /// The 20 messages before `cursor`, a previous page's `slide_messages.page_info.end_cursor`.
    func directOlderMessages(threadFbid: String, cursor: String) async throws -> InstagramDirectMessageConnection {
        let credentials = try directCredentials()
        var variables = Self.directProvidedVariables
        variables["id"] = threadFbid
        variables["after"] = cursor
        variables["first"] = 20
        for key in ["before", "last", "newer_than_message_id", "older_than_message_id"] {
            variables[key] = NSNull()
        }
        struct SlideThread: Decodable {
            struct Thread: Decodable {
                let slideMessages: InstagramDirectMessageConnection
            }

            let asIgDirectThread: Thread?
        }
        guard let messages = try await directGraphQL(
            SlideThread.self,
            credentials: credentials,
            operation: "IGDMessageListOffMsysQuery",
            pagePath: Self.threadPage(threadFbid),
            rootField: "fetch__SlideThread",
            variables: variables,
        )?.asIgDirectThread?.slideMessages else {
            throw SourceError.serviceError("Instagram Direct thread not found.")
        }
        return messages
    }

    /// Moves the viewer's read receipt to `messageId`. `threadId` is the thread's legacy id.
    func markDirectRead(threadFbid: String, threadId: String, messageId: String) async throws {
        let credentials = try directCredentials()
        struct Receipt: Decodable {
            let watermarkTimestampMs: String?
        }
        let receipt = try await directGraphQL(
            Receipt.self,
            credentials: credentials,
            operation: "useIGDMarkThreadAsReadMutation",
            pagePath: Self.threadPage(threadFbid),
            rootField: "xig_direct_item_seen_mutation_with_slide_messaging_response",
            variables: [
                "data": ["item_id": "", "message_id": messageId],
                "metadata": ["ig_thread_igid": threadId],
            ],
        )
        guard receipt != nil else {
            throw SourceError.serviceError("Instagram didn't mark the chat read.")
        }
    }

    /// Sets the viewer's reaction on a message, replacing any other (one per person), or deletes it. Deleting
    /// needs the emoji as Instagram stored it, which drops the variation selector (❤️ is stored as ❤). Returns
    /// the message's reactions afterwards.
    func setDirectReaction(threadFbid: String, messageId: String, emoji: String, remove: Bool) async throws -> [InstagramDirectMessage.Reaction] {
        let credentials = try directCredentials()
        struct Response: Decodable {
            struct SlideMessage: Decodable {
                let reactions: [InstagramDirectMessage.Reaction]?
            }

            let slideMessage: SlideMessage?
        }
        guard let response = try await directGraphQL(
            Response.self,
            credentials: credentials,
            operation: "IGDirectReactionSendMutation",
            pagePath: Self.threadPage(threadFbid),
            rootField: "xig_direct_reaction_send_with_slide_messaging_response",
            variables: [
                "input": [
                    "emoji": emoji,
                    "item_id": "",
                    "message_id": messageId,
                    "reaction_status": remove ? "deleted" : "created",
                    "thread_id": threadFbid,
                ],
            ],
        ) else {
            throw SourceError.serviceError("Instagram didn't save the reaction.")
        }
        return response.slideMessage?.reactions ?? []
    }

    func sendDirectText(threadFbid: String, text: String, replyToMessageId: String?) async throws -> InstagramDirectSentMessage {
        let credentials = try directCredentials()
        let variables = Self.textSendVariables(threadFbid: threadFbid, text: text, replyToMessageId: replyToMessageId)
        guard let sent = try await directGraphQL(
            InstagramDirectSentMessage.self,
            credentials: credentials,
            operation: "IGDirectTextSendMutation",
            pagePath: Self.threadPage(threadFbid),
            rootField: "xig_direct_text_send_with_slide_messaging_response",
            variables: variables,
        ) else {
            throw SourceError.serviceError("Instagram didn't send the message.")
        }
        return sent
    }

    /// Changes the text of one of the viewer's text messages, as the web client's edit does (`IGDMAPIEditMessage`,
    /// probe `direct-edit`). The web client offers it for 15 minutes after sending.
    func editDirectMessage(threadFbid: String, messageId: String, text: String) async throws {
        let credentials = try directCredentials()
        struct Edited: Decodable {
            let messageId: String?
        }
        guard try await directGraphQL(
            Edited.self,
            credentials: credentials,
            operation: "IGDirectEditMessageMutation",
            pagePath: Self.threadPage(threadFbid),
            rootField: "direct_edit_message_with_slide_messaging_response",
            variables: [
                "body": ["sensitive_string_value": text],
                "offline_threading_id": Self.offlineThreadingID(),
                "target_message_id": messageId,
                "thread_id": threadFbid,
            ],
        ) != nil else {
            throw SourceError.serviceError("Instagram didn't save the edit.")
        }
    }

    /// Unsends one of the viewer's messages for everyone (probe `direct-unsend`). The mutation only comes with the
    /// unsend dialog's module, which the web client bootloads; it takes the thread's legacy id.
    func unsendDirectMessage(threadFbid _: String, threadId: String, messageId: String) async throws {
        let credentials = try directCredentials()
        let operation = "IGDMessageUnsendDialogOffMsysMutation"
        if docIds[operation] == nil {
            try await bootloadDocIds(credentials: credentials, modules: ["IGDMessageUnsendDialogOffMsys.react"])
        }
        guard let docID = docIds[operation] else {
            throw SourceError.serviceError("Could not discover Instagram operation \(operation).")
        }
        let data = try await graphqlPost(
            credentials: credentials,
            docID: docID,
            variables: ["message_id": messageId, "send_data": ["thread_id": threadId]],
            friendlyName: operation,
            rootFieldName: "direct_unsend_message",
        )
        let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let error = (envelope?["errors"] as? [[String: Any]])?.first {
            throw SourceError.serviceError(error["message"] as? String ?? "Instagram didn't unsend the message.")
        }
        guard (envelope?["data"] as? [String: Any])?["direct_unsend_message"] as? Bool == true else {
            throw SourceError.serviceError("Instagram didn't unsend the message.")
        }
    }

    /// Mutes the thread until unmuted, or unmutes it, as the thread details' switch does
    /// (`IGDInboxInfoMuteToggleOffMsysMutation`, `mute_seconds` -1 or 0, probe `direct-mute`). Returns whether
    /// Instagram has it muted afterwards.
    @discardableResult
    func setDirectThreadMuted(threadFbid: String, muted: Bool) async throws -> Bool {
        let credentials = try directCredentials()
        struct Thread: Decodable {
            let isMuted: Bool?
        }
        guard let thread = try await directGraphQL(
            Thread.self,
            credentials: credentials,
            operation: "IGDInboxInfoMuteToggleOffMsysMutation",
            pagePath: Self.threadPage(threadFbid),
            rootField: "xig_direct_mute_thread_with_fbid",
            variables: ["mute_seconds": muted ? -1 : 0, "offline_threading_id": Self.offlineThreadingID(), "thread_fbid": threadFbid],
        ), let isMuted = thread.isMuted else {
            throw SourceError.serviceError("Instagram didn't change the chat's notifications.")
        }
        directMutedThreads[threadFbid] = isMuted
        return isMuted
    }

    /// A photo or video as the web composer sends one (`IGDMAPISendMediaMessage`, probe `direct-send-media`): the
    /// file POSTed to rupload's `messenger_image` or `messenger_video` with `image_type`/`video_type:
    /// FILE_ATTACHMENT`, then `IGDirectMediaSendMutation` with the returned `media_id_str`. Each file is its own
    /// message; Instagram has no captions.
    func sendDirectMedia(threadFbid: String, data: Data, mimeType: String, isVideo: Bool, viewerFbid: String, replyToMessageId: String?) async throws -> InstagramDirectSentMessage {
        let credentials = try directCredentials()
        let (consumer, typeHeader) = isVideo ? ("messenger_video", "video_type") : ("messenger_image", "image_type")
        let fileExtension = switch mimeType {
        case "image/png": "png"
        case "video/quicktime": "mov"
        case "video/mp4": "mp4"
        default: "jpg"
        }
        let upload = try await webDataRequest(
            credentials: credentials,
            method: "POST",
            url: URL(string: "https://rupload.instagram.com/\(consumer)/\(UUID().uuidString.lowercased())")!,
            headers: [
                "X-Entity-Name": "\(isVideo ? "video" : "image")-\(Int64(Date().timeIntervalSince1970 * 1000)).\(fileExtension)",
                "X-Entity-Type": mimeType,
                "X-Entity-Length": String(data.count),
                "Offset": "0",
                "ig-u-ds-user-id": viewerFbid,
                typeHeader: "FILE_ATTACHMENT",
                "Content-Type": mimeType,
            ],
            body: data,
        )
        let mediaId = try Self.uploadedMediaId(upload)
        guard let sent = try await directGraphQL(
            InstagramDirectSentMessage.self,
            credentials: credentials,
            operation: "IGDirectMediaSendMutation",
            pagePath: Self.threadPage(threadFbid),
            rootField: "xig_direct_media_send_with_slide_messaging_response",
            variables: [
                "attachment_fbid": mediaId,
                "forwarded_from_thread_id": NSNull(),
                "is_forwarded_from_own_message": NSNull(),
                "offline_threading_id": Self.offlineThreadingID(),
                "reply_to_message_id": replyToMessageId ?? NSNull(),
                "thread_id": threadFbid,
            ],
        ) else {
            throw SourceError.serviceError(isVideo ? "Instagram didn't send the video." : "Instagram didn't send the photo.")
        }
        return sent
    }

    /// rupload's answer: `{media_id, media_id_str}`, sometimes behind `for (;;);`.
    static func uploadedMediaId(_ data: Data) throws -> String {
        let text = String(decoding: data, as: UTF8.self)
        let json = text.hasPrefix("for (;;);") ? String(text.dropFirst(9)) : text
        let response = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        guard let mediaId = (response?["media_id_str"] as? String) ?? (response?["media_id"]).map({ "\($0)" }) else {
            throw SourceError.serviceError("Instagram didn't take the file.")
        }
        return mediaId
    }

    /// A forward as the web client sends it (`useIGDForwardMessageViaIGDMAPIOffMsys`, probe `direct-forward`,
    /// observed 2026-11-07): text through the text send with `forwarded_from_thread_id` and
    /// `is_forwarded_from_own_message`, one photo, video or voice clip through `IGDMediaForwardPublisherMutation`
    /// with its `attachment_fbid`. Shares go through a REST endpoint this session can't call.
    func forwardDirect(_ forward: InstagramDirectForward, to threadFbid: String) async throws -> InstagramDirectSentMessage {
        let credentials = try directCredentials()
        let variables: [String: Any]
        let operation: String
        let rootField: String
        if let attachmentFbid = forward.attachmentFbid {
            operation = "IGDMediaForwardPublisherMutation"
            rootField = "xig_direct_media_send_with_slide_messaging_response"
            variables = [
                "attachment_fbid": attachmentFbid,
                "forwarded_from_thread_id": forward.threadFbid,
                "forwarded_from_thread_item_id": forward.messageId,
                "is_forwarded_from_own_message": forward.isOwn,
                "offline_threading_id": Self.offlineThreadingID(),
                "recipient_users": NSNull(),
                "thread_id": threadFbid,
            ]
        } else {
            operation = "IGDirectTextSendMutation"
            rootField = "xig_direct_text_send_with_slide_messaging_response"
            variables = Self.textSendVariables(threadFbid: threadFbid, text: forward.text ?? "", forward: forward)
        }
        guard let sent = try await directGraphQL(
            InstagramDirectSentMessage.self, credentials: credentials, operation: operation, pagePath: Self.threadPage(threadFbid), rootField: rootField, variables: variables,
        ) else {
            throw SourceError.serviceError("Instagram didn't forward the message.")
        }
        return sent
    }

    /// A voice clip as the web composer sends it (probe `direct-send-voice`, observed 2026-11-07): Ogg Opus
    /// POSTed to rupload's `messenger_audio` with `audio_type: fb_voice_message` and the levels as floats 0–1
    /// (integers come back clamped), then `IGDirectMediaSendMutation` with the returned `media_id_str`.
    func sendDirectVoice(threadFbid: String, oggOpus data: Data, duration: Double, levels: [Double], viewerFbid: String, replyToMessageId: String?) async throws -> InstagramDirectSentMessage {
        let credentials = try directCredentials()
        let name = "audioclip-\(Int64(Date().timeIntervalSince1970 * 1000))-\(Int64((duration * 1000).rounded())).ogg"
        let waveform = try JSONSerialization.data(withJSONObject: [
            "amplitudes": levels.map { ($0 * 1000).rounded() / 1000 },
            "sampling_freq": Int((Double(levels.count) / max(duration, 0.1)).rounded()),
        ])
        let upload = try await webDataRequest(
            credentials: credentials,
            method: "POST",
            url: URL(string: "https://rupload.instagram.com/messenger_audio/\(UUID().uuidString.lowercased())")!,
            headers: [
                "X-Entity-Name": name,
                "X-Entity-Type": "audio/ogg",
                "X-Entity-Length": String(data.count),
                "Offset": "0",
                "ig-u-ds-user-id": viewerFbid,
                "audio_type": "fb_voice_message",
                "waveform_data": String(decoding: waveform, as: UTF8.self),
                "Content-Type": "audio/ogg",
            ],
            body: data,
        )
        let mediaId = try Self.uploadedMediaId(upload)
        guard let sent = try await directGraphQL(
            InstagramDirectSentMessage.self,
            credentials: credentials,
            operation: "IGDirectMediaSendMutation",
            pagePath: Self.threadPage(threadFbid),
            rootField: "xig_direct_media_send_with_slide_messaging_response",
            variables: [
                "attachment_fbid": mediaId,
                "forwarded_from_thread_id": NSNull(),
                "is_forwarded_from_own_message": NSNull(),
                "offline_threading_id": Self.offlineThreadingID(),
                "reply_to_message_id": replyToMessageId ?? NSNull(),
                "thread_id": threadFbid,
            ],
        ) else {
            throw SourceError.serviceError("Instagram didn't send the voice message.")
        }
        return sent
    }

    /// Messenger's client message id: milliseconds since the epoch shifted left 22 bits, plus 22 random bits.
    static func offlineThreadingID(now: Date = Date()) -> String {
        let milliseconds = UInt64(now.timeIntervalSince1970 * 1000)
        return String((milliseconds << 22) | UInt64.random(in: 0 ..< (1 << 22)))
    }

    private func directCredentials() throws -> InstagramCredentials {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }
        return credentials
    }

    /// The operation's root field, or `nil` when it is null.
    private func directGraphQL<Root: Decodable>(
        _: Root.Type,
        credentials: InstagramCredentials,
        operation: String,
        pagePath: String,
        rootField: String,
        variables: [String: Any],
    ) async throws -> Root? {
        let docID = try await directDocID(credentials: credentials, operation: operation, pagePath: pagePath)
        // Providers Instagram has added to the query since, with the web client's own values: without one the
        // whole query fails.
        let added = (queryProviders[operation] ?? []).filter { Self.directProvidedVariables["__relay_internal__pv__\($0)relayprovider"] == nil }
        var variables = variables
        if !added.isEmpty {
            let state = try await ensureBootstrappedState(credentials: credentials)
            try variables.merge(instagramProvidedVariables(html: state.html, names: added, providers: relayProviders)) { own, _ in own }
        }
        let data = try await graphqlPost(credentials: credentials, docID: docID, variables: variables, friendlyName: operation, rootFieldName: rootField)
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceError.invalidResponse
        }
        if let error = (envelope["errors"] as? [[String: Any]])?.first {
            // Which query and doc id failed, and the variable names sent (never their values): a missing provided
            // variable or a doc id from another page's bundle fails the whole query.
            let names = variables.keys.sorted().joined(separator: ",")
            directLogger.error("\(operation, privacy: .public) doc \(docID, privacy: .public) failed: \(error["message"] as? String ?? "", privacy: .public); variables \(names, privacy: .public)")
            throw SourceError.serviceError(error["message"] as? String ?? "Instagram Direct request failed.")
        }
        guard let root = (envelope["data"] as? [String: Any])?[rootField], !(root is NSNull) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Root.self, from: JSONSerialization.data(withJSONObject: root))
    }

    /// Direct's doc IDs are only in the scripts of a real thread page; the inbox page has the inbox and thread
    /// detail queries. Each page is loaded at most once per operation that is missing. A doc id found on another
    /// page, such as the homepage, comes without the providers its query takes, so the Direct page is still read.
    private func directDocID(credentials: InstagramCredentials, operation: String, pagePath: String) async throws -> String {
        if let docID = docIds[operation], queryProviders[operation] != nil { return docID }
        try await loadDirectPage(credentials: credentials, path: pagePath)
        if let docID = docIds[operation] {
            queryProviders[operation] = queryProviders[operation] ?? []
            return docID
        }
        throw SourceError.serviceError("Could not discover Instagram operation \(operation).")
    }

    // MARK: Realtime

    /// The web client's app id on the realtime gateway (`x-dgw-appid` and the sync request's `app_id`).
    static let realtimeAppID = "936619743392459"
    /// The Direct sync database the web client subscribes to.
    static let directSyncDatabase = 223

    struct RealtimeSubscription {
        let request: URLRequest
        /// The establish-stream and sync request frames, sent as one WebSocket message.
        let opening: Data
    }

    /// What the web client sends to follow Direct (probe `direct-live`, observed 2026-11-20): the lightspeed
    /// socket, authenticated by the cookies, and a sync request from the inbox's `iris_inactive_subscription_uq_seq_id`
    /// for `IGDSlideDeltaProcessorQuery`. The inbox is read first, so the subscription starts where it ends.
    func directRealtimeSubscription() async throws -> RealtimeSubscription {
        let credentials = try directCredentials()
        try cooldown.check()
        _ = try await directInbox()
        guard let seqId = directIrisSeqId else {
            throw SourceError.serviceError("Instagram Direct's inbox had no realtime sequence id.")
        }
        let deviceID = try await resolveDirectDeviceID(credentials: credentials)
        let docID = try await directDeltaDocID(credentials: credentials)
        guard let actorID = webState?.actorID else {
            throw SourceError.serviceError("Instagram's homepage had no actor id.")
        }
        var components = URLComponents(string: "wss://gateway.instagram.com/ws/lightspeed")!
        components.percentEncodedQuery = [
            "x-dgw-appid=\(Self.realtimeAppID)",
            "x-dgw-appversion=0",
            "x-dgw-authtype=6:0",
            "x-dgw-version=5",
            "x-dgw-uuid=\(actorID)",
            "x-dgw-tier=prod",
            "x-dgw-deviceid=\(deviceID)",
        ].joined(separator: "&")
        var request = URLRequest(url: components.url!)
        request.setValue(cookieHeader(credentials: credentials), forHTTPHeaderField: "Cookie")
        request.setValue(Self.baseURL, forHTTPHeaderField: "Origin")
        request.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        configureRequest(&request)

        let snapshotAt = Int(Date().timeIntervalSince1970 * 1000)
        let payload = jsonString([
            "database": Self.directSyncDatabase,
            "epoch_id": 0,
            "failure_count": 0,
            "last_applied_cursor": jsonString(["seq_id": seqId]),
            "sync_params": jsonString(["user_agent": "WMI Web", "snapshot_at_ms": snapshotAt, "prevalidated_graphql_doc_id": docID]),
            "version": -3,
        ])
        let body = try JSONSerialization.data(withJSONObject: [
            "app_id": Self.realtimeAppID,
            "device_id": deviceID,
            "payload": payload,
            "request_id": 1,
            "type": 2,
        ])
        let opening = InstagramDGW.frame(InstagramDGW.establishStream, Data("{}".utf8)) + InstagramDGW.dataFrame(body)
        return RealtimeSubscription(request: request, opening: opening)
    }

    /// The iPhone web client's pages don't carry `IGDSlideDeltaProcessorQuery`: it loads
    /// `IGDMqttSetupWithSlideMailbox.react` through the bootloader, whose scripts do (observed 2026-11-20).
    private func directDeltaDocID(credentials: InstagramCredentials) async throws -> String {
        let operation = "IGDSlideDeltaProcessorQuery"
        if let docID = docIds[operation] { return docID }
        try await bootloadDocIds(credentials: credentials, modules: ["IGDMqttSetupWithSlideMailbox.react"])
        if let docID = docIds[operation] { return docID }
        throw SourceError.serviceError("Could not discover Instagram operation \(operation).")
    }

    /// Doc ids from modules the web client loads on demand. The bootloader answers a POST with the page's ajax
    /// fields with the modules' script URLs (a GET is error 1357004, observed 2026-11-07).
    func bootloadDocIds(credentials: InstagramCredentials, modules: [String]) async throws {
        let state = try await ensureBootstrappedState(credentials: credentials)
        var fields = ["__a": "1", "__user": state.userID ?? "0", "__comet_req": "7", "__req": Self.requestID(count: requestCount), "dpr": "3"]
        let optional: [String: String?] = ["__rev": state.revision, "__spin_r": state.revision, "__hs": state.hasteSession, "__hsi": state.hsi, "lsd": state.lsd, "fb_dtsg": state.fbDtsg]
        for (key, value) in optional {
            if let value { fields[key] = value }
        }
        fields["jazoest"] = jazoest(csrfToken: state.csrfToken ?? credentials.csrfToken)
        requestCount += 1
        var components = URLComponents(string: Self.baseURL + "/ajax/bootloader-endpoint/")!
        components.queryItems = [URLQueryItem(name: "modules", value: modules.joined(separator: ","))]
        let data = try await webJSONRequest(
            credentials: credentials,
            method: "POST",
            url: components.url!,
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: formURLEncoded(fields).data(using: .utf8),
        )
        let text = String(data: data, encoding: .utf8) ?? ""
        let urls = Set(text.matches(of: /https:\\?\/\\?\/[^"]+?\.js[^"]*/).map { String($0.0).replacingOccurrences(of: "\\/", with: "/") })
        for url in urls.sorted().compactMap(URL.init(string:)) {
            guard let source = try? await webTextRequest(credentials: credentials, method: "GET", url: url, headers: baseAssetHeaders(credentials: credentials)) else { continue }
            docIds.merge(parseDocIds(source: source)) { _, new in new }
        }
    }

    /// The MQTT web device id the inbox query is scoped to, from any Direct page.
    private func resolveDirectDeviceID(credentials: InstagramCredentials) async throws -> String {
        if let directDeviceID { return directDeviceID }
        try await loadDirectPage(credentials: credentials, path: Self.inboxPage)
        guard let directDeviceID else {
            throw SourceError.serviceError("Instagram Direct page had no device id.")
        }
        return directDeviceID
    }

    private func loadDirectPage(credentials: InstagramCredentials, path: String) async throws {
        if let inFlight = directPageLoads[path] {
            return try await inFlight.value
        }
        let task = Task {
            try await ensureBootstrapped(credentials: credentials)
            let html = try await webTextRequest(credentials: credentials, method: "GET", url: URL(string: Self.baseURL + path)!, headers: basePageHeaders(credentials: credentials))
            learnQueries(from: html)
            for scriptURL in scriptURLs(html: html) {
                guard let source = try? await webTextRequest(credentials: credentials, method: "GET", url: scriptURL, headers: baseAssetHeaders(credentials: credentials)) else { continue }
                learnQueries(from: source)
            }
            if let deviceID = firstMatch(html, pattern: #""IGDMqttWebDeviceID",\[\],\{"clientId":"([^"]+)""#) {
                directDeviceID = deviceID
            }
        }
        directPageLoads[path] = task
        defer { directPageLoads[path] = nil }
        try await task.value
    }
}

@MainActor
extension InstagramClient: ChatListProvider {
    public nonisolated var chatNetwork: ChatNetwork {
        .instagram
    }

    /// The newest 35 inbox threads. Unread counts only cover each thread's 5 newest messages.
    public func chatList() async throws -> ChatListPage {
        try await ChatListPage(chats: directInbox(pages: 2).map(Self.chatSummary), archived: [])
    }

    static func chatSummary(_ thread: InstagramDirectThread) -> ChatSummary {
        let isGroup = thread.isGroup == true
        let partner = isGroup ? nil : thread.others.first
        var preview: String?
        if let latest = thread.messages.first {
            let body = InstagramDirectMessageParser.preview(of: latest).replacingOccurrences(of: "\n", with: " ")
            if latest.senderFbid == thread.viewerFbid {
                preview = "You: \(body)"
            } else if isGroup, let sender = thread.others.first(where: { $0.interopMessagingUserFbid == latest.senderFbid }) {
                preview = "\(sender.fullName.flatMap { $0.isEmpty ? nil : $0 } ?? sender.username ?? "Someone"): \(body)"
            } else {
                preview = body
            }
        }
        let unread = thread.unreadMessages.count
        return ChatSummary(
            id: "instagram:direct:\(thread.threadFbid)",
            network: .instagram,
            title: thread.threadTitle ?? partner?.fullName ?? partner?.username ?? "Chat",
            avatarURL: (isGroup ? thread.threadImageUrl : partner?.profilePicUrl).flatMap(URL.init),
            preview: preview,
            timestamp: thread.messages.first?.sentAt,
            unreadCount: unread == 0 && thread.markedAsUnread == true ? 1 : unread,
            destination: .instagram(threadFbid: thread.threadFbid),
            namesSenderInPreview: isGroup,
            // A group's title may be a custom name or its members' names; the thread doesn't say which.
            titleNamesPeople: true,
            isMuted: thread.isMuted == true,
            latestMessageId: thread.messages.first?.id,
        )
    }
}

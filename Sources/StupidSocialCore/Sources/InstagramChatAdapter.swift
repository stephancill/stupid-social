import Foundation

/// One Instagram Direct thread: pages its history, follows the account's realtime socket (`InstagramLiveFeed`)
/// for new, edited and unsent messages, sends text, photos, videos and replies, edits and unsends the user's
/// messages, reacts, mutes, and moves the read receipt as messages are read. The user's messages show as seen once
/// someone else's read receipt passes them.
@MainActor
public final class InstagramChatAdapter: ChatAdapter, ChatReactionSending, ChatReadReceipts, ChatForwarding, ChatVoiceSending, ChatVideoSending, ChatAudioPreviewing, ChatProfileLinking, ChatLiveUpdating, ChatEditing, ChatDeleting, ChatMuting, ChatReferenceResolving {
    public let network = ChatNetwork.instagram
    public let canReply = true
    /// Photos and videos; the web composer takes nothing else.
    public let acceptsAttachments = true
    public var onChange: (() -> Void)?
    public var onConnectionLost: ((Error?) -> Void)?
    public var onError: ((Error) -> Void)?
    public var onCatchUp: (() -> Void)?
    public let acceptsReactions = true
    public private(set) var info: ChatInfo
    public var history: ChatHistory?
    /// Quoted messages older than the loaded ones, from the replies that carry them.
    public private(set) var referencedMessages: [String: ChatMessage] = [:]
    /// Quoted messages that were unsent: the reply names them but no longer carries them.
    public private(set) var unavailableReferences: Set<String> = []

    private let client: InstagramClient
    private let threadFbid: String
    private let liveFeed: InstagramLiveFeed?
    private var observation: UUID?
    private var pendingCatchUp: Task<Void, Never>?
    /// The messages last rendered: the stretch the chat shows.
    private var loaded: [String: InstagramDirectMessage] = [:]
    /// Messaging id → person, from the thread's users and the viewer.
    private var people: [String: ChatUser] = [:]
    private var viewerFbid: String?
    public private(set) var profileActor: NotificationActor?
    /// The legacy thread id the read mutation takes.
    private var legacyThreadId: String?
    /// Where the viewer's read receipt is, locally ahead of Instagram while a mark is pending.
    private var readAt: Date?
    /// The furthest anyone else has read.
    private var othersReadAt: Date?

    public init(client: InstagramClient, threadFbid: String, title: String, liveFeed: InstagramLiveFeed? = nil) {
        self.client = client
        self.threadFbid = threadFbid
        self.liveFeed = liveFeed
        info = ChatInfo(title: title, subtitle: "")
    }

    /// The realtime socket pushes new messages, as it does to Instagram's web client, which polls nothing; a slow
    /// poll covers anything it misses. Without it, one request a minute.
    public var pollInterval: Duration? {
        liveFeed == nil ? .seconds(60) : .seconds(300)
    }

    public var key: String {
        "instagram:\(threadFbid)"
    }

    // MARK: State

    /// The chat's people and read receipts, so it opens with them in place.
    private struct State: Codable {
        let people: [String: ChatUser]
        let viewerFbid: String?
        let legacyThreadId: String?
        let readAt: Date?
        let title: String
        let subtitle: String
        let showsSenderNames: Bool
        let othersReadAt: Date?
        let profileActor: NotificationActor?
    }

    public func restore(state data: Data) {
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return }
        people = state.people
        viewerFbid = state.viewerFbid
        legacyThreadId = state.legacyThreadId
        readAt = state.readAt
        othersReadAt = state.othersReadAt
        profileActor = state.profileActor
        info = ChatInfo(title: state.title, subtitle: state.subtitle, showsSenderNames: state.showsSenderNames)
    }

    public func state() -> Data? {
        try? JSONEncoder().encode(State(
            people: people, viewerFbid: viewerFbid, legacyThreadId: legacyThreadId, readAt: readAt,
            title: info.title, subtitle: info.subtitle, showsSenderNames: info.showsSenderNames, othersReadAt: othersReadAt,
            profileActor: profileActor,
        ))
    }

    // MARK: Loading

    nonisolated static func record(_ message: InstagramDirectMessage) throws -> ChatRecord {
        try ChatRecord(id: message.id, sortKey: Int64((message.sentAt?.timeIntervalSince1970 ?? 0) * 1000), encoding: message)
    }

    public func fetch(_ request: ChatPageRequest) async throws -> ChatPage {
        switch request {
        case .newest:
            let thread = try await client.directThread(threadFbid: threadFbid)
            apply(thread: thread)
            let pageInfo = thread.slideMessages?.pageInfo
            return try ChatPage(records: thread.messages.map(Self.record), earlier: pageInfo?.hasNextPage == true ? pageInfo?.endCursor.map(ChatCursor.init) : nil)
        case let .before(cursor):
            let page = try await client.directOlderMessages(threadFbid: threadFbid, cursor: cursor.value)
            return try ChatPage(records: page.edges.map(\.node).map(Self.record), earlier: page.pageInfo?.hasNextPage == true ? page.pageInfo?.endCursor.map(ChatCursor.init) : nil)
        case .after, .around:
            throw SourceError.serviceError("Instagram chats have no windows.")
        }
    }

    private func apply(thread: InstagramDirectThread) {
        viewerFbid = thread.viewerFbid
        legacyThreadId = thread.threadId
        if let viewerReadAt = thread.viewerReadAt, viewerReadAt > (readAt ?? .distantPast) {
            readAt = viewerReadAt
        }
        if let othersRead = thread.othersReadAt, othersRead > (othersReadAt ?? .distantPast) {
            othersReadAt = othersRead
        }
        for user in thread.users ?? [] {
            guard let fbid = user.interopMessagingUserFbid else { continue }
            people[fbid] = ChatUser(id: user.id, name: user.fullName.flatMap { $0.isEmpty ? nil : $0 } ?? user.username, avatarURL: user.profilePicUrl.flatMap(URL.init))
        }
        if let viewer = thread.viewer, let fbid = viewer.interopMessagingUserFbid {
            people[fbid] = ChatUser(id: viewer.id ?? fbid, name: "You", avatarURL: viewer.profilePicUrl.flatMap(URL.init))
        }
        info.showsSenderNames = thread.isGroup == true
        profileActor = thread.isGroup == true ? nil : thread.others.first.map {
            NotificationActor(
                id: $0.id, network: .instagram, username: $0.username, displayName: $0.fullName.flatMap { $0.isEmpty ? nil : $0 },
                avatarURL: $0.profilePicUrl.flatMap(URL.init(string:)),
            )
        }
        if let threadTitle = thread.threadTitle, !threadTitle.isEmpty {
            info.title = threadTitle
        }
        info.subtitle = thread.isGroup == true ? "\(thread.others.count + 1) members" : ""
    }

    // MARK: Live

    public func startFollowing() async {
        guard observation == nil, let connection = liveFeed?.connection else { return }
        observation = connection.observe { [weak self] update in
            guard let self else { return }
            switch update {
            case let .event(deltas): handle(deltas)
            case .catchUp: onCatchUp?()
            }
        }
    }

    public func stopFollowing() {
        observation.map { liveFeed?.connection.removeObserver($0) }
        observation = nil
        pendingCatchUp?.cancel()
        pendingCatchUp = nil
    }

    /// New messages, edits and unsends are applied as pushed. An edit names no thread, so it applies when the
    /// message is this chat's. Other changes to this thread (reactions, read receipts) don't carry what the chat
    /// shows, so the newest page loads, once per burst.
    func handle(_ deltas: [InstagramDirectDelta]) {
        var needsNewest = false
        for delta in deltas {
            do {
                switch delta.typename {
                case InstagramDirectDelta.editMessage:
                    guard let messageId = delta.messageId, let text = delta.textBody, try history?.record(id: messageId) != nil else { continue }
                    try applyEdit(text, to: messageId)
                case InstagramDirectDelta.newMessage where delta.threadFbid == threadFbid:
                    if let message = delta.message {
                        try history?.write([Self.record(message)])
                    } else {
                        needsNewest = true
                    }
                case InstagramDirectDelta.deleteMessage where delta.threadFbid == threadFbid:
                    if let messageId = delta.messageId {
                        try history?.delete(ids: [messageId])
                    } else {
                        needsNewest = true
                    }
                case InstagramDirectDelta.changeMuteSettings:
                    continue
                default:
                    if delta.threadFbid == threadFbid {
                        needsNewest = true
                    }
                }
            } catch {
                onError?(error)
            }
        }
        guard needsNewest, pendingCatchUp == nil else { return }
        pendingCatchUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            pendingCatchUp = nil
            onCatchUp?()
        }
    }

    /// A photo or video is its own message, as the web composer sends it, and text goes after it as another.
    public func send(_ message: ChatOutgoing) async throws -> String? {
        var replyToId = message.replyToId
        var mediaId: String?
        if let attachment = message.attachment {
            guard let viewerFbid else { throw SourceError.serviceError("The chat hasn't loaded yet.") }
            let isVideo = attachment.mimeType.hasPrefix("video/")
            guard isVideo || ["image/jpeg", "image/png"].contains(attachment.mimeType) else {
                throw SourceError.serviceError("Instagram only sends photos and videos.")
            }
            mediaId = try await client.sendDirectMedia(
                threadFbid: threadFbid, data: attachment.data, mimeType: attachment.mimeType, isVideo: isVideo, viewerFbid: viewerFbid, replyToMessageId: replyToId,
            ).id
            replyToId = nil
        }
        guard !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return mediaId }
        let sent = try await client.sendDirectText(threadFbid: threadFbid, text: message.text, replyToMessageId: replyToId)
        // Added as sent; the next poll replaces it with Instagram's copy, which has the same id.
        let sentMessage = InstagramDirectMessage(
            id: sent.id,
            senderFbid: viewerFbid,
            timestampMs: sent.timestampMs,
            contentType: "TEXT",
            textBody: message.text,
            igdSnippet: nil,
            content: nil,
            repliedToMessageId: replyToId,
            reactions: nil,
            sender: nil,
        )
        try history?.write([Self.record(sentMessage)])
        return sent.id
    }

    // MARK: Editing, unsending and muting

    /// The text of the user's own text message, for 15 minutes after it was sent, as the web client allows.
    public func editableText(of message: ChatMessage) -> String? {
        guard let source = loaded[message.id], isOwn(source), source.contentType == "TEXT",
              let sent = source.sentAt, Date().timeIntervalSince(sent) < Self.editWindow
        else { return nil }
        return source.textBody ?? source.content?.textBody
    }

    /// The web client's edit window (`getIsMessageTimeBelowEditThresholdOffMsys`, 900 s).
    static let editWindow: TimeInterval = 900

    public func edit(_ messageId: String, text: String) async throws {
        try await client.editDirectMessage(threadFbid: threadFbid, messageId: messageId, text: text)
        try applyEdit(text, to: messageId)
    }

    private func applyEdit(_ text: String, to messageId: String) throws {
        try history?.update(id: messageId) { record in
            var message = try record.decode(InstagramDirectMessage.self)
            guard message.textBody != text else { return nil }
            message.textBody = text
            message.slideEditHistory = (message.slideEditHistory ?? []) + [.init()]
            return try Self.record(message)
        }
    }

    /// Instagram lets the user unsend any of their messages, at any age.
    public func canDelete(_ message: ChatMessage) -> Bool {
        guard let source = loaded[message.id] else { return false }
        return isOwn(source) && source.content?.typename != "SlideMessageAdminText"
    }

    /// Unsends for everyone; Instagram leaves nothing in its place.
    public func delete(_ messageId: String) async throws {
        guard let legacyThreadId else { throw SourceError.serviceError("The chat hasn't loaded yet.") }
        try await client.unsendDirectMessage(threadFbid: threadFbid, threadId: legacyThreadId, messageId: messageId)
        try history?.delete(ids: [messageId])
    }

    /// Mutes until unmuted, as the web client's switch does.
    public func setMuted(_ muted: Bool) async throws {
        let isMuted = try await client.setDirectThreadMuted(threadFbid: threadFbid, muted: muted)
        guard isMuted == muted else {
            throw SourceError.serviceError("Instagram didn't change the chat's notifications.")
        }
    }

    private func isOwn(_ message: InstagramDirectMessage) -> Bool {
        message.senderFbid != nil && message.senderFbid == viewerFbid
    }

    // MARK: Forwarding

    /// Text, or a message with one photo, video or voice clip; shares can't be forwarded from this session.
    public func forwardReference(for message: ChatMessage) -> String? {
        guard let source = loaded[message.id] else { return nil }
        let content = source.content
        let files = (content?.attachments ?? []).map(\.attachmentFbid) + (content?.videos ?? []).map(\.attachmentFbid) + (content?.audioAttachments ?? []).map(\.attachmentFbid)
        let text = [source.textBody, content?.textBody].compactMap(\.self).first { !$0.isEmpty }
        guard content?.xma == nil, files.count <= 1, files.allSatisfy({ $0 != nil }), text != nil || files.count == 1 else { return nil }
        let forward = InstagramDirectForward(
            threadFbid: threadFbid, messageId: source.id, isOwn: source.senderFbid != nil && source.senderFbid == viewerFbid,
            text: files.isEmpty ? text : nil, attachmentFbid: files.first ?? nil,
        )
        guard let data = try? JSONEncoder().encode(forward) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func forward(reference: String) async throws -> String? {
        let forward = try JSONDecoder().decode(InstagramDirectForward.self, from: Data(reference.utf8))
        let sent = try await client.forwardDirect(forward, to: threadFbid)
        return sent.id
    }

    // MARK: Voice messages

    /// Ogg Opus with 64 levels, as the desktop web composer sends voice clips.
    public func send(voice: ChatVoiceNote, replyToId: String?) async throws -> String? {
        guard let viewerFbid else { throw SourceError.serviceError("The chat hasn't loaded yet.") }
        let fileURL = voice.fileURL
        let data = try await Task.detached { try OggOpusEncoder.encode(fileAt: fileURL) }.value
        let levels = voice.levels(64)
        let sent = try await client.sendDirectVoice(threadFbid: threadFbid, oggOpus: data, duration: voice.duration, levels: levels, viewerFbid: viewerFbid, replyToMessageId: replyToId)
        return sent.id
    }

    public func audioPreviewURL(for previewId: String) async -> URL? {
        guard let url = URL(string: previewId), url.scheme == "https" else { return nil }
        return try? await ChatMediaFiles.shared.file(for: url, filename: "voice.ogg")
    }

    // MARK: Read position

    public func isAfterReadPosition(_ message: ChatMessage) -> Bool {
        (message.timestamp ?? .distantPast) > (readAt ?? .distantPast)
    }

    /// Instagram keeps one read receipt per person, so this moves it to the newest message shown whenever that
    /// passes an unread message from someone else.
    public func markRead(upTo message: ChatMessage) -> (@MainActor () async throws -> Void)? {
        guard let shown = message.timestamp, shown > (readAt ?? .distantPast),
              loaded.values.contains(where: { $0.senderFbid != viewerFbid && ($0.sentAt ?? .distantPast) > (readAt ?? .distantPast) && ($0.sentAt ?? .distantFuture) <= shown }),
              let legacyThreadId
        else { return nil }
        return { [weak self, client, threadFbid, messageId = message.id] in
            try await client.markDirectRead(threadFbid: threadFbid, threadId: legacyThreadId, messageId: messageId)
            guard let self, shown > (readAt ?? .distantPast) else { return }
            readAt = shown
        }
    }

    public func receipt(for message: ChatMessage) -> ChatReceipt? {
        guard let sent = message.timestamp else { return nil }
        return sent <= (othersReadAt ?? .distantPast) ? .seen : .sent
    }

    // MARK: Display

    public func render(_ records: [ChatRecord]) -> ChatRendering {
        loaded = Dictionary(records.compactMap { try? $0.decode(InstagramDirectMessage.self) }.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let sorted = loaded.values.sorted { ($0.sentAt ?? .distantPast, $0.id) < ($1.sentAt ?? .distantPast, $1.id) }
        var totals: [String: [ChatReaction]] = [:]
        var referenced: [String: ChatMessage] = [:]
        var unavailable: Set<String> = []
        for message in sorted {
            // A reply carries the message it quotes, which may be older than what's loaded.
            if let repliedId = message.repliedToMessageId, loaded[repliedId] == nil {
                if let replied = message.repliedToMessage {
                    referenced[repliedId] = chatMessage(replied.message(id: repliedId))
                } else {
                    unavailable.insert(repliedId)
                }
            }
            guard let reactions = message.reactions, !reactions.isEmpty else { continue }
            // Grouped by `displayEmoji`, so the stored ❤ and a just-sent ❤️ count together.
            totals[message.id] = Dictionary(grouping: reactions, by: { Self.displayEmoji($0.reaction) })
                .map { emoji, reactions in
                    ChatReaction(emoji: emoji, count: reactions.count, includesYou: reactions.contains { $0.senderFbid == viewerFbid })
                }
                .sorted { ($0.count, $0.emoji) > ($1.count, $1.emoji) }
        }
        referencedMessages = referenced
        unavailableReferences = unavailable
        return ChatRendering(messages: sorted.map(chatMessage), reactions: totals)
    }

    /// Instagram stores emoji without the variation selector (❤️ comes back as ❤), so one that matches a quick
    /// reaction without it shows as that quick reaction.
    static func displayEmoji(_ emoji: String) -> String {
        let bare = emoji.replacingOccurrences(of: "\u{FE0F}", with: "")
        return ChatViewModel.quickReactions.first { $0.replacingOccurrences(of: "\u{FE0F}", with: "") == bare } ?? emoji
    }

    // MARK: Reactions

    public func yourEmojis(on messageId: String) -> [String] {
        (loaded[messageId]?.reactions ?? []).filter { $0.senderFbid == viewerFbid }.map { Self.displayEmoji($0.reaction) }
    }

    /// Instagram keeps one reaction per person, so a new emoji replaces yours and your current one removes it.
    /// Shown right away, then replaced by Instagram's answer, or put back if it fails.
    public func toggleReaction(_ emoji: String, on messageId: String) async throws {
        guard let viewerFbid, let message = loaded[messageId] else { return }
        let previous = message.reactions
        let mine = previous?.first { $0.senderFbid == viewerFbid }
        let remove = mine.map { Self.displayEmoji($0.reaction) == emoji } ?? false
        let others = (previous ?? []).filter { $0.senderFbid != viewerFbid }
        setReactions(others + (remove ? [] : [.init(reaction: emoji, senderFbid: viewerFbid)]), on: messageId)
        do {
            let reactions = try await client.setDirectReaction(
                threadFbid: threadFbid,
                messageId: messageId,
                emoji: remove ? mine?.reaction ?? emoji : emoji,
                remove: remove,
            )
            setReactions(reactions, on: messageId)
        } catch {
            setReactions(previous, on: messageId)
            throw error
        }
    }

    private func setReactions(_ reactions: [InstagramDirectMessage.Reaction]?, on messageId: String) {
        try? history?.update(id: messageId) { record in
            var message = try record.decode(InstagramDirectMessage.self)
            message.reactions = reactions
            return try Self.record(message)
        }
    }

    public func reactors(of emoji: String, on messageId: String) -> [ChatReactor] {
        (loaded[messageId]?.reactions ?? [])
            .filter { Self.displayEmoji($0.reaction) == emoji }
            .map { ChatReactor(user: person(fbid: $0.senderFbid, sender: nil), date: nil, isYou: $0.senderFbid == viewerFbid) }
    }

    private func person(fbid: String?, sender: InstagramDirectMessage.Sender?) -> ChatUser {
        if let fbid, let person = people[fbid] {
            return person
        }
        return ChatUser(
            id: fbid ?? "",
            name: sender?.name ?? sender?.userDict?.username,
            avatarURL: sender?.userDict?.profilePicUrl.flatMap(URL.init),
        )
    }

    private func chatMessage(_ message: InstagramDirectMessage) -> ChatMessage {
        let content = message.content
        let isOwn = message.senderFbid != nil && message.senderFbid == viewerFbid
        if content?.typename == "SlideMessageAdminText" {
            let text = content?.textFragments?.compactMap(\.plaintext).joined() ?? InstagramDirectMessageParser.preview(of: message)
            return ChatMessage(
                id: message.id,
                sender: ChatUser(id: "instagram", name: "Instagram", avatarURL: nil, isSystem: true),
                timestamp: message.sentAt,
                text: text.trimmingCharacters(in: .whitespaces),
                isOwn: false,
            )
        }

        var text = [message.textBody, content?.textBody, content?.xmaTextBody]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        var embeds: [ChatEmbed] = []
        for audio in content?.audioAttachments ?? [] {
            guard let url = audio.attachmentCdnUrl.flatMap(URL.init) else { continue }
            embeds.append(.voice(previewId: url.absoluteString, duration: audio.playableDurationMs.map { $0 / 1000 }, waveform: audio.waveformData ?? []))
        }
        for media in content?.media ?? [] {
            guard let url = (media.isVideo ? media.previewCdnUrl : media.attachmentCdnUrl ?? media.previewCdnUrl).flatMap(URL.init) else { continue }
            let aspectRatio = media.previewWidth.flatMap { width in media.previewHeight.map { width / max($0, 1) } }
            if media.isVideo {
                embeds.append(.card(title: "Video", subtitle: "Open in Instagram", systemImage: "video", imageURL: url, link: threadURL))
            } else {
                embeds.append(.image(url: url, aspectRatio: aspectRatio, alt: nil, link: nil, opensViewer: true))
            }
        }
        if let xma = content?.xma {
            embeds.append(shareEmbed(xma, message: message))
        }
        if text == nil, embeds.isEmpty {
            text = InstagramDirectMessageParser.preview(of: message)
        }
        return ChatMessage(
            id: message.id,
            sender: person(fbid: message.senderFbid, sender: message.sender),
            timestamp: message.sentAt,
            text: text,
            embeds: embeds,
            replyToId: message.repliedToMessageId,
            isOwn: isOwn,
            mentions: text != nil && text == message.textBody ? mentions(in: message) : [],
            isEdited: message.isEdited,
            forwardedFrom: message.igdIsForwarded == true ? ChatForwardOrigin(name: nil) : nil,
        )
    }

    /// Mentions by their UTF-16 position in `text_body`, as the person's Instagram user id where the thread names
    /// them.
    private func mentions(in message: InstagramDirectMessage) -> [ChatMessageMention] {
        let length = (message.textBody as NSString?)?.length ?? 0
        return (message.mentions ?? []).compactMap { mention in
            guard let fbid = mention.userFbid, let offset = mention.offset, let count = mention.length,
                  offset >= 0, count > 0, offset + count <= length
            else { return nil }
            return ChatMessageMention(range: NSRange(location: offset, length: count), userId: people[fbid]?.id ?? fbid)
        }
    }

    /// A shared post, reel or story as a card that opens it; an expired one as a card with its caption.
    private func shareEmbed(_ xma: InstagramDirectContent.XMA, message: InstagramDirectMessage) -> ChatEmbed {
        let kind = InstagramDirectMessageParser.shareKind(of: message)
        let title = [xma.titleText, xma.eyebrowText, xma.captionBodyText].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        let author = xma.headerTitleText.flatMap { $0.isEmpty ? nil : $0 }
        let fallbackTitle = switch kind {
        case .reel: "Reel"
        case .post: "Post"
        case .storyReply: "Story"
        case nil: "Attachment"
        }
        return .card(
            title: title ?? author.map { "\(fallbackTitle) by \($0)" } ?? fallbackTitle,
            subtitle: title == nil ? nil : author,
            systemImage: kind == .reel ? "play.rectangle" : "photo",
            imageURL: xma.previewImage?.url.flatMap(URL.init),
            link: xma.targetUrl.flatMap(URL.init),
        )
    }

    private var threadURL: URL? {
        URL(string: "https://www.instagram.com/direct/t/\(threadFbid)/")
    }
}

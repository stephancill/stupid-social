import Foundation

/// One X Chat conversation: decrypts its events, pages its history, follows new events from X's chat WebSocket
/// (`XChatLiveFeed`), sends text, files and albums, replies, edits, deletes, reactions and typing, and moves the
/// viewer's read marker as messages are read. Reactions, edits and deletes are events of their own, applied to the
/// messages they name by sequence id. The user's messages show as seen once someone else's read marker passes them.
@MainActor
public final class XChatAdapter: ChatAdapter, ChatEditing, ChatDeleting, ChatReactionSending, ChatLiveUpdating, ChatReferenceResolving, ChatReadReceipts, ChatForwarding, ChatVoiceSending, ChatAudioPreviewing, ChatMuting, ChatArchiving, ChatProfileLinking, ChatTyping, ChatMentioning, ChatAlbumSending, ChatVideoSending {
    public let network = ChatNetwork.x
    public let canReply = true
    public let acceptsAttachments = true
    public let pollInterval: Duration? = nil
    public var onChange: (() -> Void)?
    public var onConnectionLost: ((Error?) -> Void)?
    public var onCatchUp: (() -> Void)?
    public var onError: ((Error) -> Void)?
    public let acceptsReactions = true
    public private(set) var info: ChatInfo
    public var history: ChatHistory?
    /// Reaction totals of the rendered messages.
    private var reactions: [String: [ChatReaction]] = [:]
    /// Replies render from the decrypted reply preview when the original isn't loaded.
    public private(set) var referencedMessages: [String: ChatMessage] = [:]
    public let unavailableReferences: Set<String> = []

    private let client: XChatClient
    private let conversationId: String
    /// The events last rendered by sequence id, with what their messages decrypted to (nil when they didn't).
    private var events: [String: XChatEvent] = [:]
    private var entries: [String: XChatEntry?] = [:]
    /// Stored messages that didn't decrypt and were tried again since the chat opened, so each is retried once.
    private var retriedUndecrypted: Set<String> = []
    private var people: [String: ChatUser] = [:]
    /// User id → screen name, for mentions.
    private var handles: [String: String] = [:]
    /// Sequence id → the text of its latest edit.
    private var editedTexts: [String: String] = [:]
    private var deletedIds: Set<String> = []
    private var viewerId: String?
    public private(set) var profileActor: NotificationActor?
    private var conversationToken: String?
    /// The viewer's read marker, locally ahead of X while a mark is pending.
    private var readUntil: Int64 = 0
    /// The furthest anyone else has read, by their read markers; people who turned read receipts off send none.
    private var othersReadUntil: Int64 = 0
    private let liveFeed: XChatLiveFeed
    private var observation: UUID?
    private var typingObservation: UUID?
    /// Others typing, each until 5 s after their last typing event (dm-core's `TypingIndicatorRepoImpl`) or their
    /// next message.
    private var typingUsers: [(userId: String, expires: Date)] = []
    private var typingExpiryTask: Task<Void, Never>?
    private var typingSentAt: Date?

    public init(client: XChatClient, liveFeed: XChatLiveFeed, conversationId: String, title: String) {
        self.client = client
        self.liveFeed = liveFeed
        self.conversationId = conversationId
        info = ChatInfo(title: title, subtitle: "")
    }

    public var key: String {
        "x:\(conversationId)"
    }

    /// One-to-one conversation ids are the two user ids joined by a colon; groups' have none.
    private var isGroup: Bool {
        !conversationId.contains(":")
    }

    /// The viewer's own notes: a one-to-one conversation with themselves.
    private var isSelfChat: Bool {
        let ids = conversationId.split(separator: ":")
        return ids.count == 2 && ids[0] == ids[1]
    }

    // MARK: State

    private struct State: Codable {
        let people: [String: ChatUser]
        let viewerId: String?
        let readUntil: Int64
        let othersReadUntil: Int64
        let title: String
        let subtitle: String
        let showsSenderNames: Bool
        let titleIsMemberNames: Bool
        let profileActor: NotificationActor?
        /// Missing from states saved before mentions.
        let handles: [String: String]?
    }

    public func restore(state data: Data) {
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return }
        people = state.people
        viewerId = state.viewerId
        readUntil = state.readUntil
        othersReadUntil = state.othersReadUntil
        info.title = state.title
        info.subtitle = state.subtitle
        info.showsSenderNames = state.showsSenderNames
        info.titleIsMemberNames = state.titleIsMemberNames
        profileActor = state.profileActor
        handles = state.handles ?? [:]
    }

    public func state() -> Data? {
        try? JSONEncoder().encode(State(
            people: people, viewerId: viewerId, readUntil: readUntil, othersReadUntil: othersReadUntil, title: info.title,
            subtitle: info.subtitle, showsSenderNames: info.showsSenderNames, titleIsMemberNames: info.titleIsMemberNames,
            profileActor: profileActor, handles: handles,
        ))
    }

    // MARK: Loading

    public func fetch(_ request: ChatPageRequest) async throws -> ChatPage {
        let page: XChatEventPage
        switch request {
        case .newest:
            let conversation = try await client.conversation(conversationId)
            viewerId = await client.viewerId
            apply(conversation)
            page = try await client.eventPage(conversationId: conversationId)
        case let .before(cursor):
            page = try await client.eventPage(conversationId: conversationId, beforeSequenceId: cursor.value)
        case .after, .around:
            throw SourceError.serviceError("X chats have no windows.")
        }
        let sequences = page.events.map(\.sequence)
        let covers = sequences.min().flatMap { low in sequences.max().map { low ... $0 } }
        return try await ChatPage(
            records: records(page.events),
            earlier: page.hasMore ? page.events.first.map { ChatCursor($0.sequenceId) } : nil,
            covers: covers,
            // Deletions are events of their own.
            isComplete: false,
        )
    }

    public func cursor(before record: ChatRecord) -> ChatCursor? {
        ChatCursor(record.id)
    }

    /// What a record keeps: the event as X sent it, and its message decrypted, so a stored chat opens without the
    /// conversation's keys (`plaintext` is nil when it didn't decrypt, or for events without a message).
    struct StoredEvent: Codable {
        let event: Data
        let plaintext: Data?
    }

    /// Events as records, decrypted: messages, and reactions, edits and deletes related to the messages they name.
    /// Read markers and the conversation token apply here.
    private func records(_ events: [XChatEvent]) async throws -> [ChatRecord] {
        var records: [ChatRecord] = []
        for event in events {
            if let token = event.conversationToken {
                conversationToken = token
            }
            if let read = event.readUntil {
                if event.senderId == viewerId {
                    readUntil = max(readUntil, read)
                } else if viewerId != nil {
                    othersReadUntil = max(othersReadUntil, read)
                }
            }
            var relatesTo: String?
            var plaintext: Data?
            if event.messageCreate != nil {
                plaintext = try? await client.plaintext(of: event)
                switch plaintext.flatMap({ try? XChatEntry(plaintext: $0) }) {
                case let .reaction(target, _, _), let .edit(target, _):
                    relatesTo = target
                case .other:
                    continue
                case .message, nil:
                    break
                }
            } else if let target = event.deletedSequenceIds.first {
                relatesTo = target
            } else {
                continue
            }
            try records.append(ChatRecord(
                id: event.sequenceId, sortKey: event.sequence, relatesTo: relatesTo,
                encoding: StoredEvent(event: ThriftCoder.encode(event.raw), plaintext: plaintext),
            ))
        }
        return records
    }

    /// Stored messages that didn't decrypt, such as ones from before a key arrived or a newer contents version was
    /// supported, are decrypted again and written back in place.
    private func retryUndecrypted() {
        let undecrypted = entries.filter { $0.value == nil && !retriedUndecrypted.contains($0.key) }.compactMap { events[$0.key] }
        guard !undecrypted.isEmpty else { return }
        retriedUndecrypted.formUnion(undecrypted.map(\.sequenceId))
        Task { [weak self] in
            guard let self else { return }
            var decrypted: [XChatEvent] = []
            for event in undecrypted {
                // Until the conversation's keys load, the next render tries again.
                if let version = event.messageCreate?.string(101), await !client.hasKey(conversationId: conversationId, version: version) {
                    retriedUndecrypted.remove(event.sequenceId)
                } else if await (try? client.plaintext(of: event)) != nil {
                    decrypted.append(event)
                }
            }
            if !decrypted.isEmpty {
                await write(decrypted)
            }
        }
    }

    private func write(_ events: [XChatEvent]) async {
        do {
            try await history?.write(records(events))
        } catch {
            onError?(error)
        }
    }

    private static func profileActor(of conversation: XChatConversationInfo) -> NotificationActor? {
        guard !conversation.isGroup, let person = conversation.others.first else { return nil }
        return NotificationActor(id: person.id, network: .x, username: person.screenName, displayName: person.name, avatarURL: person.avatarURL)
    }

    private func apply(_ conversation: XChatConversationInfo) {
        for person in conversation.others {
            people[person.id] = ChatUser(id: person.id, name: person.name, avatarURL: person.avatarURL)
            handles[person.id] = person.screenName
        }
        if let viewerId {
            people[viewerId] = ChatUser(id: viewerId, name: "You", avatarURL: nil)
            readUntil = max(readUntil, XChatClient.readUntil(conversation.readEvents, userId: viewerId))
            othersReadUntil = max(othersReadUntil, conversation.readEvents.filter { $0.senderId != viewerId }.compactMap(\.readUntil).max() ?? 0)
        }
        info.showsSenderNames = conversation.isGroup
        profileActor = Self.profileActor(of: conversation)
        if conversation.isGroup {
            if let name = conversation.name {
                info.title = name
            }
            info.titleIsMemberNames = conversation.name == nil
            info.subtitle = "\(conversation.others.count + 1) members"
        }
    }

    /// Pushed events merge as they arrive; after a reconnect the framework loads the newest page for what the socket
    /// missed.
    public func startFollowing() async {
        guard observation == nil else { return }
        // A chat opened from the store skips the newest page; the inbox the Chats list loaded names the person.
        if profileActor == nil, let conversation = try? await client.conversation(conversationId) {
            profileActor = Self.profileActor(of: conversation)
        }
        observation = liveFeed.connection.observe { [weak self] update in
            guard let self else { return }
            switch update {
            case let .event(events):
                let own = events.filter { $0.conversationId == self.conversationId }
                if !own.isEmpty {
                    for event in own where event.messageCreate != nil {
                        setTyping(userId: event.senderId, isTyping: false)
                    }
                    Task { await self.write(own) }
                }
            case .catchUp:
                onCatchUp?()
            }
        }
        typingObservation = liveFeed.observeTyping { [weak self] typing in
            guard let self, typing.conversationId == conversationId, typing.senderId != viewerId else { return }
            setTyping(userId: typing.senderId, isTyping: true)
        }
    }

    public func stopFollowing() {
        observation.map(liveFeed.connection.removeObserver)
        observation = nil
        typingObservation.map(liveFeed.removeTypingObserver)
        typingObservation = nil
        typingUsers = []
        typingExpiryTask?.cancel()
    }

    /// X answers with the stored event, which takes the sending copy's place. A reply quotes the message as
    /// shown, with its latest edit.
    public func send(_ message: ChatOutgoing) async throws -> String? {
        let replyTo = try message.replyToId.map { id in
            guard let event = events[id] else { throw SourceError.serviceError("The message you're replying to isn't loaded.") }
            return XChatReplyTarget(event: event, senderName: event.senderId == viewerId ? nil : people[event.senderId]?.name, text: editedTexts[id])
        }
        var media: [XChatOutgoingMedia] = []
        for attachment in message.attachments {
            try await media.append(.attachment(data: attachment.data, mimeType: attachment.mimeType, filename: attachment.filename, isImage: attachment.isImage))
        }
        let event = try await client.sendMessage(message.text, media: media, replyTo: replyTo, conversationId: conversationId, token: conversationToken)
        await write([event])
        return event.sequenceId
    }

    // MARK: Forwarding

    /// What a forward copies: X's forwards carry the original's text and its files uploaded again, since media
    /// is encrypted per conversation.
    struct ForwardReference: Codable {
        struct Media: Codable {
            let url: URL
            let filename: String
            let kind: Int64
            let durationMillis: Int64?
        }

        let text: String?
        let media: [Media]
    }

    public func forwardReference(for message: ChatMessage) -> String? {
        guard let event = events[message.id], !deletedIds.contains(message.id), case let .some(.some(.message(contents))) = entries[message.id] else { return nil }
        var media: [ForwardReference.Media] = []
        for attachment in contents.attachments {
            guard case let .media(item) = attachment else { continue }
            guard let hashKey = item.hashKey, let keyVersion = event.messageCreate?.string(101), let kind = item.kind else { return nil }
            let filename = item.filename ?? "Attachment"
            let reference = XChatMediaReference(conversationId: conversationId, hashKey: hashKey, keyVersion: keyVersion, fileExtension: (filename as NSString).pathExtension.lowercased())
            guard let url = XChatMediaURL.make(reference) else { return nil }
            media.append(ForwardReference.Media(url: url, filename: filename, kind: kind.rawValue, durationMillis: item.durationMillis))
        }
        let text = editedTexts[message.id] ?? contents.text ?? contents.forwardedText
        guard !(text ?? "").isEmpty || !media.isEmpty,
              let data = try? JSONEncoder().encode(ForwardReference(text: text, media: media))
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func forward(reference: String) async throws -> String? {
        let reference = try JSONDecoder().decode(ForwardReference.self, from: Data(reference.utf8))
        var media: [XChatOutgoingMedia] = []
        for item in reference.media {
            let file = try await ChatMediaFiles.shared.file(for: item.url, filename: item.filename)
            let data = try Data(contentsOf: file)
            await media.append(.forwarded(data: data, filename: item.filename, kind: XChatMessageContents.Media.Kind(rawValue: item.kind) ?? .file, durationMillis: item.durationMillis))
        }
        let event = try await client.sendForward(text: reference.text, media: media, conversationId: conversationId, token: conversationToken)
        await write([event])
        return event.sequenceId
    }

    // MARK: Voice messages

    /// AAC in MP4, as X's web recorder sends voice messages.
    public func send(voice: ChatVoiceNote, replyToId: String?) async throws -> String? {
        let replyTo = try replyToId.map { id in
            guard let event = events[id] else { throw SourceError.serviceError("The message you're replying to isn't loaded.") }
            return XChatReplyTarget(event: event, senderName: event.senderId == viewerId ? nil : people[event.senderId]?.name, text: editedTexts[id])
        }
        let file = try await ChatVoiceFile.attachment(for: voice)
        let media = XChatOutgoingMedia(voiceNote: file.data, durationMillis: Int64((voice.duration * 1000).rounded()))
        let event = try await client.sendMessage("", media: [media], replyTo: replyTo, conversationId: conversationId, token: conversationToken)
        await write([event])
        return event.sequenceId
    }

    public func audioPreviewURL(for previewId: String) async -> URL? {
        guard let url = URL(string: previewId), XChatMediaURL.parse(url) != nil else { return nil }
        return try? await ChatMediaFiles.shared.file(for: url)
    }

    // MARK: Editing

    /// The user's encrypted messages, as X's web client allows: not legacy DMs sent unencrypted, and not forwards
    /// without text of their own. X sets no time limit.
    public func editableText(of message: ChatMessage) -> String? {
        guard let event = events[message.id], event.senderId == viewerId, event.messageCreate?[101] != nil,
              !deletedIds.contains(message.id), case let .some(.some(.message(contents))) = entries[message.id],
              !contents.isForwarded || contents.text?.isEmpty == false
        else { return nil }
        return editedTexts[message.id] ?? contents.text ?? ""
    }

    /// X answers with the stored edit event, which applies to the message like any other.
    public func edit(_ messageId: String, text: String) async throws {
        guard let event = events[messageId] else { return }
        let edit = try await client.sendEdit(text, of: messageId, messageId: event.messageId, conversationId: conversationId, token: conversationToken)
        await write([edit])
    }

    // MARK: Deleting

    /// As X's web client offers deleting for everyone: the user's encrypted messages, with no time limit, except
    /// in their chat with themselves (where X only deletes for the user).
    public func canDelete(_ message: ChatMessage) -> Bool {
        guard !isSelfChat, let event = events[message.id], event.senderId == viewerId, event.messageCreate?[101] != nil,
              !deletedIds.contains(message.id), case .some(.some(.message)) = entries[message.id]
        else { return false }
        return true
    }

    /// X answers without the delete event, so the newest page, which has it, is written.
    public func delete(_ messageId: String) async throws {
        try await client.deleteMessages([messageId], forEveryone: true, conversationId: conversationId)
        let page = try await client.eventPage(conversationId: conversationId)
        await write(page.events)
    }

    // MARK: Typing

    public var typingNames: [String] {
        typingUsers.compactMap { people[$0.userId]?.name ?? handles[$0.userId] }
    }

    /// At most one typing event every 2 s while the draft changes, as X's web client sends; X has no event for
    /// stopping, so the other side's indication lapses.
    public func draftDidChange(_ draft: String) {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let typingSentAt, Date().timeIntervalSince(typingSentAt) < 2 { return }
        typingSentAt = Date()
        Task { [client, liveFeed, conversationId] in
            guard let frame = try? await client.typingFrame(conversationId: conversationId) else { return }
            try? await liveFeed.send(frame)
        }
    }

    private func setTyping(userId: String, isTyping: Bool) {
        let before = typingUsers.map(\.userId)
        typingUsers.removeAll { $0.userId == userId }
        if isTyping {
            typingUsers.append((userId, Date().addingTimeInterval(5)))
        }
        if updateTypingNames() || before != typingUsers.map(\.userId) {
            onChange?()
        }
    }

    /// Drops lapsed indications, wakes again at the next one, and says whether anyone stopped.
    private func updateTypingNames() -> Bool {
        let count = typingUsers.count
        typingUsers.removeAll { $0.expires <= Date() }
        typingExpiryTask?.cancel()
        if let next = typingUsers.map(\.expires).min() {
            typingExpiryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0.1)))
                guard !Task.isCancelled, let self, updateTypingNames() else { return }
                onChange?()
            }
        }
        return typingUsers.count != count
    }

    // MARK: Mentions

    /// Mentions are marked by position (`ChatMessage.mentions`), from X's entities.
    public var mentionPattern: NSRegularExpression? {
        nil
    }

    public var mentionNames: [String: String] {
        [:]
    }

    /// A group's members whose name or screen name starts with the query, then whose name has a word that does.
    /// Each is inserted as `@screen_name`, which sending marks as a mention as X's web client does.
    public func mentionSuggestions(for query: String) -> [ChatUser] {
        guard isGroup else { return [] }
        let query = query.lowercased()
        func rank(_ name: String, _ handle: String) -> Int? {
            if query.isEmpty || name.lowercased().hasPrefix(query) || handle.lowercased().hasPrefix(query) { return 0 }
            return name.lowercased().split(separator: " ").contains { $0.hasPrefix(query) } ? 1 : nil
        }
        return handles
            .filter { $0.key != viewerId }
            .compactMap { id, handle -> (ChatUser, Int)? in
                let name = people[id]?.name ?? handle
                return rank(name, handle).map { (ChatUser(id: handle, name: name, avatarURL: people[id]?.avatarURL), $0) }
            }
            .sorted { ($0.1, $0.0.name ?? "") < ($1.1, $1.0.name ?? "") }
            .prefix(5)
            .map(\.0)
    }

    /// Who a mention shows: the member with that screen name, or the screen name for anyone else.
    private func mentions(_ ranges: [NSRange], in text: String) -> [ChatMessageMention] {
        let utf16 = text.utf16.count
        return ranges.compactMap { range in
            guard range.location >= 0, range.location + range.length <= utf16 else { return nil }
            let handle = String((text as NSString).substring(with: range).dropFirst())
            let id = handles.first { $0.value.caseInsensitiveCompare(handle) == .orderedSame }?.key ?? handle
            return ChatMessageMention(range: range, userId: id)
        }
    }

    // MARK: Read position

    public func isAfterReadPosition(_ message: ChatMessage) -> Bool {
        (Int64(message.id) ?? 0) > readUntil
    }

    /// X keeps one read marker per person, so this moves it to the newest message shown whenever that passes an
    /// unread message from someone else.
    public func markRead(upTo message: ChatMessage) -> (@MainActor () async throws -> Void)? {
        guard let sequence = Int64(message.id), sequence > readUntil,
              events.values.contains(where: { $0.senderId != viewerId && $0.sequence > readUntil && $0.sequence <= sequence && $0.messageCreate != nil })
        else { return nil }
        return { [weak self, client, conversationId, sequenceId = message.id] in
            try await client.markRead(upTo: sequenceId, conversationId: conversationId)
            guard let self, sequence > readUntil else { return }
            readUntil = sequence
        }
    }

    public func receipt(for message: ChatMessage) -> ChatReceipt? {
        guard let sequence = Int64(message.id) else { return nil }
        return sequence <= othersReadUntil ? .seen : .sent
    }

    // MARK: Display

    /// The stored stretch the chat shows.
    public func render(_ records: [ChatRecord]) -> ChatRendering {
        events = [:]
        entries = [:]
        for record in records {
            guard let stored = try? record.decode(StoredEvent.self), let event = try? XChatEvent(ThriftCoder.decode(stored.event)) else { continue }
            events[event.sequenceId] = event
            if event.messageCreate != nil {
                // `.some(nil)` keeps a message that didn't decrypt, so it shows as such.
                entries[event.sequenceId] = .some(stored.plaintext.flatMap { try? XChatEntry(plaintext: $0) })
            }
        }
        retryUndecrypted()
        let sorted = events.values.sorted { $0.sequence < $1.sequence }
        var edits: [String: String] = [:]
        var deleted: Set<String> = []
        // Deleted only for the viewer (from another of their devices): gone, as on X.
        var hidden: Set<String> = []
        // Target sequence id → (sender, emoji) pairs, applied in order so a removal undoes an earlier add.
        var reactionsByTarget: [String: [(sender: String, emoji: String)]] = [:]
        for event in sorted {
            deleted.formUnion(event.deletedSequenceIds)
            if event.deletesForSelf, event.senderId == viewerId {
                hidden.formUnion(event.deletedSequenceIds)
            }
            guard event.messageCreate != nil, case let .some(.some(entry)) = entries[event.sequenceId] else { continue }
            switch entry {
            case let .edit(target, text):
                edits[target] = text
            case let .reaction(target, emoji, added):
                var reactions = reactionsByTarget[target] ?? []
                reactions.removeAll { $0.sender == event.senderId && $0.emoji == emoji }
                if added {
                    reactions.append((event.senderId, emoji))
                }
                reactionsByTarget[target] = reactions
            case .message, .other:
                break
            }
        }

        var chatMessages: [ChatMessage] = []
        var references: [String: ChatMessage] = [:]
        for event in sorted where event.messageCreate != nil && !hidden.contains(event.sequenceId) {
            let isOwn = event.senderId == viewerId
            switch entries[event.sequenceId] {
            case let .some(.some(.message(contents))):
                if let reply = contents.reply, let id = reply.sequenceId, events[id] == nil {
                    // X's previews of the viewer's own messages may carry no name, so the sender id decides.
                    let isOwnReply = reply.senderId != nil && reply.senderId == viewerId
                    references[id] = ChatMessage(
                        id: id,
                        sender: isOwnReply ? person(reply.senderId ?? "") : ChatUser(id: reply.senderId ?? "", name: reply.senderName ?? reply.senderId.flatMap { people[$0]?.name } ?? "Someone", avatarURL: nil),
                        timestamp: nil,
                        text: reply.text,
                        isOwn: isOwnReply,
                    )
                }
                let text = deleted.contains(event.sequenceId) ? nil : edits[event.sequenceId] ?? contents.text ?? contents.forwardedText.flatMap { $0.isEmpty ? nil : $0 }
                // An edit's mentions are where X's web client marks them: every @handle.
                let mentionRanges = edits[event.sequenceId].map(XChatMentions.ranges(in:)) ?? (contents.text == nil ? [] : contents.mentions)
                chatMessages.append(ChatMessage(
                    id: event.sequenceId,
                    sender: person(event.senderId),
                    timestamp: event.createdAt,
                    text: text,
                    embeds: deleted.contains(event.sequenceId) ? [] : contents.attachments.map { embed($0, event: event) },
                    replyToId: contents.reply?.sequenceId,
                    isDeleted: deleted.contains(event.sequenceId),
                    isOwn: isOwn,
                    mentions: text.map { mentions(mentionRanges, in: $0) } ?? [],
                    isEdited: edits[event.sequenceId] != nil,
                    // X records no original sender.
                    forwardedFrom: contents.isForwarded ? ChatForwardOrigin(name: nil) : nil,
                ))
            case .some(.none):
                // Shown rather than hidden, so a message is never silently missing.
                chatMessages.append(ChatMessage(
                    id: event.sequenceId,
                    sender: person(event.senderId),
                    timestamp: event.createdAt,
                    text: "Couldn't decrypt this message.",
                    isOwn: isOwn,
                ))
            default:
                continue
            }
        }
        referencedMessages = references
        editedTexts = edits
        deletedIds = deleted

        var totals: [String: [ChatReaction]] = [:]
        for (target, reactions) in reactionsByTarget where !reactions.isEmpty {
            totals[target] = Dictionary(grouping: reactions, by: \.emoji)
                .map { emoji, reactions in ChatReaction(emoji: emoji, count: reactions.count, includesYou: reactions.contains { $0.sender == viewerId }) }
                .sorted { ($0.count, $0.emoji) > ($1.count, $1.emoji) }
        }
        reactions = totals
        return ChatRendering(messages: chatMessages, reactions: totals)
    }

    private func person(_ id: String) -> ChatUser {
        people[id] ?? ChatUser(id: id, name: nil, avatarURL: nil)
    }

    private func embed(_ attachment: XChatMessageContents.Attachment, event: XChatEvent) -> ChatEmbed {
        switch attachment {
        case let .media(media):
            if let legacyURL = media.legacyURL {
                return .image(url: legacyURL, aspectRatio: media.aspectRatio, alt: nil, link: nil, opensViewer: true)
            }
            return mediaEmbed(media, keyVersion: event.messageCreate?.string(101))
        case let .post(id, url):
            // A card the framework draws as the post once `ChatKit.resolveLink` has it, so it needs the post's link.
            let link = url ?? id.flatMap { URL(string: "https://x.com/i/status/\($0)") }
            return .card(title: "Post", subtitle: link?.host(), systemImage: "text.bubble", imageURL: nil, link: link)
        case let .link(url, title):
            return .card(title: title ?? url?.absoluteString ?? "Link", subtitle: title == nil ? nil : url?.host(), systemImage: "link", imageURL: nil, link: url)
        }
    }

    /// Encrypted media loads through `XChatMediaURLProtocol`, which needs the key version of the message that
    /// carries it. Without a hash key or key version (an unencrypted message's media) it is a card that opens X.
    private func mediaEmbed(_ media: XChatMessageContents.Media, keyVersion: String?) -> ChatEmbed {
        let filename = media.filename ?? "Attachment"
        let fileExtension = (filename as NSString).pathExtension.lowercased()
        guard let hashKey = media.hashKey, let keyVersion,
              let url = XChatMediaURL.make(XChatMediaReference(conversationId: conversationId, hashKey: hashKey, keyVersion: keyVersion, fileExtension: fileExtension))
        else {
            return .card(title: filename, subtitle: "Open in X", systemImage: "paperclip", imageURL: nil, link: chatURL)
        }
        switch media.kind {
        case .image, nil:
            return .image(url: url, aspectRatio: media.aspectRatio, alt: nil, link: nil, opensViewer: true)
        case .gif where fileExtension == "gif":
            return .image(url: url, aspectRatio: media.aspectRatio, alt: nil, link: nil, opensViewer: true)
        case .gif:
            return .video(url: url, posterURL: nil, aspectRatio: media.aspectRatio, duration: nil, isGIF: true)
        case .video:
            return .video(url: url, posterURL: nil, aspectRatio: media.aspectRatio, duration: media.durationMillis.map(Self.duration), isGIF: false)
        case .audio:
            return .voice(previewId: url.absoluteString, duration: media.durationMillis.map { Double($0) / 1000 }, waveform: [])
        case .file, .svg:
            let size = media.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return .file(url: url, filename: filename, subtitle: size, thumbnailURL: nil)
        }
    }

    /// "1:05", or "1:02:05" past an hour.
    nonisolated static func duration(_ millis: Int64) -> String {
        let seconds = Int(millis / 1000)
        let (hours, minutes, rest) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    private var chatURL: URL? {
        URL(string: "https://x.com/i/chat/\(conversationId)")
    }

    // MARK: Reactions

    public func yourEmojis(on messageId: String) -> [String] {
        reactions[messageId]?.filter(\.includesYou).map(\.emoji) ?? []
    }

    /// Adds the emoji, or removes it when it's already yours. Shown once X stores the reaction event.
    public func toggleReaction(_ emoji: String, on messageId: String) async throws {
        let remove = yourEmojis(on: messageId).contains(emoji)
        let event = try await client.sendReaction(emoji, on: messageId, remove: remove, conversationId: conversationId, token: conversationToken)
        await write([event])
    }

    public func reactors(of emoji: String, on messageId: String) -> [ChatReactor] {
        var current: [String: XChatEvent] = [:]
        for event in events.values.sorted(by: { $0.sequence < $1.sequence }) {
            guard case let .some(.some(.reaction(target, reactionEmoji, added))) = entries[event.sequenceId], target == messageId, reactionEmoji == emoji else { continue }
            if added {
                current[event.senderId] = event
            } else {
                current.removeValue(forKey: event.senderId)
            }
        }
        return current.map { sender, event in ChatReactor(user: person(sender), date: event.createdAt, isYou: sender == viewerId) }
    }
}

// MARK: Muting and archiving

public extension XChatAdapter {
    func setMuted(_ muted: Bool) async throws {
        try await client.setMuted(muted, conversationId: conversationId)
    }

    func setArchived(_ archived: Bool) async throws {
        try await client.setArchived(archived, conversationId: conversationId)
    }
}

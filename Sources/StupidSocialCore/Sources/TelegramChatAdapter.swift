import Foundation

/// One Telegram chat: pages its history (and windows around a message or after one, for jumps), refreshes when
/// Telegram pushes an update on the open session (with a slow poll as a fallback), sends text, replies, photos,
/// videos, files, albums and voice messages, reacts, and moves the read cursor as
/// messages are read. Media, avatars and link previews load lazily through `tgfile:` URLs. In groups it offers
/// members to mention: `@username`, or for someone without one a name mention. Shows who is typing and shares
/// the user's own typing. An album, which Telegram sends as one message per photo or video, shows as one message;
/// custom emoji in text and reactions draw as their images, and voice messages play in the chat. The user's
/// messages show as seen once Telegram's outbox read cursor passes them.
@MainActor
public final class TelegramChatAdapter: ChatAdapter, ChatEditing, ChatDeleting, ChatReactionSending, ChatUnseenReactions, ChatReadReceipts, ChatLiveUpdating, ChatReferenceResolving, ChatMentioning, ChatTyping, ChatCustomEmojis, ChatAudioPreviewing, ChatReactionChoices, ChatButtonPressing, ChatStickerSending, ChatVoiceSending, ChatForwarding, ChatMessageLinking, ChatMuting, ChatArchiving, ChatReadOnlyAccess, ChatWindowing, ChatAlbumSending, ChatVideoSending {
    public let network = ChatNetwork.telegram
    public let canReply = true
    public let acceptsAttachments = true
    /// A fallback to pushed updates; it also re-reads a private chat's "last seen", which ages.
    public let pollInterval: Duration? = .seconds(30)
    public var onChange: (() -> Void)?
    public var onConnectionLost: ((Error?) -> Void)?
    public var onCatchUp: (() -> Void)?
    public var onError: ((Error) -> Void)?
    /// Not in Saved Messages without Premium, where reactions are tags.
    public var acceptsReactions: Bool {
        reactionChoices != []
    }

    /// Loaded once with the chat; Telegram refuses any other emoji.
    public private(set) var reactionChoices: [String]?
    public private(set) var info: ChatInfo
    public var history: ChatHistory?
    public private(set) var referencedMessages: [String: ChatMessage] = [:]
    public private(set) var unavailableReferences: Set<String> = []
    public private(set) var unseenReactionMessageIds: [String] = []
    public private(set) var typingNames: [String] = []
    /// Only the custom emoji the loaded messages use, hidden from the picker: Telegram's sets aren't loaded.
    public private(set) var customEmojis: [String: ChatCustomEmoji] = [:]

    private let client: TelegramClient
    public let peer: TelegramPeer
    /// The messages last rendered: the stretch the chat shows.
    private var loaded: [Int32: TelegramMessage] = [:]
    private var names: [Int64: String] = [:]
    private var avatars: [Int64: URL] = [:]
    /// Lowercased username → user id, so `@username` mentions open the user's profile without looking them up.
    private var usernames: [String: Int64] = [:]
    /// A group's members, offered while typing `@`; loaded once with the chat.
    private var members: [TelegramMember] = []
    private var hasLoadedMembers = false
    /// Telegram's read cursor for incoming messages, as Telegram last confirmed it.
    private var readInboxMaxId: Int32 = 0
    /// How far others have read the user's messages.
    private var readOutboxMaxId: Int32 = 0
    /// Telegram shows no receipts in the chat with yourself.
    private(set) var isSavedMessages = false
    /// A broadcast channel: posts come from the channel, and only its admins may post.
    private var isBroadcast = false
    public private(set) var isReadOnly = false
    private var refreshTask: Task<Void, Never>?
    private var observer: UUID?
    private var statusObserver: UUID?
    private var reactionObserver: UUID?
    private var readOutboxObserver: UUID?
    private var readInboxObserver: UUID?
    /// When the dialog (read positions) was last fetched, so a chat that opens on current stored messages, without
    /// a fetch, still checks its read position.
    private var dialogFetchedAt: Date?
    private var deleteObserver: UUID?
    private var editObserver: UUID?
    /// Messages Telegram said were edited since the last refresh; those older than its page load by id.
    private var editedIds: Set<Int32> = []
    private var typingObserver: UUID?
    private var reconnectObserver: UUID?
    /// Who is typing, in the order they started, and when each indication lapses.
    private var typingUsers: [(userId: Int64, expires: Date)] = []
    private var typingExpiryTask: Task<Void, Never>?
    /// When the user's own typing was last sent; Telegram's apps repeat it every 5 seconds while typing goes on.
    private var typingSentAt: Date?
    /// The user's messages Telegram says have unseen reactions, including ones that aren't loaded.
    private var unreadReactionIds: Set<Int32> = []
    /// Seen here this visit, so they stay seen while Telegram catches up; `pendingSeen` hasn't been sent yet.
    private var seenReactionIds: Set<Int32> = []
    private var pendingSeen: Set<Int32> = []
    /// The other person's last-seen status in a private chat, which the subtitle shows.
    private var userStatus: ChatPresence?
    /// The Chats list's status, which is newer than a saved one.
    private let listedStatus: ChatPresence?
    /// Reply targets being fetched, so a refresh doesn't ask for them again.
    private var pendingReferences: Set<Int32> = []
    /// Custom emoji asked for, so a refresh doesn't ask again, even when one couldn't load (its fallback emoji shows).
    private var requestedEmojiIds: Set<Int64> = []
    /// Everyone who reacted, for messages with more reactions than the few they name, with the message's reactions
    /// as they were asked for: the list is out of date once those change.
    private var allReactors: [Int32: (reactions: [TelegramReaction], recent: [TelegramReactor], people: [TelegramReactor])] = [:]
    private var loadingReactors: Set<Int32> = []
    /// An album's other messages → the message it shows as, so replies to any of them quote the album.
    private var albumIds: [Int32: Int32] = [:]

    /// `avatarURL` is the chat's picture from its Chats row, shown beside a private chat's title.
    public init(client: TelegramClient, peer: TelegramPeer, title: String, userStatus: ChatPresence? = nil, avatarURL: URL? = nil) {
        self.client = client
        self.peer = peer
        listedStatus = userStatus
        self.userStatus = userStatus
        info = ChatInfo(title: title, subtitle: userStatus?.text ?? "", showsSenderNames: peer.kind != .user)
        if peer.kind == .user {
            // The id the person's messages carry, so the initials match their bubbles' color.
            info.avatarUserId = String(peer.id)
            info.avatarURL = avatarURL
        }
    }

    public var key: String {
        "telegram:\(peer.key)"
    }

    // MARK: State

    private struct State: Codable {
        let names: [Int64: String]
        let avatars: [Int64: URL]
        let readInboxMaxId: Int32
        let title: String
        let subtitle: String
        /// Saved so a private chat's "last seen" shows, freshly worded, as it opens.
        let userStatus: ChatPresence?
        let usernames: [String: Int64]
        let readOutboxMaxId: Int32
        let isSavedMessages: Bool
        let reactionChoices: [String]?
        let isBroadcast: Bool?
        let isReadOnly: Bool?
    }

    public func restore(state data: Data) {
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return }
        names = state.names
        avatars = state.avatars
        usernames = state.usernames
        readInboxMaxId = state.readInboxMaxId
        readOutboxMaxId = state.readOutboxMaxId
        isSavedMessages = state.isSavedMessages
        reactionChoices = state.reactionChoices
        isBroadcast = state.isBroadcast ?? false
        isReadOnly = state.isReadOnly ?? false
        userStatus = listedStatus ?? state.userStatus
        info.title = state.title
        info.showsSenderNames = peer.kind != .user && !isBroadcast
        info.subtitle = userStatus?.text ?? state.subtitle
    }

    public func state() -> Data? {
        try? JSONEncoder().encode(State(
            names: names, avatars: avatars, readInboxMaxId: readInboxMaxId, title: info.title, subtitle: info.subtitle,
            userStatus: userStatus, usernames: usernames, readOutboxMaxId: readOutboxMaxId, isSavedMessages: isSavedMessages,
            reactionChoices: reactionChoices, isBroadcast: isBroadcast, isReadOnly: isReadOnly,
        ))
    }

    // MARK: Loading

    /// The newest page comes with the dialog (title, member count, read cursor, status); earlier pages start
    /// before a message id.
    public func fetch(_ request: ChatPageRequest) async throws -> ChatPage {
        switch request {
        case .newest:
            async let dialog = client.dialogState(peer: peer)
            async let page = client.history(peer: peer)
            let (state, history) = try await (dialog, page)
            // Telegram counts them with the dialog, so they're listed only when there are some.
            unreadReactionIds = await state.unreadReactionsCount > 0 ? Set((try? client.unreadReactionMessageIds(peer: peer)) ?? []) : []
            // Quoted messages outside the page load before the chat shows, so replies don't wait on them.
            await resolveReferences(in: history)
            apply(state)
            absorb(history)
            if reactionChoices == nil {
                reactionChoices = try? await client.reactionChoices(peer: peer, isSavedMessages: isSavedMessages)
            }
            // Only mentions need them, so the messages don't wait.
            Task { await loadMembersIfNeeded() }
            return try Self.page(history)
        case let .before(cursor):
            guard let oldest = Int32(cursor.value) else { throw TelegramError.protocolViolation("bad cursor") }
            let history = try await client.history(peer: peer, offsetId: oldest)
            await resolveReferences(in: history)
            absorb(history)
            return try Self.page(history)
        case let .after(cursor):
            guard let newest = Int32(cursor.value) else { throw TelegramError.protocolViolation("bad cursor") }
            let history = try await client.history(peer: peer, offsetId: newest + 1, newer: Self.pageSize, limit: Self.pageSize)
            await resolveReferences(in: history)
            absorb(history)
            return try Self.windowPage(history, offsetId: newest + 1, newer: Self.pageSize, limit: Self.pageSize)
        case let .around(messageId):
            guard let id = Int32(messageId) else { throw TelegramError.protocolViolation("bad message id") }
            let history = try await client.history(peer: peer, offsetId: id, newer: Self.pageSize / 2, limit: Self.pageSize)
            // A deleted message leaves nothing to show around.
            guard history.messages.contains(where: { $0.id == id }) else { return ChatPage(records: [], earlier: nil) }
            await resolveReferences(in: history)
            absorb(history)
            return try Self.windowPage(history, offsetId: id, newer: Self.pageSize / 2, limit: Self.pageSize)
        }
    }

    /// As many as `history(peer:)` loads.
    private static let pageSize = 40

    /// A window from `TelegramClient.history(peer:offsetId:newer:limit:)`. Earlier history continues unless fewer
    /// messages than asked for came before `offsetId`; later history unless fewer came at or after it, or Telegram
    /// counted no more than came.
    nonisolated static func windowPage(_ history: TelegramHistoryPage, offsetId: Int32, newer: Int, limit: Int) throws -> ChatPage {
        let ids = history.messages.map(\.id)
        let atOrAfter = ids.filter { $0 >= offsetId }
        let before = ids.filter { $0 < offsetId }
        let reachesStart = before.count < limit - newer
        let reachesNewest = atOrAfter.count < newer || history.atOrAfterOffset.map { atOrAfter.count >= $0 } ?? false
        return try ChatPage(
            records: history.messages.map(record),
            earlier: reachesStart ? nil : ids.min().map { ChatCursor(String($0)) },
            later: reachesNewest ? nil : atOrAfter.max().map { ChatCursor(String($0)) },
        )
    }

    public func cursor(before record: ChatRecord) -> ChatCursor? {
        ChatCursor(record.id)
    }

    nonisolated static func record(_ message: TelegramMessage) throws -> ChatRecord {
        try ChatRecord(id: String(message.id), sortKey: Int64(message.id), encoding: message)
    }

    /// Telegram returns pages newest first; one that holds the chat's every remaining message has no more.
    nonisolated static func page(_ history: TelegramHistoryPage) throws -> ChatPage {
        let oldest = history.messages.map(\.id).min()
        return try ChatPage(records: history.messages.map(record), earlier: history.hasMore ? oldest.map { ChatCursor(String($0)) } : nil)
    }

    /// The names and pictures a page brings, and the end of typing for whoever's new message it holds.
    private func absorb(_ page: TelegramHistoryPage) {
        let senders = Set(page.messages.filter { loaded[$0.id] == nil && !$0.isOutgoing }.compactMap { $0.senderId ?? (peer.kind == .user ? peer.id : nil) })
        if typingUsers.contains(where: { senders.contains($0.userId) }) {
            typingUsers.removeAll { senders.contains($0.userId) }
            _ = updateTypingNames()
        }
        names.merge(page.names) { $1 }
        avatars.merge(page.avatars) { $1 }
        usernames.merge(page.usernames) { $1 }
    }

    /// Who can be mentioned; a group that hides its members just offers none.
    private func loadMembersIfNeeded() async {
        // Only a channel's admins may list its subscribers.
        guard peer.kind != .user, !hasLoadedMembers, !isReadOnly else { return }
        hasLoadedMembers = true
        guard let list = try? await client.members(peer: peer) else { return }
        members = list.members
        for member in list.members {
            if let username = member.username {
                usernames[username.lowercased()] = member.id
            }
            avatars[member.id] = avatars[member.id] ?? member.avatarURL
        }
        onChange?()
    }

    private func apply(_ dialog: TelegramDialogState) {
        dialogFetchedAt = Date()
        info.title = dialog.title
        if dialog.readInboxMaxId > readInboxMaxId {
            readInboxMaxId = dialog.readInboxMaxId
        }
        readOutboxMaxId = max(readOutboxMaxId, dialog.readOutboxMaxId)
        isSavedMessages = dialog.isSavedMessages
        isBroadcast = dialog.isBroadcast
        isReadOnly = !dialog.canPost
        info.showsSenderNames = peer.kind != .user && !isBroadcast
        userStatus = dialog.userStatus
        let noun = isBroadcast ? "subscribers" : "members"
        info.subtitle = dialog.memberCount.map { "\($0) \(noun)" } ?? (dialog.isBot ? "Bot" : userStatus?.text ?? "")
    }

    public func startFollowing() async {
        guard observer == nil else { return }
        observer = await client.addUpdateObserver(peer: peer) { [weak self] in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        reactionObserver = await client.addReactionObserver(peer: peer) { [weak self] in
            Task { @MainActor in await self?.refreshUnseenReactions() }
        }
        readOutboxObserver = await client.addReadOutboxObserver(peer: peer) { [weak self] maxId in
            Task { @MainActor in self?.apply(readOutboxMaxId: maxId) }
        }
        readInboxObserver = await client.addReadInboxObserver(peer: peer) { [weak self] maxId in
            Task { @MainActor in self?.apply(readInboxMaxId: maxId) }
        }
        // Opened on stored messages without a fetch, the read position saved on the last visit may be behind: read
        // on another device meanwhile, the chat counted those messages unread again and put its row back.
        if dialogFetchedAt.map({ Date().timeIntervalSince($0) > 5 }) ?? true {
            Task { [weak self, client, peer] in
                guard let state = try? await client.dialogState(peer: peer) else { return }
                self?.apply(readInboxMaxId: state.readInboxMaxId)
                self?.apply(readOutboxMaxId: state.readOutboxMaxId)
            }
        }
        deleteObserver = await client.addDeleteObserver(peer: peer) { [weak self] ids in
            Task { @MainActor in try? self?.history?.delete(ids: ids.map(String.init)) }
        }
        editObserver = await client.addEditObserver(peer: peer) { [weak self] ids in
            Task { @MainActor in self?.editedIds.formUnion(ids) }
        }
        typingObserver = await client.addTypingObserver(peer: peer) { [weak self] userId, isTyping in
            Task { @MainActor in self?.setTyping(userId: userId, isTyping: isTyping) }
        }
        reconnectObserver = await client.addReconnectObserver { [weak self] in
            Task { @MainActor in self?.onCatchUp?() }
        }
        if peer.kind == .user {
            statusObserver = await client.addStatusObserver(userId: peer.id) { [weak self] status in
                Task { @MainActor in self?.apply(status: status) }
            }
        }
    }

    public func stopFollowing() {
        refreshTask?.cancel()
        for id in [observer, statusObserver, reactionObserver, readOutboxObserver, readInboxObserver, deleteObserver, editObserver, typingObserver, reconnectObserver].compactMap(\.self) {
            Task { [client] in await client.removeUpdateObserver(id) }
        }
        observer = nil
        statusObserver = nil
        reactionObserver = nil
        readOutboxObserver = nil
        readInboxObserver = nil
        deleteObserver = nil
        editObserver = nil
        editedIds = []
        typingObserver = nil
        reconnectObserver = nil
        typingUsers = []
        if updateTypingNames() {
            onChange?()
        }
    }

    private func apply(status: ChatPresence) {
        userStatus = status
        info.subtitle = status.text
        onChange?()
    }

    /// Updates arrive in bursts (the message, then read and typing updates), so one refresh follows each burst.
    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            await refreshNewest()
        }
    }

    private func refreshNewest() async {
        let edited = editedIds
        editedIds = []
        guard let page = try? await client.history(peer: peer, limit: 30) else {
            editedIds.formUnion(edited)
            return
        }
        await resolveReferences(in: page)
        absorb(page)
        do {
            try history?.apply(newest: Self.page(page))
        } catch {
            onError?(error)
        }
        await refreshEdited(edited.subtracting(page.messages.map(\.id)))
    }

    /// Stored messages edited outside the newest page, such as an old post a channel's admin corrected; the update
    /// that said so names them, and they load by id. Messages that aren't stored are left to load as they're reached.
    private func refreshEdited(_ ids: Set<Int32>) async {
        let stored = ids.filter { (try? history?.record(id: String($0))) != nil }.sorted()
        guard !stored.isEmpty, let page = try? await client.messages(peer: peer, ids: stored) else { return }
        await resolveReferences(in: page)
        absorb(page)
        do {
            try history?.write(page.messages.map(Self.record))
        } catch {
            onError?(error)
        }
    }

    /// Text is added as sent; media waits for Telegram's copy (its photo sizes and file reference), which the
    /// refresh after sending loads.
    public func send(_ message: ChatOutgoing) async throws -> String? {
        // Telegram's apps end the sender's typing when the message arrives.
        typingSentAt = nil
        let replyTo = message.replyToId.flatMap { Int32($0) }
        let (text, mentions) = Self.resolvingMentions(in: message.text, names: Dictionary(members.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }))
        let id = if message.attachments.count > 1 {
            try await sendAlbums(message.attachments, caption: text, mentions: mentions, italics: message.italics, links: message.links, replyTo: replyTo)
        } else if let attachment = message.attachment {
            try await client.sendMedia(
                peer: peer,
                file: Self.outgoingFile(attachment),
                caption: text,
                mentions: mentions,
                italics: message.italics,
                links: message.links,
                replyTo: replyTo,
            )
        } else {
            try await client.send(peer: peer, text: text, mentions: mentions, italics: message.italics, links: message.links, replyTo: replyTo)
        }
        if message.attachment == nil, let id {
            var sent = TelegramMessage(id: id, date: Date(), text: text, caption: text, mentions: mentions.isEmpty ? nil : mentions, senderId: nil, isOutgoing: true, replyToId: replyTo, isService: false)
            // Plain text with name mentions, which an edit keeps, so it can be edited before Telegram's copy loads.
            sent.isEditable = true
            try history?.write([Self.record(sent)])
        } else {
            scheduleRefresh()
        }
        return id.map(String.init)
    }

    /// A photo, a video (with what Telegram shows it by), or a file.
    private static func outgoingFile(_ attachment: ChatAttachment) async throws -> TelegramOutgoingFile {
        let isVideo = !attachment.isImage && attachment.mimeType.hasPrefix("video/")
        let video = isVideo ? try await TelegramVideoInfo.read(attachment.data, mimeType: attachment.mimeType) : nil
        return TelegramOutgoingFile(data: attachment.data, mimeType: attachment.mimeType, filename: attachment.filename, isImage: attachment.isImage, video: video)
    }

    /// Several attachments as Telegram's apps send them: photos and videos in albums, files in albums of their own,
    /// 10 to an album (`albumGroups`). The caption and reply go with the first, whose first message's id it returns.
    private func sendAlbums(_ attachments: [ChatAttachment], caption: String, mentions: [TelegramMention], italics: [NSRange], links: [ChatOutgoingLink], replyTo: Int32?) async throws -> Int32? {
        var firstId: Int32?
        for (index, group) in Self.albumGroups(attachments).enumerated() {
            var files: [TelegramOutgoingFile] = []
            for attachment in group {
                try await files.append(Self.outgoingFile(attachment))
            }
            let isFirst = index == 0
            let id = if files.count == 1 {
                try await client.sendMedia(peer: peer, file: files[0], caption: isFirst ? caption : "", mentions: isFirst ? mentions : [], italics: isFirst ? italics : [], links: isFirst ? links : [], replyTo: isFirst ? replyTo : nil)
            } else {
                try await client.sendAlbum(peer: peer, files: files, caption: isFirst ? caption : "", mentions: isFirst ? mentions : [], italics: isFirst ? italics : [], links: isFirst ? links : [], replyTo: isFirst ? replyTo : nil)
            }
            firstId = firstId ?? id
        }
        return firstId
    }

    /// Telegram refuses an album mixing photos or videos with files (`MEDIA_INVALID`) and takes at most 10 to one
    /// (probe `send-album`, observed 2026-12-18), so photos and videos go first, in order, then files, 10 at a time.
    nonisolated static func albumGroups(_ attachments: [ChatAttachment]) -> [[ChatAttachment]] {
        func isVisual(_ attachment: ChatAttachment) -> Bool {
            attachment.isImage || attachment.mimeType.hasPrefix("video/")
        }
        func chunks(_ items: [ChatAttachment]) -> [[ChatAttachment]] {
            stride(from: 0, to: items.count, by: 10).map { Array(items[$0 ..< min($0 + 10, items.count)]) }
        }
        return chunks(attachments.filter(isVisual)) + chunks(attachments.filter { !isVisual($0) })
    }

    // MARK: Stickers

    public func stickerSets() async throws -> [ChatStickerSet] {
        try await client.stickerSets()
    }

    public func stickers(inSet id: String) async throws -> [ChatSticker] {
        try await client.stickers(inSet: id)
    }

    public func stickers(forEmoji emoji: String) async throws -> [ChatSticker] {
        try await client.stickers(forEmoji: emoji)
    }

    /// Waits for Telegram's copy of the message, as media does.
    public func send(sticker: ChatSticker, replyToId: String?) async throws -> String? {
        typingSentAt = nil
        let id = try await client.send(peer: peer, sticker: sticker, replyTo: replyToId.flatMap { Int32($0) })
        scheduleRefresh()
        return id.map(String.init)
    }

    // MARK: Voice messages

    /// Sent as Ogg Opus, as Telegram's apps send them; encoded off the main thread.
    public func send(voice: ChatVoiceNote, replyToId: String?) async throws -> String? {
        typingSentAt = nil
        let fileURL = voice.fileURL
        let data = try await Task.detached { try OggOpusEncoder.encode(fileAt: fileURL) }.value
        let id = try await client.sendVoice(peer: peer, oggOpus: data, duration: voice.duration, waveform: voice.waveform, replyTo: replyToId.flatMap { Int32($0) })
        scheduleRefresh()
        return id.map(String.init)
    }

    // MARK: Links

    /// Supergroups' and channels' messages have `t.me/c/<channel id>/<message id>` links, which open for members;
    /// private chats and basic groups have none.
    public func link(toMessage messageId: String) -> URL? {
        guard peer.kind == .channel, let id = Int32(messageId) else { return nil }
        return URL(string: "https://t.me/c/\(peer.id)/\(id)")
    }

    // MARK: Forwarding

    /// This chat and the message's ids, an album's every message among them, as `messages.forwardMessages` takes them.
    struct ForwardReference: Codable {
        let peer: TelegramPeer
        let ids: [Int32]
    }

    public func forwardReference(for message: ChatMessage) -> String? {
        guard let id = Int32(message.id) else { return nil }
        let ids = [id] + albumIds.filter { $0.value == id }.map(\.key).sorted()
        guard let data = try? JSONEncoder().encode(ForwardReference(peer: peer, ids: ids)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `messages.forwardMessages`, which marks the copy forwarded from the original sender (probe `forward`).
    public func forward(reference: String) async throws -> String? {
        let reference = try JSONDecoder().decode(ForwardReference.self, from: Data(reference.utf8))
        typingSentAt = nil
        let id = try await client.forward(from: reference.peer, ids: reference.ids, to: peer)
        scheduleRefresh()
        return id.map(String.init)
    }

    /// The draft with each `@<user id>` the composer put in for someone without a username replaced by their
    /// name, and the name mentions that go with it. Usernames can't start with a digit, so these can't be one;
    /// ids of people not in `names` stay as typed.
    nonisolated static func resolvingMentions(in text: String, names: [Int64: String]) -> (text: String, mentions: [TelegramMention]) {
        let source = text as NSString
        let output = NSMutableString()
        var mentions: [TelegramMention] = []
        var cursor = 0
        for match in idMentionPattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let id = Int64(source.substring(with: match.range(at: 1))), let name = names[id] else { continue }
            output.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            mentions.append(TelegramMention(offset: output.length, length: (name as NSString).length, userId: id, username: nil))
            output.append(name)
            cursor = NSMaxRange(match.range)
        }
        output.append(source.substring(from: cursor))
        return (output as String, mentions)
    }

    private nonisolated static let idMentionPattern = try! NSRegularExpression(pattern: #"(?<![\w@])@([0-9]+)(?!\w)"#)

    // MARK: Editing

    /// Telegram's `edit_time_limit` (observed 2026-10-31); messages in Saved Messages can be edited at any time.
    private static let editTimeLimit: TimeInterval = 48 * 60 * 60

    /// The caption, with each name mention written as `@<user id>`, as the composer writes one, so the edit
    /// sends it again.
    public func editableText(of message: ChatMessage) -> String? {
        guard let id = Int32(message.id), let original = loaded[id], original.isOutgoing, original.isEditable == true,
              isSavedMessages || Date().timeIntervalSince(original.date) < Self.editTimeLimit
        else { return nil }
        let text = NSMutableString(string: original.caption)
        for mention in (original.mentions ?? []).sorted(by: { $0.offset > $1.offset }) {
            guard let userId = mention.userId, NSMaxRange(mention.range) <= text.length else { continue }
            text.replaceCharacters(in: mention.range, with: "@\(userId)")
        }
        return text as String
    }

    /// Shown at once; Telegram's copy follows with the refresh.
    public func edit(_ messageId: String, text: String) async throws {
        guard let id = Int32(messageId), let original = loaded[id] else { return }
        // People the message mentions by name keep the names it showed, as do members the composer offered.
        var names = Dictionary(members.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let caption = original.caption as NSString
        for mention in original.mentions ?? [] {
            guard let userId = mention.userId, NSMaxRange(mention.range) <= caption.length else { continue }
            names[userId] = caption.substring(with: mention.range)
        }
        let (resolved, mentions) = Self.resolvingMentions(in: text, names: names)
        try await client.edit(peer: peer, messageId: id, text: resolved, mentions: mentions)
        var edited = original
        if original.text == original.caption {
            edited.text = resolved
        }
        edited.caption = resolved
        edited.mentions = mentions.isEmpty ? nil : mentions
        edited.editDate = Date()
        try history?.write([Self.record(edited)])
        scheduleRefresh()
    }

    // MARK: Deleting

    /// The user's own messages, which Telegram lets them delete for everyone at any time.
    public func canDelete(_ message: ChatMessage) -> Bool {
        guard let id = Int32(message.id), let original = loaded[id] else { return false }
        return original.isOutgoing && !original.isService
    }

    /// An album shows as one message, so its other messages go with it. Removed at once; Telegram's
    /// `updateDeleteMessages` refresh follows.
    public func delete(_ messageId: String) async throws {
        guard let id = Int32(messageId), loaded[id] != nil else { return }
        let ids = [id] + albumIds.filter { $0.value == id }.map(\.key)
        try await client.delete(peer: peer, messageIds: ids)
        try history?.delete(ids: ids.map(String.init))
    }

    // MARK: Buttons

    /// Sends a callback button's data to the bot; the bot's edit of the message follows with the refresh.
    public func press(_ button: ChatMessageButton, on messageId: String) async throws -> ChatButtonAnswer? {
        let position = button.id.split(separator: ".").compactMap { Int($0) }
        guard let id = Int32(messageId), let rows = loaded[id]?.buttons, position.count == 2,
              rows.indices.contains(position[0]), rows[position[0]].indices.contains(position[1]),
              case let .callback(data) = rows[position[0]][position[1]].kind
        else { throw TelegramError.protocolViolation("no such button") }
        let answer = try await client.callbackAnswer(peer: peer, messageId: id, data: data)
        scheduleRefresh()
        guard answer.message != nil || answer.url != nil else { return nil }
        return ChatButtonAnswer(text: answer.message, isAlert: answer.isAlert, url: answer.url.flatMap(URL.init(string:)))
    }

    // MARK: Mentions

    /// Mentions are marked by position (`ChatMessage.mentions`), not written as `@user_id`.
    public var mentionPattern: NSRegularExpression? {
        nil
    }

    public var mentionNames: [String: String] {
        [:]
    }

    /// Members whose name or username starts with the query, then whose name has a word that does; online ones
    /// first for a bare `@`. Each is inserted as `@username`, or `@<user id>` for someone without one, which
    /// sending turns into their name.
    public func mentionSuggestions(for query: String) -> [ChatUser] {
        let query = query.lowercased()
        func rank(_ member: TelegramMember) -> Int? {
            if query.isEmpty { return member.status == .online ? 0 : 1 }
            let name = member.name.lowercased()
            if name.hasPrefix(query) || member.username?.lowercased().hasPrefix(query) == true { return 0 }
            if name.split(separator: " ").contains(where: { $0.hasPrefix(query) }) { return 1 }
            return nil
        }
        return members
            .filter { !$0.isYou }
            .compactMap { member in rank(member).map { (member, $0) } }
            .sorted { $0.1 < $1.1 }
            .prefix(5)
            .map { member, _ in ChatUser(id: member.username ?? String(member.id), name: member.name, avatarURL: member.avatarURL) }
    }

    // MARK: Typing

    private func setTyping(userId: Int64, isTyping: Bool) {
        if !isTyping {
            typingUsers.removeAll { $0.userId == userId }
        } else if let index = typingUsers.firstIndex(where: { $0.userId == userId }) {
            typingUsers[index].expires = Date().addingTimeInterval(6)
        } else {
            typingUsers.append((userId, Date().addingTimeInterval(6)))
        }
        if updateTypingNames() {
            onChange?()
        }
    }

    /// Drops lapsed indications, wakes again at the next one, and says whether the names changed.
    private func updateTypingNames() -> Bool {
        let now = Date()
        typingUsers.removeAll { $0.expires <= now }
        typingExpiryTask?.cancel()
        if let next = typingUsers.map(\.expires).min() {
            typingExpiryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(next.timeIntervalSinceNow + 0.05))
                guard !Task.isCancelled, let self else { return }
                if updateTypingNames() {
                    onChange?()
                }
            }
        }
        let names = typingUsers.map { typingName(of: $0.userId) }
        guard names != typingNames else { return false }
        typingNames = names
        return true
    }

    private func typingName(of userId: Int64) -> String {
        if peer.kind == .user {
            return info.title
        }
        return names[userId] ?? members.first { $0.id == userId }?.name ?? "Someone"
    }

    /// Repeats the indication every 5 seconds while the draft changes, so it lapses 6 seconds after the last
    /// edit; clearing the draft ends it now.
    public func draftDidChange(_ draft: String) {
        let isEmpty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isEmpty {
            guard let sentAt = typingSentAt, Date().timeIntervalSince(sentAt) < 6 else { return }
            typingSentAt = nil
            Task { [client, peer] in try? await client.setTyping(peer: peer, isTyping: false) }
            return
        }
        if let typingSentAt, Date().timeIntervalSince(typingSentAt) < 5 { return }
        typingSentAt = Date()
        Task { [client, peer] in try? await client.setTyping(peer: peer, isTyping: true) }
    }

    // MARK: Read position

    public func isAfterReadPosition(_ message: ChatMessage) -> Bool {
        (Int32(message.id) ?? 0) > readInboxMaxId
    }

    /// Moves Telegram's read cursor to the newest message shown when that passes an unread one, once Telegram
    /// accepts it.
    public func markRead(upTo message: ChatMessage) -> (@MainActor () async throws -> Void)? {
        guard let id = Int32(message.id), id > readInboxMaxId,
              loaded.values.contains(where: { !$0.isOutgoing && $0.id > readInboxMaxId && $0.id <= id })
        else { return nil }
        return { [weak self, client, peer] in
            try await client.markRead(peer: peer, maxId: id)
            guard let self, id > readInboxMaxId else { return }
            readInboxMaxId = id
        }
    }

    /// Telegram's read position only moves forward.
    private func apply(readInboxMaxId maxId: Int32) {
        guard maxId > readInboxMaxId else { return }
        readInboxMaxId = maxId
        onChange?()
    }

    private func apply(readOutboxMaxId maxId: Int32) {
        guard maxId > readOutboxMaxId else { return }
        readOutboxMaxId = maxId
        onChange?()
    }

    public func receipt(for message: ChatMessage) -> ChatReceipt? {
        guard !isSavedMessages, let id = Int32(message.id) else { return nil }
        return id <= readOutboxMaxId ? .seen : .sent
    }

    // MARK: Reactions

    public func yourEmojis(on messageId: String) -> [String] {
        guard let id = Int32(messageId) else { return [] }
        return (loaded[id]?.reactions ?? []).filter(\.isMine).map(\.emoji)
    }

    /// Telegram keeps one reaction per person without Premium, so a new emoji replaces yours and your current
    /// one removes it. Shown right away, then replaced by Telegram's totals, or put back if it fails.
    public func toggleReaction(_ emoji: String, on messageId: String) async throws {
        guard let id = Int32(messageId), let message = loaded[id] else { return }
        let previous = (message.reactions, message.reactors)
        let removing = message.reactions.contains { $0.isMine && $0.emoji == emoji }
        var totals = message.reactions.compactMap { reaction -> TelegramReaction? in
            guard reaction.isMine else { return reaction }
            return reaction.count > 1 ? TelegramReaction(emoji: reaction.emoji, count: reaction.count - 1, isMine: false) : nil
        }
        if !removing {
            if let index = totals.firstIndex(where: { $0.emoji == emoji }) {
                totals[index] = TelegramReaction(emoji: emoji, count: totals[index].count + 1, isMine: true)
            } else {
                totals.append(TelegramReaction(emoji: emoji, count: 1, isMine: true))
            }
        }
        setReactions(totals, reactors: message.reactors.filter { !$0.isMine }, on: id)
        do {
            if let updated = try await client.setReaction(peer: peer, messageId: id, emoji: removing ? nil : emoji) {
                setReactions(updated.totals, reactors: updated.reactors, on: id)
            }
        } catch {
            setReactions(previous.0, reactors: previous.1, on: id)
            throw error
        }
    }

    /// A reaction changed on one of the chat's messages, which may be an older one than the refresh loads.
    private func refreshUnseenReactions() async {
        guard let ids = try? await client.unreadReactionMessageIds(peer: peer) else { return }
        unreadReactionIds = Set(ids)
        scheduleRefresh()
    }

    /// Telegram marks reactions seen per message, as its apps do when the messages show.
    public func markReactionsSeen(on messageIds: Set<String>) -> (@MainActor () async throws -> Void)? {
        let ids = Set(messageIds.compactMap { Int32($0) })
        seenReactionIds.formUnion(ids)
        pendingSeen.formUnion(ids)
        updateUnseenReactions()
        onChange?()
        return { [weak self] in
            guard let self, !pendingSeen.isEmpty else { return }
            let sending = pendingSeen
            try await client.markReactionsSeen(peer: peer, messageIds: sending.sorted())
            pendingSeen.subtract(sending)
        }
    }

    private func setReactions(_ totals: [TelegramReaction], reactors: [TelegramReactor], on id: Int32) {
        try? history?.update(id: String(id)) { record in
            var message = try record.decode(TelegramMessage.self)
            message.reactions = totals
            message.reactors = reactors
            return try Self.record(message)
        }
    }

    public func reactors(of emoji: String, on messageId: String) -> [ChatReactor] {
        guard let id = Int32(messageId), let message = loaded[id] else { return [] }
        return reactors(on: message).filter { $0.emoji == emoji }.map { reactor in
            ChatReactor(
                user: reactor.isMine ? ChatUser(id: "you", name: "You", avatarURL: nil) : ChatUser(id: String(reactor.peerId), name: names[reactor.peerId], avatarURL: avatars[reactor.peerId]),
                date: nil,
                isYou: reactor.isMine,
            )
        }
    }

    /// Fetches, in one call, the messages replies in `page` quote that are neither in it nor loaded; ones
    /// Telegram doesn't return (deleted, or in another chat) show as unavailable.
    private func resolveReferences(in page: TelegramHistoryPage) async {
        let inPage = Set(page.messages.map(\.id))
        let missing = Set(page.messages.compactMap(\.replyToId)).filter { id in
            !inPage.contains(id) && loaded[id] == nil && (try? history?.record(id: String(id))) == nil && !pendingReferences.contains(id)
                && referencedMessages[String(id)] == nil && !unavailableReferences.contains(String(id))
        }
        guard !missing.isEmpty else { return }
        pendingReferences.formUnion(missing)
        defer { pendingReferences.subtract(missing) }
        guard let found = try? await client.messages(peer: peer, ids: Array(missing)) else { return }
        names.merge(found.names) { $1 }
        avatars.merge(found.avatars) { $1 }
        usernames.merge(found.usernames) { $1 }
        for message in found.messages {
            referencedMessages[String(message.id)] = chatMessage(message)
        }
        for id in missing where !found.messages.contains(where: { $0.id == id }) {
            unavailableReferences.insert(String(id))
        }
    }

    /// Everyone who reacted once loaded, until then the latest few the message names. The chat asks as the message
    /// shows, so the list is usually there by the time it opens.
    private func reactors(on message: TelegramMessage) -> [TelegramReactor] {
        guard Self.namesOnlySomeReactors(message) else { return message.reactors }
        if let all = allReactors[message.id], all.reactions == message.reactions, all.recent == message.reactors {
            return all.people
        }
        loadReactors(of: message)
        return message.reactors
    }

    /// Whether Telegram left out some of the people who reacted. A message that names nobody is in a broadcast
    /// channel, which doesn't say who reacted.
    nonisolated static func namesOnlySomeReactors(_ message: TelegramMessage) -> Bool {
        !message.reactors.isEmpty && message.reactions.reduce(0) { $0 + $1.count } > message.reactors.count
    }

    private func loadReactors(of message: TelegramMessage) {
        guard loadingReactors.insert(message.id).inserted else { return }
        Task { [weak self, client, peer] in
            let found = try? await client.reactors(peer: peer, messageId: message.id)
            guard let self else { return }
            loadingReactors.remove(message.id)
            guard let found else { return }
            names.merge(found.names) { $1 }
            avatars.merge(found.avatars) { $1 }
            allReactors[message.id] = (message.reactions, message.reactors, found.reactors)
            onChange?()
        }
    }

    // MARK: Display

    /// The stored stretch the chat shows; it is also what actions (editing, reactions, albums) work on.
    public func render(_ records: [ChatRecord]) -> ChatRendering {
        loaded = Dictionary(records.compactMap { try? $0.decode(TelegramMessage.self) }.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let sorted = loaded.values.sorted { $0.id < $1.id }
        var totals: [String: [ChatReaction]] = [:]
        for message in sorted where !message.reactions.isEmpty {
            totals[String(message.id)] = message.reactions
                .map { ChatReaction(emoji: $0.emoji, count: $0.count, includesYou: $0.isMine) }
                .sorted { ($0.count, $0.emoji) > ($1.count, $1.emoji) }
        }
        updateUnseenReactions()
        let shown = Self.albums(sorted)
        albumIds = shown.albumIds
        loadCustomEmojis(in: sorted)
        return ChatRendering(messages: shown.messages.map(chatMessage), reactions: totals)
    }

    /// Telegram's list, and shown messages whose recent reactions say so, which arrive with a refresh.
    private func updateUnseenReactions() {
        let flagged = loaded.values.filter { $0.isOutgoing && $0.reactors.contains(where: \.isUnread) }.map(\.id)
        unseenReactionMessageIds = unreadReactionIds.union(flagged).subtracting(seenReactionIds).sorted().map(String.init)
    }

    /// Runs of messages from one sender sharing a `groupedId` become one message: the one with the caption (else
    /// the first), with every item's media. Reactions stay on that message's own.
    /// `albumIds` maps each album's other messages to the one it shows as.
    nonisolated static func albums(_ sorted: [TelegramMessage]) -> (messages: [TelegramMessage], albumIds: [Int32: Int32]) {
        var groups: [[TelegramMessage]] = []
        for message in sorted {
            if let groupedId = message.groupedId, let last = groups.last?.last, last.groupedId == groupedId, last.senderId == message.senderId {
                groups[groups.count - 1].append(message)
            } else {
                groups.append([message])
            }
        }
        var albumIds: [Int32: Int32] = [:]
        let messages = groups.map { group in
            guard group.count > 1 else { return group[0] }
            var shown = group.first { !$0.caption.isEmpty } ?? group[0]
            for member in group where member.id != shown.id {
                albumIds[member.id] = shown.id
            }
            shown.embeds = group.flatMap(\.embeds)
            return shown
        }
        return (messages, albumIds)
    }

    /// Looks up the images of custom emoji in text and reactions that aren't in `customEmojis` yet.
    private func loadCustomEmojis(in messages: [TelegramMessage]) {
        let used = messages.flatMap { message in
            (message.customEmojis ?? []).map(\.documentId) + message.reactions.compactMap { TelegramCustomEmoji.documentId(fromKey: $0.emoji) }
        }
        let missing = Set(used).subtracting(requestedEmojiIds)
        guard !missing.isEmpty else { return }
        requestedEmojiIds.formUnion(missing)
        Task { [weak self, client] in
            guard let images = try? await client.customEmojiImages(documentIds: Array(missing)), !images.isEmpty, let self else { return }
            for (documentId, image) in images {
                let key = TelegramCustomEmoji.key(documentId: documentId)
                customEmojis[key] = ChatCustomEmoji(key: key, url: image.url, alt: image.alt, aspectRatio: image.aspectRatio, isHidden: true)
            }
            onChange?()
        }
    }

    /// Voice messages and audio files play from a local copy: the player can't read `tgfile:` URLs.
    public func audioPreviewURL(for previewId: String) async -> URL? {
        guard let url = URL(string: previewId), url.scheme == TelegramMediaURL.scheme else { return nil }
        return try? await ChatMediaFiles.shared.file(for: url)
    }

    private static func chatEmbed(_ embed: TelegramEmbed) -> ChatEmbed {
        switch embed {
        case let .image(url, aspectRatio):
            .image(url: url, aspectRatio: aspectRatio, alt: nil, link: nil, opensViewer: true)
        case let .card(title, subtitle, systemImage, imageURL, link):
            .card(title: title, subtitle: subtitle, systemImage: systemImage, imageURL: imageURL, link: link)
        case let .video(url, posterURL, aspectRatio, duration, isGIF):
            .video(url: url, posterURL: posterURL, aspectRatio: aspectRatio, duration: duration, isGIF: isGIF)
        case let .file(url, filename, subtitle, thumbnailURL):
            .file(url: url, filename: filename, subtitle: subtitle, thumbnailURL: thumbnailURL)
        case let .audio(url, title, subtitle):
            .audio(previewId: url.absoluteString, title: title, subtitle: subtitle, detail: nil, imageURL: nil, link: nil)
        case let .voice(url, duration, waveform):
            .voice(previewId: url.absoluteString, duration: duration, waveform: waveform ?? [])
        case let .sticker(sticker):
            .sticker(sticker)
        case let .linkPreview(title, subtitle, link, media):
            .linkPreview(title: title, subtitle: subtitle, link: link, media: media.map(chatEmbed))
        }
    }

    private func chatMessage(_ message: TelegramMessage) -> ChatMessage {
        let id = String(message.id)
        if message.isService {
            return ChatMessage(
                id: id,
                sender: ChatUser(id: "telegram", name: "Telegram", avatarURL: nil, isSystem: true),
                timestamp: message.date,
                text: message.text,
                isOwn: false,
            )
        }
        let sender = if message.isOutgoing {
            ChatUser(id: "you", name: "You", avatarURL: nil)
        } else {
            ChatUser(
                id: message.senderId.map(String.init) ?? peer.key,
                name: message.senderId.flatMap { names[$0] } ?? info.title,
                // A channel's posts carry no sender: they show the channel's picture.
                avatarURL: (message.senderId ?? (peer.kind == .chat ? nil : peer.id)).flatMap { avatars[$0] },
            )
        }
        let embeds = message.embeds.map(Self.chatEmbed)
        // Media without a caption shows only the media; media the app can't draw shows its label.
        let text: String? = if !message.caption.isEmpty {
            message.caption
        } else if embeds.isEmpty {
            message.text
        } else {
            nil
        }
        return ChatMessage(
            id: id,
            sender: sender,
            timestamp: message.date,
            text: text,
            embeds: embeds,
            replyToId: message.replyToId.map { String(albumIds[$0] ?? $0) },
            isOwn: message.isOutgoing,
            spoilers: text == message.caption ? message.spoilers ?? [] : [],
            mentions: text == message.caption ? (message.mentions ?? []).map(chatMention) : [],
            customEmojis: text == message.caption ? (message.customEmojis ?? []).map { ChatMessageCustomEmoji(range: $0.range, key: TelegramCustomEmoji.key(documentId: $0.documentId)) } : [],
            isEdited: message.editDate != nil,
            buttons: (message.buttons ?? []).enumerated().map { row, buttons in
                buttons.enumerated().map { column, button in
                    let action: ChatMessageButton.Action = switch button.kind {
                    case .callback: .press
                    case let .url(url): URL(string: url).map { .link($0) } ?? .unsupported
                    case let .copy(text): .copy(text)
                    case .unsupported: .unsupported
                    }
                    return ChatMessageButton(id: "\(row).\(column)", title: button.text, action: action)
                }
            },
            forwardedFrom: message.forward.map { ChatForwardOrigin(name: $0.name ?? $0.fromId.flatMap { names[$0] }) },
        )
    }

    /// A mention opens its user's profile: by id, or by `@username` when that user isn't loaded.
    private func chatMention(_ mention: TelegramMention) -> ChatMessageMention {
        let userId = mention.userId ?? mention.username.flatMap { usernames[$0.lowercased()] }
        return ChatMessageMention(range: mention.range, userId: userId.map(String.init) ?? "@\(mention.username ?? "")")
    }
}

// MARK: Muting and archiving

public extension TelegramChatAdapter {
    func setMuted(_ muted: Bool) async throws {
        try await client.setMuted(peer: peer, muted: muted)
    }

    /// Telegram doesn't archive Saved Messages.
    var canArchive: Bool {
        !isSavedMessages
    }

    func setArchived(_ archived: Bool) async throws {
        try await client.setArchived(peer: peer, archived: archived)
    }
}

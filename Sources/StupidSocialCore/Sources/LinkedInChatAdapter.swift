import Foundation
import UniformTypeIdentifiers

/// One LinkedIn conversation: pages its history, follows the account's realtime stream (`LinkedInLiveFeed`) for
/// new and changed messages, reactions, typing, seen receipts and read state, sends text with mentions, replies,
/// photos, videos, files and voice messages, reacts, edits and unsends the user's messages, shows typing both ways,
/// mutes and archives the conversation on LinkedIn, and marks it read. LinkedIn keeps read state per conversation,
/// so it is marked read only once the newest message from someone else has been seen.
@MainActor
public final class LinkedInChatAdapter: ChatAdapter, ChatReactionSending, ChatEditing, ChatDeleting, ChatTyping, ChatReferenceResolving, ChatLiveUpdating, ChatReadReceipts, ChatMentioning, ChatVoiceSending, ChatAudioPreviewing, ChatMuting, ChatArchiving {
    public let network = ChatNetwork.linkedin
    public let canReply = true
    public let acceptsAttachments = true
    public var onChange: (() -> Void)?
    public var onConnectionLost: ((Error?) -> Void)?
    public var onError: ((Error) -> Void)?
    public var onCatchUp: (() -> Void)?
    public let acceptsReactions = true
    public private(set) var info: ChatInfo
    public var history: ChatHistory?
    public private(set) var referencedMessages: [String: ChatMessage] = [:]
    public let unavailableReferences: Set<String> = []

    private let client: LinkedInClient
    /// Names the account in media URLs (`LinkedInMediaURL`), whose files need its session.
    private let accountId: String
    private let conversationUrn: String
    /// The messages last rendered: the stretch the chat shows.
    private var loaded: [String: LinkedInMessage] = [:]
    /// Host identity urn → person.
    private var members: [String: ChatUser] = [:]
    private var viewerUrn: String?
    /// Where the viewer has read up to, locally ahead of LinkedIn while a mark is pending.
    private var readAt: Date?
    /// Whether the conversation itself (members, read position) came from LinkedIn this visit.
    private var hasLoadedConversation = false
    private var lastTypingSent: Date?
    private let liveFeed: LinkedInLiveFeed?
    private var observation: UUID?
    /// Host identity urn → name and when their typing indication ends.
    private var typing: [String: (name: String, until: Date)] = [:]
    private var typingExpiry: Task<Void, Never>?
    /// Host identity urn → when that participant last saw the conversation, from seen receipts.
    private var seenAt: [String: Date] = [:]

    public init(client: LinkedInClient, accountId: String, conversationUrn: String, title: String, liveFeed: LinkedInLiveFeed? = nil) {
        self.client = client
        self.accountId = accountId
        self.conversationUrn = conversationUrn
        self.liveFeed = liveFeed
        info = ChatInfo(title: title, subtitle: "", showsSenderNames: false, titleIsMemberNames: true)
    }

    /// The stream pushes changes; a slow poll covers anything it misses. Without it, a quicker one.
    public var pollInterval: Duration? {
        liveFeed == nil ? .seconds(10) : .seconds(60)
    }

    public var key: String {
        "linkedin:\(conversationUrn)"
    }

    // MARK: State

    private struct State: Codable {
        let members: [String: ChatUser]
        let viewerUrn: String?
        let readAt: Date?
        let title: String
        let subtitle: String
        let showsSenderNames: Bool
        let titleIsMemberNames: Bool
        let avatarUserId: String?
        let avatarURL: URL?
        let seenAt: [String: Date]?
    }

    public func restore(state data: Data) {
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return }
        members = state.members
        viewerUrn = state.viewerUrn
        readAt = state.readAt
        info = ChatInfo(title: state.title, subtitle: state.subtitle, showsSenderNames: state.showsSenderNames, titleIsMemberNames: state.titleIsMemberNames)
        info.avatarUserId = state.avatarUserId
        info.avatarURL = state.avatarURL
        seenAt = state.seenAt ?? [:]
    }

    public func state() -> Data? {
        try? JSONEncoder().encode(State(
            members: members, viewerUrn: viewerUrn, readAt: readAt,
            title: info.title, subtitle: info.subtitle, showsSenderNames: info.showsSenderNames,
            titleIsMemberNames: info.titleIsMemberNames, avatarUserId: info.avatarUserId, avatarURL: info.avatarURL,
            seenAt: seenAt,
        ))
    }

    // MARK: Loading

    nonisolated static func record(_ message: LinkedInMessage) throws -> ChatRecord {
        try ChatRecord(id: message.entityUrn, sortKey: message.deliveredAtMs, encoding: message)
    }

    /// The newest page is LinkedIn's sync page, whatever size it picks; earlier ones go back from a delivery time.
    /// The first newest page of a visit also reads the conversation, for its members and read position. Every newest
    /// page reads the seen receipts too, which don't fail the page.
    public func fetch(_ request: ChatPageRequest) async throws -> ChatPage {
        switch request {
        case .newest:
            let page: [LinkedInMessage]
            async let loadingReceipts = try? client.seenReceipts(conversationUrn: conversationUrn)
            if !hasLoadedConversation {
                let viewerUrn = try await client.me().profileUrn
                async let loadingConversation = client.conversation(urn: conversationUrn)
                page = try await client.messages(conversationUrn: conversationUrn)
                try await apply(conversation: loadingConversation, viewerUrn: viewerUrn)
                hasLoadedConversation = true
            } else {
                page = try await client.messages(conversationUrn: conversationUrn)
            }
            for receipt in await loadingReceipts ?? [] {
                applySeen(receipt)
            }
            rememberActors(page)
            return try ChatPage(records: page.map(Self.record), earlier: page.map(\.deliveredAtMs).min().map { ChatCursor(String($0)) })
        case let .before(cursor):
            guard let ms = Int64(cursor.value) else { throw SourceError.serviceError("Bad cursor.") }
            let page = try await client.messages(conversationUrn: conversationUrn, before: Date(timeIntervalSince1970: Double(ms) / 1000))
            rememberActors(page.messages)
            return try ChatPage(
                records: page.messages.map(Self.record),
                earlier: page.hasMore ? page.messages.map(\.deliveredAtMs).min().map { ChatCursor(String($0)) } : nil,
            )
        case .after, .around:
            throw SourceError.serviceError("LinkedIn chats have no windows.")
        }
    }

    public func cursor(before record: ChatRecord) -> ChatCursor? {
        ChatCursor(String(record.sortKey))
    }

    private func rememberActors(_ messages: [LinkedInMessage]) {
        for actor in messages.compactMap(\.actor) {
            remember(actor)
        }
    }

    private func refreshNewest() async throws {
        try await history?.apply(newest: fetch(.newest))
    }

    private func stored(_ id: String) -> LinkedInMessage? {
        loaded[id] ?? (try? history?.record(id: id)).flatMap(\.self).flatMap { try? $0.decode(LinkedInMessage.self) }
    }

    private func apply(conversation: LinkedInConversation, viewerUrn: String) {
        self.viewerUrn = viewerUrn
        for participant in conversation.conversationParticipants {
            remember(participant)
        }
        let others = conversation.others(viewerUrn: viewerUrn)
        let isGroup = conversation.isGroup(viewerUrn: viewerUrn)
        info.title = conversation.displayTitle(viewerUrn: viewerUrn)
        info.titleIsMemberNames = conversation.title?.isEmpty != false
        info.showsSenderNames = isGroup
        info.subtitle = isGroup ? "\(conversation.conversationParticipants.count) members" : ""
        info.avatarUserId = isGroup ? nil : others.first?.hostIdentityUrn
        info.avatarURL = isGroup ? nil : others.first?.avatarURL
        // `lastReadAt` can trail the newest message by a moment even when the chat reads as read.
        let position = conversation.unreadCount == 0 ? max(conversation.lastReadDate ?? .distantPast, conversation.lastActivityDate ?? .distantPast) : conversation.lastReadDate
        if let position, position > (readAt ?? .distantPast) {
            readAt = position
        }
    }

    /// One file per message, as the web composer sends them: photos, videos and other files are uploaded first.
    public func send(_ message: ChatOutgoing) async throws -> String? {
        let replyTo = message.replyToId.flatMap(stored)
        let (text, mentions) = Self.resolvingMentions(in: message.text, names: mentionNames)
        var media: LinkedInOutgoingMedia?
        if let attachment = message.attachment {
            let type = UTType(mimeType: attachment.mimeType)
            let kind: LinkedInClient.UploadKind = if attachment.isImage || type?.conforms(to: .image) == true {
                .photo
            } else if type?.conforms(to: .movie) == true {
                .video
            } else {
                .file
            }
            let assetUrn = try await client.upload(attachment.data, filename: attachment.filename, mimeType: attachment.mimeType, kind: kind)
            media = .file(assetUrn: assetUrn, byteSize: attachment.data.count, mediaType: attachment.mimeType, name: attachment.filename)
        }
        let sent = try await client.send(conversationUrn: conversationUrn, text: text, mentions: mentions, attachment: media, replyTo: replyTo)
        try await refreshNewest()
        return sent.entityUrn
    }

    // MARK: Voice messages

    /// AAC in an M4A file, uploaded as a voice message (`VOICE_MESSAGE`) and sent as `audio`, as LinkedIn's apps
    /// send them; the web client plays them but can't record one. LinkedIn works out the length from the file.
    public func send(voice: ChatVoiceNote, replyToId: String?) async throws -> String? {
        let file = try await ChatVoiceFile.attachment(for: voice)
        let assetUrn = try await client.upload(file.data, filename: file.filename, mimeType: file.mimeType, kind: .voice)
        let replyTo = replyToId.flatMap(stored)
        let sent = try await client.send(
            conversationUrn: conversationUrn, text: "",
            attachment: .voice(assetUrn: assetUrn, durationMs: Int64((voice.duration * 1000).rounded())), replyTo: replyTo,
        )
        try await refreshNewest()
        return sent.entityUrn
    }

    /// `previewId` is the voice message's media URL (`LinkedInMediaURL`); LinkedIn serves it as MPEG-4 audio.
    public func audioPreviewURL(for previewId: String) async -> URL? {
        guard let url = URL(string: previewId) else { return nil }
        return try? await ChatMediaFiles.shared.file(for: url, filename: "voice.m4a")
    }

    // MARK: Seen receipts

    private func applySeen(_ receipt: LinkedInSeenReceipt) {
        let participant = receipt.seenByParticipant.hostIdentityUrn
        guard participant != viewerUrn, receipt.seenDate > (seenAt[participant] ?? .distantPast) else { return }
        seenAt[participant] = receipt.seenDate
    }

    /// Seen once anyone else has seen the conversation since the message was sent. LinkedIn sends no receipts while
    /// the user has them turned off, so messages then stay sent.
    public func receipt(for message: ChatMessage) -> ChatReceipt? {
        guard message.isOwn, let sent = message.timestamp else { return nil }
        return seenAt.values.contains { $0 >= sent } ? .seen : .sent
    }

    // MARK: Muting and archiving

    public func setMuted(_ muted: Bool) async throws {
        try await client.setMuted(conversationUrn: conversationUrn, muted: muted)
    }

    public func setArchived(_ archived: Bool) async throws {
        try await client.setArchived(conversationUrn: conversationUrn, archived: archived)
    }

    // MARK: Mentions

    /// Mentions are marked by position (`ChatMessage.mentions`), not written as `@user_id`.
    public var mentionPattern: NSRegularExpression? {
        nil
    }

    /// Everyone else in the conversation, by host identity urn.
    public var mentionNames: [String: String] {
        members.filter { $0.key != viewerUrn }.mapValues(\.name)
    }

    /// In group chats, the other members whose name, or a word of it, starts with the query. Each is inserted as
    /// `@<host identity urn>`, which sending turns into their name and a mention.
    public func mentionSuggestions(for query: String) -> [ChatUser] {
        guard info.showsSenderNames else { return [] }
        let query = query.lowercased()
        return members.values
            .filter { $0.id != viewerUrn }
            .filter { member in
                let name = member.name.lowercased()
                return query.isEmpty || name.hasPrefix(query) || name.split(separator: " ").contains { $0.hasPrefix(query) }
            }
            .sorted { $0.name < $1.name }
            .prefix(5)
            .map(\.self)
    }

    /// The text with each `@<host identity urn>` the composer put in replaced by the person's name, and the mentions
    /// that go with it. Urns of people not in `names` stay as typed.
    nonisolated static func resolvingMentions(in text: String, names: [String: String]) -> (text: String, mentions: [LinkedInMention]) {
        let source = text as NSString
        let output = NSMutableString()
        var mentions: [LinkedInMention] = []
        var cursor = 0
        for match in urnMentionPattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let urn = source.substring(with: match.range(at: 1))
            guard let name = names[urn] else { continue }
            output.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            mentions.append(LinkedInMention(start: output.length, length: (name as NSString).length, urn: urn))
            output.append(name)
            cursor = NSMaxRange(match.range)
        }
        output.append(source.substring(from: cursor))
        return (output as String, mentions)
    }

    private nonisolated static let urnMentionPattern = try! NSRegularExpression(pattern: #"(?<![\w@])@(urn:li:fsd_profile:[A-Za-z0-9_-]+)"#)

    /// The text with each mention written back as `@<host identity urn>`, as the composer writes one, so an edit keeps
    /// them.
    nonisolated static func writingMentions(of body: LinkedInText) -> String {
        let text = NSMutableString(string: body.text)
        for mention in (body.mentions ?? []).sorted(by: { $0.start > $1.start }) where NSMaxRange(mention.range) <= text.length {
            text.replaceCharacters(in: mention.range, with: "@\(mention.urn)")
        }
        return text as String
    }

    // MARK: Read position

    public func isAfterReadPosition(_ message: ChatMessage) -> Bool {
        (message.timestamp ?? .distantPast) > (readAt ?? .distantPast)
    }

    public func markRead(upTo message: ChatMessage) -> (@MainActor () async throws -> Void)? {
        guard let shown = message.timestamp, shown > (readAt ?? .distantPast) else { return nil }
        let fromOthers = loaded.values.filter { $0.sender.hostIdentityUrn != viewerUrn && !$0.isRecalled }
        guard fromOthers.contains(where: { $0.deliveredAt > (readAt ?? .distantPast) && $0.deliveredAt <= shown }) else { return nil }
        // Read state is the whole conversation's: only mark it once nothing newer from the others is left.
        guard !fromOthers.contains(where: { $0.deliveredAt > shown }) else { return nil }
        return { [weak self, client, conversationUrn] in
            try await client.setRead(conversationUrn: conversationUrn)
            guard let self, shown > (readAt ?? .distantPast) else { return }
            readAt = shown
        }
    }

    // MARK: Editing and unsending

    public func editableText(of message: ChatMessage) -> String? {
        guard let original = loaded[message.id], original.sender.hostIdentityUrn == viewerUrn, !original.isRecalled else { return nil }
        return original.body.map(Self.writingMentions(of:))
    }

    public func edit(_ messageId: String, text: String) async throws {
        var names = mentionNames
        // People the message mentions keep the names it showed, even if they've left.
        if let body = loaded[messageId]?.body {
            let original = body.text as NSString
            for mention in body.mentions ?? [] where NSMaxRange(mention.range) <= original.length {
                names[mention.urn] = names[mention.urn] ?? original.substring(with: mention.range)
            }
        }
        let (resolved, mentions) = Self.resolvingMentions(in: text, names: names)
        try await client.edit(messageUrn: messageId, text: resolved, mentions: mentions)
        try await refreshNewest()
    }

    public func canDelete(_ message: ChatMessage) -> Bool {
        guard let original = loaded[message.id] else { return false }
        return original.sender.hostIdentityUrn == viewerUrn && !original.isRecalled
    }

    /// Unsends: LinkedIn keeps the message in the history, shown as deleted.
    public func delete(_ messageId: String) async throws {
        try await client.recall(messageUrn: messageId)
        try await refreshNewest()
    }

    // MARK: Live

    public func startFollowing() async {
        guard observation == nil, let connection = liveFeed?.connection else { return }
        observation = connection.observe { [weak self] update in
            guard let self else { return }
            switch update {
            case let .event(event): handle(event)
            case .catchUp: onCatchUp?()
            }
        }
    }

    public func stopFollowing() {
        observation.map { liveFeed?.connection.removeObserver($0) }
        observation = nil
        typingExpiry?.cancel()
        typing = [:]
    }

    func handle(_ event: LinkedInLiveEvent) {
        switch event {
        case let .message(conversation, message) where conversation == conversationUrn:
            typing[message.sender.hostIdentityUrn] = nil
            rememberActors([message])
            do {
                try history?.write([Self.record(message)])
            } catch {
                onError?(error)
            }
        case let .reaction(messageUrn, summary) where stored(messageUrn) != nil:
            var summaries = stored(messageUrn)?.reactionSummaries ?? []
            summaries.removeAll { $0.emoji == summary.emoji }
            if summary.count > 0 {
                summaries.append(summary)
            }
            setReactions(summaries, on: messageUrn)
        case let .conversation(conversation) where conversation.entityUrn == conversationUrn:
            // Read elsewhere, renamed, or members changed.
            if let viewerUrn {
                apply(conversation: conversation, viewerUrn: viewerUrn)
                onChange?()
            }
        case let .typing(conversation, participant) where conversation == conversationUrn && participant.hostIdentityUrn != viewerUrn:
            typing[participant.hostIdentityUrn] = (participant.name, Date().addingTimeInterval(5))
            scheduleTypingExpiry()
            onChange?()
        case let .seen(receipt) where stored(receipt.message.entityUrn) != nil:
            applySeen(receipt)
            onChange?()
        default:
            break
        }
    }

    // MARK: Typing

    public var typingNames: [String] {
        typing.values.filter { $0.until > Date() }.sorted { $0.until < $1.until }.map(\.name)
    }

    private func scheduleTypingExpiry() {
        typingExpiry?.cancel()
        guard let next = typing.values.map(\.until).min() else { return }
        typingExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 0.05))
            guard let self, !Task.isCancelled else { return }
            typing = typing.filter { $0.value.until > Date() }
            scheduleTypingExpiry()
            onChange?()
        }
    }

    /// The web client sends `typing` at most every few seconds while the draft changes.
    public func draftDidChange(_ draft: String) {
        guard !draft.isEmpty, Date().timeIntervalSince(lastTypingSent ?? .distantPast) > 5 else { return }
        lastTypingSent = Date()
        Task { [client, conversationUrn] in try? await client.sendTyping(conversationUrn: conversationUrn) }
    }

    // MARK: Reactions

    public func yourEmojis(on messageId: String) -> [String] {
        (loaded[messageId]?.reactionSummaries ?? []).filter(\.viewerReacted).map(\.emoji)
    }

    /// Adds or removes one emoji. Shown right away and put back if LinkedIn refuses it.
    public func toggleReaction(_ emoji: String, on messageId: String) async throws {
        guard let message = loaded[messageId] else { return }
        let previous = message.reactionSummaries
        let remove = yourEmojis(on: messageId).contains(emoji)
        var updated = previous
        if let index = updated.firstIndex(where: { $0.emoji == emoji }) {
            let summary = updated[index]
            let count = summary.count + (remove ? -1 : 1)
            if count > 0 {
                updated[index] = LinkedInMessage.ReactionSummary(emoji: emoji, count: count, viewerReacted: !remove)
            } else {
                updated.remove(at: index)
            }
        } else if !remove {
            updated.append(LinkedInMessage.ReactionSummary(emoji: emoji, count: 1, viewerReacted: true))
        }
        setReactions(updated, on: messageId)
        do {
            try await client.setReaction(messageUrn: messageId, emoji: emoji, remove: remove)
        } catch {
            setReactions(previous, on: messageId)
            throw error
        }
    }

    private func setReactions(_ summaries: [LinkedInMessage.ReactionSummary], on messageId: String) {
        try? history?.update(id: messageId) { record in
            var message = try record.decode(LinkedInMessage.self)
            message.reactionSummaries = summaries
            return try Self.record(message)
        }
    }

    /// LinkedIn's counts don't say who reacted, apart from the viewer.
    public func reactors(of emoji: String, on messageId: String) -> [ChatReactor] {
        guard let viewerUrn, yourEmojis(on: messageId).contains(emoji) else { return [] }
        return [ChatReactor(user: person(viewerUrn), date: nil, isYou: true)]
    }

    // MARK: Display

    private var sortedMessages: [LinkedInMessage] {
        loaded.values.sorted { ($0.deliveredAtMs, $0.entityUrn) < ($1.deliveredAtMs, $1.entityUrn) }
    }

    private func remember(_ participant: LinkedInParticipant) {
        let isViewer = participant.hostIdentityUrn == viewerUrn
        members[participant.hostIdentityUrn] = ChatUser(id: participant.hostIdentityUrn, name: isViewer ? "You" : participant.name, avatarURL: participant.avatarURL)
    }

    private func person(_ urn: String) -> ChatUser {
        members[urn] ?? ChatUser(id: urn, name: "LinkedIn Member", avatarURL: nil)
    }

    public func render(_ records: [ChatRecord]) -> ChatRendering {
        loaded = Dictionary(records.compactMap { try? $0.decode(LinkedInMessage.self) }.map { ($0.entityUrn, $0) }, uniquingKeysWith: { _, latest in latest })
        let sorted = sortedMessages
        var totals: [String: [ChatReaction]] = [:]
        var referenced: [String: ChatMessage] = [:]
        for message in sorted {
            if !message.reactionSummaries.isEmpty {
                totals[message.entityUrn] = message.reactionSummaries
                    .map { ChatReaction(emoji: $0.emoji, count: $0.count, includesYou: $0.viewerReacted) }
                    .sorted { ($0.count, $0.emoji) > ($1.count, $1.emoji) }
            }
            // A reply carries its quoted message, which may be older than what's loaded.
            for content in message.renderContent {
                guard let replied = content.repliedMessageContent, let id = replied.originalMessage?.entityUrn, loaded[id] == nil else { continue }
                let sender = replied.originalSender
                referenced[id] = ChatMessage(
                    id: id,
                    sender: sender.map { ChatUser(id: $0.hostIdentityUrn, name: $0.hostIdentityUrn == viewerUrn ? "You" : $0.name, avatarURL: $0.avatarURL) } ?? person(""),
                    timestamp: replied.originalSendAt.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                    text: replied.messageBody?.text,
                    isOwn: sender?.hostIdentityUrn == viewerUrn,
                )
            }
        }
        referencedMessages = referenced
        return ChatRendering(messages: sorted.map(chatMessage), reactions: totals)
    }

    func chatMessage(_ message: LinkedInMessage) -> ChatMessage {
        let isOwn = message.sender.hostIdentityUrn == viewerUrn
        let sender = person(message.sender.hostIdentityUrn)
        if message.isRecalled {
            return ChatMessage(id: message.entityUrn, sender: sender, timestamp: message.deliveredAt, text: nil, isDeleted: true, isOwn: isOwn)
        }
        var embeds: [ChatEmbed] = []
        var replyToId: String?
        var forwardedFrom: ChatForwardOrigin?
        var forwardedText: String?
        for content in message.renderContent {
            if let replied = content.repliedMessageContent {
                replyToId = replied.originalMessage?.entityUrn
            } else if let embed = Self.embed(content, accountId: accountId) {
                embeds.append(embed)
            }
            if let forwarded = content.forwardedMessageContent {
                forwardedFrom = ChatForwardOrigin(name: forwarded.originalSender?.name)
                forwardedText = forwarded.forwardedBody?.text
            }
        }
        var text = message.text ?? forwardedText
        var mentions = message.text == nil ? [] : (message.body?.mentions ?? []).map { ChatMessageMention(range: $0.range, userId: $0.urn) }
        if let subject = message.subject, !subject.isEmpty {
            text = [subject, text].compactMap(\.self).joined(separator: "\n\n")
            let shift = (subject as NSString).length + 2
            mentions = mentions.map { ChatMessageMention(range: NSRange(location: $0.range.location + shift, length: $0.range.length), userId: $0.userId) }
        }
        if text == nil, embeds.isEmpty {
            text = message.renderContentFallbackText
        }
        return ChatMessage(
            id: message.entityUrn,
            sender: sender,
            timestamp: message.deliveredAt,
            text: text,
            embeds: embeds,
            replyToId: replyToId,
            isOwn: isOwn,
            mentions: mentions,
            isEdited: message.isEdited,
            forwardedFrom: forwardedFrom,
        )
    }

    /// Media on `www.linkedin.com/dms/…` loads through `LinkedInMediaURL`, with the account's session.
    static func embed(_ content: LinkedInRenderContent, accountId: String) -> ChatEmbed? {
        let media = { (url: URL) in LinkedInMediaURL.make(url, accountId: accountId) }
        if let image = content.vectorImage, let url = image.url(width: 1280) {
            return .image(url: media(url), aspectRatio: image.aspectRatio, alt: nil, link: nil, opensViewer: true)
        }
        if let gif = content.externalMedia, let url = gif.media?.url {
            let size = aspectRatio(width: gif.media?.originalWidth, height: gif.media?.originalHeight)
            if url.pathExtension.lowercased() == "mp4" {
                return .video(url: url, posterURL: gif.previewMedia?.url, aspectRatio: size, duration: nil, isGIF: true)
            }
            return .image(url: url, aspectRatio: size, alt: gif.title, link: nil, opensViewer: true)
        }
        if let video = content.video {
            let stream = video.progressiveStreams?.max { ($0.width ?? 0) < ($1.width ?? 0) }
            guard let url = stream?.streamingLocations?.first?.url else { return nil }
            let ratio = aspectRatio(width: stream?.width, height: stream?.height)
            return .video(url: media(url), posterURL: video.thumbnail?.url(width: 640).map(media), aspectRatio: ratio, duration: video.duration.map { duration(milliseconds: $0) }, isGIF: false)
        }
        if let file = content.file, let url = file.url {
            let size = file.byteSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return .file(url: media(url), filename: file.name ?? "File", subtitle: size, thumbnailURL: nil)
        }
        if let audio = content.audio, let url = audio.url {
            return .voice(previewId: media(url).absoluteString, duration: audio.duration.map { Double($0) / 1000 }, waveform: [])
        }
        if let host = content.hostUrnData, let urn = host.hostUrn {
            return .card(title: "Shared a post", subtitle: "LinkedIn", systemImage: "text.bubble", imageURL: nil, link: postURL(urn: urn))
        }
        return nil
    }

    /// `urn:li:activity:…` and similar update urns open as `/feed/update/<urn>/`.
    static func postURL(urn: String) -> URL? {
        URL(string: "https://www.linkedin.com/feed/update/\(urn)/")
    }

    static func aspectRatio(width: Int?, height: Int?) -> Double? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return Double(width) / Double(height)
    }

    static func duration(milliseconds: Int64) -> String {
        let seconds = Int((Double(milliseconds) / 1000).rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

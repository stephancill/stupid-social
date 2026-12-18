import Foundation

/// One Bluesky chat, one-to-one or a group: pages its history, is polled for new messages (the chat service's
/// event log isn't used), sends text with link and mention facets and replies, shares posts again, reacts, and
/// moves the read position as messages are read. Bluesky chats have no attachments.
@MainActor
public final class BlueskyChatAdapter: ChatAdapter, ChatReactionSending, ChatMuting, ChatProfileLinking, ChatReferenceResolving, ChatReadOnlyAccess, ChatMembersListing, ChatForwarding {
    public let network = ChatNetwork.bluesky
    public let canReply = true
    public let acceptsAttachments = false
    public let pollInterval: Duration? = .seconds(10)
    public var onChange: (() -> Void)?
    public let acceptsReactions = true
    public private(set) var info: ChatInfo
    public var history: ChatHistory?

    private let client: BlueskyClient
    private let convoId: String
    /// The messages last rendered: the stretch the chat shows.
    private var loaded: [String: BlueskyChatMessage] = [:]
    /// DID → member.
    private var members: [String: ChatUser] = [:]
    private var viewerDid: String?
    public private(set) var profileActor: NotificationActor?
    /// Quoted messages older than the loaded ones, from the replies that carry them.
    public private(set) var referencedMessages: [String: ChatMessage] = [:]
    /// Replies to messages from before the viewer joined the group, which Bluesky doesn't show.
    public private(set) var unavailableReferences: Set<String> = []
    /// A group its owner locked: nobody can send.
    public private(set) var isReadOnly = false
    /// Where the viewer has read up to, locally ahead of Bluesky while a mark is pending.
    private var readAt: Date?
    /// Whether the chat itself (members, read position) came from Bluesky this visit.
    private var hasLoadedConvo = false

    public init(client: BlueskyClient, convoId: String, title: String) {
        self.client = client
        self.convoId = convoId
        info = ChatInfo(title: title, subtitle: "", showsSenderNames: false, titleIsMemberNames: true)
    }

    public var key: String {
        "bluesky:\(convoId)"
    }

    // MARK: State

    private struct State: Codable {
        let members: [String: ChatUser]
        let viewerDid: String?
        let readAt: Date?
        let title: String
        let subtitle: String
        let showsSenderNames: Bool
        let profileActor: NotificationActor?
        let isReadOnly: Bool?
    }

    public func restore(state data: Data) {
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return }
        members = state.members
        viewerDid = state.viewerDid
        readAt = state.readAt
        profileActor = state.profileActor
        isReadOnly = state.isReadOnly ?? false
        info = ChatInfo(title: state.title, subtitle: state.subtitle, showsSenderNames: state.showsSenderNames, titleIsMemberNames: true)
    }

    public func state() -> Data? {
        try? JSONEncoder().encode(State(
            members: members, viewerDid: viewerDid, readAt: readAt,
            title: info.title, subtitle: info.subtitle, showsSenderNames: info.showsSenderNames,
            profileActor: profileActor, isReadOnly: isReadOnly,
        ))
    }

    // MARK: Loading

    nonisolated static func record(_ message: BlueskyChatMessage) throws -> ChatRecord {
        try ChatRecord(id: message.id, sortKey: Int64(message.sentAt.timeIntervalSince1970 * 1000), encoding: message)
    }

    /// The first newest page of a visit also reads the chat itself, for its members and unread count; polls only
    /// fetch messages.
    public func fetch(_ request: ChatPageRequest) async throws -> ChatPage {
        let page: BlueskyMessagesPage
        switch request {
        case .newest:
            if !hasLoadedConvo {
                let viewerDid = try await client.viewerDid()
                async let loadingConvo = client.convo(id: convoId)
                page = try await client.messages(convoId: convoId)
                let convo = try await loadingConvo
                apply(convo: convo, viewerDid: viewerDid)
                if let position = convo.readPosition(messages: page.messages.elements, viewerDid: viewerDid), position > (readAt ?? .distantPast) {
                    readAt = position
                }
                hasLoadedConvo = true
            } else {
                page = try await client.messages(convoId: convoId)
            }
        case let .before(cursor):
            page = try await client.messages(convoId: convoId, cursor: cursor.value)
        case .after, .around:
            throw SourceError.serviceError("Bluesky chats have no windows.")
        }
        for profile in page.relatedProfiles ?? [] {
            members[profile.did] = member(profile)
        }
        return try ChatPage(records: page.messages.elements.map(Self.record), earlier: page.cursor.map(ChatCursor.init))
    }

    private func apply(convo: BlueskyConvo, viewerDid: String) {
        self.viewerDid = viewerDid
        for profile in convo.members {
            members[profile.did] = member(profile)
        }
        isReadOnly = convo.isLocked
        let others = convo.others(viewerDid: viewerDid)
        info.title = convo.title(viewerDid: viewerDid)
        info.showsSenderNames = convo.isGroup(viewerDid: viewerDid)
        profileActor = info.showsSenderNames ? nil : others.first.map {
            NotificationActor(id: $0.did, network: .bluesky, username: $0.handle, displayName: $0.displayName, avatarURL: $0.avatar)
        }
        info.subtitle = info.showsSenderNames ? "\(convo.kind?.memberCount ?? convo.members.count) members" : others.first?.handle.map { "@\($0)" } ?? ""
    }

    private func member(_ profile: BlueskyChatMember) -> ChatUser {
        ChatUser(id: profile.did, name: profile.did == viewerDid ? "You" : profile.name, avatarURL: profile.avatar)
    }

    public func send(_ message: ChatOutgoing) async throws -> String? {
        let facets = await client.facets(for: message.text)
        let sent = try await client.sendMessage(convoId: convoId, text: message.text, facets: facets, replyTo: message.replyToId)
        try history?.write([Self.record(sent)])
        return sent.id
    }

    // MARK: Read position

    public func isAfterReadPosition(_ message: ChatMessage) -> Bool {
        (message.timestamp ?? .distantPast) > (readAt ?? .distantPast)
    }

    public func markRead(upTo message: ChatMessage) -> (@MainActor () async throws -> Void)? {
        guard let shown = message.timestamp, shown > (readAt ?? .distantPast),
              loaded.values.contains(where: { $0.isFromOthers(viewerDid: viewerDid) && $0.sentAt > (readAt ?? .distantPast) && $0.sentAt <= shown })
        else { return nil }
        return { [weak self, client, convoId, messageId = message.id] in
            try await client.markConvoRead(convoId: convoId, messageId: messageId)
            guard let self, shown > (readAt ?? .distantPast) else { return }
            readAt = shown
        }
    }

    // MARK: Display

    private var sortedMessages: [BlueskyChatMessage] {
        loaded.values.sorted { ($0.sentAt, $0.id) < ($1.sentAt, $1.id) }
    }

    public func render(_ records: [ChatRecord]) -> ChatRendering {
        loaded = Dictionary(records.compactMap { try? $0.decode(BlueskyChatMessage.self) }.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let sorted = sortedMessages
        var totals: [String: [ChatReaction]] = [:]
        for message in sorted {
            guard let reactions = message.reactions, !reactions.isEmpty else { continue }
            totals[message.id] = Dictionary(grouping: reactions, by: \.value)
                .map { emoji, reactions in
                    ChatReaction(emoji: emoji, count: reactions.count, includesYou: reactions.contains { $0.sender.did == viewerDid })
                }
                .sorted { ($0.count, $0.emoji) > ($1.count, $1.emoji) }
        }
        var referenced: [String: ChatMessage] = [:]
        var unavailable: Set<String> = []
        for message in sorted {
            guard let reply = message.replyTo else { continue }
            guard let id = reply.id else {
                unavailable.insert(Self.unavailableReplyId(message.id))
                continue
            }
            guard loaded[id] == nil, let sender = reply.sender else { continue }
            referenced[id] = ChatMessage(
                id: id,
                sender: person(did: sender.did),
                timestamp: reply.sentAt,
                text: reply.isDeleted ? nil : reply.text.flatMap { $0.isEmpty ? nil : $0 },
                embeds: reply.embed?.record.map { [postEmbed($0)] } ?? [],
                isDeleted: reply.isDeleted,
                isOwn: sender.did == viewerDid,
            )
        }
        referencedMessages = referenced
        unavailableReferences = unavailable
        return ChatRendering(messages: sorted.map(chatMessage), reactions: totals)
    }

    /// What a reply to a message from before the viewer joined quotes: Bluesky leaves out that message and its id.
    private static func unavailableReplyId(_ messageId: String) -> String {
        "before-joining:\(messageId)"
    }

    // MARK: Reactions

    public func yourEmojis(on messageId: String) -> [String] {
        (loaded[messageId]?.reactions ?? []).filter { $0.sender.did == viewerDid }.map(\.value)
    }

    /// Bluesky allows several reactions per person, so this adds or removes just the one emoji. Shown right away,
    /// then replaced by Bluesky's answer, or put back if it fails.
    public func toggleReaction(_ emoji: String, on messageId: String) async throws {
        guard let viewerDid, let message = loaded[messageId] else { return }
        let previous = message.reactions
        let remove = yourEmojis(on: messageId).contains(emoji)
        let mine = BlueskyChatMessage.Reaction(value: emoji, sender: .init(did: viewerDid), createdAt: Date())
        setReactions(remove ? (previous ?? []).filter { !($0.sender.did == viewerDid && $0.value == emoji) } : (previous ?? []) + [mine], on: messageId)
        do {
            let updated = try await client.setReaction(convoId: convoId, messageId: messageId, emoji: emoji, remove: remove)
            setReactions(updated.reactions, on: messageId)
        } catch {
            setReactions(previous, on: messageId)
            throw error
        }
    }

    private func setReactions(_ reactions: [BlueskyChatMessage.Reaction]?, on messageId: String) {
        try? history?.update(id: messageId) { record in
            var message = try record.decode(BlueskyChatMessage.self)
            message.reactions = reactions
            return try Self.record(message)
        }
    }

    public func reactors(of emoji: String, on messageId: String) -> [ChatReactor] {
        (loaded[messageId]?.reactions ?? [])
            .filter { $0.value == emoji }
            .map { ChatReactor(user: person(did: $0.sender.did), date: $0.createdAt, isYou: $0.sender.did == viewerDid) }
    }

    private func person(did: String) -> ChatUser {
        members[did] ?? ChatUser(id: did, name: nil, avatarURL: nil)
    }

    private func chatMessage(_ message: BlueskyChatMessage) -> ChatMessage {
        guard let sender = message.sender, !message.isSystem else {
            let text = message.data?.text { [self] did in did == viewerDid ? "You" : person(did: did).name } ?? "The group changed"
            return ChatMessage(id: message.id, sender: ChatUser(id: "bluesky:system", name: "Bluesky", avatarURL: nil, isSystem: true), timestamp: message.sentAt, text: text, isOwn: false)
        }
        let isOwn = sender.did == viewerDid
        if message.isDeleted {
            return ChatMessage(id: message.id, sender: person(did: sender.did), timestamp: message.sentAt, text: nil, isDeleted: true, isOwn: isOwn)
        }
        var embeds: [ChatEmbed] = []
        if let record = message.embed?.record {
            embeds.append(postEmbed(record))
        }
        let text = message.text.flatMap { $0.isEmpty ? nil : $0 }
        return ChatMessage(
            id: message.id,
            sender: person(did: sender.did),
            timestamp: message.sentAt,
            text: text,
            embeds: embeds,
            replyToId: message.replyTo.map { $0.id ?? Self.unavailableReplyId(message.id) },
            isOwn: isOwn,
            mentions: text == nil ? [] : message.mentions.map { ChatMessageMention(range: $0.range, userId: $0.did) },
        )
    }

    /// A shared post as a card that opens it on bsky.app; one that's gone or blocked as a plain card.
    private func postEmbed(_ record: BlueskyChatMessage.Embed.Record) -> ChatEmbed {
        guard record.type == "app.bsky.embed.record#viewRecord" else {
            return .card(title: "Post unavailable", subtitle: nil, systemImage: "text.bubble", imageURL: nil, link: nil)
        }
        let text = record.value?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = record.author.flatMap { $0.displayName.flatMap { $0.isEmpty ? nil : $0 } ?? $0.handle }
        return .card(
            title: text.flatMap { $0.isEmpty ? nil : $0 } ?? author.map { "Post by \($0)" } ?? "Post",
            subtitle: text?.isEmpty == false ? author : nil,
            systemImage: "text.bubble",
            imageURL: record.author?.avatar,
            link: record.postURL,
        )
    }
}

// MARK: Forwarding

/// A shared post, with what was written beside it, shared again into another of the account's chats: Bluesky
/// doesn't mark forwarded messages, so only posts forward natively (keeping the post); other messages go as copies.
private struct BlueskyForward: Codable {
    let text: String
    let uri: String
    let cid: String
}

public extension BlueskyChatAdapter {
    func forwardReference(for message: ChatMessage) -> String? {
        guard let source = loaded[message.id], !source.isDeleted, let record = source.embed?.record,
              record.type == "app.bsky.embed.record#viewRecord", let uri = record.uri, let cid = record.cid,
              let data = try? JSONEncoder().encode(BlueskyForward(text: source.text ?? "", uri: uri, cid: cid))
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func forward(reference: String) async throws -> String? {
        let forward = try JSONDecoder().decode(BlueskyForward.self, from: Data(reference.utf8))
        let facets = await client.facets(for: forward.text)
        let sent = try await client.sendMessage(convoId: convoId, text: forward.text, facets: facets, post: (forward.uri, forward.cid))
        try history?.write([Self.record(sent)])
        return sent.id
    }
}

// MARK: Members

public extension BlueskyChatAdapter {
    /// A group's members, its owner tagged; `nil` for a one-to-one chat.
    func groupDetails() async -> (description: String?, members: [ChatMemberSummary])? {
        guard info.showsSenderNames, let profiles = try? await client.convoMembers(convoId: convoId) else { return nil }
        let members = profiles.map { profile in
            ChatMemberSummary(
                id: profile.did,
                name: profile.name,
                avatarURL: profile.avatar,
                tags: profile.kind?.role == "owner" ? ["owner"] : [],
                isYou: profile.did == viewerDid,
            )
        }
        return (nil, members)
    }
}

// MARK: Muting

public extension BlueskyChatAdapter {
    func setMuted(_ muted: Bool) async throws {
        try await client.setConvoMuted(convoId: convoId, muted: muted)
    }
}

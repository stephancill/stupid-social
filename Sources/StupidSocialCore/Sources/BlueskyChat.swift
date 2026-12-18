import Foundation

// Bluesky chat (DMs) through the `chat.bsky.convo.*` XRPC methods. They live on Bluesky's chat service, which the
// user's PDS forwards to when asked with the `atproto-proxy` header; the OAuth session needs the
// `transition:chat.bsky` scope, which sessions signed in before chat support lack.

struct BlueskyChatMember: Codable {
    /// `chat.bsky.actor.defs#groupConvoMember` and the other kinds: a group member's role.
    struct Kind: Codable {
        let type: String?
        /// `owner` or `standard`.
        let role: String?

        enum CodingKeys: String, CodingKey {
            case type = "$type"
            case role
        }
    }

    let did: String
    let handle: String?
    let displayName: String?
    let avatar: URL?
    let kind: Kind?

    /// Deleted accounts come back with the handle `missing.invalid` (observed 2026-10-29).
    var name: String {
        if handle == "missing.invalid" { return "Deleted Account" }
        return displayName.flatMap { $0.isEmpty ? nil : $0 } ?? handle ?? did
    }
}

/// A conversation (`chat.bsky.convo.defs#convoView`).
struct BlueskyConvo: Decodable {
    /// `#directConvo` or `#groupConvo`, with a group's name, size and lock.
    struct Kind: Decodable {
        let type: String?
        let name: String?
        let memberCount: Int?
        /// `unlocked`, `locked` or `locked-permanently`; nobody can send to a locked group.
        let lockStatus: String?

        enum CodingKeys: String, CodingKey {
            case type = "$type"
            case name, memberCount, lockStatus
        }
    }

    let id: String
    /// A one-to-one chat's two members; for a group only some of them (the first few, the viewer, the last sender),
    /// with the whole list from `getConvoMembers`.
    let members: [BlueskyChatMember]
    let lastMessage: BlueskyChatMessage?
    let muted: Bool?
    /// `accepted`, or `request` for message requests.
    let status: String?
    let unreadCount: Int
    let kind: Kind?

    func others(viewerDid: String) -> [BlueskyChatMember] {
        members.filter { $0.did != viewerDid }
    }

    func isGroup(viewerDid: String) -> Bool {
        kind?.type == "chat.bsky.convo.defs#groupConvo" || others(viewerDid: viewerDid).count > 1
    }

    /// A group's name, else the other members' names.
    func title(viewerDid: String) -> String {
        if let name = kind?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        let names = others(viewerDid: viewerDid).map(\.name)
        return names.isEmpty ? "Chat" : names.joined(separator: ", ")
    }

    /// Whether the viewer can't send, such as a group its owner locked.
    var isLocked: Bool {
        kind?.lockStatus.map { $0 != "unlocked" } ?? false
    }

    /// The oldest unread message's time, just before it, from `unreadCount` and a page of messages (newest first);
    /// the newest message's when nothing is unread.
    func readPosition(messages: [BlueskyChatMessage], viewerDid: String) -> Date? {
        guard unreadCount > 0 else { return messages.first?.sentAt }
        let fromOthers = messages.filter { $0.isFromOthers(viewerDid: viewerDid) }
        guard unreadCount <= fromOthers.count else { return nil }
        return fromOthers[unreadCount - 1].sentAt.addingTimeInterval(-0.001)
    }
}

/// A message (`#messageView`), a deleted one (`#deletedMessageView`), or a group's system message
/// (`#systemMessageView`: someone added, removed, joined or left, the group renamed or locked), which has no sender.
struct BlueskyChatMessage: Codable {
    struct Sender: Codable {
        let did: String
    }

    /// `app.bsky.richtext.facet`: a mention, link or tag over part of the text, by UTF-8 byte offsets.
    struct Facet: Codable {
        struct Index: Codable {
            let byteStart: Int
            let byteEnd: Int
        }

        struct Feature: Codable {
            let type: String?
            let did: String?
            let uri: String?

            enum CodingKeys: String, CodingKey {
                case type = "$type"
                case did, uri
            }
        }

        let index: Index
        let features: [Feature]
    }

    /// The message a reply answers (`#messageView`, `#deletedMessageView`, or `#messageBeforeUserJoinedGroupView`
    /// when it's from before the viewer joined the group, without an id).
    struct Reply: Codable {
        let type: String?
        let id: String?
        let text: String?
        let sender: Sender?
        let sentAt: Date?
        let embed: Embed?

        enum CodingKeys: String, CodingKey {
            case type = "$type"
            case id, text, sender, sentAt, embed
        }

        var isDeleted: Bool {
            type == "chat.bsky.convo.defs#deletedMessageView"
        }
    }

    /// A system message's event (`#systemMessageData…`): who it's about and who did it.
    struct SystemData: Codable {
        let type: String?
        let member: Sender?
        let addedBy: Sender?
        let removedBy: Sender?
        let approvedBy: Sender?
        let lockedBy: Sender?
        let unlockedBy: Sender?
        let oldName: String?
        let newName: String?

        enum CodingKeys: String, CodingKey {
            case type = "$type"
            case member, addedBy, removedBy, approvedBy, lockedBy, unlockedBy, oldName, newName
        }

        /// What happened, as a line in the chat; `name` gives a DID's name.
        func text(name: (String) -> String) -> String {
            let member = member.map { name($0.did) } ?? "Someone"
            switch type?.split(separator: "#").last {
            case "systemMessageDataAddMember":
                return addedBy.map { "\(name($0.did)) added \(member)" } ?? "\(member) was added"
            case "systemMessageDataRemoveMember":
                return removedBy.map { "\(name($0.did)) removed \(member)" } ?? "\(member) was removed"
            case "systemMessageDataMemberJoin":
                return "\(member) joined"
            case "systemMessageDataMemberLeave":
                return "\(member) left"
            case "systemMessageDataLockConvo":
                return lockedBy.map { "\(name($0.did)) locked the group" } ?? "The group was locked"
            case "systemMessageDataLockConvoPermanently":
                return lockedBy.map { "\(name($0.did)) locked the group for good" } ?? "The group was locked for good"
            case "systemMessageDataUnlockConvo":
                return unlockedBy.map { "\(name($0.did)) unlocked the group" } ?? "The group was unlocked"
            case "systemMessageDataEditGroup":
                return newName.map { "The group was renamed \"\($0)\"" } ?? "The group was changed"
            case "systemMessageDataCreateJoinLink":
                return "An invite link was made"
            case "systemMessageDataEditJoinLink":
                return "The invite link was changed"
            case "systemMessageDataEnableJoinLink":
                return "The invite link was turned on"
            case "systemMessageDataDisableJoinLink":
                return "The invite link was turned off"
            default:
                return "The group changed"
            }
        }
    }

    struct Reaction: Codable {
        let value: String
        let sender: Sender
        let createdAt: Date?
    }

    /// `app.bsky.embed.record#view`: a shared post.
    struct Embed: Codable {
        struct Record: Codable {
            struct Author: Codable {
                let did: String?
                let handle: String?
                let displayName: String?
                let avatar: URL?
            }

            struct Value: Codable {
                let text: String?
            }

            /// Such as `app.bsky.embed.record#viewRecord` or `#viewNotFound`.
            let type: String?
            let uri: String?
            /// Sharing the post again (`app.bsky.embed.record`) takes it with its URI.
            let cid: String?
            let author: Author?
            let value: Value?

            enum CodingKeys: String, CodingKey {
                case type = "$type"
                case uri, cid, author, value
            }

            /// `at://<did>/app.bsky.feed.post/<rkey>` as its bsky.app page.
            var postURL: URL? {
                guard let uri, uri.hasPrefix("at://") else { return nil }
                let parts = uri.dropFirst("at://".count).split(separator: "/")
                guard parts.count == 3, parts[1] == "app.bsky.feed.post" else { return nil }
                return URL(string: "https://bsky.app/profile/\(parts[0])/post/\(parts[2])")
            }
        }

        let record: Record?
    }

    let type: String?
    let id: String
    let text: String?
    /// `nil` for system messages.
    let sender: Sender?
    let sentAt: Date
    var reactions: [Reaction]?
    let embed: Embed?
    let facets: [Facet]?
    let replyTo: Reply?
    let data: SystemData?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case id, text, sender, sentAt, reactions, embed, facets, replyTo, data
    }

    var isDeleted: Bool {
        type == "chat.bsky.convo.defs#deletedMessageView"
    }

    var isSystem: Bool {
        type == "chat.bsky.convo.defs#systemMessageView"
    }

    /// Someone else's message, which counts toward the unread count.
    func isFromOthers(viewerDid: String?) -> Bool {
        guard let sender, !isDeleted, !isSystem else { return false }
        return sender.did != viewerDid
    }

    /// The mentions in the text as UTF-16 ranges, from the facets' UTF-8 byte offsets.
    var mentions: [(range: NSRange, did: String)] {
        guard let text, let facets else { return [] }
        let utf8 = Array(text.utf8)
        return facets.compactMap { facet in
            guard let did = facet.features.first(where: { $0.type == "app.bsky.richtext.facet#mention" })?.did,
                  facet.index.byteStart >= 0, facet.index.byteStart < facet.index.byteEnd, facet.index.byteEnd <= utf8.count,
                  let before = String(bytes: utf8[..<facet.index.byteStart], encoding: .utf8),
                  let mention = String(bytes: utf8[facet.index.byteStart ..< facet.index.byteEnd], encoding: .utf8)
            else { return nil }
            return (NSRange(location: before.utf16.count, length: mention.utf16.count), did)
        }
    }

    /// One line for the Chats list; `name` gives a DID's name for a system message.
    func preview(name: (String) -> String = { $0 }) -> String {
        if isDeleted { return "Message deleted" }
        if let data { return data.text(name: name) }
        let body = (text ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if !body.isEmpty { return body }
        return embed?.record == nil ? "Message" : "Shared a post"
    }
}

/// A list that skips entries it can't decode, such as union members newer than the app.
struct BlueskyLossyList<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                _ = try container.decode(BlueskySkipped.self)
            }
        }
        self.elements = elements
    }
}

private struct BlueskySkipped: Decodable {}

struct BlueskyConvosPage: Decodable {
    let convos: BlueskyLossyList<BlueskyConvo>
    let cursor: String?
}

/// Newest first.
struct BlueskyMessagesPage: Decodable {
    let messages: BlueskyLossyList<BlueskyChatMessage>
    let cursor: String?
    /// Everyone who sent, reacted to or is named by the messages: a group's members beyond the chat's few.
    let relatedProfiles: [BlueskyChatMember]?
}

struct BlueskyConvoMembersPage: Decodable {
    let members: [BlueskyChatMember]
    let cursor: String?
}

private struct BlueskyConvoResponse: Decodable {
    let convo: BlueskyConvo
}

private struct BlueskyReactionResponse: Decodable {
    let message: BlueskyChatMessage
}

extension BlueskyClient {
    static let chatProxy = "did:web:api.bsky.chat#bsky_chat"
    static let chatScope = "transition:chat.bsky"

    /// The signed-in account's DID, which tells the viewer's messages apart.
    func viewerDid() async throws -> String {
        try await validCredentials().did
    }

    /// Accepted chats, newest first; message requests are left out.
    func convos(limit: Int = 50) async throws -> [BlueskyConvo] {
        let page: BlueskyConvosPage = try await chat("GET", "chat.bsky.convo.listConvos", query: ["limit": String(limit), "status": "accepted"])
        return page.convos.elements
    }

    func convo(id: String) async throws -> BlueskyConvo {
        let response: BlueskyConvoResponse = try await chat("GET", "chat.bsky.convo.getConvo", query: ["convoId": id])
        return response.convo
    }

    func messages(convoId: String, cursor: String? = nil, limit: Int = 50) async throws -> BlueskyMessagesPage {
        var query = ["convoId": convoId, "limit": String(limit)]
        query["cursor"] = cursor
        return try await chat("GET", "chat.bsky.convo.getMessages", query: query)
    }

    /// Sends text with its link and mention facets, as a reply (`replyTo`, a message in the same chat) or sharing a
    /// post (`app.bsky.embed.record`, by URI and CID).
    func sendMessage(convoId: String, text: String, facets: [[String: Any]] = [], replyTo: String? = nil, post: (uri: String, cid: String)? = nil) async throws -> BlueskyChatMessage {
        var message: [String: Any] = ["text": text]
        if !facets.isEmpty { message["facets"] = facets }
        if let replyTo { message["replyTo"] = ["messageId": replyTo] }
        if let post { message["embed"] = ["$type": "app.bsky.embed.record", "record": ["uri": post.uri, "cid": post.cid]] }
        return try await chat("POST", "chat.bsky.convo.sendMessage", body: ["convoId": convoId, "message": message])
    }

    /// Every member of a group, a page at a time (`getConvoMembers`, at most 100 a page).
    func convoMembers(convoId: String) async throws -> [BlueskyChatMember] {
        var members: [BlueskyChatMember] = []
        var cursor: String?
        repeat {
            var query = ["convoId": convoId, "limit": "100"]
            query["cursor"] = cursor
            let page: BlueskyConvoMembersPage = try await chat("GET", "chat.bsky.convo.getConvoMembers", query: query)
            members += page.members
            cursor = page.members.isEmpty ? nil : page.cursor
        } while cursor != nil && members.count < 1000
        return members
    }

    /// `app.bsky.richtext.facet`s for the text, as bsky.app makes them: each http(s) link, and each `@handle` that
    /// resolves to a DID. Offsets are UTF-8 bytes.
    func facets(for text: String) async -> [[String: Any]] {
        var facets: [[String: Any]] = []
        for link in BlueskyRichText.links(in: text) {
            facets.append(["index": ["byteStart": link.bytes.lowerBound, "byteEnd": link.bytes.upperBound], "features": [["$type": "app.bsky.richtext.facet#link", "uri": link.url]]])
        }
        for mention in BlueskyRichText.mentions(in: text) {
            guard let did = try? await resolveHandle(mention.handle) else { continue }
            facets.append(["index": ["byteStart": mention.bytes.lowerBound, "byteEnd": mention.bytes.upperBound], "features": [["$type": "app.bsky.richtext.facet#mention", "did": did]]])
        }
        return facets.sorted { (($0["index"] as? [String: Int])?["byteStart"] ?? 0) < (($1["index"] as? [String: Int])?["byteStart"] ?? 0) }
    }

    func markConvoRead(convoId: String, messageId: String) async throws {
        let _: BlueskyConvoResponse = try await chat("POST", "chat.bsky.convo.updateRead", body: ["convoId": convoId, "messageId": messageId])
    }

    /// Mutes or unmutes the conversation for the viewer only (`chat.bsky.convo.muteConvo`/`unmuteConvo`, observed
    /// 2026-11-13: both return the conversation with its new `muted`).
    func setConvoMuted(convoId: String, muted: Bool) async throws {
        let _: BlueskyConvoResponse = try await chat("POST", muted ? "chat.bsky.convo.muteConvo" : "chat.bsky.convo.unmuteConvo", body: ["convoId": convoId])
    }

    /// Adds or removes one of the viewer's reactions and returns the message with its reactions.
    func setReaction(convoId: String, messageId: String, emoji: String, remove: Bool) async throws -> BlueskyChatMessage {
        let response: BlueskyReactionResponse = try await chat(
            "POST",
            remove ? "chat.bsky.convo.removeReaction" : "chat.bsky.convo.addReaction",
            body: ["convoId": convoId, "messageId": messageId, "value": emoji],
        )
        return response.message
    }

    private func chat<T: Decodable>(_ method: String, _ name: String, query: [String: String] = [:], body: [String: Any]? = nil) async throws -> T {
        var credentials = try await validCredentials()
        guard credentials.scope.split(separator: " ").contains(Substring(Self.chatScope)) else {
            throw SourceError.serviceError("Sign in to Bluesky again to use chats.")
        }
        var components = URLComponents(url: credentials.pdsURL.appending(path: "/xrpc/\(name)"), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        let data = try await authorizedData(
            method: method,
            url: components.url!,
            body: body.map { try JSONSerialization.data(withJSONObject: $0) },
            proxy: Self.chatProxy,
            credentials: &credentials,
        )
        return try decoder.decode(T.self, from: data)
    }
}

/// Links and mentions in text a user writes, found as bsky.app's rich text does, by UTF-8 byte range.
enum BlueskyRichText {
    static func links(in text: String) -> [(bytes: Range<Int>, url: String)] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return detector.matches(in: text, range: range).compactMap { match in
            guard let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let bytes = byteRange(match.range, in: text)
            else { return nil }
            return (bytes, url.absoluteString)
        }
    }

    /// `@handle` at the start, after a space or an opening parenthesis; a handle has a dot (`alice.bsky.social`).
    static func mentions(in text: String) -> [(bytes: Range<Int>, handle: String)] {
        guard let pattern = try? NSRegularExpression(pattern: #"(?:^|[\s(])(@([a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?)+))"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: range).compactMap { match in
            guard let bytes = byteRange(match.range(at: 1), in: text), let handle = Range(match.range(at: 2), in: text) else { return nil }
            return (bytes, String(text[handle]).lowercased())
        }
    }

    private static func byteRange(_ range: NSRange, in text: String) -> Range<Int>? {
        guard let range = Range(range, in: text) else { return nil }
        let start = text[..<range.lowerBound].utf8.count
        return start ..< start + text[range].utf8.count
    }
}

extension BlueskyClient: ChatListProvider {
    public var chatNetwork: ChatNetwork {
        .bluesky
    }

    /// The newest 50 accepted chats. Bluesky has no archive.
    public func chatList() async throws -> ChatListPage {
        let viewerDid = try await viewerDid()
        return try await ChatListPage(chats: convos().map { Self.chatSummary($0, viewerDid: viewerDid) }, archived: [])
    }

    static func chatSummary(_ convo: BlueskyConvo, viewerDid: String) -> ChatSummary {
        let isGroup = convo.isGroup(viewerDid: viewerDid)
        var preview: String?
        if let last = convo.lastMessage {
            let name = { (did: String) in did == viewerDid ? "You" : convo.members.first { $0.did == did }?.name ?? "Someone" }
            let text = last.preview(name: name)
            if last.isSystem {
                preview = text
            } else if last.sender?.did == viewerDid {
                preview = "You: \(text)"
            } else if isGroup, let sender = convo.members.first(where: { $0.did == last.sender?.did }) {
                preview = "\(sender.name): \(text)"
            } else {
                preview = text
            }
        }
        return ChatSummary(
            id: "bluesky:convo:\(convo.id)",
            network: .bluesky,
            title: convo.title(viewerDid: viewerDid),
            avatarURL: isGroup ? nil : convo.others(viewerDid: viewerDid).first?.avatar,
            preview: preview,
            timestamp: convo.lastMessage?.sentAt,
            unreadCount: convo.unreadCount,
            destination: .bluesky(convoId: convo.id),
            namesSenderInPreview: isGroup,
            titleNamesPeople: true,
            isMuted: convo.muted == true,
            latestMessageId: convo.lastMessage?.id,
        )
    }
}

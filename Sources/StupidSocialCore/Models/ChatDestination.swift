import Foundation
@_exported import StupidChatKit

/// The network's id for a chat, which `ChatsView` turns into the chat.
public enum ChatDestination: Hashable, Codable, Sendable {
    case apron(serverURL: URL, roomId: String)
    /// A direct chat with an Apron user that has no room yet; its first message starts one.
    case apronDirect(serverURL: URL, user: ApronUser)
    /// The base62 id from `spotify:chat:<id>`.
    case spotify(chatId: String)
    /// The id in `/direct/t/<thread_fbid>/`.
    case instagram(threadFbid: String)
    case telegram(peer: TelegramPeer)
    /// An XChat conversation id: "<user id>:<user id>" for one-to-one chats.
    case x(conversationId: String)
    /// A `chat.bsky.convo` id.
    case bluesky(convoId: String)
    /// A Discord channel id: a DM, group DM or guild text channel.
    case discord(channelId: String)
    /// A LinkedIn `urn:li:msg_conversation:(<mailbox>,<thread id>)`.
    case linkedin(conversationUrn: String)
    /// A WhatsApp chat JID: a group, or the other person's phone number or LID.
    case whatsapp(jid: String)
    /// A preview chat in demo mode (`DemoChats`).
    case demo(chatId: String)
}

public typealias ChatSummary = StupidChatKit.ChatSummary<ChatDestination>
public typealias ChatListPage = StupidChatKit.ChatListPage<ChatDestination>
public typealias ChatListSource = StupidChatKit.ChatListSource<ChatDestination>
public typealias ChatListViewModel = StupidChatKit.ChatListViewModel<ChatDestination>

public extension SocialNetwork {
    var chatNetwork: ChatNetwork {
        ChatNetwork(rawValue: rawValue)
    }
}

/// Every chat network here is a `SocialNetwork`, so `chat.network == .telegram` reads as before.
public extension ChatNetwork {
    static let x = SocialNetwork.x.chatNetwork
    static let instagram = SocialNetwork.instagram.chatNetwork
    static let spotify = SocialNetwork.spotify.chatNetwork
    static let bluesky = SocialNetwork.bluesky.chatNetwork
    static let apron = SocialNetwork.apron.chatNetwork
    static let telegram = SocialNetwork.telegram.chatNetwork
    static let discord = SocialNetwork.discord.chatNetwork
    static let linkedin = SocialNetwork.linkedin.chatNetwork
    static let whatsapp = SocialNetwork.whatsapp.chatNetwork
    static let debug = SocialNetwork.debug.chatNetwork

    var displayName: String {
        socialNetwork.displayName
    }

    /// The app only makes chat networks from its `SocialNetwork`s.
    var socialNetwork: SocialNetwork {
        guard let network = SocialNetwork(rawValue: rawValue) else { preconditionFailure("Unknown chat network \(rawValue)") }
        return network
    }
}

extension SourceError: ChatNotConnectedError {
    public var isNotConnected: Bool {
        if case .notConfigured = self { true } else { false }
    }
}

/// Not connected to WhatsApp, such as while offline: the message wasn't written to the connection, so the chat keeps
/// it waiting and sends it once connected. One the connection closed on after it was written (`connectionLost`) may
/// have gone, so it isn't sent again.
extension WhatsAppError: ChatOfflineError {
    public var isOffline: Bool {
        self == .notConnected
    }
}

/// One server's chats, which a room's details list ("Show All Rooms") as the Chats list filtered to them: the
/// server's name and which rows are on it.
public struct ChatServerFilter {
    /// `nil` takes the name the server's rows show before their titles.
    public let title: String?
    public let includes: @MainActor (ChatSummary) -> Bool

    public init(title: String?, includes: @escaping @MainActor (ChatSummary) -> Bool) {
        self.title = title
        self.includes = includes
    }
}

/// One member of a group, as a chat's details list them.
public struct ChatMemberSummary: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let avatarURL: URL?
    /// Such as "owner" or "admin".
    public let tags: [String]
    public let isYou: Bool

    public init(id: String, name: String, avatarURL: URL?, tags: [String], isYou: Bool) {
        self.id = id
        self.name = name
        self.avatarURL = avatarURL
        self.tags = tags
        self.isYou = isYou
    }
}

/// A group chat whose details list its description and members, on a network without a details screen of its
/// own. `nil` for chats that aren't groups.
@MainActor
public protocol ChatMembersListing: ChatAdapter {
    func groupDetails() async -> (description: String?, members: [ChatMemberSummary])?
}

/// A one-to-one chat whose other person's phone number the network shares, shown in the chat's details.
@MainActor
public protocol ChatPhoneNumberSharing: ChatAdapter {
    /// In international form with a leading "+"; nil for groups and when the number isn't known.
    func phoneNumber() async -> String?
}

/// A one-to-one chat with someone who has a profile on the network, which the chat's title opens. Nil until the
/// chat knows them, and for groups.
@MainActor
public protocol ChatProfileLinking: ChatAdapter {
    var profileActor: NotificationActor? { get }
}

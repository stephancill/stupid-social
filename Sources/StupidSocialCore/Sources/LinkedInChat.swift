import Foundation

extension LinkedInClient: ChatListProvider {
    public var chatNetwork: ChatNetwork {
        .linkedin
    }

    /// The newest 40 chats of the primary inbox, as LinkedIn's Messaging page lists them, and the newest 20 of its
    /// archive; chats filed elsewhere, such as spam, are left out. An archived chat can still be in the primary
    /// inbox's category, so it is listed as archived. `archived` is `nil` when the archive didn't load.
    public func chatList() async throws -> ChatListPage {
        let viewerUrn = try await me().profileUrn
        async let loadingArchive = try? conversations(archived: true).conversations
        var (conversations, cursor) = try await conversations()
        if let cursor {
            try await conversations += self.conversations(cursor: cursor).conversations
        }
        let archive = await loadingArchive
        let archivedUrns = Set((archive ?? []).map(\.entityUrn))
        let inbox = conversations.filter { !$0.isArchived && !archivedUrns.contains($0.entityUrn) }
        return ChatListPage(
            chats: inbox.map { Self.chatSummary($0, viewerUrn: viewerUrn) },
            archived: archive.map { $0.map { Self.chatSummary($0, viewerUrn: viewerUrn) } },
        )
    }

    static func chatSummary(_ conversation: LinkedInConversation, viewerUrn: String) -> ChatSummary {
        let isGroup = conversation.isGroup(viewerUrn: viewerUrn)
        let other = conversation.others(viewerUrn: viewerUrn).first
        var preview: String?
        if let last = conversation.messages?.elements.first {
            if last.sender.hostIdentityUrn == viewerUrn {
                preview = "You: \(last.preview)"
            } else if isGroup, let sender = conversation.conversationParticipants.first(where: { $0.hostIdentityUrn == last.sender.hostIdentityUrn }) {
                preview = "\(sender.name): \(last.preview)"
            } else {
                preview = last.preview
            }
        }
        return ChatSummary(
            id: "linkedin:\(conversation.entityUrn)",
            network: .linkedin,
            title: conversation.displayTitle(viewerUrn: viewerUrn),
            avatarURL: isGroup ? nil : other?.avatarURL,
            avatarColorKey: isGroup ? conversation.entityUrn : other?.hostIdentityUrn,
            preview: preview,
            timestamp: conversation.messages?.elements.first?.deliveredAt ?? conversation.lastActivityDate,
            unreadCount: conversation.unreadCount ?? 0,
            destination: .linkedin(conversationUrn: conversation.entityUrn),
            namesSenderInPreview: isGroup,
            titleNamesPeople: conversation.title?.isEmpty != false,
            isMuted: conversation.notificationStatus == "MUTE",
            latestMessageId: conversation.messages?.elements.first?.entityUrn,
        )
    }
}

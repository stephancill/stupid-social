import Foundation

public enum SocialNetwork: String, Codable, CaseIterable, Identifiable, Sendable {
    case x
    case farcaster
    case instagram
    case spotify
    case bluesky
    case github
    case apron
    case telegram
    case discord
    case linkedin
    case whatsapp
    case debug

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .x: "X"
        case .farcaster: "Farcaster"
        case .instagram: "Instagram"
        case .spotify: "Spotify"
        case .bluesky: "Bluesky"
        case .github: "GitHub"
        case .apron: "Apron"
        case .telegram: "Telegram"
        case .discord: "Discord"
        case .linkedin: "LinkedIn"
        case .whatsapp: "WhatsApp"
        case .debug: "Debug"
        }
    }
}

public enum NotificationType: String, Codable, CaseIterable, Sendable {
    case mention
    case reply
    case reaction
    case follow
    case fork
    case post
    case message
    case music
    case unknown
}

public enum AccountStatus: Equatable, Sendable {
    case notConfigured
    case valid
    case invalidCredentials
    case iCloudUnavailable
    case networkUnavailable
    case serviceError(String)
    case rateLimited

    public var label: String {
        switch self {
        case .notConfigured: "Not configured"
        case .valid: "Valid"
        case .invalidCredentials: "Invalid credentials"
        case .iCloudUnavailable: "iCloud unavailable"
        case .networkUnavailable: "Network unavailable"
        case let .serviceError(message): "Service error: \(message)"
        case .rateLimited: "Rate limited"
        }
    }
}

public enum RefreshReason: Sendable {
    case manual
    case background
    case open
}

public struct NotificationItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let network: SocialNetwork
    public let accountId: String
    public let sourceId: String?
    public let type: NotificationType
    public let timestamp: Date
    public let text: String
    public let actors: [NotificationActor]
    public let target: NotificationTarget?
    public let parentTarget: NotificationTarget?
    /// Unread messages behind this item, for sources that track read state (Apron rooms).
    public let unreadCount: Int?

    public init(
        id: String,
        network: SocialNetwork,
        accountId: String,
        sourceId: String?,
        type: NotificationType,
        timestamp: Date,
        text: String,
        actors: [NotificationActor],
        target: NotificationTarget?,
        parentTarget: NotificationTarget? = nil,
        unreadCount: Int? = nil,
    ) {
        self.id = id
        self.network = network
        self.accountId = accountId
        self.sourceId = sourceId
        self.type = type
        self.timestamp = timestamp
        self.text = text
        self.actors = actors
        self.target = target
        self.parentTarget = parentTarget
        self.unreadCount = unreadCount
    }
}

public struct NotificationActor: Hashable, Codable, Sendable {
    public let id: String
    public let network: SocialNetwork
    public let username: String?
    public let displayName: String?
    public let avatarURL: URL?
    public let timestamp: Date?
    /// Whether the network marks them verified (X's checkmark); nil where it isn't known.
    public let isVerified: Bool?

    public init(id: String, network: SocialNetwork, username: String?, displayName: String?, avatarURL: URL?, timestamp: Date? = nil, isVerified: Bool? = nil) {
        self.id = id
        self.network = network
        self.username = username
        self.displayName = displayName
        self.avatarURL = avatarURL
        self.timestamp = timestamp
        self.isVerified = isVerified
    }
}

public struct NotificationTarget: Hashable, Codable, Sendable {
    public let id: String
    public let text: String?
    public let url: URL?
    public let imageURL: URL?
    public let imageURLs: [URL]
    public let author: NotificationActor?
    public let postedAt: Date?
    public let likeCount: Int?
    public let album: String?
    public let musicAnimation: MusicAnimationMetadata?

    private enum CodingKeys: String, CodingKey {
        case id
        case text
        case url
        case imageURL
        case imageURLs
        case author
        case postedAt
        case likeCount
        case album
        case musicAnimation
    }

    public init(
        id: String,
        text: String?,
        url: URL?,
        imageURL: URL? = nil,
        imageURLs: [URL] = [],
        author: NotificationActor? = nil,
        postedAt: Date? = nil,
        likeCount: Int? = nil,
        album: String? = nil,
        musicAnimation: MusicAnimationMetadata? = nil,
    ) {
        self.id = id
        self.text = text
        self.url = url
        self.imageURL = imageURL
        self.imageURLs = imageURLs.isEmpty ? imageURL.map { [$0] } ?? [] : imageURLs
        self.author = author
        self.postedAt = postedAt
        self.likeCount = likeCount
        self.album = album
        self.musicAnimation = musicAnimation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
        imageURL = try container.decodeIfPresent(URL.self, forKey: .imageURL)
        let decodedImageURLs = try container.decodeIfPresent([URL].self, forKey: .imageURLs) ?? []
        imageURLs = decodedImageURLs.isEmpty ? imageURL.map { [$0] } ?? [] : decodedImageURLs
        author = try container.decodeIfPresent(NotificationActor.self, forKey: .author)
        postedAt = try container.decodeIfPresent(Date.self, forKey: .postedAt)
        likeCount = try container.decodeIfPresent(Int.self, forKey: .likeCount)
        album = try container.decodeIfPresent(String.self, forKey: .album)
        musicAnimation = try container.decodeIfPresent(MusicAnimationMetadata.self, forKey: .musicAnimation)
    }
}

public struct MusicAnimationMetadata: Hashable, Codable, Sendable {
    public let tempo: Double?
    public let tempoConfidence: Double?
    public let loudness: Double?
    public let mode: Int?

    public init(tempo: Double?, tempoConfidence: Double?, loudness: Double?, mode: Int?) {
        self.tempo = tempo
        self.tempoConfidence = tempoConfidence
        self.loudness = loudness
        self.mode = mode
    }
}

public struct DisplayNotificationItem: Identifiable, Hashable {
    public let item: NotificationItem

    public var id: String {
        item.id
    }

    public init(item: NotificationItem) {
        self.item = item
    }
}

public enum FarcasterExternalClient: String, CaseIterable, Sendable {
    case farcaster
    case quilcast
    case custom

    public static let storageKey = "farcasterExternalClient"
    public static let customCastURLPatternKey = "farcasterCustomCastURLPattern"
    public static let customProfileURLPatternKey = "farcasterCustomProfileURLPattern"
    public static let defaultClient: FarcasterExternalClient = .quilcast
    public static let hashPlaceholder = "{hash}"
    public static let usernamePlaceholder = "{username}"

    public var displayName: String {
        switch self {
        case .farcaster: "Farcaster"
        case .quilcast: "Quilcast"
        case .custom: "Custom"
        }
    }

    public var castURLPattern: String? {
        switch self {
        case .farcaster: "https://farcaster.xyz/~/conversations/{hash}"
        case .quilcast: "https://quilcast.com/c/{hash}"
        case .custom: nil
        }
    }

    public var profileURLPattern: String? {
        switch self {
        case .farcaster: "https://farcaster.xyz/{username}"
        case .quilcast: "https://quilcast.com/u/{username}"
        case .custom: nil
        }
    }

    public static func current(defaults: UserDefaults = .standard) -> FarcasterExternalClient {
        defaults.string(forKey: storageKey).flatMap(FarcasterExternalClient.init(rawValue:)) ?? defaultClient
    }

    /// `hash` is the `0x`-prefixed cast hash.
    public static func castURL(hash: String, defaults: UserDefaults = .standard) -> URL? {
        let client = current(defaults: defaults)
        let pattern = client.castURLPattern ?? defaults.string(forKey: customCastURLPatternKey)
        return url(from: pattern, placeholder: hashPlaceholder, value: hash)
    }

    public static func profileURL(username: String, defaults: UserDefaults = .standard) -> URL? {
        let client = current(defaults: defaults)
        let pattern = client.profileURLPattern ?? defaults.string(forKey: customProfileURLPatternKey)
        return url(from: pattern, placeholder: usernamePlaceholder, value: username)
    }

    private static func url(from pattern: String?, placeholder: String, value: String) -> URL? {
        let pattern = pattern?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard pattern.contains(placeholder),
              let encoded = value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        else { return nil }
        guard let url = URL(string: pattern.replacingOccurrences(of: placeholder, with: encoded)),
              url.scheme != nil
        else { return nil }
        return url
    }
}

public enum NotificationTargetURL {
    public static func resolve(network: SocialNetwork, target: NotificationTarget) -> URL? {
        switch network {
        case .farcaster:
            let hash = target.id.hasPrefix("0x") ? target.id : "0x\(target.id)"
            guard hash.range(of: #"^0x[0-9a-fA-F]+$"#, options: .regularExpression) != nil else {
                return nil
            }
            return FarcasterExternalClient.castURL(hash: hash)
        case .x:
            guard target.id.allSatisfy(\.isNumber), !target.id.isEmpty else { return nil }
            return URL(string: "https://x.com/i/status/\(target.id)")
        case .instagram:
            return target.url
        case .spotify:
            return target.url
        case .bluesky:
            return target.url
        case .github, .linkedin:
            return target.url
        case .apron, .telegram, .discord, .whatsapp, .debug:
            return nil
        }
    }
}

public struct NetworkProfile: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let network: SocialNetwork
    public let username: String?
    public let displayName: String?
    public let bio: String?
    public let location: String?
    public let avatarURL: URL?
    public let followerCount: Int?
    public let followingCount: Int?
    public let postsCount: Int?
    public let joinedAt: Date?
    public let websiteURL: URL?
    public let isVerified: Bool?
    public let isMutualFollow: Bool?
    public let isFollowing: Bool?
    public let isNotifiedForPosts: Bool?
    public let posts: [NetworkProfilePost]
    public let postsNextCursor: String?
    public let hasMorePosts: Bool
    /// The account that fetched the profile, which follows and notification changes act as.
    public var accountId: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case network
        case username
        case displayName
        case bio
        case location
        case avatarURL
        case followerCount
        case followingCount
        case postsCount
        case joinedAt
        case websiteURL
        case isVerified
        case isMutualFollow
        case isFollowing
        case isNotifiedForPosts
        case posts
        case postsNextCursor
        case hasMorePosts
    }

    public init(
        id: String,
        network: SocialNetwork,
        username: String?,
        displayName: String?,
        bio: String? = nil,
        location: String? = nil,
        avatarURL: URL?,
        followerCount: Int?,
        followingCount: Int?,
        postsCount: Int? = nil,
        joinedAt: Date? = nil,
        websiteURL: URL? = nil,
        isVerified: Bool? = nil,
        isMutualFollow: Bool? = nil,
        isFollowing: Bool? = nil,
        isNotifiedForPosts: Bool? = nil,
        posts: [NetworkProfilePost] = [],
        postsNextCursor: String? = nil,
        hasMorePosts: Bool = false,
    ) {
        self.id = id
        self.network = network
        self.username = username
        self.displayName = displayName
        self.bio = bio
        self.location = location
        self.avatarURL = avatarURL
        self.followerCount = followerCount
        self.followingCount = followingCount
        self.postsCount = postsCount
        self.joinedAt = joinedAt
        self.websiteURL = websiteURL
        self.isVerified = isVerified
        self.isMutualFollow = isMutualFollow
        self.isFollowing = isFollowing
        self.isNotifiedForPosts = isNotifiedForPosts
        self.posts = posts
        self.postsNextCursor = postsNextCursor
        self.hasMorePosts = hasMorePosts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        network = try container.decode(SocialNetwork.self, forKey: .network)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        bio = try container.decodeIfPresent(String.self, forKey: .bio)
        location = try container.decodeIfPresent(String.self, forKey: .location)
        avatarURL = try container.decodeIfPresent(URL.self, forKey: .avatarURL)
        followerCount = try container.decodeIfPresent(Int.self, forKey: .followerCount)
        followingCount = try container.decodeIfPresent(Int.self, forKey: .followingCount)
        postsCount = try container.decodeIfPresent(Int.self, forKey: .postsCount)
        joinedAt = try container.decodeIfPresent(Date.self, forKey: .joinedAt)
        websiteURL = try container.decodeIfPresent(URL.self, forKey: .websiteURL)
        isVerified = try container.decodeIfPresent(Bool.self, forKey: .isVerified)
        isMutualFollow = try container.decodeIfPresent(Bool.self, forKey: .isMutualFollow)
        isFollowing = try container.decodeIfPresent(Bool.self, forKey: .isFollowing)
        isNotifiedForPosts = try container.decodeIfPresent(Bool.self, forKey: .isNotifiedForPosts)
        posts = try container.decodeIfPresent([NetworkProfilePost].self, forKey: .posts) ?? []
        postsNextCursor = try container.decodeIfPresent(String.self, forKey: .postsNextCursor)
        hasMorePosts = try container.decodeIfPresent(Bool.self, forKey: .hasMorePosts) ?? false
    }
}

public struct NetworkProfilePostsPage: Hashable, Codable, Sendable {
    public let posts: [NetworkProfilePost]
    public let nextCursor: String?
    public let hasMore: Bool

    public init(posts: [NetworkProfilePost], nextCursor: String?, hasMore: Bool) {
        self.posts = posts
        self.nextCursor = nextCursor
        self.hasMore = hasMore
    }
}

public struct NetworkProfilePost: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let imageURL: URL?
    public let thumbnailURL: URL?
    public let media: [NetworkProfilePostMedia]
    public let url: URL?
    public let caption: String?
    public let isVideo: Bool
    public let isCarousel: Bool
    /// Nil when the author hides likes, or the network didn't say.
    public let likeCount: Int?

    private enum CodingKeys: String, CodingKey {
        case id
        case imageURL
        case thumbnailURL
        case media
        case url
        case caption
        case isVideo
        case isCarousel
        case likeCount
    }

    public init(id: String, imageURL: URL?, thumbnailURL: URL? = nil, media: [NetworkProfilePostMedia] = [], url: URL?, caption: String? = nil, isVideo: Bool = false, isCarousel: Bool = false, likeCount: Int? = nil) {
        self.id = id
        self.imageURL = imageURL
        self.thumbnailURL = thumbnailURL
        self.media = media.isEmpty ? imageURL.map { [NetworkProfilePostMedia(id: id, imageURL: $0, thumbnailURL: thumbnailURL, videoURL: nil, isVideo: isVideo)] } ?? [] : media
        self.url = url
        self.caption = caption
        self.isVideo = isVideo
        self.isCarousel = isCarousel
        self.likeCount = likeCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        likeCount = try container.decodeIfPresent(Int.self, forKey: .likeCount)
        imageURL = try container.decodeIfPresent(URL.self, forKey: .imageURL)
        thumbnailURL = try container.decodeIfPresent(URL.self, forKey: .thumbnailURL)
        let decodedMedia = try container.decodeIfPresent([NetworkProfilePostMedia].self, forKey: .media) ?? []
        url = try container.decodeIfPresent(URL.self, forKey: .url)
        caption = try container.decodeIfPresent(String.self, forKey: .caption)
        isVideo = try container.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
        isCarousel = try container.decodeIfPresent(Bool.self, forKey: .isCarousel) ?? false
        if decodedMedia.isEmpty, let imageURL {
            media = [NetworkProfilePostMedia(id: id, imageURL: imageURL, thumbnailURL: thumbnailURL, videoURL: nil, isVideo: isVideo)]
        } else {
            media = decodedMedia
        }
    }
}

public struct NetworkProfilePostMedia: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let imageURL: URL
    public let thumbnailURL: URL?
    public let videoURL: URL?
    public let isVideo: Bool

    public init(id: String, imageURL: URL, thumbnailURL: URL? = nil, videoURL: URL? = nil, isVideo: Bool = false) {
        self.id = id
        self.imageURL = imageURL
        self.thumbnailURL = thumbnailURL
        self.videoURL = videoURL
        self.isVideo = isVideo
    }
}

public struct InstagramStoryReel: Identifiable, Hashable, Sendable {
    public let id: String
    public let user: NotificationActor
    public let slides: [InstagramStorySlide]
    public let isSeen: Bool
    public let seenTimestamp: Double
    public let hasCloseFriendsMedia: Bool
    /// When the newest slide was posted, known before the slides load.
    public let latestMediaAt: Double

    public init(id: String, user: NotificationActor, slides: [InstagramStorySlide], isSeen: Bool = false, seenTimestamp: Double = 0, hasCloseFriendsMedia: Bool = false, latestMediaAt: Double? = nil) {
        self.id = id
        self.user = user
        self.slides = slides
        self.isSeen = isSeen
        self.seenTimestamp = seenTimestamp
        self.hasCloseFriendsMedia = hasCloseFriendsMedia
        self.latestMediaAt = latestMediaAt ?? slides.map(\.takenAt).max() ?? 0
    }

    /// The same reel with other slides or seen state.
    public func with(slides: [InstagramStorySlide]? = nil, isSeen: Bool? = nil, seenTimestamp: Double? = nil) -> InstagramStoryReel {
        InstagramStoryReel(
            id: id,
            user: user,
            slides: slides ?? self.slides,
            isSeen: isSeen ?? self.isSeen,
            seenTimestamp: seenTimestamp ?? self.seenTimestamp,
            hasCloseFriendsMedia: hasCloseFriendsMedia,
            latestMediaAt: max(latestMediaAt, (slides ?? self.slides).map(\.takenAt).max() ?? 0),
        )
    }
}

public struct InstagramStorySlide: Identifiable, Hashable, Sendable {
    public let id: String
    public let imageURL: URL
    public let videoURL: URL?
    public let isVideo: Bool
    public let videoDuration: Double?
    public let embedURL: URL?
    public let embedLabel: String?
    public let music: InstagramStoryMusic?
    public let mentions: [InstagramStoryMention]
    public let links: [InstagramStoryLink]
    public let ownerId: String
    public let takenAt: Double
    public let isLiked: Bool
    /// Only on the viewer's own stories: how many have seen it, and the avatars of a few of them.
    public let viewerCount: Int?
    public let viewerAvatarURLs: [URL]

    public init(
        id: String,
        imageURL: URL,
        videoURL: URL?,
        isVideo: Bool,
        videoDuration: Double? = nil,
        embedURL: URL? = nil,
        embedLabel: String? = nil,
        music: InstagramStoryMusic? = nil,
        mentions: [InstagramStoryMention] = [],
        links: [InstagramStoryLink] = [],
        ownerId: String = "",
        takenAt: Double = 0,
        isLiked: Bool = false,
        viewerCount: Int? = nil,
        viewerAvatarURLs: [URL] = [],
    ) {
        self.id = id
        self.imageURL = imageURL
        self.videoURL = videoURL
        self.isVideo = isVideo
        self.videoDuration = videoDuration
        self.embedURL = embedURL
        self.embedLabel = embedLabel
        self.music = music
        self.mentions = mentions
        self.links = links
        self.ownerId = ownerId
        self.takenAt = takenAt
        self.isLiked = isLiked
        self.viewerCount = viewerCount
        self.viewerAvatarURLs = viewerAvatarURLs
    }
}

/// Someone who viewed one of the viewer's own stories.
public struct InstagramStoryViewer: Identifiable, Hashable, Sendable {
    public let id: String
    public let username: String
    public let fullName: String?
    public let avatarURL: URL?
    public let hasLiked: Bool

    public init(id: String, username: String, fullName: String?, avatarURL: URL?, hasLiked: Bool) {
        self.id = id
        self.username = username
        self.fullName = fullName
        self.avatarURL = avatarURL
        self.hasLiked = hasLiked
    }
}

/// One page of a story's viewers, newest first; `nextMaxID` continues the list.
public struct InstagramStoryViewersPage: Sendable {
    public let viewers: [InstagramStoryViewer]
    public let nextMaxID: String?
    public let totalCount: Int?

    public init(viewers: [InstagramStoryViewer], nextMaxID: String?, totalCount: Int?) {
        self.viewers = viewers
        self.nextMaxID = nextMaxID
        self.totalCount = totalCount
    }
}

public struct InstagramStoryMusic: Hashable, Sendable {
    public let title: String
    public let artist: String?
    public let artworkURL: URL?
    public let duration: Double?

    public init(title: String, artist: String?, artworkURL: URL?, duration: Double? = nil) {
        self.title = title
        self.artist = artist
        self.artworkURL = artworkURL
        self.duration = duration
    }
}

public struct InstagramStoryMention: Hashable, Sendable {
    public let username: String
    public let userId: String?
    public let url: URL?
    /// Where the mention sticker sits on the story, when the story says.
    public let position: InstagramStickerPosition?

    public var actor: NotificationActor? {
        let id = userId ?? username
        return NotificationActor(
            id: id,
            network: .instagram,
            username: username,
            displayName: nil,
            avatarURL: nil,
        )
    }

    public init(username: String, userId: String?, url: URL?, position: InstagramStickerPosition? = nil) {
        self.username = username
        self.userId = userId
        self.url = url
        self.position = position
    }
}

/// A sticker's place on a story, as fractions of the story's 9:16 frame: its centre, its size, and its rotation
/// in degrees, clockwise.
public struct InstagramStickerPosition: Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let rotation: Double

    public init(x: Double, y: Double, width: Double, height: Double, rotation: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.rotation = rotation
    }
}

public struct InstagramStoryMentionPlacement: Hashable, Sendable {
    public let userId: String
    public let username: String
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let rotation: Double

    public init(userId: String, username: String, x: Double, y: Double, width: Double, height: Double, rotation: Double = 0) {
        self.userId = userId
        self.username = username
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.rotation = rotation
    }
}

public struct InstagramStoryLink: Hashable, Sendable {
    public let title: String
    public let url: URL

    public init(title: String, url: URL) {
        self.title = title
        self.url = url
    }
}

public enum StoryBarItem: Identifiable, Hashable, Sendable {
    case instagram(InstagramStoryReel)
    case spotify(SpotifyActivityItem)
    case github(GitHubActivityGroup)

    public var id: String {
        switch self {
        case let .instagram(reel): "ig-\(reel.id)"
        case let .spotify(item): "sp-\(item.userURI)"
        case let .github(group): "gh-\(group.actor.id)"
        }
    }

    public var timestamp: Date {
        switch self {
        case let .instagram(reel):
            Date(timeIntervalSince1970: reel.latestMediaAt)
        case let .spotify(item): item.timestamp
        case let .github(group): group.timestamp
        }
    }

    public var isSeen: Bool {
        switch self {
        case let .instagram(reel): reel.isSeen
        case let .spotify(item): item.isSeen
        case let .github(group): group.isSeen
        }
    }

    public var userAvatarURL: URL? {
        switch self {
        case let .instagram(reel): reel.user.avatarURL
        case let .spotify(item): item.userAvatarURL
        case let .github(group): group.actor.avatarURL
        }
    }

    public var userName: String {
        switch self {
        case let .instagram(reel): reel.user.username ?? reel.user.displayName ?? ""
        case let .spotify(item): item.userName
        case let .github(group): group.actor.username ?? group.actor.displayName ?? ""
        }
    }

    public var network: SocialNetwork {
        switch self {
        case .instagram: .instagram
        case .spotify: .spotify
        case .github: .github
        }
    }
}

public enum GitHubActivityKind: String, Hashable, Sendable {
    case starredRepository = "STARRED_REPOSITORY"
    case followed = "FOLLOW"
    case forkedRepository = "FORKED_REPOSITORY"
    case createdRepository = "CREATED_REPOSITORY"
    case unknown
}

public struct GitHubActivityItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: GitHubActivityKind
    public let timestamp: Date
    public let actor: NotificationActor
    public let targetId: String
    public let targetName: String
    public let targetURL: URL
    public let targetAvatarURL: URL?
    public let summary: String
    public let repoDescription: String?
    public let repoLanguage: String?
    public let repoStars: String?
    public let repoLanguageColor: String?
    public let followUserDisplayName: String?
    public let followUserBio: String?
    public let followUserRepos: String?
    public let followUserFollowers: String?

    public init(
        id: String,
        kind: GitHubActivityKind,
        timestamp: Date,
        actor: NotificationActor,
        targetId: String,
        targetName: String,
        targetURL: URL,
        targetAvatarURL: URL?,
        summary: String,
        repoDescription: String? = nil,
        repoLanguage: String? = nil,
        repoStars: String? = nil,
        repoLanguageColor: String? = nil,
        followUserDisplayName: String? = nil,
        followUserBio: String? = nil,
        followUserRepos: String? = nil,
        followUserFollowers: String? = nil,
    ) {
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
        self.actor = actor
        self.targetId = targetId
        self.targetName = targetName
        self.targetURL = targetURL
        self.targetAvatarURL = targetAvatarURL
        self.summary = summary
        self.repoDescription = repoDescription
        self.repoLanguage = repoLanguage
        self.repoStars = repoStars
        self.repoLanguageColor = repoLanguageColor
        self.followUserDisplayName = followUserDisplayName
        self.followUserBio = followUserBio
        self.followUserRepos = followUserRepos
        self.followUserFollowers = followUserFollowers
    }
}

public struct GitHubActivityGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let actor: NotificationActor
    public let activities: [GitHubActivityItem]
    public let isSeen: Bool

    public init(actor: NotificationActor, activities: [GitHubActivityItem], isSeen: Bool = false) {
        id = actor.id
        self.actor = actor
        self.activities = activities
        self.isSeen = isSeen
    }

    public var timestamp: Date {
        activities.map(\.timestamp).max() ?? .distantPast
    }
}

public struct SpotifyActivityItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let timestamp: Date
    public let userName: String
    public let userURI: String
    public let userAvatarURL: URL?
    public let trackName: String
    public let artistName: String?
    public let albumName: String?
    public let contextName: String?
    public let trackURI: String
    public let trackURL: URL?
    public let imageURL: URL?
    public let musicAnimation: MusicAnimationMetadata?
    public let isSeen: Bool

    public init(
        id: String,
        timestamp: Date,
        userName: String,
        userURI: String,
        userAvatarURL: URL?,
        trackName: String,
        artistName: String?,
        albumName: String?,
        contextName: String? = nil,
        trackURI: String,
        trackURL: URL?,
        imageURL: URL?,
        musicAnimation: MusicAnimationMetadata?,
        isSeen: Bool = false,
    ) {
        self.id = id
        self.timestamp = timestamp
        self.userName = userName
        self.userURI = userURI
        self.userAvatarURL = userAvatarURL
        self.trackName = trackName
        self.artistName = artistName
        self.albumName = albumName
        self.contextName = contextName
        self.trackURI = trackURI
        self.trackURL = trackURL
        self.imageURL = imageURL
        self.musicAnimation = musicAnimation
        self.isSeen = isSeen
    }
}

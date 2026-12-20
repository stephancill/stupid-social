import Foundation

public enum FarcasterNotificationCategory: String, CaseIterable, Codable, Sendable {
    case mentions
    case replies
    case reactions
    case follows

    public var displayLabel: String {
        switch self {
        case .mentions: "Mentions"
        case .replies: "Replies"
        case .reactions: "Reactions"
        case .follows: "Follows"
        }
    }

    static func category(for type: NotificationType) -> Self? {
        switch type {
        case .mention: .mentions
        case .reply: .replies
        case .reaction: .reactions
        case .follow: .follows
        case .post, .message, .music, .fork, .unknown: nil
        }
    }
}

@MainActor
public struct FarcasterClient {
    private let baseURL: URL
    private let session: URLSession

    public init(
        baseURL: URL = URL(string: "https://haatz.quilibrium.com")!,
        session: URLSession = defaultSession,
    ) {
        self.baseURL = baseURL
        self.session = session
    }

    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    func user(byUsername username: String) async throws -> FarcasterUserResponse {
        let normalized = String(username
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingPrefix("@"))
        guard !normalized.isEmpty else { throw SourceError.notConfigured }

        var components = URLComponents(
            url: baseURL.appending(path: "/v2/farcaster/user/by-username"),
            resolvingAgainstBaseURL: false,
        )!
        components.queryItems = [URLQueryItem(name: "username", value: normalized)]

        let response: FarcasterUserWrapperResponse = try await get(components.url!)
        return response.user
    }

    func user(byFid fid: UInt64) async throws -> FarcasterUserResponse {
        var components = URLComponents(
            url: baseURL.appending(path: "/v2/farcaster/user"),
            resolvingAgainstBaseURL: false,
        )!
        components.queryItems = [URLQueryItem(name: "fid", value: String(fid))]

        let response: FarcasterUserWrapperResponse = try await get(components.url!)
        return response.user
    }

    func searchUsers(query: String, limit: Int = 10) async throws -> [FarcasterUserResponse] {
        let normalized = String(query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingPrefix("@"))
            .lowercased()
        guard !normalized.isEmpty else { return [] }

        var components = URLComponents(
            url: baseURL.appending(path: "/v2/farcaster/user/search"),
            resolvingAgainstBaseURL: false,
        )!
        components.queryItems = [
            URLQueryItem(name: "q", value: normalized),
            URLQueryItem(name: "limit", value: String(limit)),
        ]

        let response: FarcasterUserSearchResponse = try await get(components.url!)
        return response.users
    }

    func interactions(fid: UInt64, targetFid: UInt64) async throws -> FarcasterInteractions {
        var components = URLComponents(
            url: baseURL.appending(path: "/v2/farcaster/user/interactions"),
            resolvingAgainstBaseURL: false,
        )!
        components.queryItems = [
            URLQueryItem(name: "fid", value: String(fid)),
            URLQueryItem(name: "target_fid", value: String(targetFid)),
        ]

        let response: FarcasterInteractionsResponse = try await get(components.url!)
        return response.interactions
    }

    func notifications(fid: UInt64, limit: Int = 50, cursor: String? = nil) async throws -> FarcasterNotificationsResponse {
        var components = URLComponents(
            url: baseURL.appending(path: "/v2/farcaster/notifications"),
            resolvingAgainstBaseURL: false,
        )!
        components.queryItems = [
            URLQueryItem(name: "fid", value: String(fid)),
            URLQueryItem(name: "limit", value: String(limit)),
            // Without it Hypersnap leaves out quotes, recasts and replies deeper in the user's threads.
            URLQueryItem(name: "include_quotes_and_deep_replies", value: "true"),
        ]

        if let cursor {
            components.queryItems?.append(URLQueryItem(name: "cursor", value: cursor))
        }

        return try await get(components.url!)
    }

    func reactionCount(castHash: String, authorFid: String?, type: String = "likes") async throws -> Int {
        var components = URLComponents(
            url: baseURL.appending(path: "/v2/farcaster/reaction/cast"),
            resolvingAgainstBaseURL: false,
        )!
        components.queryItems = [
            URLQueryItem(name: "hash", value: castHash),
            URLQueryItem(name: "types", value: type),
            URLQueryItem(name: "limit", value: "10000"),
        ]

        if let authorFid, !authorFid.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "fid", value: authorFid))
        }

        let response: FarcasterReactionsResponse = try await get(components.url!)
        return response.reactions.count
    }

    func cast(hash: String, fid: String?) async throws -> FarcasterCastResponse {
        var components = URLComponents(
            url: baseURL.appending(path: "/v2/farcaster/cast"),
            resolvingAgainstBaseURL: false,
        )!
        components.queryItems = [
            URLQueryItem(name: "identifier", value: hash),
            URLQueryItem(name: "type", value: "hash"),
        ]

        if let fid, !fid.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "fid", value: fid))
        }

        let response: FarcasterCastWrapperResponse = try await get(components.url!)
        return response.cast
    }

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw SourceError.invalidResponse
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            if let date = Date.iso8601(value) {
                return date
            }
            throw SourceError.invalidResponse
        }
        return try decoder.decode(T.self, from: data)
    }
}

/// A fid as Hypersnap sends it: a number below 2^32, a string from there up ("4294967366", observed 2026-12-20).
@propertyWrapper
public struct FarcasterFid: Decodable {
    public var wrappedValue: UInt64

    public init(wrappedValue: UInt64) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(UInt64.self) {
            wrappedValue = number
        } else if let fid = try UInt64(container.decode(String.self)) {
            wrappedValue = fid
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected a fid")
        }
    }
}

/// A fid that may be missing or null, sent as `FarcasterFid` describes.
@propertyWrapper
public struct OptionalFarcasterFid: Decodable {
    public var wrappedValue: UInt64?

    public init(wrappedValue: UInt64?) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? nil : try FarcasterFid(from: decoder).wrappedValue
    }
}

extension KeyedDecodingContainer {
    func decode(_: OptionalFarcasterFid.Type, forKey key: Key) throws -> OptionalFarcasterFid {
        try decodeIfPresent(OptionalFarcasterFid.self, forKey: key) ?? OptionalFarcasterFid(wrappedValue: nil)
    }
}

public struct FarcasterUserResponse: Decodable {
    @FarcasterFid public var fid: UInt64
    public let username: String?
    public let displayName: String?
    public let pfpUrl: URL?
    public let followerCount: Int?
    public let followingCount: Int?
    public let profile: FarcasterProfile?
    public let registeredAt: Date?

    public var bio: String? {
        profile?.bio?.text
    }
}

public struct FarcasterProfile: Decodable {
    public let bio: FarcasterBio?
}

public struct FarcasterBio: Decodable {
    public let text: String
}

private struct FarcasterUserWrapperResponse: Decodable {
    let user: FarcasterUserResponse
}

private struct FarcasterUserSearchResponse: Decodable {
    let users: [FarcasterUserResponse]
}

struct FarcasterInteractionsResponse: Decodable {
    let interactions: FarcasterInteractions
}

struct FarcasterInteractions: Decodable {
    let mutualFollow: Bool
}

struct FarcasterNotificationsResponse: Decodable {
    let notifications: [FarcasterNotificationResponse]
    let next: FarcasterNextCursor?
}

struct FarcasterReactionsResponse: Decodable {
    let reactions: [FarcasterReactionItemResponse]
}

struct FarcasterReactionItemResponse: Decodable {}

struct FarcasterCastWrapperResponse: Decodable {
    let cast: FarcasterCastResponse
}

struct FarcasterNextCursor: Decodable {
    let cursor: String?
}

struct FarcasterNotificationResponse: Decodable {
    let type: String
    let mostRecentTimestamp: Int?
    let timestamp: Date?
    let cast: FarcasterCastResponse?
    let user: FarcasterUserResponse?
    let reactions: [FarcasterReactionResponse]?
    let follows: [FarcasterFollowResponse]?

    var notificationDate: Date {
        if let timestamp { return timestamp }
        if let mostRecentTimestamp {
            return Date(timeIntervalSince1970: TimeInterval(mostRecentTimestamp))
        }
        return Date(timeIntervalSince1970: 0)
    }
}

struct FarcasterCastResponse: Decodable {
    let hash: String
    let text: String?
    let timestamp: Date?
    let type: String?
    let parentHash: String?
    let parentUrl: String?
    let parentAuthor: FarcasterParentAuthorResponse?
    let author: FarcasterUserResponse?
    let mentionedProfiles: [FarcasterMentionedProfile]?
    let mentionedProfilesRanges: [FarcasterMentionRange]?
    let embeds: [FarcasterEmbed]?
    let reactions: FarcasterCastReactions?

    var displayText: String? {
        guard let text, let profiles = mentionedProfiles, let ranges = mentionedProfilesRanges,
              profiles.count == ranges.count else { return text }
        var result = text
        for (profile, range) in zip(profiles, ranges).reversed() {
            let username = profile.username ?? "user\(profile.fid)"
            let mention = "@\(username)"
            let start = result.index(result.startIndex, offsetBy: min(range.start, result.count))
            let end = result.index(result.startIndex, offsetBy: min(range.end, result.count))
            result.replaceSubrange(start ..< end, with: mention)
        }
        return result
    }
}

struct FarcasterCastReactions: Decodable {
    let likesCount: Int?
}

struct FarcasterEmbed: Decodable {
    let url: String?
}

struct FarcasterMentionedProfile: Decodable {
    @FarcasterFid var fid: UInt64
    let username: String?
}

struct FarcasterMentionRange: Decodable {
    let start: Int
    let end: Int
}

struct FarcasterParentAuthorResponse: Decodable {
    @OptionalFarcasterFid var fid: UInt64?
}

struct FarcasterReactionResponse: Decodable {
    @OptionalFarcasterFid var fid: UInt64?
    let username: String?
    let displayName: String?
    let pfpUrl: URL?
}

struct FarcasterFollowResponse: Decodable {
    @OptionalFarcasterFid var fid: UInt64?
    let username: String?
    let displayName: String?
    let pfpUrl: URL?
}

import Foundation

public enum InstagramNotificationCategory: String, CaseIterable, Codable, Sendable {
    case follows
    case comments
    case likes
    case storyHighlights
    case directMessages

    public var displayLabel: String {
        switch self {
        case .follows: "Follows"
        case .comments: "Comments"
        case .likes: "Likes"
        case .storyHighlights: "Story Highlights"
        case .directMessages: "Direct Messages"
        }
    }

    static func category(for notifName: String) -> Self? {
        switch notifName {
        case "user_followed":
            .follows
        case "comment":
            .comments
        case "post_like", "story_like", "comment_like":
            .likes
        case "ig_profile_story_highlight":
            .storyHighlights
        default:
            nil
        }
    }
}

@MainActor
public final class InstagramClient {
    let credentialStore: KeychainCredentialStore
    let session: URLSession

    static let baseURL = "https://www.instagram.com"
    private static let uploadBaseURL = "https://i.instagram.com"
    static let webUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
    public static let webAppID = "1217981644879628"
    static let asbdID = "359341"
    var webState: InstagramWebState?
    var docIds: [String: String] = [:]
    /// Relay providers and the ones each profile query passes, from Instagram's bundles (`InstagramProfile.swift`).
    var relayProviders: [String: InstagramRelayProvider] = [:]
    var queryProviders: [String: [String]] = [:]
    var storyPageScriptURLs: Set<URL> = []
    var requestCount = 0
    let webSessionID = InstagramClient.randomBase36(length: 6)
    var wwwClaim: String?
    var inFlightBootstrap: Task<InstagramWebState, Error>?
    /// The MQTT web device id the Direct inbox query is scoped to.
    var directDeviceID: String?
    var directPageLoads: [String: Task<Void, Error>] = [:]
    /// The newest inbox's `iris_inactive_subscription_uq_seq_id`, where the realtime subscription starts.
    var directIrisSeqId: Int?
    /// Set when Instagram says to slow down; no request goes out for the account until it ends.
    var cooldown = InstagramCooldown()

    public init(credentialStore: KeychainCredentialStore, session: URLSession = defaultSession) {
        self.credentialStore = credentialStore
        self.session = session
    }

    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()

    public func verifiedUser() async throws -> InstagramVerifiedUser {
        let user = try await currentUserProfile()
        return InstagramVerifiedUser(
            pk: user.pk,
            username: user.username,
            fullName: user.fullName ?? user.username,
            profilePicURL: user.profilePicURL,
        )
    }

    public func currentUserProfile() async throws -> InstagramCurrentUserProfile {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }
        let viewer = try await homepageViewer(credentials: credentials)
        guard let userID = UInt64(viewer.pk), userID > 0, !viewer.username.isEmpty else {
            throw SourceError.invalidResponse
        }
        return InstagramCurrentUserProfile(
            pk: userID,
            username: viewer.username,
            fullName: viewer.fullName,
            profilePicURL: viewer.profilePicUrl.flatMap(URL.init),
            followerCount: nil,
            followingCount: nil,
            postsCount: nil,
            bio: nil,
            websiteURL: nil,
            isVerified: nil,
            isPrivate: nil,
        )
    }

    func notifications(
        enabledCategories: Set<InstagramNotificationCategory>,
        accountUsername: String? = nil,
        accountAvatarURL: URL? = nil,
        includeDirectMediaShares: Bool = true,
    ) async throws -> [NotificationItem] {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        async let activity = activityInbox(credentials: credentials)
        async let directItems: [NotificationItem] = if enabledCategories.contains(.directMessages) {
            await (try? directMessages(credentials: credentials, includeMediaShares: includeDirectMediaShares)) ?? []
        } else {
            []
        }

        let inbox = try await activity
        var items = InstagramNotificationParser.parse(
            stories: (inbox.newStories ?? []) + (inbox.oldStories ?? []),
            accountId: credentials.dsUserId,
            accountUsername: accountUsername,
            accountAvatarURL: accountAvatarURL,
            enabledCategories: enabledCategories,
        )

        await items.append(contentsOf: directItems)

        return items
    }

    /// The activity feed as the web client loads it. `/api/v1/news/inbox/`, which it used before, answers with the
    /// web app's HTML since 2026-12-03.
    private func activityInbox(credentials: InstagramCredentials) async throws -> InstagramActivityInbox {
        let operation = "PolarisActivityFeedStoriesViewQuery"
        guard let docID = try await homepageDocID(credentials: credentials, operation: operation) else {
            throw SourceError.serviceError("Instagram's current page did not include its notifications.")
        }
        let data = try await graphqlPost(
            credentials: credentials,
            docID: docID,
            variables: ["inbox_request_data": [String: Any](), "pending_request_data": [String: Any]()],
            friendlyName: operation,
            rootFieldName: "xdt_activity_inbox",
            endpoint: "/graphql/query",
        )
        let response = try JSONDecoder().decode(InstagramActivityResponse.self, from: data)
        guard let inbox = response.data?.inbox else {
            let messages = response.errors?.compactMap(\.message).joined(separator: "; ") ?? ""
            throw SourceError.serviceError("Instagram's notifications failed: \(messages.isEmpty ? "no message" : messages)")
        }
        return inbox
    }

    private func directMessages(credentials: InstagramCredentials, includeMediaShares: Bool) async throws -> [NotificationItem] {
        try await InstagramDirectMessageParser.parse(threads: directInbox(), accountId: credentials.dsUserId, includeMediaShares: includeMediaShares)
    }

    func reelsTray() async throws -> [InstagramTrayItem] {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        return try await storiesTrayResponse(credentials: credentials).tray
    }

    func storyReel(username: String) async throws -> InstagramReel? {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }
        let pageURL = Self.baseURL + "/stories/\(username.urlPathEncoded)/"
        let html = try await webTextRequest(credentials: credentials, method: "GET", url: URL(string: pageURL)!, headers: basePageHeaders(credentials: credentials))
        recordStoryPageDocIds(html: html, credentials: credentials)
        guard let payloadData = extractStoryPayloadData(from: html) else { return nil }
        let payload = try JSONDecoder().decode(InstagramStoryPagePayload.self, from: payloadData)
        return payload.xdtAPIReelsMedia.reelsMedia.first
    }

    func archivedStoryReel(archiveReelId: String) async throws -> InstagramReel? {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }
        let reelId = archiveReelId.hasPrefix("archiveDay:") ? archiveReelId : "archiveDay:\(archiveReelId)"
        let body = formURLEncoded([
            "reel_ids": jsonString([reelId]),
        ]).data(using: .utf8)
        let data = try await webJSONRequest(
            credentials: credentials,
            method: "POST",
            path: "/api/v1/feed/reels_media/",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: body,
        )
        let decoded = try JSONDecoder().decode(InstagramReelsMediaResponse.self, from: data)
        return decoded.reels[reelId] ?? decoded.reelsMedia.first
    }

    func reelsMedia(reelIds _: [String]) async throws -> [String: InstagramReel] {
        [:]
    }

    public func userInfo(uid: String) async throws -> InstagramUserInfoResponse {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        let data = try await profileQuery(credentials: credentials, identifier: uid)
        let decoded = try JSONDecoder().decode(InstagramProfileQueryResponse.self, from: data)
        guard let user = decoded.data.user else { throw SourceError.invalidResponse }
        return InstagramUserInfoResponse(user: user, status: "ok")
    }

    public func userPostsPage(uid: String, cursor: String?, count: Int = 12) async throws -> NetworkProfilePostsPage {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return NetworkProfilePostsPage(posts: [], nextCursor: nil, hasMore: false)
        }
        let data = try await profileQuery(credentials: credentials, identifier: trimmed, posts: true, cursor: cursor, count: count)
        let decoded = try JSONDecoder().decode(InstagramProfilePostsResponse.self, from: data).data.connection
        guard !decoded.pageInfo.hasNextPage || decoded.pageInfo.endCursor?.isEmpty == false else {
            throw SourceError.serviceError("Instagram's posts page has more posts but no cursor to them.")
        }
        return NetworkProfilePostsPage(
            posts: decoded.edges.compactMap(\.node.profilePost),
            nextCursor: decoded.pageInfo.endCursor,
            hasMore: decoded.pageInfo.hasNextPage,
        )
    }

    /// Accounts matching `query`, as the web client's search box finds them: `PolarisSearchBoxRefetchableQuery`, whose
    /// doc id is in the homepage's bundles. `/web/search/topsearch/` answers `login_required` (observed 2026-11-21).
    public func searchUsers(query: String) async throws -> [InstagramUserInfoResponse.InfoUser] {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        let operation = "PolarisSearchBoxRefetchableQuery"
        guard let docID = try await homepageDocID(credentials: credentials, operation: operation) else {
            throw SourceError.serviceError("Instagram's current page did not include its search.")
        }
        let variables: [String: Any] = [
            "data": [
                "context": "blended",
                "include_reel": "true",
                "query": normalized,
                "rank_token": "",
                "search_session_id": UUID().uuidString.lowercased(),
                "search_surface": "web_top_search",
            ],
            "hasQuery": true,
        ]
        let data = try await graphqlPost(
            credentials: credentials,
            docID: docID,
            variables: variables,
            friendlyName: operation,
            rootFieldName: "xdt_api__v1__fbsearch__topsearch_connection",
            endpoint: "/graphql/query",
        )
        let decoded = try JSONDecoder().decode(InstagramSearchResponse.self, from: data)
        guard let connection = decoded.data?.connection else {
            let messages = decoded.errors?.compactMap(\.message).joined(separator: "; ") ?? ""
            throw SourceError.serviceError("Instagram's search failed: \(messages.isEmpty ? "no results came back" : messages)")
        }
        return connection.users.map(\.user)
    }

    func mediaInfo(mediaId: String) async throws -> InstagramMediaInfoResponse {
        do {
            return try await mediaInfoRequest(mediaId: mediaId)
        } catch {
            let stripped = mediaId.split(separator: "_").first.map(String.init)
            guard let stripped, stripped != mediaId else { throw error }
            return try await mediaInfoRequest(mediaId: stripped)
        }
    }

    private func mediaInfoRequest(mediaId _: String) async throws -> InstagramMediaInfoResponse {
        guard try (credentialStore.loadInstagramCredentials()) != nil else {
            throw SourceError.notConfigured
        }

        throw SourceError.unsupported
    }

    func markStorySeen(mediaItems: [(mediaId: String, ownerId: String, takenAt: Double)]) async throws {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        try await ensureBootstrapped(credentials: credentials)
        for item in mediaItems {
            let variables: [String: Any] = [
                "reelId": item.ownerId,
                "reelMediaId": item.mediaId,
                "reelMediaOwnerId": item.ownerId,
                "reelMediaTakenAt": Int(item.takenAt),
                "viewSeenAt": Int(Date().timeIntervalSince1970),
            ]
            let docID = try await docId(credentials: credentials, command: "story-seen")
            let data = try await graphqlPost(credentials: credentials, docID: docID, variables: variables, friendlyName: operationNames["story-seen"])
            // Instagram answers HTTP 200 with a null root field when it ignores the mutation.
            let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard (response?["data"] as? [String: Any])?["xdt_mark_story_reel_seen"] is [String: Any] else {
                throw SourceError.serviceError("Instagram did not mark the story as seen.")
            }
        }
    }

    func setMediaLiked(mediaId: String, liked: Bool) async throws {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        let command = liked ? "like-story" : "unlike-story"
        let docID = try await docId(credentials: credentials, command: command)
        var input = ["media_id": mediaId]
        if liked {
            input["container_module"] = "story_viewer"
        }
        _ = try await graphqlPost(
            credentials: credentials,
            docID: docID,
            variables: ["input": input],
            friendlyName: operationNames[command],
            rootFieldName: liked ? "xig_media_like" : "xig_media_unlike",
            endpoint: "/graphql/query",
        )
    }

    public func setUserFollowed(userId: String, follow: Bool) async throws {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        let command = follow ? "follow" : "unfollow"
        let docID = try await docId(credentials: credentials, command: command)
        var variables: [String: Any] = ["target_user_id": userId]
        if follow {
            variables["data"] = ["include_follow_friction_check": true]
        }
        _ = try await graphqlPost(
            credentials: credentials,
            docID: docID,
            variables: variables,
            friendlyName: operationNames[command],
            rootFieldName: follow ? "xdt_create_friendship" : "xdt_destroy_friendship",
            endpoint: "/graphql/query",
        )
    }

    public func publishPhotoStory(imageData: Data, width: Int, height: Int, mimeType: String, mentions: [InstagramStoryMentionPlacement] = [], closeFriends: Bool = false) async throws {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }

        try await ensureBootstrapped(credentials: credentials)
        let uploadId = String(Int(Date().timeIntervalSince1970 * 1000))
        let uploadName = "fb_uploader_\(uploadId)"
        let ruploadParams: [String: Any] = [
            "media_type": 1,
            "upload_id": uploadId,
            "upload_media_height": height,
            "upload_media_width": width,
        ]

        var uploadRequest = URLRequest(url: URL(string: "\(Self.uploadBaseURL)/rupload_igphoto/\(uploadName)")!)
        uploadRequest.httpMethod = "POST"
        uploadRequest.httpBody = imageData
        var uploadHeaders = webHeaders(credentials: credentials, referer: Self.baseURL + "/")
        uploadHeaders.removeValue(forKey: "X-IG-WWW-Claim")
        uploadHeaders.removeValue(forKey: "X-Web-Device-Id")
        uploadHeaders["Content-Type"] = "application/octet-stream"
        uploadHeaders["Content-Length"] = String(imageData.count)
        uploadHeaders["Offset"] = "0"
        uploadHeaders["X-Entity-Length"] = String(imageData.count)
        uploadHeaders["X-Entity-Name"] = uploadName
        uploadHeaders["X-Entity-Type"] = mimeType == "image/webp" ? "image/webp" : "image/jpeg"
        uploadHeaders["X-Instagram-Rupload-Params"] = jsonString(ruploadParams)
        uploadRequest.allHTTPHeaderFields = uploadHeaders
        configureRequest(&uploadRequest)

        let (uploadData, uploadHTTP) = try await send(uploadRequest)
        guard (200 ..< 300).contains(uploadHTTP.statusCode) else {
            throw SourceError.serviceError(instagramPublishError(step: "upload", statusCode: uploadHTTP.statusCode, data: uploadData))
        }
        if let response = try? JSONDecoder().decode(InstagramStatusResponse.self, from: uploadData), response.status != "ok" {
            throw SourceError.serviceError(instagramPublishError(step: "upload", statusCode: uploadHTTP.statusCode, data: uploadData))
        }

        var configureFields: [String: String] = [
            "caption": "",
            "configure_mode": "1",
            "share_to_facebook": "",
            "share_to_fb_destination_id": "",
            "share_to_fb_destination_type": "USER",
            "upload_id": uploadId,
            "jazoest": jazoest(csrfToken: credentials.csrfToken),
        ]
        if !mentions.isEmpty {
            configureFields["include_e2ee_mentioned_user_list"] = "1"
            configureFields["reel_mentions"] = reelMentionsJSONString(mentions)
        }
        if closeFriends {
            configureFields["audience"] = "besties"
        }
        let body = formURLEncoded(configureFields)

        var storyConfigureRequest = URLRequest(url: URL(string: "\(Self.baseURL)/api/v1/media/configure_to_story/")!)
        storyConfigureRequest.httpMethod = "POST"
        storyConfigureRequest.httpBody = body.data(using: .utf8)
        var configureHeaders = webHeaders(credentials: credentials, referer: Self.baseURL + "/")
        configureHeaders["Content-Type"] = "application/x-www-form-urlencoded"
        storyConfigureRequest.allHTTPHeaderFields = configureHeaders
        configureRequest(&storyConfigureRequest)

        let (configureData, configureHTTP) = try await send(storyConfigureRequest)
        guard (200 ..< 300).contains(configureHTTP.statusCode) else {
            throw SourceError.serviceError(instagramPublishError(step: "configure", statusCode: configureHTTP.statusCode, data: configureData))
        }
        if let response = try? JSONDecoder().decode(InstagramStatusResponse.self, from: configureData), response.status != "ok" {
            throw SourceError.serviceError(instagramPublishError(step: "configure", statusCode: configureHTTP.statusCode, data: configureData))
        }
    }

    /// Who viewed one of the viewer's own stories, as the web client lists them (`fetchReelsViewers`, through
    /// `PolarisInstapi.apiPost`): `include_blacklist_sample`, and `max_id` from the last page for the next.
    /// Validated with `scripts/instagram-web-client.py story-viewers`.
    public func storyViewers(mediaId: String, maxID: String?) async throws -> InstagramStoryViewersPage {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }
        let pk = mediaId.split(separator: "_").first.map(String.init) ?? mediaId
        var fields = ["include_blacklist_sample": "true"]
        if let maxID { fields["max_id"] = maxID }
        let data = try await webJSONRequest(
            credentials: credentials,
            method: "POST",
            path: "/api/v1/media/\(pk)/list_reel_media_viewer/",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: formURLEncoded(fields).data(using: .utf8),
        )
        let decoded = try JSONDecoder().decode(InstagramStoryViewersResponse.self, from: data)
        return InstagramStoryViewersPage(
            viewers: (decoded.viewers ?? []).map {
                InstagramStoryViewer(
                    id: $0.user.pk,
                    username: $0.user.username,
                    fullName: $0.user.fullName.flatMap { $0.isEmpty ? nil : $0 },
                    avatarURL: $0.user.profilePicURL.flatMap(URL.init),
                    hasLiked: $0.hasLiked ?? false,
                )
            },
            nextMaxID: decoded.nextMaxID,
            totalCount: decoded.totalViewerCount,
        )
    }

    public func deleteStory(mediaId: String, isVideo: Bool) async throws {
        guard let credentials = try credentialStore.loadInstagramCredentials() else {
            throw SourceError.notConfigured
        }
        // The web Relay delete mutation returns "Not Logged In"; the mobile REST endpoint accepts an IGT bearer token.
        let fullMediaId = mediaId.contains("_") ? mediaId : "\(mediaId)_\(credentials.dsUserId)"
        let mediaType = isVideo ? "VIDEO" : "PHOTO"
        var request = URLRequest(url: URL(string: "\(Self.uploadBaseURL)/api/v1/media/\(fullMediaId)/delete/?media_type=\(mediaType)")!)
        request.httpMethod = "POST"
        request.httpBody = formURLEncoded(["media_id": fullMediaId]).data(using: .utf8)
        request.allHTTPHeaderFields = [
            "Authorization": instagramAuthorizationHeader(credentials: credentials),
            "User-Agent": Self.webUserAgent,
            "X-IG-App-ID": "567067343352427",
            "Content-Type": "application/x-www-form-urlencoded",
        ]
        configureRequest(&request)

        let (data, http) = try await send(request)
        guard (200 ..< 300).contains(http.statusCode),
              let result = try? JSONDecoder().decode(InstagramDeleteMediaResponse.self, from: data),
              result.status == "ok", result.didDelete == true
        else {
            throw SourceError.serviceError(instagramPublishError(step: "delete", statusCode: http.statusCode, data: data))
        }
    }

    private func instagramPublishError(step: String, statusCode: Int, data: Data) -> String {
        let responseMessage = (try? JSONDecoder().decode(InstagramErrorResponse.self, from: data))?.message
        if let responseMessage, !responseMessage.isEmpty {
            return "Instagram story \(step) failed (HTTP \(statusCode)): \(responseMessage)"
        }
        let responseStatus = (try? JSONDecoder().decode(InstagramErrorResponse.self, from: data))?.status
        if let responseStatus, !responseStatus.isEmpty, responseStatus != "ok" {
            return "Instagram story \(step) failed (HTTP \(statusCode)): \(responseStatus)"
        }
        return "Instagram story \(step) failed (HTTP \(statusCode))."
    }

    private func reelMentionPayload(from mention: InstagramStoryMentionPlacement) -> [String: Any] {
        [
            "user_id": mention.userId,
            "username": mention.username,
            "x": mention.x,
            "y": mention.y,
            "z": 0,
            "width": mention.width,
            "height": mention.height,
            "rotation": mention.rotation,
        ]
    }

    private func reelMentionsJSONString(_ mentions: [InstagramStoryMentionPlacement]) -> String {
        let payload = mentions.map(reelMentionPayload(from:))
        guard let data = try? JSONSerialization.data(withJSONObject: payload), let string = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return string
    }
}

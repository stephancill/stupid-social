import Foundation
import Synchronization

/// The session cookies www.linkedin.com's web client sends, from the web login (`LinkedInLoginWebView`).
public struct LinkedInCredentials: Codable, Equatable, Sendable {
    /// The `li_at` session cookie.
    public let liAt: String
    /// The `JSESSIONID` cookie without its quotes; it doubles as the `csrf-token` header.
    public let jsessionId: String

    public init(liAt: String, jsessionId: String) {
        self.liAt = liAt
        self.jsessionId = jsessionId.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// The session in a web login's cookies. LinkedIn sets `JSESSIONID` before login too; `li_at` only once signed in.
    public init?(cookies: [HTTPCookie]) {
        let values = Dictionary(
            cookies.filter { $0.domain.hasSuffix("linkedin.com") }.map { ($0.name, $0.value) },
            uniquingKeysWith: { _, latest in latest },
        )
        guard let liAt = values["li_at"], !liAt.isEmpty, let session = values["JSESSIONID"], !session.isEmpty else { return nil }
        self.init(liAt: liAt, jsessionId: session)
    }
}

/// The signed-in member.
public struct LinkedInMe: Sendable {
    /// `urn:li:fsd_profile:<id>`, which is also the messaging mailbox.
    public let profileUrn: String
    public let publicIdentifier: String?
    public let name: String
    public let avatarURL: URL?
}

enum LinkedInError: LocalizedError {
    case http(status: Int)
    case graphQL(String)

    var errorDescription: String? {
        switch self {
        case let .http(status): "LinkedIn answered \(status)."
        case let .graphQL(message): "LinkedIn: \(message)"
        }
    }
}

/// LinkedIn's Voyager API as www.linkedin.com's web client calls it: the `li_at` and `JSESSIONID` cookies, the
/// JSESSIONID again as `csrf-token`, Rest.li protocol 2.0 and the login page's user agent (validated with
/// `scripts/linkedin-web-client.py`, observed 2026-11-09). Notifications are Voyager REST; messaging is the messenger
/// SDK's GraphQL queries and Rest.li actions.
public final class LinkedInClient: @unchecked Sendable {
    static let baseURL = URL(string: "https://www.linkedin.com")!
    /// iPhone Safari's, sent by the login page (`LinkedInLoginWebView`) too, so the session is only ever used by the
    /// browser it was created in.
    public static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    static let normalizedJSON = "application/vnd.linkedin.normalized+json+2.1"

    /// Messaging SDK query ids, from the web bundle (`kind:"query",id:"messengerMessages.<hash>"`, observed 2026-11-09).
    enum Query {
        /// (query, count, mailboxUrn, nextCursor?): one category of the inbox, newest first.
        static let conversationsByCategory = "messengerConversations.9501074288a12f3ae9e3c7ea243bccbf"
        /// (messengerConversationsId, count).
        static let conversationById = "messengerConversations.fb3eab135970d880d59c5fad1bc695f9"
        /// (conversationUrn): the newest messages, newest first.
        static let messagesSync = "messengerMessages.5846eeb71c981f11e0134cb6626cc314"
        /// (deliveredAt, conversationUrn, countBefore, countAfter): the messages before a time, oldest first.
        static let messagesByTimestamp = "messengerMessages.d8ea76885a52fd5dc5c317078ab7c977"
        /// (conversationUrn): each other participant's latest seen message (`get-seen-receipts-by-conversation`,
        /// observed 2026-12-18).
        static let seenReceipts = "messengerSeenReceipts.cf8308879a4c9fda117866cac4d163ea"
    }

    static let notificationsDecoration = "com.linkedin.voyager.dash.deco.identity.notifications.CardsCollectionWithInjectionsNoPills-25"
    static let primaryInbox = "(predicateUnions:List((conversationCategoryPredicate:(category:PRIMARY_INBOX))))"
    static let archive = "(predicateUnions:List((conversationCategoryPredicate:(category:ARCHIVE))))"

    private let credentialStore: KeychainCredentialStore
    private let session: URLSession
    private let cachedMe = Mutex<LinkedInMe?>(nil)

    public init(credentialStore: KeychainCredentialStore, session: URLSession = .shared) {
        self.credentialStore = credentialStore
        self.session = session
    }

    func credentials() throws -> LinkedInCredentials {
        guard let credentials = try credentialStore.loadLinkedInCredentials(), !credentials.liAt.isEmpty else { throw SourceError.notConfigured }
        return credentials
    }

    // MARK: Profile

    /// The signed-in member, which also checks the cookies. Kept after the first answer, as it doesn't change.
    public func me(credentials: LinkedInCredentials? = nil) async throws -> LinkedInMe {
        if credentials == nil, let cached = cachedMe.withLock({ $0 }) { return cached }
        let data = try await send("GET", "/voyager/api/me", accept: Self.normalizedJSON, credentials: credentials)
        let me = try LinkedInParser.me(from: data)
        cachedMe.withLock { $0 = me }
        return me
    }

    // MARK: Notifications

    /// The Notifications tab's cards, newest first. Reading them doesn't mark them seen.
    func notificationCards(count: Int = 20) async throws -> [LinkedInNotificationCard] {
        let data = try await send(
            "GET",
            "/voyager/api/voyagerIdentityDashNotificationCards",
            query: "decorationId=\(Self.notificationsDecoration)&count=\(count)&q=filterVanityName&start=0",
            accept: Self.normalizedJSON,
        )
        return try LinkedInParser.notificationCards(from: data)
    }

    // MARK: Messaging reads

    /// One page of the primary inbox, newest first, and the cursor to the next.
    /// `archived` reads LinkedIn's archive instead.
    func conversations(cursor: String? = nil, archived: Bool = false) async throws -> (conversations: [LinkedInConversation], nextCursor: String?) {
        let mailbox = try await me().profileUrn
        let anchor = cursor.map { ",nextCursor:\($0)" } ?? ""
        let response: LinkedInGraphQL<LinkedInConversationsData> = try await graphQL(
            Query.conversationsByCategory,
            variables: "(query:\(archived ? Self.archive : Self.primaryInbox),count:20,mailboxUrn:\(Self.restli(mailbox))\(anchor))",
        )
        let page = response.data.messengerConversationsByCategoryQuery
        return (page.elements, page.metadata?.nextCursor)
    }

    func conversation(urn: String) async throws -> LinkedInConversation {
        let response: LinkedInGraphQL<LinkedInConversationData> = try await graphQL(
            Query.conversationById,
            variables: "(messengerConversationsId:\(Self.restli(urn)),count:1)",
        )
        return response.data.messengerConversationsById
    }

    /// The newest messages, newest first.
    func messages(conversationUrn: String) async throws -> [LinkedInMessage] {
        let response: LinkedInGraphQL<LinkedInMessagesSyncData> = try await graphQL(
            Query.messagesSync,
            variables: "(conversationUrn:\(Self.restli(conversationUrn)))",
        )
        return response.data.messengerMessagesBySyncToken.elements
    }

    /// Up to `count` messages delivered before `before`, oldest first; `hasMore` is false at the conversation's start.
    func messages(conversationUrn: String, before: Date, count: Int = 20) async throws -> (messages: [LinkedInMessage], hasMore: Bool) {
        let response: LinkedInGraphQL<LinkedInMessagesByTimeData> = try await graphQL(
            Query.messagesByTimestamp,
            variables: "(deliveredAt:\(Self.milliseconds(before)),conversationUrn:\(Self.restli(conversationUrn)),countBefore:\(count),countAfter:0)",
        )
        let page = response.data.messengerMessagesByAnchorTimestamp
        return (page.elements, page.metadata?.prevCursor != nil && !page.elements.isEmpty)
    }

    /// Each other participant's latest seen message. Empty when the viewer has read receipts turned off.
    func seenReceipts(conversationUrn: String) async throws -> [LinkedInSeenReceipt] {
        let response: LinkedInGraphQL<LinkedInSeenReceiptsData> = try await graphQL(
            Query.seenReceipts,
            variables: "(conversationUrn:\(Self.restli(conversationUrn)))",
        )
        return response.data.messengerSeenReceiptsByConversation.elements
    }

    // MARK: Messaging writes

    /// Sends text with its mentions and an uploaded file or voice message, quoting `replyTo` in full as the web
    /// composer does (`repliedMessageContent`).
    func send(conversationUrn: String, text: String, mentions: [LinkedInMention] = [], attachment: LinkedInOutgoingMedia? = nil, replyTo: LinkedInMessage?) async throws -> LinkedInSentMessage {
        let mailbox = try await me().profileUrn
        var render: [[String: Any]] = []
        if let attachment {
            render.append(attachment.renderContent)
        }
        if let replyTo {
            render.append(["repliedMessageContent": [
                "originalSenderUrn": replyTo.sender.entityUrn,
                "originalSendAt": Self.milliseconds(replyTo.deliveredAt),
                "originalMessageUrn": replyTo.entityUrn,
                "messageBody": ["text": replyTo.body?.text ?? "", "attributes": [] as [Any]],
            ]])
        }
        let body: [String: Any] = [
            "message": [
                "body": ["attributes": mentions.map(\.attribute), "text": text],
                "renderContentUnions": render,
                "conversationUrn": conversationUrn,
                "originToken": UUID().uuidString.lowercased(),
            ],
            "mailboxUrn": mailbox,
            "trackingId": Self.trackingId(),
            "dedupeByClientGeneratedToken": false,
        ]
        let data = try await send("POST", "/voyager/api/voyagerMessagingDashMessengerMessages", query: "action=createMessage", body: body)
        do {
            return try JSONDecoder().decode(LinkedInSentResponse.self, from: data).value
        } catch {
            throw SourceError.invalidResponse
        }
    }

    func setReaction(messageUrn: String, emoji: String, remove: Bool) async throws {
        _ = try await send(
            "POST", "/voyager/api/voyagerMessagingDashMessengerMessages",
            query: "action=\(remove ? "unreactWithEmoji" : "reactWithEmoji")",
            body: ["messageUrn": messageUrn, "emoji": emoji],
        )
    }

    func edit(messageUrn: String, text: String, mentions: [LinkedInMention] = []) async throws {
        _ = try await send(
            "POST", "/voyager/api/voyagerMessagingDashMessengerMessages/\(Self.restli(messageUrn))",
            body: ["patch": ["$set": ["body": ["attributes": mentions.map(\.attribute), "text": text]]]],
        )
    }

    /// Unsends the message for everyone; it stays in the history as `RECALLED`.
    func recall(messageUrn: String) async throws {
        _ = try await send("POST", "/voyager/api/voyagerMessagingDashMessengerMessages", query: "action=recall", body: ["messageUrn": messageUrn])
    }

    /// LinkedIn keeps read state per conversation, not per message.
    func setRead(conversationUrn: String, read: Bool = true) async throws {
        _ = try await send(
            "POST", "/voyager/api/voyagerMessagingDashMessengerConversations",
            query: "ids=List(\(Self.restli(conversationUrn)))",
            body: ["entities": [conversationUrn: ["patch": ["$set": ["read": read]]]]],
        )
    }

    func sendTyping(conversationUrn: String) async throws {
        _ = try await send("POST", "/voyager/api/voyagerMessagingDashMessengerConversations", query: "action=typing", body: ["conversationUrn": conversationUrn])
    }

    /// `MUTE` stops the conversation's notifications; `ACTIVE` turns them back on (the web client's Mute, observed
    /// 2026-12-18).
    func setMuted(conversationUrn: String, muted: Bool) async throws {
        _ = try await send(
            "POST", "/voyager/api/voyagerMessagingDashMessengerConversations/\(Self.restli(conversationUrn))",
            body: ["patch": ["$set": ["notificationStatus": muted ? "MUTE" : "ACTIVE"]]],
        )
    }

    /// Files the conversation under LinkedIn's archive, or takes it out (the web client's Archive, observed 2026-12-18).
    func setArchived(conversationUrn: String, archived: Bool) async throws {
        _ = try await send(
            "POST", "/voyager/api/voyagerMessagingDashMessengerConversations",
            query: "action=\(archived ? "addCategory" : "removeCategory")",
            body: ["conversationUrns": [conversationUrn], "category": "ARCHIVE"],
        )
    }

    // MARK: Media

    /// What LinkedIn ingests a message's file as: the web composer's photo, video and file attachments, and the
    /// apps' voice messages (`VOICE_MESSAGE`, whose asset a message sends as `audio`).
    enum UploadKind: String {
        case photo = "MESSAGING_PHOTO_ATTACHMENT"
        case video = "MESSAGING_VIDEO_ATTACHMENT"
        case file = "MESSAGING_FILE_ATTACHMENT"
        case voice = "VOICE_MESSAGE"
    }

    /// The web composer refuses files over 20 MB.
    static let maxUploadBytes = 20 * 1024 * 1024

    /// Uploads a file and returns its asset urn, which a message then names: `voyagerVideoDashMediaUploadMetadata`
    /// answers a single upload URL with headers to send with it, and a `PUT` of the bytes answers 201 (observed
    /// 2026-12-18, `SINGLE` up to the 20 MB limit for every kind).
    func upload(_ data: Data, filename: String, mimeType: String, kind: UploadKind) async throws -> String {
        guard data.count <= Self.maxUploadBytes else { throw SourceError.serviceError("LinkedIn takes files up to 20 MB.") }
        let response = try await send(
            "POST", "/voyager/api/voyagerVideoDashMediaUploadMetadata", query: "action=upload",
            body: ["mediaUploadType": kind.rawValue, "fileSize": data.count, "filename": filename],
            contentType: "application/json; charset=UTF-8",
        )
        let metadata: LinkedInUploadMetadata
        do {
            metadata = try JSONDecoder().decode(LinkedInUploadMetadataResponse.self, from: response).value
        } catch {
            throw SourceError.invalidResponse
        }
        guard metadata.type == "SINGLE", let uploadURL = metadata.singleUploadUrl else {
            throw SourceError.serviceError("LinkedIn asked for an upload this app doesn't make.")
        }
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "PUT"
        request.httpShouldHandleCookies = false
        for (name, value) in try Self.headers(credentials: credentials(), accept: "*/*") {
            request.setValue(value, forHTTPHeaderField: name)
        }
        for (name, value) in metadata.singleUploadHeaders ?? [:] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        let (_, uploadResponse) = try await session.upload(for: request, from: data, delegate: LinkedInNoRedirects.shared)
        let status = (uploadResponse as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else { throw LinkedInError.http(status: status) }
        return metadata.urn
    }

    /// A message's file from `www.linkedin.com/dms/…`, which needs the session; its MIME type when LinkedIn names it.
    func download(_ url: URL) async throws -> (Data, String?) {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        for (name, value) in try Self.headers(credentials: credentials(), accept: "*/*") {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await session.data(for: request, delegate: LinkedInNoRedirects.shared)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200 ..< 300:
            return (data, response.mimeType)
        case 300 ..< 400, 401:
            throw SourceError.notConfigured
        default:
            throw LinkedInError.http(status: status)
        }
    }

    // MARK: Realtime

    /// The messaging topics' realtime decorations, from the web client's `x-li-query-map` header (observed
    /// 2026-11-09): LinkedIn decorates each event with the named GraphQL query before sending it.
    static let realtimeQueryMap: [String: String] = {
        let decorations = [
            "conversations": "f855048b390b286e513d7b23c59efee3",
            "conversationDeletes": "282abe5fa1a242cb76825c32dbbfaede",
            "messageReactionSummaries": "85ff5a1aabf7c52f40aa85ccc84e3bf5",
            "messageSeenReceipts": "e23d3971dc83a115b03584cf2381256c",
            "messages": "db0f1d3f53747f49f3fd87b139df9eda",
            "typingIndicators": "234ce03cd062b2438dae060ca854a6d2",
        ]
        var map: [String: String] = [:]
        for (topic, hash) in decorations {
            let query = "voyagerMessagingDashMessengerRealtimeDecoration.\(hash)"
            map["\(topic)Topic"] = query
            map["\(topic)BroadcastTopic"] = query
        }
        return map
    }()

    /// Opens `/realtime/connect`, LinkedIn's server-sent event stream for the signed-in member (probe `stream`).
    /// Without `mpName` in `x-li-track` it answers 400; a signed-out session redirects like other calls.
    func realtimeStream(sessionId: String) async throws -> URLSession.AsyncBytes {
        let credentials = try credentials()
        var request = URLRequest(url: URL(string: "/realtime/connect?rc=1", relativeTo: Self.baseURL)!)
        request.httpShouldHandleCookies = false
        request.timeoutInterval = .infinity
        for (name, value) in Self.headers(credentials: credentials, accept: "text/event-stream") {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let queryMap = Self.realtimeQueryMap.mapValues { ["queryId": $0, "variables": [String: String](), "extensions": [String: String]()] }
        let headers: [String: Any] = [
            "x-li-query-map": ["topicToGraphQLQueryParams": queryMap],
            "x-li-track": ["clientVersion": "1.13.47699", "mpVersion": "1.13.47699", "osName": "web", "mpName": "voyager-web", "deviceFormFactor": "DESKTOP"],
        ]
        for (name, value) in headers {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            request.setValue(String(decoding: data, as: UTF8.self), forHTTPHeaderField: name)
        }
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(Self.normalizedJSON, forHTTPHeaderField: "x-li-accept")
        request.setValue("application/graphql", forHTTPHeaderField: "x-li-query-accept")
        request.setValue(Self.normalizedJSON, forHTTPHeaderField: "x-li-recipe-accept")
        request.setValue(sessionId, forHTTPHeaderField: "x-li-realtime-session")
        let (bytes, response) = try await session.bytes(for: request, delegate: LinkedInNoRedirects.shared)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200 ..< 300:
            return bytes
        case 300 ..< 400, 401:
            throw SourceError.notConfigured
        default:
            throw LinkedInError.http(status: status)
        }
    }

    // MARK: Transport

    private func graphQL<T: Decodable>(_ queryId: String, variables: String) async throws -> T {
        let data = try await send(
            "GET", "/voyager/api/voyagerMessagingGraphQL/graphql",
            query: "queryId=\(queryId)&variables=\(variables)",
            accept: "application/graphql",
        )
        if let errors = try? JSONDecoder().decode(LinkedInGraphQLErrors.self, from: data), let first = errors.errors?.first {
            throw LinkedInError.graphQL(first.message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw SourceError.invalidResponse
        }
    }

    /// `query` is already percent-encoded. A signed-out session redirects to the login page, which is not followed.
    private func send(_ method: String, _ path: String, query: String? = nil, accept: String = "application/json", body: [String: Any]? = nil, contentType: String = "text/plain;charset=UTF-8", credentials: LinkedInCredentials? = nil) async throws -> Data {
        let credentials = try credentials ?? self.credentials()
        var components = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = path
        components.percentEncodedQuery = query
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        for (name, value) in Self.headers(credentials: credentials, accept: accept) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request, delegate: LinkedInNoRedirects.shared)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200 ..< 300:
            return data
        case 300 ..< 400, 401:
            throw SourceError.notConfigured
        default:
            throw LinkedInError.http(status: status)
        }
    }

    static func headers(credentials: LinkedInCredentials, accept: String) -> [String: String] {
        [
            "Cookie": "li_at=\(credentials.liAt); JSESSIONID=\"\(credentials.jsessionId)\"",
            "csrf-token": credentials.jsessionId,
            "Accept": accept,
            "x-restli-protocol-version": "2.0.0",
            "x-li-lang": "en_US",
            "User-Agent": userAgent,
        ]
    }

    /// A URN as a Rest.li value inside `variables=(…)` or a path: everything but unreserved characters escaped.
    static func restli(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? value
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// 16 random bytes as the web client sends them: each byte as one character.
    static func trackingId() -> String {
        String((0 ..< 16).map { _ in Character(Unicode.Scalar(UInt8.random(in: 0 ... 255))) })
    }
}

/// Stops redirects, so an expired session's redirect to the login page reads as signed out.
private final class LinkedInNoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = LinkedInNoRedirects()

    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest) async -> URLRequest? {
        nil
    }
}

import Foundation
import StupidSocialPush

public struct ApronSession: Sendable {
    public let serverURL: URL
    public let connection: ApronConnection
    public let server: ApronServerInfo
    public let you: ApronUser
    /// The server issued or rotated a bearer token during this sign-in (§3.2.1).
    let issuedToken: Bool

    /// The server's title from its latest `server` frame, or its host (§3.1).
    @MainActor public var serverTitle: String {
        (connection.server ?? server).displayTitle(serverURL: serverURL)
    }
}

/// Owns the user's Apron server list and opens authenticated connections to them.
@MainActor
public final class ApronService {
    private let accountStore: AccountStore
    private let keychainStore: KeychainCredentialStore
    private let agent: String
    private var sharedSessions: [URL: ApronSession] = [:]
    private var pendingSessions: [URL: Task<ApronSession, Error>] = [:]
    /// Custom emoji catalogs by `catalog_url`, which a server changes whenever the catalog changes (`ext:emoji`).
    private var emojiCatalogs: [URL: Task<[String: ChatCustomEmoji], Error>] = [:]
    public let readStore: ApronReadStore
    public let reactionStore = ApronReactionStore()
    public let removedUsers = ApronRemovedUserStore()
    public let draftStore = ChatDraftStore()
    public let push: ApronPushService
    /// The servers last seen in the account store, to notice ones added or removed on another device.
    private var knownServers: Set<URL>

    public init(
        accountStore: AccountStore,
        keychainStore: KeychainCredentialStore,
        readStore: ApronReadStore = ApronReadStore(),
        push: ApronPushService = ApronPushService(),
    ) {
        self.push = push
        self.accountStore = accountStore
        self.keychainStore = keychainStore
        self.readStore = readStore
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        agent = "stupid-social/\(version)"
        knownServers = []
        knownServers = Set(servers.map(\.serverURL))
        NotificationCenter.default.addObserver(forName: AccountStore.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.applyServerChanges() else { return }
                NotificationCenter.default.post(name: ApronLiveFeed.serversDidChangeNotification, object: nil)
            }
        }
    }

    /// Drops what this device kept for servers removed, here or on another device. A server added on another
    /// device signs in on first use, with the token from the iCloud Keychain when there is one.
    private func applyServerChanges() -> Bool {
        let current = Set(servers.map(\.serverURL))
        guard current != knownServers else { return false }
        for removed in knownServers.subtracting(current) {
            forgetServer(removed)
        }
        knownServers = current
        return true
    }

    /// Apron accounts, one per server, with what each server said at this device's last sign-in.
    public var servers: [ApronServerMetadata] {
        accountStore.accounts(network: .apron).compactMap { account in
            guard let serverURL = account.serverURL else { return nil }
            return ApronServerMetadata(
                serverURL: serverURL,
                requestedName: account.preferences.apronRequestedName,
                info: accountStore.apronInfo(id: account.id),
                status: accountStore.status(id: account.id) ?? .valid,
            )
        }
    }

    public func server(for serverURL: URL) -> ApronServerMetadata? {
        servers.first { $0.serverURL == serverURL }
    }

    public func hasToken(serverURL: URL) -> Bool {
        ((try? keychainStore.loadApronToken(serverURL: serverURL)) ?? nil) != nil
    }

    /// Accepts `server.apron.chat`, `https://…`, or `wss://…` and returns a WebSocket URL.
    public static func normalizeServerURL(_ input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            text = "wss://\(text)"
        }
        guard var components = URLComponents(string: text), components.host?.isEmpty == false else { return nil }
        switch components.scheme?.lowercased() {
        case "wss", "https": components.scheme = "wss"
        case "ws", "http": components.scheme = "ws"
        default: return nil
        }
        if components.path.isEmpty {
            components.path = "/"
        }
        return components.url
    }

    /// Connects and signs in, then records the server. Throws without saving if sign-in fails.
    public func addServer(input: String, token: String?, name: String?) async throws -> ApronServerMetadata {
        guard let serverURL = Self.normalizeServerURL(input) else { throw ApronError.invalidURL }
        let token = token?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let session = try await signIn(serverURL: serverURL, token: token, requestedName: name)
        session.connection.close()
        return try saveSignIn(session, token: token, requestedName: name)
    }

    /// The server's `server` frame, read on a connection that signs nothing in, to show how it lets users sign in.
    public func serverPreview(input: String) async throws -> ApronServerPreview {
        guard let serverURL = Self.normalizeServerURL(input) else { throw ApronError.invalidURL }
        let connection = ApronConnection(url: serverURL)
        defer { connection.close() }
        return try await ApronServerPreview(serverURL: serverURL, server: connection.connect())
    }

    /// Signs in on the server's passkey page (§4.10.1) or external sign-in page (§4.12), then records the server.
    /// `openPage` shows the authorization URL in a sign-in session and returns the URL it redirected to. A new
    /// account's passkey is added to the guest the begin's connection signed in, so only that connection can
    /// finish it, and it stays open (and pinging) meanwhile. Any other code finishes on a new connection: servers
    /// close one that hasn't signed in (the demo after 30 s), sooner than most people get through the page.
    public func signInOnPage(
        serverURL: URL,
        method: ApronSignInMethod,
        requestedName: String?,
        openPage: @MainActor (URL) async throws -> URL,
    ) async throws -> ApronServerMetadata {
        let requestedName = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let connection = ApronConnection(url: serverURL)
        defer { connection.close() }
        var server = try await connection.connect()
        var signedInAsGuest = false
        var begin: ApronAuthParams
        var finish: ApronAuthParams
        switch method {
        case .passkey, .createPasskey:
            let action = method == .createPasskey ? "register" : "login"
            // Servers that let guests register (aprond) take a registration only from a guest, who becomes the
            // account; others (the demo) take it either way (`scripts/apron-web-client.py auth-begin --guest`).
            if method == .createPasskey, server.acceptedSchemes.contains("guest") {
                _ = try await connection.request("auth", params: ApronAuthParams(scheme: "guest", name: requestedName, agent: agent), as: ApronAuthResult.self)
                signedInAsGuest = true
            }
            begin = ApronAuthParams(scheme: "webauthn", name: requestedName, agent: agent, action: action, step: "begin")
            finish = ApronAuthParams(scheme: "webauthn", agent: agent, action: action, step: "finish")
        case let .external(option):
            begin = ApronAuthParams(scheme: "external", name: requestedName, agent: agent)
            begin.ext = option.map { .init(authExternal: .init(prefer: $0.id)) }
            finish = ApronAuthParams(scheme: "external", agent: agent)
        case .token, .guest:
            preconditionFailure("\(method) signs in without a page")
        }
        let started = try await connection.request("auth", params: begin, as: ApronAuthResult.self)
        // The app is on no server's domain, so a begin without a page can't go on (recipes/native_passkeys.md).
        guard let page = started.external else { throw ApronError.noSignInPage }
        let request = try ApronPageSignIn(pageURL: page.url, serverURL: serverURL)
        let callbackURL = try await openPage(request.authorizationURL)
        finish.code = try request.code(from: callbackURL)
        finish.codeVerifier = request.codeVerifier
        finish.redirectURI = ApronPageSignIn.redirectURI
        finish.clientId = ApronPageSignIn.clientId
        var finisher = connection
        if !signedInAsGuest {
            connection.close()
            finisher = ApronConnection(url: serverURL)
            server = try await finisher.connect()
        }
        defer { finisher.close() }
        let result = try await finisher.request("auth", params: finish, as: ApronAuthResult.self)
        guard let you = result.you, let token = result.token else {
            throw ApronError.rpc(code: ApronError.deniedCode, message: "The server did not sign you in.")
        }
        _ = try keychainStore.saveApronToken(token, serverURL: serverURL)
        let session = ApronSession(serverURL: serverURL, connection: finisher, server: server, you: you, issuedToken: true)
        let metadata = try saveSignIn(session, token: nil, requestedName: requestedName ?? self.server(for: serverURL)?.requestedName)
        // Connections signed in before use the earlier identity; the next use signs in with the new token.
        closeSessions(for: serverURL)
        return metadata
    }

    public func updateToken(serverURL: URL, token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        let requestedName = server(for: serverURL)?.requestedName
        let session = try await signIn(serverURL: serverURL, token: token, requestedName: requestedName)
        session.connection.close()
        _ = try saveSignIn(session, token: token, requestedName: requestedName)
        // Reconnect with the new token on next use.
        closeSessions(for: serverURL)
    }

    /// Whether the server's read cursor is the truth for this session: it relays `activity`, hasn't said it keeps
    /// no cursors, and the user has a stable identity (a token). Guests become a new user on every connection.
    public func serverTracksCursors(_ session: ApronSession) -> Bool {
        session.server.has("activity") && session.server.ext?.readCursorsDisabled != true && hasToken(serverURL: session.serverURL)
    }

    /// Posts text to a room, as a reply to `replyTo` when given, such as from a notification's Reply action, then
    /// marks the room read up to the sent message: answering a message means it was read. The message was sent
    /// either way, so a read mark that fails isn't thrown.
    public func send(text: String, serverURL: URL, roomId: String, replyTo: String?) async throws {
        let session = try await session(serverURL: serverURL)
        let sent = try await session.connection.post(method: "message", roomId: roomId, body: ApronMessageBody(text: text), replyTo: replyTo)
        guard let messageId = sent.messageId, let id = Int64(messageId) else { return }
        if session.server.has("activity") {
            do {
                try await session.connection.markRead(roomId: roomId, messageId: messageId)
            } catch {
                return
            }
        }
        readStore.markRead(id, serverURL: serverURL, roomId: roomId, serverTracksCursors: serverTracksCursors(session))
    }

    /// Whether the server pushes to this account, so notification settings apply.
    public func offersPush(_ session: ApronSession) -> Bool {
        ApronPushService.offersPush(session, isSignedIn: hasToken(serverURL: session.serverURL))
    }

    /// Turns push for one server on or off on this device.
    public func setPushEnabled(_ enabled: Bool, serverURL: URL) async {
        push.setEnabled(enabled, serverURL: serverURL)
        guard let session = try? await session(serverURL: serverURL) else { return }
        if enabled {
            if offersPush(session) {
                await push.register(session: session)
            }
        } else {
            await push.unregister(serverURL: serverURL, connection: session.connection)
        }
    }

    public func removeServer(serverURL: URL) {
        forgetServer(serverURL)
        knownServers.remove(serverURL)
        try? keychainStore.deleteApronToken(serverURL: serverURL)
        accountStore.remove(id: Account.apronId(serverURL: serverURL))
    }

    /// Drops a server and what this device kept for it. The token is the Keychain's to sync.
    private func forgetServer(_ serverURL: URL) {
        // Unregisters push on the open connection before closing it, so the server stops pushing (§4.9.1).
        let connection = sharedSessions.removeValue(forKey: serverURL)?.connection
        Task { [push] in
            await push.unregister(serverURL: serverURL, connection: connection)
            connection?.close()
        }
        closeSessions(for: serverURL)
        readStore.removeServer(serverURL)
        reactionStore.removeServer(serverURL)
        removedUsers.removeServer(serverURL)
        try? ChatKit.store.removeAll(accountId: Account.apronId(serverURL: serverURL))
        draftStore.removeDrafts(keyPrefix: "\(Account.apronId(serverURL: serverURL))|")
    }

    /// The app's one signed-in connection to a saved server, opened on first use and shared by the feed,
    /// live updates and chat. Servers may limit connections per account, so nothing else opens its own.
    /// Callers observe it and remove their observers when done; only `closeSessions` closes it.
    public func session(serverURL: URL) async throws -> ApronSession {
        if let shared = sharedSessions[serverURL], shared.connection.isOpen {
            return shared
        }
        if let pending = pendingSessions[serverURL] {
            return try await pending.value
        }
        let task = Task {
            do {
                let session = try await open(serverURL: serverURL)
                // Shared here rather than by the caller, so `closeSessions` always finds it pending or shared.
                try Task.checkCancellation()
                share(session)
                pendingSessions[serverURL] = nil
                return session
            } catch {
                // Cancelled by `closeSessions`, which already removed it; a newer one may be pending.
                if Task.isCancelled { throw CancellationError() }
                pendingSessions[serverURL] = nil
                throw error
            }
        }
        pendingSessions[serverURL] = task
        return try await task.value
    }

    private func share(_ session: ApronSession) {
        let serverURL = session.serverURL
        sharedSessions[serverURL] = session
        session.connection.observe(notifications: { [weak self] method, _ in
            // A later `server` frame fully replaces the last one, such as after sign-in (§3.1).
            if method == "server", let server = session.connection.server {
                self?.saveServerInfo(server, you: session.you, serverURL: serverURL)
            }
        }, onClose: { [weak self] _ in
            if self?.sharedSessions[serverURL]?.connection === session.connection {
                self?.sharedSessions[serverURL] = nil
            }
        })
    }

    /// A server's custom emoji catalog, fetched once per `catalog_url`; a failed fetch is tried again next time.
    public func emojiCatalog(url: URL) async throws -> [String: ChatCustomEmoji] {
        if let task = emojiCatalogs[url] {
            return try await task.value
        }
        let task = Task {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            return try ApronEmojiCatalog.parse(data)
        }
        emojiCatalogs[url] = task
        do {
            return try await task.value
        } catch {
            emojiCatalogs[url] = nil
            throw error
        }
    }

    /// Closes shared connections, and ones still opening, such as when the app goes to the background; the next use
    /// reopens them. A server pushes nothing to an account while it has a connection open.
    public func closeSessions(for serverURL: URL? = nil) {
        for (url, task) in pendingSessions where serverURL == nil || url == serverURL {
            pendingSessions[url] = nil
            task.cancel()
        }
        for (url, session) in sharedSessions where serverURL == nil || url == serverURL {
            sharedSessions[url] = nil
            session.connection.close()
        }
    }

    /// Opens a new signed-in connection to a saved server.
    private func open(serverURL: URL) async throws -> ApronSession {
        guard let metadata = server(for: serverURL) else { throw SourceError.notConfigured }
        let token = try keychainStore.loadApronToken(serverURL: serverURL)
        do {
            let session = try await signIn(serverURL: serverURL, token: token, requestedName: metadata.requestedName)
            if Task.isCancelled {
                session.connection.close()
                throw CancellationError()
            }
            _ = try saveSignIn(session, token: nil, requestedName: metadata.requestedName)
            readStore.addOwnUserId(session.you.userId, serverURL: serverURL)
            if ApronPushService.offersPush(session, isSignedIn: token != nil || session.issuedToken) {
                Task { [push] in await push.register(session: session) }
            }
            return session
        } catch let error as ApronError where error.isDenied {
            updateStatus(serverURL: serverURL, status: .invalidCredentials)
            throw error
        }
    }

    private func signIn(serverURL: URL, token: String?, requestedName: String?) async throws -> ApronSession {
        let connection = ApronConnection(url: serverURL)
        do {
            let server = try await connection.connect()
            let scheme: String
            if token != nil, server.acceptedSchemes.contains("token") {
                scheme = "token"
            } else if server.acceptedSchemes.contains("guest") {
                scheme = "guest"
            } else {
                throw ApronError.noUsableAuthScheme(server.auth)
            }
            let result = try await connection.request(
                "auth",
                params: ApronAuthParams(scheme: scheme, token: scheme == "token" ? token : nil, name: requestedName, agent: agent),
                as: ApronAuthResult.self,
            )
            guard let you = result.you else { throw ApronError.rpc(code: ApronError.deniedCode, message: "The server did not sign you in.") }
            if let issued = result.token {
                _ = try keychainStore.saveApronToken(issued, serverURL: serverURL)
            }
            return ApronSession(serverURL: serverURL, connection: connection, server: server, you: you, issuedToken: result.token != nil)
        } catch {
            connection.close()
            throw error
        }
    }

    private func saveSignIn(_ session: ApronSession, token: String?, requestedName: String?) throws -> ApronServerMetadata {
        // A token the server issued during sign-in was already saved and replaces the pasted one.
        if let token, !session.issuedToken {
            _ = try keychainStore.saveApronToken(token, serverURL: session.serverURL)
        }
        // The server may have sent a new `server` frame after sign-in (§3.1).
        let info = ApronSignInInfo(user: session.you, server: session.connection.server ?? session.server)
        let metadata = ApronServerMetadata(serverURL: session.serverURL, requestedName: requestedName, info: info, status: .valid)
        let id = Account.apronId(serverURL: session.serverURL)
        var account = accountStore.account(id: id) ?? Account(id: id, network: .apron, serverURL: session.serverURL)
        account.remoteId = session.you.userId
        account.displayName = session.you.name
        account.preferences.apronRequestedName = requestedName
        accountStore.setApronInfo(info, id: id)
        accountStore.setStatus(.valid, id: id)
        knownServers.insert(session.serverURL)
        accountStore.save(account)
        return metadata
    }

    private func saveServerInfo(_ server: ApronServerInfo, you: ApronUser, serverURL: URL) {
        let id = Account.apronId(serverURL: serverURL)
        guard accountStore.account(id: id) != nil else { return }
        accountStore.setApronInfo(ApronSignInInfo(user: you, server: server), id: id)
    }

    /// The server closed the connection because the account changed (removed, token replaced, signed out), so the
    /// account asks the user to sign in again.
    func signInEnded(serverURL: URL) {
        updateStatus(serverURL: serverURL, status: .invalidCredentials)
    }

    private func updateStatus(serverURL: URL, status: AccountStatusSnapshot) {
        accountStore.setStatus(status, id: Account.apronId(serverURL: serverURL))
    }
}

public extension ApronConnection {
    /// Joined rooms with their members, and the members' complete user objects, which carry avatars (§4.2.1).
    /// Listed once per connection and again after rooms change; concurrent callers share one request.
    internal func joinedRooms() async throws -> (rooms: [ApronRoom], users: [ApronUser]) {
        if let joinedRoomsListing {
            return joinedRoomsListing
        }
        if let joinedRoomsRequest {
            return try await joinedRoomsRequest.value
        }
        let generation = roomsGeneration
        let listing = Task { [self] in
            let result = try await request("room_list", params: ApronRoomListParams(filter: "joined", members: true), as: ApronRoomListResult.self)
            return (rooms: result.joined ?? [], users: result.users ?? [])
        }
        joinedRoomsRequest = listing
        defer { joinedRoomsRequest = nil }
        let rooms = try await listing.value
        if roomsGeneration == generation {
            joinedRoomsListing = rooms
        }
        return rooms
    }

    /// One room and its members, joined or not, such as to preview a link before joining. A room the user can't
    /// see, private or missing, fails with `Unknown room` (-32602) on the demo server (§4.2.1).
    func room(roomId: String) async throws -> ApronRoomListing? {
        let params = ApronRoomListParams(filter: "all", members: true, roomId: roomId)
        let result = try await request("room_list", params: params, as: ApronRoomListResult.self)
        if let room = result.joined?.first(where: { $0.roomId == roomId }) {
            return ApronRoomListing(room: room, users: result.users ?? [], isJoined: true)
        }
        return result.notJoined?.first { $0.roomId == roomId }.map { ApronRoomListing(room: $0, users: result.users ?? [], isJoined: false) }
    }

    /// A room's record without its members, joined or not, to name it where a message mentions it; `nil` when the
    /// user can't see it. Each is asked for once, and at most three a minute: servers limit `room_list` (6 a minute
    /// on the demo), which the joined and thread listings need too.
    internal func listedRoom(roomId: String) async throws -> ApronRoom? {
        while listedRooms[roomId] == nil {
            roomLookupTimes.removeAll { $0.duration(to: .now) >= .seconds(60) }
            guard roomLookupTimes.count >= 3, let oldest = roomLookupTimes.first else { break }
            try await Task.sleep(until: oldest.advanced(by: .seconds(60)), clock: .continuous)
        }
        if let listed = listedRooms[roomId] {
            return listed
        }
        roomLookupTimes.append(.now)
        let generation = roomsGeneration
        var room: ApronRoom?
        do {
            let result = try await request("room_list", params: ApronRoomListParams(filter: "all", members: false, roomId: roomId), as: ApronRoomListResult.self)
            room = ((result.joined ?? []) + (result.notJoined ?? [])).first { $0.roomId == roomId }
        } catch ApronError.rpc {
            // Private or missing (§4.2.1).
        }
        if roomsGeneration == generation {
            listedRooms[roomId] = .some(room)
        }
        return room
    }

    /// A room's threads, joined or not, most recently active first (§4.2.1).
    func threads(of roomId: String) async throws -> [ApronRoom] {
        let result = try await request("room_list", params: ApronRoomListParams(filter: "all", members: false, parentRoomId: roomId), as: ApronRoomListResult.self)
        return (result.joined ?? []) + (result.notJoined ?? [])
    }

    /// A window of a room's log with inclusive bounds: the oldest matches with `after`, otherwise the newest (§4.3.2).
    func history(roomId: String?, after: String? = nil, before: String? = nil, limit: Int) async throws -> ApronHistoryResult {
        if let refusal = ApronHistoryHold.refusal(serverURL: url) {
            throw refusal
        }
        do {
            return try await request("history", params: ApronHistoryParams(roomId: roomId, after: after, before: before, limit: limit), as: ApronHistoryResult.self)
        } catch {
            ApronHistoryHold.record(error, serverURL: url)
            throw error
        }
    }

    func joinRoom(roomId: String) async throws {
        _ = try await request("room_join", params: ApronRoomIdParams(roomId: roomId), as: ApronEmptyResult.self)
    }

    /// The joined room `you` talk to `userId` in (`ApronRoom.isDirect`), without starting one.
    func existingDirectRoom(with userId: String, you: String) async throws -> String? {
        try await joinedRooms().rooms.first(where: { $0.isDirect(with: userId, you: you) })?.roomId
    }

    /// The room `you` talk to `userId` in (`ApronRoom.isDirect`), else a new one, as apron-web starts it: an untitled
    /// private room (`room_set`, §4.2.4), used only once its `joined` record says it is private, then `userId` added
    /// with `room_join` (§4.2.2). A room nobody could be added to stays joined, as in apron-web.
    func directRoom(with userId: String, you: String) async throws -> String {
        if let roomId = try await existingDirectRoom(with: userId, you: you) {
            return roomId
        }
        var joined: [String: ApronRoom] = [:]
        let decoder = JSONDecoder()
        let token = observe { method, params in
            guard method == "room_update", let update = try? decoder.decode(ApronRoomUpdate.self, from: params) else { return }
            for room in update.joined ?? [] {
                joined[room.roomId] = room
            }
        }
        defer { removeObserver(token) }
        let roomId: String
        do {
            roomId = try await request("room_set", params: ["private": true], as: ApronRoomSetResult.self).roomId
        } catch let ApronError.rpc(code, _) where code == -32601 {
            throw SourceError.serviceError("This server doesn't have private rooms.")
        }
        // The record usually arrives before the result; a server may answer first.
        let deadline = ContinuousClock.now + .seconds(10)
        while joined[roomId] == nil, ContinuousClock.now < deadline, isOpen {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let room = joined[roomId] else { throw ApronError.timedOut }
        guard room.isPrivate else {
            throw SourceError.serviceError("The server didn't keep the new room private, so no one was added to it.")
        }
        _ = try await request("room_join", params: ApronRoomIdParams(roomId: roomId, userId: userId), as: ApronEmptyResult.self)
        return roomId
    }

    /// Sends a `message` or `command` (§4.1), or with `messageId` saves that message (§4.4); the result lists write
    /// URLs for new upload embeds.
    internal func post(method: String, messageId: String? = nil, roomId: String, body: ApronMessageBody, replyTo: String? = nil) async throws -> ApronSendResult {
        let params = ApronSendParams(messageId: messageId, roomId: roomId, body: body, replyTo: replyTo.map(ApronMessageReference.init(messageId:)))
        return try await request(method, params: params, as: ApronSendResult.self)
    }

    /// Deletes a message: a save with only its id, room and `deleted: true` (§4.4).
    func delete(messageId: String, roomId: String) async throws {
        _ = try await request("message", params: ApronDeleteParams(messageId: messageId, roomId: roomId), as: ApronSendResult.self)
    }

    /// Replies with `{}`; the change arrives as a `reactions` broadcast (§4.7).
    func setReactions(messageId: String, emojis: [String]) async throws {
        _ = try await request("reactions", params: ApronReactionsParams(messageId: messageId, emojis: emojis), as: ApronEmptyResult.self)
    }

    func markRead(roomId: String, messageId: String) async throws {
        try await notify("activity", params: ApronActivityParams(roomId: roomId, readMessageId: messageId))
    }

    /// Registers a Web Push endpoint for this account (§4.9.1); registering the same `url` again renews it.
    /// `triggers` must hold at least one the server supports, or the server refuses it (§4.9.2).
    func registerPush(endpoint: URL, pushId: String, p256dh: Data, auth: Data, triggers: [String], usesV10Names: Bool = false) async throws -> ApronPushRegisterResult {
        let params = ApronPushRegisterParams(
            url: endpoint.absoluteString,
            pushId: pushId,
            subscriptionKeys: .init(p256dh: p256dh.base64URLEncodedString, auth: auth.base64URLEncodedString),
            triggers: triggers,
            usesV10Names: usesV10Names,
        )
        return try await request("push_register", params: params, as: ApronPushRegisterResult.self)
    }

    func unregisterPush(endpoint: URL) async throws {
        _ = try await request("push_unregister", params: ["url": endpoint.absoluteString], as: ApronEmptyResult.self)
    }

    /// Replaces a room's title and description, clearing those that are `nil` (§4.2.4); the edit comes back as a
    /// `room_update` `updated` record (`scripts/apron-web-client.py room-set`).
    func editRoom(roomId: String, title: String?, description: String?) async throws {
        _ = try await request("room_set", params: ApronRoomEditParams(roomId: roomId, title: title, description: description), as: ApronRoomSetResult.self)
    }

    /// Mutes or unmutes a room's notifications, mentions included (§4.5.3).
    func setRoomMuted(roomId: String, muted: Bool) async throws {
        _ = try await request("status", params: ApronRoomStatusParams(roomId: roomId, mute: muted), as: ApronEmptyResult.self)
        applyStatus(["room_id": roomId, "mute": muted])
    }

    /// Sets the room's own wake scopes, or with `nil` returns it to the registration's (`ApronRoomNotifications`).
    func setRoomWake(roomId: String, scopes: [String]?) async throws {
        _ = try await request("status", params: ApronRoomStatusParams(roomId: roomId, wake: .some(scopes)), as: ApronEmptyResult.self)
        applyStatus(["room_id": roomId, "wake": scopes as Any? ?? NSNull()])
    }

    /// Shows this user as typing for `seconds`, or stops it with `0` (§4.6).
    func setTyping(roomId: String, seconds: Int) async throws {
        try await notify("activity", params: ApronTypingParams(roomId: roomId, typing: seconds))
    }
}

public enum ApronUploader {
    /// Writes an upload's content as the body of an HTTP `PUT` to its `write_url` (§4.8.3).
    public static func put(data: Data, mimeType: String, to writeURL: URL, session: URLSession = .shared) async throws {
        var request = URLRequest(url: writeURL)
        request.httpMethod = "PUT"
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        let (_, response) = try await session.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw SourceError.serviceError("Upload failed (HTTP \(status)).")
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

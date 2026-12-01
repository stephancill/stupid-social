import Foundation

@MainActor
public final class ApronServersViewModel: ObservableObject {
    @Published public private(set) var servers: [ApronServerMetadata] = []
    @Published public var serverInput = ""
    @Published public var tokenInput = ""
    @Published public private(set) var isWorking = false
    @Published public var message: String?
    /// The entered server's `server` frame, read before signing in to show its sign-in methods.
    @Published public private(set) var preview: ApronServerPreview?

    public static let exampleServer = "wss://server.apron.chat/"

    private let service: ApronService
    private let chatList: ChatListViewModel

    public init(service: ApronService, chatList: ChatListViewModel) {
        self.service = service
        self.chatList = chatList
        reload()
        // Servers also arrive and leave from other devices through iCloud.
        for name in [ApronLiveFeed.serversDidChangeNotification, AccountStore.statusDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            }
        }
        NotificationCenter.default.addObserver(forName: ApronPushService.stateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
    }

    public func server(for serverURL: URL) -> ApronServerMetadata? {
        servers.first { $0.serverURL == serverURL } ?? service.server(for: serverURL)
    }

    public func hasToken(_ server: ApronServerMetadata) -> Bool {
        service.hasToken(serverURL: server.serverURL)
    }

    /// Whether this device gets push notifications from the server.
    public func isPushEnabled(_ server: ApronServerMetadata) -> Bool {
        service.push.isEnabled(serverURL: server.serverURL)
    }

    /// Why the server's pushes may not reach this device, such as a failing or paused registration (§4.9.1).
    public func pushProblem(_ server: ApronServerMetadata) -> String? {
        guard isPushEnabled(server) else { return nil }
        return service.push.states[server.serverURL]?.message
    }

    public func setPushEnabled(_ enabled: Bool, for server: ApronServerMetadata) async {
        objectWillChange.send()
        await service.setPushEnabled(enabled, serverURL: server.serverURL)
    }

    public func reload() {
        servers = service.servers
    }

    public func addServer() async -> Bool {
        isWorking = true
        message = nil
        defer { isWorking = false }
        do {
            // The server that was read, which the form no longer shows; the server names the account.
            let server = try await service.addServer(input: preview?.serverURL.absoluteString ?? serverInput, token: tokenInput, name: nil)
            serverInput = ""
            tokenInput = ""
            preview = nil
            reload()
            NotificationCenter.default.post(name: ApronLiveFeed.serversDidChangeNotification, object: nil)
            message = "Signed in as \(server.user?.displayName ?? "guest")."
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    /// Reads how the entered server lets users sign in, before signing in.
    public func loadPreview() async {
        isWorking = true
        message = nil
        defer { isWorking = false }
        do {
            preview = try await service.serverPreview(input: serverInput)
        } catch {
            preview = nil
            message = error.localizedDescription
        }
    }

    /// The entered address changed, so what was read for the last one no longer applies.
    public func clearPreview() {
        preview = nil
    }

    /// Signs in on the server's passkey or sign-in page: a new server from the preview, or `server` again.
    public func signInOnPage(
        _ method: ApronSignInMethod,
        server: ApronServerMetadata? = nil,
        openPage: @MainActor (URL) async throws -> URL,
    ) async -> Bool {
        guard let serverURL = server?.serverURL ?? preview?.serverURL else { return false }
        isWorking = true
        message = nil
        defer { isWorking = false }
        do {
            let signedIn = try await service.signInOnPage(
                serverURL: serverURL,
                method: method,
                requestedName: nil,
                openPage: openPage,
            )
            if server == nil {
                serverInput = ""
                preview = nil
            }
            reload()
            NotificationCenter.default.post(name: ApronLiveFeed.serversDidChangeNotification, object: nil)
            message = "Signed in as \(signedIn.user?.displayName ?? "you")."
            return true
        } catch ApronError.signInDeclined {
            return false
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    public func updateToken(for server: ApronServerMetadata) async {
        isWorking = true
        message = nil
        defer { isWorking = false }
        do {
            try await service.updateToken(serverURL: server.serverURL, token: tokenInput)
            tokenInput = ""
            reload()
            message = "Token saved."
        } catch {
            message = error.localizedDescription
        }
    }

    public func remove(_ server: ApronServerMetadata) {
        service.removeServer(serverURL: server.serverURL)
        chatList.replaceChats(where: { $0.isApronRoom(on: server.serverURL) }, with: [])
        reload()
        NotificationCenter.default.post(name: ApronLiveFeed.serversDidChangeNotification, object: nil)
    }
}

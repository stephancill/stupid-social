import StupidSocialCore
import SwiftData
import SwiftUI

public struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var container: AppContainer?
    @State private var path: [HomeDestination] = []
    /// Kept across launches, so the app reopens on the side it was left on.
    @AppStorage("homePage") private var page = HomePage.social
    @State private var isShowingChat = false
    @State private var isShowingFeedDetail = false
    @State private var showingStoryComposer = false
    @State private var storyViewerSelection: StoryViewerSelection?
    @State private var homeTitles = HomeTitleStripModel()
    @ObservedObject private var notificationRouter = NotificationRouter.shared

    public init() {}

    public var body: some View {
        Group {
            if let container {
                home(container: container)
            } else {
                ProgressView()
            }
        }
        .background(refreshShortcutButton)
        // `apron:` links, and link.apron.chat links once the app is in its registry.
        .onOpenURL { url in
            _ = notificationRouter.open(url)
        }
        .task {
            if container == nil {
                configureDependencies()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard let container else { return }
            // Apron servers and X Chat stream updates only while the app is in the foreground.
            guard phase == .active else {
                if phase == .background {
                    container.stopLiveFeeds()
                    ChatBackgroundRefresh.schedule()
                }
                return
            }
            container.startLiveFeeds()
            Task {
                await foregroundRefreshFeedAndStories(container: container)
            }
        }
    }

    /// Chats sits to the left of the feed: swipe right from the feed to reach it.
    private func home(container: AppContainer) -> some View {
        HomePager(
            page: $page,
            isPagingEnabled: isPagingEnabled,
            titles: homeTitles,
            chats: NavigationStack {
                ChatsView(
                    viewModel: container.chatListViewModel,
                    settingsViewModel: container.settingsViewModel,
                    apronService: container.apronService,
                    spotifyChat: { container.spotifyChatFactory(accountId: $0, chatId: $1, title: $2) },
                    instagramChat: { container.instagramChatFactory(accountId: $0, threadFbid: $1, title: $2) },
                    telegramChat: { container.telegramChatFactory(accountId: $0, peer: $1, title: $2, userStatus: $3, avatarURL: $4) },
                    xChat: { container.xChatFactory(accountId: $0, conversationId: $1, title: $2) },
                    blueskyChat: { container.blueskyChatFactory(accountId: $0, convoId: $1, title: $2) },
                    discordChat: { container.discordChatFactory(accountId: $0, channelId: $1, title: $2) },
                    linkedinChat: { container.linkedinChatFactory(accountId: $0, conversationUrn: $1, title: $2) },
                    whatsAppChat: { container.whatsAppChatFactory(accountId: $0, jid: $1, title: $2) },
                    accountSettings: { accountId in
                        guard container.settingsViewModel.account(id: accountId) != nil else { return nil }
                        return AnyView(AccountDetailView(viewModel: container.settingsViewModel, apronServersViewModel: container.apronServersViewModel, accountId: accountId))
                    },
                    isShowingChat: $isShowingChat,
                    openRequest: $notificationRouter.pendingChat,
                )
                .homeTitleStrip(model: homeTitles, page: .chats)
            }
            // On the stack, so the chats it pushes have it too.
            .environment(\.feedService, container.feedViewModel.service),
            social: socialStack(container: container),
        )
        // The keyboard too: the pager gives its pages the keyboard's height as a safe area inset itself.
        .ignoresSafeArea()
        .sheet(item: $notificationRouter.linkRequest) { request in
            switch request {
            case let .link(link):
                ApronLinkView(
                    viewModel: ApronLinkViewModel(link: link, service: container.apronService, chatList: container.chatListViewModel),
                    openRoom: { notificationRouter.openRoom(of: $0) },
                )
            case let .invalid(message):
                NavigationStack {
                    ContentUnavailableView("Can't Open Link", systemImage: "link", description: Text(message))
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { notificationRouter.linkRequest = nil }
                            }
                        }
                }
                .presentationDetents([.medium])
            }
        }
        // The composer and the story viewer are presented from here and not from the feed, a page in the pager:
        // there, a modal presented from inside the cover didn't survive. The composer's photo picker closed as soon
        // as it opened, and the story viewer's viewer list never appeared.
        .fullScreenCover(item: $storyViewerSelection) { selection in
            UnifiedStoryViewer(
                items: selection.items,
                startIndex: selection.startIndex,
                startSlideIndex: selection.startSlideIndex,
                spotifyClient: container.spotifyClient,
                feedService: container.feedViewModel.service,
                ownInstagramAccountId: container.storyBarViewModel.ownInstagramStoryActor?.id,
                onInstagramReelSeen: { reelId in
                    container.storyBarViewModel.markInstagramReelAsSeen(reelId: reelId)
                },
                onSpotifyItemSeen: { userURI in
                    container.storyBarViewModel.markSpotifyActivityAsSeen(userURI: userURI)
                },
                onGitHubItemSeen: { actorId in
                    container.storyBarViewModel.markGitHubActivityAsSeen(actorId: actorId)
                },
                onInstagramStoryDelete: { mediaId, isVideo in
                    try await container.storyBarViewModel.deleteInstagramStory(mediaId: mediaId, isVideo: isVideo)
                },
                onInstagramStoryLike: { mediaId, liked in
                    try await container.storyBarViewModel.setInstagramStoryLiked(mediaId: mediaId, liked: liked)
                },
                loadInstagramStoryViewers: { mediaId, maxID in
                    try await container.storyBarViewModel.loadInstagramStoryViewers(mediaId: mediaId, maxID: maxID)
                },
                loadInstagramReel: { reelId in
                    await container.storyBarViewModel.loadInstagramReel(id: reelId)
                },
            )
        }
        .fullScreenCover(isPresented: $showingStoryComposer) {
            StoryComposerView(onMentionSearch: { query in
                await container.feedViewModel.service.searchProfiles(query: query, networks: [.instagram])
            }) { imageData, width, height, mimeType, mentions, closeFriends in
                try await container.storyBarViewModel.postInstagramStory(imageData: imageData, width: width, height: height, mimeType: mimeType, mentions: mentions, closeFriends: closeFriends)
            }
        }
        .onChange(of: notificationRouter.pendingChat, initial: true) { _, request in
            // A tapped notification's chat opens on the Chats side.
            if request != nil {
                page = .chats
            }
        }
    }

    /// Paging stops while the visible side has a screen pushed, so back swipes and swipe-to-reply aren't taken
    /// over. Tracked from navigation state: a page's `onDisappear` also fires as a swipe starts.
    private var isPagingEnabled: Bool {
        page == .chats ? !isShowingChat : !isShowingFeedDetail && path.isEmpty
    }

    private func socialStack(container: AppContainer) -> some View {
        NavigationStack(path: $path) {
            // Re-created when accounts change, so the feed gets the current Spotify account's client.
            AccountsObserving(services: container.services) {
                FeedView(
                    viewModel: container.feedViewModel,
                    storyViewModel: container.storyBarViewModel,
                    spotifyClient: container.spotifyClient,
                    settingsViewModel: container.settingsViewModel,
                    onOpenSettings: { path.append(.settings) },
                    onRefresh: { await refreshFeedAndStories(container: container) },
                    isShowingDetail: $isShowingFeedDetail,
                    showingStoryComposer: $showingStoryComposer,
                    storyViewerSelection: $storyViewerSelection,
                )
                .homeTitleStrip(model: homeTitles, page: .social)
            }
            .navigationDestination(for: HomeDestination.self) { destination in
                switch destination {
                case .search:
                    SearchView(viewModel: container.profileSearchViewModel)
                case .settings:
                    SettingsView(
                        viewModel: container.settingsViewModel,
                        apronServersViewModel: container.apronServersViewModel,
                        onLoadDemoData: { container.loadDemoData() },
                        onClearDemoData: { container.clearDemoData() },
                        chatControlServer: ChatControlServer.isAvailable ? container.chatControlServer : nil,
                    )
                }
            }
        }
    }

    private func configureDependencies() {
        let appContainer = AppContainer(modelContext: modelContext)
        container = appContainer
        NotificationRouter.shared.apronService = appContainer.apronService
        NotificationRouter.shared.chatList = appContainer.chatListViewModel
        NotificationRouter.shared.telegramClients = { [services = appContainer.services] in
            services.components.compactMap { component in component.telegramClient.map { (accountId: component.accountId, client: $0) } }
        }
        appContainer.startLiveFeeds()
        if ChatControlServer.isAvailable {
            _ = appContainer.chatControlServer
        }

        Task {
            await foregroundRefreshFeedAndStories(container: appContainer)
        }
    }

    private func foregroundRefreshFeedAndStories(container: AppContainer) async {
        await container.settingsViewModel.repairAccountIdentities()
        async let feedRefresh = container.feedViewModel.refreshOnForegroundActivation()
        async let storyRefresh: Void = container.storyBarViewModel.fetchStoryBarContent(reason: .background)
        _ = await (feedRefresh, storyRefresh)
        // Sources mark accounts invalid during refresh; reload so the Settings badge reflects it.
        container.settingsViewModel.loadStatuses()
    }

    private func refreshFeedAndStories(container: AppContainer) async {
        let feedViewModel = container.feedViewModel
        guard !feedViewModel.isRefreshing, !feedViewModel.isForegroundRefreshing else { return }
        async let feedRefresh = container.feedViewModel.refresh()
        async let storyRefresh: Void = container.storyBarViewModel.fetchStoryBarContent(reason: .manual)
        _ = await (feedRefresh, storyRefresh)
        container.settingsViewModel.loadStatuses()
    }

    private var refreshShortcutButton: some View {
        Button {
            if let container {
                Task {
                    await refreshFeedAndStories(container: container)
                }
            }
        } label: {
            EmptyView()
        }
        .keyboardShortcut("r", modifiers: .command)
        .hidden()
    }
}

/// Re-renders its content when accounts are added or removed.
private struct AccountsObserving<Content: View>: View {
    @ObservedObject var services: AccountServices
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

enum HomeDestination: Hashable {
    case search
    case settings
}

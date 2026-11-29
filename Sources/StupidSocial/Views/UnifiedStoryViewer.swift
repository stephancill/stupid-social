import AVFoundation
import Combine
import StupidSocialCore
import SwiftUI
#if os(iOS)
    import UIKit
#endif

struct UnifiedStoryViewer: View {
    let items: [StoryBarItem]
    let startIndex: Int
    let startSlideIndex: Int
    let spotifyClient: SpotifyClient
    let feedService: FeedService
    let ownInstagramAccountId: String?
    let onInstagramReelSeen: (String) -> Void
    let onSpotifyItemSeen: (String) -> Void
    let onGitHubItemSeen: (String) -> Void
    let onInstagramStoryDelete: (String, Bool) async throws -> Void
    let onInstagramStoryLike: (String, Bool) async throws -> Void
    /// A page of who viewed one of the user's own stories: its media id and the last page's cursor.
    let loadInstagramStoryViewers: (String, String?) async throws -> InstagramStoryViewersPage
    /// A reel with its slides, oldest first; `nil` when they couldn't load.
    let loadInstagramReel: (String) async -> InstagramStoryReel?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("redactionEnabled") private var redactionEnabled = false
    @AppStorage("storyViewerMuted") private var isMuted: Bool = false

    @State private var viewerItems: [StoryBarItem]
    @State private var currentItemIndex: Int
    @State private var currentSlideIndex: Int = 0
    /// Last slide shown per story item, so returning to a previous user
    /// resumes where they left off instead of restarting at slide 0.
    @State private var lastSlideIndexByItemID: [String: Int] = [:]
    @State private var elapsedTime: Double = 0
    @State private var isPaused: Bool = false
    /// A screen pushed over the story (a mentioned person's profile): the story holds still until it's back, or
    /// its timer ran on underneath and the slide's end closed the viewer, profile and all.
    @State private var isCoveredByPushedScreen = false
    @State private var seenItems: Set<Int>
    @State private var touchStartedAt: Date?

    @State private var player: AVPlayer?
    @State private var playbackEndObserver: (any NSObjectProtocol)?
    @State private var playerStatus: PlayerStatus = .idle
    @State private var previewURLs: [String: URL?] = [:]
    @State private var preloadedPreviews: [String: PreloadedPreview] = [:]
    @State private var preloadingTrackIds: Set<String> = []
    @State private var audioDuration: Double = 5
    @State private var pulsePhase: Double = 0
    @State private var rotationPhase: Double = 0
    @State private var loadingArtworkPulse = false
    @State private var spotifySavedStatus: [String: Bool] = [:]
    @State private var spotifySavingTrackIds: Set<String> = []
    @State private var showingStoryActions = false
    /// The own story whose viewers are listed, paused meanwhile.
    @State private var viewersSlide: InstagramStorySlide?
    @State private var pendingDeleteSlide: InstagramStorySlide?
    @State private var isDeletingStory = false
    @State private var deleteErrorMessage: String?
    @State private var likedInstagramSlideIds: Set<String>
    @State private var likingInstagramSlideIds: Set<String> = []
    @State private var likeErrorMessage: String?
    @State private var loadedInstagramSlideIds: Set<String> = []
    @State private var loadingInstagramReelIds: Set<String> = []

    enum PlayerStatus: Equatable {
        case idle
        case loading
        case playing
        case paused
        case finished
        case unavailable
    }

    private struct PreloadedPreview {
        let asset: AVURLAsset
        let duration: Double?
    }

    init(
        items: [StoryBarItem],
        startIndex: Int,
        startSlideIndex: Int,
        spotifyClient: SpotifyClient,
        feedService: FeedService,
        ownInstagramAccountId: String?,
        onInstagramReelSeen: @escaping (String) -> Void,
        onSpotifyItemSeen: @escaping (String) -> Void,
        onGitHubItemSeen: @escaping (String) -> Void,
        onInstagramStoryDelete: @escaping (String, Bool) async throws -> Void,
        onInstagramStoryLike: @escaping (String, Bool) async throws -> Void,
        loadInstagramStoryViewers: @escaping (String, String?) async throws -> InstagramStoryViewersPage,
        loadInstagramReel: @escaping (String) async -> InstagramStoryReel?,
    ) {
        self.items = items
        self.startIndex = startIndex
        self.startSlideIndex = startSlideIndex
        self.spotifyClient = spotifyClient
        self.feedService = feedService
        self.ownInstagramAccountId = ownInstagramAccountId
        self.onInstagramReelSeen = onInstagramReelSeen
        self.onSpotifyItemSeen = onSpotifyItemSeen
        self.onGitHubItemSeen = onGitHubItemSeen
        self.onInstagramStoryDelete = onInstagramStoryDelete
        self.onInstagramStoryLike = onInstagramStoryLike
        self.loadInstagramStoryViewers = loadInstagramStoryViewers
        self.loadInstagramReel = loadInstagramReel
        _viewerItems = State(initialValue: items)
        _currentItemIndex = State(initialValue: startIndex)
        _currentSlideIndex = State(initialValue: startSlideIndex)
        _seenItems = State(initialValue: [])
        _likedInstagramSlideIds = State(initialValue: Set(items.flatMap { item in
            if case let .instagram(reel) = item {
                return reel.slides.filter(\.isLiked).map(\.id)
            }
            return []
        }))
    }

    private var currentItem: StoryBarItem? {
        guard viewerItems.indices.contains(currentItemIndex) else { return nil }
        return viewerItems[currentItemIndex]
    }

    private var slideCount: Int {
        currentItem?.slideCount ?? 0
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack {
                    Color.black.ignoresSafeArea()

                    if let currentItem {
                        currentItem.makeSlideContent(
                            slideIndex: currentSlideIndex,
                            pulsePhase: pulsePhase,
                            rotationPhase: rotationPhase,
                            rotationDegrees: rotationDegrees,
                            loadingArtworkPulse: $loadingArtworkPulse,
                            feedService: feedService,
                            player: player,
                            playerStatus: playerStatus,
                            reduceMotion: reduceMotion,
                            spotifySavedStatus: $spotifySavedStatus,
                            spotifySavingTrackIds: $spotifySavingTrackIds,
                            spotifyClient: spotifyClient,
                            onInstagramSlideLoaded: markInstagramSlideLoaded,
                        )

                        progressBar(slideCount: slideCount)
                        topBar

                        if showingStoryActions {
                            storyActionsOverlay
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(storyGesture(width: geo.size.width))
                // Over the gesture rather than inside it: the story's drag gesture (minimum distance 0) took the
                // button's touches, so it never fired.
                .overlay {
                    if let slide = currentInstagramSlide, !slide.isVideo {
                        StoryInlineMentionLinks(mentions: slide.mentions.filter { $0.position != nil }, feedService: feedService)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if canDeleteCurrentInstagramStory, let slide = currentInstagramSlide {
                        ownStoryActivityButton(slide: slide)
                    }
                }
            }
            .background(keyboardShortcutButtons)
            .onAppear {
                guard isCoveredByPushedScreen else { return }
                isCoveredByPushedScreen = false
                if !isPaused { player?.play() }
            }
            .onDisappear {
                isCoveredByPushedScreen = true
                player?.pause()
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
        }
        .onAppear {
            #if os(iOS)
                configureAudioSessionForCurrentMuteState()
            #endif
            loadingArtworkPulse = true
            scheduleCurrentItemSeenMark()
            prepareForCurrentItem()
        }
        .onChange(of: isMuted) { _, _ in
            player?.isMuted = isMuted
            #if os(iOS)
                configureAudioSessionForCurrentMuteState()
            #endif
        }
        .onChange(of: currentItemIndex) { _, _ in
            elapsedTime = 0
            audioDuration = 5
            pulsePhase = 0
            rotationPhase = 0
            stopPlayback()
            scheduleCurrentItemSeenMark()
            prepareForCurrentItem()
        }
        .onChange(of: currentSlideIndex) { _, _ in
            elapsedTime = 0
            audioDuration = 5
            stopPlayback()
            prepareForCurrentItem()
        }
        .onReceive(Timer.publish(every: frameInterval, on: .main, in: .common).autoconnect()) { _ in
            guard !isPaused, !isCoveredByPushedScreen else { return }
            guard viewerItems.indices.contains(currentItemIndex) else { return }

            if case .spotify = viewerItems[currentItemIndex] {
                if playerStatus == .loading, player?.timeControlStatus == .playing {
                    elapsedTime = 0
                    playerStatus = .playing
                }
                guard playerStatus == .playing || playerStatus == .finished || playerStatus == .unavailable else {
                    return
                }
            } else if case .instagram = viewerItems[currentItemIndex] {
                guard currentInstagramSlideIsReady else { return }
            }

            elapsedTime += frameInterval
            if elapsedTime >= slideDuration {
                elapsedTime = 0
                advance()
            }

            if case let .spotify(item) = viewerItems[currentItemIndex] {
                let pd = pulseDuration(item.musicAnimation)
                pulsePhase += frameInterval
                if pulsePhase >= pd {
                    pulsePhase = 0
                }

                if !reduceMotion {
                    let rd = rotationDuration(item.musicAnimation)
                    rotationPhase += frameInterval
                    if rotationPhase >= rd {
                        rotationPhase.formTruncatingRemainder(dividingBy: rd)
                    }
                }
            }
        }
        .onDisappear {
            stopPlayback()
            #if os(iOS)
                deactivateStoryAudioSession()
            #endif
        }
        .sheet(item: $viewersSlide, onDismiss: resumeCurrentStoryIfNeeded) { slide in
            StoryViewersSheet(slide: slide, feedService: feedService, load: loadInstagramStoryViewers)
                .presentationDetents([.medium, .large])
        }
        .confirmationDialog("Delete Story?", isPresented: deleteConfirmationBinding, titleVisibility: .visible) {
            Button("Delete Story", role: .destructive) {
                deletePendingStory()
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteSlide = nil
                resumeCurrentStoryIfNeeded()
            }
        } message: {
            Text("This will remove the current Instagram story from your account.")
        }
        .alert("Delete Failed", isPresented: deleteErrorBinding) {
            Button("OK", role: .cancel) {
                deleteErrorMessage = nil
            }
        } message: {
            Text(deleteErrorMessage ?? "Could not delete the story.")
        }
        .alert("Like Failed", isPresented: likeErrorBinding) {
            Button("OK", role: .cancel) {
                likeErrorMessage = nil
            }
        } message: {
            Text(likeErrorMessage ?? "Could not update the story like.")
        }
    }

    private var slideDuration: Double {
        switch currentItem {
        case let .instagram(reel):
            guard reel.slides.indices.contains(currentSlideIndex) else { return 5 }
            let slide = reel.slides[currentSlideIndex]
            if slide.isVideo {
                return slide.videoDuration ?? audioDuration
            }
            return 5
        case .spotify:
            if playerStatus == .unavailable {
                return 5
            }
            return audioDuration
        case .github:
            return 5
        case nil:
            return 5
        }
    }

    private func markCurrentItemSeen() {
        guard let item = currentItem, !seenItems.contains(currentItemIndex) else { return }
        // Seen once its slides have loaded and show; loading them marks it again.
        if case let .instagram(reel) = item, reel.slides.isEmpty { return }
        seenItems.insert(currentItemIndex)
        switch item {
        case let .instagram(reel):
            onInstagramReelSeen(reel.id)
        case let .spotify(spotifyItem):
            onSpotifyItemSeen(spotifyItem.userURI)
        case let .github(group):
            onGitHubItemSeen(group.actor.id)
        }
    }

    private func scheduleCurrentItemSeenMark() {
        let itemIndex = currentItemIndex
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard currentItemIndex == itemIndex else { return }
            markCurrentItemSeen()
        }
    }

    private func prepareForCurrentItem() {
        warmGitHubOriginalsAhead()
        defer {
            preloadAdjacentSpotifyPreviews()
            preloadAdjacentInstagramStories()
            preloadAdjacentGitHubStories()
        }

        if case let .instagram(reel) = currentItem {
            playerStatus = .idle
            guard reel.slides.indices.contains(currentSlideIndex) else { return }
            let slide = reel.slides[currentSlideIndex]
            guard slide.isVideo, let videoURL = slide.videoURL else { return }
            startVideoPlayback(url: videoURL, duration: slide.videoDuration)
            return
        }

        guard case let .spotify(spotifyItem) = currentItem else {
            playerStatus = .idle
            return
        }
        loadPreviewURL(for: spotifyItem)
        checkSavedStatus(for: spotifyItem)
    }

    private func checkSavedStatus(for item: SpotifyActivityItem) {
        let trackId = extractTrackId(from: item.trackURI)
        guard !trackId.isEmpty, spotifySavedStatus[trackId] == nil else { return }
        Task {
            let saved = await spotifyClient.isTrackSaved(trackId: trackId)
            await MainActor.run {
                spotifySavedStatus[trackId] = saved
            }
        }
    }

    // MARK: - GitHub fork pre-warm

    /// Pre-fetchs the OpenGraph data for the fork(s) that come next so the card
    /// is ready when the user advances, instead of showing a loading state.
    private func warmGitHubOriginalsAhead() {
        guard viewerItems.indices.contains(currentItemIndex) else { return }

        if case let .github(group) = viewerItems[currentItemIndex],
           group.activities.indices.contains(currentSlideIndex + 1),
           group.activities[currentSlideIndex + 1].kind == .forkedRepository
        {
            GitHubOriginalCache.preload(group.activities[currentSlideIndex + 1].targetName)
        }

        let nextItemIndex = currentItemIndex + 1
        if viewerItems.indices.contains(nextItemIndex),
           case let .github(nextGroup) = viewerItems[nextItemIndex],
           let first = nextGroup.activities.first,
           first.kind == .forkedRepository
        {
            GitHubOriginalCache.preload(first.targetName)
        }
    }

    // MARK: - Progress Bar

    private func progressBar(slideCount: Int) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 4) {
                ForEach(0 ..< slideCount, id: \.self) { index in
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            if isCurrentSlideWaitingToLoad {
                                Capsule()
                                    .fill(Color.gray.opacity(0.28))
                                    .frame(height: 3)
                            } else {
                                Capsule()
                                    .fill(Color.white.opacity(0.3))
                                    .frame(height: 3)

                                if index == currentSlideIndex {
                                    Capsule()
                                        .fill(Color.white)
                                        .frame(
                                            width: geo.size.width * min(elapsedTime / slideDuration, 1.0),
                                            height: 3,
                                        )
                                } else if index < currentSlideIndex {
                                    Capsule()
                                        .fill(Color.white)
                                        .frame(height: 3)
                                }
                            }
                        }
                    }
                    .frame(height: 3)
                }
            }
            .padding(.horizontal, 8)

            topBarContent
        }
        .padding(.top, 10)
        // Runs well past the bar, so its white text stays readable over a light photo.
        .background(alignment: .top) {
            LinearGradient(
                colors: [Color.black.opacity(0.5), Color.black.opacity(0.25), Color.black.opacity(0)],
                startPoint: .top,
                endPoint: .bottom,
            )
            .padding(.bottom, -80)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Top Bar

    private var topBarContent: some View {
        HStack(spacing: 10) {
            CachedAsyncImage(url: currentItem?.userAvatarURL, cacheKey: currentItem?.avatarCacheKey) {
                Circle().fill(Color.white.opacity(0.2))
            } failure: {
                Circle().fill(Color.white.opacity(0.2))
            }
            .frame(width: 36, height: 36)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 1) {
                Text(userName)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }

            Spacer()

            if canLikeCurrentInstagramStory, let slide = currentInstagramSlide {
                let isLiked = likedInstagramSlideIds.contains(slide.id)
                let isLiking = likingInstagramSlideIds.contains(slide.id)
                Button {
                    toggleInstagramStoryLike(slide: slide)
                } label: {
                    Image(systemName: isLiked ? "heart.fill" : "heart")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isLiked ? .red : .white)
                        .padding(8)
                }
                .disabled(isLiking)
                .accessibilityLabel(isLiked ? "Unlike story" : "Like story")
            }

            if canDeleteCurrentInstagramStory {
                Button {
                    pauseCurrentStory()
                    showingStoryActions.toggle()
                } label: {
                    if isDeletingStory {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .padding(8)
                    } else {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(8)
                    }
                }
                .disabled(isDeletingStory)
            }

            Button {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    isMuted.toggle()
                }
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(8)
            }
            .transaction { transaction in
                transaction.disablesAnimations = true
            }

            Button {
                stopPlayback()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(8)
            }
        }
        .padding(.horizontal, 16)
    }

    /// Bottom left on the user's own story, as in Instagram: a few viewers' pictures over "Activity", opening the
    /// list of who viewed it.
    private func ownStoryActivityButton(slide: InstagramStorySlide) -> some View {
        Button {
            pauseCurrentStory()
            viewersSlide = slide
        } label: {
            VStack(spacing: 6) {
                if !slide.viewerAvatarURLs.isEmpty {
                    HStack(spacing: -10) {
                        ForEach(Array(slide.viewerAvatarURLs.prefix(3).enumerated()), id: \.offset) { _, url in
                            CachedAsyncImage(url: url) {
                                Circle().fill(Color.white.opacity(0.2))
                            } failure: {
                                Circle().fill(Color.white.opacity(0.2))
                            }
                            .frame(width: 30, height: 30)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(.black, lineWidth: 1.5))
                        }
                    }
                }
                Text("Activity")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Viewers")
        .accessibilityValue(slide.viewerCount.map { "\($0)" } ?? "")
        .padding(.leading, 12)
        .padding(.bottom, 8)
    }

    private var storyActionsOverlay: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture {
                    hideStoryActions(resume: true)
                }

            VStack(spacing: 0) {
                Button(role: .destructive) {
                    pendingDeleteSlide = currentInstagramSlide
                    showingStoryActions = false
                } label: {
                    Label("Delete", systemImage: "trash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                }
                .foregroundStyle(.red)
            }
            .font(.subheadline.weight(.semibold))
            .frame(width: 170)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .buttonStyle(.plain)
            .padding(.top, 58)
            .padding(.trailing, 54)
        }
    }

    private var topBar: some View {
        EmptyView()
    }

    private var currentInstagramSlide: InstagramStorySlide? {
        guard case let .instagram(reel) = currentItem,
              reel.slides.indices.contains(currentSlideIndex)
        else { return nil }
        return reel.slides[currentSlideIndex]
    }

    private var canDeleteCurrentInstagramStory: Bool {
        guard let ownInstagramAccountId,
              case let .instagram(reel) = currentItem,
              reel.user.id == ownInstagramAccountId,
              currentInstagramSlide != nil
        else { return false }
        return true
    }

    private var canLikeCurrentInstagramStory: Bool {
        guard let ownInstagramAccountId,
              case let .instagram(reel) = currentItem,
              reel.user.id != ownInstagramAccountId,
              currentInstagramSlide != nil
        else { return false }
        return true
    }

    private var currentInstagramSlideIsReady: Bool {
        if case let .instagram(reel) = currentItem, reel.slides.isEmpty { return false }
        guard let slide = currentInstagramSlide else { return true }
        if slide.isVideo {
            return playerStatus == .playing || playerStatus == .finished || playerStatus == .unavailable
        }
        return loadedInstagramSlideIds.contains(slide.id)
    }

    private var isCurrentSlideWaitingToLoad: Bool {
        if case .spotify = currentItem {
            return playerStatus == .loading || playerStatus == .idle
        }
        if case .instagram = currentItem {
            return !currentInstagramSlideIsReady
        }
        return false
    }

    private func markInstagramSlideLoaded(_ slideId: String) {
        loadedInstagramSlideIds.insert(slideId)
    }

    private var deleteConfirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingDeleteSlide != nil },
            set: {
                if !$0 {
                    pendingDeleteSlide = nil
                    if !isDeletingStory {
                        resumeCurrentStoryIfNeeded()
                    }
                }
            },
        )
    }

    private var deleteErrorBinding: Binding<Bool> {
        Binding(
            get: { deleteErrorMessage != nil },
            set: { if !$0 { deleteErrorMessage = nil } },
        )
    }

    private var likeErrorBinding: Binding<Bool> {
        Binding(
            get: { likeErrorMessage != nil },
            set: { if !$0 { likeErrorMessage = nil } },
        )
    }

    private func toggleInstagramStoryLike(slide: InstagramStorySlide) {
        guard !likingInstagramSlideIds.contains(slide.id) else { return }
        let nextLiked = !likedInstagramSlideIds.contains(slide.id)
        likingInstagramSlideIds.insert(slide.id)
        setInstagramSlideLiked(slideId: slide.id, liked: nextLiked)
        playStoryLikeHaptic()
        Task {
            do {
                try await onInstagramStoryLike(slide.id, nextLiked)
                await MainActor.run {
                    _ = likingInstagramSlideIds.remove(slide.id)
                }
            } catch {
                await MainActor.run {
                    _ = likingInstagramSlideIds.remove(slide.id)
                    setInstagramSlideLiked(slideId: slide.id, liked: !nextLiked)
                    likeErrorMessage = "Could not update the story like. Try again from Instagram if it remains unchanged."
                }
            }
        }
    }

    private func setInstagramSlideLiked(slideId: String, liked: Bool) {
        if liked {
            likedInstagramSlideIds.insert(slideId)
        } else {
            likedInstagramSlideIds.remove(slideId)
        }
        updateViewerInstagramSlide(slideId: slideId) { slide in
            InstagramStorySlide(
                id: slide.id,
                imageURL: slide.imageURL,
                videoURL: slide.videoURL,
                isVideo: slide.isVideo,
                videoDuration: slide.videoDuration,
                embedURL: slide.embedURL,
                embedLabel: slide.embedLabel,
                music: slide.music,
                mentions: slide.mentions,
                links: slide.links,
                ownerId: slide.ownerId,
                takenAt: slide.takenAt,
                isLiked: liked,
            )
        }
    }

    private func updateViewerInstagramSlide(slideId: String, transform: (InstagramStorySlide) -> InstagramStorySlide) {
        guard case let .instagram(reel) = currentItem else { return }
        let slides = reel.slides.map { slide in
            slide.id == slideId ? transform(slide) : slide
        }
        viewerItems[currentItemIndex] = .instagram(
            InstagramStoryReel(
                id: reel.id,
                user: reel.user,
                slides: slides,
                isSeen: reel.isSeen,
                seenTimestamp: reel.seenTimestamp,
                hasCloseFriendsMedia: reel.hasCloseFriendsMedia,
            ),
        )
    }

    private func deletePendingStory() {
        guard let slide = pendingDeleteSlide else { return }
        pendingDeleteSlide = nil
        isDeletingStory = true
        Task {
            do {
                try await onInstagramStoryDelete(slide.id, slide.isVideo)
                await MainActor.run {
                    isDeletingStory = false
                    advanceAfterDeletion(deletedSlideID: slide.id)
                }
            } catch {
                await MainActor.run {
                    isDeletingStory = false
                    deleteErrorMessage = "Could not delete the story. Try again from Instagram if it remains visible."
                }
            }
        }
    }

    private func advanceAfterDeletion(deletedSlideID: String) {
        guard case let .instagram(reel) = currentItem else {
            stopPlayback()
            dismiss()
            return
        }

        let remainingSlides = reel.slides.filter { $0.id != deletedSlideID }
        if remainingSlides.isEmpty {
            viewerItems.remove(at: currentItemIndex)
            guard !viewerItems.isEmpty else {
                stopPlayback()
                dismiss()
                return
            }
            currentItemIndex = min(currentItemIndex, viewerItems.count - 1)
            currentSlideIndex = 0
            resetPlaybackForVisibleStory()
        } else {
            viewerItems[currentItemIndex] = .instagram(
                InstagramStoryReel(
                    id: reel.id,
                    user: reel.user,
                    slides: remainingSlides,
                    isSeen: reel.isSeen,
                    seenTimestamp: reel.seenTimestamp,
                    hasCloseFriendsMedia: reel.hasCloseFriendsMedia,
                ),
            )
            currentSlideIndex = min(currentSlideIndex, remainingSlides.count - 1)
            resetPlaybackForVisibleStory()
        }
    }

    private func resetPlaybackForVisibleStory() {
        elapsedTime = 0
        audioDuration = 5
        stopPlayback()
        prepareForCurrentItem()
    }

    private var userName: String {
        guard let item = currentItem else { return "" }
        switch item {
        case let .instagram(reel):
            return DebugRedaction.actorName(reel.user, enabled: redactionEnabled)
        case let .spotify(spotifyItem):
            return DebugRedaction.username(spotifyItem.userName, enabled: redactionEnabled)
        case let .github(group):
            return DebugRedaction.actorName(group.actor, enabled: redactionEnabled)
        }
    }

    private var subtitleText: String {
        guard let item = currentItem else { return "" }
        switch item {
        case .instagram:
            guard case let .instagram(reel) = item,
                  reel.slides.indices.contains(currentSlideIndex)
            else { return "" }
            return Date(timeIntervalSince1970: reel.slides[currentSlideIndex].takenAt).compactRelativeTime
        case let .spotify(spotifyItem):
            return spotifyItem.timestamp.compactRelativeTime
        case let .github(group):
            guard group.activities.indices.contains(currentSlideIndex) else { return "" }
            return group.activities[currentSlideIndex].timestamp.compactRelativeTime
        }
    }

    // MARK: - Gestures

    private func storyGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard !isTopBarInteraction(value.startLocation) else { return }
                if touchStartedAt == nil {
                    touchStartedAt = Date()
                }
                if currentItem?.isInstagram == true || currentItem?.isGitHub == true {
                    isPaused = true
                    player?.pause()
                }
            }
            .onEnded { value in
                guard !isTopBarInteraction(value.startLocation) else {
                    touchStartedAt = nil
                    return
                }

                let touchDuration = touchStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                touchStartedAt = nil
                isPaused = false
                if currentItem?.isInstagram == true {
                    player?.play()
                }

                let hTranslation = value.translation.width
                let vTranslation = value.translation.height
                if vTranslation > 80 {
                    stopPlayback()
                    dismiss()
                } else if hTranslation < -50 {
                    goToNextItem()
                } else if hTranslation > 50 {
                    goToPreviousItem()
                } else if abs(hTranslation) < 20, abs(vTranslation) < 20, touchDuration < 0.35 {
                    if value.location.x < width / 2 {
                        goBack()
                    } else {
                        advance()
                    }
                }
            }
    }

    private func isTopBarInteraction(_ location: CGPoint) -> Bool {
        location.y < 96
    }

    private func pauseCurrentStory() {
        guard currentItem?.isInstagram == true else { return }
        isPaused = true
        player?.pause()
    }

    private func hideStoryActions(resume: Bool) {
        showingStoryActions = false
        if resume {
            resumeCurrentStoryIfNeeded()
        }
    }

    private func resumeCurrentStoryIfNeeded() {
        guard currentItem?.isInstagram == true, pendingDeleteSlide == nil, !isDeletingStory, viewersSlide == nil else { return }
        isPaused = false
        player?.play()
    }

    // MARK: - Navigation

    private func advance() {
        guard let item = currentItem else { return }
        if currentSlideIndex + 1 < item.slideCount {
            currentSlideIndex += 1
        } else if currentItemIndex + 1 < viewerItems.count {
            rememberCurrentSlide()
            currentItemIndex += 1
            currentSlideIndex = 0
        } else {
            stopPlayback()
            dismiss()
        }
    }

    private func goBack() {
        if currentSlideIndex > 0 {
            currentSlideIndex -= 1
        } else if currentItemIndex > 0 {
            rememberCurrentSlide()
            let previousItem = viewerItems[currentItemIndex - 1]
            currentItemIndex -= 1
            currentSlideIndex = rememberedSlideIndex(for: previousItem) ?? max(0, previousItem.slideCount - 1)
        }
    }

    private func goToNextItem() {
        if currentItemIndex + 1 < viewerItems.count {
            rememberCurrentSlide()
            currentItemIndex += 1
            currentSlideIndex = 0
        } else {
            stopPlayback()
            dismiss()
        }
    }

    private func goToPreviousItem() {
        guard currentItemIndex > 0 else { return }
        rememberCurrentSlide()
        let previousItem = viewerItems[currentItemIndex - 1]
        currentItemIndex -= 1
        currentSlideIndex = rememberedSlideIndex(for: previousItem) ?? 0
    }

    private func rememberCurrentSlide() {
        guard let item = currentItem else { return }
        lastSlideIndexByItemID[item.id] = currentSlideIndex
    }

    private func rememberedSlideIndex(for item: StoryBarItem) -> Int? {
        guard let index = lastSlideIndexByItemID[item.id], index < item.slideCount else { return nil }
        return index
    }

    private func togglePause() {
        if isPaused {
            isPaused = false
            if currentItem?.isInstagram == true {
                player?.play()
            }
        } else {
            isPaused = true
            if currentItem?.isInstagram == true {
                player?.pause()
            }
        }
    }

    // MARK: - Keyboard Shortcuts

    /// Routed through hardware UIKeyCommands (works with external/iPad
    /// keyboards and the Mac-compatibility path); inert with a touch-only
    /// experience on the onscreen iPhone keyboard.
    private var keyboardShortcutButtons: some View {
        VStack(spacing: 0) {
            Button {
                advance()
            } label: {
                EmptyView()
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            .accessibilityHidden(true)

            Button {
                goBack()
            } label: {
                EmptyView()
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            .accessibilityHidden(true)

            Button {
                goToNextItem()
            } label: {
                EmptyView()
            }
            .keyboardShortcut(.rightArrow, modifiers: .shift)
            .accessibilityHidden(true)

            Button {
                goToPreviousItem()
            } label: {
                EmptyView()
            }
            .keyboardShortcut(.leftArrow, modifiers: .shift)
            .accessibilityHidden(true)

            Button {
                togglePause()
            } label: {
                EmptyView()
            }
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityHidden(true)
        }
        .frame(width: 0, height: 0)
        .hidden()
    }

    // MARK: - Spotify Audio

    private func loadPreviewURL(for item: SpotifyActivityItem) {
        let trackId = extractTrackId(from: item.trackURI)
        guard !trackId.isEmpty else {
            previewURLs[trackId] = .some(nil)
            playerStatus = .unavailable
            return
        }
        if let cachedURL = previewURLs[trackId] {
            if let cachedURL {
                startPlayback(url: cachedURL, trackId: trackId)
            } else {
                playerStatus = .unavailable
            }
            return
        }

        playerStatus = .loading
        Task {
            let url = await spotifyClient.trackPreviewURL(trackId: trackId)
            previewURLs[trackId] = url
            guard case let .spotify(current) = currentItem,
                  extractTrackId(from: current.trackURI) == trackId
            else { return }
            if let url {
                startPlayback(url: url, trackId: trackId)
            } else {
                playerStatus = .unavailable
            }
        }
    }

    private func startPlayback(url: URL, trackId: String) {
        playerStatus = .loading
        #if os(iOS)
            configureAudioSessionForCurrentMuteState()
        #endif

        let playerItem: AVPlayerItem
        if let preloaded = preloadedPreviews[trackId] {
            playerItem = AVPlayerItem(asset: preloaded.asset)
            if let duration = preloaded.duration {
                audioDuration = duration
            }
        } else {
            playerItem = AVPlayerItem(url: url)
        }
        let newPlayer = AVPlayer(playerItem: playerItem)
        newPlayer.isMuted = isMuted
        player = newPlayer

        Task {
            let duration = try? await playerItem.asset.load(.duration)
            if let duration, duration.seconds > 0, duration.seconds.isFinite {
                audioDuration = duration.seconds
            }
        }

        observePlaybackEnd(of: playerItem) {
            playerStatus = .finished
            advance()
        }

        newPlayer.play()
    }

    private func startVideoPlayback(url: URL, duration: Double?) {
        playerStatus = .loading
        #if os(iOS)
            configureAudioSessionForCurrentMuteState()
        #endif

        let playerItem = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: playerItem)
        newPlayer.isMuted = isMuted
        player = newPlayer

        if let duration, duration > 0, duration.isFinite {
            audioDuration = duration
        } else {
            Task {
                let duration = try? await playerItem.asset.load(.duration)
                if let duration, duration.seconds > 0, duration.seconds.isFinite {
                    audioDuration = duration.seconds
                }
            }
        }

        observePlaybackEnd(of: playerItem) {
            playerStatus = .finished
        }

        newPlayer.play()
        playerStatus = .playing
    }

    private func preloadAdjacentSpotifyPreviews() {
        if let previousSpotifyItem = viewerItems[..<currentItemIndex].reversed().compactMap({ spotifyItem(from: $0) }).first {
            preloadPreview(for: previousSpotifyItem)
        }

        if let nextSpotifyItem = viewerItems.dropFirst(currentItemIndex + 1).compactMap({ spotifyItem(from: $0) }).first {
            preloadPreview(for: nextSpotifyItem)
        }
    }

    private func preloadAdjacentInstagramStories() {
        loadInstagramReelIfNeeded(itemIndex: currentItemIndex)
        loadInstagramReelIfNeeded(itemIndex: currentItemIndex + 1)
        preloadInstagramSlide(itemIndex: currentItemIndex, slideIndex: currentSlideIndex - 1)
        preloadInstagramSlide(itemIndex: currentItemIndex, slideIndex: currentSlideIndex + 1)
        preloadInstagramSlide(itemIndex: currentItemIndex - 1, slideIndex: 0)
        preloadInstagramSlide(itemIndex: currentItemIndex + 1, slideIndex: 0)
    }

    /// A person's stories load when the viewer reaches them, or the person before them; the tray only lists who has
    /// stories. If they can't load, the viewer moves on.
    private func loadInstagramReelIfNeeded(itemIndex: Int) {
        guard viewerItems.indices.contains(itemIndex), case let .instagram(reel) = viewerItems[itemIndex],
              reel.slides.isEmpty, !loadingInstagramReelIds.contains(reel.id) else { return }
        let itemID = viewerItems[itemIndex].id
        loadingInstagramReelIds.insert(reel.id)
        Task {
            let loaded = await loadInstagramReel(reel.id)
            loadingInstagramReelIds.remove(reel.id)
            guard let index = viewerItems.firstIndex(where: { $0.id == itemID }) else { return }
            let isCurrent = index == currentItemIndex
            guard let loaded, !loaded.slides.isEmpty else {
                if isCurrent { goToNextItem() }
                return
            }
            viewerItems[index] = .instagram(loaded)
            likedInstagramSlideIds.formUnion(loaded.slides.filter(\.isLiked).map(\.id))
            guard isCurrent else {
                preloadInstagramSlide(itemIndex: index, slideIndex: 0)
                return
            }
            let resumeIndex = loaded.slides.firstIndex { $0.takenAt > loaded.seenTimestamp } ?? 0
            if resumeIndex != currentSlideIndex {
                currentSlideIndex = resumeIndex
            } else {
                prepareForCurrentItem()
            }
            scheduleCurrentItemSeenMark()
        }
    }

    private func preloadInstagramSlide(itemIndex: Int, slideIndex: Int) {
        guard viewerItems.indices.contains(itemIndex), case let .instagram(reel) = viewerItems[itemIndex] else { return }
        guard reel.slides.indices.contains(slideIndex) else { return }
        ImageCache.shared.preload(url: reel.slides[slideIndex].imageURL)
    }

    // MARK: - GitHub slide pre-warm

    /// Warms the avatar images the upcoming GitHub slide will render so the card
    /// appears instantly instead of showing a placeholder while it downloads.
    private func preloadAdjacentGitHubStories() {
        preloadGitHubSlide(itemIndex: currentItemIndex, slideIndex: currentSlideIndex - 1)
        preloadGitHubSlide(itemIndex: currentItemIndex, slideIndex: currentSlideIndex + 1)
        preloadGitHubSlide(itemIndex: currentItemIndex - 1, slideIndex: 0)
        preloadGitHubSlide(itemIndex: currentItemIndex + 1, slideIndex: 0)
    }

    private func preloadGitHubSlide(itemIndex: Int, slideIndex: Int) {
        guard viewerItems.indices.contains(itemIndex),
              case let .github(group) = viewerItems[itemIndex],
              group.activities.indices.contains(slideIndex)
        else { return }
        let activity = group.activities[slideIndex]

        // The fork card swaps to the original repo's owner avatar once its
        // OpenGraph data resolves; preload both candidates so either state is
        // ready. The original owner avatar is also kicked off when the fork is
        // resolved in `GitHubOriginalCache`.
        if activity.kind == .forkedRepository, let owner = GitHubOriginalCache.originalOwnerName(forFork: activity.targetName) {
            githubOwnerAvatarURL(for: owner).map(ImageCache.shared.preload)
        }
        activity.targetAvatarURL.map(ImageCache.shared.preload)
    }

    private func githubOwnerAvatarURL(for owner: String) -> URL? {
        guard !owner.isEmpty else { return nil }
        return URL(string: "https://github.com/\(owner).png?size=192")
    }

    private func spotifyItem(from item: StoryBarItem) -> SpotifyActivityItem? {
        guard case let .spotify(spotifyItem) = item else { return nil }
        return spotifyItem
    }

    private func preloadPreview(for item: SpotifyActivityItem) {
        let trackId = extractTrackId(from: item.trackURI)
        guard !trackId.isEmpty, preloadedPreviews[trackId] == nil, !preloadingTrackIds.contains(trackId) else { return }

        preloadingTrackIds.insert(trackId)
        Task {
            let url: URL?
            if let cachedURL = previewURLs[trackId] {
                url = cachedURL
            } else {
                url = await spotifyClient.trackPreviewURL(trackId: trackId)
                previewURLs[trackId] = url
            }

            defer { preloadingTrackIds.remove(trackId) }
            guard let url else { return }
            let asset = AVURLAsset(url: url)
            let duration = try? await asset.load(.duration)
            preloadedPreviews[trackId] = PreloadedPreview(
                asset: asset,
                duration: duration.flatMap { duration in
                    guard duration.seconds > 0, duration.seconds.isFinite else { return nil }
                    return duration.seconds
                },
            )
        }
    }

    private func stopPlayback() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        playerStatus = .idle
        pulsePhase = 0
        removePlaybackEndObserver()
    }

    /// Calls `onEnd` when `playerItem` finishes while it is still the one playing. One observer at a time,
    /// so a story's item can't end the next one's playback.
    private func observePlaybackEnd(of playerItem: AVPlayerItem, onEnd: @escaping @MainActor () -> Void) {
        removePlaybackEndObserver()
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main,
        ) { _ in
            Task { @MainActor in
                guard player?.currentItem === playerItem else { return }
                onEnd()
            }
        }
    }

    private func removePlaybackEndObserver() {
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
        }
        playbackEndObserver = nil
    }

    private func extractTrackId(from uri: String) -> String {
        uri.replacingOccurrences(of: "spotify:track:", with: "")
            .replacingOccurrences(of: "spotify:album:", with: "")
            .replacingOccurrences(of: "spotify:playlist:", with: "")
            .replacingOccurrences(of: "spotify:artist:", with: "")
            .replacingOccurrences(of: "spotify:user:", with: "")
            .replacingOccurrences(of: "spotify:socialsession:", with: "")
    }

    #if os(iOS)
        private func configureAudioSessionForCurrentMuteState() {
            let session = AVAudioSession.sharedInstance()
            if isMuted {
                try? session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            } else {
                try? session.setCategory(.playback, mode: .default)
                try? session.setActive(true)
            }
        }

        private func deactivateStoryAudioSession() {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    #endif

    // MARK: - Animation Parameters

    private let frameInterval: TimeInterval = 1.0 / 60.0

    private func tempo(_ animation: MusicAnimationMetadata?) -> Double {
        guard let tempo = animation?.tempo, tempo > 0 else { return 108 }
        return min(max(tempo, 60), 190)
    }

    private func rotationDuration(_ animation: MusicAnimationMetadata?) -> TimeInterval {
        (60 / tempo(animation)) * 16
    }

    private var rotationDegrees: Double {
        guard case let .spotify(item) = currentItem else { return 0 }
        let duration = rotationDuration(item.musicAnimation)
        guard duration > 0 else { return 0 }
        return (rotationPhase / duration) * 360
    }

    private func pulseDuration(_ animation: MusicAnimationMetadata?) -> TimeInterval {
        min(max((60 / tempo(animation)) * 2, 0.65), 1.55)
    }
}

#if os(iOS)
    private struct StoryVideoPlayer: UIViewRepresentable {
        let player: AVPlayer

        func makeUIView(context _: Context) -> PlayerLayerView {
            let view = PlayerLayerView()
            view.playerLayer.player = player
            return view
        }

        func updateUIView(_ uiView: PlayerLayerView, context _: Context) {
            uiView.playerLayer.player = player
        }

        final class PlayerLayerView: UIView {
            override static var layerClass: AnyClass {
                AVPlayerLayer.self
            }

            var playerLayer: AVPlayerLayer {
                layer as! AVPlayerLayer
            }

            override init(frame: CGRect) {
                super.init(frame: frame)
                playerLayer.videoGravity = .resizeAspect
                backgroundColor = .black
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) {
                nil
            }
        }
    }
#endif

// MARK: - StoryBarItem Provider Extensions

@MainActor
private enum GitHubOriginalCache {
    static let client = GitHubClient()
    private static var values: [String: GitHubOriginalRepo] = [:]
    private static var inFlight: [String: Task<GitHubOriginalRepo?, Never>] = [:]

    static func cached(forFork fork: String) -> GitHubOriginalRepo? {
        values[fork]
    }

    static func load(forFork fork: String) async -> GitHubOriginalRepo? {
        if let value = values[fork] {
            return value
        }
        if let task = inFlight[fork] {
            return await task.value
        }
        guard let repo = try? await client.originalRepo(forFork: fork) else { return nil }
        store(repo, forFork: fork)
        return repo
    }

    static func preload(_ fork: String) {
        guard values[fork] == nil, inFlight[fork] == nil else { return }
        let task = Task<GitHubOriginalRepo?, Never> { [fork] in
            defer { inFlight.removeValue(forKey: fork) }
            guard let repo = try? await client.originalRepo(forFork: fork) else { return nil }
            store(repo, forFork: fork)
            return repo
        }
        inFlight[fork] = task
    }

    /// Owner segment (e.g. `expo` in `expo/expo`) of an already-resolved
    /// original repo, so the fork card's avatar can be preloaded ahead.
    static func originalOwnerName(forFork fork: String) -> String? {
        guard let name = values[fork]?.name else { return nil }
        return name.split(separator: "/").first.map(String.init)
    }

    /// Warehouses the resolved original repo and kicks off a background fetch
    /// of its owner avatar so the fork card renders instantly.
    private static func store(_ repo: GitHubOriginalRepo, forFork fork: String) {
        values[fork] = repo
        guard let owner = originalOwnerName(forFork: fork),
              !owner.isEmpty,
              let url = URL(string: "https://github.com/\(owner).png?size=192")
        else { return }
        ImageCache.shared.preload(url: url)
    }
}

private struct GitHubStoryContent: View {
    let activity: GitHubActivityItem

    @State private var original: GitHubOriginalRepo?
    @State private var failed = false
    @State private var loading = false

    var body: some View {
        VStack(spacing: 0) {
            // The group (visual + icon + caption) is centered vertically; the
            // visual uses a fixed-height slot so only the card/avatar varies.
            VStack(spacing: 14) {
                mainVisual
                    .frame(maxWidth: .infinity)
                    .frame(height: 195)

                actionIcon

                Text(caption)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Open button pinned to the bottom.
            Link(destination: openURL) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.forward.app")
                    Text("Open on GitHub")
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .frame(height: 44)
                .background(.white.opacity(0.12), in: Capsule())
            }
            .padding(.bottom, 44)
        }
        .task(id: activity.targetName) {
            await loadIfNeeded()
        }
    }

    private var openURL: URL {
        if activity.kind == .forkedRepository {
            return original?.url ?? activity.targetURL
        }
        return activity.targetURL
    }

    private var caption: String {
        if activity.kind == .forkedRepository {
            let actor = activity.actor.username ?? activity.actor.displayName ?? "Someone"
            let subject = original?.name ?? activity.targetName
            return "\(actor) forked \(subject)"
        }
        return activity.summary
    }

    @ViewBuilder
    private var mainVisual: some View {
        if activity.kind == .followed {
            userCard
        } else if activity.kind == .forkedRepository {
            if let original {
                repoCard(name: original.name, description: original.description, avatarURL: Self.ownerAvatarURL(for: original.name), language: nil, stars: nil)
            } else if loading {
                loadingCard
            } else {
                repoCard(name: activity.targetName, description: activity.repoDescription, avatarURL: activity.targetAvatarURL, language: activity.repoLanguage, stars: activity.repoStars)
            }
        } else {
            repoCard(name: activity.targetName, description: activity.repoDescription, avatarURL: activity.targetAvatarURL, language: activity.repoLanguage, stars: activity.repoStars)
        }
    }

    private var userCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                CachedAsyncImage(url: activity.targetAvatarURL) {
                    userCardPlaceholder
                } failure: {
                    userCardPlaceholder
                }
                .frame(width: 48, height: 48)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(activity.followUserDisplayName ?? activity.targetName)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("@\(activity.targetName)")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer(minLength: 0)
            }

            if let bio = activity.followUserBio {
                Text(bio)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(3)
            }

            HStack(spacing: 16) {
                userStat(activity.followUserRepos, label: "Repositories")
                userStat(activity.followUserFollowers, label: "Followers")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        }
        .padding(.horizontal, 24)
    }

    private var userCardPlaceholder: some View {
        ZStack {
            Color.white.opacity(0.08)
            Image(systemName: "person.fill")
                .font(.system(size: 18))
                .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func userStat(_ value: String?, label: String) -> some View {
        HStack(spacing: 6) {
            Text(value ?? "–")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.6))
        }
    }

    private var languageColor: Color? {
        guard let hex = activity.repoLanguageColor,
              hex.hasPrefix("#"), hex.count == 7,
              let value = Int(hex.dropFirst(), radix: 16)
        else { return nil }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0,
        )
    }

    private var actionIcon: some View {
        Image(systemName: Self.systemImage(for: activity.kind))
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(maxWidth: .infinity)
    }

    private var loadingCard: some View {
        VStack(spacing: 12) {
            ProgressView().tint(.white)
            Text("Resolving original repo…")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
        }
        .frame(height: 140)
        .frame(maxWidth: .infinity)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 24)
    }

    private func repoCard(name: String, description: String?, avatarURL: URL?, language: String?, stars: String?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                CachedAsyncImage(url: avatarURL) {
                    Color.white.opacity(0.08)
                } failure: {
                    Color.white.opacity(0.08)
                }
                .frame(width: 40, height: 40)
                .clipShape(Circle())

                Text(name)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 0)

                if let stars {
                    HStack(spacing: 4) {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                        Text(stars)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }
            }

            if let description {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(4)
            }

            if let language {
                HStack(spacing: 6) {
                    Circle().fill(languageColor ?? .white.opacity(0.7)).frame(width: 8, height: 8)
                    Text(language)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        }
        .padding(.horizontal, 24)
    }

    private func loadIfNeeded() async {
        guard activity.kind == .forkedRepository, original == nil, !failed, !loading else { return }
        loading = true
        defer { loading = false }
        if let cached = GitHubOriginalCache.cached(forFork: activity.targetName) {
            original = cached
            return
        }
        if let repo = await GitHubOriginalCache.load(forFork: activity.targetName) {
            original = repo
        } else {
            failed = true
        }
    }

    private static func ownerAvatarURL(for name: String) -> URL? {
        guard let owner = name.split(separator: "/").first else { return nil }
        return URL(string: "https://github.com/\(owner).png?size=192")
    }

    private static func systemImage(for kind: GitHubActivityKind) -> String {
        switch kind {
        case .starredRepository: "star.fill"
        case .followed: "person.badge.plus"
        case .forkedRepository: "arrow.triangle.branch"
        case .createdRepository: "folder.badge.plus"
        case .unknown: "chevron.left.forwardslash.chevron.right"
        }
    }
}

// MARK: - StoryBarItem Provider Extensions

@MainActor private extension StoryBarItem {
    var slideCount: Int {
        switch self {
        case let .instagram(reel): reel.slides.count
        case .spotify: 1
        case let .github(group): group.activities.count
        }
    }

    var isInstagram: Bool {
        if case .instagram = self { return true }
        return false
    }

    var isGitHub: Bool {
        if case .github = self { return true }
        return false
    }

    var avatarCacheKey: String {
        switch self {
        case let .instagram(reel): "instagram-avatar-\(reel.user.id)"
        case let .spotify(item): "spotify-avatar-\(item.userURI)"
        case let .github(group): "github-avatar-\(group.actor.id)"
        }
    }

    @ViewBuilder
    func makeSlideContent(
        slideIndex: Int,
        pulsePhase: Double,
        rotationPhase _: Double,
        rotationDegrees: Double,
        loadingArtworkPulse: Binding<Bool>,
        feedService: FeedService,
        player: AVPlayer?,
        playerStatus: UnifiedStoryViewer.PlayerStatus,
        reduceMotion: Bool,
        spotifySavedStatus: Binding<[String: Bool]>,
        spotifySavingTrackIds: Binding<Set<String>>,
        spotifyClient: SpotifyClient,
        onInstagramSlideLoaded: @escaping (String) -> Void,
    ) -> some View {
        switch self {
        case let .instagram(reel):
            instagramSlideContent(reel: reel, slideIndex: slideIndex, feedService: feedService, player: player, onSlideLoaded: onInstagramSlideLoaded)
        case let .spotify(item):
            spotifySlideContent(
                item: item,
                pulsePhase: pulsePhase,
                rotationDegrees: rotationDegrees,
                loadingArtworkPulse: loadingArtworkPulse,
                playerStatus: playerStatus,
                reduceMotion: reduceMotion,
                spotifySavedStatus: spotifySavedStatus,
                spotifySavingTrackIds: spotifySavingTrackIds,
                spotifyClient: spotifyClient,
            )
        case let .github(group):
            githubSlideContent(group: group, slideIndex: slideIndex)
        }
    }

    @ViewBuilder
    private func githubSlideContent(group: GitHubActivityGroup, slideIndex: Int) -> some View {
        if group.activities.indices.contains(slideIndex) {
            let activity = group.activities[slideIndex]
            GitHubStoryContent(activity: activity)
                .id(activity.id)
        } else {
            Color.black
        }
    }

    @ViewBuilder
    private func instagramSlideContent(
        reel: InstagramStoryReel,
        slideIndex: Int,
        feedService: FeedService,
        player: AVPlayer?,
        onSlideLoaded: @escaping (String) -> Void,
    ) -> some View {
        if !reel.slides.isEmpty, reel.slides.indices.contains(slideIndex) {
            let slide = reel.slides[slideIndex]
            ZStack(alignment: .bottom) {
                if slide.isVideo, let player {
                    StoryVideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    CachedAsyncImage(url: slide.imageURL, contentMode: .fit, onComplete: { onSlideLoaded(slide.id) }) {
                        Color.gray.opacity(0.3)
                    } failure: {
                        Color.gray.opacity(0.3)
                    }
                }

                VStack(spacing: 10) {
                    if let music = slide.music {
                        musicMetadataView(music)
                    }

                    // On a photo, placed mentions are links where they're drawn; the rest stay chips.
                    let chipMentions = slide.isVideo ? slide.mentions : slide.mentions.filter { $0.position == nil }
                    if !chipMentions.isEmpty || !slide.links.isEmpty {
                        storyMetadataLinks(mentions: chipMentions, links: slide.links, feedService: feedService)
                    }

                    if let embedURL = slide.embedURL {
                        Link(destination: embedURL) {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.up.forward.app")
                                    .font(.title3)
                                Text(slide.embedLabel ?? "Open post")
                                    .font(.subheadline.weight(.medium))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(.black.opacity(0.45), in: Capsule())
                            .overlay {
                                Capsule()
                                    .stroke(.white.opacity(0.18), lineWidth: 1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 42)
            }
        } else {
            Color.gray.opacity(0.3)
                .overlay {
                    ProgressView()
                        .tint(.white)
                }
        }
    }

    private func storyMetadataLinks(mentions: [InstagramStoryMention], links: [InstagramStoryLink], feedService: FeedService) -> some View {
        HStack(spacing: 8) {
            ForEach(mentions.prefix(3), id: \.self) { mention in
                if let actor = mention.actor {
                    NavigationLink {
                        ProfileDetailView(actor: actor, feedService: feedService)
                    } label: {
                        storyPillText("@\(mention.username)", systemImage: "person.crop.circle")
                    }
                } else {
                    storyPillText("@\(mention.username)", systemImage: "person.crop.circle")
                }
            }

            ForEach(links.prefix(2), id: \.self) { link in
                Link(destination: link.url) {
                    storyPillText(link.title, systemImage: "link")
                }
            }
        }
        .lineLimit(1)
    }

    private func musicMetadataView(_ music: InstagramStoryMusic) -> some View {
        HStack(spacing: 10) {
            if let artworkURL = music.artworkURL {
                CachedAsyncImage(url: artworkURL) {
                    musicArtworkPlaceholder
                } failure: {
                    musicArtworkPlaceholder
                }
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            Image(systemName: "music.note")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.82))

            VStack(alignment: .leading, spacing: 1) {
                Text(music.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let artist = music.artist {
                    Text(artist)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 360)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        }
    }

    private var musicArtworkPlaceholder: some View {
        ZStack {
            Color.white.opacity(0.12)
            Image(systemName: "music.note")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    private func storyPillText(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(text)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.black.opacity(0.45), in: Capsule())
        .overlay {
            Capsule()
                .stroke(.white.opacity(0.14), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func spotifySlideContent(
        item: SpotifyActivityItem,
        pulsePhase: Double,
        rotationDegrees: Double,
        loadingArtworkPulse: Binding<Bool>,
        playerStatus _: UnifiedStoryViewer.PlayerStatus,
        reduceMotion: Bool,
        spotifySavedStatus: Binding<[String: Bool]>,
        spotifySavingTrackIds: Binding<Set<String>>,
        spotifyClient: SpotifyClient,
    ) -> some View {
        let trackId = item.trackURI
            .replacingOccurrences(of: "spotify:track:", with: "")
            .replacingOccurrences(of: "spotify:album:", with: "")
            .replacingOccurrences(of: "spotify:playlist:", with: "")
            .replacingOccurrences(of: "spotify:artist:", with: "")
            .replacingOccurrences(of: "spotify:user:", with: "")
            .replacingOccurrences(of: "spotify:socialsession:", with: "")
        let saved = spotifySavedStatus.wrappedValue[trackId]
        let isSaving = spotifySavingTrackIds.wrappedValue.contains(trackId)
        VStack(spacing: 32) {
            Spacer()

            ZStack {
                SpotifyPulseRing(
                    phase: pulsePhase,
                    maxPhase: pulseDuration(item.musicAnimation),
                    scale: spotifyPulseScale(item.musicAnimation),
                    opacity: spotifyPulseOpacity(item.musicAnimation),
                    size: 260,
                )

                CachedAsyncImage(url: item.imageURL) {
                    Color.gray.opacity(loadingArtworkPulse.wrappedValue ? 0.26 : 0.12)
                        .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: loadingArtworkPulse.wrappedValue)
                } failure: {
                    ZStack {
                        Color.white.opacity(0.08)
                        Image(systemName: "music.note")
                            .font(.system(size: 60))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
                .frame(width: 280, height: 280)
                .clipShape(Circle())
                .overlay {
                    Circle()
                        .stroke(.white.opacity(0.15), lineWidth: 1)
                }
                .rotationEffect(.degrees(reduceMotion ? 0 : rotationDegrees))
            }

            trackInfoView(item: item)

            if let trackURL = item.trackURL {
                HStack(spacing: 12) {
                    Link(destination: trackURL) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.up.forward.app")
                                .font(.title3)
                            Text("Open in Spotify")
                                .font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .frame(height: 44)
                        .background(.white.opacity(0.12), in: Capsule())
                    }

                    if saved == true {
                        Button {
                            spotifySavingTrackIds.wrappedValue.insert(trackId)
                            Task {
                                let removed = await spotifyClient.removeTrack(trackId: trackId)
                                spotifySavingTrackIds.wrappedValue.remove(trackId)
                                if removed {
                                    spotifySavedStatus.wrappedValue[trackId] = false
                                    playSpotifySaveHaptic()
                                }
                            }
                        } label: {
                            Group {
                                if isSaving {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "checkmark")
                                        .font(.title3.weight(.semibold))
                                }
                            }
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.green, in: Circle())
                        }
                        .disabled(isSaving)
                        .accessibilityLabel("Remove from Liked Songs")
                    } else {
                        Button {
                            spotifySavingTrackIds.wrappedValue.insert(trackId)
                            Task {
                                let saved = await spotifyClient.saveTrack(trackId: trackId)
                                spotifySavingTrackIds.wrappedValue.remove(trackId)
                                if saved {
                                    spotifySavedStatus.wrappedValue[trackId] = true
                                    playSpotifySaveHaptic()
                                }
                            }
                        } label: {
                            Group {
                                if isSaving {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "plus")
                                        .font(.title3.weight(.semibold))
                                }
                            }
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(0.12), in: Capsule())
                        }
                        .disabled(isSaving)
                        .accessibilityLabel("Save track")
                    }
                }
            }

            Spacer()
        }
    }

    private func trackInfoView(item: SpotifyActivityItem) -> some View {
        let trackText = item.artistName.map { "\(item.trackName) — \($0)" } ?? item.trackName

        return VStack(spacing: 4) {
            Text(trackText)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)

            if let album = item.albumName {
                Text(album)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }

            if let contextName = item.contextName, contextName != item.albumName {
                Text("From \(contextName)")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
        }
        .frame(height: 84)
        .padding(.horizontal, 32)
    }

    private func tempo(_ animation: MusicAnimationMetadata?) -> Double {
        guard let tempo = animation?.tempo, tempo > 0 else { return 108 }
        return min(max(tempo, 60), 190)
    }

    private func pulseDuration(_ animation: MusicAnimationMetadata?) -> TimeInterval {
        min(max((60 / tempo(animation)) * 2, 0.65), 1.55)
    }

    private func loudnessIntensity(_ animation: MusicAnimationMetadata?) -> Double {
        guard let loudness = animation?.loudness else { return 0.58 }
        return min(max((loudness + 24) / 18, 0.22), 1)
    }

    private func confidence(_ animation: MusicAnimationMetadata?) -> Double {
        min(max(animation?.tempoConfidence ?? 0.55, 0.3), 1)
    }

    private func spotifyPulseScale(_ animation: MusicAnimationMetadata?) -> Double {
        0.98 + loudnessIntensity(animation) * 0.36
    }

    private func spotifyPulseOpacity(_ animation: MusicAnimationMetadata?) -> Double {
        min((0.72 + loudnessIntensity(animation) * 0.28) * confidence(animation), 1)
    }
}

@MainActor
private func playSpotifySaveHaptic() {
    #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    #endif
}

@MainActor
private func playStoryLikeHaptic() {
    #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    #endif
}

/// Mentions as links where the story draws them, as Instagram shows them: an underline under the sticker's text
/// that opens the person's profile, placed in the photo's fitted 9:16 frame and turned with the sticker. In the
/// viewer's overlay, above the story's tap and swipe gesture, which took the links' touches inside it.
private struct StoryInlineMentionLinks: View {
    let mentions: [InstagramStoryMention]
    let feedService: FeedService

    var body: some View {
        GeometryReader { proxy in
            let frame = Self.mediaFrame(in: proxy.size)
            ForEach(mentions, id: \.self) { mention in
                if let position = mention.position, let actor = mention.actor {
                    let width = position.width * frame.width
                    let height = position.height * frame.height
                    NavigationLink {
                        ProfileDetailView(actor: actor, feedService: feedService)
                    } label: {
                        Rectangle()
                            .fill(.clear)
                            .overlay(alignment: .bottom) {
                                // The sticker's box runs a little below its text.
                                Capsule()
                                    .fill(.white)
                                    .frame(height: 2)
                                    .shadow(color: .black.opacity(0.5), radius: 1)
                                    .padding(.bottom, height * 0.12)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(width: width, height: height)
                    .rotationEffect(.degrees(position.rotation))
                    .position(x: frame.minX + position.x * frame.width, y: frame.minY + position.y * frame.height)
                    .accessibilityLabel("@\(mention.username)")
                    .accessibilityHint("Opens their profile")
                }
            }
        }
    }

    /// Where a 9:16 story sits in `size` when fitted, as the photo is shown.
    static func mediaFrame(in size: CGSize) -> CGRect {
        let aspect: CGFloat = 9 / 16
        let width = min(size.width, size.height * aspect)
        let height = width / aspect
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }
}

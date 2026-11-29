import StupidSocialCore
import SwiftUI

/// Who viewed one of the user's own Instagram stories, as Instagram's "Who viewed this story": each viewer's
/// picture (a heart on it when they liked the story), username and name, loaded a page at a time.
struct StoryViewersSheet: View {
    let slide: InstagramStorySlide
    let load: (String, String?) async throws -> InstagramStoryViewersPage

    @Environment(\.dismiss) private var dismiss
    @State private var viewers: [InstagramStoryViewer] = []
    @State private var nextMaxID: String?
    @State private var totalCount: Int?
    @State private var hasLoaded = false
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if !viewers.isEmpty {
                    Section("Who viewed this story") {
                        ForEach(viewers) { viewer in
                            StoryViewerRow(viewer: viewer)
                                .onAppear {
                                    if viewer.id == viewers.last?.id { loadMore() }
                                }
                        }
                        if nextMaxID != nil {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .overlay {
                if viewers.isEmpty {
                    if let errorMessage {
                        ContentUnavailableView {
                            Label("Couldn't Load Viewers", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(errorMessage)
                        } actions: {
                            Button("Try Again") { loadMore() }
                        }
                    } else if hasLoaded {
                        ContentUnavailableView("No Viewers Yet", systemImage: "eye", description: Text("People who view this story will appear here."))
                    } else {
                        ProgressView()
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { loadMore() }
    }

    private var title: String {
        let count = totalCount ?? slide.viewerCount
        guard let count else { return "Viewers" }
        return count == 1 ? "1 Viewer" : "\(count) Viewers"
    }

    /// The first page, or the next one once the list reaches its end.
    private func loadMore() {
        guard !isLoading, !hasLoaded || nextMaxID != nil else { return }
        isLoading = true
        errorMessage = nil
        let maxID = nextMaxID
        Task {
            do {
                let page = try await load(slide.id, maxID)
                let known = Set(viewers.map(\.id))
                viewers += page.viewers.filter { !known.contains($0.id) }
                nextMaxID = page.nextMaxID
                totalCount = page.totalCount ?? totalCount
                hasLoaded = true
            } catch {
                errorMessage = "Check your connection and try again."
                // Without a cursor, the "Try Again" button retries the first page.
                if !hasLoaded { nextMaxID = nil }
            }
            isLoading = false
        }
    }
}

private struct StoryViewerRow: View {
    let viewer: InstagramStoryViewer

    var body: some View {
        HStack(spacing: 12) {
            ActorAvatar(
                actor: NotificationActor(
                    id: viewer.id,
                    network: .instagram,
                    username: viewer.username,
                    displayName: viewer.fullName,
                    avatarURL: viewer.avatarURL,
                ),
                size: 44,
            )
            .overlay(alignment: .bottomTrailing) {
                if viewer.hasLiked {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(.red, in: Circle())
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                        .offset(x: 3, y: 3)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(viewer.username)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                if let fullName = viewer.fullName {
                    Text(fullName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(viewer.hasLiked ? "Liked your story" : "")
    }
}

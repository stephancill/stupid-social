import StupidSocialCore
import SwiftUI

/// Settings → Voice Messages: the languages tinyasr transcribes voice messages in. Adding one downloads its model.
struct VoiceTranscriptionView: View {
    @ObservedObject private var store = VoiceLanguageStore.shared
    @State private var query = ""

    var body: some View {
        List {
            let added = matching(store.installed)
            if !added.isEmpty {
                Section("Added") {
                    ForEach(added) { language in
                        row(language)
                            .swipeActions {
                                Button("Remove", role: .destructive) { store.remove(language) }
                            }
                    }
                }
            }

            Section {
                ForEach(matching(Self.byName).filter { !store.installed.contains($0) }) { language in
                    row(language)
                }
            } header: {
                Text("Languages")
            } footer: {
                Text("Voice messages are transcribed on your device, in the language they're heard in. Long-press a voice message to choose another.\n\nUses [tinyasr](https://github.com/dkaraush/tinyasr), licensed under the GNU GPL v3.")
            }
        }
        .searchable(text: $query)
        .navigationTitle("Transcription")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Couldn't Add Language", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    /// The user's own languages first.
    private static let byName: [VoiceLanguage] = {
        let yours = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode }
        let sorted = VoiceLanguage.all.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        let first = sorted.filter { language in language.locale.language.languageCode.map(yours.contains) ?? false }
        return first + sorted.filter { !first.contains($0) }
    }()

    private func matching(_ languages: [VoiceLanguage]) -> [VoiceLanguage] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? languages : languages.filter { $0.name.localizedStandardContains(query) }
    }

    @ViewBuilder private func row(_ language: VoiceLanguage) -> some View {
        let state = store.state(of: language)
        let size = store.downloadSize(of: language)
        HStack {
            Text(language.name)
            Spacer()
            if size > 0 {
                Text(size, format: .byteCount(style: .file))
                    .foregroundStyle(.secondary)
            }
            switch state {
            case .installed:
                Menu {
                    Button("Remove", systemImage: "trash", role: .destructive) { store.remove(language) }
                } label: {
                    icon("checkmark")
                }
                .accessibilityLabel("\(language.name), Added")
            case .notInstalled:
                Button { store.add(language) } label: { icon("arrow.down.circle") }
                    .accessibilityLabel("Add \(language.name)")
            case .waiting, .downloading:
                Button { store.remove(language) } label: {
                    icon("stop.fill")
                        .font(.system(size: 8))
                        .overlay { ring(state) }
                }
                .accessibilityLabel("Stop Adding \(language.name)")
            }
        }
        .buttonStyle(.borderless)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
    }

    private func ring(_ state: VoiceLanguageStore.State) -> some View {
        let progress = if case let .downloading(progress) = state { progress } else { 0.0 }
        return ZStack {
            Circle().stroke(.quaternary, lineWidth: 2)
            Circle().trim(from: 0, to: progress)
                .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.2), value: progress)
        }
        .frame(width: 20, height: 20)
    }
}

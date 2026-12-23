//
//  PlaylistModals.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// Naming a playlist or a station. The name is written in the lettering it will have.
struct NameSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let actionTitle: String
    let prompt: String
    /// True where an empty name has a meaning of its own, such as a station going back to its automatic one.
    let allowsEmptyName: Bool
    let onSave: (String) -> Void

    @State private var name: String
    @FocusState private var isFocused: Bool

    init(
        title: String,
        actionTitle: String,
        initialName: String = "",
        prompt: String = "Playlist name",
        allowsEmptyName: Bool = false,
        onSave: @escaping (String) -> Void
    ) {
        self.title = title
        self.actionTitle = actionTitle
        self.prompt = prompt
        self.allowsEmptyName = allowsEmptyName
        self.onSave = onSave
        _name = State(initialValue: initialName)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { allowsEmptyName || !trimmedName.isEmpty }

    var body: some View {
        NavigationStack {
            VStack(spacing: 28) {
                TextField(prompt, text: $name, axis: .vertical)
                    .font(ShaudiTheme.scriptFont(size: 38, relativeTo: .title, for: name))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.sentences)
                    .submitLabel(.done)
                    .focused($isFocused)
                    .padding(.bottom, 8)
                    .overlay(alignment: .bottom) { Rectangle().fill(ShaudiTheme.accentText.opacity(0.6)).frame(height: 1) }
                    .onChange(of: name) { _, text in
                        // A name can wrap, but Return finishes it.
                        guard text.contains("\n") else { return }
                        name = text.replacing("\n", with: "")
                        save()
                    }

                Button(actionTitle, action: save)
                    .buttonStyle(MainButtonStyle())
                    .disabled(!canSave)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.top, 20)
            .background(ShaudiTheme.sheetBackground)
            .shaudiTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .tint(ShaudiTheme.accentText)
        .presentationDetents([.height(280), .large])
        .presentationBackground(ShaudiTheme.sheetBackground)
        .onAppear { isFocused = true }
    }

    private func save() {
        guard canSave else { return }
        onSave(trimmedName)
        dismiss()
    }
}

/// Every playlist with its cover; a tap puts the song in or takes it out again.
struct AddToPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Query(sort: \Playlist.dateCreated, order: .reverse)
    private var playlists: [Playlist]
    @Query(sort: \Track.dateAdded, order: .reverse)
    private var libraryTracks: [Track]

    var track: Track?
    var playable: PlayableTrack?

    @State private var isNamingPlaylist = false
    @State private var errorMessage: String?
    @State private var changes = 0

    var body: some View {
        NavigationStack {
            List {
                Button { isNamingPlaylist = true } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "plus")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(ShaudiTheme.accentText)
                            .frame(width: 56, height: 56)
                            .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        Text("New playlist")
                            .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline))
                            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    }
                }
                .buttonStyle(.plain)
                .pageRow(top: 6, bottom: 6)

                ForEach(playlists) { playlist in
                    let isIn = contains(playlist)
                    Button { toggle(playlist) } label: {
                        HStack(spacing: 14) {
                            PlaylistArtworkView(playlist: playlist)
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(playlist.name)
                                    .font(ShaudiTheme.scriptFont(size: 24, relativeTo: .title3, for: playlist.name))
                                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                                    .lineLimit(2)
                                PlaylistLength(playlist: playlist)
                                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: isIn ? "checkmark.circle.fill" : "plus.circle")
                                .font(.title2)
                                .foregroundStyle(isIn ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(isIn ? .isSelected : [])
                        .accessibilityHint(isIn ? "Takes the song out" : "Adds the song")
                    }
                    .buttonStyle(.plain)
                .pageRow(top: 6, bottom: 6)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(ShaudiTheme.sheetBackground)
            .shaudiTitle("Add to playlist")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(ShaudiTheme.accentText)
        .presentationDetents([.medium, .large])
        .presentationBackground(ShaudiTheme.sheetBackground)
        .sensoryFeedback(.selection, trigger: changes)
        .sheet(isPresented: $isNamingPlaylist) {
            NameSheet(title: "New playlist", actionTitle: "Create and add") { name in
                let playlist = Playlist(name: name)
                modelContext.insert(playlist)
                if add(to: playlist) { dismiss() } else { modelContext.delete(playlist) }
            }
        }
        .alert("Couldn’t Add to Playlist", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "Please try again.")
        }
    }

    private var videoID: String? {
        let id = (playable?.youtubeVideoID ?? track?.youtubeVideoID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    private func contains(_ playlist: Playlist) -> Bool {
        guard let videoID else { return false }
        return playlist.tracks.contains { $0.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines) == videoID }
    }

    private func toggle(_ playlist: Playlist) {
        if contains(playlist) {
            playlist.tracks.removeAll { $0.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines) == videoID }
            changes += 1
        } else {
            add(to: playlist)
        }
    }

    @discardableResult
    private func add(to playlist: Playlist) -> Bool {
        do {
            try TrackPersistence.promoteOrReuse(
                transientTrack: track,
                playableTrack: playable,
                in: modelContext,
                targetPlaylist: playlist,
                existingLibraryTracks: libraryTracks
            )
            changes += 1
            return true
        } catch {
            errorMessage = "The song couldn’t be added. Please try again."
            return false
        }
    }
}

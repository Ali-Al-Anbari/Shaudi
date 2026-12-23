//
//  RadioSheets.swift
//  Shaudi
//

import SwiftData
import SwiftUI

struct RadioRenameSheet: View {
    let station: RadioStation
    @ObservedObject var store: RadioStationStore

    var body: some View {
        NameSheet(title: "Rename station", actionTitle: "Save", initialName: station.displayName, prompt: "Station name") { name in
            store.rename(station.id, to: name)
        }
    }
}

struct RadioPlaylistPicker: View {
    let onPick: (Playlist) -> Void
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Playlist.name) private var playlists: [Playlist]

    var body: some View {
        let playlists = playlists.filter { !$0.tracks.isEmpty }
        NavigationStack {
            List(playlists) { playlist in
                Button {
                    dismiss()
                    onPick(playlist)
                } label: {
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
                        RadioSignalMark(size: 24, tint: ShaudiTheme.accentText)
                    }
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
                .buttonStyle(.plain)
                .pageRow(top: 6, bottom: 6)
            }
            .listStyle(.plain)
            .overlay {
                if playlists.isEmpty {
                    QuietNote(
                        systemImage: "music.note.list", title: "No playlists yet",
                        message: "Once a playlist has songs, a station can grow from it."
                    )
                }
            }
            .shaudiTitle("From a playlist")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .shaudiSheet()
        }
    }
}

struct RadioDefaultsView: View {
    @ObservedObject var store: RadioStationStore
    @Environment(\.dismiss) private var dismiss
    @State private var availability = RadioAvailability()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text("Every station follows this dial until you turn its own. Stations you have set yourself stay as they are.")
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    RadioTuningControls(
                        tuning: Binding(get: { store.defaults }, set: { store.setDefaults($0) }),
                        availability: availability
                    )
                }
                .padding(ShaudiTheme.margin)
            }
            .scrollIndicators(.hidden)
            .shaudiTitle("Radio defaults")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .shaudiSheet()
        }
        .task { availability = await RadioAvailability.current() }
    }
}

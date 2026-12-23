//
//  CatalogRoute.swift
//  Shaudi
//

import SwiftUI

// Every song menu can lead to its artist, wherever it is opened. The page around it says how: most push the artist's page,
// the player shows it in a window of its own.

@MainActor @Observable
final class CatalogRoute {
    var artist: ArtistCredit?
    var album: CatalogAlbum?
    /// The artist whose page this is; nothing on it leads to where the listener already is.
    fileprivate(set) var here: ArtistRef?

    func isElsewhere(_ credit: ArtistCredit) -> Bool {
        guard let here else { return true }
        return credit.artist?.id != here.id && (credit.artist?.deezerID != nil || SongNormalization.text(credit.name) != SongNormalization.text(here.name))
    }
}

/// Opens artists and albums on the page's own navigation stack.
struct CatalogRoutes: ViewModifier {
    var here: ArtistRef?
    @State private var route = CatalogRoute()

    func body(content: Content) -> some View {
        content
            .environment(route)
            .navigationDestination(item: $route.artist) { ArtistView(credit: $0) }
            .navigationDestination(item: $route.album) { AlbumView(album: $0) }
            .onChange(of: here, initial: true) { route.here = here }
    }
}

/// An artist's page over the player or the queue; closing it leads back to the song.
struct ArtistSheet: View {
    let credit: ArtistCredit
    /// No tray lies over this window, and it is always in sight.
    @State private var navigator = AppNavigator()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ArtistView(credit: credit)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.tint(.primary) } }
        }
        .environment(navigator)
        .tint(ShaudiTheme.accentText)
    }
}

/// "Go to Artist", or a choice when a song has several.
struct GoToArtistItems: View {
    let artists: [ArtistCredit]
    @Environment(CatalogRoute.self) private var route: CatalogRoute?

    var body: some View {
        if let route {
            let artists = artists.filter(route.isElsewhere)
            if artists.count > 1 {
                Menu("Go to Artist", systemImage: "music.microphone") {
                    ForEach(artists) { artist in Button(artist.name) { route.artist = artist } }
                }
            } else if let artist = artists.first {
                Button("Go to Artist", systemImage: "music.microphone") { route.artist = artist }
            }
        }
    }
}

/// Who a song or an album is by, as a way to their page.
struct ArtistLine: View {
    let text: String
    let artists: [ArtistCredit]
    @Environment(CatalogRoute.self) private var route: CatalogRoute?

    var body: some View {
        if let route, artists.count > 1 {
            Menu {
                ForEach(artists) { artist in Button(artist.name) { route.artist = artist } }
            } label: { label }
                .accessibilityHint("Lets you choose an artist")
        } else if let route, let artist = artists.first {
            Button { route.artist = artist } label: { label }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the artist’s page")
        } else {
            Text(text)
        }
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(text).multilineTextAlignment(.leading)
            Image(systemName: "chevron.forward")
                .font(.caption2.weight(.bold))
                .opacity(0.6)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .padding(.vertical, -8)
    }
}

extension ArtistCredit {
    /// Everyone a written credit names. A name that could be one band or two artists is offered whole first.
    static func all(in credit: String?, song: String?) -> [ArtistCredit] {
        guard let credit, !credit.isEmpty else { return [] }
        let parsed = RecommendationEngine.parseArtistCredit(credit)
        let names = parsed.explicitArtists.count > 1 ? parsed.explicitArtists : [credit] + (parsed.fallbackArtists.count > 1 ? parsed.fallbackArtists : [])
        return names.map { ArtistCredit(name: $0, song: song) }
    }

    static func all(of track: Track) -> [ArtistCredit] {
        if let song = track.catalogSong { return all(of: song) }
        return all(in: track.displayArtist, song: MusicMetadataText.nameAndDetail(track.displayTitle).name)
    }

    static func all(of song: CatalogSong) -> [ArtistCredit] {
        var seen = Set<String>()
        return song.artists.filter { seen.insert($0.artist?.id ?? $0.name).inserted }.map { ArtistCredit($0, song: song.title) }
    }
}

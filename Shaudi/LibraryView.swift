//
//  LibraryView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// Coming home: the listener's picture with a line written across it, the playlist that played last, and the songs that
/// play most.
struct LibraryView: View {
    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Query(sort: \Track.dateAdded, order: .reverse)
    private var tracks: [Track]

    @Query(sort: \Playlist.dateCreated, order: .reverse)
    private var playlists: [Playlist]

    @StateObject private var search = LocalSearchModel()
    @ObservedObject private var radioStations = RadioStationStore.shared
    @State private var router = SongRouter()
    @State private var isSearching = false
    @State private var isChoosingBanner = false
    @State private var isShowingCollection = false
    @State private var isShowingStats = false
    @State private var openPlaylist: Playlist?
    @State private var bannerLight: Color?
    @State private var size = CGSize(width: 393, height: 852)
    @State private var topInset: CGFloat = 59
    @Namespace private var covers

    static let loveMessages = ["made with love", "For my little macaroon", "love lives here", "don't forget bf!!", "you're my favorite", "♡"]

    /// One line a day, in turn, so every one of them is read again and again.
    private var lineOfTheDay: String {
        let day = Calendar.current.ordinality(of: .day, in: .era, for: .now) ?? 0
        return Self.loveMessages[day % Self.loveMessages.count]
    }

    /// Last played first, then the newest.
    private var recentPlaylists: [Playlist] {
        playlists.enumerated().sorted { first, second in
            let (a, b) = (first.element.lastPlayedAt ?? .distantPast, second.element.lastPlayedAt ?? .distantPast)
            return a == b ? first.offset < second.offset : a > b
        }
        .map(\.element)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isSearching { searchPage } else { homePage }
            }
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(item: $openPlaylist) { playlist in
                PlaylistDetailView(playlist: playlist)
                    .navigationTransition(.zoom(sourceID: playlist.persistentModelID, in: covers))
            }
            .navigationDestination(isPresented: $isShowingCollection) { CollectionView() }
            .navigationDestination(isPresented: $isShowingStats) { ListeningStatsView() }
            .songRoutes(router, origin: .library) { LibrarySort.selected.sorted(tracks) }
        }
        .onAppear(perform: registerLibraryArtists)
        .onChange(of: tracks.count) {
            registerLibraryArtists()
            if search.isActive { prepareSearch() }
        }
        .onChange(of: playlists.count) { if search.isActive { prepareSearch() } }
        .onChange(of: radioStations.stations) { if search.isActive { prepareSearch() } }
        .bannerPicker(isPresented: $isChoosingBanner)
        .tint(appearanceSettings.primaryTextColor)
    }

    /// The picture and its light run on behind the notch.
    private var sideInset: CGFloat { navigator?.sideInset ?? 0 }

    // MARK: Home

    private var homePage: some View {
        let ranked = LibrarySort.mostPlayed.sorted(tracks)
        let recent = recentPlaylists
        let light = ShaudiTheme.roomLight(bannerLight ?? appearanceSettings.primaryColor)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                banner(light)
                    .id(PageTop.id)

                VStack(alignment: .leading, spacing: 0) {
                    if let last = recent.first {
                        PageLead(name: last.name, id: last.persistentModelID, covers: covers) {
                            openPlaylist = last
                        } cover: {
                            PlaylistArtworkView(playlist: last)
                        } details: {
                            PlaylistLength(playlist: last)
                        } playButton: {
                            if !last.tracks.isEmpty { PlaylistPlayButton(playlist: last, size: 52) }
                        }
                            .padding(.top, 18)
                        otherPlaylists(Array(recent.dropFirst().prefix(4)))
                        if recent.count > 5 {
                            Button("All \(recent.count) playlists") { navigator?.tab = .playlists }
                                .buttonStyle(QuietButtonStyle())
                                .padding(.top, 18)
                        }
                    }

                    if ranked.isEmpty {
                        QuietNote(
                            systemImage: "heart",
                            title: "It’s still quiet in here",
                            message: "Find a song you both know and save it. It will be waiting here.",
                            actionTitle: "Find Your First Song"
                        ) { navigator?.tab = .search }
                            .padding(.top, 24)
                    } else {
                        collection(ranked)
                    }

                    signature
                }
                .padding(.horizontal, ShaudiTheme.margin)
            }
            .background(alignment: .top) { roomLight(light) }
        }
        .scrollIndicators(.hidden)
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
        .clockFade()
        .background(ShaudiTheme.dashboardBackground)
    }

    private func banner(_ light: Color) -> some View {
        // The picture keeps the shape it was cropped to; only a wide, low window trims it further.
        let height = min(size.width / ArtworkStorage.bannerAspectRatio, size.height * 0.45)
        return LibraryBanner(light: $bannerLight) { isChoosingBanner = true }
            .frame(height: height)
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: light, location: 0), .init(color: light.opacity(0), location: 0.2),
                        .init(color: light.opacity(0), location: 0.42), .init(color: light.opacity(0.72), location: 0.76),
                        .init(color: light, location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .padding(.horizontal, -sideInset)
            .overlay(alignment: .bottomLeading) {
                Group {
                    if lineOfTheDay == "♡" { LooseHearts() } else { Text(lineOfTheDay) }
                }
                    .font(ShaudiTheme.scriptFont(size: 38, relativeTo: .largeTitle))
                    .foregroundStyle(.white)
                    .shadow(color: ShaudiTheme.dashboardBackground.opacity(0.6), radius: 8)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, ShaudiTheme.margin)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { isSearching = true }
                    prepareSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                        .frame(width: 46, height: 46)
                        .shaudiGlassSurface(in: Circle(), isInteractive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(RadioPressStyle())
                .accessibilityLabel("Search your Library")
                .padding(.trailing, 16)
                .padding(.top, 14)
            }
            .padding(.top, max(0, topInset - 10))
    }

    /// The picture's colour above, behind and below it. It scrolls with the page and is drawn past the top for the pull.
    private func roomLight(_ light: Color) -> some View {
        VStack(spacing: 0) {
            light.frame(height: 600 + topInset + min(size.width / ArtworkStorage.bannerAspectRatio, size.height * 0.45))
            LinearGradient(colors: [light, light.opacity(0)], startPoint: .top, endPoint: .bottom).frame(height: 360)
        }
        .padding(.top, -600)
        .padding(.horizontal, -sideInset)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.5), value: light)
        .accessibilityHidden(true)
    }

    private func otherPlaylists(_ others: [Playlist]) -> some View {
        let columns = dynamicTypeSize.isAccessibilitySize ? 2 : 4
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columns), spacing: 14) {
            ForEach(others) { playlist in
                Button { openPlaylist = playlist } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        PlaylistArtworkView(playlist: playlist)
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .matchedTransitionSource(id: playlist.persistentModelID, in: covers)
                            .accessibilityHidden(true)
                        Text(playlist.name)
                            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(RadioPressStyle())
            }
        }
        .padding(.top, 20)
    }

    @ViewBuilder
    private func collection(_ ranked: [Track]) -> some View {
        SectionTitle("My Collection")
            .padding(.top, 34)
        Text("What you play most")
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .padding(.bottom, 8)

        ForEach(ranked.prefix(10)) { track in
            SongRow(track: track, router: router, origin: .library, queue: { LibrarySort.selected.sorted(tracks) })
        }

        HStack(spacing: 10) {
            Button("All \(ranked.count) songs") { isShowingCollection = true }
            Button("Listening stats") { isShowingStats = true }
        }
        .buttonStyle(QuietButtonStyle())
        .padding(.top, 14)
    }

    /// The page is signed the way a letter is.
    private var signature: some View {
        VStack(spacing: 4) {
            ForEach(Self.loveMessages, id: \.self) { Text($0) }
        }
        .font(ShaudiTheme.scriptFont(size: 24, relativeTo: .title3))
        .foregroundStyle(ShaudiTheme.lavenderText)
        .frame(maxWidth: .infinity)
        .padding(.top, 52)
        .padding(.bottom, 32)
        .accessibilityElement(children: .combine)
    }

    // MARK: Search

    private var searchPage: some View {
        ScrollView {
            Group {
                if search.isActive {
                    LibrarySearchResults(model: search, tracks: tracks, playlists: playlists)
                } else {
                    QuietNote(
                        systemImage: "magnifyingglass", title: "Search what is yours",
                        message: "Songs, artists, playlists and stations. A rough spelling is enough, in English or Arabic."
                    )
                }
            }
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.vertical, 12)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 14) {
                LibrarySearchField(model: search, prompt: "Search your Library", startsFocused: true, onFocus: prepareSearch)
                Button("Done", action: endSearch)
                    .buttonStyle(HeadingButtonStyle())
            }
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.vertical, 8)
            // The page's own ground once more, so results disappear under the field and no edge shows. Its light reaches
            // further down than the mask, and would take the touches there.
            .background { PageBackground().mask { Rectangle().ignoresSafeArea() }.allowsHitTesting(false) }
            .background(ShaudiTheme.dashboardBackground)
        }
        .clearsTray(goBack: endSearch)
        .background { PageBackground() }
    }

    /// Lets the online searches leave your own artists alone and recognise them when misspelled. Cheap: unique credits only.
    private func registerLibraryArtists() {
        let credits = Set(tracks.compactMap(\.displayArtist))
        Task.detached(priority: .utility) { QueryProtectedNames.shared.update(artistCredits: credits) }
    }

    private func endSearch() {
        search.query = ""
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { isSearching = false }
    }

    private func prepareSearch() {
        LocalSearchIndexCache.shared.update(tracks: tracks, playlists: playlists, stations: radioStations.stations)
    }
}

/// The heart as a note of its own. Alone and upright it looked like a button for liking something; three of them, scribbled
/// in lavender like every love note, do not.
private struct LooseHearts: View {
    var body: some View {
        HStack(alignment: .bottom, spacing: 5) {
            heart(38, tilt: -14)
            heart(25, tilt: 10).padding(.bottom, 13)
            heart(17, tilt: -8).padding(.bottom, 2)
        }
        .foregroundStyle(ShaudiTheme.lavenderText)
        .accessibilityElement()
        .accessibilityLabel("With love")
        .accessibilityAddTraits(.isStaticText)
    }

    private func heart(_ size: CGFloat, tilt: Double) -> some View {
        Text("♡")
            .font(ShaudiTheme.scriptFont(size: size, relativeTo: .largeTitle))
            .rotationEffect(.degrees(tilt))
    }
}

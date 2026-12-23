//
//  RadioStationView.swift
//  Shaudi
//

import PhotosUI
import SwiftUI

struct RadioStationView: View {
    let stationID: UUID
    var startsExpanded = false
    @ObservedObject var store: RadioStationStore
    @EnvironmentObject private var playbackManager: PlaybackManager
    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var glow: Color = ShaudiTheme.accent
    @State private var availability = RadioAvailability()
    @State private var confirmsDelete = false
    @State private var launched = 0
    @State private var renaming = false
    @State private var seedPicker: RadioSeedPicker.Mode?
    @State private var showsPhotoPicker = false
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var editingImage: UIImage?
    @State private var pendingGIF: Data?
    @State private var showsCropper = false
    @State private var artworkError: String?
    @State private var refreshed = 0
    @State private var artworkVersion = 0

    var body: some View {
        Group {
            if let station = store.station(stationID) {
                page(station)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .background(background)
        .onAppear { preResolveStation() }
        .onDisappear {
            playbackManager.cancelPreResolution(owner: "radio.station")
            playbackManager.cancelPreResolution(owner: "radio.station.seeds")
        }
        .onChange(of: store.station(stationID)?.resumePoint?.videoID) { preResolveStation() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let station = store.station(stationID) {
                        Button { renaming = true } label: { Label("Rename", systemImage: "pencil") }
                        Button { withAnimation { store.setPinned(!station.isPinned, for: stationID) } } label: {
                            Label(station.isPinned ? "Unpin" : "Pin to Top", systemImage: station.isPinned ? "pin.slash" : "pin")
                        }
                        Button { showsPhotoPicker = true } label: { Label("Change Artwork", systemImage: "photo") }
                        if station.artworkID != nil {
                            Button { restoreArtwork() } label: { Label("Restore Automatic Artwork", systemImage: "wand.and.stars") }
                        }
                        Button { seedPicker = .add } label: { Label("Add a Song", systemImage: "plus") }
                        Button { duplicate() } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                        if playbackManager.activeRadioStationID == stationID {
                            Button { refreshUpcoming() } label: { Label("Refresh Upcoming Songs", systemImage: "arrow.triangle.2.circlepath") }
                        }
                        if station.override != nil {
                            Button { store.promoteToDefaults(stationID) } label: { Label("Use as Radio Defaults", systemImage: "square.and.arrow.down") }
                            Button { store.setOverride(nil, for: stationID) } label: { Label("Reset to Radio Defaults", systemImage: "arrow.counterclockwise") }
                        }
                        Button(role: .destructive) { confirmsDelete = true } label: { Label("Delete Station", systemImage: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Station options")
            }
        }
        .sheet(isPresented: $renaming) {
            if let station = store.station(stationID) { RadioRenameSheet(station: station, store: store) }
        }
        .sheet(item: $seedPicker) { mode in
            RadioSeedPicker(mode: mode, stationID: stationID, store: store)
        }
        .photosPicker(isPresented: $showsPhotoPicker, selection: $selectedPhoto, matching: .images)
        .onChange(of: selectedPhoto) { _, item in prepareArtwork(item) }
        .sheet(isPresented: $showsCropper, onDismiss: { editingImage = nil; pendingGIF = nil }) {
            if let editingImage {
                ImageCropEditor(
                    image: editingImage,
                    title: pendingGIF != nil ? "Adjust Station GIF" : "Adjust Station Artwork",
                    cropAspectRatio: 1,
                    outputSize: ArtworkStorage.playlistOutputSize,
                    cornerRadius: 18,
                    onSave: { image in saveArtwork { try ArtworkStorage.savePlaylistImage(image, for: $0) } },
                    onSaveCrop: pendingGIF != nil ? { crop in
                        if let gif = pendingGIF { saveArtwork { try ArtworkStorage.savePlaylistGIF(gif, crop: crop, for: $0) } }
                    } : nil
                )
            }
        }
        .alert("Couldn’t Change Artwork", isPresented: Binding(get: { artworkError != nil }, set: { if !$0 { artworkError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(artworkError ?? "Please choose a different image.")
        }
        .confirmationDialog("Delete this station?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete Station", role: .destructive) {
                store.delete(stationID)
                dismiss()
            }
        } message: {
            Text("Its settings and listening trail go with it. Your library and history are untouched.")
        }
        .sensoryFeedback(.success, trigger: launched)
        .sensoryFeedback(.impact(weight: .light), trigger: refreshed)
        .task { availability = await RadioAvailability.current() }
        .task(id: "\(store.station(stationID)?.seedVideoID ?? "")|\(store.station(stationID)?.artworkID?.uuidString ?? "")|\(artworkVersion)") {
            guard let station = store.station(stationID) else { return }
            if let color = await RadioPalette.shared.color(for: station) { glow = color }
        }
    }

    private var background: some View {
        ZStack(alignment: .top) {
            ShaudiTheme.dashboardBackground
            RadialGradient(colors: [glow.opacity(0.30), .clear], center: .init(x: 0.5, y: 0.12), startRadius: 10, endRadius: 420)
                .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.6), value: glow)
    }

    // MARK: Page

    private func page(_ station: RadioStation) -> some View {
        let tuning = store.tuning(for: station)
        let binding = Binding<RadioTuning>(
            get: { store.tuning(for: station) },
            set: { store.setOverride($0, for: station.id) }
        )
        return ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                hero(station)
                playControls(station)
                songsSection(station)
                VStack(alignment: .leading, spacing: 12) {
                    sectionTitle("The sound of this station")
                    RadioDial(position: tuning.dialPosition)
                        .padding(.top, 2)
                }
                RadioTuningControls(
                    tuning: binding, availability: availability,
                    seedArtistNote: exhaustedNote(for: station, tuning: tuning), startsExpanded: startsExpanded
                )
                settingsFooter(station)
                exclusionsSection(station)
                recent(station)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
    }

    /// Said out loud instead of quietly playing other artists: the listener asked for only these.
    private func exhaustedNote(for station: RadioStation, tuning: RadioTuning) -> String? {
        guard playbackManager.radioSeedArtistsExhausted, playbackManager.activeRadioStationID == station.id,
              RadioSeedArtistPreference.isExclusive(tuning.seedArtistPreference) else { return nil }
        return station.seeds.count > 1
            ? "Radio has played everything it can find by this station\u{2019}s artists. Lower this to hear others."
            : "Radio has played everything it can find by this artist. Lower this to hear others."
    }

    private func hero(_ station: RadioStation) -> some View {
        VStack(spacing: 16) {
            RadioStationArtwork(station: station, cornerRadius: 30)
                .id(artworkVersion)
                .frame(maxWidth: 270)
                .shadow(color: glow.opacity(0.55), radius: 34, y: 18)
                .padding(.top, 6)
            VStack(spacing: 5) {
                Text("RADIO")
                    .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption).weight(.semibold))
                    .tracking(3.2)
                    .foregroundStyle(ShaudiTheme.accentText)
                Text(station.displayName)
                    .font(ShaudiTheme.scriptFont(size: 34, relativeTo: .largeTitle))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .multilineTextAlignment(.center)
                    .lineLimit(3).minimumScaleFactor(0.7)
                Text(station.seeds.count > 1 ? "A mix of \(station.seeds.count) songs" : station.seedArtist)
                    .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .body))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
    }

    /// Resume starts a known song: resolve it now. A few seeds follow, since tapping one starts a station from it.
    private func preResolveStation() {
        guard let station = store.station(stationID), playbackManager.activeRadioStationID != stationID else { return }
        let resume = station.resumePoint?.videoID ?? station.seedVideoID
        playbackManager.preResolve([resume], owner: "radio.station", context: .radioStation, priority: .immediate)
        let seeds = station.seeds.map(\.videoID).filter { $0 != resume }.prefix(playbackManager.preResolutionConditions.generous ? 1 : 0)
        playbackManager.preResolve(Array(seeds), owner: "radio.station.seeds", context: .radioStation, priority: .background)
    }

    private func playControls(_ station: RadioStation) -> some View {
        let isActive = playbackManager.activeRadioStationID == station.id
        let playing = isActive && playbackManager.state == .playing
        let resumeTitle = station.resumePoint?.title
        return VStack(spacing: 10) {
            Button {
                if isActive {
                    playing ? playbackManager.pause() : playbackManager.resume()
                } else {
                    launched += 1
                    RadioLauncher.play(station, resume: true, store: store, playback: playbackManager)
                }
            } label: {
                HStack(spacing: 10) {
                    if isActive { RadioOnAirBars(isPlaying: playing, tint: .black).frame(width: 24) }
                    else { Image(systemName: "play.fill").font(.system(size: 17, weight: .semibold)) }
                    Text(isActive ? (playing ? "Pause" : "Resume") : (resumeTitle == nil ? "Play station" : "Resume station"))
                        .font(ShaudiTheme.bodyFont(size: 19, relativeTo: .headline).weight(.semibold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(ShaudiTheme.accent, in: Capsule())
                .shadow(color: ShaudiTheme.accent.opacity(0.35), radius: 14, y: 6)
            }
            .buttonStyle(RadioPressStyle())

            if let resumeTitle, !isActive {
                Text("Last heard: \(resumeTitle)\(station.resumeSeconds.map { " · \(Self.clock($0))" } ?? "")")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .lineLimit(1)
            }
            if isActive {
                Button { refreshUpcoming() } label: {
                    Label("Refresh upcoming songs", systemImage: "arrow.triangle.2.circlepath")
                        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline).weight(.semibold))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(ShaudiTheme.dashboardCard, in: Capsule())
                }
                .buttonStyle(RadioPressStyle())
                .accessibilityHint("Chooses the songs after the next one again. What is playing, what is next and your queue stay.")
            }
            if isActive || station.resumePoint != nil {
                Button {
                    launched += 1
                    RadioLauncher.play(station, resume: false, store: store, playback: playbackManager)
                } label: {
                    Label("Start over from the song", systemImage: "arrow.counterclockwise")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .frame(minHeight: 44)
                }
            }
        }
    }

    private func settingsFooter(_ station: RadioStation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: station.override == nil ? "link" : "slider.horizontal.below.rectangle")
                    .foregroundStyle(ShaudiTheme.lavenderText)
                Text(station.override == nil ? "Following your Radio defaults" : "Customised for this station")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                Spacer()
                if station.override != nil {
                    Button("Reset") { store.setOverride(nil, for: station.id) }
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .frame(minHeight: 44)
                }
            }
            Text(station.override == nil
                 ? "Change anything above and this station keeps its own settings."
                 : "Other stations are unaffected. Use the menu to make these your defaults.")
                .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .footnote))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText.opacity(0.85))
        }
    }

    @ViewBuilder
    private func recent(_ station: RadioStation) -> some View {
        if !station.recent.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Recently on this station")
                VStack(spacing: 0) {
                    ForEach(Array(station.recent.prefix(8).enumerated()), id: \.element.id) { index, song in
                        HStack(spacing: 12) {
                            RadioArtwork(
                                artist: song.artist,
                                title: song.title,
                                videoID: song.videoID,
                                url: song.artworkURL,
                                cornerRadius: 10,
                                tier: .thumbnail
                            ).frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title).font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body)).foregroundStyle(ShaudiTheme.dashboardPrimaryText).lineLimit(1)
                                Text(song.artist).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote)).foregroundStyle(ShaudiTheme.dashboardSecondaryText).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Menu {
                                RadioSongMenuItems(
                                    resolve: { RadioSongRef(identity: SongIdentity(artist: song.artist, title: song.title), videoID: song.videoID, artworkURL: song.artworkURL) },
                                    includesExclusions: true
                                )
                            } label: {
                                Image(systemName: "ellipsis").font(.headline).frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Actions for \(song.title)")
                        }
                        .padding(.vertical, 4)
                        if index < min(station.recent.count, 8) - 1 { Divider().overlay(.white.opacity(0.06)) }
                    }
                }
            }
        }
    }

    // MARK: Songs

    private func songsSection(_ station: RadioStation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle(station.seeds.count > 1 ? "Songs in this station" : "Built on")
                Spacer()
                Button { seedPicker = .add } label: {
                    Image(systemName: "plus.circle.fill").font(.system(size: 26)).foregroundStyle(ShaudiTheme.accentText).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Add a song to this station")
            }
            VStack(spacing: 0) {
                ForEach(Array(station.seeds.enumerated()), id: \.element.id) { index, seed in
                    HStack(spacing: 12) {
                        RadioArtwork(
                            artist: seed.artist,
                            title: seed.title,
                            videoID: seed.videoID,
                            url: seed.artworkURL,
                            cornerRadius: 10,
                            tier: .thumbnail
                        ).frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(seed.title).font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body)).foregroundStyle(ShaudiTheme.dashboardPrimaryText).lineLimit(1)
                            Text(seed.artist).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote)).foregroundStyle(ShaudiTheme.dashboardSecondaryText).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Menu {
                            Button { seedPicker = .replace(seed.key) } label: { Label("Replace With…", systemImage: "arrow.left.arrow.right") }
                            Button(role: .destructive) { withAnimation { _ = store.removeSeed(key: seed.key, from: station.id) } } label: {
                                Label("Remove from Station", systemImage: "minus.circle")
                            }
                            .disabled(station.seeds.count < 2)
                        } label: {
                            Image(systemName: "ellipsis").font(.headline).frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Actions for \(seed.title)")
                    }
                    .padding(.vertical, 6)
                    if index < station.seeds.count - 1 { Divider().overlay(.white.opacity(0.06)) }
                }
            }
            if station.seeds.count > 1 {
                Text("Radio keeps each song’s direction distinct instead of blending them, and changes here apply without interrupting playback.")
                    .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText.opacity(0.85))
            }
        }
    }

    @ViewBuilder
    private func exclusionsSection(_ station: RadioStation) -> some View {
        let x = station.exclusions
        if !x.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Never on this station")
                ForEach(x.artists, id: \.self) { artist in
                    exclusionRow(title: artist, subtitle: "Artist", symbol: "person.fill.xmark") { store.removeExclusion(artist: artist, from: station.id) }
                }
                ForEach(x.songs) { song in
                    exclusionRow(title: song.title, subtitle: song.artist, symbol: "nosign") { store.removeExclusion(song: song.id, from: station.id) }
                }
                Text("Only this station skips these. Your taste and other stations are untouched.")
                    .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText.opacity(0.85))
            }
        }
    }

    private func exclusionRow(title: String, subtitle: String, symbol: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(ShaudiTheme.lavenderText).frame(width: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body)).foregroundStyle(ShaudiTheme.dashboardPrimaryText).lineLimit(1)
                Text(subtitle).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote)).foregroundStyle(ShaudiTheme.dashboardSecondaryText).lineLimit(1)
            }
            Spacer()
            Button("Allow", action: remove)
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold))
                .foregroundStyle(ShaudiTheme.accentText)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Actions

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func refreshUpcoming() {
        if playbackManager.refreshRadioUpcoming() {
            refreshed += 1
            store.notice = "Choosing new upcoming songs"
        }
    }

    private func duplicate() {
        if let copy = store.duplicate(stationID) { store.notice = "Duplicated as \(copy.displayName)" }
    }

    private func prepareArtwork(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task { @MainActor in
            defer { selectedPhoto = nil }
            do {
                let picked = try await PickedArtwork.load(item)
                pendingGIF = picked.gifData
                editingImage = picked.image
                showsCropper = true
            } catch {
                artworkError = error.localizedDescription
            }
        }
    }

    /// Saves under a new id, switches the station to it, and only then removes the old picture.
    private func saveArtwork(_ write: (UUID) throws -> Void) {
        let id = UUID()
        do {
            try write(id)
            store.setArtwork(id, for: stationID)
            artworkVersion += 1
        } catch {
            ArtworkStorage.deletePlaylistImage(for: id)
            artworkError = error.localizedDescription
        }
    }

    private func restoreArtwork() {
        store.restoreAutomaticArtwork(for: stationID)
        artworkVersion += 1
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(ShaudiTheme.scriptFont(size: 24, relativeTo: .title2))
            .foregroundStyle(ShaudiTheme.accentText)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Choosing a song for a station

/// Searches for a song and adds it to a station, or swaps it for one the station already has.
struct RadioSeedPicker: View {
    enum Mode: Identifiable, Hashable {
        case add
        case replace(String)
        var id: String { if case .replace(let key) = self { "replace-\(key)" } else { "add" } }
    }

    let mode: Mode
    let stationID: UUID
    @ObservedObject var store: RadioStationStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var search = RadioSearchModel()
    @State private var working: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Search for a song", text: $search.query)
                        .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focused)
                        .padding(.horizontal, 16).frame(minHeight: 52)
                        .background(ShaudiTheme.dashboardCard, in: Capsule())
                    switch search.phase {
                    case .idle, .tooShort: EmptyView()
                    case .loading: ProgressView().frame(maxWidth: .infinity).padding(.top, 30)
                    case .empty: Text("Nothing by that name").foregroundStyle(ShaudiTheme.dashboardSecondaryText).padding(.top, 20)
                    case .failed: Text("Search is unavailable right now").foregroundStyle(ShaudiTheme.dashboardSecondaryText).padding(.top, 20)
                    case .results:
                        if let correction = search.correction { SearchCorrectionNotice(correction: correction, searchOriginal: search.searchOriginal) }
                        ForEach(search.results + (search.showsFiltered ? search.filtered.map(\.result) : [])) { result in
                            Button { pick(result) } label: {
                                HStack(spacing: 12) {
                                    RadioArtwork(
                                        artist: result.channelTitle,
                                        title: result.title,
                                        videoID: result.youtubeVideoID,
                                        url: result.thumbnailURL,
                                        cornerRadius: 10,
                                        tier: .thumbnail
                                    ).frame(width: 52, height: 52)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(result.cleanedTitle).font(ShaudiTheme.bodyFont(size: 16, relativeTo: .headline))
                                            .foregroundStyle(ShaudiTheme.dashboardPrimaryText).lineLimit(2)
                                        Text(result.cleanedArtist).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .subheadline))
                                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                    if working == result.youtubeVideoID { ProgressView() }
                                }
                                .padding(10)
                                .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(RadioPressStyle())
                            .disabled(working != nil)
                        }
                        FilteredVideosControl(filtered: search.filtered, isShowing: $search.showsFiltered)
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(ShaudiTheme.dashboardBackground)
            .navigationTitle(mode == .add ? "Add a song" : "Replace song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationBackground(ShaudiTheme.dashboardBackground)
        .onChange(of: search.query) { _, _ in search.queryChanged() }
        .onAppear { focused = true }
    }

    private func pick(_ result: YouTubeSearchResult) {
        working = result.youtubeVideoID
        let query = search.trimmed
        Task {
            let identity = await RadioLauncher.identity(for: result, query: query)
            working = nil
            guard !identity.artist.isEmpty, !identity.title.isEmpty else {
                store.notice = "That one didn’t look like a song"
                return
            }
            let seed = RadioSeed(artist: identity.artist, title: identity.title, videoID: result.youtubeVideoID, artworkURL: result.thumbnailURL)
            switch mode {
            case .add:
                if let station = store.station(stationID) { RadioActions.add(RadioSongRef(identity: identity, videoID: seed.videoID, artworkURL: seed.artworkURL), to: station, store: store) }
            case .replace(let key):
                store.notice = store.replaceSeed(key: key, with: seed, in: stationID) ? "Song replaced" : "The station already has that song"
            }
            dismiss()
        }
    }
}

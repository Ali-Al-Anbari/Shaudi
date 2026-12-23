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
    @Environment(\.dismiss) private var dismiss

    @State private var light: Color?
    @State private var availability = RadioAvailability()
    @State private var isAskingToDelete = false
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

    private var station: RadioStation? { store.station(stationID) }
    private var isOnAir: Bool { playbackManager.activeRadioStationID == stationID }

    var body: some View {
        Group {
            if let station {
                page(station)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .tint(ShaudiTheme.accentText)
        .onAppear { preResolveStation() }
        .onDisappear {
            playbackManager.cancelPreResolution(owner: "radio.station")
            playbackManager.cancelPreResolution(owner: "radio.station.seeds")
        }
        .onChange(of: station?.resumePoint?.videoID) { preResolveStation() }
        .toolbar {
            Menu {
                if let station { menu(station) }
            } label: {
                Label("Station Options", systemImage: "ellipsis")
            }
            // Untinted, the symbol turns dark by itself when the cover behind it is bright.
            .tint(.primary)
        }
        .sheet(isPresented: $renaming) {
            if let station { RadioRenameSheet(station: station, store: store) }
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
        .alert("Couldn’t use this picture", isPresented: Binding(get: { artworkError != nil }, set: { if !$0 { artworkError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(artworkError ?? "Please choose a different image.")
        }
        .alert("Delete “\(station?.displayName ?? "")”?", isPresented: $isAskingToDelete) {
            Button("Delete", role: .destructive) {
                // The page goes first, so it never shows a station that is already gone.
                dismiss()
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    store.delete(stationID)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RadioStation.deletionNote)
        }
        .sensoryFeedback(.success, trigger: launched)
        .sensoryFeedback(.impact(weight: .light), trigger: refreshed)
        .task { availability = await RadioAvailability.current() }
        .task(id: station.map(RadioLightKey.init)) {
            guard let station else { return }
            light = await RadioPalette.shared.color(for: station)
        }
    }

    // MARK: Page

    private func page(_ station: RadioStation) -> some View {
        CoverPage(name: station.displayName, light: light) {
            // The page asks for a picture that is not quite square; a station's is, so its edges are cut.
            Color.clear
                .overlay {
                    RadioStationArtwork(station: station, cornerRadius: 0, collageTier: .large)
                        .id(artworkVersion)
                        .aspectRatio(1, contentMode: .fill)
                }
                .clipped()
        } details: {
            StationLines(station: station, isOnAir: isOnAir)
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText.opacity(0.8))
        } controls: {
            StationControls(station: station, isOnAir: isOnAir, start: { play(station, resume: $0) }, refresh: refreshUpcoming)
        } barButton: {
            RoundPlayButton(name: station.displayName, isActive: isOnAir, size: 36) { play(station, resume: true) }
        } rows: {
            sound(station).pageRow(top: 14, bottom: 26)
            songs(station)
            recent(station)
            exclusions(station)
        }
    }

    private func sound(_ station: RadioStation) -> some View {
        let tuning = store.tuning(for: station)
        return VStack(alignment: .leading, spacing: 12) {
            SectionTitle("The sound of this station")
            RadioTuningControls(
                tuning: Binding(get: { store.tuning(for: station) }, set: { store.setOverride($0, for: station.id) }),
                availability: availability, seedArtistNote: exhaustedNote(for: station, tuning: tuning),
                isLit: isOnAir && playbackManager.state == .playing, starts: launched, startsExpanded: startsExpanded
            )
            VStack(alignment: .leading, spacing: 0) {
                Text(station.override == nil
                     ? "This station follows your Radio defaults. Turn the dial and it keeps its own settings."
                     : "This station has its own settings. The others stay as they are.")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                if station.override != nil {
                    Button("Follow My Defaults") { store.setOverride(nil, for: station.id) }
                        .buttonStyle(HeadingButtonStyle())
                }
            }
        }
    }

    /// Said out loud instead of quietly playing other artists: the listener asked for only these.
    private func exhaustedNote(for station: RadioStation, tuning: RadioTuning) -> String? {
        guard playbackManager.radioSeedArtistsExhausted, isOnAir,
              RadioSeedArtistPreference.isExclusive(tuning.seedArtistPreference) else { return nil }
        return station.seeds.count > 1
            ? "Radio has played everything it can find by this station’s artists. Lower this to hear others."
            : "Radio has played everything it can find by this artist. Lower this to hear others."
    }

    // MARK: Songs

    @ViewBuilder
    private func songs(_ station: RadioStation) -> some View {
        HStack {
            SectionTitle(station.seeds.count > 1 ? "Built on these songs" : "Built on this song")
            Spacer(minLength: 8)
            Button("Add a Song") { seedPicker = .add }
                .buttonStyle(HeadingButtonStyle())
        }
        .pageRow()
        ForEach(station.seeds) { seed in
            StationSongRow(title: seed.title, artist: seed.artist, request: seed.artworkRequest) {
                play(station, resume: false, from: RadioSongRef(identity: seed.identity, videoID: seed.videoID, artworkURL: seed.artworkURL))
            } menu: {
                Button("Replace With…", systemImage: "arrow.left.arrow.right") { seedPicker = .replace(seed.key) }
                Button("Remove from Station", systemImage: "minus.circle", role: .destructive) {
                    withAnimation { _ = store.removeSeed(key: seed.key, from: station.id) }
                }
                .disabled(station.seeds.count < 2)
            }
            .pageRow()
        }
        if station.seeds.count > 1 {
            note("Radio follows each song’s own direction instead of blending them. Changes here never interrupt the music.")
        }
    }

    @ViewBuilder
    private func recent(_ station: RadioStation) -> some View {
        if !station.recent.isEmpty {
            SectionTitle("Recently on this station").pageRow(top: 30, bottom: 6)
            ForEach(station.recent.prefix(8)) { song in
                let reference = RadioSongRef(identity: song.identity, videoID: song.videoID, artworkURL: song.artworkURL)
                StationSongRow(
                    title: song.title, artist: song.artist,
                    request: ArtworkLookupRequest(artist: song.artist, title: song.title, videoID: song.videoID, fallbackThumbnailURL: song.artworkURL)
                ) {
                    play(station, resume: false, from: reference)
                } menu: {
                    RadioSongMenuItems(resolve: { reference }, includesExclusions: true)
                }
                .pageRow()
            }
        }
    }

    @ViewBuilder
    private func exclusions(_ station: RadioStation) -> some View {
        let never = station.exclusions
        if !never.isEmpty {
            SectionTitle("Never on this station").pageRow(top: 30, bottom: 6)
            ForEach(never.artists, id: \.self) { artist in
                exclusionRow(title: artist, detail: "Everything by this artist") { store.removeExclusion(artist: artist, from: station.id) }
            }
            ForEach(never.songs) { song in
                exclusionRow(title: song.title, detail: song.artist) { store.removeExclusion(song: song.id, from: station.id) }
            }
            note("Only this station skips these. Your taste and your other stations stay as they are.")
        }
    }

    private func exclusionRow(title: String, detail: String, allow: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                Text(detail)
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            Spacer(minLength: 8)
            Button("Allow") { withAnimation { allow() } }
                .buttonStyle(HeadingButtonStyle())
                .accessibilityLabel("Allow \(title) again")
        }
        .pageRow(top: 4, bottom: 4)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .pageRow(top: 8, bottom: 4)
    }

    // MARK: Actions

    @ViewBuilder
    private func menu(_ station: RadioStation) -> some View {
        Button("Add a Song", systemImage: "plus") { seedPicker = .add }
        Button("Start Over", systemImage: "arrow.uturn.backward") { play(station, resume: false) }
        if isOnAir {
            Button("Refresh Upcoming Songs", systemImage: "arrow.triangle.2.circlepath", action: refreshUpcoming)
        }

        Divider()

        Button("Rename", systemImage: "pencil") { renaming = true }
        Button(station.isPinned ? "Unpin" : "Pin to Top", systemImage: station.isPinned ? "pin.slash" : "pin") {
            store.setPinned(!station.isPinned, for: stationID)
        }
        Button("Duplicate", systemImage: "plus.square.on.square", action: duplicate)
        Button("Change Artwork", systemImage: "photo") { showsPhotoPicker = true }
        if station.artworkID != nil {
            Button("Restore Automatic Artwork", systemImage: "wand.and.stars", action: restoreArtwork)
        }

        if station.override != nil {
            Divider()
            Button("Use as Radio Defaults", systemImage: "square.and.arrow.down") { store.promoteToDefaults(stationID) }
            Button("Follow My Defaults", systemImage: "arrow.counterclockwise") { store.setOverride(nil, for: stationID) }
        }

        Divider()

        Button("Delete Station", systemImage: "trash", role: .destructive) { isAskingToDelete = true }
    }

    private func play(_ station: RadioStation, resume: Bool, from song: RadioSongRef? = nil) {
        launched += 1
        RadioLauncher.play(station, resume: resume, from: song, store: store, playback: playbackManager)
    }

    /// Resume starts a known song: resolve it now. One of the station's songs follows, since a tap on it plays it.
    private func preResolveStation() {
        guard let station, !isOnAir else { return }
        let resume = station.resumePoint?.videoID ?? station.seedVideoID
        playbackManager.preResolve([resume], owner: "radio.station", context: .radioStation, priority: .immediate)
        let seeds = station.seeds.map(\.videoID).filter { $0 != resume }.prefix(playbackManager.preResolutionConditions.generous ? 1 : 0)
        playbackManager.preResolve(Array(seeds), owner: "radio.station.seeds", context: .radioStation, priority: .background)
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
}

/// Play or pause the station, begin again, or have the songs after the next one chosen anew.
private struct StationControls: View {
    let station: RadioStation
    let isOnAir: Bool
    let start: (_ resume: Bool) -> Void
    let refresh: () -> Void
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                if isOnAir { playbackManager.togglePlayback() } else { start(true) }
            } label: {
                Label(title, systemImage: isOnAir ? playbackManager.state.primaryControl.systemImage : "play.fill")
            }
            .buttonStyle(MainButtonStyle())
            .accessibilityHint(isOnAir && playbackManager.state.isStarting ? "Stops" : "")

            if isOnAir, case .failed(let message) = playbackManager.state {
                Text(message)
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.lavenderText)
            }

            if isOnAir || station.resumePoint != nil {
                HStack(spacing: 10) {
                    Button("Start Over") { start(false) }
                        .accessibilityHint("Begins again with the station’s own song")
                    if isOnAir {
                        Button("Refresh What’s Next", action: refresh)
                            .accessibilityHint("Chooses the songs after the next one again. What is playing, what is next and your queue stay.")
                    }
                }
                .buttonStyle(QuietButtonStyle())
            }
        }
    }

    private var title: String {
        guard isOnAir else { return station.resumePoint == nil ? "Play" : "Resume" }
        return switch playbackManager.state {
        case .playing: "Pause"
        case .resolving, .loading: "Tuning in…"
        case .failed: "Try Again"
        case .idle, .paused: "Resume"
        }
    }
}

/// A song that belongs to a station. A tap plays the station from it.
private struct StationSongRow<MenuItems: View>: View {
    let title: String
    let artist: String
    let request: ArtworkLookupRequest
    let play: () -> Void
    @ViewBuilder let menu: MenuItems
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        let isCurrent = playbackManager.isCurrentPlayable(request.videoID)
        HStack(spacing: 4) {
            Button {
                if isCurrent { playbackManager.togglePlayback() } else { play() }
            } label: {
                SongRowLabel(title: title, artist: artist, request: request, isPlaying: isCurrent ? playbackManager.state == .playing : nil)
            }
            .buttonStyle(.plain)
            Menu { menu } label: { SongMenuDots() }
                .accessibilityLabel("Actions for \(title)")
                .padding(.trailing, -12)
        }
    }
}

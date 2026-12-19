//
//  RadioStationView.swift
//  Shaudi
//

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

    var body: some View {
        Group {
            if let station = store.station(stationID) {
                page(station)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .background(background)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let station = store.station(stationID) {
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
        .confirmationDialog("Delete this station?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete Station", role: .destructive) {
                store.delete(stationID)
                dismiss()
            }
        } message: {
            Text("Its settings and listening trail go with it. Your library and history are untouched.")
        }
        .sensoryFeedback(.success, trigger: launched)
        .task { availability = await RadioAvailability.current() }
        .task(id: store.station(stationID)?.seedVideoID) {
            guard let station = store.station(stationID) else { return }
            if let color = await RadioPalette.shared.color(videoID: station.seedVideoID, url: station.artworkURL) { glow = color }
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
                VStack(alignment: .leading, spacing: 12) {
                    sectionTitle("The sound of this station")
                    RadioDial(position: tuning.dialPosition)
                        .padding(.top, 2)
                }
                RadioTuningControls(tuning: binding, availability: availability, startsExpanded: startsExpanded)
                settingsFooter(station)
                recent(station)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
    }

    private func hero(_ station: RadioStation) -> some View {
        VStack(spacing: 16) {
            RadioArtwork(videoID: station.seedVideoID, url: station.artworkURL, cornerRadius: 30)
                .frame(maxWidth: 270)
                .shadow(color: glow.opacity(0.55), radius: 34, y: 18)
                .padding(.top, 6)
            VStack(spacing: 5) {
                Text("RADIO")
                    .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption).weight(.semibold))
                    .tracking(3.2)
                    .foregroundStyle(ShaudiTheme.accent)
                Text(station.seedTitle)
                    .font(ShaudiTheme.scriptFont(size: 34, relativeTo: .largeTitle))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .multilineTextAlignment(.center)
                    .lineLimit(3).minimumScaleFactor(0.7)
                Text(station.seedArtist)
                    .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .body))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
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
                Text("Last heard: \(resumeTitle)")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .lineLimit(1)
            }
            if isActive || station.resumePoint != nil {
                Button {
                    launched += 1
                    RadioLauncher.play(station, resume: false, store: store, playback: playbackManager)
                } label: {
                    Label("Start over from the song", systemImage: "arrow.counterclockwise")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.accent)
                        .frame(minHeight: 44)
                }
            }
        }
    }

    private func settingsFooter(_ station: RadioStation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: station.override == nil ? "link" : "slider.horizontal.below.rectangle")
                    .foregroundStyle(ShaudiTheme.lavender)
                Text(station.override == nil ? "Following your Radio defaults" : "Customised for this station")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                Spacer()
                if station.override != nil {
                    Button("Reset") { store.setOverride(nil, for: station.id) }
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.accent)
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
                            RadioArtwork(videoID: song.videoID, url: song.artworkURL, cornerRadius: 10).frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title).font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body)).foregroundStyle(ShaudiTheme.dashboardPrimaryText).lineLimit(1)
                                Text(song.artist).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote)).foregroundStyle(ShaudiTheme.dashboardSecondaryText).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 8)
                        .accessibilityElement(children: .combine)
                        if index < min(station.recent.count, 8) - 1 { Divider().overlay(.white.opacity(0.06)) }
                    }
                }
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(ShaudiTheme.scriptFont(size: 24, relativeTo: .title2))
            .foregroundStyle(ShaudiTheme.accent)
            .accessibilityAddTraits(.isHeader)
    }
}

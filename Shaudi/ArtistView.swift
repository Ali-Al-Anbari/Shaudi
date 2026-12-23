//
//  ArtistView.swift
//  Shaudi
//

import SwiftUI

/// Finds out who is meant, then shows their page. Several artists may share a name; the listener then picks one.
struct ArtistView: View {
    let credit: ArtistCredit
    @State private var artist: ArtistRef?
    @State private var namesakes: [ArtistRef] = []
    @State private var problem: String?
    @State private var isUnknown = false
    @State private var attempt = 0

    init(credit: ArtistCredit) {
        self.credit = credit
        // An artist known from the device alone is looked up first.
        _artist = State(initialValue: credit.artist?.deezerID == nil ? nil : credit.artist)
    }

    var body: some View {
        Group {
            if let artist {
                ArtistPage(artist: artist, chooseAnother: chooseAnother).id(artist.id)
            } else {
                ScrollView {
                    Group {
                        if !namesakes.isEmpty { chooser } else { waiting }
                    }
                    .padding(.horizontal, ShaudiTheme.margin)
                    .padding(.bottom, 24)
                }
                .scrollIndicators(.hidden)
                .pageRoom()
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            }
        }
        .tint(ShaudiTheme.accentText)
        .task(id: attempt) { await identify() }
    }

    @ViewBuilder
    private var waiting: some View {
        if isUnknown {
            VStack(spacing: 0) {
                QuietNote(systemImage: "music.microphone", title: "No page for \(credit.name) yet", message: "The music catalog doesn’t know this name.")
                ownSongsLink
            }
            .padding(.top, 60)
        } else if let problem {
            VStack(spacing: 0) {
                QuietNote(
                    systemImage: "wifi.exclamationmark", title: "\(credit.name) couldn’t be looked up", message: problem, actionTitle: "Try Again"
                ) { attempt += 1 }
                ownSongsLink
            }
            .padding(.top, 60)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 160)
                .accessibilityLabel("Looking up \(credit.name)")
        }
    }

    private var ownSongsLink: some View {
        NavigationLink("Their Songs in My Library") { CollectionView(initialSearch: credit.name) }
            .buttonStyle(QuietButtonStyle())
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 4) {
            PageTitle("Which \(credit.name)?").padding(.bottom, 10)
            ForEach(namesakes) { one in
                Button { artist = one } label: {
                    HStack(spacing: 14) {
                        ArtistPortrait(name: one.name, photo: one.photo).frame(width: 50, height: 50)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(one.name)
                                .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline))
                                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                            if let note = one.note {
                                Text(note)
                                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func identify() async {
        guard artist == nil, namesakes.isEmpty else { return }
        problem = nil
        do {
            switch try await ArtistCatalog.shared.identify(credit) {
            case .found(let found): artist = found
            case .several(let all): namesakes = all
            case .unknown: isUnknown = true
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
    }

    /// Returns false when nobody else has this name.
    private func chooseAnother() async throws -> Bool {
        guard let artist else { return false }
        let all = try await ArtistCatalog.shared.namesakes(artist.name)
        guard all.contains(where: { $0.id != artist.id }) else { return false }
        namesakes = all
        self.artist = nil
        return true
    }
}

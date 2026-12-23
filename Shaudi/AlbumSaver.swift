//
//  AlbumSaver.swift
//  Shaudi
//

import Foundation
import Observation
import SwiftData

/// Saves albums as playlists. It goes on while the listener looks at something else, and each album is saved once at a time.
@MainActor @Observable
final class AlbumSaver {
    static let shared = AlbumSaver()

    /// How much of each album being saved has been found, from 0 to 1.
    private(set) var progress: [UUID: Double] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    func save(_ album: CatalogAlbum, songs: [CatalogSong], own: [Track], in context: ModelContext) {
        guard tasks[album.id] == nil else { return }
        progress[album.id] = 0
        tasks[album.id] = Task {
            var notice: String?
            do {
                let saved = try await CatalogActions.saveAlbum(album.title, songs: songs, own: own, in: context) {
                    progress[album.id] = Double($0) / Double(songs.count)
                }
                notice = switch saved.missing.count {
                case 0: "Saved “\(album.title)” to your playlists"
                case 1: "Saved “\(album.title)” without “\(saved.missing[0].title)”, which isn’t on YouTube"
                case let count: "Saved “\(album.title)” without \(count) songs that aren’t on YouTube"
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
            progress[album.id] = nil
            tasks[album.id] = nil
            if let notice { RadioStationStore.shared.notice = notice }
        }
    }

    func cancel(_ album: CatalogAlbum) { tasks[album.id]?.cancel() }
}

//
//  PreResolutionViewport.swift
//  Shaudi
//
//  Viewport-aware front end to the pre-resolution scheduler: rows report when they appear and disappear, and the
//  first few visible songs (in list order) are submitted once scrolling settles. Leaving the screen, a new query or a
//  fling past the rows replaces or drops the request, so nothing off-screen is resolved.
//

import Combine
import SwiftUI

@MainActor
final class PreResolutionViewport: ObservableObject {
    let owner: String
    private let context: PreResolutionContext
    private let priority: PreResolutionPriority
    private let limit: (PreResolutionConditions) -> Int
    private weak var manager: PlaybackManager?
    private var visible: [String: Int] = [:]

    init(
        owner: String,
        context: PreResolutionContext,
        priority: PreResolutionPriority = .visibleTarget,
        limit: @escaping (PreResolutionConditions) -> Int = { $0.listTargets }
    ) {
        self.owner = owner
        self.context = context
        self.priority = priority
        self.limit = limit
    }

    func attach(_ manager: PlaybackManager) {
        self.manager = manager
        submit()
    }

    /// Leaving the screen or changing the query: forget the rows and cancel what they asked for.
    func reset() {
        visible = [:]
        manager?.cancelPreResolution(owner: owner)
    }

    func rowAppeared(_ videoID: String, order: Int) {
        let id = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        visible[id] = order
        submit()
    }

    func rowDisappeared(_ videoID: String) {
        guard visible.removeValue(forKey: videoID.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else { return }
        submit()
    }

    private func submit() {
        guard let manager else { return }
        let count = limit(manager.preResolutionConditions)
        let ids = visible.sorted { $0.value < $1.value }.prefix(count).map(\.key)
        manager.preResolve(ids, owner: owner, context: context, priority: priority, debounce: .milliseconds(250))
    }
}

extension View {
    /// Mark a list row as a pre-resolution candidate while it is on screen.
    func preResolvesWhileVisible(_ videoID: String, order: Int, in viewport: PreResolutionViewport?) -> some View {
        onScrollVisibilityChange(threshold: 0.4) { isVisible in
            if isVisible { viewport?.rowAppeared(videoID, order: order) } else { viewport?.rowDisappeared(videoID) }
        }
        .onDisappear { viewport?.rowDisappeared(videoID) }
    }
}

import Foundation
import Observation

/// The phone's call history, as far as it has been scrolled. Memory only: nothing is written to disk, and it is
/// dropped the moment the phone unlinks.
@MainActor @Observable
final class CallLogStore {
    static let shared = CallLogStore()
    nonisolated static let cap = "calllog"
    nonisolated static let pageSize = 50

    enum Phase: Equatable {
        case idle, loading, loaded
        /// The phone does not let DroidDock read its call log. Asked again whenever the screen opens.
        case needsPermission
        case failed(String)
    }

    private(set) var entries: [CallLogEntry] = []
    private(set) var phase: Phase = .idle
    /// Older entries exist on the phone.
    private(set) var hasMore = false
    private(set) var loadingMore = false

    /// Bumped by `reset`: a reply that was requested before it is thrown away.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refresh: Task<Void, Never>?
    @ObservationIgnored private var askingAgain = false

    private init() {}

    /// The Calls screen's tab while the user has not picked one: Recents, unless the phone cannot provide them.
    nonisolated static func defaultTab(supported: Bool, phase: Phase) -> String {
        supported && phase != .needsPermission ? "recents" : "contacts"
    }

    /// The newest page. A no-op once loaded unless `force`; a refresh keeps what is on screen until the reply is in.
    func loadFirstPage(force: Bool = false) async {
        if phase == .loading || askingAgain { return }
        if phase == .loaded && !force { return }
        let gen = generation
        // After a refusal the screen stays as it is until the phone answers differently.
        if phase == .needsPermission { askingAgain = true } else if phase != .loaded { phase = .loading }
        defer { if gen == generation { askingAgain = false } }
        do {
            let page = try await Core.shared.phoneCallLog(limit: Self.pageSize)
            guard gen == generation else { return }
            let hadMore = hasMore
            entries = Self.merge(newest: page.items, into: entries)
            // After a refresh the older pages already loaded are still there; whether more exist past them is unchanged.
            hasMore = entries.count > page.items.count ? hadMore : page.more
            phase = .loaded
        } catch {
            guard gen == generation else { return }
            apply(error, keepRows: phase == .loaded || phase == .needsPermission)
        }
    }

    /// The next page down (infinite scroll): everything older than the oldest entry shown.
    func loadMore() async {
        guard phase == .loaded, hasMore, !loadingMore, let oldest = entries.last else { return }
        let gen = generation
        loadingMore = true
        defer { if gen == generation { loadingMore = false } }
        do {
            let page = try await Core.shared.phoneCallLog(before: oldest.date, limit: Self.pageSize)
            guard gen == generation else { return }
            let known = Set(entries.map(\.id))
            let fresh = page.items.filter { !known.contains($0.id) }
            entries.append(contentsOf: fresh)
            // A page that brought nothing new cannot be followed by a useful one: stop asking.
            hasMore = page.more && !fresh.isEmpty
        } catch {
            guard gen == generation else { return }
            // The rows already shown stay; the next scroll to the bottom tries again.
            dlog("call log: next page failed: \(error.localizedDescription)")
        }
    }

    /// A call just ended: it is the newest entry now. Refetched only if the history was opened in this session,
    /// and after a moment, because the phone writes the entry once the call is over.
    func callEnded() {
        guard phase == .loaded else { return }
        refresh?.cancel()
        refresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.loadFirstPage(force: true)
        }
    }

    /// The phone unlinked (or was forgotten).
    func reset() {
        generation += 1
        refresh?.cancel(); refresh = nil
        if !entries.isEmpty { entries = [] }
        if phase != .idle { phase = .idle }
        if hasMore { hasMore = false }
        if loadingMore { loadingMore = false }
        askingAgain = false
    }

    private func apply(_ error: Error, keepRows: Bool) {
        let text = error.localizedDescription
        if text == "permission" || text == "unsupported" {
            entries = []; hasMore = false
            phase = .needsPermission
        } else if !keepRows {
            phase = .failed(ContactsStore.friendly(error))
        }
    }

    /// The freshly fetched newest page laid over what was already loaded: new rows win, order is newest first.
    nonisolated static func merge(newest: [CallLogEntry], into old: [CallLogEntry]) -> [CallLogEntry] {
        // An empty first page is an empty history.
        guard let oldestNew = newest.last else { return [] }
        let ids = Set(newest.map(\.id))
        // Rows inside the window the new page covers but absent from it were deleted on the phone.
        let older = old.filter { !ids.contains($0.id) && $0.date < oldestNew.date }
        return newest + older
    }
}

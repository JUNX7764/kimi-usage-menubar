import Foundation

/// Serial load → reduce → persist coordinator for the monthly quota cycle
/// history.
///
/// One private utility queue serializes every store access, so a scope
/// activation, an observation and a save can never interleave. Each UI
/// delivery is built only from the currently active `(scopeKey, generation)`
/// context; a late load or a late observation from a superseded credential
/// scope may still persist to its own partition but is never delivered, so
/// it can never overwrite the new scope's UI.
///
/// Persistence reuses `QuotaCycleSaveScheduler`, so equivalent samples are
/// deduplicated in memory and only the five-minute heartbeat (or a real
/// state change) rewrites disk — the 10-second refresh poll never degrades
/// into per-poll writes.
final class QuotaCycleCoordinator {
    private let store: QuotaCycleStore
    private let scheduler: QuotaCycleSaveScheduler
    private let deliver: (QuotaCycleSnapshot) -> Void
    private let now: () -> Date
    private let queue = DispatchQueue(label: "KimiUsage.QuotaCycleCoordinator")
    private let reducer = QuotaCycleReducer()

    /// Everything the coordinator knows about one activated credential
    /// scope. Mutable parts are only touched on `queue`.
    private struct ScopeContext {
        var apiKey: String
        var scopeKey: String
        var generation: Int
        var state: QuotaCycleState
        /// The last state known to be on disk; `nil` before the first
        /// successful save of this activation.
        var diskState: QuotaCycleState?
        var lastSaveAt: Date?
        /// The scope's history file could not be read (corrupt or future
        /// schema). Writes stay suppressed so the original file is never
        /// auto-overwritten; in-memory observation continues.
        var loadFailed: Bool
        /// 「历史未保存」 notice for the UI; set on load/write failure and
        /// cleared by the next successful save.
        var persistenceFailed: Bool
        var archivedWeeks: [ArchivedQuotaWeek]? = []

        func shouldResume(reloadFailed: Bool) -> Bool {
            // Without a known baseline, continue in memory only while the
            // file remains unreadable. A restored file takes precedence.
            guard let diskState else { return reloadFailed && state.current != nil }
            return persistenceFailed || state != diskState
        }
    }

    private var active: ScopeContext?
    /// In-memory contexts of superseded scopes. A late observation for an
    /// old scope keeps updating (and persisting) that scope's own partition
    /// from here, without touching the active scope or the UI.
    private var staleScopes: [String: ScopeContext] = [:]
    /// apiKey → scopeKey, memory only. Raw keys never reach the store or UI.
    private var scopeKeyCache: [String: String] = [:]

    init(root: URL,
         writer: @escaping QuotaCycleStore.Writer,
         deliver: @escaping (QuotaCycleSnapshot) -> Void,
         scheduler: QuotaCycleSaveScheduler = QuotaCycleSaveScheduler(),
         now: @escaping () -> Date = Date.init) {
        self.store = QuotaCycleStore(root: root, writer: writer)
        self.scheduler = scheduler
        self.deliver = deliver
        self.now = now
    }

    /// Switch to a credential scope: derive its partition key, load the
    /// persisted history and deliver the first snapshot. Activations are
    /// serialized on the queue, so a superseded scope's late load can never
    /// be delivered after the newer activation's snapshot.
    func activate(apiKey: String, generation: Int) {
        queue.async {
            self.activateOnQueue(apiKey: apiKey, generation: generation)
        }
    }

    /// Fold one accepted monthly observation into its credential scope and
    /// persist at the dedup/heartbeat cadence. A sample for a different,
    /// superseded apiKey still reaches its own stale partition but is never
    /// delivered to the UI. A sample for the active apiKey with a stale
    /// generation is fully rejected — no reduce, no write, no delivery — so
    /// an old in-flight request can never pollute a re-activated scope.
    func observe(_ sample: QuotaObservation, apiKey: String, generation: Int) {
        queue.async {
            self.observeOnQueue(sample, apiKey: apiKey, generation: generation)
        }
    }

    // MARK: - Queue-private

    private func activateOnQueue(apiKey: String, generation: Int) {
        if let current = active {
            guard generation > current.generation ||
                (generation == current.generation && current.apiKey == apiKey) else { return }
            staleScopes[current.apiKey] = current
        }

        let scopeKey: String
        do {
            scopeKey = try cachedScopeKey(apiKey: apiKey)
        } catch {
            // Derivation failure disables history only; the existing quota
            // display keeps working and the UI gets a neutral snapshot.
            active = nil
            deliver(QuotaCycleSnapshot(
                loaded: false, closed: [], current: nil,
                pendingTransition: nil, generation: generation,
                persistenceFailed: true))
            return
        }

        var loaded = QuotaCycleState()
        var loadFailed = false
        do {
            loaded = try store.load(scopeKey: scopeKey)
        } catch {
            loadFailed = true
        }
        let archive = try? store.archivedWeeks(scopeKey: scopeKey)
        // A rotated Web credential changes the generation without changing
        // the history partition. Keep unsaved observations (including a
        // pending heartbeat) and the last successful save time for this key.
        if var previous = staleScopes.removeValue(forKey: apiKey),
           previous.scopeKey == scopeKey, previous.shouldResume(reloadFailed: loadFailed) {
            previous.generation = generation
            previous.archivedWeeks = archive
            // A failed or externally changed load must never be overwritten
            // with the in-memory copy. Retain that copy with its warning.
            previous.loadFailed = loadFailed || (loaded != previous.diskState && loaded != previous.state)
            if previous.loadFailed { previous.persistenceFailed = true }
            active = previous
            deliver(snapshot(of: previous))
            return
        }
        let context = ScopeContext(
            apiKey: apiKey, scopeKey: scopeKey, generation: generation,
            state: loaded, diskState: loadFailed ? nil : loaded,
            // A successful load counts as the persistence baseline, so an
            // unchanged history is not rewritten until the heartbeat.
            lastSaveAt: loadFailed ? nil : now(),
            loadFailed: loadFailed,
            persistenceFailed: loadFailed,
            archivedWeeks: archive)
        active = context
        if loadFailed {
            // Never show another scope's data; the UI renders a neutral
            // 「读取历史」 state with the failure notice.
            deliver(QuotaCycleSnapshot(
                loaded: false, closed: [], current: nil,
                pendingTransition: nil, generation: generation,
                persistenceFailed: true,
                archivedWeeks: context.archivedWeeks))
        } else {
            deliver(snapshot(of: context))
        }
    }

    private func observeOnQueue(
        _ sample: QuotaObservation, apiKey: String, generation: Int
    ) {
        guard let current = active else { return }
        if current.apiKey == apiKey {
            // Same key, stale generation: the sample belongs to a request
            // round that was already superseded (e.g. A → B → A). It is
            // fully rejected — no reduce, no write, no delivery — so an old
            // in-flight request can never pollute the re-activated history.
            guard current.generation == generation else { return }
            var context = current
            reducer.ingest(sample, into: &context.state)
            persistIfNeeded(&context)
            active = context
            deliver(snapshot(of: context))
            return
        }

        // Only the most recently active generation of an inactive key may
        // finish an outstanding request into that key's own partition.
        guard var context = staleScopes[apiKey], context.generation == generation else { return }
        reducer.ingest(sample, into: &context.state)
        persistIfNeeded(&context)
        staleScopes[apiKey] = context
    }

    /// Persist through the injected writer only when the save scheduler says
    /// the state is new enough (first save, real change, or heartbeat). A
    /// failure keeps the last good disk state, keeps observing in memory and
    /// raises the snapshot's 「历史未保存」 notice; the next successful save
    /// clears it.
    private func persistIfNeeded(_ context: inout ScopeContext) {
        guard !context.loadFailed else { return }
        let currentTime = now()
        guard scheduler.shouldSave(
            state: context.state, diskState: context.diskState,
            now: currentTime, lastSaveAt: context.lastSaveAt
        ) else { return }
        do {
            try store.save(context.state, scopeKey: context.scopeKey)
            context.diskState = context.state
            context.lastSaveAt = currentTime
            context.persistenceFailed = false
        } catch {
            context.persistenceFailed = true
        }
    }

    private func snapshot(of context: ScopeContext) -> QuotaCycleSnapshot {
        QuotaCycleSnapshot(
            loaded: true,
            closed: context.state.closed,
            current: context.state.current,
            pendingTransition: context.state.pendingTransition,
            generation: context.generation,
            persistenceFailed: context.persistenceFailed,
            archivedWeeks: context.archivedWeeks)
    }

    private func cachedScopeKey(apiKey: String) throws -> String {
        if let cached = scopeKeyCache[apiKey] { return cached }
        let key = try store.scopeKey(apiKey: apiKey)
        scopeKeyCache[apiKey] = key
        return key
    }
}

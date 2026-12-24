import Foundation

/// Local heuristics for turning raw subscription-month quota observations into cycles.
/// These are client-side judgement parameters, not Kimi server guarantees.
struct QuotaCyclePolicy {
    var resetJitter: TimeInterval = 120
    var meaningfulDrop: Double = 1            // percentage points, candidate signal only
    var confirmationMinDelay: TimeInterval = 10
    var confirmationMaxDelay: TimeInterval = 180
    var maximumContinuousGap: TimeInterval = 15 * 60
    var heartbeatInterval: TimeInterval = 5 * 60
}

/// One raw observation accepted from a real subscription-month quota response.
struct QuotaObservation: Codable, Equatable {
    let requestStartedAt: Date
    let observedAt: Date
    let usedPercent: Double
    let resetAt: Date

    var isValid: Bool {
        requestStartedAt <= observedAt && observedAt < resetAt && usedPercent.isFinite
            && (0...100).contains(usedPercent)
            && resetAt.timeIntervalSince1970.isFinite
            && observedAt.timeIntervalSince1970.isFinite
            && requestStartedAt.timeIntervalSince1970.isFinite
    }

    /// Build a history sample from one quota request round's **own** limit_month_total
    /// response. Only a response that itself carries a valid ratio and reset
    /// (and no error) yields a sample: a failed round, a missing field or a
    /// merged old value never becomes an observation, so no fabricated or
    /// stale percentages can enter the history.
    static func accepted(
        requestStartedAt: Date,
        observedAt: Date,
        usedRatio: Double?,
        reset: Date?,
        error: String?
    ) -> QuotaObservation? {
        guard error == nil, let usedRatio, usedRatio.isFinite,
              (0...1).contains(usedRatio), let reset else { return nil }
        let sample = QuotaObservation(
            requestStartedAt: requestStartedAt, observedAt: observedAt,
            usedPercent: usedRatio * 100, resetAt: reset)
        return sample.isValid ? sample : nil
    }
}

enum QuotaCycleEnd: String, Codable {
    case natural, windowChanged, gap
}

enum QuotaCycleStart: String, Codable {
    case firstObservation, observedTransition, afterGap
}

struct QuotaCycleRecord: Codable, Equatable, Identifiable {
    let id: UUID
    var startKind: QuotaCycleStart
    /// Only a continuously observed natural rollover proves the next period's start.
    var startedAt: Date?
    var firstObservedAt: Date
    /// Latest confirmed deadline, including equal-percentage observations.
    var expectedResetAt: Date
    var lastObservedAt: Date
    var lastObservedUsedPercent: Double
    var boundaryLower: Date?
    var boundaryUpper: Date?
    var end: QuotaCycleEnd?
    var incomplete: Bool
    var evidence: [QuotaObservation]

    /// Keep the tolerance centered on the first reading. Using the latest
    /// deadline here would let small successive changes move it indefinitely.
    var resetAnchor: Date { evidence.first?.resetAt ?? expectedResetAt }

    func matchesReset(_ reset: Date, tolerance: TimeInterval = QuotaCyclePolicy().resetJitter) -> Bool {
        abs(reset.timeIntervalSince(resetAnchor)) <= tolerance
    }

    var remainingAtLastObservation: Double {
        max(0, min(100, 100 - lastObservedUsedPercent))
    }
    var wasObservedFull: Bool { lastObservedUsedPercent == 100 }
}

/// Pure state machine for subscription-month quota cycle history.
struct QuotaCycleState: Codable, Equatable {
    static let schemaVersion = 2

    var schemaVersion: Int = QuotaCycleState.schemaVersion
    var closed: [QuotaCycleRecord] = []
    var current: QuotaCycleRecord?
    var lastObservation: QuotaObservation?
    var lastRequestStartedAt: Date?
    var pendingTransition: PendingQuotaTransition?
    /// First samples of abnormal candidates, retained when rolled back,
    /// superseded or confirmed as a same-cycle correction.
    var anomalousObservations: [QuotaObservation] = []
    var rejectedInvalidCount: Int = 0
    var rejectedOutOfOrderCount: Int = 0
    var rejectedAmbiguousCount: Int = 0
    var rollbackCount: Int = 0
    var expiredCandidateCount: Int = 0
}

/// Candidate transition awaiting an independent confirmation request.
struct PendingQuotaTransition: Codable, Equatable {
    var previousCycleID: UUID
    var firstNewWindowSample: QuotaObservation
    var reason: QuotaCycleEnd
    var awaitingConfirmation: Bool
    /// True when the candidate came from a same-reset proportion drop.
    var isProportionFix: Bool
    /// Original event when a fluctuating or expired correction is re-anchored.
    var initialProportionFixSample: QuotaObservation? = nil

    var originalSample: QuotaObservation {
        initialProportionFixSample ?? firstNewWindowSample
    }
}

struct QuotaCycleReducer {
    let policy: QuotaCyclePolicy

    init(policy: QuotaCyclePolicy = QuotaCyclePolicy()) {
        self.policy = policy
    }

    /// Fold one raw observation into the state, following the §2.4 decision
    /// table. Invalid values, out-of-order requests and backward resets are
    /// rejected; ambiguous changes stay candidates until an independent
    /// request confirms or rolls them back. Nothing is silently explained as
    /// natural expiry.
    func ingest(_ sample: QuotaObservation, into state: inout QuotaCycleState) {
        guard sample.isValid else {
            state.rejectedInvalidCount += 1
            return
        }
        if let lastStarted = state.lastRequestStartedAt,
           sample.requestStartedAt <= lastStarted {
            state.rejectedOutOfOrderCount += 1
            return
        }
        if let lastObservation = state.lastObservation,
           sample.observedAt < lastObservation.observedAt {
            // A newer request paired with an older response observation (or a
            // clock rollback) must not move cycle time backwards.
            state.rejectedOutOfOrderCount += 1
            return
        }
        state.lastRequestStartedAt = sample.requestStartedAt

        guard let current = state.current else {
            state.current = QuotaCycleReducer.openCycle(from: sample)
            state.lastObservation = sample
            return
        }

        if current.matchesReset(sample.resetAt, tolerance: policy.resetJitter) {
            ingestSameWindow(sample, into: &state)
            return
        }

        // The window moved. A backward reset is never explained as expiry.
        guard sample.resetAt > current.resetAnchor else {
            state.rejectedAmbiguousCount += 1
            return
        }

        // Candidate corrections do not overwrite the current record, but a
        // valid old-window sample still proves that observation continued.
        // For an already pending new window, its own recent observations
        // likewise prevent a confirmation from becoming a fabricated gap.
        // An unrelated window must never extend either continuity chain.
        var lastContinuousAt = current.lastObservedAt
        if let last = state.lastObservation {
            let lastMatchesCurrent = current.matchesReset(last.resetAt, tolerance: policy.resetJitter)
            var samePendingWindow = false
            if let pending = state.pendingTransition, !pending.isProportionFix {
                let reset = pending.firstNewWindowSample.resetAt
                samePendingWindow = abs(last.resetAt.timeIntervalSince(reset)) <= policy.resetJitter
                    && abs(sample.resetAt.timeIntervalSince(reset)) <= policy.resetJitter
            }
            if lastMatchesCurrent || samePendingWindow {
                lastContinuousAt = max(lastContinuousAt, last.observedAt)
            }
        }
        let silence = sample.observedAt.timeIntervalSince(lastContinuousAt)
        if silence > policy.maximumContinuousGap {
            closeCurrentAsGap(with: sample, into: &state)
            return
        }

        if let pending = state.pendingTransition {
            if pending.isProportionFix {
                // A real window change supersedes a proportion-fix candidate.
                state.anomalousObservations.append(pending.originalSample)
                state.pendingTransition = makeWindowCandidate(
                    from: sample, current: current, reason: nil)
                state.lastObservation = sample
                return
            }
            let first = pending.firstNewWindowSample
            let delay = sample.observedAt.timeIntervalSince(first.observedAt)
            let sameCandidate = abs(sample.resetAt.timeIntervalSince(first.resetAt)) <= policy.resetJitter
            if delay > policy.confirmationMaxDelay {
                // An expired outlier must not block a different stable window
                // until the gap timeout. Require a fresh independent pair.
                state.expiredCandidateCount += 1
                if !sameCandidate { state.anomalousObservations.append(first) }
                state.pendingTransition = makeWindowCandidate(
                    from: sample, current: current, reason: sameCandidate ? pending.reason : nil)
                state.lastObservation = sample
            } else if sameCandidate, sample.requestStartedAt >= first.observedAt,
                      delay >= policy.confirmationMinDelay {
                confirm(pending, with: sample, into: &state)
            } else {
                state.rejectedAmbiguousCount += 1
            }
            return
        }

        state.pendingTransition = makeWindowCandidate(
            from: sample, current: current, reason: nil)
        state.lastObservation = sample
    }

    // MARK: - Paths

    /// Same-reset sample. A meaningful proportion drop (>= meaningfulDrop)
    /// with an unchanged reset needs independent, consistent confirmation.
    private func ingestSameWindow(
        _ sample: QuotaObservation, into state: inout QuotaCycleState
    ) {
        guard var current = state.current else { return }
        if let pending = state.pendingTransition, pending.isProportionFix,
           isMeaningfulDifference(current.lastObservedUsedPercent - sample.usedPercent) {
            let first = pending.firstNewWindowSample
            let delay = sample.observedAt.timeIntervalSince(first.observedAt)
            // Overlapping requests are not independent, even if responses
            // happen to arrive more than ten seconds apart.
            guard sample.requestStartedAt >= first.observedAt,
                  delay >= policy.confirmationMinDelay else {
                state.lastObservation = sample
                return
            }
            if delay > policy.confirmationMaxDelay
                || isMeaningfulDifference(abs(sample.usedPercent - first.usedPercent)) {
                var renewed = pending
                renewed.initialProportionFixSample = pending.originalSample
                renewed.firstNewWindowSample = sample
                state.pendingTransition = renewed
                state.lastObservation = sample
                if delay > policy.confirmationMaxDelay { state.expiredCandidateCount += 1 }
                return
            }
            state.anomalousObservations.append(pending.originalSample)
            current.evidence.append(first)
            current.evidence.append(sample)
            current.expectedResetAt = sample.resetAt
            current.lastObservedAt = sample.observedAt
            current.lastObservedUsedPercent = sample.usedPercent
            state.current = current
            state.pendingTransition = nil
            state.lastObservation = sample
            return
        }
        if let pending = state.pendingTransition {
            // Back to the old window: roll the candidate back, keep the
            // abnormal evidence, leave no fabricated closed cycle behind.
            state.anomalousObservations.append(pending.originalSample)
            state.rollbackCount += 1
            state.pendingTransition = nil
        }
        let drop = current.lastObservedUsedPercent - sample.usedPercent
        if isMeaningfulDifference(drop) {
            state.pendingTransition = PendingQuotaTransition(
                previousCycleID: current.id,
                firstNewWindowSample: sample,
                reason: .windowChanged,
                awaitingConfirmation: true,
                isProportionFix: true)
            state.lastObservation = sample
            return
        }
        // Equal percentages advance the deadline and time in memory without
        // adding evidence or forcing a save on each poll.
        current.expectedResetAt = sample.resetAt
        current.lastObservedAt = sample.observedAt
        current.lastObservedUsedPercent = sample.usedPercent
        if drop != 0 { current.evidence.append(sample) }
        state.current = current
        state.lastObservation = sample
    }

    /// Decimal percentages can straddle the threshold by a few binary
    /// floating-point ulps (for example 16.4 - 15.4).
    private func isMeaningfulDifference(_ difference: Double) -> Bool {
        difference >= policy.meaningfulDrop - 1e-9
    }

    /// A forward window change within the continuous-observation budget
    /// becomes a candidate. `reason == nil` derives it: samples taken at or
    /// after the old deadline are natural rotations, earlier ones are
    /// window changes with unknown cause.
    private func makeWindowCandidate(
        from sample: QuotaObservation,
        current: QuotaCycleRecord,
        reason: QuotaCycleEnd?
    ) -> PendingQuotaTransition {
        let resolved = reason ?? (current.expectedResetAt > current.lastObservedAt
            && sample.observedAt >= current.expectedResetAt ? .natural : .windowChanged)
        return PendingQuotaTransition(
            previousCycleID: current.id,
            firstNewWindowSample: sample,
            reason: resolved,
            awaitingConfirmation: true,
            isProportionFix: false)
    }

    /// Second independent request on the same new window: seal the old
    /// segment before the first new-window request, open the new cycle from
    /// the observed transition. Old percentages are never overwritten.
    private func confirm(
        _ pending: PendingQuotaTransition,
        with sample: QuotaObservation,
        into state: inout QuotaCycleState
    ) {
        guard var sealed = state.current,
              sealed.id == pending.previousCycleID else {
            state.rejectedAmbiguousCount += 1
            return
        }
        sealed.boundaryLower = sealed.lastObservedAt
        sealed.boundaryUpper = pending.firstNewWindowSample.requestStartedAt
        // A pending transition persisted by an older schema-2 build may
        // carry a deadline that predates its own last confirmed observation.
        let natural = pending.reason == .natural && sealed.expectedResetAt > sealed.lastObservedAt
            && sealed.expectedResetAt <= pending.firstNewWindowSample.observedAt
        sealed.end = natural ? .natural : .windowChanged
        state.closed.append(sealed)

        var next = QuotaCycleReducer.openCycle(
            from: pending.firstNewWindowSample, startKind: .observedTransition,
            startedAt: natural ? sealed.expectedResetAt : nil)
        next.evidence.append(sample)
        next.expectedResetAt = sample.resetAt
        next.lastObservedAt = sample.observedAt
        next.lastObservedUsedPercent = sample.usedPercent
        state.current = next
        state.pendingTransition = nil
        state.lastObservation = sample
    }

    /// Window changed after a long silence: close the old segment as a gap
    /// and start a fresh cycle whose beginning is explicitly unknown.
    private func closeCurrentAsGap(
        with sample: QuotaObservation, into state: inout QuotaCycleState
    ) {
        if let pending = state.pendingTransition {
            state.anomalousObservations.append(pending.originalSample)
            state.pendingTransition = nil
        }
        guard var sealed = state.current else { return }
        sealed.boundaryLower = sealed.lastObservedAt
        sealed.boundaryUpper = sample.requestStartedAt
        sealed.end = .gap
        state.closed.append(sealed)
        state.current = QuotaCycleReducer.openCycle(
            from: sample, startKind: .afterGap)
        state.lastObservation = sample
    }

    private static func openCycle(
        from sample: QuotaObservation,
        startKind: QuotaCycleStart = .firstObservation,
        startedAt: Date? = nil
    ) -> QuotaCycleRecord {
        QuotaCycleRecord(
            id: UUID(),
            startKind: startKind,
            startedAt: startedAt,
            firstObservedAt: sample.observedAt,
            expectedResetAt: sample.resetAt,
            lastObservedAt: sample.observedAt,
            lastObservedUsedPercent: sample.usedPercent,
            boundaryLower: nil,
            boundaryUpper: nil,
            end: nil,
            incomplete: startedAt == nil,
            evidence: [sample])
    }
}

/// Read-only projection of the old weekly file. Missing `end` denotes the
/// interrupted week; its final observed ratio may be a legacy placeholder.
struct ArchivedQuotaWeek: Decodable, Equatable {
    let firstObservedAt: Date
    let lastObservedAt: Date
    let lastObservedUsedPercent: Double
    let end: QuotaCycleEnd?

    var isValid: Bool {
        firstObservedAt <= lastObservedAt && (0...100).contains(lastObservedUsedPercent)
    }
}

// MARK: - UI-facing snapshot

/// Stable, UI-ready value type for one credential scope's quota cycle
/// history. The view layer reads only snapshots; it never touches the store,
/// the coordinator queue or mutable state. Snapshots are plain values, so a
/// later state change can never retroactively alter what the UI is showing.
struct QuotaCycleSnapshot: Equatable {
    /// True once the scope's history has been read from disk (even when the
    /// history is empty). False while no scope is active or a read failed,
    /// when the UI shows a neutral placeholder instead of stale data.
    var loaded: Bool
    var closed: [QuotaCycleRecord]
    var current: QuotaCycleRecord?
    var pendingTransition: PendingQuotaTransition?
    /// Credential-round generation this snapshot belongs to. Production
    /// snapshots always carry it so a late main-thread delivery from a
    /// superseded round can be dropped before touching the UI; `inactive`
    /// and preview fixtures use `nil`. Never carries apiKey/scopeKey.
    var generation: Int? = nil
    /// True when the scope's last load or save failed. The UI shows
    /// 「历史未保存」 without discarding the in-memory observations.
    var persistenceFailed: Bool
    /// Kept separate from the monthly chart, selection and paging. A nil
    /// archive means the legacy file could not be read, not a monthly error.
    var archivedWeeks: [ArchivedQuotaWeek]? = []

    /// Snapshot delivered before any credential scope is active.
    static let inactive = QuotaCycleSnapshot(
        loaded: false, closed: [], current: nil,
        pendingTransition: nil, persistenceFailed: false)

    /// Fixed in-memory preview fixture (twelve closed cycles + the current
    /// one, thirteen rounds in total so paging geometry can be checked).
    /// It is built from a constant epoch, never touches disk, credentials or
    /// the real clock, and preview paths inject it instead of ever
    /// constructing a coordinator or a real history store.
    static let previewFixture: QuotaCycleSnapshot = makePreviewFixture(
        closed: [(100, .natural), (58, .natural), (72, .windowChanged), (40, .gap),
                 (93, .natural), (66, .natural), (88, .windowChanged), (44, .natural),
                 (30, .gap), (100, .natural), (62, .windowChanged), (85, .natural)],
        currentUsed: 42, pending: false)
    static let previewOneFixture: QuotaCycleSnapshot = {
        var result = makePreviewFixture(closed: [], currentUsed: 42, pending: false)
        // 升级场景，只有一笔新月度记录，有独立的旧周归档。
        let date = Date(timeIntervalSince1970: 1_763_000_000)
        result.archivedWeeks = [
            ArchivedQuotaWeek(firstObservedAt: date.addingTimeInterval(-11 * 86_400),
                              lastObservedAt: date.addingTimeInterval(-4 * 86_400),
                              lastObservedUsedPercent: 85, end: .natural),
            ArchivedQuotaWeek(firstObservedAt: date.addingTimeInterval(-4 * 86_400),
                              lastObservedAt: date, lastObservedUsedPercent: 0, end: nil)
        ]
        return result
    }()
    static let previewSixFixture: QuotaCycleSnapshot = makePreviewFixture(
        closed: [(81, .natural), (72, .windowChanged), (40, .gap), (93, .natural), (66, .natural)],
        currentUsed: 42, pending: false)
    static let previewLongFixture: QuotaCycleSnapshot = makePreviewFixture(
        closed: Array(repeating: (72, .natural), count: 24),
        currentUsed: 42, pending: false)
    /// 短历史（3 个已结束 + 当前，共 4 轮 < 6 轮）：验证不足一轮屏时卡片保持固定高度。
    static let previewShortFixture: QuotaCycleSnapshot = makePreviewFixture(
        closed: [(81, .natural), (72, .windowChanged), (40, .gap)],
        currentUsed: 42, pending: false)

    static let previewCrossYearFixture: QuotaCycleSnapshot = makePreviewFixture(
        closed: [(81, .natural), (72, .windowChanged)], currentUsed: 42, pending: false,
        base: Date(timeIntervalSince1970: 1_767_312_000)) // 2026-01-02 UTC，各时区的当前轮均落在一月
    static let previewLoadFailedFixture = QuotaCycleSnapshot(
        loaded: false, closed: [], current: nil,
        pendingTransition: nil, persistenceFailed: true)
    /// 当前轮次带未确认窗口变化候选：详情显示「窗口变化待确认」，不产生新历史柱。
    static let previewPendingFixture: QuotaCycleSnapshot = makePreviewFixture(
        closed: [(81, .natural), (72, .windowChanged)],
        currentUsed: 42, pending: true)
    static let previewCorrectionFixture: QuotaCycleSnapshot = makePreviewFixture(
        closed: [(81, .natural), (72, .windowChanged)],
        currentUsed: 72, pending: true, correction: true)
    /// 已加载但零记录：空态占位文案，不渲染图表、不伪造历史。
    static let previewEmptyFixture = QuotaCycleSnapshot(
        loaded: true, closed: [], current: nil,
        pendingTransition: nil, persistenceFailed: false)

    // 展示样例采用连续包月的 30 天周期。正式历史只认观测到的重置边界。
    private static let previewPeriod: TimeInterval = 30 * 86_400

    /// Align the synthetic chart once, after preview options set the header.
    /// Never call from production. Pending candidates retain the last confirmed use.
    func alignedToMonthlyReset(_ reset: Date?, used: Double?) -> Self {
        guard let current, let reset else { return self }
        let ratio = used.flatMap { (0...1).contains($0) ? $0 * 100 : nil }
        let use = pendingTransition == nil ? ratio ?? current.lastObservedUsedPercent
                                          : current.lastObservedUsedPercent
        var result = Self.makePreviewFixture(
            closed: closed.compactMap { record in record.end.map { (record.lastObservedUsedPercent, $0) } },
            currentUsed: use, pending: pendingTransition != nil,
            correction: pendingTransition?.isProportionFix ?? false,
            base: reset.addingTimeInterval(-Self.previewPeriod))
        result.persistenceFailed = persistenceFailed
        result.archivedWeeks = archivedWeeks
        return result
    }

    private static func makePreviewFixture(
        closed usedEnds: [(used: Double, end: QuotaCycleEnd)],
        currentUsed: Double?,
        pending: Bool,
        correction: Bool = false,
        base: Date = Date(timeIntervalSince1970: 1_763_000_000)
    ) -> QuotaCycleSnapshot {
        func evidence(_ requestOffset: Double, _ used: Double,
                      _ resetOffset: Double) -> QuotaObservation {
            QuotaObservation(
                requestStartedAt: base.addingTimeInterval(requestOffset),
                observedAt: base.addingTimeInterval(requestOffset + 60),
                usedPercent: used,
                resetAt: base.addingTimeInterval(resetOffset))
        }
        var closed: [QuotaCycleRecord] = []
        for (index, entry) in usedEnds.enumerated() {
            let startOffset = Double(index - usedEnds.count) * previewPeriod
            let endOffset = startOffset + previewPeriod
            let first = evidence(startOffset, entry.used, endOffset)
            let last = evidence(endOffset - 120, entry.used, endOffset)
            closed.append(QuotaCycleRecord(
                id: UUID(),
                startKind: .observedTransition,
                startedAt: base.addingTimeInterval(startOffset),
                firstObservedAt: first.observedAt,
                expectedResetAt: last.resetAt,
                lastObservedAt: last.observedAt,
                lastObservedUsedPercent: entry.used,
                boundaryLower: last.observedAt,
                boundaryUpper: base.addingTimeInterval(endOffset + (entry.end == .gap ? 3600 : 30)),
                end: entry.end,
                incomplete: false,
                evidence: [first, last]))
        }
        var current: QuotaCycleRecord?
        var pendingTransition: PendingQuotaTransition?
        if let currentUsed {
            let first = evidence(-60, currentUsed, previewPeriod)
            // The first sample after an upgrade has no observed monthly boundary.
            let firstMonth = closed.isEmpty && !pending
            current = QuotaCycleRecord(
                id: UUID(),
                startKind: firstMonth ? .firstObservation : .observedTransition,
                startedAt: firstMonth ? nil : base,
                firstObservedAt: first.observedAt,
                expectedResetAt: first.resetAt,
                lastObservedAt: first.observedAt,
                lastObservedUsedPercent: currentUsed,
                boundaryLower: nil,
                boundaryUpper: nil,
                end: nil,
                incomplete: firstMonth,
                evidence: [first])
            if pending, let current {
                pendingTransition = PendingQuotaTransition(
                    previousCycleID: current.id,
                    firstNewWindowSample: correction ? evidence(3700, 70, previewPeriod)
                        : evidence(3700, 3, 2 * previewPeriod),
                    reason: .windowChanged,
                    awaitingConfirmation: true,
                    isProportionFix: correction)
            }
        }
        return QuotaCycleSnapshot(
            loaded: true, closed: closed, current: current,
            pendingTransition: pendingTransition, persistenceFailed: false)
    }

    var recordCount: Int { closed.count + (current == nil ? 0 : 1) }
}

// MARK: - Browsing model

/// Pure paging and selection model for the cycle history card.
///
/// Pages are anchored on the newest end of a chronological (oldest-first)
/// record list and clamp to the available records; the browser never holds
/// raw indices that a new record could silently invalidate. The selection is
/// a stable cycle ID, so refresh and rebuild can restore the exact same
/// viewing position.
struct QuotaCycleBrowser: Equatable {
    let pageSize: Int
    let initialWindow: Int
    private(set) var windowSize: Int
    private(set) var olderPage: Int
    var selectedCycleID: UUID?

    init(pageSize: Int = 6, initialWindow: Int = 12) {
        self.pageSize = max(1, pageSize)
        self.initialWindow = max(self.pageSize, initialWindow)
        self.windowSize = self.initialWindow
        self.olderPage = 0
        self.selectedCycleID = nil
    }

    /// Indices of the records visible right now. Page 0 is always the newest
    /// `pageSize` records; each older page moves one page toward the oldest.
    func visibleRange(total: Int) -> Range<Int> {
        let safeTotal = max(0, total)
        let safeSize = max(1, pageSize)
        let maxPage = max(0, (safeTotal - 1) / safeSize)
        let page = min(max(0, olderPage), maxPage)
        let upper = max(0, safeTotal - page * safeSize)
        return max(0, upper - safeSize)..<upper
    }

    mutating func showOlderPage() { olderPage += 1 }

    mutating func showNewerPage() { olderPage = max(0, olderPage - 1) }

    /// 「更早记录」: extend the browsable window by one initial batch. There
    /// is no storage cap. Preserve pinned records when the newest end moves.
    mutating func loadEarlier() { windowSize += initialWindow }

    /// The only reset trigger: switching the credential scope clears the
    /// page anchor, the selection and the browsing window.
    mutating func reset() {
        olderPage = 0
        selectedCycleID = nil
        windowSize = max(pageSize, initialWindow)
    }

    // MARK: - 窗口化浏览（首批最近 initialWindow 条，「更早记录」每次再扩展一批）
    //
    // 图表永远不一次性展示全部历史：可浏览条数 = min(总条数, 浏览窗口)，页码基于
    // 可浏览条数 clamp；窗口是页大小的整数倍，映射回全量索引后最旧一页恰好覆盖
    // 窗口起点。扩展只由用户主动触发（「更早记录」按钮或方向键到达最旧已载页）。

    /// 当前可浏览条数（浏览窗口内）。
    static func browsableCount(total: Int, windowSize: Int) -> Int {
        min(max(0, total), max(1, windowSize))
    }

    /// 窗口之外是否还有未载入的更早记录（决定「更早记录」入口是否可用）。
    static func hasMoreBeyondWindow(total: Int, windowSize: Int) -> Bool {
        total > max(1, windowSize)
    }

    /// 某一屏在全量（旧→新）索引中的范围。页码先按可浏览条数 clamp，
    /// 再映射回全量索引；窗口为页大小整数倍时最旧页不会越过窗口起点。
    static func windowedRange(total: Int, windowSize: Int,
                              pageOffset: Int, pageSize: Int = 6) -> Range<Int> {
        let browsable = browsableCount(total: total, windowSize: windowSize)
        guard browsable > 0 else { return 0..<0 }
        let safeSize = max(1, pageSize)
        let maxPage = max(0, (browsable - 1) / safeSize)
        let page = min(max(0, pageOffset), maxPage)
        let upper = max(0, total - page * safeSize)
        return max(0, upper - safeSize)..<upper
    }

    mutating func select(_ id: UUID?) { selectedCycleID = id }

    /// 把固定选择移动到指定轮次，并把页锚点跟过去（键盘逐组/跨页用）。
    /// 只锚定当前浏览窗口内的 ID：窗口之外的更早 ID 由调用方先 `loadEarlier()`
    /// 扩展窗口，再 reveal；不在窗口内时不改页锚（渲染端按可浏览条数 clamp）。
    mutating func reveal(_ id: UUID, chronologicalIDs: [UUID]) {
        selectedCycleID = id
        let windowed = Array(chronologicalIDs.suffix(max(pageSize, windowSize)))
        guard let index = windowed.firstIndex(of: id) else { return }
        let total = windowed.count
        olderPage = max(0, (total - 1 - index) / pageSize)
    }

    /// The record list changed (e.g. a cycle closed while the user browses
    /// history). Pages never jump back to the newest page on their own —
    /// only a credential scope switch does that. When a selection exists the
    /// page anchor follows it so the selection stays visible; otherwise the
    /// current page anchor is preserved as-is.
    mutating func noteRecordsChanged(chronologicalIDs: [UUID]) {
        guard let selected = selectedCycleID,
              let index = chronologicalIDs.firstIndex(of: selected) else { return }
        let total = chronologicalIDs.count
        let safeSize = max(1, pageSize)
        // 固定在已加载窗口最早一轮时，新轮次会把它挤出窗口。同步扩展，
        // 否则渲染层会把页码截回上一页，导致固定轮次从屏幕消失。
        while total - index > windowSize { loadEarlier() }
        let pageOfSelected = (total - 1 - index) / safeSize
        if pageOfSelected != olderPage {
            olderPage = pageOfSelected
        }
    }
}

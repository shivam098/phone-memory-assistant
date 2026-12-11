import Foundation
import MemoryCore
import UIKit

/// What happened to a finished capture.
enum CaptureFilingResult {
    /// Organized and filed; the card shows the items.
    case filed(CaptureRecord, items: [OrganizedItem], reminders: ReminderScheduleOutcome)
    /// Saved, but organizing needs a decision ("Apple Intelligence only" couldn't run, or nothing was found).
    case needsAttention(CaptureRecord)
    /// Organized on a locked iPhone: sealed until unlock, when it is filed with the same items;
    /// its reminders are already scheduled (spec: Locked capture).
    case filedWhileLocked(LockedCaptureResult, reminders: ReminderScheduleOutcome)
    /// The transcript is sealed in the vault; it is organized after the iPhone is unlocked.
    case savedForLater(note: String?)
    /// The transcript was forgotten before it was filed, so nothing was saved or filed.
    case forgotten
    case failed(String)
}

/// Whether files protected until unlock can be opened now (false on a locked iPhone).
@MainActor
enum ProtectedData {
    static var isAvailable: Bool {
        #if DEBUG
        if DebugHooks.simulatedLock { return false }
        #endif
        return UIApplication.shared.isProtectedDataAvailable
    }
}

/// Saves a capture's transcript and files what the organizer found (spec: Speak to organize). Shared by
/// live captures, captures said while locked, and the card's "Organize with rules" / "Try again".
///
/// A thought is never only in memory: while it is spoken, checkpoints are sealed to the vault; when
/// it ends, the transcript is saved first and a content-free pending note marks it until it is filed
/// durably. On a locked iPhone the organizer still runs (in memory); its result is sealed to the
/// vault's public key and filed at unlock, and reminders are scheduled at once.
@MainActor
final class CaptureFiler {
    let workspace: MemoryWorkspaceModel?
    let store: OrganizerStore
    let settings: CaptureSettings
    let pending: PendingQuickCaptureQueue
    let lockedStage: LockedCaptureStage
    let reminders: ReminderScheduler
    let runner: CaptureOrganizerRunner
    /// Runs the organizer on a transcript (the runner above); a test can change the transcript meanwhile.
    typealias Organize = @MainActor (
        _ transcript: String,
        _ mode: QuickCaptureMode,
        _ listNames: [String],
        _ preference: OrganizerPreference,
        _ language: CaptureLanguage,
        _ now: Date
    ) async -> OrganizeOutcome
    private let organize: Organize

    /// The capture being spoken or filed right now; pending work for it is left alone.
    private(set) var inFlightSourceId: UUID?
    private var inFlightQueued = false
    private var releasedSealedIds = Set<UUID>()
    private var fullPendingPassRequested = false
    private(set) var isOrganizingPending = false {
        didSet { onPendingProcessingChange?() }
    }
    var onPendingProcessingChange: (@MainActor () -> Void)?
    /// Transcripts forgotten while the app runs: filing already under way for them is dropped.
    private var forgottenSourceIds = Set<UUID>()
    /// How often a transcript corrected while it was being organized is organized again.
    private static let maxReorganizeRuns = 3

    /// List names the organizer may match while the iPhone is locked (the real lists can't be read
    /// then). Spoken list names are matched to the real lists when the capture is filed at unlock.
    static let lockedListNames = OrganizerDocument.seeded(now: .distantPast).lists.map(\.title)

    init(
        workspace: MemoryWorkspaceModel?,
        store: OrganizerStore,
        settings: CaptureSettings,
        pending: PendingQuickCaptureQueue,
        lockedStage: LockedCaptureStage,
        reminders: ReminderScheduler,
        organize: Organize? = nil
    ) {
        self.workspace = workspace
        self.store = store
        self.settings = settings
        self.pending = pending
        self.lockedStage = lockedStage
        self.reminders = reminders
        let runner = CaptureOrganizerRunner()
        self.runner = runner
        self.organize = organize ?? { transcript, mode, listNames, preference, language, now in
            await runner.organize(
                transcript: transcript,
                mode: mode,
                listNames: listNames,
                preference: preference,
                language: language,
                now: now
            )
        }
    }

    /// Item ids whose reminders were scheduled while locked and whose capture isn't filed yet.
    var protectedReminderIds: Set<UUID> {
        Set(pending.all().flatMap(\.reminderItemIds))
    }

    /// Captures waiting to be filed, not counting the one in progress.
    var pendingCount: Int {
        Set(pending.all().map(\.sourceId) + lockedStage.sourceIds()).subtracting([inFlightSourceId].compactMap { $0 }).count
    }

    func sourceForgotten(_ id: UUID) {
        forgottenSourceIds.insert(id)
    }

    private func wasForgotten(_ id: UUID) -> Bool {
        forgottenSourceIds.contains(id) || workspace?.vault.wasForgotten(id) == true
    }

    /// A forgotten transcript leaves nothing waiting to be filed.
    private func dropForgotten(_ id: UUID) -> CaptureFilingResult {
        lockedStage.remove(sourceId: id)
        try? pending.remove(sourceId: id)
        return .forgotten
    }

    // MARK: - While speaking

    func beginCapture(sourceId: UUID) {
        inFlightSourceId = sourceId
        inFlightQueued = false
    }

    func endCapture(sourceId: UUID) {
        guard inFlightSourceId == sourceId else { return }
        inFlightSourceId = nil
        inFlightQueued = false
        // Unlock may already have drained the queue, skipping this Stop while it owned the ID.
        if store.isLoaded, lockedStage.contains(sourceId: sourceId) {
            releasedSealedIds.insert(sourceId)
            if !isOrganizingPending { Task { await drainPending() } }
        }
    }

    /// Seals what has been heard so far, so the thought survives the app being closed (or iOS ending
    /// it) before it is filed, with the audio heard so far when Keep audio is on. Works while locked. The
    /// next launch after unlock organizes it.
    func checkpoint(source: Source, record: CaptureRecord, audio: Data? = nil) {
        guard let workspace, !wasForgotten(source.id) else { return }
        let (kept, playback) = keptAudio(audio, of: source, durationMs: record.durationMs)
        do {
            try workspace.checkpointQuickCapture(kept, playback: playback)
            if !inFlightQueued {
                try pending.append(Self.pendingEntry(for: record, interrupted: true))
                inFlightQueued = true
            }
        } catch {
            // The final save reports problems; listening goes on.
        }
    }

    /// The capture described with the audio Speak keeps for it under the current Keep audio choice, and
    /// that audio; without it when the choice is Don't keep or nothing was encoded.
    private func keptAudio(_ audio: Data?, of source: Source, durationMs: Int64) -> (Source, Data?) {
        let retention = settings.audioRetention
        guard let audio, !audio.isEmpty, retention.keepsAudio else {
            var withoutAudio = source
            withoutAudio.retainedAudio = []
            return (withoutAudio, nil)
        }
        return (source.withCaptureAudio(bytes: audio.count, durationMs: durationMs, retention: retention), audio)
    }

    // MARK: - Filing

    /// Saves the transcript, then organizes it: filed now when the organizer is open, or sealed for
    /// unlock when the iPhone is locked. The organizer reads the copy that was saved, which keeps any
    /// correction made to its checkpoint in Notebook while it was spoken. `audio` is the capture's
    /// compressed audio, kept with the transcript as Keep audio says (spec: Spoken capture).
    func save(source: Source, record: CaptureRecord, language: CaptureLanguage, audio: Data? = nil) async -> CaptureFilingResult {
        guard let workspace else { return .failed("Mera Saathi's vault couldn't be opened, so nothing was saved.") }
        // Its checkpoint can show in Notebook while it is spoken, and be forgotten there.
        guard !wasForgotten(source.id) else { return dropForgotten(source.id) }
        // Noted before the transcript is saved, so a saved thought is organized later (at the next launch
        // or unlock) whenever filing below doesn't finish. Content-free.
        let entry = Self.pendingEntry(for: record, interrupted: false)
        let earlierEntry = pending.all().first { $0.sourceId == source.id }
        let intentKept: Bool
        do {
            try pending.append(entry)
            intentKept = true
        } catch {
            intentKept = earlierEntry != nil
        }
        let (kept, playback) = keptAudio(audio, of: source, durationMs: record.durationMs)
        let saved: Source
        do {
            switch try workspace.saveQuickCapture(kept, playback: playback) {
            case .forgotten: return dropForgotten(source.id)
            case .saved: saved = workspace.sources.first { $0.id == source.id } ?? kept
            case .stagedWhileLocked:
                guard !workspace.correctedSourceIds.contains(source.id) else {
                    // Its correction in Notebook is in the vault, which can't be read until unlock:
                    // nothing is organized or alerted from the words heard before then.
                    return intentKept
                        ? .savedForLater(note: Self.correctedWhileLockedNote)
                        : .failed("\(Self.correctedWhileLockedReason) \(Self.notQueuedMessage)")
                }
                saved = kept
            }
        } catch {
            if let earlierEntry { try? pending.append(earlierEntry) } else { try? pending.remove(sourceId: source.id) }
            return .failed("Couldn't save what you said: \(error.localizedDescription)")
        }
        if ProtectedData.isAvailable {
            store.loadIfNeeded()
        }
        let outcome: OrganizeOutcome
        let organized: Source
        switch await organizeLatest(
            saved,
            mode: record.mode,
            preference: settings.organizer,
            language: language,
            now: record.createdAt
        ) {
        case .organized(let o, let s):
            (outcome, organized) = (o, s)
        case .forgotten:
            return dropForgotten(source.id)
        case .superseded:
            // Nothing is filed or scheduled from words that are no longer the transcript.
            return .failed("\(Self.supersededMessage) \(intentKept ? Self.queuedMessage : Self.notQueuedMessage)")
        case .changedWhileLocked:
            // Its pending note organizes it from the changed words at unlock.
            return intentKept
                ? .savedForLater(note: Self.changedWhileLockedNote)
                : .failed("\(Self.changedWhileLockedReason) \(Self.notQueuedMessage)")
        }
        switch outcome {
        case .organized(let output, let reason):
            var r = record
            r.organizerReason = reason
            if store.isLoaded {
                return await fileNow(r, output: output, source: organized, intentKept: intentKept)
            }
            let result = OrganizerStore.prepareLockedCapture(r, output: output, source: organized, now: Date())
            return await sealUntilUnlock(result, entry: entry, intentKept: intentKept)
        case .needsAttention(let problem):
            var r = record
            r.organizerReason = "You chose Apple Intelligence only."
            guard store.isLoaded else {
                // Apple Intelligence may be able to run after unlock; it is organized then.
                return intentKept ? .savedForLater(note: problem) : .failed("\(problem) \(Self.notQueuedMessage)")
            }
            guard let stored = store.commitDurably({ store.recordCaptureProblem(r, problem: problem) }) else {
                return .failed(notFiledMessage(intentKept: intentKept))
            }
            try? pending.remove(sourceId: source.id)
            return .needsAttention(stored)
        }
    }

    private enum LatestOrganize {
        /// Organized from `source`, whose words are still the transcript's (its revision may be older:
        /// filing re-anchors its citations, see `fileNow`).
        case organized(OrganizeOutcome, Source)
        /// The transcript was forgotten meanwhile.
        case forgotten
        /// Its words were still changing after `maxReorganizeRuns` runs: nothing may be filed from them.
        case superseded
        /// It changed in Notebook while it was being organized, then the iPhone locked, so the changed
        /// words can't be read: nothing may be filed or scheduled from the words that were organized.
        case changedWhileLocked
    }

    /// Said when a capture's words changed every time it was organized, so nothing was filed.
    static let supersededMessage = "It changed in Notebook while it was being organized, so nothing was filed yet."
    /// Why a capture finished on a locked iPhone isn't organized before unlock.
    static let correctedWhileLockedReason = "You corrected it in Notebook while you spoke, and your correction can't be read while your iPhone is locked, so nothing was organized or scheduled from it."
    static let correctedWhileLockedNote = "You corrected it in Notebook while you spoke; it is organized from your correction then."
    /// Why a capture changed while it was organized isn't filed before unlock.
    static let changedWhileLockedReason = "It changed in Notebook while it was being organized, and the change can't be read while your iPhone is locked, so nothing was organized or scheduled from it."
    static let changedWhileLockedNote = "It changed in Notebook while it was being organized; it is organized from the changed words then."

    /// Runs the organizer, then checks that the transcript it read is still the one in the vault: work
    /// for a transcript forgotten meanwhile is dropped, and a transcript corrected meanwhile is organized
    /// again from the corrected words, up to `maxReorganizeRuns` times. If the vault locked meanwhile, the
    /// words are kept only if the transcript last read before the lock is the one organized.
    private func organizeLatest(
        _ source: Source,
        mode: QuickCaptureMode,
        preference: OrganizerPreference,
        language: CaptureLanguage,
        now: Date
    ) async -> LatestOrganize {
        var current = source
        var run = 0
        while true {
            run += 1
            let readBefore = workspace?.lastReadRevisions[current.id]
            let outcome = await organize(
                current.authoritativeText,
                mode,
                store.isLoaded ? store.lists.map(\.title) : Self.lockedListNames,
                preference,
                language,
                now
            )
            if wasForgotten(current.id) { return .forgotten }
            guard let latest = workspace?.sources.first(where: { $0.id == current.id }) else {
                // Not readable (locked): changed before the lock if a newer revision was read meanwhile.
                return workspace?.lastReadRevisions[current.id] == readBefore ? .organized(outcome, current) : .changedWhileLocked
            }
            guard latest.revision != current.revision else { return .organized(outcome, current) }
            guard run < Self.maxReorganizeRuns else {
                // Same words in a newer revision can be filed; changed words can't.
                return latest.authoritativeText == current.authoritativeText ? .organized(outcome, current) : .superseded
            }
            current = latest
        }
    }

    /// Said when a saved capture couldn't be filed but its pending note is kept.
    static let queuedMessage = "What you said is saved in Notebook and will be organized again the next time Mera Saathi opens."
    /// Said when a saved capture couldn't be filed and its pending note couldn't be written either.
    static let notQueuedMessage = "What you said is saved in Notebook, but Mera Saathi couldn't note it for organizing later, so it won't be organized automatically."

    /// Why a capture couldn't be filed although its transcript is saved; it is organized again later
    /// only if its pending note was kept (`intentKept`).
    private func notFiledMessage(intentKept: Bool) -> String {
        let why = store.lastSaveError ?? "Your organized items couldn't be opened."
        return "\(why) \(intentKept ? Self.queuedMessage : Self.notQueuedMessage)"
    }

    /// Files a capture and, only once that is on disk, drops its recovery entry (and any result sealed
    /// while locked) and schedules its reminders. A failed write files nothing, so the capture is
    /// organized again later if its pending note was kept.
    private func fileNow(
        _ record: CaptureRecord,
        output: OrganizerOutput,
        source: Source,
        intentKept: Bool = true
    ) async -> CaptureFilingResult {
        let committed = reminders.committingCapture {
            store.commitDurably { store.applyCapture(record, output: output, source: source) }
        }
        guard let stored = committed else {
            return .failed(notFiledMessage(intentKept: intentKept))
        }
        try? pending.remove(sourceId: source.id)
        lockedStage.remove(sourceId: source.id)
        if let latest = workspace?.sources.first(where: { $0.id == source.id }), latest.revision != source.revision {
            store.handleSourceCorrected(old: source, new: latest)
        }
        let items = store.items(forCapture: stored.id)
        let organizer = store
        let reminderOutcome = await reminders.scheduleForDurableCapture(
            items,
            canAskPermission: UIApplication.shared.applicationState == .active,
            stillWanted: { id in organizer.item(id).map { $0.kind == .reminder && !$0.isDone } ?? false }
        )
        return stored.status == .organized ? .filed(stored, items: items, reminders: reminderOutcome) : .needsAttention(stored)
    }

    private func sealUntilUnlock(_ result: LockedCaptureResult, entry: PendingQuickCapture, intentKept: Bool) async -> CaptureFilingResult {
        guard let workspace else { return .savedForLater(note: nil) }
        do {
            let sealed = try workspace.vault.sealForUnlock(JSONEncoder().encode(result))
            try lockedStage.write(sealed: sealed, sourceId: result.record.sourceId)
        } catch {
            guard intentKept else { return .failed(Self.notQueuedMessage) }
            // The transcript is sealed and queued, so it is organized again after unlock.
            return .savedForLater(note: "What was organized couldn't be kept (\(error.localizedDescription)); it will be organized again when you unlock.")
        }
        var updated = entry
        updated.hasSealedResult = true
        updated.reminderItemIds = result.items.filter { $0.kind == .reminder && $0.remindAt != nil }.map(\.id)
        // Recorded before scheduling, so reconciling at unlock never removes these notifications.
        try? pending.append(updated)
        let reminderOutcome = await reminders.scheduleForDurableCapture(result.items, canAskPermission: false)
        return .filedWhileLocked(result, reminders: reminderOutcome)
    }

    // MARK: - After unlock

    /// How long a capture waits for its transcript to reach the vault before it stops waiting.
    private static let pendingRetention: TimeInterval = 7 * 24 * 3600

    /// On the card of a capture whose last words never reached Notebook (see `processPending`).
    static let unmergedProblem = "Its last words couldn't be added to Notebook, so it wasn't organized from the earlier ones. Check the transcript, then organize it."
    /// The card of a capture recovered beside a copy an earlier version of the app staged without
    /// saying which is newer.
    static let twoVersionsProblem = "Two versions of it were recovered after an update, and which is newer can't be told, so nothing was filed. Both are in Notebook: check them, then organize it."

    /// Whether a copy staged by an earlier version of the app is kept beside the transcript in Notebook
    /// (`EncryptedVault.legacyStagedCopyId`): which words are the capture's can't be known, so neither is
    /// organized automatically.
    private func hasTwoVersions(_ sourceId: UUID, in workspace: MemoryWorkspaceModel) -> Bool {
        let copyId = EncryptedVault.legacyStagedCopyId(of: sourceId)
        return workspace.sources.contains { $0.id == copyId }
    }

    /// Files captures that couldn't be filed when they were said (spec: Locked capture). A result organized while
    /// locked is filed as it was (same items, so its reminders stay matched); the rest are organized
    /// now, with the date they were said so "tomorrow" keeps its meaning.
    func processPending() async {
        guard store.isLoaded, pendingCount > 0 else { return }
        fullPendingPassRequested = true
        await drainPending()
    }

    private func drainPending() async {
        guard let workspace, store.isLoaded, !isOrganizingPending,
              fullPendingPassRequested || !releasedSealedIds.isEmpty else { return }
        isOrganizingPending = true
        defer { isOrganizingPending = false }
        // A release may arrive while another pending capture is being organized. Hand off only
        // those released IDs; a write failure stays queued rather than spinning on it.
        while store.isLoaded {
            if !releasedSealedIds.isEmpty {
                let ids = releasedSealedIds
                releasedSealedIds.removeAll()
                await filePending(in: workspace, only: ids)
            } else if fullPendingPassRequested {
                fullPendingPassRequested = false
                await filePending(in: workspace)
            } else {
                break
            }
        }
    }

    private func filePending(in workspace: MemoryWorkspaceModel, only requested: Set<UUID>? = nil) async {
        let entries = pending.all()
        let staged = lockedStage.sourceIds()
        var seen = Set<UUID>()
        let ids = (entries.map(\.sourceId) + staged).filter {
            $0 != inFlightSourceId && (requested?.contains($0) ?? true) && seen.insert($0).inserted
        }
        guard !ids.isEmpty else { return }
        if ids.contains(where: { id in !workspace.sources.contains { $0.id == id } || workspace.vault.hasStagedCopy(of: id) }) {
            // Merges transcripts sealed while locked, so each is filed from its latest copy.
            workspace.refreshAll()
        }
        for sourceId in ids {
            guard store.isLoaded else { return }
            if wasForgotten(sourceId) {
                // Forgotten before it was filed (the app may have closed before its entry was removed).
                _ = dropForgotten(sourceId)
                continue
            }
            var sealedRecord: CaptureRecord?
            if staged.contains(sourceId) {
                switch fileSealedResult(sourceId: sourceId, workspace: workspace) {
                case .filed: continue
                case .locked: return
                case .unreadable: break
                case .stale(let record): sealedRecord = record
                }
            }
            let entry = entries.first(where: { $0.sourceId == sourceId })
            guard let createdAt = entry?.createdAt ?? sealedRecord?.createdAt else { continue }
            if store.captures.contains(where: { $0.sourceId == sourceId }) {
                // Already filed; the entry goes once that is on disk.
                if store.flush() {
                    try? pending.remove(sourceId: sourceId)
                    lockedStage.remove(sourceId: sourceId)
                }
                continue
            }
            guard let source = workspace.sources.first(where: { $0.id == sourceId }) else {
                // Not merged yet (or forgotten); give up after a week.
                if Date().timeIntervalSince(createdAt) > Self.pendingRetention {
                    try? pending.remove(sourceId: sourceId)
                }
                continue
            }
            let record: CaptureRecord
            if let entry {
                record = CaptureRecord(
                    sourceId: sourceId,
                    createdAt: entry.createdAt,
                    durationMs: entry.durationMs,
                    localeIdentifier: entry.localeIdentifier,
                    speechEngine: entry.speechEngine,
                    mode: entry.mode,
                    trigger: entry.trigger,
                    organizer: nil,
                    organizerReason: "",
                    organizedAfterUnlock: entry.savedWhileLocked || sealedRecord != nil,
                    recoveredAfterInterruption: entry.interrupted
                )
            } else if let sealedRecord {
                record = CaptureRecord(
                    sourceId: sourceId,
                    createdAt: sealedRecord.createdAt,
                    durationMs: sealedRecord.durationMs,
                    localeIdentifier: sealedRecord.localeIdentifier,
                    speechEngine: sealedRecord.speechEngine,
                    mode: sealedRecord.mode,
                    trigger: sealedRecord.trigger,
                    organizer: nil,
                    organizerReason: "",
                    organizedAfterUnlock: true,
                    recoveredAfterInterruption: sealedRecord.recoveredAfterInterruption
                )
            } else {
                continue
            }
            if workspace.vault.hasStagedCopy(of: sourceId) {
                // Later words couldn't be merged yet (the vault's journal wasn't written, or that copy can't
                // be read), so the copy in Notebook is older: it is never organized from it. After a week
                // its card asks for a look instead, and it stops waiting.
                guard Date().timeIntervalSince(createdAt) > Self.pendingRetention else { continue }
                guard store.commitDurably({ store.recordCaptureProblem(record, problem: Self.unmergedProblem) }) != nil else { return }
                try? pending.remove(sourceId: sourceId)
                lockedStage.remove(sourceId: sourceId)
                continue
            }
            if hasTwoVersions(sourceId, in: workspace) {
                // Its card asks for a look; reminders set while locked go with the pending note.
                guard store.commitDurably({ store.recordCaptureProblem(record, problem: Self.twoVersionsProblem) }) != nil else { return }
                try? pending.remove(sourceId: sourceId)
                lockedStage.remove(sourceId: sourceId)
                continue
            }
            let language = CaptureLanguage(rawValue: record.localeIdentifier) ?? settings.language
            let outcome: OrganizeOutcome
            let organized: Source
            switch await organizeLatest(
                source,
                mode: record.mode,
                preference: settings.organizer,
                language: language,
                now: record.createdAt
            ) {
            case .organized(let o, let s):
                (outcome, organized) = (o, s)
            case .forgotten:
                _ = dropForgotten(sourceId)
                continue
            case .superseded:
                // Still changing: organized again at the next launch or unlock; the others go on.
                continue
            case .changedWhileLocked:
                // Organized again from the changed words at unlock.
                return
            }
            // The iPhone may have locked while the model was running.
            guard store.isLoaded else { return }
            switch outcome {
            case .organized(let output, let reason):
                var r = record
                r.organizerReason = reason
                if case .failed = await fileNow(r, output: output, source: organized) { return }
            case .needsAttention(let problem):
                var r = record
                r.organizerReason = "You chose Apple Intelligence only."
                guard store.commitDurably({ store.recordCaptureProblem(r, problem: problem) }) != nil else { return }
                try? pending.remove(sourceId: sourceId)
                lockedStage.remove(sourceId: sourceId)
            }
        }
    }

    private enum SealedFiling {
        case filed
        case locked
        case unreadable
        /// Organized from words that are no longer the transcript in the vault (a correction made to its
        /// checkpoint was kept when it was merged, or it was corrected since), or that may not be (a
        /// second version was recovered beside it): handled like a capture without a sealed result, with
        /// the sealed record's details. The sealed result goes once that is filed.
        case stale(CaptureRecord)
    }

    private func fileSealedResult(sourceId: UUID, workspace: MemoryWorkspaceModel) -> SealedFiling {
        guard let sealed = lockedStage.sealed(sourceId: sourceId) else { return .unreadable }
        let result: LockedCaptureResult
        do {
            let plain = try workspace.vault.openSealedAfterUnlock(sealed)
            result = try JSONDecoder().decode(LockedCaptureResult.self, from: plain)
        } catch VaultError.locked, VaultError.keyUnavailable {
            return .locked
        } catch {
            // Damaged: organized again from the transcript instead.
            lockedStage.remove(sourceId: sourceId)
            return .unreadable
        }
        if !workspace.sources.contains(where: { $0.id == sourceId }) {
            // Normally merged from the vault's own sealed copy; this is the fallback.
            if (try? workspace.saveQuickCapture(result.source)) == .forgotten {
                _ = dropForgotten(sourceId)
                return .filed
            }
        }
        if let current = workspace.sources.first(where: { $0.id == sourceId }),
           current.segments.map(\.text) != result.source.segments.map(\.text) || hasTwoVersions(sourceId, in: workspace) {
            return .stale(result.record)
        }
        guard store.commitDurably({ store.applyLockedCapture(result) }) != nil else { return .locked }
        lockedStage.remove(sourceId: sourceId)
        try? pending.remove(sourceId: sourceId)
        if let latest = workspace.sources.first(where: { $0.id == sourceId }), latest.revision != result.source.revision {
            // Same words, newer revision: its citations follow the vault's copy.
            store.handleSourceCorrected(old: result.source, new: latest)
        }
        return .filed
    }

    // MARK: - Re-filing from a card

    /// "Organize with rules" or "Try Apple Intelligence again" on a card: replaces what it filed.
    func reorganize(captureId: UUID, with preference: OrganizerPreference) async -> String? {
        guard let record = store.capture(captureId) else { return "That capture is gone." }
        guard let source = workspace?.sources.first(where: { $0.id == record.sourceId }) else {
            return "The transcript isn't available. Unlock your iPhone, or check that it wasn't forgotten."
        }
        let language = CaptureLanguage(rawValue: record.localeIdentifier) ?? settings.language
        let outcome: OrganizeOutcome
        let organized: Source
        switch await organizeLatest(
            source,
            mode: record.mode,
            preference: preference,
            language: language,
            now: record.createdAt
        ) {
        case .organized(let o, let s):
            (outcome, organized) = (o, s)
        case .forgotten:
            return "That transcript was forgotten, so nothing was filed."
        case .superseded:
            return "It changed in Notebook while it was being organized, so its items weren't changed. Try again."
        case .changedWhileLocked:
            return "It changed in Notebook while it was being organized, and your iPhone locked, so its items weren't changed. Try again after unlocking."
        }
        guard store.isLoaded else { return "Your iPhone locked. Try again after unlocking." }
        switch outcome {
        case .organized(let output, let reason):
            // On disk before the card changes or any reminder moves, like a first filing.
            let refiled = store.commitDurably { () -> CaptureRecord? in
                guard let stored = store.replaceCaptureItems(captureId, output: output, source: organized, organizerReason: reason) else {
                    return nil
                }
                if let latest = workspace?.sources.first(where: { $0.id == organized.id }), latest.revision != organized.revision {
                    store.handleSourceCorrected(old: organized, new: latest)
                }
                return stored
            }
            guard refiled != nil else {
                guard store.capture(captureId) != nil else { return "That capture is gone." }
                return "\(store.lastSaveError ?? "Couldn't file what you said.") Nothing on this card changed; try again."
            }
            return nil
        case .needsAttention(let problem):
            return problem
        }
    }

    private static func pendingEntry(for record: CaptureRecord, interrupted: Bool) -> PendingQuickCapture {
        PendingQuickCapture(
            sourceId: record.sourceId,
            createdAt: record.createdAt,
            durationMs: record.durationMs,
            localeIdentifier: record.localeIdentifier,
            speechEngine: record.speechEngine,
            mode: record.mode,
            trigger: record.trigger,
            interrupted: interrupted,
            savedWhileLocked: !ProtectedData.isAvailable
        )
    }
}

extension CaptureRecord {
    /// Counts only, e.g. "2 tasks · 1 reminder" (safe for the Lock Screen).
    static func summary(of items: [OrganizedItem]) -> String {
        let order: [OrganizedItemKind] = [.task, .reminder, .later, .note]
        let parts: [String] = order.compactMap { kind in
            let n = items.filter { $0.kind == kind }.count
            guard n > 0 else { return nil }
            switch kind {
            case .task: return n == 1 ? "1 task" : "\(n) tasks"
            case .reminder: return n == 1 ? "1 reminder" : "\(n) reminders"
            case .later: return n == 1 ? "1 for later" : "\(n) for later"
            case .note: return n == 1 ? "1 note" : "\(n) notes"
            }
        }
        return parts.isEmpty ? "Nothing filed" : parts.joined(separator: " · ")
    }
}

extension CaptureActivityOutcome {
    /// The first filed items for the Live Activity, each with where it went or when it is due.
    static func lines(
        for items: [OrganizedItem],
        listTitle: (OrganizedItem) -> String?
    ) -> (lines: [CaptureActivityAttributes.FiledLine], more: Int) {
        let shown = items.prefix(CaptureActivityAttributes.ContentState.maxLines).map { item in
            CaptureActivityAttributes.FiledLine(
                kind: item.kind.rawValue,
                title: CaptureActivityAttributes.ContentState.excerpt(
                    item.title,
                    limit: CaptureActivityAttributes.ContentState.maxTitleCharacters
                ) ?? item.kind.label,
                detail: detail(for: item, listTitle: listTitle(item))
            )
        }
        return (Array(shown), items.count - shown.count)
    }

    static func detail(for item: OrganizedItem, listTitle: String?) -> String {
        switch item.kind {
        case .task:
            var parts = [listTitle ?? "Inbox"]
            if let due = item.dueDate {
                parts.append(when(due, withTime: item.dueHasTime))
            }
            return parts.joined(separator: " · ")
        case .reminder:
            return item.remindAt.map { when($0, withTime: true) } ?? "Reminder"
        case .later:
            return "Later stack"
        case .note:
            return "Notes"
        }
    }

    static func when(_ date: Date, withTime: Bool, calendar: Calendar = .current) -> String {
        let day: String
        if calendar.isDateInToday(date) {
            day = "Today"
        } else if calendar.isDateInTomorrow(date) {
            day = "Tomorrow"
        } else {
            day = date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        }
        return withTime ? "\(day) \(date.formatted(date: .omitted, time: .shortened))" : day
    }
}

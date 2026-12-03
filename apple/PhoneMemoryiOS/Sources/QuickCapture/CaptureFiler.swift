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
    let runner = CaptureOrganizerRunner()

    /// The capture being spoken or filed right now; pending work for it is left alone.
    private(set) var inFlightSourceId: UUID?
    private var inFlightQueued = false

    /// List names the organizer may match while the iPhone is locked (the real lists can't be read
    /// then). Spoken list names are matched to the real lists when the capture is filed at unlock.
    static let lockedListNames = OrganizerDocument.seeded(now: .distantPast).lists.map(\.title)

    init(
        workspace: MemoryWorkspaceModel?,
        store: OrganizerStore,
        settings: CaptureSettings,
        pending: PendingQuickCaptureQueue,
        lockedStage: LockedCaptureStage,
        reminders: ReminderScheduler
    ) {
        self.workspace = workspace
        self.store = store
        self.settings = settings
        self.pending = pending
        self.lockedStage = lockedStage
        self.reminders = reminders
    }

    /// Item ids whose reminders were scheduled while locked and whose capture isn't filed yet.
    var protectedReminderIds: Set<UUID> {
        Set(pending.all().flatMap(\.reminderItemIds))
    }

    /// Captures waiting to be filed, not counting the one in progress.
    var pendingCount: Int {
        Set(pending.all().map(\.sourceId) + lockedStage.sourceIds()).subtracting([inFlightSourceId].compactMap { $0 }).count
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
    }

    /// Seals what has been heard so far, so the thought survives the app being closed (or iOS ending
    /// it) before it is filed. Works while locked. The next launch after unlock organizes it.
    func checkpoint(source: Source, record: CaptureRecord) {
        guard let workspace else { return }
        do {
            try workspace.checkpointQuickCapture(source)
            if !inFlightQueued {
                try pending.append(Self.pendingEntry(for: record, interrupted: true))
                inFlightQueued = true
            }
        } catch {
            // The final save reports problems; listening goes on.
        }
    }

    // MARK: - Filing

    /// Saves the transcript, then organizes it: filed now when the organizer is open, or sealed for
    /// unlock when the iPhone is locked.
    func save(source: Source, record: CaptureRecord, language: CaptureLanguage) async -> CaptureFilingResult {
        guard let workspace else { return .failed("Phone Memory's vault couldn't be opened, so nothing was saved.") }
        do {
            try workspace.saveQuickCapture(source)
        } catch {
            return .failed("Couldn't save what you said: \(error.localizedDescription)")
        }
        // Until it's filed durably, this content-free note brings it back if the app is closed.
        let entry = Self.pendingEntry(for: record, interrupted: false)
        do {
            try pending.append(entry)
        } catch {
            // Filing below doesn't depend on it; only recovery after a crash would.
        }
        if ProtectedData.isAvailable {
            store.loadIfNeeded()
        }
        let transcript = source.segments.map(\.text).joined(separator: "\n")
        let outcome = await runner.organize(
            transcript: transcript,
            mode: record.mode,
            listNames: store.isLoaded ? store.lists.map(\.title) : Self.lockedListNames,
            preference: settings.organizer,
            language: language,
            now: record.createdAt
        )
        switch outcome {
        case .organized(let output, let reason):
            var r = record
            r.organizerReason = reason
            if store.isLoaded {
                return await fileNow(r, output: output, source: source)
            }
            let result = OrganizerStore.prepareLockedCapture(r, output: output, source: source, now: Date())
            return await sealUntilUnlock(result, entry: entry)
        case .needsAttention(let problem):
            var r = record
            r.organizerReason = "You chose Apple Intelligence only."
            guard store.isLoaded else {
                // Apple Intelligence may be able to run after unlock; it is organized then.
                return .savedForLater(note: problem)
            }
            guard let stored = store.recordCaptureProblem(r, problem: problem) else {
                return .failed("Couldn't save the capture card.")
            }
            store.flush()
            if store.lastSaveError == nil {
                try? pending.remove(sourceId: source.id)
            }
            return .needsAttention(stored)
        }
    }

    private func fileNow(_ record: CaptureRecord, output: OrganizerOutput, source: Source) async -> CaptureFilingResult {
        guard let stored = store.applyCapture(record, output: output, source: source) else {
            return .failed("Couldn't file what you said.")
        }
        store.flush()
        if store.lastSaveError == nil {
            try? pending.remove(sourceId: source.id)
        }
        let items = store.items(forCapture: stored.id)
        let reminderOutcome = await reminders.scheduleNow(
            items,
            canAskPermission: UIApplication.shared.applicationState == .active
        )
        return stored.status == .organized ? .filed(stored, items: items, reminders: reminderOutcome) : .needsAttention(stored)
    }

    private func sealUntilUnlock(_ result: LockedCaptureResult, entry: PendingQuickCapture) async -> CaptureFilingResult {
        guard let workspace else { return .savedForLater(note: nil) }
        do {
            let sealed = try workspace.vault.sealForUnlock(JSONEncoder().encode(result))
            try lockedStage.write(sealed: sealed, sourceId: result.record.sourceId)
        } catch {
            // The transcript is sealed and queued, so it is organized again after unlock.
            return .savedForLater(note: "What was organized couldn't be kept (\(error.localizedDescription)); it will be organized again when you unlock.")
        }
        var updated = entry
        updated.hasSealedResult = true
        updated.reminderItemIds = result.items.filter { $0.kind == .reminder && $0.remindAt != nil }.map(\.id)
        // Recorded before scheduling, so reconciling at unlock never removes these notifications.
        try? pending.append(updated)
        let reminderOutcome = await reminders.scheduleNow(result.items, canAskPermission: false)
        return .filedWhileLocked(result, reminders: reminderOutcome)
    }

    // MARK: - After unlock

    /// Files captures that couldn't be filed when they were said (spec: Locked capture). A result organized while
    /// locked is filed as it was (same items, so its reminders stay matched); the rest are organized
    /// now, with the date they were said so "tomorrow" keeps its meaning.
    func processPending() async {
        guard let workspace, store.isLoaded else { return }
        let entries = pending.all()
        let staged = lockedStage.sourceIds()
        var seen = Set<UUID>()
        let ids = (entries.map(\.sourceId) + staged).filter { seen.insert($0).inserted && $0 != inFlightSourceId }
        guard !ids.isEmpty else { return }
        if ids.contains(where: { id in !workspace.sources.contains { $0.id == id } }) {
            // Merges transcripts sealed while locked.
            workspace.refreshAll()
        }
        for sourceId in ids {
            guard store.isLoaded else { return }
            if staged.contains(sourceId) {
                switch fileSealedResult(sourceId: sourceId, workspace: workspace) {
                case .filed: continue
                case .locked: return
                case .unreadable: break
                }
            }
            guard let entry = entries.first(where: { $0.sourceId == sourceId }) else { continue }
            if store.captures.contains(where: { $0.sourceId == sourceId }) {
                try? pending.remove(sourceId: sourceId)
                continue
            }
            guard let source = workspace.sources.first(where: { $0.id == sourceId }) else {
                // Not merged yet (or forgotten); give up after a week.
                if Date().timeIntervalSince(entry.createdAt) > 7 * 24 * 3600 {
                    try? pending.remove(sourceId: sourceId)
                }
                continue
            }
            let record = CaptureRecord(
                sourceId: sourceId,
                createdAt: entry.createdAt,
                durationMs: entry.durationMs,
                localeIdentifier: entry.localeIdentifier,
                speechEngine: entry.speechEngine,
                mode: entry.mode,
                trigger: entry.trigger,
                organizer: nil,
                organizerReason: "",
                organizedAfterUnlock: entry.savedWhileLocked,
                recoveredAfterInterruption: entry.interrupted
            )
            let language = CaptureLanguage(rawValue: entry.localeIdentifier) ?? settings.language
            let outcome = await runner.organize(
                transcript: source.segments.map(\.text).joined(separator: "\n"),
                mode: record.mode,
                listNames: store.lists.map(\.title),
                preference: settings.organizer,
                language: language,
                now: entry.createdAt
            )
            // The iPhone may have locked while the model was running.
            guard store.isLoaded else { return }
            switch outcome {
            case .organized(let output, let reason):
                var r = record
                r.organizerReason = reason
                _ = await fileNow(r, output: output, source: source)
            case .needsAttention(let problem):
                var r = record
                r.organizerReason = "You chose Apple Intelligence only."
                guard store.recordCaptureProblem(r, problem: problem) != nil else { return }
                store.flush()
                if store.lastSaveError == nil {
                    try? pending.remove(sourceId: sourceId)
                }
            }
        }
    }

    private enum SealedFiling {
        case filed
        case locked
        case unreadable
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
            _ = try? workspace.saveQuickCapture(result.source)
        }
        guard store.applyLockedCapture(result) != nil else { return .locked }
        store.flush()
        guard store.lastSaveError == nil else { return .locked }
        lockedStage.remove(sourceId: sourceId)
        try? pending.remove(sourceId: sourceId)
        return .filed
    }

    // MARK: - Re-filing from a card

    /// "Organize with rules" or "Try Apple Intelligence again" on a card: replaces what it filed.
    func reorganize(captureId: UUID, with preference: OrganizerPreference) async -> String? {
        guard let record = store.capture(captureId) else { return "That capture is gone." }
        guard let source = workspace?.sources.first(where: { $0.id == record.sourceId }) else {
            return "The transcript isn't available. Unlock your iPhone, or check that it wasn't forgotten."
        }
        let transcript = source.segments.map(\.text).joined(separator: "\n")
        let language = CaptureLanguage(rawValue: record.localeIdentifier) ?? settings.language
        let outcome = await runner.organize(
            transcript: transcript,
            mode: record.mode,
            listNames: store.lists.map(\.title),
            preference: preference,
            language: language,
            now: record.createdAt
        )
        guard store.isLoaded else { return "Your iPhone locked. Try again after unlocking." }
        switch outcome {
        case .organized(let output, let reason):
            return store.replaceCaptureItems(captureId, output: output, source: source, organizerReason: reason) == nil
                ? "Couldn't file what you said." : nil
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

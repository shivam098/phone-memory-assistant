import Foundation

/// What a spoken thought becomes after organizing (`docs/product-spec.md`, Speak to organize).
public enum OrganizedItemKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case task = "TASK"
    case note = "NOTE"
    case later = "LATER"
    case reminder = "REMINDER"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .task: return "Task"
        case .note: return "Note"
        case .later: return "Later"
        case .reminder: return "Reminder"
        }
    }

    public var pluralLabel: String {
        switch self {
        case .task: return "Tasks"
        case .note: return "Notes & ideas"
        case .later: return "Later stack"
        case .reminder: return "Reminders"
        }
    }

    public var systemImage: String {
        switch self {
        case .task: return "checkmark.circle"
        case .note: return "lightbulb"
        case .later: return "tray.full"
        case .reminder: return "bell"
        }
    }
}

/// Which on-device organizer produced an item. Always shown next to the egress badge.
public enum OrganizerEngineKind: String, Codable, Sendable, CaseIterable {
    case appleIntelligence = "APPLE_INTELLIGENCE"
    case rules = "RULES"
    case manual = "MANUAL"

    public var label: String {
        switch self {
        case .appleIntelligence: return "Apple Intelligence (on-device)"
        case .rules: return "Rules (on-device)"
        case .manual: return "Added by you"
        }
    }

    public var shortLabel: String {
        switch self {
        case .appleIntelligence: return "Apple Intelligence"
        case .rules: return "Rules"
        case .manual: return "Manual"
        }
    }
}

/// `organize` files each clause by type; `laterStack` sends everything said to the Later stack.
public enum QuickCaptureMode: String, Codable, Sendable, CaseIterable {
    case organize = "ORGANIZE"
    case laterStack = "LATER_STACK"

    public var label: String {
        switch self {
        case .organize: return "Organize"
        case .laterStack: return "Later stack"
        }
    }
}

public struct TaskListInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var emoji: String
    public var colorHex: String
    /// The Inbox is a system list: it can be renamed but not deleted.
    public var isSystem: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        emoji: String,
        colorHex: String,
        isSystem: Bool = false,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.emoji = emoji
        self.colorHex = colorHex
        self.isSystem = isSystem
        self.createdAt = createdAt
    }
}

public struct OrganizedItem: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var kind: OrganizedItemKind
    /// Tasks only; `nil` means the Inbox.
    public var listId: UUID?
    public var parentId: UUID?
    public var title: String
    public var notes: String
    public var isDone: Bool
    public var completedAt: Date?
    public var dueDate: Date?
    public var dueHasTime: Bool
    public var remindAt: Date?
    public var createdAt: Date
    public var updatedAt: Date
    public var captureId: UUID?
    /// Words in the saved transcript that this item came from.
    public var evidence: EvidenceSpan?
    /// The transcript was forgotten; the item stays because you edited or completed it.
    public var evidenceForgotten: Bool
    public var userEdited: Bool
    public var createdBy: OrganizerEngineKind
    /// Why the organizer filed it this way (shown on the capture card).
    public var reason: String?

    public init(
        id: UUID = UUID(),
        kind: OrganizedItemKind,
        listId: UUID? = nil,
        parentId: UUID? = nil,
        title: String,
        notes: String = "",
        isDone: Bool = false,
        completedAt: Date? = nil,
        dueDate: Date? = nil,
        dueHasTime: Bool = false,
        remindAt: Date? = nil,
        createdAt: Date,
        updatedAt: Date? = nil,
        captureId: UUID? = nil,
        evidence: EvidenceSpan? = nil,
        evidenceForgotten: Bool = false,
        userEdited: Bool = false,
        createdBy: OrganizerEngineKind = .manual,
        reason: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.listId = listId
        self.parentId = parentId
        self.title = title
        self.notes = notes
        self.isDone = isDone
        self.completedAt = completedAt
        self.dueDate = dueDate
        self.dueHasTime = dueHasTime
        self.remindAt = remindAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.captureId = captureId
        self.evidence = evidence
        self.evidenceForgotten = evidenceForgotten
        self.userEdited = userEdited
        self.createdBy = createdBy
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, listId, parentId, title, notes, isDone, completedAt, dueDate, dueHasTime, remindAt
        case createdAt, updatedAt, captureId, evidence, evidenceForgotten, userEdited, createdBy, reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(OrganizedItemKind.self, forKey: .kind)
        listId = try c.decodeIfPresent(UUID.self, forKey: .listId)
        parentId = try c.decodeIfPresent(UUID.self, forKey: .parentId)
        title = try c.decode(String.self, forKey: .title)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        isDone = try c.decodeIfPresent(Bool.self, forKey: .isDone) ?? false
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        dueDate = try c.decodeIfPresent(Date.self, forKey: .dueDate)
        dueHasTime = try c.decodeIfPresent(Bool.self, forKey: .dueHasTime) ?? false
        remindAt = try c.decodeIfPresent(Date.self, forKey: .remindAt)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        captureId = try c.decodeIfPresent(UUID.self, forKey: .captureId)
        evidence = try c.decodeIfPresent(EvidenceSpan.self, forKey: .evidence)
        evidenceForgotten = try c.decodeIfPresent(Bool.self, forKey: .evidenceForgotten) ?? false
        userEdited = try c.decodeIfPresent(Bool.self, forKey: .userEdited) ?? false
        createdBy = try c.decodeIfPresent(OrganizerEngineKind.self, forKey: .createdBy) ?? .manual
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }

    /// A reminder with no stated time keeps `remindAt == nil` and asks for one.
    public var needsReminderTime: Bool {
        kind == .reminder && remindAt == nil && !isDone
    }
}

public enum CaptureStatus: String, Codable, Sendable {
    case organized = "ORGANIZED"
    /// The organizer failed or found nothing; the transcript is saved and you choose what happens next.
    case needsAttention = "NEEDS_ATTENTION"
    case undone = "UNDONE"
    case forgotten = "FORGOTTEN"
}

public struct CaptureRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var sourceId: UUID
    public var createdAt: Date
    public var durationMs: Int64
    public var localeIdentifier: String
    /// e.g. "SpeechAnalyzer (on-device) · en-IN".
    public var speechEngine: String
    public var mode: QuickCaptureMode
    /// e.g. "Speak button", "Action button / Control", "Siri or Shortcuts", "Widget".
    public var trigger: String
    public var organizer: OrganizerEngineKind?
    /// Why this organizer ran (e.g. "Apple Intelligence is turned off").
    public var organizerReason: String
    public var egressBadge: String
    public var itemIds: [UUID]
    public var status: CaptureStatus
    public var problem: String?
    public var droppedSuggestions: [String]
    public var reviewed: Bool
    public var organizedAfterUnlock: Bool
    /// Organized the moment it was said, on a locked iPhone; filed into your lists at the next unlock.
    public var organizedWhileLocked: Bool
    /// The app was closed before the capture finished; organized from the last checkpoint, so the
    /// final few seconds may be missing.
    public var recoveredAfterInterruption: Bool

    public init(
        id: UUID = UUID(),
        sourceId: UUID,
        createdAt: Date,
        durationMs: Int64,
        localeIdentifier: String,
        speechEngine: String,
        mode: QuickCaptureMode,
        trigger: String,
        organizer: OrganizerEngineKind?,
        organizerReason: String,
        egressBadge: String = EgressBadges.offline,
        itemIds: [UUID] = [],
        status: CaptureStatus = .organized,
        problem: String? = nil,
        droppedSuggestions: [String] = [],
        reviewed: Bool = false,
        organizedAfterUnlock: Bool = false,
        organizedWhileLocked: Bool = false,
        recoveredAfterInterruption: Bool = false
    ) {
        self.id = id
        self.sourceId = sourceId
        self.createdAt = createdAt
        self.durationMs = durationMs
        self.localeIdentifier = localeIdentifier
        self.speechEngine = speechEngine
        self.mode = mode
        self.trigger = trigger
        self.organizer = organizer
        self.organizerReason = organizerReason
        self.egressBadge = egressBadge
        self.itemIds = itemIds
        self.status = status
        self.problem = problem
        self.droppedSuggestions = droppedSuggestions
        self.reviewed = reviewed
        self.organizedAfterUnlock = organizedAfterUnlock
        self.organizedWhileLocked = organizedWhileLocked
        self.recoveredAfterInterruption = recoveredAfterInterruption
    }

    private enum CodingKeys: String, CodingKey {
        case id, sourceId, createdAt, durationMs, localeIdentifier, speechEngine, mode, trigger, organizer
        case organizerReason, egressBadge, itemIds, status, problem, droppedSuggestions, reviewed, organizedAfterUnlock
        case organizedWhileLocked, recoveredAfterInterruption
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sourceId = try c.decode(UUID.self, forKey: .sourceId)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        durationMs = try c.decodeIfPresent(Int64.self, forKey: .durationMs) ?? 0
        localeIdentifier = try c.decodeIfPresent(String.self, forKey: .localeIdentifier) ?? ""
        speechEngine = try c.decodeIfPresent(String.self, forKey: .speechEngine) ?? ""
        mode = try c.decodeIfPresent(QuickCaptureMode.self, forKey: .mode) ?? .organize
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger) ?? ""
        organizer = try c.decodeIfPresent(OrganizerEngineKind.self, forKey: .organizer)
        organizerReason = try c.decodeIfPresent(String.self, forKey: .organizerReason) ?? ""
        egressBadge = try c.decodeIfPresent(String.self, forKey: .egressBadge) ?? EgressBadges.offline
        itemIds = try c.decodeIfPresent([UUID].self, forKey: .itemIds) ?? []
        status = try c.decodeIfPresent(CaptureStatus.self, forKey: .status) ?? .organized
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
        droppedSuggestions = try c.decodeIfPresent([String].self, forKey: .droppedSuggestions) ?? []
        reviewed = try c.decodeIfPresent(Bool.self, forKey: .reviewed) ?? false
        organizedAfterUnlock = try c.decodeIfPresent(Bool.self, forKey: .organizedAfterUnlock) ?? false
        organizedWhileLocked = try c.decodeIfPresent(Bool.self, forKey: .organizedWhileLocked) ?? false
        recoveredAfterInterruption = try c.decodeIfPresent(Bool.self, forKey: .recoveredAfterInterruption) ?? false
    }
}

public struct OrganizerDocument: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var lists: [TaskListInfo]
    public var items: [OrganizedItem]
    public var captures: [CaptureRecord]

    public init(
        schemaVersion: Int = OrganizerDocument.currentSchemaVersion,
        lists: [TaskListInfo] = [],
        items: [OrganizedItem] = [],
        captures: [CaptureRecord] = []
    ) {
        self.schemaVersion = schemaVersion
        self.lists = lists
        self.items = items
        self.captures = captures
    }

    public static let empty = OrganizerDocument()

    /// Default lists for a brand-new install. No sample tasks.
    public static func seeded(now: Date) -> OrganizerDocument {
        OrganizerDocument(lists: [
            TaskListInfo(title: "Inbox", emoji: "📥", colorHex: "#7C6FF0", isSystem: true, createdAt: now),
            TaskListInfo(title: "Personal", emoji: "🏡", colorHex: "#34C759", createdAt: now.addingTimeInterval(0.001)),
            TaskListInfo(title: "Work", emoji: "💼", colorHex: "#0A84FF", createdAt: now.addingTimeInterval(0.002)),
            TaskListInfo(title: "Groceries", emoji: "🛒", colorHex: "#FF9F0A", createdAt: now.addingTimeInterval(0.003))
        ])
    }

    public var inboxListId: UUID? {
        lists.first(where: { $0.isSystem })?.id
    }
}

/// One proposed item from an organizer, before it is stored.
public struct OrganizerCandidate: Equatable, Sendable {
    public var kind: OrganizedItemKind
    public var title: String
    public var notes: String
    /// A list the speaker named ("add it to my travel list"); matched or created when stored.
    public var listName: String?
    public var dueDate: Date?
    public var dueHasTime: Bool
    public var remindAt: Date?
    /// Unicode-scalar range in the transcript segment that supports this item.
    public var evidenceRange: Range<Int>
    public var reason: String

    public init(
        kind: OrganizedItemKind,
        title: String,
        notes: String = "",
        listName: String? = nil,
        dueDate: Date? = nil,
        dueHasTime: Bool = false,
        remindAt: Date? = nil,
        evidenceRange: Range<Int>,
        reason: String
    ) {
        self.kind = kind
        self.title = title
        self.notes = notes
        self.listName = listName
        self.dueDate = dueDate
        self.dueHasTime = dueHasTime
        self.remindAt = remindAt
        self.evidenceRange = evidenceRange
        self.reason = reason
    }
}

/// The result of one organizer run over one transcript.
public struct OrganizerOutput: Equatable, Sendable {
    public var engine: OrganizerEngineKind
    public var candidates: [OrganizerCandidate]
    /// Suggestions that could not be tied to the spoken words and were not filed.
    public var dropped: [String]

    public init(engine: OrganizerEngineKind, candidates: [OrganizerCandidate], dropped: [String] = []) {
        self.engine = engine
        self.candidates = candidates
        self.dropped = dropped
    }
}

/// Content-free bookkeeping for a capture that isn't in the organizer yet: one still being spoken
/// (its transcript is checkpointed), one sealed while the iPhone was locked, or one the organizer
/// store couldn't take. It is filed after unlock (spec: Locked capture).
public struct PendingQuickCapture: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID { sourceId }
    public var sourceId: UUID
    public var createdAt: Date
    public var durationMs: Int64
    public var localeIdentifier: String
    public var speechEngine: String
    public var mode: QuickCaptureMode
    public var trigger: String
    /// Already organized while locked: a `LockedCaptureResult` sealed to the vault waits in `LockedCaptureStage`.
    public var hasSealedResult: Bool
    /// Reminder notifications scheduled while locked (ids only), kept until the items are filed.
    public var reminderItemIds: [UUID]
    /// Written by a checkpoint while still listening: if it is still here later, the capture never finished.
    public var interrupted: Bool
    /// Written while protected data was unavailable (the iPhone was locked).
    public var savedWhileLocked: Bool

    public init(
        sourceId: UUID,
        createdAt: Date,
        durationMs: Int64,
        localeIdentifier: String,
        speechEngine: String,
        mode: QuickCaptureMode,
        trigger: String,
        hasSealedResult: Bool = false,
        reminderItemIds: [UUID] = [],
        interrupted: Bool = false,
        savedWhileLocked: Bool = false
    ) {
        self.sourceId = sourceId
        self.createdAt = createdAt
        self.durationMs = durationMs
        self.localeIdentifier = localeIdentifier
        self.speechEngine = speechEngine
        self.mode = mode
        self.trigger = trigger
        self.hasSealedResult = hasSealedResult
        self.reminderItemIds = reminderItemIds
        self.interrupted = interrupted
        self.savedWhileLocked = savedWhileLocked
    }

    private enum CodingKeys: String, CodingKey {
        case sourceId, createdAt, durationMs, localeIdentifier, speechEngine, mode, trigger, hasSealedResult, reminderItemIds
        case interrupted, savedWhileLocked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceId = try c.decode(UUID.self, forKey: .sourceId)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        durationMs = try c.decodeIfPresent(Int64.self, forKey: .durationMs) ?? 0
        localeIdentifier = try c.decodeIfPresent(String.self, forKey: .localeIdentifier) ?? ""
        speechEngine = try c.decodeIfPresent(String.self, forKey: .speechEngine) ?? ""
        mode = try c.decodeIfPresent(QuickCaptureMode.self, forKey: .mode) ?? .organize
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger) ?? ""
        hasSealedResult = try c.decodeIfPresent(Bool.self, forKey: .hasSealedResult) ?? false
        reminderItemIds = try c.decodeIfPresent([UUID].self, forKey: .reminderItemIds) ?? []
        interrupted = try c.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
        savedWhileLocked = try c.decodeIfPresent(Bool.self, forKey: .savedWhileLocked) ?? false
    }
}

/// A capture organized in memory while the iPhone was locked (spec: Locked capture). It is sealed to the vault's
/// public key straight away and filed, with the same item ids, at the next unlock.
public struct LockedCaptureResult: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var record: CaptureRecord
    /// The items exactly as shown on the Lock Screen. Tasks have no list yet (see `listNames`).
    public var items: [OrganizedItem]
    /// The list each task was said to go to, keyed by item id; matched or created when filed.
    /// Tasks without an entry go to the Inbox.
    public var listNames: [UUID: String]
    /// The transcript, so filing never depends on the vault having merged its own sealed copy.
    public var source: Source

    public init(record: CaptureRecord, items: [OrganizedItem], listNames: [UUID: String], source: Source) {
        version = Self.currentVersion
        self.record = record
        self.items = items
        self.listNames = listNames
        self.source = source
    }
}

extension Source {
    /// The transcript of one spoken thought: a single on-device ASR segment. Its audio, when the user's
    /// Keep audio choice keeps it, is attached with `withCaptureAudio`.
    public static func quickCapture(
        id: UUID = UUID(),
        createdAt: Date,
        text: String,
        producer: String,
        durationMs: Int64
    ) -> Source {
        Source(
            id: id,
            createdAt: Int64(createdAt.timeIntervalSince1970 * 1000),
            origin: .quickCapture,
            revision: 1,
            segments: [Segment(order: 0, text: text, provenance: .localAsr, producer: producer, startMs: 0, endMs: durationMs)]
        )
    }

    /// This spoken thought with the description of its playback copy: one compressed chunk of `bytes`
    /// from its start, `durationMs` long, expiring as `retention` says. The bytes themselves go to the
    /// vault with the copy (`MemoryWorkspaceModel.saveQuickCapture(_:playback:)`).
    public func withCaptureAudio(bytes: Int, durationMs: Int64, retention: QuickCaptureAudioRetention) -> Source {
        guard retention.keepsAudio, bytes > 0 else {
            var copy = self
            copy.retainedAudio = []
            return copy
        }
        let length = max(durationMs, 1)
        let capturedAtMs = createdAt + length
        var copy = self
        copy.retainedAudio = [RetainedAudioChunk(
            sequence: 1,
            startMs: 0,
            endMs: length,
            samples: Int(length * Int64(kSampleRate) / 1000),
            codec: "audio/aac",
            bitrateBps: 28_000,
            capturedAtMs: capturedAtMs,
            retention: .quickCaptureKept,
            expiresAtMs: retention.expiresAtMs(capturedAtMs: capturedAtMs),
            bytes: Int64(bytes)
        )]
        return copy
    }

    /// The words a spoken capture is organized from. A capture is one recognized segment; when the
    /// finished hearing couldn't take the user's correction of an earlier copy, the vault keeps it as
    /// a separate segment after the corrected one (`EncryptedVault.keepingCorrections`). That later
    /// hearing is another version of the same thought, kept for review: it is never organized, so a
    /// capture never files two versions of one request. Correcting it in Notebook makes it the user's
    /// words too. Other sources are organized whole.
    public var authoritativeSegments: [Segment] {
        guard origin == .quickCapture,
              let lastCorrected = segments.lastIndex(where: { $0.provenance == .userCorrected }) else { return segments }
        return Array(segments[...lastCorrected])
    }

    /// `authoritativeSegments` as the organizer reads them.
    public var authoritativeText: String {
        authoritativeSegments.map(\.text).joined(separator: "\n")
    }

    /// A later hearing kept beside the user's correction for review (see `authoritativeSegments`).
    public var unmatchedHearing: [Segment] {
        Array(segments.dropFirst(authoritativeSegments.count))
    }
}

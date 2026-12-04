import Foundation
import Combine

/// Encrypted store for lists, organized items and capture records (`docs/product-spec.md`, Organized store).
///
/// Ported from AI Note Taker's task store, with its data-loss flaws fixed:
/// - a file that can't be read is never reseeded or overwritten; saving stays blocked until you choose
///   Retry or "Keep a copy and start fresh";
/// - lists can be renamed and deleted (items move to the Inbox or are deleted with the list);
/// - completing a task completes its subtasks;
/// - edits are saved after a short pause (and on `flush()`), not on every keystroke.
@MainActor
public final class OrganizerStore: ObservableObject {
    public enum LoadState: Equatable, Sendable {
        case notLoaded
        case loaded
        /// Protected data is unavailable (iPhone locked). Nothing is read or written.
        case locked
        /// The file exists but can't be opened. It is left untouched and saving is blocked.
        case unreadable(String)
    }

    public struct Counts: Codable, Equatable, Sendable {
        public var laterOpen = 0
        public var tasksOpen = 0
        public var dueToday = 0
        public var remindersUpcoming = 0
        public var justCaptured = 0

        public init() {}
    }

    public static let fileName = "organizer.enc"
    public static let keyAccount = "organizer.master.key"
    static let aad = Data("organizer-v1".utf8)
    public static let undoLimit = 20
    public static let captureHistoryLimit = 300
    static let listPalette = ["#7C6FF0", "#34C759", "#0A84FF", "#FF9F0A", "#FF375F", "#64D2FF", "#BF5AF2", "#FFD60A"]

    @Published public private(set) var document = OrganizerDocument.empty
    @Published public private(set) var state: LoadState = .notLoaded
    @Published public private(set) var canUndo = false
    @Published public private(set) var lastSaveError: String?

    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    /// Called after every change while loaded (reminder reconciliation, widget snapshot). A change made
    /// through `commitDurably` is reported only once it is on disk, and not at all if it is taken back.
    public var onChange: ((OrganizerDocument) -> Void)?

    private let keyStore: KeyMaterialStore
    private let saveDelay: TimeInterval
    private let clock: @Sendable () -> Date
    private var keyData: Data?
    private var saveTask: Task<Void, Never>?
    private var undoStack: [OrganizerDocument] = []
    private var isCommitting = false
    private var changedWhileCommitting = false
    public private(set) var hasUnsavedChanges = false

    public init(
        directory: URL,
        keyStore: KeyMaterialStore,
        saveDelay: TimeInterval = 0.6,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.keyStore = keyStore
        self.saveDelay = saveDelay
        self.clock = clock
    }

    public var isLoaded: Bool { state == .loaded }

    // MARK: - Loading

    /// Opens the file, or seeds default lists when there is no file yet. Never writes over an existing file.
    public func load() {
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedChanges = false
        clearUndo()
        do {
            try ProtectedFileSystem.prepareDirectory(directory)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                keyData = try existingOrNewKey()
                document = OrganizerDocument.seeded(now: clock())
                state = .loaded
                hasUnsavedChanges = true
                flush()
                notify()
                return
            }
            guard let key = try keyStore.loadKey(account: Self.keyAccount, tier: .vaultUnlockedOnly) else {
                becomeUnreadable("The key for your organized items is missing on this iPhone, so the file can’t be opened.")
                return
            }
            let raw: Data
            do {
                raw = try Data(contentsOf: fileURL)
            } catch {
                if Self.isProtectedDataError(error) {
                    becomeLocked()
                } else {
                    becomeUnreadable("The organized items file couldn’t be read (\(error.localizedDescription)).")
                }
                return
            }
            guard let plain = try? AesGcmBox.open(raw, keyData: key, aad: Self.aad) else {
                becomeUnreadable("The organized items file failed its integrity check.")
                return
            }
            guard let decoded = try? JSONDecoder().decode(OrganizerDocument.self, from: plain) else {
                becomeUnreadable("The organized items file is damaged or in a format this version can’t read.")
                return
            }
            guard decoded.schemaVersion <= OrganizerDocument.currentSchemaVersion else {
                becomeUnreadable("The organized items file was written by a newer version of Phone Memory.")
                return
            }
            keyData = key
            document = Self.repaired(decoded, now: clock())
            state = .loaded
            notify()
        } catch VaultError.locked {
            becomeLocked()
        } catch {
            becomeUnreadable("The organized items couldn’t be opened (\(error.localizedDescription)).")
        }
    }

    /// Loads again if the store isn't open (after unlock, or Retry).
    public func loadIfNeeded() {
        if state != .loaded { load() }
    }

    /// Saves pending edits, then drops decrypted content from memory (iPhone is about to lock).
    public func lock() {
        flush()
        saveTask?.cancel()
        saveTask = nil
        keyData = nil
        document = .empty
        clearUndo()
        state = .locked
    }

    /// Moves the unreadable file aside (never deletes it) and starts with fresh default lists.
    @discardableResult
    public func keepCopyAndStartFresh() -> URL? {
        guard case .unreadable = state else { return nil }
        let fm = FileManager.default
        var moved: URL?
        if fm.fileExists(atPath: fileURL.path) {
            let stamp = Self.stampFormatter.string(from: clock())
            var target = directory.appendingPathComponent("organizer-unreadable-\(stamp).enc")
            var n = 1
            while fm.fileExists(atPath: target.path) {
                n += 1
                target = directory.appendingPathComponent("organizer-unreadable-\(stamp)-\(n).enc")
            }
            do {
                try fm.moveItem(at: fileURL, to: target)
                moved = target
            } catch {
                lastSaveError = "Couldn’t move the unreadable file aside: \(error.localizedDescription)"
                return nil
            }
        }
        load()
        return moved
    }

    private func existingOrNewKey() throws -> Data {
        if let key = try keyStore.loadKey(account: Self.keyAccount, tier: .vaultUnlockedOnly) {
            return key
        }
        let created = AesGcmBox.generateKeyData()
        try keyStore.saveKey(created, account: Self.keyAccount, tier: .vaultUnlockedOnly)
        return created
    }

    private func becomeLocked() {
        keyData = nil
        document = .empty
        state = .locked
    }

    private func becomeUnreadable(_ reason: String) {
        keyData = nil
        document = .empty
        state = .unreadable(reason)
    }

    static func isProtectedDataError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(EPERM) {
            return true
        }
        return false
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    /// Fixes references a damaged-but-decodable file might contain, without dropping user content.
    static func repaired(_ doc: OrganizerDocument, now: Date) -> OrganizerDocument {
        var d = doc
        if d.inboxListId == nil {
            d.lists.insert(TaskListInfo(title: "Inbox", emoji: "📥", colorHex: "#7C6FF0", isSystem: true, createdAt: now), at: 0)
        }
        let listIds = Set(d.lists.map(\.id))
        let itemIds = Set(d.items.map(\.id))
        let inbox = d.inboxListId
        for i in d.items.indices {
            if d.items[i].kind == .task, d.items[i].listId.map({ !listIds.contains($0) }) ?? true {
                d.items[i].listId = inbox
            }
            // Only tasks are subtasks; an earlier build left a refiled subtask under its parent, hidden.
            if let p = d.items[i].parentId, !itemIds.contains(p) || p == d.items[i].id || d.items[i].kind != .task {
                d.items[i].parentId = nil
            }
        }
        return d
    }

    // MARK: - Saving

    /// Writes pending changes now (called when the app goes to the background). Returns whether
    /// everything in memory is on disk.
    @discardableResult
    public func flush() -> Bool {
        saveTask?.cancel()
        saveTask = nil
        guard hasUnsavedChanges else { return true }
        guard state == .loaded, let key = keyData else { return false }
        do {
            let data = try JSONEncoder().encode(document)
            let sealed = try AesGcmBox.seal(data, keyData: key, aad: Self.aad)
            try ProtectedFileSystem.writeProtected(sealed, to: fileURL, protection: .classAComplete)
            hasUnsavedChanges = false
            lastSaveError = nil
            return true
        } catch {
            lastSaveError = "Couldn’t save your organized items: \(error.localizedDescription)"
            return false
        }
    }

    /// Applies a change and writes it to disk at once. If the change can't be made or written, it is
    /// taken back (earlier unsaved edits stay) and nil is returned, so a capture is never reported as
    /// filed while it exists only in memory. `onChange` hears about the change only after it is written.
    public func commitDurably<T>(_ change: () -> T?) -> T? {
        guard state == .loaded, !isCommitting else { return nil }
        let before = (document: document, undoStack: undoStack, canUndo: canUndo, unsaved: hasUnsavedChanges)
        isCommitting = true
        let result = change()
        isCommitting = false
        let changed = changedWhileCommitting
        changedWhileCommitting = false
        guard let result else {
            if changed { notify() }
            return nil
        }
        if flush() {
            if changed { notify() }
            return result
        }
        guard state == .loaded else { return nil }
        document = before.document
        undoStack = before.undoStack
        canUndo = before.canUndo
        hasUnsavedChanges = false
        if before.unsaved { scheduleSave() }
        return nil
    }

    private func scheduleSave() {
        hasUnsavedChanges = true
        saveTask?.cancel()
        guard saveDelay > 0 else {
            flush()
            return
        }
        let nanos = UInt64(saveDelay * 1_000_000_000)
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func notify() {
        guard state == .loaded else { return }
        guard !isCommitting else {
            changedWhileCommitting = true
            return
        }
        onChange?(document)
    }

    /// Applies one change. Returns `false` (and changes nothing) unless the store is open.
    @discardableResult
    private func mutate(undoable: Bool = true, _ body: (inout OrganizerDocument) -> Bool) -> Bool {
        guard state == .loaded else { return false }
        var next = document
        guard body(&next), next != document else { return false }
        if undoable {
            undoStack.append(document)
            if undoStack.count > Self.undoLimit {
                undoStack.removeFirst(undoStack.count - Self.undoLimit)
            }
            canUndo = true
        }
        document = next
        scheduleSave()
        notify()
        return true
    }

    public func undo() {
        guard state == .loaded, let previous = undoStack.popLast() else { return }
        document = previous
        canUndo = !undoStack.isEmpty
        scheduleSave()
        notify()
    }

    private func clearUndo() {
        undoStack.removeAll()
        canUndo = false
    }

    // MARK: - Queries

    public var lists: [TaskListInfo] { document.lists }
    public var inboxListId: UUID? { document.inboxListId }

    public func list(_ id: UUID?) -> TaskListInfo? {
        guard let id else { return nil }
        return document.lists.first { $0.id == id }
    }

    public func item(_ id: UUID) -> OrganizedItem? {
        document.items.first { $0.id == id }
    }

    public func children(of id: UUID) -> [OrganizedItem] {
        document.items.filter { $0.parentId == id }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Top-level items of a kind: open first (by due date, then newest), then done.
    public func items(kind: OrganizedItemKind, includeDone: Bool = true) -> [OrganizedItem] {
        Self.sorted(document.items.filter { $0.kind == kind && $0.parentId == nil && (includeDone || !$0.isDone) })
    }

    public func tasks(inList listId: UUID, includeDone: Bool = true) -> [OrganizedItem] {
        let isInbox = listId == document.inboxListId
        return Self.sorted(document.items.filter {
            $0.kind == .task && $0.parentId == nil && ($0.listId == listId || (isInbox && $0.listId == nil))
                && (includeDone || !$0.isDone)
        })
    }

    public func openTaskCount(inList listId: UUID) -> Int {
        tasks(inList: listId, includeDone: false).count
    }

    static func sorted(_ items: [OrganizedItem]) -> [OrganizedItem] {
        items.sorted { a, b in
            if a.isDone != b.isDone { return !a.isDone }
            switch (a.dueDate, b.dueDate) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.createdAt > b.createdAt
            }
        }
    }

    public var captures: [CaptureRecord] { document.captures }

    public func capture(_ id: UUID) -> CaptureRecord? {
        document.captures.first { $0.id == id }
    }

    /// Items still present for a capture, in the order they were filed.
    public func items(forCapture id: UUID) -> [OrganizedItem] {
        guard let record = capture(id) else { return [] }
        return record.itemIds.compactMap { item($0) }
    }

    /// Captures shown in the "Just captured" inbox.
    public var justCaptured: [CaptureRecord] {
        document.captures.filter { !$0.reviewed && $0.status != .forgotten }
    }

    public func counts(now: Date = Date(), calendar: Calendar = .current) -> Counts {
        var c = Counts()
        for item in document.items where !item.isDone && item.parentId == nil {
            switch item.kind {
            case .later: c.laterOpen += 1
            case .task:
                c.tasksOpen += 1
                if let due = item.dueDate, calendar.isDate(due, inSameDayAs: now) || due < now { c.dueToday += 1 }
            case .reminder:
                if let at = item.remindAt, at > now { c.remindersUpcoming += 1 }
            case .note: break
            }
        }
        c.justCaptured = justCaptured.count
        return c
    }

    // MARK: - Lists

    @discardableResult
    public func addList(title: String, emoji: String = "📝", colorHex: String? = nil) -> UUID? {
        let name = Self.cleanName(title)
        guard !name.isEmpty else { return nil }
        let list = TaskListInfo(
            title: name,
            emoji: emoji.isEmpty ? "📝" : emoji,
            colorHex: colorHex ?? Self.listPalette[document.lists.count % Self.listPalette.count],
            createdAt: clock()
        )
        return mutate { doc in
            doc.lists.append(list)
            return true
        } ? list.id : nil
    }

    @discardableResult
    public func renameList(id: UUID, title: String, emoji: String? = nil) -> Bool {
        let name = Self.cleanName(title)
        guard !name.isEmpty else { return false }
        return mutate { doc in
            guard let i = doc.lists.firstIndex(where: { $0.id == id }) else { return false }
            doc.lists[i].title = name
            if let emoji, !emoji.isEmpty { doc.lists[i].emoji = emoji }
            return true
        }
    }

    /// Deletes a list. Its tasks move to the Inbox (`keepItems`) or are deleted with their subtasks.
    /// The Inbox can't be deleted.
    @discardableResult
    public func deleteList(id: UUID, keepItems: Bool) -> Bool {
        mutate { doc in
            guard let list = doc.lists.first(where: { $0.id == id }), !list.isSystem else { return false }
            let inbox = doc.inboxListId
            if keepItems {
                for i in doc.items.indices where doc.items[i].listId == id {
                    doc.items[i].listId = inbox
                }
            } else {
                let roots = doc.items.filter { $0.listId == id }.map(\.id)
                let doomed = Self.withDescendants(roots, in: doc)
                doc.items.removeAll { doomed.contains($0.id) }
            }
            doc.lists.removeAll { $0.id == id }
            return true
        }
    }

    nonisolated static func cleanName(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(t.prefix(60))
    }

    // MARK: - Items

    @discardableResult
    public func addItem(
        kind: OrganizedItemKind,
        title: String,
        listId: UUID? = nil,
        parentId: UUID? = nil,
        notes: String = "",
        dueDate: Date? = nil,
        dueHasTime: Bool = false
    ) -> UUID? {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let now = clock()
        var newId: UUID?
        let ok = mutate { doc in
            var effectiveKind = kind
            var list: UUID?
            if let parentId {
                guard let parent = doc.items.first(where: { $0.id == parentId }) else { return false }
                effectiveKind = .task
                list = parent.listId
            } else if kind == .task {
                list = listId.flatMap { id in doc.lists.contains(where: { $0.id == id }) ? id : nil } ?? doc.inboxListId
            }
            let item = OrganizedItem(
                kind: effectiveKind,
                listId: list,
                parentId: parentId,
                title: name,
                notes: notes,
                dueDate: effectiveKind == .note ? nil : dueDate,
                dueHasTime: effectiveKind == .note ? false : dueHasTime,
                remindAt: effectiveKind == .reminder && dueHasTime ? dueDate : nil,
                createdAt: now,
                userEdited: true,
                createdBy: .manual
            )
            doc.items.append(item)
            newId = item.id
            return true
        }
        return ok ? newId : nil
    }

    @discardableResult
    public func addSubtask(to parentId: UUID, title: String) -> UUID? {
        addItem(kind: .task, title: title, parentId: parentId)
    }

    /// Edits an item (title, notes, …). Empty titles are rejected. Marks the item as edited by you.
    @discardableResult
    public func updateItem(_ id: UUID, _ body: (inout OrganizedItem) -> Void) -> Bool {
        let now = clock()
        return mutate { doc in
            guard let i = doc.items.firstIndex(where: { $0.id == id }) else { return false }
            var item = doc.items[i]
            body(&item)
            item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !item.title.isEmpty, item != doc.items[i] else { return false }
            item.id = id
            item.userEdited = true
            item.updatedAt = now
            doc.items[i] = item
            return true
        }
    }

    /// Completing an item completes all of its subtasks; reopening one reopens its parents.
    @discardableResult
    public func setDone(_ id: UUID, _ done: Bool) -> Bool {
        let now = clock()
        return mutate { doc in
            guard let index = doc.items.firstIndex(where: { $0.id == id }) else { return false }
            if done {
                for target in Self.withDescendants([id], in: doc) {
                    guard let i = doc.items.firstIndex(where: { $0.id == target }), !doc.items[i].isDone else { continue }
                    doc.items[i].isDone = true
                    doc.items[i].completedAt = now
                    doc.items[i].updatedAt = now
                }
            } else {
                var cursor: UUID? = doc.items[index].id
                var guardCount = 0
                while let current = cursor, let i = doc.items.firstIndex(where: { $0.id == current }), guardCount < 64 {
                    if doc.items[i].isDone {
                        doc.items[i].isDone = false
                        doc.items[i].completedAt = nil
                        doc.items[i].updatedAt = now
                    }
                    cursor = doc.items[i].parentId
                    guardCount += 1
                }
            }
            return true
        }
    }

    @discardableResult
    public func toggleDone(_ id: UUID) -> Bool {
        guard let item = item(id) else { return false }
        return setDone(id, !item.isDone)
    }

    /// Deletes an item and its subtasks.
    @discardableResult
    public func deleteItem(_ id: UUID) -> Bool {
        mutate { doc in
            let doomed = Self.withDescendants([id], in: doc)
            guard !doomed.isEmpty, doc.items.contains(where: { $0.id == id }) else { return false }
            doc.items.removeAll { doomed.contains($0.id) }
            return true
        }
    }

    /// Changes what an item is (and, for tasks, its list). Subtasks follow their parent's list; only
    /// tasks have subtasks, so when a task becomes something else its subtasks become tasks of their own,
    /// and a subtask that becomes something else leaves its parent.
    @discardableResult
    public func refile(_ id: UUID, to kind: OrganizedItemKind, listId: UUID? = nil) -> Bool {
        let now = clock()
        return mutate { doc in
            guard let i = doc.items.firstIndex(where: { $0.id == id }) else { return false }
            var item = doc.items[i]
            let previousList = item.listId.flatMap { l in doc.lists.contains(where: { $0.id == l }) ? l : nil }
            item.kind = kind
            switch kind {
            case .task:
                let requested = listId.flatMap { l in doc.lists.contains(where: { $0.id == l }) ? l : nil }
                item.listId = requested ?? previousList ?? doc.inboxListId
                item.remindAt = nil
            case .reminder:
                item.listId = nil
                item.remindAt = item.dueHasTime ? item.dueDate : nil
            case .later:
                item.listId = nil
                item.remindAt = nil
            case .note:
                item.listId = nil
                item.dueDate = nil
                item.dueHasTime = false
                item.remindAt = nil
            }
            if kind != .task { item.parentId = nil }
            item.userEdited = true
            item.updatedAt = now
            doc.items[i] = item
            if kind == .task {
                let newList = item.listId
                for child in Self.withDescendants([id], in: doc) where child != id {
                    if let c = doc.items.firstIndex(where: { $0.id == child }) { doc.items[c].listId = newList }
                }
            } else {
                let home = previousList ?? doc.inboxListId
                let promoted = doc.items.indices.filter { doc.items[$0].parentId == id }.map { doc.items[$0].id }
                let moved = Self.withDescendants(promoted, in: doc)
                for c in doc.items.indices where moved.contains(doc.items[c].id) {
                    if promoted.contains(doc.items[c].id) {
                        doc.items[c].parentId = nil
                        doc.items[c].updatedAt = now
                    }
                    if doc.items[c].kind == .task { doc.items[c].listId = home }
                }
            }
            return true
        }
    }

    /// Sets or clears the due date. For reminders a time also sets when the notification fires.
    @discardableResult
    public func setDue(_ id: UUID, date: Date?, hasTime: Bool) -> Bool {
        updateItem(id) { item in
            item.dueDate = date
            item.dueHasTime = date == nil ? false : hasTime
            if item.kind == .reminder {
                item.remindAt = (date != nil && hasTime) ? date : nil
            }
        }
    }

    static func withDescendants(_ roots: [UUID], in doc: OrganizerDocument) -> Set<UUID> {
        var result = Set<UUID>()
        var queue = roots
        var childrenByParent: [UUID: [UUID]] = [:]
        for item in doc.items {
            if let p = item.parentId { childrenByParent[p, default: []].append(item.id) }
        }
        while let next = queue.popLast() {
            guard result.insert(next).inserted else { continue }
            queue.append(contentsOf: childrenByParent[next] ?? [])
        }
        return result
    }

    // MARK: - Captures

    /// Files an organizer's output for a capture whose transcript is `source`.
    @discardableResult
    public func applyCapture(_ record: CaptureRecord, output: OrganizerOutput, source: Source) -> CaptureRecord? {
        var stored: CaptureRecord?
        let ok = mutate { doc in
            var r = record
            r.organizer = output.engine
            r.itemIds = Self.makeItems(output, captureId: r.id, source: source, now: clock(), into: &doc)
            r.droppedSuggestions = output.dropped
            if r.itemIds.isEmpty {
                r.status = .needsAttention
                r.problem = r.problem ?? "Nothing to file was found in what you said. The transcript is saved."
            } else {
                r.status = .organized
                r.problem = nil
            }
            doc.captures.removeAll { $0.id == r.id }
            doc.captures.insert(r, at: 0)
            Self.trimHistory(&doc)
            stored = r
            return true
        }
        return ok ? stored : nil
    }

    /// Keeps a capture whose organizing failed: the transcript is saved and the card offers next steps.
    @discardableResult
    public func recordCaptureProblem(_ record: CaptureRecord, problem: String) -> CaptureRecord? {
        var r = record
        r.status = .needsAttention
        r.problem = problem
        r.itemIds = []
        let stored = r
        return mutate { doc in
            doc.captures.removeAll { $0.id == stored.id }
            doc.captures.insert(stored, at: 0)
            Self.trimHistory(&doc)
            return true
        } ? stored : nil
    }

    /// Removes everything a capture filed (the transcript stays in your Notebook).
    @discardableResult
    public func undoCapture(_ id: UUID) -> Bool {
        mutate { doc in
            guard let ci = doc.captures.firstIndex(where: { $0.id == id }) else { return false }
            let doomed = Self.withDescendants(doc.captures[ci].itemIds, in: doc)
            doc.items.removeAll { doomed.contains($0.id) }
            doc.captures[ci].status = .undone
            doc.captures[ci].itemIds = []
            return true
        }
    }

    /// Re-organizes a capture ("Organize with rules", "Try again"), replacing what it filed before.
    @discardableResult
    public func replaceCaptureItems(_ id: UUID, output: OrganizerOutput, source: Source, organizerReason: String) -> CaptureRecord? {
        var stored: CaptureRecord?
        let ok = mutate { doc in
            guard let ci = doc.captures.firstIndex(where: { $0.id == id }) else { return false }
            let doomed = Self.withDescendants(doc.captures[ci].itemIds, in: doc)
            doc.items.removeAll { doomed.contains($0.id) }
            var r = doc.captures[ci]
            r.organizer = output.engine
            r.organizerReason = organizerReason
            r.itemIds = Self.makeItems(output, captureId: r.id, source: source, now: clock(), into: &doc)
            r.droppedSuggestions = output.dropped
            r.reviewed = false
            if r.itemIds.isEmpty {
                r.status = .needsAttention
                r.problem = "Nothing to file was found in what you said. The transcript is saved."
            } else {
                r.status = .organized
                r.problem = nil
            }
            doc.captures[ci] = r
            stored = r
            return true
        }
        return ok ? stored : nil
    }

    @discardableResult
    public func markReviewed(_ id: UUID) -> Bool {
        mutate(undoable: false) { doc in
            guard let ci = doc.captures.firstIndex(where: { $0.id == id }), !doc.captures[ci].reviewed else { return false }
            doc.captures[ci].reviewed = true
            return true
        }
    }

    @discardableResult
    public func markAllReviewed() -> Bool {
        mutate(undoable: false) { doc in
            var changed = false
            for i in doc.captures.indices where !doc.captures[i].reviewed {
                doc.captures[i].reviewed = true
                changed = true
            }
            return changed
        }
    }

    /// The transcript was forgotten: items nobody touched go with it; items you edited, completed or
    /// added subtasks to stay, without their citation. Undo history is cleared so nothing comes back.
    public func handleSourceForgotten(_ sourceId: UUID) {
        guard state == .loaded else { return }
        mutate(undoable: false) { doc in
            let captureIds = Set(doc.captures.filter { $0.sourceId == sourceId }.map(\.id))
            let parents = Set(doc.items.compactMap(\.parentId))
            var doomed = Set<UUID>()
            for i in doc.items.indices {
                let item = doc.items[i]
                let fromSource = item.evidence?.source == sourceId || item.captureId.map(captureIds.contains) == true
                guard fromSource else { continue }
                if item.userEdited || item.isDone || parents.contains(item.id) {
                    doc.items[i].evidence = nil
                    doc.items[i].evidenceForgotten = true
                    doc.items[i].reason = nil
                } else {
                    doomed.insert(item.id)
                }
            }
            doc.items.removeAll { doomed.contains($0.id) }
            for ci in doc.captures.indices where doc.captures[ci].sourceId == sourceId {
                doc.captures[ci].status = .forgotten
                doc.captures[ci].itemIds.removeAll { doomed.contains($0) }
                doc.captures[ci].droppedSuggestions = []
                doc.captures[ci].problem = nil
                doc.captures[ci].reviewed = true
            }
            return true
        }
        clearUndo()
        flush()
    }

    /// The transcript was corrected: citations move to the same words in the new text, or to the whole
    /// corrected transcript when those words were changed.
    public func handleSourceCorrected(old: Source, new: Source) {
        guard state == .loaded else { return }
        mutate(undoable: false) { doc in
            var changed = false
            for i in doc.items.indices {
                guard let span = doc.items[i].evidence, span.source == new.id, span.revision != new.revision,
                      let segment = new.segments.first(where: { $0.id == span.segment }) else { continue }
                let quote = span.resolve(in: old)
                let newCount = segment.text.unicodeScalars.count
                var replacement = EvidenceSpan(source: new.id, revision: new.revision, segment: segment.id, from: 0, until: newCount)
                if let quote, let r = Self.closestOccurrence(of: quote, in: segment.text, near: span.from) {
                    replacement.from = r.lowerBound
                    replacement.until = r.upperBound
                }
                if newCount > 0 {
                    doc.items[i].evidence = replacement
                    changed = true
                }
            }
            return changed
        }
        clearUndo()
    }

    static func closestOccurrence(of needle: String, in haystack: String, near offset: Int) -> Range<Int>? {
        let h = haystack.unicodeScalars.map { $0.properties.lowercaseMapping }
        let n = needle.unicodeScalars.map { $0.properties.lowercaseMapping }
        guard !n.isEmpty, n.count <= h.count else { return nil }
        var best: Range<Int>?
        candidates: for start in 0...(h.count - n.count) {
            for k in 0..<n.count where h[start + k] != n[k] { continue candidates }
            if let current = best, abs(start - offset) >= abs(current.lowerBound - offset) { continue }
            best = start..<(start + n.count)
        }
        return best
    }

    private static func trimHistory(_ doc: inout OrganizerDocument) {
        guard doc.captures.count > captureHistoryLimit else { return }
        // Drop the oldest reviewed records first; items themselves are never dropped here.
        var excess = doc.captures.count - captureHistoryLimit
        var i = doc.captures.count - 1
        while excess > 0 && i >= 0 {
            if doc.captures[i].reviewed {
                doc.captures.remove(at: i)
                excess -= 1
            }
            i -= 1
        }
    }

    private static func makeItems(
        _ output: OrganizerOutput,
        captureId: UUID,
        source: Source,
        now: Date,
        into doc: inout OrganizerDocument
    ) -> [UUID] {
        let built = buildItems(output, captureId: captureId, source: source, now: now)
        let items = resolveLists(built.items, listNames: built.listNames, into: &doc)
        doc.items.append(contentsOf: items)
        return items.map(\.id)
    }

    /// The items for an organizer's output, before any list exists for them (so this also works while
    /// the iPhone is locked). Tasks carry the list they were said to go to in `listNames`.
    static func buildItems(
        _ output: OrganizerOutput,
        captureId: UUID,
        source: Source,
        now: Date
    ) -> (items: [OrganizedItem], listNames: [UUID: String]) {
        var items: [OrganizedItem] = []
        var listNames: [UUID: String] = [:]
        for c in output.candidates {
            let evidence = citation(of: c.evidenceRange, in: source)
            let item = OrganizedItem(
                kind: c.kind,
                listId: nil,
                title: c.title,
                notes: c.notes,
                dueDate: c.dueDate,
                dueHasTime: c.dueHasTime,
                remindAt: c.kind == .reminder ? c.remindAt : nil,
                createdAt: now,
                captureId: captureId,
                evidence: evidence,
                createdBy: output.engine,
                reason: c.reason
            )
            if c.kind == .task, let name = c.listName, !cleanName(name).isEmpty {
                listNames[item.id] = name
            }
            items.append(item)
        }
        return (items, listNames)
    }

    /// The words an organizer cited, as a span of the segment they start in. The organizer read the
    /// segments joined by newlines (`Source.authoritativeText`), so `range` counts Unicode scalars
    /// across them; words running on into the next segment are cited up to the end of the first.
    static func citation(of range: Range<Int>, in source: Source) -> EvidenceSpan? {
        guard range.lowerBound >= 0, !range.isEmpty else { return nil }
        var start = 0
        for segment in source.segments {
            guard range.lowerBound >= start else { return nil }
            let end = start + segment.text.unicodeScalars.count
            if range.lowerBound < end {
                return EvidenceSpan(
                    source: source.id,
                    revision: source.revision,
                    segment: segment.id,
                    from: range.lowerBound - start,
                    until: min(range.upperBound, end) - start
                )
            }
            start = end + 1
        }
        return nil
    }

    /// Puts each task in the list it was said to go to (matching an existing list, or creating it) or
    /// in the Inbox.
    static func resolveLists(_ items: [OrganizedItem], listNames: [UUID: String], into doc: inout OrganizerDocument) -> [OrganizedItem] {
        items.map { original in
            var item = original
            guard item.kind == .task else {
                item.listId = nil
                return item
            }
            if let name = listNames[item.id], !cleanName(name).isEmpty {
                if let existing = ListNameMatcher.match(name, in: doc.lists) {
                    item.listId = existing.id
                } else {
                    let created = TaskListInfo(
                        title: cleanName(name),
                        emoji: "📝",
                        colorHex: listPalette[doc.lists.count % listPalette.count],
                        createdAt: item.createdAt
                    )
                    doc.lists.append(created)
                    item.listId = created.id
                }
            } else {
                item.listId = doc.inboxListId
            }
            return item
        }
    }

    // MARK: - Captures organized while locked

    /// Organizes a capture in memory while the organizer file is closed (iPhone locked). Nothing is
    /// written; the result is sealed by the caller and filed with `applyLockedCapture` after unlock.
    public static func prepareLockedCapture(
        _ record: CaptureRecord,
        output: OrganizerOutput,
        source: Source,
        now: Date
    ) -> LockedCaptureResult {
        let built = buildItems(output, captureId: record.id, source: source, now: now)
        var r = record
        r.organizer = output.engine
        r.itemIds = built.items.map(\.id)
        r.droppedSuggestions = output.dropped
        r.organizedWhileLocked = true
        r.organizedAfterUnlock = false
        if r.itemIds.isEmpty {
            r.status = .needsAttention
            r.problem = r.problem ?? "Nothing to file was found in what you said. The transcript is saved."
        } else {
            r.status = .organized
            r.problem = nil
        }
        return LockedCaptureResult(record: r, items: built.items, listNames: built.listNames, source: source)
    }

    /// Files a capture organized while locked, keeping its item ids (reminders scheduled while locked
    /// stay matched). Filing the same capture twice changes nothing.
    @discardableResult
    public func applyLockedCapture(_ result: LockedCaptureResult) -> CaptureRecord? {
        if let existing = document.captures.first(where: { $0.id == result.record.id || $0.sourceId == result.record.sourceId }) {
            return existing
        }
        var stored: CaptureRecord?
        let ok = mutate { doc in
            let known = Set(doc.items.map(\.id))
            let fresh = result.items.filter { !known.contains($0.id) }
            let items = Self.resolveLists(fresh, listNames: result.listNames, into: &doc)
            doc.items.append(contentsOf: items)
            var r = result.record
            r.itemIds = result.record.itemIds.filter { id in items.contains { $0.id == id } || known.contains(id) }
            doc.captures.removeAll { $0.id == r.id }
            doc.captures.insert(r, at: 0)
            Self.trimHistory(&doc)
            stored = r
            return true
        }
        return ok ? stored : nil
    }
}

extension LockedCaptureResult {
    /// Where a task will be filed, as far as it is known while locked: the default list it matches,
    /// or the list name that was said, or the Inbox. Nil for other kinds.
    public func listTitle(for item: OrganizedItem) -> String? {
        guard item.kind == .task else { return nil }
        guard let spoken = listNames[item.id], !OrganizerStore.cleanName(spoken).isEmpty else { return "Inbox" }
        let defaults = OrganizerDocument.seeded(now: .distantPast).lists
        return ListNameMatcher.match(spoken, in: defaults)?.title ?? OrganizerStore.cleanName(spoken)
    }
}

/// Captures organized while the iPhone was locked, each sealed to the vault's public key (only the
/// private key, available after unlock, opens them). Class B, like the vault's own sealed staging,
/// so they can be written while locked and survive the app being closed before unlock.
public struct LockedCaptureStage: Sendable {
    public let directory: URL

    public init(organizerDirectory: URL) {
        directory = organizerDirectory.appendingPathComponent("sealed-while-locked", isDirectory: true)
    }

    private func fileURL(_ sourceId: UUID) -> URL {
        directory.appendingPathComponent("\(sourceId.uuidString).sealed")
    }

    public func write(sealed: Data, sourceId: UUID) throws {
        try ProtectedFileSystem.prepareDirectory(directory)
        try ProtectedFileSystem.writeProtected(sealed, to: fileURL(sourceId), protection: .classBCompleteUnlessOpen)
    }

    public func sealed(sourceId: UUID) -> Data? {
        try? Data(contentsOf: fileURL(sourceId))
    }

    public func contains(sourceId: UUID) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(sourceId).path)
    }

    public func remove(sourceId: UUID) {
        try? FileManager.default.removeItem(at: fileURL(sourceId))
    }

    /// Ids of every staged capture, including any whose pending entry was lost.
    public func sourceIds() -> [UUID] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "sealed" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
    }
}

/// Content-free list of captures sealed while locked (or while the organized items file couldn't be
/// opened), organized after unlock. Class C so it can be written while the iPhone is locked. When its
/// own folder can't be written, entries go to a second file in `fallbackDirectory` (the vault's folder),
/// so a saved capture can still be organized at the next launch.
public struct PendingQuickCaptureQueue: Sendable {
    public static let fileName = "quick-capture.pending.json"
    public let fileURL: URL
    public let fallbackFileURL: URL?

    public init(directory: URL, fallbackDirectory: URL? = nil) {
        fileURL = directory.appendingPathComponent(Self.fileName)
        fallbackFileURL = fallbackDirectory?.appendingPathComponent(Self.fileName)
    }

    /// Every entry. One in the fallback file was written after its own file couldn't be, so it wins.
    public func all() -> [PendingQuickCapture] {
        let fallback = fallbackFileURL.map(Self.read) ?? []
        let ids = Set(fallback.map(\.sourceId))
        return (fallback + Self.read(fileURL).filter { !ids.contains($0.sourceId) })
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Adds or replaces the entry for `pending.sourceId`. Throws only if no file could be written.
    public func append(_ pending: PendingQuickCapture) throws {
        do {
            try Self.write(Self.read(fileURL).filter { $0.sourceId != pending.sourceId } + [pending], to: fileURL)
        } catch {
            guard let fallbackFileURL else { throw error }
            try Self.write(Self.read(fallbackFileURL).filter { $0.sourceId != pending.sourceId } + [pending], to: fallbackFileURL)
            return
        }
        if let fallbackFileURL { try? Self.remove(pending.sourceId, from: fallbackFileURL) }
    }

    public func remove(sourceId: UUID) throws {
        var failure: Error?
        for url in [fileURL] + [fallbackFileURL].compactMap({ $0 }) {
            do { try Self.remove(sourceId, from: url) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    private static func read(_ url: URL) -> [PendingQuickCapture] {
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([PendingQuickCapture].self, from: data) else { return [] }
        return items
    }

    private static func remove(_ sourceId: UUID, from url: URL) throws {
        let items = read(url)
        let remaining = items.filter { $0.sourceId != sourceId }
        guard remaining.count != items.count else { return }
        try write(remaining, to: url)
    }

    private static func write(_ items: [PendingQuickCapture], to url: URL) throws {
        if items.isEmpty {
            try FileManager.default.removeItem(at: url)
            return
        }
        let data = try JSONEncoder().encode(items)
        try ProtectedFileSystem.writeProtected(data, to: url, protection: .classCUntilFirstUserAuth)
    }
}

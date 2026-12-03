import MemoryCore
import SwiftUI

/// Edits one item. Changes are kept in a draft and saved once, when you tap Done or leave the
/// screen, instead of on every keystroke (spec: Organized store).
struct ItemEditorView: View {
    let itemId: UUID
    @ObservedObject var store: OrganizerStore
    @ObservedObject var workspace: MemoryWorkspaceModel
    @Environment(\.dismiss) private var dismiss

    @State private var draft: Draft?
    @State private var newSubtask = ""
    @State private var confirmDelete = false
    @State private var deleted = false
    @State private var subtaskEditing: EditTarget?

    struct Draft: Equatable {
        var title: String
        var notes: String
        var kind: OrganizedItemKind
        var listId: UUID?
        var hasDue: Bool
        var day: Date
        var hasTime: Bool
        var time: Date
        var isDone: Bool

        init(_ item: OrganizedItem, calendar: Calendar = .current) {
            title = item.title
            notes = item.notes
            kind = item.kind
            listId = item.listId
            isDone = item.isDone
            let when = item.dueDate ?? item.remindAt
            hasDue = when != nil
            day = calendar.startOfDay(for: when ?? Date())
            hasTime = when != nil && (item.dueHasTime || item.remindAt != nil)
            time = when ?? calendar.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
        }

        func combinedDate(calendar: Calendar = .current) -> Date? {
            guard hasDue else { return nil }
            guard hasTime else { return calendar.startOfDay(for: day) }
            let t = calendar.dateComponents([.hour, .minute], from: time)
            return calendar.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day)
        }
    }

    var body: some View {
        Group {
            if let item = store.item(itemId), draft != nil {
                form(for: item)
            } else {
                ContentUnavailableView(
                    "This item is gone",
                    systemImage: "tray",
                    description: Text(store.isLoaded ? "It was deleted or its capture was undone." : "Unlock your iPhone to see your organized items.")
                )
            }
        }
        .navigationTitle(draft?.kind.label ?? "Item")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    commit()
                    dismiss()
                }
                .accessibilityIdentifier("editorDone")
            }
        }
        .onAppear {
            if draft == nil, let item = store.item(itemId) { draft = Draft(item) }
        }
        .onDisappear(perform: commit)
        .sheet(item: $subtaskEditing) { target in
            NavigationStack {
                ItemEditorView(itemId: target.id, store: store, workspace: workspace)
            }
        }
    }

    private var binding: Binding<Draft> {
        Binding(
            get: { draft ?? Draft(store.item(itemId) ?? OrganizedItem(kind: .note, title: "", createdAt: Date())) },
            set: { draft = $0 }
        )
    }

    @ViewBuilder
    private func form(for item: OrganizedItem) -> some View {
        let d = binding
        Form {
            Section {
                TextField("Title", text: d.title, axis: .vertical)
                    .font(.body.weight(.medium))
                    .accessibilityIdentifier("editorTitle")
                if d.wrappedValue.kind != .note {
                    Toggle("Done", isOn: d.isDone)
                }
            }

            Section("What is it") {
                Picker("Kind", selection: d.kind) {
                    ForEach([OrganizedItemKind.task, .reminder, .later, .note]) { kind in
                        Text(kind == .later ? "Later" : kind.label).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                if d.wrappedValue.kind == .task, item.parentId == nil {
                    Picker("List", selection: Binding(
                        get: { d.wrappedValue.listId ?? store.inboxListId },
                        set: { d.wrappedValue.listId = $0 }
                    )) {
                        ForEach(store.lists) { list in
                            Text("\(list.emoji) \(list.title)").tag(Optional(list.id))
                        }
                    }
                }
            }

            if d.wrappedValue.kind != .note {
                Section {
                    Toggle(d.wrappedValue.kind == .reminder ? "Remind me" : "Due date", isOn: d.hasDue.animation())
                        .accessibilityIdentifier("dueToggle")
                    if d.wrappedValue.hasDue {
                        DatePicker("Day", selection: d.day, displayedComponents: .date)
                        Toggle("At a time", isOn: d.hasTime.animation())
                        if d.wrappedValue.hasTime {
                            DatePicker("Time", selection: d.time, displayedComponents: .hourAndMinute)
                        }
                    }
                } header: {
                    Text(d.wrappedValue.kind == .reminder ? "When" : "Due")
                } footer: {
                    if d.wrappedValue.kind == .reminder {
                        Text(d.wrappedValue.hasDue && d.wrappedValue.hasTime
                             ? "You'll get a notification at this time. It shows the reminder's title."
                             : "Pick a time to get a notification.")
                    }
                }
            }

            Section("Notes") {
                TextField("Add notes", text: d.notes, axis: .vertical)
                    .lineLimit(3...10)
            }

            if d.wrappedValue.kind == .task {
                subtasksSection(for: item)
            }

            evidenceSection(for: item)

            Section {
                Button("Delete", role: .destructive) { confirmDelete = true }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .confirmationDialog("Delete this item?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                deleted = true
                store.deleteItem(itemId)
                dismiss()
            }
        } message: {
            Text(store.children(of: itemId).isEmpty ? "You can undo this right after." : "Its subtasks are deleted too. You can undo this right after.")
        }
    }

    @ViewBuilder
    private func subtasksSection(for item: OrganizedItem) -> some View {
        Section("Subtasks") {
            ForEach(store.children(of: itemId)) { child in
                HStack {
                    Button {
                        store.toggleDone(child.id)
                    } label: {
                        Image(systemName: child.isDone ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(child.isDone ? Theme.color(for: .task) : .secondary)
                    }
                    .buttonStyle(.plain)
                    Button {
                        subtaskEditing = EditTarget(id: child.id)
                    } label: {
                        HStack {
                            Text(child.title)
                                .strikethrough(child.isDone)
                                .foregroundStyle(child.isDone ? .secondary : .primary)
                            Spacer()
                            let grand = store.children(of: child.id)
                            if !grand.isEmpty {
                                Text("\(grand.filter(\.isDone).count)/\(grand.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .onDelete { offsets in
                let children = store.children(of: itemId)
                for index in offsets where children.indices.contains(index) {
                    store.deleteItem(children[index].id)
                }
            }
            HStack {
                Image(systemName: "plus").foregroundStyle(.secondary)
                TextField("Add subtask", text: $newSubtask)
                    .submitLabel(.done)
                    .onSubmit {
                        store.addSubtask(to: itemId, title: newSubtask)
                        newSubtask = ""
                    }
                    .accessibilityIdentifier("addSubtask")
            }
        }
    }

    @ViewBuilder
    private func evidenceSection(for item: OrganizedItem) -> some View {
        Section("Where this came from") {
            if item.evidenceForgotten {
                Label("The transcript this came from was forgotten.", systemImage: "trash")
                    .foregroundStyle(.secondary)
            } else if let quote = EvidenceText.quote(for: item, in: workspace) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("You said")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("“\(quote)”")
                        .italic()
                        .textSelection(.enabled)
                        .accessibilityIdentifier("evidenceQuote")
                }
            } else if item.evidence != nil {
                Text("The transcript is in your Notebook (available while your iPhone is unlocked).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Added by you.")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                OrganizerBadge(engine: item.createdBy)
                if item.captureId != nil {
                    EgressBadge(text: EgressBadges.offline)
                }
                if item.userEdited && item.createdBy != .manual {
                    Text("Edited by you").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let reason = item.reason, !reason.isEmpty {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func commit() {
        guard let draft, !deleted, let item = store.item(itemId) else { return }
        if draft.kind != item.kind || (draft.kind == .task && draft.listId != nil && draft.listId != item.listId) {
            store.refile(itemId, to: draft.kind, listId: draft.listId)
        }
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let when = draft.combinedDate()
        store.updateItem(itemId) { it in
            if !title.isEmpty { it.title = title }
            it.notes = draft.notes
            if it.kind != .note {
                it.dueDate = when
                it.dueHasTime = when != nil && draft.hasTime
                if it.kind == .reminder {
                    it.remindAt = (when != nil && draft.hasTime) ? when : nil
                }
            }
        }
        if draft.isDone != item.isDone {
            store.setDone(itemId, draft.isDone)
        }
        self.draft = store.item(itemId).map { Draft($0) }
    }
}

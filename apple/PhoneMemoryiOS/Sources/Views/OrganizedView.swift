import MemoryCore
import SwiftUI

/// Everything that has been filed: the Later stack, reminders, notes and task lists (spec: Organized store).
struct OrganizedView: View {
    @ObservedObject var store: OrganizerStore
    @ObservedObject var workspace: MemoryWorkspaceModel
    @ObservedObject var router: AppRouter

    @State private var newListName = ""
    @State private var showNewList = false

    var body: some View {
        NavigationStack(path: $router.organizedPath) {
            List {
                if !store.isLoaded {
                    Section {
                        StoreStateBanner(store: store)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                let counts = store.counts()
                Section {
                    NavigationLink(value: OrganizedRoute.kind(.later)) {
                        overviewRow(.later, title: "Later stack", count: counts.laterOpen, detail: "To look at later")
                    }
                    .accessibilityIdentifier("laterStackRow")
                    NavigationLink(value: OrganizedRoute.kind(.reminder)) {
                        overviewRow(.reminder, title: "Reminders", count: counts.remindersUpcoming, detail: "Upcoming")
                    }
                    NavigationLink(value: OrganizedRoute.kind(.note)) {
                        overviewRow(.note, title: "Notes & ideas", count: store.items(kind: .note, includeDone: false).count, detail: nil)
                    }
                }
                Section {
                    ForEach(store.lists) { list in
                        NavigationLink(value: OrganizedRoute.list(list.id)) {
                            HStack(spacing: 12) {
                                Text(list.emoji)
                                    .font(.title3)
                                    .frame(width: 34, height: 34)
                                    .background(Theme.color(hex: list.colorHex).opacity(0.2), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                Text(list.title)
                                Spacer()
                                let open = store.openTaskCount(inList: list.id)
                                if open > 0 {
                                    Text("\(open)").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Button {
                        newListName = ""
                        showNewList = true
                    } label: {
                        Label("New list", systemImage: "plus")
                    }
                    .disabled(!store.isLoaded)
                } header: {
                    HStack {
                        Text("Task lists")
                        Spacer()
                        if counts.dueToday > 0 {
                            Text("\(counts.dueToday) due today").foregroundStyle(.orange)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Organized")
            .toolbar {
                if store.canUndo {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            store.undo()
                        } label: {
                            Label("Undo", systemImage: "arrow.uturn.backward")
                        }
                    }
                }
            }
            .navigationDestination(for: OrganizedRoute.self) { route in
                switch route {
                case .kind(let kind):
                    ItemsListView(kind: kind, store: store, workspace: workspace)
                case .list(let id):
                    ListDetailView(listId: id, store: store, workspace: workspace)
                case .item(let id):
                    ItemEditorView(itemId: id, store: store, workspace: workspace)
                }
            }
            .alert("New list", isPresented: $showNewList) {
                TextField("Name", text: $newListName)
                Button("Cancel", role: .cancel) {}
                Button("Add") {
                    store.addList(title: newListName)
                }
            }
        }
    }

    private func overviewRow(_ kind: OrganizedItemKind, title: String, count: Int, detail: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: kind.systemImage)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Theme.color(for: kind), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text("\(count)")
                .font(.headline.monospacedDigit())
                .foregroundStyle(count > 0 ? Theme.color(for: kind) : .secondary)
        }
    }
}

/// The Later stack, reminders, or notes.
struct ItemsListView: View {
    let kind: OrganizedItemKind
    @ObservedObject var store: OrganizerStore
    @ObservedObject var workspace: MemoryWorkspaceModel

    @State private var showDone = false
    @State private var draft = ""
    @State private var editing: EditTarget?

    var body: some View {
        let items = store.items(kind: kind, includeDone: showDone)
        List {
            Section {
                HStack {
                    Image(systemName: "plus.circle.fill").foregroundStyle(Theme.color(for: kind))
                    TextField(placeholder, text: $draft)
                        .submitLabel(.done)
                        .onSubmit(add)
                }
            }
            if items.isEmpty {
                Text(emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                ItemRow(item: item, store: store) { editing = EditTarget(id: item.id) }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.deleteItem(item.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .leading) {
                        if kind == .later {
                            Button {
                                store.refile(item.id, to: .task)
                            } label: {
                                Label("Make task", systemImage: "checkmark.circle")
                            }
                            .tint(Theme.color(for: .task))
                        }
                    }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(kind.pluralLabel)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Toggle(isOn: $showDone) {
                    Label("Show done", systemImage: showDone ? "checkmark.circle.fill" : "checkmark.circle")
                }
                .toggleStyle(.button)
            }
        }
        .sheet(item: $editing) { target in
            NavigationStack {
                ItemEditorView(itemId: target.id, store: store, workspace: workspace)
            }
        }
    }

    private var placeholder: String {
        switch kind {
        case .later: return "Add to Later stack"
        case .reminder: return "New reminder"
        case .note: return "New note"
        case .task: return "New task"
        }
    }

    private var emptyText: String {
        switch kind {
        case .later: return "Nothing waiting. Say \"add this to my stack\" or use the Later stack button."
        case .reminder: return "No reminders. Say \"remind me to … at 6 pm\"."
        case .note: return "No notes yet. Say \"idea: …\" or \"note that …\"."
        case .task: return "No tasks."
        }
    }

    private func add() {
        store.addItem(kind: kind, title: draft)
        draft = ""
    }
}

/// A task list with nested subtasks. Lists can be renamed and deleted (spec: Organized store).
struct ListDetailView: View {
    let listId: UUID
    @ObservedObject var store: OrganizerStore
    @ObservedObject var workspace: MemoryWorkspaceModel
    @Environment(\.dismiss) private var dismiss

    @State private var showDone = false
    @State private var draft = ""
    @State private var editing: EditTarget?
    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmDelete = false

    var body: some View {
        let list = store.list(listId)
        let tasks = store.tasks(inList: listId, includeDone: showDone)
        List {
            Section {
                HStack {
                    Image(systemName: "plus.circle.fill").foregroundStyle(Theme.color(for: .task))
                    TextField("New task", text: $draft)
                        .submitLabel(.done)
                        .onSubmit(add)
                }
            }
            if tasks.isEmpty {
                Text("No open tasks here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(tasks) { task in
                ItemRow(item: task, store: store) { editing = EditTarget(id: task.id) }
                    .swipeActions {
                        Button(role: .destructive) {
                            store.deleteItem(task.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                ForEach(subtasks(of: task.id)) { sub in
                    ItemRow(item: sub, store: store, indent: 1) { editing = EditTarget(id: sub.id) }
                        .swipeActions {
                            Button(role: .destructive) {
                                store.deleteItem(sub.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(list.map { "\($0.emoji) \($0.title)" } ?? "List")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Show done", isOn: $showDone)
                    if let list, !list.isSystem {
                        Button {
                            renameText = list.title
                            showRename = true
                        } label: {
                            Label("Rename list", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("Delete list", systemImage: "trash")
                        }
                    }
                } label: {
                    Label("List options", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("listOptions")
            }
        }
        .alert("Rename list", isPresented: $showRename) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { store.renameList(id: listId, title: renameText) }
        }
        .confirmationDialog(
            "Delete \(list?.title ?? "list")?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete list, move tasks to Inbox") {
                if store.deleteList(id: listId, keepItems: true) { dismiss() }
            }
            Button("Delete list and its tasks", role: .destructive) {
                if store.deleteList(id: listId, keepItems: false) { dismiss() }
            }
        } message: {
            Text("You can undo this right after.")
        }
        .sheet(item: $editing) { target in
            NavigationStack {
                ItemEditorView(itemId: target.id, store: store, workspace: workspace)
            }
        }
    }

    /// Subtasks at any depth, flattened in order under their top-level task.
    private func subtasks(of id: UUID) -> [OrganizedItem] {
        var result: [OrganizedItem] = []
        func walk(_ parent: UUID, depth: Int) {
            guard depth < 8 else { return }
            for child in store.children(of: parent) where showDone || !child.isDone {
                result.append(child)
                walk(child.id, depth: depth + 1)
            }
        }
        walk(id, depth: 0)
        return result
    }

    private func add() {
        store.addItem(kind: .task, title: draft, listId: listId)
        draft = ""
    }
}

/// A checkable row used in lists. Completing a task completes its subtasks.
struct ItemRow: View {
    let item: OrganizedItem
    @ObservedObject var store: OrganizerStore
    var indent = 0
    let onOpen: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if item.kind == .note {
                Image(systemName: "lightbulb.fill")
                    .foregroundStyle(Theme.color(for: .note))
                    .frame(width: 24)
            } else {
                Button {
                    store.toggleDone(item.id)
                } label: {
                    Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(item.isDone ? Theme.color(for: item.kind) : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.isDone ? "Mark not done" : "Mark done")
            }
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .strikethrough(item.isDone)
                        .foregroundStyle(item.isDone ? .secondary : .primary)
                        .multilineTextAlignment(.leading)
                    details
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, CGFloat(indent) * 28)
    }

    @ViewBuilder
    private var details: some View {
        let children = store.children(of: item.id)
        let hasDetails = item.dueDate != nil || !children.isEmpty || item.captureId != nil || !item.notes.isEmpty
        if hasDetails {
            HStack(spacing: 8) {
                if let due = item.dueDate {
                    Label(DueText.format(due, hasTime: item.dueHasTime), systemImage: item.kind == .reminder ? "bell" : "calendar")
                        .foregroundStyle(DueText.isOverdue(due, hasTime: item.dueHasTime) && !item.isDone ? .orange : .secondary)
                }
                if !children.isEmpty, indent == 0 {
                    Label("\(children.filter(\.isDone).count)/\(children.count)", systemImage: "checklist")
                }
                if !item.notes.isEmpty {
                    Image(systemName: "note.text")
                }
                if item.captureId != nil {
                    Label(item.createdBy.shortLabel, systemImage: item.createdBy == .appleIntelligence ? "sparkles" : "waveform")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
        }
    }
}
